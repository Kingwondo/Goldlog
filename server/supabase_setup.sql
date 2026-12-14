-- 골드노트 서버 설정 (Supabase SQL Editor에 통째로 붙여 넣고 Run. 여러 번 실행해도 됨)
-- 원칙: 회원 데이터는 회원 본인만. 관리자(운영자)는 회원 목록·기간·정지·탈퇴만.
--       관리자가 회원 데이터를 보려면 회원이 "열람 허락"을 눌러야 하고, 정해진 시간 동안 읽기만 가능.

-- 1) 회원 장부 데이터
create table if not exists public.gn_data (
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  store      text not null default 'main',
  k          text not null,
  v          text not null,
  updated_at timestamptz not null default now(),
  primary key (user_id, store, k)
);

-- 2) 관리자 명단 (대표님 계정만. 맨 아래 안내대로 한 번 넣기)
create table if not exists public.gn_admins (
  user_id uuid primary key references auth.users(id) on delete cascade
);

-- 3) 회원 목록 (가입하면 자동으로 한 줄 생김)
create table if not exists public.gn_members (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  shop       text not null default '',
  email      text not null default '',
  created_at timestamptz not null default now(),
  until      timestamptz,               -- 사용 기한. 비어 있으면 무제한
  banned     boolean not null default false
);

-- 4) 열람 요청
create table if not exists public.gn_access (
  id           bigint generated always as identity primary key,
  member       uuid not null references auth.users(id) on delete cascade,
  reason       text not null default '',
  hours        int  not null default 24,
  status       text not null default 'pending' check (status in ('pending','approved','denied','revoked','ended')),
  requested_at timestamptz not null default now(),
  answered_at  timestamptz,
  expires_at   timestamptz,            -- 비어 있으면 회원·관리자가 취소할 때까지 계속
  can_edit     boolean not null default false  -- 허락하면 관리자도 고칠 수 있음 (바꾼 내역은 gn_audit에 남음)
);
alter table public.gn_access add column if not exists can_edit boolean not null default false;

-- 5) 관리자가 회원 장부를 고친 기록 (회원이 앱에서 확인)
create table if not exists public.gn_audit (
  id      bigint generated always as identity primary key,
  member  uuid not null references auth.users(id) on delete cascade,
  admin   uuid,
  k       text not null,
  at      timestamptz not null default now()
);

-- 도우미 함수
create or replace function public.gn_is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.gn_admins where user_id = auth.uid())
$$;

create or replace function public.gn_active(u uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select not banned and (until is null or until > now()) from public.gn_members where user_id = u), true)
$$;

create or replace function public.gn_can_view(u uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.gn_is_admin() and exists (
    select 1 from public.gn_access
    where member = u and status = 'approved' and (expires_at is null or expires_at > now()))
$$;

create or replace function public.gn_can_edit(u uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.gn_is_admin() and exists (
    select 1 from public.gn_access
    where member = u and status = 'approved' and can_edit and (expires_at is null or expires_at > now()))
$$;

-- 가입하면 회원 목록에 자동 추가
create or replace function public.gn_on_signup() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.gn_members (user_id, shop, email)
  values (new.id, coalesce(new.raw_user_meta_data->>'shop',''), coalesce(new.email,''))
  on conflict (user_id) do nothing;
  return new;
end $$;
drop trigger if exists gn_on_signup on auth.users;
create trigger gn_on_signup after insert on auth.users
  for each row execute function public.gn_on_signup();
-- 이미 가입한 사람도 목록에 넣기
insert into public.gn_members (user_id, shop, email)
select id, coalesce(raw_user_meta_data->>'shop',''), coalesce(email,'') from auth.users
on conflict (user_id) do nothing;

-- 관리자가 고치면 자동 기록
create or replace function public.gn_on_admin_edit() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and auth.uid() <> coalesce(new.user_id, old.user_id) then
    insert into public.gn_audit (member, admin, k) values (coalesce(new.user_id, old.user_id), auth.uid(), coalesce(new.k, old.k));
  end if;
  return coalesce(new, old);
end $$;
drop trigger if exists gn_on_admin_edit on public.gn_data;
create trigger gn_on_admin_edit after insert or update or delete on public.gn_data
  for each row execute function public.gn_on_admin_edit();

-- 보안 규칙(RLS)
alter table public.gn_data    enable row level security;
alter table public.gn_admins  enable row level security;
alter table public.gn_members enable row level security;
alter table public.gn_access  enable row level security;
alter table public.gn_audit   enable row level security;
drop policy if exists "audit read" on public.gn_audit;
create policy "audit read" on public.gn_audit for select to authenticated
  using (member = auth.uid() or public.gn_is_admin());

drop policy if exists "own rows" on public.gn_data;
drop policy if exists "own rw" on public.gn_data;
create policy "own rw" on public.gn_data for all to authenticated
  using (user_id = auth.uid() and public.gn_active(auth.uid()))
  with check (user_id = auth.uid() and public.gn_active(auth.uid()));
drop policy if exists "admin view with ok" on public.gn_data;
create policy "admin view with ok" on public.gn_data for select to authenticated
  using (public.gn_can_view(user_id));

drop policy if exists "admin edit with ok" on public.gn_data;
create policy "admin edit with ok" on public.gn_data for all to authenticated
  using (public.gn_can_edit(user_id)) with check (public.gn_can_edit(user_id));

drop policy if exists "admin self" on public.gn_admins;
create policy "admin self" on public.gn_admins for select to authenticated using (user_id = auth.uid());

drop policy if exists "member self or admin" on public.gn_members;
create policy "member self or admin" on public.gn_members for select to authenticated
  using (user_id = auth.uid() or public.gn_is_admin());
-- 목록 수정(기간·정지)은 아래 관리자 함수로만

drop policy if exists "access read" on public.gn_access;
create policy "access read" on public.gn_access for select to authenticated
  using (member = auth.uid() or public.gn_is_admin());
-- 요청·답변은 아래 함수로만

-- 관리자 함수
create or replace function public.gn_admin_set(p_member uuid, p_until timestamptz, p_unlimited boolean, p_banned boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.gn_is_admin() then raise exception 'not admin'; end if;
  update public.gn_members set
    until  = case when p_unlimited then null else coalesce(p_until, until) end,
    banned = coalesce(p_banned, banned)
  where user_id = p_member;
end $$;

create or replace function public.gn_admin_remove(p_member uuid)
returns void language plpgsql security definer set search_path = public, auth as $$
begin
  if not public.gn_is_admin() then raise exception 'not admin'; end if;
  if p_member = auth.uid() then raise exception 'cannot remove self'; end if;
  delete from auth.users where id = p_member;   -- 장부 데이터·목록·요청도 함께 지워짐
end $$;

create or replace function public.gn_request_access(p_member uuid, p_reason text, p_hours int)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.gn_is_admin() then raise exception 'not admin'; end if;
  update public.gn_access set status = 'ended' where member = p_member and status = 'pending';
  insert into public.gn_access (member, reason, hours)
  values (p_member, left(coalesce(p_reason,''), 200), greatest(1, least(coalesce(p_hours,24), 168)));
end $$;

-- 회원 함수: 허락 / 거절 / 철회
create or replace function public.gn_answer_access(p_id bigint, p_ok boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  update public.gn_access set
    status = case when p_ok then 'approved' else 'denied' end,
    can_edit = p_ok,
    answered_at = now(),
    expires_at = null
  where id = p_id and member = auth.uid() and status = 'pending';
end $$;

create or replace function public.gn_revoke_access(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  update public.gn_access set status = 'revoked', expires_at = now()
  where id = p_id and member = auth.uid() and status in ('approved','pending');
end $$;

-- 관리자가 스스로 열람 끝내기
create or replace function public.gn_admin_end_access(p_member uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.gn_is_admin() then raise exception 'not admin'; end if;
  update public.gn_access set status = 'ended', expires_at = now()
  where member = p_member and status in ('approved','pending');
end $$;

-- 아이디(이메일) 찾기: 가입 때 넣은 휴대폰 번호로 가려진 이메일만 알려 줌 (예: ab***@gmail.com)
create or replace function public.gn_find_email(p_phone text)
returns text language sql security definer set search_path = public, auth as $$
  select left(split_part(email,'@',1), least(2, greatest(1, length(split_part(email,'@',1)) - 1))) || '***@' || split_part(email,'@',2)
  from auth.users
  where regexp_replace(coalesce(raw_user_meta_data->>'phone',''), '[^0-9]', '', 'g')
      = regexp_replace(coalesce(p_phone,''), '[^0-9]', '', 'g')
    and length(regexp_replace(coalesce(p_phone,''), '[^0-9]', '', 'g')) >= 10
  order by created_at limit 1;
$$;

revoke all on function public.gn_admin_set(uuid,timestamptz,boolean,boolean), public.gn_admin_remove(uuid),
  public.gn_request_access(uuid,text,int), public.gn_answer_access(bigint,boolean), public.gn_revoke_access(bigint),
  public.gn_admin_end_access(uuid), public.gn_find_email(text) from public;
grant execute on function public.gn_admin_set(uuid,timestamptz,boolean,boolean), public.gn_admin_remove(uuid),
  public.gn_request_access(uuid,text,int), public.gn_answer_access(bigint,boolean), public.gn_revoke_access(bigint),
  public.gn_admin_end_access(uuid) to authenticated;
grant execute on function public.gn_find_email(text) to anon, authenticated;

-- 접근 권한 (명시). 로그인한 회원만 표에 접근하고, 실제로 무엇을 보는지는 위 RLS가 정함
grant usage on schema public to anon, authenticated;
revoke all on public.gn_data, public.gn_admins, public.gn_members, public.gn_access, public.gn_audit from anon;
grant select, insert, update, delete on public.gn_data to authenticated;
grant select on public.gn_admins, public.gn_members, public.gn_access, public.gn_audit to authenticated;

-- 사진: 비공개 보관함. 회원 본인 폴더만, 관리자는 허락받은 동안 보기만
insert into storage.buckets (id, name, public)
values ('gn-photos', 'gn-photos', false)
on conflict (id) do nothing;

drop policy if exists "gn photos own" on storage.objects;
create policy "gn photos own" on storage.objects for all to authenticated
  using (bucket_id = 'gn-photos' and (storage.foldername(name))[1] = auth.uid()::text and public.gn_active(auth.uid()))
  with check (bucket_id = 'gn-photos' and (storage.foldername(name))[1] = auth.uid()::text and public.gn_active(auth.uid()));
drop policy if exists "gn photos admin view" on storage.objects;
create policy "gn photos admin view" on storage.objects for select to authenticated
  using (bucket_id = 'gn-photos' and public.gn_can_view(((storage.foldername(name))[1])::uuid));
drop policy if exists "gn photos admin edit" on storage.objects;
create policy "gn photos admin edit" on storage.objects for all to authenticated
  using (bucket_id = 'gn-photos' and public.gn_can_edit(((storage.foldername(name))[1])::uuid))
  with check (bucket_id = 'gn-photos' and public.gn_can_edit(((storage.foldername(name))[1])::uuid));

-- ▼ 대표님 계정을 관리자로 (대표님이 골드노트에 먼저 회원가입한 뒤, 이메일을 바꿔서 이 한 줄만 실행)
-- insert into public.gn_admins (user_id) select id from auth.users where email = '대표님이메일@example.com' on conflict do nothing;
