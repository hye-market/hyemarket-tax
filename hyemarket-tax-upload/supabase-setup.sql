-- 판매허브 세무 : 로그인 · 직원 권한 · 공유 장부 · 영수증
create table if not exists public.hub_members (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  login_id   text unique not null,
  name       text,
  role       text not null check (role in ('owner','staff')),
  menus      text[] not null default '{}',
  created_at timestamptz not null default now()
);
create table if not exists public.hub_docs (
  id         text primary key,
  body       jsonb not null,
  updated_by uuid,
  updated_at timestamptz not null default now()
);
alter table public.hub_members enable row level security;
alter table public.hub_docs    enable row level security;

create or replace function public.hub_role() returns text
language sql stable security definer set search_path = public as $$
  select role from public.hub_members where user_id = auth.uid()
$$;
grant execute on function public.hub_role() to authenticated;

drop policy if exists "hub members read"   on public.hub_members;
drop policy if exists "hub members update" on public.hub_members;
create policy "hub members read"   on public.hub_members for select to authenticated using (user_id = auth.uid() or public.hub_role() = 'owner');
create policy "hub members update" on public.hub_members for update to authenticated using (public.hub_role() = 'owner') with check (public.hub_role() = 'owner');

drop policy if exists "hub docs read"   on public.hub_docs;
drop policy if exists "hub docs insert" on public.hub_docs;
drop policy if exists "hub docs update" on public.hub_docs;
drop policy if exists "hub docs delete" on public.hub_docs;
create policy "hub docs read"   on public.hub_docs for select to authenticated using (public.hub_role() is not null);
create policy "hub docs insert" on public.hub_docs for insert to authenticated with check (public.hub_role() is not null and (id <> 'settings' or public.hub_role() = 'owner'));
create policy "hub docs update" on public.hub_docs for update to authenticated
  using (public.hub_role() is not null and (id <> 'settings' or public.hub_role() = 'owner'))
  with check (public.hub_role() is not null and (id <> 'settings' or public.hub_role() = 'owner'));
create policy "hub docs delete" on public.hub_docs for delete to authenticated using (public.hub_role() is not null and (id <> 'settings' or public.hub_role() = 'owner'));

-- 처음 한 번: 관리자가 있는지
create or replace function public.hub_has_owner() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.hub_members where role = 'owner')
$$;
grant execute on function public.hub_has_owner() to anon, authenticated;

-- 관리자 등록은 hub-admin 서버 함수(bootstrap)가 처리해요

-- 실시간 공유 (관리자·직원 화면 자동 갱신)
do $$ begin
  alter publication supabase_realtime add table public.hub_docs;
exception when duplicate_object then null; end $$;

-- 영수증 사진 (비공개 버킷)
insert into storage.buckets (id, name, public) values ('receipts', 'receipts', false) on conflict (id) do nothing;
drop policy if exists "hub receipts read"   on storage.objects;
drop policy if exists "hub receipts insert" on storage.objects;
drop policy if exists "hub receipts delete" on storage.objects;
create policy "hub receipts read"   on storage.objects for select to authenticated using (bucket_id = 'receipts' and public.hub_role() is not null);
create policy "hub receipts insert" on storage.objects for insert to authenticated with check (bucket_id = 'receipts' and public.hub_role() is not null);
create policy "hub receipts delete" on storage.objects for delete to authenticated using (bucket_id = 'receipts' and public.hub_role() = 'owner');

create or replace function public.hub_receipts_usage() returns table(files bigint, bytes bigint)
language sql stable security definer set search_path = public, storage as $$
  select count(*)::bigint, coalesce(sum((metadata->>'size')::bigint), 0)::bigint from storage.objects where bucket_id = 'receipts'
$$;
grant execute on function public.hub_receipts_usage() to authenticated;
