-- Hallen-App: Update 8 – Mitkommende erst ab Freischaltung anlegen (17.12.2026)
-- Neue Mitkommende gehen nur, wenn die Anmeldung für den nächsten Regeltermin (Mo/Di) offen ist,
-- also von Samstag 15:00 bis zum Ende des Dienstags.

create or replace function public.next_regular_day()
 returns date
 language sql
 stable
 set search_path to 'public'
as $function$
  select d::date from generate_series(public.berlin_today(), public.berlin_today() + 6, interval '1 day') d
  where extract(isodow from d) in (1, 2) order by d limit 1
$function$;

create or replace function public.add_companion(display_name text)
 returns uuid
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare me uuid := public.my_member_id(); n text := trim(display_name); mid uuid;
        op timestamptz := public.signup_opens(public.next_regular_day());
begin
  if me is null then raise exception 'kein Mitglied'; end if;
  if now() < op then
    raise exception 'Mitkommende kannst du ab % anlegen', to_char(op at time zone 'Europe/Berlin', 'DD.MM. "um" HH24:MI "Uhr"');
  end if;
  perform pg_advisory_xact_lock(hashtext(me::text));
  if exists (select 1 from members where id = me and guardian_id is not null) then raise exception 'nicht erlaubt'; end if;
  if char_length(n) not between 1 and 30 then raise exception 'Name ungültig'; end if;
  if (select count(*) from members where guardian_id = me and active) >= 6 then raise exception 'Höchstens 6 Mitkommende'; end if;
  insert into members (name, guardian_id) values (n, me) returning id into mid;
  return mid;
end $function$;
