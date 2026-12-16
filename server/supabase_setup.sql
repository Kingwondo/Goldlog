-- 골드로그 서버 설정 v2 (매장 단위 + 직원 계정). Supabase SQL Editor에 통째로 붙여 넣고 Run. 여러 번 실행해도 됨.
-- 원칙: 장부는 "매장" 것. 그 매장 사장·직원만 봄. 관리자(운영자)는 매장 목록·기간·정지·탈퇴만.
--       관리자가 장부를 보려면 사장이 "열람 허락"을 눌러야 하고, 사장·관리자 누구나 "열람 취소"로 끝냄. 관리자가 고친 내역은 남음.

-- 0) v1 표 정리 (v1은 시험 전이라 데이터 없음. v2 표 이름은 달라서 다시 실행해도 v2 데이터는 안 지워짐)
drop table if exists public.gn_data cascade;
drop table if exists public.gn_members cascade;
drop table if exists public.gn_access cascade;
drop table if exists public.gn_audit cascade;
drop function if exists public.gn_active(uuid) cascade;
drop function if exists public.gn_can_view(uuid) cascade;
drop function if exists public.gn_can_edit(uuid) cascade;
drop function if exists public.gn_admin_set(uuid,timestamptz,boolean,boolean) cascade;
drop function if exists public.gn_admin_remove(uuid) cascade;
drop function if exists public.gn_request_access(uuid,text,int) cascade;
drop function if exists public.gn_answer_access(bigint,boolean) cascade;
drop function if exists public.gn_revoke_access(bigint) cascade;
drop function if exists public.gn_admin_end_access(uuid) cascade;
drop function if exists public.gn_on_admin_edit() cascade;

-- v2 초기 시험판 정리
drop function if exists public.gn_owner_new_code() cascade;

-- v2 표에 승인 대기 추가 (이미 만든 표도 고침)
do $$ begin
  if to_regclass('public.gn_staff') is not null then
    alter table public.gn_staff add column if not exists name text not null default '';
    alter table public.gn_staff drop constraint if exists gn_staff_role_check;
    alter table public.gn_staff add constraint gn_staff_role_check check (role in ('owner','staff','pending'));
  end if;
end $$;

-- 1) 표
create table if not exists public.gn_admins (
  user_id uuid primary key references auth.users(id) on delete cascade
);

create table if not exists public.gn_store (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,
  name_key    text not null unique,          -- 띄어쓰기·대소문자 무시한 이름 (같은 이름 중복 금지)
  owner       uuid references auth.users(id) on delete set null,
  created_at  timestamptz not null default now(),
  until       timestamptz,                    -- 사용 기한. 비어 있으면 무제한
  banned      boolean not null default false
);
-- 새 매장은 관리자 승인 뒤에만 사용. 이 칸이 처음 생길 때 이미 있던 매장은 승인된 것으로 둠
do $$ begin
  if not exists (select 1 from information_schema.columns where table_schema='public' and table_name='gn_store' and column_name='approved') then
    alter table public.gn_store add column approved boolean not null default true;
    alter table public.gn_store alter column approved set default false;
  end if;
end $$;

create table if not exists public.gn_staff (
  user_id   uuid primary key references auth.users(id) on delete cascade,   -- 한 계정은 한 매장
  store_id  uuid not null references public.gn_store(id) on delete cascade,
  role      text not null default 'pending' check (role in ('owner','staff','pending')),   -- pending = 사장 승인 대기
  email     text not null default '',
  name      text not null default '',
  joined_at timestamptz not null default now()
);

-- 직원 초대 링크 (1회용, 7일)
create table if not exists public.gn_invite (
  token      text primary key default replace(gen_random_uuid()::text, '-', ''),
  store_id   uuid not null references public.gn_store(id) on delete cascade,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '7 days',
  used_by    uuid,
  used_at    timestamptz
);

create table if not exists public.gn_sdata (
  store_id   uuid not null references public.gn_store(id) on delete cascade,
  k          text not null,
  v          text not null,
  updated_at timestamptz not null default now(),
  updated_by uuid default auth.uid(),
  primary key (store_id, k)
);

create table if not exists public.gn_req (
  id           bigint generated always as identity primary key,
  store_id     uuid not null references public.gn_store(id) on delete cascade,
  reason       text not null default '',
  status       text not null default 'pending' check (status in ('pending','approved','denied','revoked','ended')),
  can_edit     boolean not null default false,
  requested_at timestamptz not null default now(),
  answered_at  timestamptz,
  ended_at     timestamptz
);

create table if not exists public.gn_log (
  id       bigint generated always as identity primary key,
  store_id uuid not null references public.gn_store(id) on delete cascade,
  admin    uuid,
  kind     text not null default 'admin_edit',   -- admin_edit(운영자 수정) / owner_transfer(사장 이전)
  k        text not null,
  at       timestamptz not null default now()
);

-- 2) 도우미 함수
create or replace function public.gn_norm(t text) returns text
language sql immutable as $$ select lower(regexp_replace(coalesce(t,''), '\s+', '', 'g')) $$;

create or replace function public.gn_is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.gn_admins where user_id = auth.uid())
$$;

create or replace function public.gn_my_store() returns uuid
language sql stable security definer set search_path = public as $$
  select store_id from public.gn_staff where user_id = auth.uid() and role in ('owner','staff')   -- 승인 대기는 매장 없음
$$;

create or replace function public.gn_is_owner(s uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.gn_staff where user_id = auth.uid() and store_id = s and role = 'owner')
$$;

create or replace function public.gn_store_ok(s uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select approved and not banned and (until is null or until > now()) from public.gn_store where id = s), false)
$$;

create or replace function public.gn_admin_view(s uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.gn_is_admin() and exists (select 1 from public.gn_req where store_id = s and status = 'approved')
$$;

create or replace function public.gn_admin_edit(s uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.gn_is_admin() and exists (select 1 from public.gn_req where store_id = s and status = 'approved' and can_edit)
$$;

-- 3) 가입: 새 매장(shop) 또는 초대 코드(join)로 직원 합류
create or replace function public.gn_on_signup() returns trigger
language plpgsql security definer set search_path = public as $$
declare s uuid; nm text := trim(coalesce(new.raw_user_meta_data->>'shop','')); code text := upper(trim(coalesce(new.raw_user_meta_data->>'join','')));
begin
  if code <> '' then
    update public.gn_invite set used_by = new.id, used_at = now()
      where token = lower(code) and used_by is null and expires_at > now() returning store_id into s;
    if s is null then raise exception 'GN_BAD_CODE'; end if;
    insert into public.gn_staff (user_id, store_id, role, email, name)
    values (new.id, s, 'pending', coalesce(new.email,''), left(trim(coalesce(new.raw_user_meta_data->>'name','')), 40));
  elsif nm <> '' then
    if exists (select 1 from public.gn_store where name_key = public.gn_norm(nm)) then raise exception 'GN_NAME_TAKEN'; end if;
    insert into public.gn_store (name, name_key, owner) values (nm, public.gn_norm(nm), new.id) returning id into s;
    insert into public.gn_staff (user_id, store_id, role, email, name)
    values (new.id, s, 'owner', coalesce(new.email,''), left(trim(coalesce(new.raw_user_meta_data->>'name','')), 40));
  end if;
  return new;
end $$;
drop trigger if exists gn_on_signup on auth.users;
create trigger gn_on_signup after insert on auth.users
  for each row execute function public.gn_on_signup();

-- 가입 전에 이름·코드 확인 (로그인 전에도 호출 가능, 결과는 참/거짓·매장 이름만)
create or replace function public.gn_name_free(p_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select length(public.gn_norm(p_name)) >= 2 and not exists (select 1 from public.gn_store where name_key = public.gn_norm(p_name))
$$;
create or replace function public.gn_code_ok(p_code text) returns text
language sql stable security definer set search_path = public as $$
  select st.name from public.gn_invite i join public.gn_store st on st.id = i.store_id
  where i.token = lower(trim(p_code)) and i.used_by is null and i.expires_at > now()
$$;

-- 4) 관리자가 고치면 기록
create or replace function public.gn_on_admin_edit() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' then return old; end if;   -- 매장 탈퇴로 지워질 땐 기록 안 함
  if public.gn_is_admin() and new.store_id is distinct from public.gn_my_store()
     and exists (select 1 from public.gn_store where id = new.store_id) then
    insert into public.gn_log (store_id, admin, kind, k) values (new.store_id, auth.uid(), 'admin_edit', new.k);
  end if;
  return new;
end $$;
drop trigger if exists gn_on_admin_edit on public.gn_sdata;
create trigger gn_on_admin_edit after insert or update or delete on public.gn_sdata
  for each row execute function public.gn_on_admin_edit();

-- 5) 보안 규칙(RLS)
alter table public.gn_admins enable row level security;
alter table public.gn_store  enable row level security;
alter table public.gn_staff  enable row level security;
alter table public.gn_sdata  enable row level security;
alter table public.gn_req    enable row level security;
alter table public.gn_log    enable row level security;
alter table public.gn_invite enable row level security;
drop policy if exists "invite read" on public.gn_invite;
create policy "invite read" on public.gn_invite for select to authenticated using (public.gn_is_owner(store_id));

drop policy if exists "admin self" on public.gn_admins;
create policy "admin self" on public.gn_admins for select to authenticated using (user_id = auth.uid());

drop policy if exists "store read" on public.gn_store;
create policy "store read" on public.gn_store for select to authenticated
  using (id = public.gn_my_store() or public.gn_is_admin());

drop policy if exists "staff read" on public.gn_staff;
create policy "staff read" on public.gn_staff for select to authenticated
  using (user_id = auth.uid() or store_id = public.gn_my_store() or public.gn_is_admin());

drop policy if exists "store data" on public.gn_sdata;
create policy "store data" on public.gn_sdata for all to authenticated
  using (store_id = public.gn_my_store() and public.gn_store_ok(store_id))
  with check (store_id = public.gn_my_store() and public.gn_store_ok(store_id));
drop policy if exists "admin view" on public.gn_sdata;
create policy "admin view" on public.gn_sdata for select to authenticated using (public.gn_admin_view(store_id));
drop policy if exists "admin edit" on public.gn_sdata;
create policy "admin edit" on public.gn_sdata for all to authenticated
  using (public.gn_admin_edit(store_id)) with check (public.gn_admin_edit(store_id));

drop policy if exists "req read" on public.gn_req;
create policy "req read" on public.gn_req for select to authenticated
  using (store_id = public.gn_my_store() or public.gn_is_admin());

drop policy if exists "log read" on public.gn_log;
create policy "log read" on public.gn_log for select to authenticated
  using (store_id = public.gn_my_store() or public.gn_is_admin());

-- 6) 사장 함수: 직원 내보내기, 초대 코드 바꾸기, 열람 허락/거절/취소
create or replace function public.gn_owner_remove_staff(p_user uuid) returns void
language plpgsql security definer set search_path = public, auth as $$
declare s uuid := public.gn_my_store();
begin
  if not public.gn_is_owner(s) then raise exception 'not owner'; end if;
  if p_user = auth.uid() then raise exception 'cannot remove self'; end if;
  delete from auth.users where id = p_user and id in (select user_id from public.gn_staff where store_id = s and role in ('staff','pending'));
end $$;

-- 사장: 가입 대기 직원 승인/거절 (거절하면 그 계정 삭제)
create or replace function public.gn_owner_approve(p_user uuid, p_ok boolean) returns void
language plpgsql security definer set search_path = public, auth as $$
declare s uuid := public.gn_my_store();
begin
  if not public.gn_is_owner(s) then raise exception 'not owner'; end if;
  if p_ok then
    update public.gn_staff set role = 'staff' where user_id = p_user and store_id = s and role = 'pending';
  else
    delete from auth.users where id = p_user and id in (select user_id from public.gn_staff where store_id = s and role = 'pending');
  end if;
end $$;

create or replace function public.gn_owner_invite() returns text
language plpgsql security definer set search_path = public as $$
declare s uuid := public.gn_my_store(); t text;
begin
  if not public.gn_is_owner(s) then raise exception 'not owner'; end if;
  if not public.gn_store_ok(s) then raise exception 'store not active'; end if;
  insert into public.gn_invite (store_id) values (s) returning token into t;
  return t;
end $$;

-- 매장 사람 표시 이름 바꾸기: 본인은 자기 이름, 사장은 우리 매장 누구든
create or replace function public.gn_set_name(p_user uuid, p_name text) returns void
language plpgsql security definer set search_path = public as $$
declare s uuid := public.gn_my_store();
begin
  if s is null then raise exception 'no store'; end if;
  if p_user <> auth.uid() and not public.gn_is_owner(s) then raise exception 'not owner'; end if;
  update public.gn_staff set name = left(trim(coalesce(p_name,'')), 40) where user_id = p_user and store_id = s;
  if not found then raise exception 'not in this store'; end if;
end $$;

-- 사장 넘기기: 같은 매장 직원에게만. 기존 사장은 직원으로 남음. 기록 남김.
create or replace function public.gn_owner_transfer(p_user uuid) returns void
language plpgsql security definer set search_path = public as $$
declare s uuid := public.gn_my_store(); em text;
begin
  if not public.gn_is_owner(s) then raise exception 'not owner'; end if;
  select email into em from public.gn_staff where user_id = p_user and store_id = s and role = 'staff';
  if em is null then raise exception 'not staff of this store'; end if;
  update public.gn_staff set role = 'staff' where user_id = auth.uid();
  update public.gn_staff set role = 'owner' where user_id = p_user;
  update public.gn_store set owner = p_user where id = s;
  insert into public.gn_log (store_id, admin, kind, k) values (s, auth.uid(), 'owner_transfer', em);
end $$;

-- 직원이 매장에서 나가기 (계정 삭제). 사장은 먼저 사장을 넘겨야 나갈 수 있음
create or replace function public.gn_leave() returns void
language plpgsql security definer set search_path = public, auth as $$
begin
  if exists (select 1 from public.gn_staff where user_id = auth.uid() and role = 'owner') then raise exception 'owner must transfer first'; end if;
  delete from auth.users where id = auth.uid();
end $$;

create or replace function public.gn_answer_req(p_id bigint, p_ok boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.gn_req set status = case when p_ok then 'approved' else 'denied' end, can_edit = p_ok, answered_at = now()
  where id = p_id and status = 'pending' and public.gn_is_owner(store_id);
end $$;

create or replace function public.gn_revoke_req(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.gn_req set status = 'revoked', ended_at = now()
  where id = p_id and status in ('approved','pending') and public.gn_is_owner(store_id);
end $$;

-- 7) 관리자 함수
create or replace function public.gn_admin_set(p_store uuid, p_until timestamptz, p_unlimited boolean, p_banned boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.gn_is_admin() then raise exception 'not admin'; end if;
  update public.gn_store set
    until  = case when p_unlimited then null else coalesce(p_until, until) end,
    banned = coalesce(p_banned, banned)
  where id = p_store;
end $$;

-- 관리자: 새 매장 가입 승인
create or replace function public.gn_admin_approve(p_store uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.gn_is_admin() then raise exception 'not admin'; end if;
  update public.gn_store set approved = true where id = p_store;
end $$;

create or replace function public.gn_admin_remove(p_store uuid) returns void
language plpgsql security definer set search_path = public, auth as $$
begin
  if not public.gn_is_admin() then raise exception 'not admin'; end if;
  if p_store = public.gn_my_store() then raise exception 'cannot remove own store'; end if;
  delete from auth.users where id in (select user_id from public.gn_staff where store_id = p_store);
  delete from public.gn_store where id = p_store;   -- 장부·요청·기록 함께 삭제
end $$;

create or replace function public.gn_request(p_store uuid, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.gn_is_admin() then raise exception 'not admin'; end if;
  update public.gn_req set status = 'ended', ended_at = now() where store_id = p_store and status = 'pending';
  insert into public.gn_req (store_id, reason) values (p_store, left(coalesce(p_reason,''), 200));
end $$;

create or replace function public.gn_admin_end(p_store uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.gn_is_admin() then raise exception 'not admin'; end if;
  update public.gn_req set status = 'ended', ended_at = now() where store_id = p_store and status in ('approved','pending');
end $$;

-- 아이디(이메일) 찾기: 가입 때 넣은 휴대폰 번호로 가려진 이메일만 알려 줌
create or replace function public.gn_find_email(p_phone text) returns text
language sql security definer set search_path = public, auth as $$
  select left(split_part(email,'@',1), least(2, greatest(1, length(split_part(email,'@',1)) - 1))) || '***@' || split_part(email,'@',2)
  from auth.users
  where regexp_replace(coalesce(raw_user_meta_data->>'phone',''), '[^0-9]', '', 'g')
      = regexp_replace(coalesce(p_phone,''), '[^0-9]', '', 'g')
    and length(regexp_replace(coalesce(p_phone,''), '[^0-9]', '', 'g')) >= 10
  order by created_at limit 1;
$$;

-- 8) 접근 권한 (명시)
grant usage on schema public to anon, authenticated;
revoke all on public.gn_admins, public.gn_store, public.gn_staff, public.gn_sdata, public.gn_req, public.gn_log, public.gn_invite from anon;
grant select, insert, update, delete on public.gn_sdata to authenticated;
grant select on public.gn_admins, public.gn_store, public.gn_staff, public.gn_req, public.gn_log, public.gn_invite to authenticated;
revoke all on function public.gn_set_name(uuid,text), public.gn_owner_approve(uuid,boolean), public.gn_owner_remove_staff(uuid), public.gn_owner_invite(), public.gn_owner_transfer(uuid), public.gn_leave(), public.gn_answer_req(bigint,boolean),
  public.gn_revoke_req(bigint), public.gn_admin_set(uuid,timestamptz,boolean,boolean), public.gn_admin_approve(uuid), public.gn_admin_remove(uuid),
  public.gn_request(uuid,text), public.gn_admin_end(uuid), public.gn_find_email(text), public.gn_name_free(text), public.gn_code_ok(text) from public;
grant execute on function public.gn_set_name(uuid,text), public.gn_owner_approve(uuid,boolean), public.gn_owner_remove_staff(uuid), public.gn_owner_invite(), public.gn_owner_transfer(uuid), public.gn_leave(), public.gn_answer_req(bigint,boolean),
  public.gn_revoke_req(bigint), public.gn_admin_set(uuid,timestamptz,boolean,boolean), public.gn_admin_approve(uuid), public.gn_admin_remove(uuid),
  public.gn_request(uuid,text), public.gn_admin_end(uuid) to authenticated;
grant execute on function public.gn_find_email(text), public.gn_name_free(text), public.gn_code_ok(text) to anon, authenticated;

-- 9) 사진: 비공개 보관함, 매장 폴더(매장 id)
insert into storage.buckets (id, name, public) values ('gn-photos', 'gn-photos', false) on conflict (id) do nothing;
drop policy if exists "gn photos own" on storage.objects;
drop policy if exists "gn photos admin view" on storage.objects;
drop policy if exists "gn photos admin edit" on storage.objects;
drop policy if exists "gn photos store" on storage.objects;
create policy "gn photos store" on storage.objects for all to authenticated
  using (bucket_id = 'gn-photos' and (storage.foldername(name))[1] = public.gn_my_store()::text and public.gn_store_ok(public.gn_my_store()))
  with check (bucket_id = 'gn-photos' and (storage.foldername(name))[1] = public.gn_my_store()::text and public.gn_store_ok(public.gn_my_store()));
create policy "gn photos admin view" on storage.objects for select to authenticated
  using (bucket_id = 'gn-photos' and public.gn_admin_view(((storage.foldername(name))[1])::uuid));
create policy "gn photos admin edit" on storage.objects for all to authenticated
  using (bucket_id = 'gn-photos' and public.gn_admin_edit(((storage.foldername(name))[1])::uuid))
  with check (bucket_id = 'gn-photos' and public.gn_admin_edit(((storage.foldername(name))[1])::uuid));

-- ▼ 대표님 계정을 관리자로 (골드로그에 회원가입·메일 인증 뒤, 이메일만 바꿔서 이 한 줄 실행)
-- insert into public.gn_admins (user_id) select id from auth.users where email = '대표님이메일@example.com' on conflict do nothing;
