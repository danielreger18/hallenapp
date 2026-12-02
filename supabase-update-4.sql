-- Hallen-App: Update 4 (nach Update 3 ausführen)
-- Neu:
--   1. Rollen: "admin" (Technik/Termine/Leute, sieht KEIN Geld) und "kasse" (alles inkl. Geld).
--      Bestehende Verwalter-Konten werden zu "admin". Kasse-Konten danach per SQL setzen (siehe unten).
--   2. Teilnehmer sehen nichts mehr vom Geld (keine Preise, keine Zahlungen, kein "bezahlt").
--   3. Vereinsbuchhaltung: Buchungen mit fortlaufender Beleg-Nr. (JJJJ-NNN), bearbeitbar, Storno statt Löschen,
--      Änderungsprotokoll, Barkasse + Vereinskonto, Einzahlung (Umbuchung) mit Häkchen, Belegfotos (privat).
--      Bareinnahmen aus dem Hallensport werden automatisch als Sammelbuchung pro Tag gebucht.
--   4. Anmeldung öffnet erst Samstag 15:00 (Europe/Berlin) für die Termine der Folgewoche.
-- Das Skript ändert nur, löscht keine Daten. Alte Einnahmen/Ausgaben werden in die Buchungen übernommen
-- (die alten Tabellen bleiben zur Sicherheit stehen).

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

-- ---------- Danach: Kasse-Konten festlegen ----------
-- Wer ist eingetragen?
--   select u.email, a.role from public.admins a join auth.users u on u.id = a.user_id;
-- Onkel und Kassenwart registrieren sich in der App (Verwalter-Anmeldung → Konto anlegen), bestätigen die E-Mail,
-- dann je Person:
--   insert into public.admins (user_id, role) select id, 'kasse' from auth.users where email = 'EMAIL'
--   on conflict (user_id) do update set role = 'kasse';
