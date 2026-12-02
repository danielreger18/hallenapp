-- Hallen-App: Datenbank-Schema mit Zugriffsregeln (Row Level Security)
-- Ausführen: Supabase-Projekt > SQL Editor > New query > alles einfügen > Run.
-- Das Skript ist für ein leeres Projekt gedacht.
--
-- Rollen:
--   Verwalter (Onkel): echtes Konto mit E-Mail. Wird nach seiner Registrierung
--                      einmalig per SQL freigeschaltet (siehe ganz unten).
--   Teilnehmer:        anonyme Anmeldung (Gerät) + Einladungscode + Name.
--   Helfer:            Teilnehmer mit Häkchen "darf Warteliste sehen".
--
-- Grundsatz: Alle Tabellen haben RLS. Ohne passende Regel sieht niemand etwas.
-- Teilnehmer schreiben nie direkt in Tabellen, sondern nur über geprüfte Funktionen.

create extension if not exists pgcrypto;

-- ---------- Tabellen ----------
create table public.admins (
  user_id uuid primary key references auth.users(id) on delete cascade
);

create table public.settings (
  id int primary key default 1 check (id = 1),
  price numeric(8,2) not null default 2,
  flat_price numeric(8,2) not null default 30,
  flat_from date not null default '2026-11-30',
  flat_until date not null default '2026-12-31',
  max_players int not null default 18 check (max_players between 1 and 99),
  start_time time not null default '20:00',
  end_time time not null default '22:00',
  anchor date not null default '2026-11-30',          -- Montag mit Fußball
  loc_mo text not null default 'Isengarten-Halle',
  loc_di text not null default 'Wiedenhof-Halle',
  invite_code text not null default encode(gen_random_bytes(9), 'hex')
);
insert into public.settings default values;

create table public.members (
  id uuid primary key default gen_random_uuid(),
  user_id uuid unique references auth.users(id) on delete set null,
  name text not null check (char_length(trim(name)) between 1 and 30),
  active boolean not null default true,
  helper boolean not null default false,
  created_at timestamptz not null default now()
);
create unique index members_name_active on public.members (lower(trim(name))) where active;

-- Tarif getrennt, damit andere Teilnehmer ihn nicht sehen
create table public.member_plans (
  member_id uuid primary key references public.members(id) on delete cascade,
  flat_amount numeric(8,2) not null,
  flat_from date not null,
  flat_until date not null
);

create table public.extra_sessions (
  id uuid primary key default gen_random_uuid(),
  day date not null,
  start_time time not null,
  end_time time not null check (end_time > start_time),
  sport text not null check (sport in ('Fußball','Volleyball')),
  loc text not null check (char_length(loc) <= 60)
);

-- Schlüssel eines Termins: Datum (YYYY-MM-DD) für Regeltermine, sonst 'x' || uuid
create table public.session_overrides (
  session_key text primary key,
  cancelled boolean not null default false,
  sport text check (sport in ('Fußball','Volleyball')),
  loc text check (char_length(loc) <= 60)
);

create table public.signups (
  id bigint generated always as identity,
  session_key text not null,
  member_id uuid not null references public.members(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (session_key, member_id)
);

create table public.attendance (
  session_key text not null,
  member_id uuid not null references public.members(id) on delete cascade,
  self_checked boolean not null default false,
  admin_override boolean,                 -- null = keine Korrektur
  price numeric(8,2) not null,            -- Preis zum Zeitpunkt der Erfassung
  primary key (session_key, member_id)
);

create table public.payments (
  id uuid primary key default gen_random_uuid(),
  member_id uuid not null references public.members(id),
  amount numeric(10,2) not null check (amount > 0),
  day date not null default current_date,
  note text check (char_length(note) <= 100)
);

create table public.incomes (
  id uuid primary key default gen_random_uuid(),
  day date not null,
  amount numeric(10,2) not null check (amount > 0),
  label text not null check (char_length(label) <= 60),
  category text not null default 'Sonstige Einnahme',
  receipt text check (receipt is null or char_length(receipt) < 400000)                           -- verkleinertes Foto als data-URL
);

create table public.expenses (
  id uuid primary key default gen_random_uuid(),
  day date not null,                      -- Zahltag; in der Zukunft = geplant
  amount numeric(10,2) not null check (amount > 0),
  label text not null check (char_length(label) <= 60),
  category text not null check (category in ('Hallenmiete','Material','Sonstiges')),
  monthly boolean not null default false,
  end_day date,
  receipt text check (receipt is null or char_length(receipt) < 400000)
);

-- ---------- Hilfsfunktionen ----------
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as
$$ select exists (select 1 from admins where user_id = auth.uid()) $$;

create or replace function public.my_member_id() returns uuid
language sql stable security definer set search_path = public as
$$ select id from members where user_id = auth.uid() and active $$;

create or replace function public.is_helper() returns boolean
language sql stable security definer set search_path = public as
$$ select coalesce((select helper from members where user_id = auth.uid() and active), false) $$;

create or replace function public.is_member_or_admin() returns boolean
language sql stable security definer set search_path = public as
$$ select public.is_admin() or public.my_member_id() is not null $$;

create or replace function public.berlin_today() returns date
language sql stable as $$ select (now() at time zone 'Europe/Berlin')::date $$;

-- Datum eines Termins; null, wenn es den Termin nicht gibt
create or replace function public.session_day(k text) returns date
language plpgsql stable security definer set search_path = public as $$
declare d date; a date;
begin
  if k like 'x%' then
    if not public.is_member_or_admin() then return null; end if;
    select day into d from extra_sessions where id::text = substr(k, 2);
    return d;
  end if;
  begin d := k::date; exception when others then return null; end;
  if k <> to_char(d, 'YYYY-MM-DD') then return null; end if;   -- nur kanonische Schreibweise
  select anchor into a from settings where id = 1;
  if d < a or extract(isodow from d) not in (1, 2) then return null; end if;
  return d;
end $$;

-- Platz in der Liste (1 = erster); null wenn nicht eingetragen
create or replace function public.list_position(k text, m uuid) returns int
language sql stable security definer set search_path = public as $$
  select pos from (
    select member_id, row_number() over (order by created_at, id) as pos
    from signups where session_key = k
  ) t where member_id = m
$$;

-- ---------- RLS einschalten ----------
alter table public.admins enable row level security;
alter table public.settings enable row level security;
alter table public.members enable row level security;
alter table public.member_plans enable row level security;
alter table public.extra_sessions enable row level security;
alter table public.session_overrides enable row level security;
alter table public.signups enable row level security;
alter table public.attendance enable row level security;
alter table public.payments enable row level security;
alter table public.incomes enable row level security;
alter table public.expenses enable row level security;

-- Nicht angemeldete Besucher bekommen gar keinen Tabellenzugriff
revoke all on all tables in schema public from anon;

-- ---------- Regeln ----------
create policy admins_self on public.admins for select to authenticated using (user_id = auth.uid());

create policy settings_read on public.settings for select to authenticated using (public.is_member_or_admin());
create policy settings_admin on public.settings for update to authenticated using (public.is_admin()) with check (public.is_admin());

-- Namen und Helfer-Häkchen sehen alle Mitglieder (für Zusagen/Anwesenheit)
create policy members_read on public.members for select to authenticated using (public.is_member_or_admin());
create policy members_admin on public.members for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- Tarif: nur Verwalter und die Person selbst
create policy plans_read on public.member_plans for select to authenticated
  using (public.is_admin() or member_id = public.my_member_id());
create policy plans_admin on public.member_plans for all to authenticated using (public.is_admin()) with check (public.is_admin());

create policy extra_read on public.extra_sessions for select to authenticated using (public.is_member_or_admin());
create policy extra_admin on public.extra_sessions for all to authenticated using (public.is_admin()) with check (public.is_admin());

create policy ovr_read on public.session_overrides for select to authenticated using (public.is_member_or_admin());
create policy ovr_admin on public.session_overrides for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- Zusagen: Verwalter und Helfer sehen alles (inkl. Warteliste), andere nur ihre eigenen.
-- Die bestätigte Liste für alle liefert die Funktion roster().
create policy signups_read on public.signups for select to authenticated
  using (public.is_admin() or public.is_helper() or member_id = public.my_member_id());
create policy signups_admin on public.signups for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- Anwesenheit sehen alle Mitglieder; schreiben nur Verwalter (Teilnehmer über check_in)
create policy att_read on public.attendance for select to authenticated using (public.is_member_or_admin());
create policy att_admin on public.attendance for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- Geld: Zahlungen nur Verwalter + eigene; Einnahmen/Ausgaben nur Verwalter
create policy pay_read on public.payments for select to authenticated
  using (public.is_admin() or member_id = public.my_member_id());
create policy pay_admin on public.payments for all to authenticated using (public.is_admin()) with check (public.is_admin());
create policy inc_admin on public.incomes for all to authenticated using (public.is_admin()) with check (public.is_admin());
create policy exp_admin on public.expenses for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- ---------- Funktionen für Teilnehmer ----------
-- Beitritt über Einladungslink (Gerät ist anonym angemeldet)
create or replace function public.join_group(code text, display_name text) returns uuid
language plpgsql security definer set search_path = public as $$
declare mid uuid; n text := trim(display_name);
begin
  if auth.uid() is null then raise exception 'nicht angemeldet'; end if;
  if not exists (select 1 from settings where id = 1 and invite_code = code) then
    raise exception 'Einladungslink ungültig';
  end if;
  select id into mid from members where user_id = auth.uid();
  if mid is not null then return mid; end if;
  if char_length(n) not between 1 and 30 then raise exception 'Name ungültig'; end if;
  if exists (select 1 from members where active and lower(trim(name)) = lower(n)) then
    raise exception 'Name schon vergeben';
  end if;
  insert into members (user_id, name) values (auth.uid(), n) returning id into mid;
  return mid;
end $$;

-- Zusagen ("Ich komme"); ab Platz max_players+1 automatisch Warteliste
create or replace function public.sign_up(k text) returns int
language plpgsql security definer set search_path = public as $$
declare mid uuid := public.my_member_id(); d date := public.session_day(k);
begin
  if mid is null then raise exception 'kein Mitglied'; end if;
  perform pg_advisory_xact_lock(hashtext(k));
  if d is null or d < public.berlin_today() then raise exception 'Termin nicht verfügbar'; end if;
  if exists (select 1 from session_overrides where session_key = k and cancelled) then raise exception 'Termin abgesagt'; end if;
  insert into signups (session_key, member_id) values (k, mid) on conflict do nothing;
  return public.list_position(k, mid);
end $$;

-- Absagen; der Erste der Warteliste rückt automatisch nach (Reihenfolge = Zeitpunkt)
create or replace function public.withdraw(k text) returns void
language plpgsql security definer set search_path = public as $$
declare mid uuid := public.my_member_id(); d date := public.session_day(k);
begin
  if mid is null then raise exception 'kein Mitglied'; end if;
  perform pg_advisory_xact_lock(hashtext(k));
  if d is null or d < public.berlin_today() then raise exception 'Termin ist vorbei'; end if;
  if exists (select 1 from attendance where session_key = k and member_id = mid
             and coalesce(admin_override, self_checked)) then
    raise exception 'Du bist schon eingecheckt';
  end if;
  delete from signups where session_key = k and member_id = mid;
end $$;

-- "Ich bin da": nur am Termintag, nur mit bestätigtem Platz (oder freiem Platz)
create or replace function public.check_in(k text) returns void
language plpgsql security definer set search_path = public as $$
declare mid uuid := public.my_member_id(); d date := public.session_day(k);
        mx int; p numeric; pos int;
begin
  if mid is null then raise exception 'kein Mitglied'; end if;
  perform pg_advisory_xact_lock(hashtext(k));
  if d is null or d <> public.berlin_today() then raise exception '„Ich bin da“ geht nur am Termintag'; end if;
  if exists (select 1 from session_overrides where session_key = k and cancelled) then raise exception 'Termin abgesagt'; end if;
  select max_players, price into mx, p from settings where id = 1;
  pos := public.list_position(k, mid);
  if pos is null then
    insert into signups (session_key, member_id) values (k, mid);
    pos := public.list_position(k, mid);
  end if;
  if pos > mx then raise exception 'Du stehst auf der Warteliste'; end if;
  insert into attendance (session_key, member_id, self_checked, price) values (k, mid, true, p)
  on conflict (session_key, member_id) do update set self_checked = true;
end $$;

create or replace function public.check_out(k text) returns void
language plpgsql security definer set search_path = public as $$
declare mid uuid := public.my_member_id();
begin
  if mid is null then raise exception 'kein Mitglied'; end if;
  update attendance set self_checked = false
   where session_key = k and member_id = mid and admin_override is null
     and public.session_day(k) = public.berlin_today();
end $$;

-- Liste eines Termins für die Anzeige:
-- bestätigte Plätze für alle; Wartende nur für Verwalter/Helfer oder die Person selbst
create or replace function public.roster(k text)
returns table (member_id uuid, name text, pos int, waiting boolean)
language sql stable security definer set search_path = public as $$
  with s as (
    select su.member_id, m.name, row_number() over (order by su.created_at, su.id)::int as pos
    from signups su join members m on m.id = su.member_id
    where su.session_key = k
  ), mx as (select max_players from settings where id = 1)
  select s.member_id, s.name, s.pos, s.pos > mx.max_players
  from s, mx
  where public.is_member_or_admin()
    and (s.pos <= mx.max_players or public.is_admin() or public.is_helper()
         or s.member_id = public.my_member_id())
  order by s.pos
$$;

-- Anzahl Zusagen (ohne Namen der Warteliste) für die Terminübersicht
create or replace function public.session_counts(keys text[])
returns table (session_key text, total int)
language sql stable security definer set search_path = public as $$
  select su.session_key,
         case when public.is_admin() or public.is_helper() then count(*)::int
              else least(count(*)::int, (select max_players from settings where id = 1)) end
  from signups su
  where public.is_member_or_admin() and su.session_key = any(keys)
  group by su.session_key
$$;

-- Einladungscode nur für den Verwalter; neu erzeugen macht alte Links ungültig
create or replace function public.get_invite_code() returns text
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'nur Verwalter'; end if;
  return (select invite_code from settings where id = 1);
end $$;

create or replace function public.new_invite_code() returns text
language plpgsql security definer set search_path = public, extensions as $$
declare c text := encode(gen_random_bytes(9), 'hex');
begin
  if not public.is_admin() then raise exception 'nur Verwalter'; end if;
  update settings set invite_code = c where id = 1;
  return c;
end $$;

-- Funktionen nur für angemeldete Nutzer
revoke execute on all functions in schema public from anon, public;
grant execute on function public.join_group(text, text), public.sign_up(text), public.withdraw(text),
  public.check_in(text), public.check_out(text), public.roster(text), public.session_counts(text[]),
  public.is_admin(), public.my_member_id(), public.is_helper(), public.is_member_or_admin(),
  public.berlin_today(), public.session_day(text), public.get_invite_code(), public.new_invite_code()
  to authenticated;
-- list_position bleibt intern (verrät sonst Wartelisten-Plätze)
revoke execute on function public.list_position(text, uuid) from authenticated, anon, public;

-- Künftige Tabellen/Funktionen bekommen nicht automatisch Rechte
alter default privileges for role postgres in schema public revoke all on tables from anon;
alter default privileges for role postgres in schema public revoke execute on functions from anon, public;
revoke truncate on all tables in schema public from anon, authenticated;

-- Einladungscode und Konto-IDs nicht für Mitglieder lesbar (Spaltenrechte)
revoke select on public.settings from authenticated;
grant select (id, price, flat_price, flat_from, flat_until, max_players, start_time, end_time,
  anchor, loc_mo, loc_di) on public.settings to authenticated;
revoke select on public.members from authenticated;
grant select (id, name, active, helper, created_at) on public.members to authenticated;

-- ---------- Update 1 (bereits enthalten) ----------

alter table public.members add column if not exists claim_code text;
-- claim_code ist für Mitglieder nicht lesbar (Spaltenrechte aus dem Setup gelten weiter)

-- Verwalter: Code für eine Person erzeugen; trennt das alte Gerät
create or replace function public.make_claim_code(mid uuid) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare c text := upper(substr(encode(gen_random_bytes(6), 'hex'), 1, 8));
begin
  if not public.is_admin() then raise exception 'nur Verwalter'; end if;
  update members set claim_code = c, user_id = null where id = mid and active;
  if not found then raise exception 'Person nicht gefunden'; end if;
  return c;
end $$;

-- Teilnehmer: mit Code den eigenen Platz übernehmen
create or replace function public.claim_member(claim text) returns uuid
language plpgsql security definer set search_path = public as $$
declare mid uuid;
begin
  if auth.uid() is null then raise exception 'nicht angemeldet'; end if;
  if public.my_member_id() is not null then raise exception 'Dieses Gerät ist schon jemandem zugeordnet'; end if;
  update members set user_id = null where user_id = auth.uid();   -- alte, entfernte Zuordnung lösen
  update members set user_id = auth.uid(), claim_code = null
   where active and claim_code is not null and claim_code = upper(trim(claim))
  returning id into mid;
  if mid is null then raise exception 'Code ungültig'; end if;
  return mid;
end $$;

-- Beitritt: entfernte Personen klar abweisen
create or replace function public.join_group(code text, display_name text) returns uuid
language plpgsql security definer set search_path = public as $$
declare mid uuid; act boolean; n text := trim(display_name);
begin
  if auth.uid() is null then raise exception 'nicht angemeldet'; end if;
  if not exists (select 1 from settings where id = 1 and invite_code = code) then
    raise exception 'Einladungslink ungültig';
  end if;
  select id, active into mid, act from members where user_id = auth.uid();
  if mid is not null and act then return mid; end if;
  if mid is not null and not act then raise exception 'Du wurdest entfernt – bitte beim Verwalter melden'; end if;
  if char_length(n) not between 1 and 30 then raise exception 'Name ungültig'; end if;
  if exists (select 1 from members where active and lower(trim(name)) = lower(n)) then
    raise exception 'Name schon vergeben – falls du das bist: Geräte-Code beim Verwalter holen';
  end if;
  insert into members (user_id, name) values (auth.uid(), n) returning id into mid;
  return mid;
end $$;

-- Extra-Termin sicher löschen (alles in einer Transaktion, nicht wenn schon jemand da war)
create or replace function public.delete_extra(k text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'nur Verwalter'; end if;
  if exists (select 1 from attendance where session_key = k and coalesce(admin_override, self_checked)) then
    raise exception 'Es gibt schon Anwesenheiten – bitte absagen statt löschen';
  end if;
  delete from signups where session_key = k;
  delete from attendance where session_key = k;
  delete from session_overrides where session_key = k;
  delete from extra_sessions where id::text = substr(k, 2);
end $$;

revoke execute on function public.make_claim_code(uuid), public.claim_member(text), public.delete_extra(text) from anon, public;
grant execute on function public.make_claim_code(uuid), public.claim_member(text), public.delete_extra(text),
  public.join_group(text, text) to authenticated;

-- ---------- Update 2 (bereits enthalten) ----------

grant usage on schema public to authenticated;
grant select, insert, update, delete on all tables in schema public to authenticated;
grant usage, select on all sequences in schema public to authenticated;

-- Einladungscode, Geräte-Codes und Konto-IDs bleiben für Mitglieder unlesbar (nur ausgewählte Spalten)
revoke select on public.settings from authenticated;
grant select (id, price, flat_price, flat_from, flat_until, max_players, start_time, end_time,
  anchor, loc_mo, loc_di) on public.settings to authenticated;
revoke select on public.members from authenticated;
grant select (id, name, active, helper, created_at) on public.members to authenticated;

-- Nicht angemeldete Besucher weiterhin ohne Zugriff
revoke all on all tables in schema public from anon;

-- ---------- Update 3 (bereits enthalten) ----------
alter table public.members add column if not exists guardian_id uuid references public.members(id);
grant select (guardian_id) on public.members to authenticated;

-- Namen: Erwachsene weiterhin eindeutig; Mitkommende nur eindeutig je Teilnehmer
drop index if exists public.members_name_active;
create unique index if not exists members_name_active on public.members (lower(trim(name))) where active and guardian_id is null;
create unique index if not exists members_companion_name on public.members (guardian_id, lower(trim(name))) where active and guardian_id is not null;

-- Ich und meine aktiven Mitkommenden
create or replace function public.my_people() returns setof uuid
language sql stable security definer set search_path = public as $$
  select id from members where active and (id = public.my_member_id() or guardian_id = public.my_member_id())
$$;

-- Zum Lesen von Geld auch entfernte Mitkommende (damit offene Beträge sichtbar bleiben)
create or replace function public.my_people_all() returns setof uuid
language sql stable security definer set search_path = public as $$
  select id from members where public.my_member_id() is not null
    and (id = public.my_member_id() or guardian_id = public.my_member_id())
$$;

create or replace function public.can_act_for(who uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select who is not null and who in (select public.my_people())
$$;

-- Leserechte: eigene + Mitkommende
drop policy if exists plans_read on public.member_plans;
create policy plans_read on public.member_plans for select to authenticated
  using (public.is_admin() or member_id in (select public.my_people_all()));
drop policy if exists pay_read on public.payments;
create policy pay_read on public.payments for select to authenticated
  using (public.is_admin() or member_id in (select public.my_people_all()));
drop policy if exists signups_read on public.signups;
create policy signups_read on public.signups for select to authenticated
  using (public.is_admin() or public.is_helper() or member_id in (select public.my_people()));

-- Mitkommende verwalten
create or replace function public.add_companion(display_name text) returns uuid
language plpgsql security definer set search_path = public as $$
declare me uuid := public.my_member_id(); n text := trim(display_name); mid uuid;
begin
  if me is null then raise exception 'kein Mitglied'; end if;
  perform pg_advisory_xact_lock(hashtext(me::text));
  if exists (select 1 from members where id = me and guardian_id is not null) then raise exception 'nicht erlaubt'; end if;
  if char_length(n) not between 1 and 30 then raise exception 'Name ungültig'; end if;
  if (select count(*) from members where guardian_id = me and active) >= 6 then raise exception 'Höchstens 6 Mitkommende'; end if;
  insert into members (name, guardian_id) values (n, me) returning id into mid;
  return mid;
end $$;

create or replace function public.remove_companion(who uuid) returns void
language plpgsql security definer set search_path = public as $$
declare me uuid := public.my_member_id();
begin
  if me is null then raise exception 'kein Mitglied'; end if;
  update members set active = false where id = who and guardian_id = me;
  if not found then raise exception 'nicht erlaubt'; end if;
  delete from signups s where s.member_id = who
    and public.session_day(s.session_key) >= public.berlin_today()
    and not exists (select 1 from attendance a where a.session_key = s.session_key and a.member_id = who
                    and coalesce(a.admin_override, a.self_checked));
end $$;

-- Zusage / Absage / da für mich oder meine Mitkommenden
create or replace function public.sign_up(k text, who uuid) returns int
language plpgsql security definer set search_path = public as $$
declare d date := public.session_day(k);
begin
  if not public.can_act_for(who) then raise exception 'nicht erlaubt'; end if;
  perform pg_advisory_xact_lock(hashtext(k));
  if d is null or d < public.berlin_today() then raise exception 'Termin nicht verfügbar'; end if;
  if exists (select 1 from session_overrides where session_key = k and cancelled) then raise exception 'Termin abgesagt'; end if;
  insert into signups (session_key, member_id) values (k, who) on conflict do nothing;
  return public.list_position(k, who);
end $$;

create or replace function public.withdraw(k text, who uuid) returns void
language plpgsql security definer set search_path = public as $$
declare d date := public.session_day(k);
begin
  if not public.can_act_for(who) then raise exception 'nicht erlaubt'; end if;
  perform pg_advisory_xact_lock(hashtext(k));
  if d is null or d < public.berlin_today() then raise exception 'Termin ist vorbei'; end if;
  if exists (select 1 from attendance where session_key = k and member_id = who
             and coalesce(admin_override, self_checked)) then
    raise exception 'Schon als „da“ gemeldet';
  end if;
  delete from signups where session_key = k and member_id = who;
end $$;

create or replace function public.check_in(k text, who uuid) returns void
language plpgsql security definer set search_path = public as $$
declare d date := public.session_day(k); mx int; p numeric; pos int;
begin
  if not public.can_act_for(who) then raise exception 'nicht erlaubt'; end if;
  perform pg_advisory_xact_lock(hashtext(k));
  if d is null or d <> public.berlin_today() then raise exception '„Ich bin da“ geht nur am Termintag'; end if;
  if exists (select 1 from session_overrides where session_key = k and cancelled) then raise exception 'Termin abgesagt'; end if;
  select max_players, price into mx, p from settings where id = 1;
  pos := public.list_position(k, who);
  if pos is null then
    insert into signups (session_key, member_id) values (k, who);
    pos := public.list_position(k, who);
  end if;
  if pos > mx then raise exception 'Steht auf der Warteliste'; end if;
  insert into attendance (session_key, member_id, self_checked, price) values (k, who, true, p)
  on conflict (session_key, member_id) do update set self_checked = true;
end $$;

create or replace function public.check_out(k text, who uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.can_act_for(who) then raise exception 'nicht erlaubt'; end if;
  update attendance set self_checked = false
   where session_key = k and member_id = who and admin_override is null
     and public.session_day(k) = public.berlin_today();
end $$;

-- Liste: Wartende sieht man für sich und die eigenen Mitkommenden
create or replace function public.roster(k text)
returns table (member_id uuid, name text, pos int, waiting boolean)
language sql stable security definer set search_path = public as $$
  with s as (
    select su.member_id, m.name, row_number() over (order by su.created_at, su.id)::int as pos
    from signups su join members m on m.id = su.member_id
    where su.session_key = k
  ), mx as (select max_players from settings where id = 1)
  select s.member_id, s.name, s.pos, s.pos > mx.max_players
  from s, mx
  where public.is_member_or_admin()
    and (s.pos <= mx.max_players or public.is_admin() or public.is_helper()
         or s.member_id in (select public.my_people()))
  order by s.pos
$$;

-- Beitritt: Namen nur gegen Erwachsene prüfen (Mitkommende dürfen gleich heißen)
create or replace function public.join_group(code text, display_name text) returns uuid
language plpgsql security definer set search_path = public as $$
declare mid uuid; act boolean; n text := trim(display_name);
begin
  if auth.uid() is null then raise exception 'nicht angemeldet'; end if;
  if not exists (select 1 from settings where id = 1 and invite_code = code) then
    raise exception 'Einladungslink ungültig';
  end if;
  select id, active into mid, act from members where user_id = auth.uid();
  if mid is not null and act then return mid; end if;
  if mid is not null and not act then raise exception 'Du wurdest entfernt – bitte beim Verwalter melden'; end if;
  if char_length(n) not between 1 and 30 then raise exception 'Name ungültig'; end if;
  if exists (select 1 from members where active and guardian_id is null and lower(trim(name)) = lower(n)) then
    raise exception 'Name schon vergeben – falls du das bist: Geräte-Code beim Verwalter holen';
  end if;
  insert into members (user_id, name) values (auth.uid(), n) returning id into mid;
  return mid;
end $$;

revoke execute on function public.my_people_all() from anon, public;
grant execute on function public.my_people_all() to authenticated;
revoke execute on function public.my_people(), public.can_act_for(uuid), public.add_companion(text),
  public.remove_companion(uuid), public.sign_up(text, uuid), public.withdraw(text, uuid),
  public.check_in(text, uuid), public.check_out(text, uuid) from anon, public;
grant execute on function public.my_people(), public.can_act_for(uuid), public.add_companion(text),
  public.remove_companion(uuid), public.sign_up(text, uuid), public.withdraw(text, uuid),
  public.check_in(text, uuid), public.check_out(text, uuid), public.roster(text) to authenticated;

-- ---------- Update 4 (bereits enthalten): Rollen, Buchhaltung, Anmeldefenster ----------
-- ---------- 1. Rollen ----------
alter table public.admins add column if not exists role text not null default 'admin';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'admins_role_check') then
    alter table public.admins add constraint admins_role_check check (role in ('admin', 'kasse'));
  end if;
end $$;

create or replace function public.is_kasse() returns boolean
language sql stable security definer set search_path = public as
$$ select exists (select 1 from admins where user_id = auth.uid() and role = 'kasse') $$;

create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as
$$ select role from admins where user_id = auth.uid() $$;

-- ---------- 2. Anmeldefenster ----------
alter table public.settings add column if not exists open_dow int not null default 6;       -- 6 = Samstag
alter table public.settings add column if not exists open_time time not null default '15:00';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'settings_open_dow_check') then
    alter table public.settings add constraint settings_open_dow_check check (open_dow between 1 and 7);
  end if;
end $$;

-- Zeitpunkt, ab dem man sich für einen Termin am Tag d eintragen kann:
-- der Wochentag open_dow (Standard Samstag) vor der Woche (Mo–So) des Termins, um open_time Berliner Zeit.
create or replace function public.signup_opens(d date) returns timestamptz
language sql stable security definer set search_path = public as $$
  select ((d - (extract(isodow from d)::int - 1) - (8 - s.open_dow)) + s.open_time) at time zone 'Europe/Berlin'
  from settings s where s.id = 1
$$;

create or replace function public.sign_up(k text, who uuid) returns int
language plpgsql security definer set search_path = public as $$
declare d date := public.session_day(k); op timestamptz;
begin
  if not public.can_act_for(who) then raise exception 'nicht erlaubt'; end if;
  perform pg_advisory_xact_lock(hashtext(k));
  if d is null or d < public.berlin_today() then raise exception 'Termin nicht verfügbar'; end if;
  if exists (select 1 from session_overrides where session_key = k and cancelled) then raise exception 'Termin abgesagt'; end if;
  op := public.signup_opens(d);
  if now() < op then
    raise exception 'Anmeldung öffnet erst %', to_char(op at time zone 'Europe/Berlin', 'DD.MM. "um" HH24:MI "Uhr"');
  end if;
  insert into signups (session_key, member_id) values (k, who) on conflict do nothing;
  return public.list_position(k, who);
end $$;

create or replace function public.sign_up(k text) returns int
language sql security definer set search_path = public as $$
  select public.sign_up(k, public.my_member_id())
$$;

-- ---------- 3. Geld vor Teilnehmern und Admin verbergen ----------
-- Preise nur noch für Kasse (über get_prices / set_prices)
revoke select on public.settings from authenticated;
grant select (id, max_players, start_time, end_time, anchor, loc_mo, loc_di, open_dow, open_time)
  on public.settings to authenticated;
revoke update on public.settings from authenticated;
grant update (max_players, start_time, end_time, loc_mo, loc_di, open_dow, open_time)
  on public.settings to authenticated;

-- Preis einer Anwesenheit setzt immer die Datenbank (aktueller Preis), nie das Handy
create or replace function public.att_set_price() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.price := (select price from settings where id = 1);
  return new;
end $$;
drop trigger if exists att_price on public.attendance;
create trigger att_price before insert on public.attendance for each row execute function public.att_set_price();
revoke select on public.attendance from authenticated;
grant select (session_key, member_id, self_checked, admin_override) on public.attendance to authenticated;
revoke update on public.attendance from authenticated;
grant update (self_checked, admin_override) on public.attendance to authenticated;

drop policy if exists plans_read on public.member_plans;
drop policy if exists plans_admin on public.member_plans;
drop policy if exists plans_kasse on public.member_plans;
create policy plans_kasse on public.member_plans for all to authenticated using (public.is_kasse()) with check (public.is_kasse());

drop policy if exists pay_read on public.payments;
drop policy if exists pay_admin on public.payments;
drop policy if exists pay_kasse on public.payments;
create policy pay_kasse on public.payments for all to authenticated using (public.is_kasse()) with check (public.is_kasse());

drop policy if exists inc_admin on public.incomes;
drop policy if exists exp_admin on public.expenses;
drop policy if exists inc_kasse on public.incomes;
create policy inc_kasse on public.incomes for select to authenticated using (public.is_kasse());
drop policy if exists exp_kasse on public.expenses;
create policy exp_kasse on public.expenses for select to authenticated using (public.is_kasse());

create or replace function public.get_prices() returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_kasse() then raise exception 'nur Kasse'; end if;
  return (select json_build_object('price', price, 'flat_price', flat_price, 'flat_from', flat_from, 'flat_until', flat_until)
          from settings where id = 1);
end $$;

create or replace function public.set_prices(p_price numeric, p_flat numeric, p_from date, p_until date) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_kasse() then raise exception 'nur Kasse'; end if;
  if p_price < 0 or p_flat < 0 or p_until < p_from then raise exception 'Werte ungültig'; end if;
  update settings set price = p_price, flat_price = p_flat, flat_from = p_from, flat_until = p_until where id = 1;
end $$;

-- Anwesenheiten mit Preis, nur für Kasse (für offene Beträge)
create or replace function public.att_prices() returns table (session_key text, member_id uuid, price numeric)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_kasse() then raise exception 'nur Kasse'; end if;
  return query select a.session_key, a.member_id, a.price from attendance a;
end $$;

-- ---------- 4. Buchhaltung ----------
create table if not exists public.booking_categories (
  name text primary key,
  kind text not null check (kind in ('in', 'out')),
  sort int not null default 0
);
insert into public.booking_categories (name, kind, sort) values
  ('Mitgliedsbeiträge', 'in', 1), ('Spenden', 'in', 2), ('Sonstige Einnahmen', 'in', 9),
  ('Miete', 'out', 1), ('Materialien/Ausstattungen', 'out', 2), ('Versicherungen', 'out', 3),
  ('Veranstaltungskosten', 'out', 4), ('Bankgebühren', 'out', 5), ('Sonstige Ausgaben', 'out', 9)
on conflict (name) do nothing;

create table if not exists public.money_settings (
  id int primary key default 1 check (id = 1),
  books_from date not null default '2026-11-01',
  opening_cash numeric(10,2) not null default 0,     -- Bargeld in der Kasse am books_from
  opening_bank numeric(10,2) not null default 0,     -- Kontostand am books_from
  sport_category text not null default 'Spenden' references public.booking_categories(name),
  sport_label text not null default 'Hallensport' check (char_length(sport_label) between 1 and 40),
  club_name text not null default '' check (char_length(club_name) <= 80)
);
insert into public.money_settings default values on conflict (id) do nothing;

create table if not exists public.bookings (
  id uuid primary key default gen_random_uuid(),
  year int not null,
  seq int not null,
  beleg_nr text generated always as (year::text || '-' || case when seq < 1000 then lpad(seq::text, 3, '0') else seq::text end) stored,
  day date not null,
  kind text not null check (kind in ('in', 'out', 'transfer')),   -- transfer = Bargeld aufs Konto eingezahlt
  amount numeric(10,2) not null check (amount >= 0),
  category text references public.booking_categories(name),
  description text not null check (char_length(description) between 1 and 120),
  pay_method text check (pay_method in ('Bar', 'Überweisung', 'Lastschrift')),
  ext_ref text check (char_length(ext_ref) <= 40),
  note text check (char_length(note) <= 300),
  receipt_path text check (receipt_path ~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]{1,80}$'),
  receipt_legacy text,                                 -- Foto aus der alten Kasse (data-URL)
  has_legacy boolean generated always as (receipt_legacy is not null) stored,
  cancelled boolean not null default false,
  cancel_reason text check (char_length(cancel_reason) <= 120),
  source text not null default 'manual' check (source in ('manual', 'sport', 'deposit', 'import')),
  source_key text,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid(),
  updated_at timestamptz,
  updated_by uuid,
  unique (year, seq),
  check (amount > 0 or cancelled or source = 'sport'),
  check ((kind = 'transfer') = (category is null)),
  check (kind = 'transfer' or pay_method is not null)
);
create unique index if not exists bookings_sport_day on public.bookings (source_key) where source = 'sport';
create unique index if not exists bookings_deposit_month on public.bookings (source_key) where source = 'deposit' and not cancelled;
create index if not exists bookings_day on public.bookings (day);

create table if not exists public.booking_log (
  id bigint generated always as identity primary key,
  booking_id uuid not null references public.bookings(id),
  at timestamptz not null default now(),
  by_user uuid default auth.uid(),
  action text not null,
  old_row jsonb,
  new_row jsonb
);

-- Beleg-Nr. vergeben (fortlaufend je Jahr, nie doppelt) und beim Ändern festhalten
create or replace function public.bookings_before() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' then
    raise exception 'Buchungen werden nicht gelöscht – bitte stornieren';
  end if;
  if tg_op = 'INSERT' then
    new.year := extract(year from new.day)::int;
    perform pg_advisory_xact_lock(hashtext('beleg-' || new.year));
    select coalesce(max(seq), 0) + 1 into new.seq from bookings where year = new.year;
    new.created_at := now();
    new.updated_at := null; new.updated_by := null;
    return new;
  end if;
  if extract(year from new.day)::int <> old.year then
    raise exception 'Das Jahr einer Buchung kann nicht geändert werden – bitte stornieren und neu buchen';
  end if;
  new.id := old.id; new.year := old.year; new.seq := old.seq; new.source := old.source; new.source_key := old.source_key;
  new.created_at := old.created_at; new.created_by := old.created_by;
  new.updated_at := now(); new.updated_by := auth.uid();
  return new;
end $$;
drop trigger if exists bookings_before on public.bookings;
create trigger bookings_before before insert or update or delete on public.bookings
  for each row execute function public.bookings_before();

create or replace function public.bookings_after() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into booking_log (booking_id, action, old_row, new_row)
  values (new.id, lower(tg_op),
          case when tg_op = 'UPDATE' then to_jsonb(old) - 'receipt_legacy' end,
          to_jsonb(new) - 'receipt_legacy');
  return null;
end $$;
drop trigger if exists bookings_after on public.bookings;
create trigger bookings_after after insert or update on public.bookings
  for each row execute function public.bookings_after();

-- Bareinnahmen Hallensport: eine Sammelbuchung pro Zahltag, folgt automatisch den abgehakten Zahlungen
create or replace function public.sync_sport(dd date) returns void
language plpgsql security definer set search_path = public as $$
declare tot numeric; bid uuid; ms money_settings;
begin
  if dd is null then return; end if;
  perform pg_advisory_xact_lock(hashtext('sport-' || dd::text));
  select coalesce(sum(amount), 0) into tot from payments where day = dd;
  select * into ms from money_settings where id = 1;
  select id into bid from bookings where source = 'sport' and source_key = dd::text;
  if bid is null then
    if tot > 0 then
      insert into bookings (day, kind, amount, category, description, pay_method, source, source_key)
      values (dd, 'in', tot, ms.sport_category,
              ms.sport_label || ' – Bareinnahmen ' || to_char(dd, 'DD.MM.YYYY'), 'Bar', 'sport', dd::text);
    end if;
  else
    update bookings set amount = tot, cancelled = (tot = 0),
           cancel_reason = case when tot = 0 then 'alle Zahlungen dieses Tages zurückgenommen' end
     where id = bid and (amount <> tot or cancelled <> (tot = 0));
  end if;
end $$;

create or replace function public.payments_sync() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op in ('UPDATE', 'DELETE') then perform public.sync_sport(old.day); end if;
  if tg_op in ('INSERT', 'UPDATE') and (tg_op = 'INSERT' or new.day <> old.day or new.amount <> old.amount) then
    perform public.sync_sport(new.day);
  end if;
  return null;
end $$;
drop trigger if exists payments_sync on public.payments;
create trigger payments_sync after insert or update or delete on public.payments
  for each row execute function public.payments_sync();

-- Buchung anlegen oder ändern (nur Kasse). p: {id?, day, kind, amount, category, description, pay_method, ext_ref, note, receipt_path}
create or replace function public.save_booking(p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare b bookings; bid uuid := nullif(p->>'id', '')::uuid;
        d date; amt numeric; k text; cat text; pm text; descr text; rp text;
begin
  if not public.is_kasse() then raise exception 'nur Kasse'; end if;
  d := nullif(p->>'day', '')::date;
  amt := round(nullif(p->>'amount', '')::numeric, 2);
  k := p->>'kind'; cat := nullif(p->>'category', ''); pm := nullif(p->>'pay_method', '');
  descr := trim(coalesce(p->>'description', ''));

  if bid is null then
    if d is null then raise exception 'Datum fehlt'; end if;
    if k not in ('in', 'out') then raise exception 'Bitte Einnahme oder Ausgabe wählen'; end if;
    if amt is null or amt <= 0 then raise exception 'Bitte gültigen Betrag eingeben'; end if;
    if not exists (select 1 from booking_categories where name = cat and kind = k) then raise exception 'Kategorie passt nicht'; end if;
    if pm is null then raise exception 'Zahlungsart fehlt'; end if;
    insert into bookings (day, kind, amount, category, description, pay_method, ext_ref, note, receipt_path, source)
    values (d, k, amt, cat, descr, pm, nullif(trim(p->>'ext_ref'), ''), nullif(trim(p->>'note'), ''),
            nullif(p->>'receipt_path', ''), 'manual')
    returning id into bid;
    return bid;
  end if;

  select * into b from bookings where id = bid for update;
  if not found then raise exception 'Buchung nicht gefunden'; end if;
  if b.cancelled then raise exception 'Stornierte Buchungen können nicht geändert werden'; end if;
  rp := case when p ? 'receipt_path' then nullif(p->>'receipt_path', '') else b.receipt_path end;

  if b.source in ('manual', 'import') then
    if d is null then raise exception 'Datum fehlt'; end if;
    if k not in ('in', 'out') then raise exception 'Bitte Einnahme oder Ausgabe wählen'; end if;
    if amt is null or amt <= 0 then raise exception 'Bitte gültigen Betrag eingeben'; end if;
    if not exists (select 1 from booking_categories where name = cat and kind = k) then raise exception 'Kategorie passt nicht'; end if;
    if pm is null then raise exception 'Zahlungsart fehlt'; end if;
    update bookings set day = d, kind = k, amount = amt, category = cat, description = descr, pay_method = pm,
      ext_ref = nullif(trim(p->>'ext_ref'), ''), note = nullif(trim(p->>'note'), ''), receipt_path = rp
    where id = bid;
  elsif b.source = 'sport' then
    -- Betrag und Datum folgen den abgehakten Zahlungen; hier nur Text, Kategorie und Beleg
    if not exists (select 1 from booking_categories where name = cat and kind = 'in') then raise exception 'Kategorie passt nicht'; end if;
    update bookings set category = cat, description = descr,
      ext_ref = nullif(trim(p->>'ext_ref'), ''), note = nullif(trim(p->>'note'), ''), receipt_path = rp
    where id = bid;
  elsif b.source = 'deposit' then
    if d is null then raise exception 'Datum fehlt'; end if;
    if amt is null or amt <= 0 then raise exception 'Bitte gültigen Betrag eingeben'; end if;
    update bookings set day = d, amount = amt, description = descr,
      ext_ref = nullif(trim(p->>'ext_ref'), ''), note = nullif(trim(p->>'note'), ''), receipt_path = rp
    where id = bid;
  end if;
  return bid;
end $$;

-- Stornieren statt löschen (Beleg-Nr. bleibt sichtbar, Betrag zählt nicht mehr)
create or replace function public.cancel_booking(bid uuid, reason text) returns void
language plpgsql security definer set search_path = public as $$
declare src text;
begin
  if not public.is_kasse() then raise exception 'nur Kasse'; end if;
  select source into src from bookings where id = bid and not cancelled for update;
  if src is null then raise exception 'Buchung nicht gefunden oder schon storniert'; end if;
  if src = 'sport' then raise exception 'Diese Sammelbuchung folgt den abgehakten Zahlungen – dort zurücknehmen'; end if;
  update bookings set cancelled = true, cancel_reason = left(nullif(trim(reason), ''), 120) where id = bid;
end $$;

-- Bargeld eines Monats aufs Vereinskonto eingezahlt (Häkchen)
create or replace function public.set_deposit(mon text, d date, amt numeric) returns uuid
language plpgsql security definer set search_path = public as $$
declare bid uuid; m date;
begin
  if not public.is_kasse() then raise exception 'nur Kasse'; end if;
  if mon !~ '^\d{4}-\d{2}$' then raise exception 'Monat ungültig'; end if;
  m := (mon || '-01')::date;
  if d is null or amt is null or amt <= 0 then raise exception 'Datum und Betrag angeben'; end if;
  perform pg_advisory_xact_lock(hashtext('deposit-' || mon));
  if exists (select 1 from bookings where source = 'deposit' and source_key = mon and not cancelled) then
    raise exception 'Für diesen Monat ist schon eine Einzahlung gebucht';
  end if;
  insert into bookings (day, kind, amount, category, description, pay_method, source, source_key)
  values (d, 'transfer', round(amt, 2), null,
          'Einzahlung Bargeld ' || to_char(m, 'MM/YYYY') || ' aufs Vereinskonto', null, 'deposit', mon)
  returning id into bid;
  return bid;
end $$;

-- ---------- Übernahme der alten Kasse (nur wenn noch keine Buchungen existieren) ----------
do $$
declare r record; n_future int; n int := 0;
begin
  if exists (select 1 from public.bookings) then
    raise notice 'Buchungen existieren schon – keine Übernahme';
    return;
  end if;
  for r in
    select x.day, x.ord, x.t, x.ref, x.descr from (
      select i.day, 1 as ord, 'inc' as t, i.id as ref, i.label as descr from public.incomes i
      union all
      select (e.day + make_interval(months => g.n))::date, 2, 'exp', e.id,
             e.label || case when e.monthly then ' (' || to_char((e.day + make_interval(months => g.n))::date, 'MM/YYYY') || ')' else '' end
        from public.expenses e cross join generate_series(0, 600) g(n)
       where (e.monthly or g.n = 0)
         and (e.day + make_interval(months => g.n))::date <= public.berlin_today()
         and (e.end_day is null or (e.day + make_interval(months => g.n))::date <= e.end_day)
      union all
      select distinct p.day, 0, 'pay', null::uuid, null from public.payments p
    ) x order by x.day, x.ord
  loop
    n := n + 1;
    if r.t = 'pay' then
      perform public.sync_sport(r.day);
    elsif r.t = 'inc' then
      insert into public.bookings (day, kind, amount, category, description, pay_method, note, receipt_legacy, source, source_key)
      select r.day, 'in', i.amount, 'Sonstige Einnahmen', left(i.label, 120), 'Bar',
             'aus alter Kasse übernommen – Kategorie/Zahlungsart prüfen', i.receipt, 'import', 'inc:' || i.id
        from public.incomes i where i.id = r.ref;
    else
      insert into public.bookings (day, kind, amount, category, description, pay_method, note, receipt_legacy, source, source_key)
      select r.day, 'out', e.amount,
             case e.category when 'Hallenmiete' then 'Miete' when 'Material' then 'Materialien/Ausstattungen' else 'Sonstige Ausgaben' end,
             left(r.descr, 120), 'Bar', 'aus alter Kasse übernommen – Zahlungsart prüfen', e.receipt, 'import', 'exp:' || e.id
        from public.expenses e where e.id = r.ref;
    end if;
  end loop;
  select count(*) into n_future from public.expenses e where not e.monthly and e.day > public.berlin_today();
  raise notice 'Übernommen: % Vorgänge. Geplante (zukünftige) Ausgaben nicht übernommen: %', n, n_future;
end $$;

-- Sammelbuchungen nur in eine Einnahmen-Kategorie; Änderungen an Anfangsbeständen protokollieren
create table if not exists public.money_settings_log (
  id bigint generated always as identity primary key, at timestamptz not null default now(),
  by_user uuid default auth.uid(), old_row jsonb, new_row jsonb
);
create or replace function public.money_settings_check() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from booking_categories where name = new.sport_category and kind = 'in') then
    raise exception 'Für das Hallensport-Geld bitte eine Einnahmen-Kategorie wählen';
  end if;
  insert into money_settings_log (old_row, new_row) values (to_jsonb(old), to_jsonb(new));
  return new;
end $$;
drop trigger if exists money_settings_check on public.money_settings;
create trigger money_settings_check before update on public.money_settings for each row execute function public.money_settings_check();
alter table public.money_settings_log enable row level security;
drop policy if exists msl_read on public.money_settings_log;
create policy msl_read on public.money_settings_log for select to authenticated using (public.is_kasse());
grant select on public.money_settings_log to authenticated;
revoke all on public.money_settings_log from anon;
revoke execute on function public.money_settings_check() from anon, public, authenticated;

-- ---------- Zugriff ----------
alter table public.booking_categories enable row level security;
alter table public.money_settings enable row level security;
alter table public.bookings enable row level security;
alter table public.booking_log enable row level security;

drop policy if exists cats_read on public.booking_categories;
create policy cats_read on public.booking_categories for select to authenticated using (public.is_kasse());
drop policy if exists ms_kasse on public.money_settings;
create policy ms_kasse on public.money_settings for all to authenticated using (public.is_kasse()) with check (public.is_kasse());
drop policy if exists bookings_read on public.bookings;
create policy bookings_read on public.bookings for select to authenticated using (public.is_kasse());
drop policy if exists blog_read on public.booking_log;
create policy blog_read on public.booking_log for select to authenticated using (public.is_kasse());

-- Dieses Projekt vergibt keine automatischen Rechte: ausdrücklich setzen. Schreiben in Buchungen nur über Funktionen.
grant select on public.booking_categories, public.bookings, public.booking_log to authenticated;
grant select, update on public.money_settings to authenticated;
revoke all on public.booking_categories, public.money_settings, public.bookings, public.booking_log from anon;
grant usage, select on all sequences in schema public to authenticated;

revoke execute on function public.is_kasse(), public.my_role(), public.signup_opens(date), public.sign_up(text, uuid),
  public.sign_up(text), public.get_prices(), public.set_prices(numeric, numeric, date, date), public.att_prices(),
  public.save_booking(jsonb), public.cancel_booking(uuid, text), public.set_deposit(text, date, numeric),
  public.sync_sport(date), public.att_set_price(), public.bookings_before(), public.bookings_after(),
  public.payments_sync() from anon, public;
grant execute on function public.is_kasse(), public.my_role(), public.signup_opens(date), public.sign_up(text, uuid),
  public.sign_up(text), public.get_prices(), public.set_prices(numeric, numeric, date, date), public.att_prices(),
  public.save_booking(jsonb), public.cancel_booking(uuid, text), public.set_deposit(text, date, numeric)
  to authenticated;
-- sync_sport nur intern (über Trigger)
revoke execute on function public.sync_sport(date) from authenticated;

-- ---------- Belegfotos: privater Speicher, nur Kasse ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('belege', 'belege', false, 6291456, array['image/jpeg', 'image/png', 'image/webp', 'application/pdf'])
on conflict (id) do update set public = false;

drop policy if exists belege_read on storage.objects;
drop policy if exists belege_insert on storage.objects;
drop policy if exists belege_update on storage.objects;
create policy belege_read on storage.objects for select to authenticated
  using (bucket_id = 'belege' and public.is_kasse());
create policy belege_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'belege' and public.is_kasse());
-- Kein Überschreiben und kein Löschen von Belegen (auch nicht für die Kasse).


-- ---------- Konten freischalten (einmalig) ----------
-- Personen registrieren sich in der App (Verwalter-Anmeldung → Konto anlegen) und bestätigen die E-Mail. Dann:
--   Admin (Technik, sieht kein Geld):  insert into public.admins (user_id, role) select id, 'admin' from auth.users where email = 'EMAIL';
--   Kasse (alles inkl. Geld):          insert into public.admins (user_id, role) select id, 'kasse' from auth.users where email = 'EMAIL';
-- Push-Mitteilungen: danach supabase-update-5.sql (siehe README).
