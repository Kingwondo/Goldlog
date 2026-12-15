-- 골드로그 자동 금시세 (한국금거래소 공시) — Supabase SQL Editor에 통째로 붙여 넣고 Run
-- 하는 일: Supabase 서버(서울)가 1분마다 깨어나서, 낮(08~20시)엔 5분마다·밤엔 30분마다
--          한국금거래소 시세를 1번 받아 gn_price 표에 넣어요. 앱은 이 표만 읽어요.
-- 끄기:   select cron.unschedule('gn-kgx');
-- 다시 켜기: 이 파일을 다시 Run
-- 상태 보기: select * from public.gn_price;   변경 기록: select * from public.gn_price_hist order by id desc limit 20;

create extension if not exists pg_net;
create extension if not exists pg_cron;

-- 1) 앱이 읽는 오늘 시세 (한 줄)
create table if not exists public.gn_price(
  id text primary key,
  day date,                 -- 공시 날짜 (한국 시간)
  posted_at timestamptz,    -- 금거래소가 밝힌 공시 시각
  changed_at timestamptz,   -- 값이 마지막으로 바뀐 시각
  checked_at timestamptz,   -- 마지막으로 성공해서 읽은 시각
  s24 int, b24 int,         -- 순금 살 때 / 팔 때 (1돈 3.75g)
  b18 int, b14 int,         -- 18K / 14K 팔 때
  pt_s int, pt_b int,       -- 백금 살 때 / 팔 때
  ag_s int, ag_b int,       -- 은 살 때 / 팔 때
  prev_s24 int,             -- 바뀌기 전 순금 살 때
  last_error text, error_at timestamptz,
  src text default 'koreagoldx.co.kr'
);
alter table public.gn_price enable row level security;
drop policy if exists gn_price_read on public.gn_price;
create policy gn_price_read on public.gn_price for select to anon, authenticated using (true);
revoke insert, update, delete on public.gn_price from anon, authenticated;
grant select on public.gn_price to anon, authenticated;

-- 2) 값이 바뀔 때마다 남기는 기록 (금거래소 화면과 대조용)
create table if not exists public.gn_price_hist(
  id bigserial primary key, at timestamptz default now(), day date, posted_at timestamptz,
  s24 int, b24 int, b18 int, b14 int, pt_s int, pt_b int, ag_s int, ag_b int
);
alter table public.gn_price_hist enable row level security;
drop policy if exists gn_price_hist_read on public.gn_price_hist;
create policy gn_price_hist_read on public.gn_price_hist for select to authenticated using (true);
revoke insert, update, delete on public.gn_price_hist from anon, authenticated;
grant select on public.gn_price_hist to authenticated;

-- 3) 보낸 요청 번호 (서버 내부용, 앱에서 안 보임)
create table if not exists public.gn_price_job(id int primary key default 1, req bigint, sent_at timestamptz, raw text);
alter table public.gn_price_job enable row level security;
revoke all on public.gn_price_job from anon, authenticated;
insert into public.gn_price_job(id) values (1) on conflict do nothing;
alter table public.gn_price add column if not exists d_s24 int;  -- 순금 살 때 전일 대비 (금거래소 표기 그대로)
insert into public.gn_price(id) values ('kgx') on conflict do nothing;

-- 숫자 꺼내기: 703000, "703000", "703,000" 모두 703000
create or replace function public.gn_pn(j jsonb, k text) returns int
language sql immutable set search_path = public as $$
  select nullif(regexp_replace(coalesce(j->>k, ''), '[^0-9.]', '', 'g'), '')::numeric::int
$$;

-- 부호 있는 숫자: "-3,000" → -3000
create or replace function public.gn_psn(j jsonb, k text) returns int
language sql immutable set search_path = public as $$
  select nullif(regexp_replace(coalesce(j->>k, ''), '[^0-9.-]', '', 'g'), '')::numeric::int
$$;

-- 공시 시각 꺼내기: "2026-12-15 09:30:00", ISO, 밀리초 숫자 모두 처리. 모르면 null
create or replace function public.gn_pdate(t text) returns timestamptz
language plpgsql immutable set search_path = public as $$
begin
  if t is null or t = '' then return null; end if;
  if t ~ '^\d{4}[-.]\d\d[-.]\d\d$' then return null; end if;  -- 날짜만 있으면 시각은 모름
  if t ~ '^\d{12,13}$' then return to_timestamp(t::bigint / 1000.0); end if;
  if t ~ '(Z|[+-]\d\d:?\d\d)$' then return t::timestamptz; end if;
  return t::timestamp at time zone 'Asia/Seoul';
exception when others then return null;
end $$;

create or replace function public.gn_kgx_collect() returns text
language plpgsql security definer set search_path = public, extensions as $$
declare
  job record; v_code int; v_body text; v_emsg text; v_to boolean; j jsonb; o jsonb; err text; ok boolean := false;
  v_s24 int; v_b24 int; v_b18 int; v_b14 int; v_pts int; v_ptb int; v_ags int; v_agb int;
  v_at timestamptz; v_day date; v_d int; cur record; kst timestamp := now() at time zone 'Asia/Seoul';
  gap interval;
begin
  select * into job from gn_price_job where id = 1 for update;

  -- (가) 지난번에 보낸 요청의 답 읽기
  if job.req is not null then
    select status_code, content, error_msg, timed_out into v_code, v_body, v_emsg, v_to from net._http_response where id = job.req;
    if not found then
      if job.sent_at > now() - interval '3 minutes' then return 'waiting'; end if;
      err := '응답 없음';
    elsif coalesce(v_to, false) or v_code is distinct from 200 then
      err := 'HTTP ' || coalesce(v_code::text, '-') || coalesce(' ' || v_emsg, '');
    else
      begin
        j := v_body::jsonb;
        o := j -> 'officialPrice4';
        if jsonb_typeof(o) = 'array' then o := o -> 0; end if;
        if o is null or jsonb_typeof(o) <> 'object' then
          err := 'officialPrice4 없음';
        else
          v_s24 := gn_pn(o, 's_pure');  v_b24 := gn_pn(o, 'p_pure');
          v_b18 := gn_pn(o, 'p_18k');   v_b14 := gn_pn(o, 'p_14k');
          v_pts := gn_pn(o, 's_white'); v_ptb := gn_pn(o, 'p_white');
          v_ags := gn_pn(o, 's_silver'); v_agb := gn_pn(o, 'p_silver');
          v_at := gn_pdate(o ->> 'date');
          begin v_d := gn_psn(o, 'turm_s_pure'); exception when others then v_d := null; end;
          -- 값 검사: 이상하면 저장 안 함
          if v_s24 is null or v_b24 is null or v_s24 <= 300000 or v_s24 >= 3000000
             or v_b24 >= v_s24 or v_b24 < v_s24 * 0.7
             or (v_b18 is not null and v_b18 >= v_b24)
             or (v_b14 is not null and v_b18 is not null and v_b14 >= v_b18) then
            err := '값 검사 실패: ' || left(o::text, 300);
          else
            ok := true;
          end if;
        end if;
      exception when others then
        err := '해석 실패: ' || sqlerrm;
      end;
    end if;
    update gn_price_job set req = null, raw = left(coalesce(v_body, ''), 4000) where id = 1;

    if ok then
      v_day := coalesce((v_at at time zone 'Asia/Seoul')::date,
        (replace(substring(o ->> 'date' from '^\d{4}[-.]\d\d[-.]\d\d'), '.', '-'))::date, kst::date);
      select * into cur from gn_price where id = 'kgx';
      if cur.s24 is distinct from v_s24 or cur.b24 is distinct from v_b24 or cur.b18 is distinct from v_b18
         or cur.b14 is distinct from v_b14 or cur.pt_s is distinct from v_pts or cur.pt_b is distinct from v_ptb
         or cur.ag_s is distinct from v_ags or cur.ag_b is distinct from v_agb or cur.day is distinct from v_day then
        update gn_price set day = v_day, posted_at = v_at, changed_at = now(), checked_at = now(), d_s24 = v_d,
          prev_s24 = case when cur.s24 is distinct from v_s24 then cur.s24 else cur.prev_s24 end,
          s24 = v_s24, b24 = v_b24, b18 = v_b18, b14 = v_b14, pt_s = v_pts, pt_b = v_ptb, ag_s = v_ags, ag_b = v_agb
        where id = 'kgx';
        insert into gn_price_hist(day, posted_at, s24, b24, b18, b14, pt_s, pt_b, ag_s, ag_b)
          values (v_day, v_at, v_s24, v_b24, v_b18, v_b14, v_pts, v_ptb, v_ags, v_agb);
        delete from gn_price_hist where at < now() - interval '90 days';
      else
        update gn_price set checked_at = now(), posted_at = coalesce(v_at, posted_at), d_s24 = coalesce(v_d, d_s24) where id = 'kgx';
      end if;
    else
      update gn_price set last_error = err, error_at = now() where id = 'kgx';
    end if;
  end if;

  -- (나) 다음 요청 보내기: 낮 08~20시 5분 간격, 밤 30분 간격 (금거래소에 부담 안 주게)
  gap := case when extract(hour from kst) between 8 and 19 then interval '5 minutes' else interval '30 minutes' end;
  if job.sent_at is null or job.sent_at < now() - gap + interval '20 seconds' then
    update gn_price_job set sent_at = now(), req = net.http_post(
      url := 'https://www.koreagoldx.co.kr/api/main',
      body := '{}'::jsonb,
      headers := jsonb_build_object(
        'Content-Type', 'application/json',
        'X-Requested-With', 'XMLHttpRequest',
        'Referer', 'https://www.koreagoldx.co.kr/',
        'User-Agent', 'GOLDLOG-price/1.0 (jewelry shop ledger; 5-min interval)'),
      timeout_milliseconds := 15000)
    where id = 1;
    return case when ok then 'saved+sent' when err is not null then 'error: ' || err else 'sent' end;
  end if;
  return case when ok then 'saved' when err is not null then 'error: ' || err else 'idle' end;
end $$;
revoke all on function public.gn_kgx_collect() from public, anon, authenticated;

-- 4) 1분마다 실행 (실제 요청은 위 간격대로만 나감)
select cron.unschedule(jobid) from cron.job where jobname = 'gn-kgx';
select cron.schedule('gn-kgx', '* * * * *', 'select public.gn_kgx_collect()');

-- 바로 1번 보내기 (1분쯤 뒤 select * from public.gn_price; 로 확인)
select public.gn_kgx_collect();
