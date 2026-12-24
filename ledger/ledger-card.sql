-- ═══════════════════════════════════════════════════════════════
--  카드 문자·알림 → 가계부 지출 자동 입력 (hyemarket-tax 서버 = 판매허브 가계부, 혜마켓 장부)
--  · 폰이 카드 문자를 연결 주소(열쇠)로 보내면 → edge function ledger-card → ledger_card_in → 그 업체 가계부 지출 한 줄
--  · 문자 원문은 저장하지 않아요 (날짜·시각·금액·가맹점·카드 이름만)
--  · 같은 결제가 문자·앱 알림으로 두 번 와도 한 번만, 승인취소는 원래 줄을 지우거나 줄여요
--  · 여러 번 실행해도 안전 (추가만). 직접 고치지 말고 vendor-order-pro sql/ledger-card.sql 을 고친 뒤 scripts/card_sms.py --sql 로 다시 만들어요
-- ═══════════════════════════════════════════════════════════════
-- 카드 자동 표시(source = 'card') 허용
alter table public.ledger drop constraint if exists ledger_source_check;
alter table public.ledger add constraint ledger_source_check check (source in ('manual', 'order', 'fixed', 'card'));
create or replace function public._ledger_card_who() returns text language sql stable security definer set search_path to 'public' as $$
  select case when public.hub_role() is not null then 'hub' end
$$;
revoke execute on function public._ledger_card_who() from public, anon, authenticated;

create table if not exists public.ledger_card_keys (
  shop_id text primary key,
  key text not null unique, only_text text not null default '',
  n integer not null default 0, last_at timestamptz, last_note text not null default '', created_at timestamptz not null default now());
create table if not exists public.ledger_card_log (
  id bigint generated always as identity primary key,
  shop_id text not null,
  at timestamptz not null default now(), d date not null, hm text not null default '', amount bigint not null,
  vendor text not null default '', cancel boolean not null default false, ledger_id uuid);
create index if not exists ledger_card_log_find on public.ledger_card_log (shop_id, amount, d);
-- 표는 아래 함수로만 써요 (직접 읽기·쓰기 막음)
alter table public.ledger_card_keys enable row level security;
alter table public.ledger_card_log enable row level security;
revoke all on public.ledger_card_keys, public.ledger_card_log from anon, authenticated;

-- 가맹점 이름이 같은 곳인지 (문자와 앱 알림은 이름이 조금 달라요 → 앞 3글자)
create or replace function public._card_same(a text, b text) returns boolean language sql immutable set search_path to 'public' as $$
  select coalesce(a, '') = '' or coalesce(b, '') = ''
      or left(regexp_replace(lower(a), '\s|\(주\)|주식회사', '', 'g'), 3) = left(regexp_replace(lower(b), '\s|\(주\)|주식회사', '', 'g'), 3)
$$;

-- 한 건 넣기 (자동·붙여넣기 공용). 돌려주는 값: {r: added|dup|canceled|nocancel, note}
create or replace function public._ledger_card_add(p_shop text, r jsonb, p_auto boolean) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare v_d date := (r->>'d')::date; v_hm text := coalesce(r->>'hm', ''); v_amt bigint := (r->>'amount')::bigint;
  v_v text := left(btrim(coalesce(r->>'vendor', '')), 40); v_card text := left(btrim(coalesce(r->>'card', '')), 20);
  v_can boolean := coalesce((r->>'cancel')::boolean, false); v_cat text; v_id uuid; o record; w text;
begin
  if v_amt is null or v_amt <= 0 or v_amt > 1000000000 or v_d is null or v_d < current_date - 800 or v_d > current_date + 3 then
    raise exception 'bad_row'; end if;
  if v_hm !~ '^([01]\d|2[0-3]):[0-5]\d$' then v_hm := ''; end if;
  w := coalesce(nullif(v_v, ''), '가맹점 모름') || ' ' || to_char(v_amt, 'FM999,999,999,999') || '원';
  perform pg_advisory_xact_lock(hashtextextended('ledger_card:' || p_shop, 0));   -- 문자·알림이 동시에 와도 하나씩
  if exists (select 1 from public.ledger_card_log l
     where l.shop_id = p_shop and l.amount = v_amt and l.cancel = v_can and public._card_same(l.vendor, v_v)
       and ((l.hm <> '' and v_hm <> '' and l.hm = v_hm and l.d = v_d)
         or ((l.hm = '' or v_hm = '') and l.d = v_d and (l.at > now() - interval '5 minutes' or not p_auto)))
       and (p_auto or v_can or exists (select 1 from public.ledger g where g.id = l.ledger_id))) then
    return jsonb_build_object('r', 'dup', 'note', w || ' · 이미 들어 있어요');
  end if;
  if v_can then
    select g.id, g.amount into o from public.ledger g
     where g.source = 'card' and g.kind = 'out' and g.d between v_d - 120 and v_d + 1 and g.amount >= v_amt
       and (g.amount = v_amt or (v_v <> '' and g.vendor <> '')) and public._card_same(g.vendor, v_v)
     order by (g.amount = v_amt) desc, g.d desc, g.created_at desc limit 1;
    if not found then
      insert into public.ledger_card_log (shop_id, d, hm, amount, vendor, cancel) values (p_shop, v_d, v_hm, v_amt, v_v, true);
      return jsonb_build_object('r', 'nocancel', 'note', w || ' 취소 · 원래 결제가 가계부에 없어서 그대로 뒀어요');
    end if;
    if o.amount = v_amt then delete from public.ledger where id = o.id;
    else update public.ledger set amount = amount - v_amt, memo = left(memo || ' · 부분취소 ' || to_char(v_amt, 'FM999,999,999,999'), 200) where id = o.id; end if;
    insert into public.ledger_card_log (shop_id, d, hm, amount, vendor, cancel, ledger_id) values (p_shop, v_d, v_hm, v_amt, v_v, true, o.id);
    return jsonb_build_object('r', 'canceled', 'note', w || ' 취소 · 가계부에서 뺐어요');
  end if;
  -- 항목: 화면에서 고른 것 → 같은 가맹점에 지난번 쓴 항목 → 가맹점 이름으로 짐작
  v_cat := nullif(left(btrim(coalesce(r->>'pick', '')), 40), '');
  if v_cat is null and v_v <> '' then
    select g.cat into v_cat from public.ledger g where g.source = 'card' and g.kind = 'out' and g.vendor = v_v order by g.created_at desc limit 1;
  end if;
  v_cat := coalesce(v_cat, nullif(left(btrim(coalesce(r->>'cat', '')), 40), ''), '기타');
  insert into public.ledger (d, kind, cat, amount, memo, proof, vendor, source, created_by)
  values (v_d, 'out', v_cat, v_amt, concat_ws(' · ', nullif(v_v, ''), nullif(v_card, ''), nullif(v_hm, '')), '카드', v_v, 'card', auth.uid()) returning id into v_id;
  insert into public.ledger_card_log (shop_id, d, hm, amount, vendor, ledger_id) values (p_shop, v_d, v_hm, v_amt, v_v, v_id);
  delete from public.ledger_card_log where shop_id = p_shop and at < now() - interval '400 days';
  return jsonb_build_object('r', 'added', 'note', w || ' · ' || v_cat, 'id', v_id);
end $$;

-- 화면: 내 연결 상태 / 주소 만들기·바꾸기·끄기·받을 카드 고르기
create or replace function public.ledger_card_me() returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare s text := public._ledger_card_who();
begin
  if s is null then raise exception 'not_signed_in'; end if;
  return coalesce((select jsonb_build_object('key', k.key, 'only', k.only_text, 'n', k.n, 'last_at', k.last_at, 'last_note', k.last_note)
                     from public.ledger_card_keys k where k.shop_id = s), '{}'::jsonb);
end $$;
create or replace function public.ledger_card_set(p_do text, p_only text default null) returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare s text := public._ledger_card_who(); k text := 'lc' || replace(gen_random_uuid()::text, '-', '') || left(replace(gen_random_uuid()::text, '-', ''), 8);
begin
  if s is null then raise exception 'not_signed_in'; end if;
  if p_do = 'on' then insert into public.ledger_card_keys (shop_id, key) values (s, k) on conflict (shop_id) do nothing;
  elsif p_do = 'new' then insert into public.ledger_card_keys (shop_id, key) values (s, k) on conflict (shop_id) do update set key = excluded.key, last_at = null, last_note = '';
  elsif p_do = 'off' then delete from public.ledger_card_keys where shop_id = s;
  elsif p_do = 'only' then update public.ledger_card_keys set only_text = left(btrim(coalesce(p_only, '')), 100) where shop_id = s;
  else raise exception 'bad_do'; end if;
  return public.ledger_card_me();
end $$;
-- 화면: 붙여 넣은 문자 넣기
create or replace function public.ledger_card_paste(p_rows jsonb) returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare s text := public._ledger_card_who(); x jsonb; out jsonb := '[]'::jsonb;
begin
  if s is null then raise exception 'not_signed_in'; end if;
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) > 200 then raise exception 'bad_rows'; end if;
  for x in select value from jsonb_array_elements(p_rows) with ordinality t(value, i) order by coalesce((value->>'cancel')::boolean, false), i loop
    out := out || public._ledger_card_add(s, x, false); end loop;
  return out;
end $$;
-- 서버(edge function)만: 열쇠로 업체를 찾아 넣기. p_row = null 이면 넣지 않고 「받았어요」 기록만
create or replace function public.ledger_card_in(p_key text, p_row jsonb, p_text text, p_note text default '') returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare k record; res jsonb; f text; hit boolean := false;
begin
  if coalesce(p_key, '') !~ '^lc[0-9a-f]{40}$' then return null; end if;
  select c.shop_id, c.only_text, c.last_note into k from public.ledger_card_keys c where c.key = p_key;
  if not found then return null; end if;
  if p_row is not null and k.only_text <> '' then
    foreach f in array regexp_split_to_array(k.only_text, '\s*,\s*') loop if f <> '' and position(f in coalesce(p_text, '')) > 0 then hit := true; end if; end loop;
    if not hit then res := jsonb_build_object('r', 'other', 'note', '고른 카드가 아니라서 넘겼어요'); end if;
  end if;
  if res is null then
    res := case when p_row is null then jsonb_build_object('r', 'skip', 'note', left(coalesce(p_note, ''), 60)) else public._ledger_card_add(k.shop_id, p_row, true) end;
  end if;
  -- 같은 결제가 두 번 온 것은 화면에 「넣었어요」가 남게 기록을 덮지 않아요
  update public.ledger_card_keys set last_at = now(), n = n + (case when res->>'r' in ('added', 'canceled') then 1 else 0 end),
    last_note = case when res->>'r' = 'dup' and k.last_note <> '' then k.last_note else left(res->>'note', 120) end where key = p_key;
  return res;
end $$;

revoke execute on function public._card_same(text, text), public._ledger_card_add(text, jsonb, boolean), public.ledger_card_in(text, jsonb, text, text),
  public.ledger_card_me(), public.ledger_card_set(text, text), public.ledger_card_paste(jsonb) from public, anon, authenticated;
grant execute on function public.ledger_card_me(), public.ledger_card_set(text, text), public.ledger_card_paste(jsonb) to authenticated;
grant execute on function public.ledger_card_in(text, jsonb, text, text) to service_role;
notify pgrst, 'reload schema';
