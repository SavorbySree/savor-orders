-- Savor by Sree · stamp cards (app 2.9.5)
-- Run once in Supabase › SQL Editor. Safe to run again.
--
-- What it does
--   • a loyalty_cards table that only the owner (logged into the order app) can read or change
--   • three small functions the website may call:
--       loyalty_lookup(phone, pin)  – "My stamps" page: phone number, plus the PIN if the customer set one
--       loyalty_card(token)         – the customer's private link
--       loyalty_set_pin(token, pin) – a customer adds or changes their own 4-digit PIN (only from their private link)
--   The website never sees phone numbers, surnames, history or the PIN itself.

create extension if not exists pgcrypto with schema extensions;

create table if not exists public.loyalty_cards (
  id          text primary key,
  token       text not null unique,
  name        text not null,
  phone       text not null unique,
  pin_hash    text,
  stamps      int  not null default 0 check (stamps >= 0),
  rewards     int  not null default 0 check (rewards >= 0),
  history     jsonb not null default '[]'::jsonb,
  pin_fails   int  not null default 0,
  locked_until timestamptz,
  created_at  timestamptz not null default now()
);

alter table public.loyalty_cards enable row level security;
revoke all on public.loyalty_cards from anon;
drop policy if exists "owner manages stamp cards" on public.loyalty_cards;
create policy "owner manages stamp cards" on public.loyalty_cards
  for all to authenticated using (public.is_owner()) with check (public.is_owner());

-- Same phone format as the app: 087 123 4567 -> 353871234567
create or replace function public.loyalty_norm_phone(p text) returns text
language sql immutable set search_path = public as $$
  select case
    when d like '00%' then substr(d, 3)
    when d like '0%'  then '353' || substr(d, 2)
    when length(d) <= 9 and d like '8%' then '353' || d
    else d end
  from (select regexp_replace(coalesce(p, ''), '\D', '', 'g') as d) x
$$;

create or replace function public.loyalty_cards_tidy() returns trigger
language plpgsql set search_path = public as $$
begin
  new.phone := public.loyalty_norm_phone(new.phone);
  if new.phone = '' then raise exception 'phone number needed'; end if;
  return new;
end $$;
drop trigger if exists loyalty_cards_tidy on public.loyalty_cards;
create trigger loyalty_cards_tidy before insert or update of phone on public.loyalty_cards
  for each row execute function public.loyalty_cards_tidy();

-- What the website is allowed to show: first name, stamps, the rules
create or replace function public.loyalty_public(c public.loyalty_cards) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'found', true,
    'name', split_part(trim(c.name), ' ', 1),
    'stamps', c.stamps,
    'rewards', c.rewards,
    'pin', c.pin_hash is not null,
    'need', coalesce((r.v->>'need')::int, 5),
    'cap',  coalesce((r.v->>'cap')::numeric, 5),
    'last', (select max(e->>'at') from jsonb_array_elements(c.history) e where e->>'k' = 'stamp'))
  from (select coalesce((select value::jsonb from public.settings where key = 'loyalty'), '{}'::jsonb) as v) r
$$;

create or replace function public.loyalty_lookup(p_phone text, p_pin text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare c public.loyalty_cards;
begin
  select * into c from public.loyalty_cards where phone = public.loyalty_norm_phone(p_phone);
  if not found then perform pg_sleep(0.4); return jsonb_build_object('found', false); end if;
  if c.pin_hash is null then return public.loyalty_public(c); end if;
  if c.locked_until is not null and c.locked_until > now() then
    return jsonb_build_object('found', true, 'needPin', true, 'locked', true);
  end if;
  if coalesce(p_pin, '') = '' then return jsonb_build_object('found', true, 'needPin', true); end if;
  if extensions.crypt(p_pin, c.pin_hash) <> c.pin_hash then
    update public.loyalty_cards set
      pin_fails    = case when pin_fails + 1 >= 5 then 0 else pin_fails + 1 end,
      locked_until = case when pin_fails + 1 >= 5 then now() + interval '15 minutes' else null end
    where id = c.id;
    perform pg_sleep(0.4);
    return jsonb_build_object('found', true, 'needPin', true, 'wrong', true);
  end if;
  update public.loyalty_cards set pin_fails = 0, locked_until = null where id = c.id;
  return public.loyalty_public(c) || jsonb_build_object('token', c.token);
end $$;

create or replace function public.loyalty_card(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c public.loyalty_cards;
begin
  if coalesce(length(p_token), 0) < 24 then return jsonb_build_object('found', false); end if;
  select * into c from public.loyalty_cards where token = p_token;
  if not found then return jsonb_build_object('found', false); end if;
  return public.loyalty_public(c) || jsonb_build_object('token', c.token);
end $$;

create or replace function public.loyalty_set_pin(p_token text, p_pin text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  if coalesce(p_pin, '') !~ '^\d{4}$' or coalesce(length(p_token), 0) < 24 then return jsonb_build_object('ok', false); end if;
  update public.loyalty_cards
     set pin_hash = extensions.crypt(p_pin, extensions.gen_salt('bf')), pin_fails = 0, locked_until = null
   where token = p_token;
  return jsonb_build_object('ok', found);
end $$;

revoke all on function public.loyalty_public(public.loyalty_cards) from public, anon, authenticated;
revoke all on function public.loyalty_lookup(text, text)  from public;
revoke all on function public.loyalty_card(text)          from public;
revoke all on function public.loyalty_set_pin(text, text) from public;
grant execute on function public.loyalty_lookup(text, text)  to anon, authenticated;
grant execute on function public.loyalty_card(text)          to anon, authenticated;
grant execute on function public.loyalty_set_pin(text, text) to anon, authenticated;
