-- Hallen-App: Update 7 – Eintragen erst ab Freischaltung (17.12.2026)
-- Vorher konnten Verwalter (direkt in die Tabelle signups) schon vor der Freischaltung
-- Personen, auch Mitkommende, auf die Liste setzen. Jetzt prüft die Datenbank bei jedem
-- neuen Eintrag die Freischaltung (Samstag 15:00 für die Folgewoche) – für alle Rollen.

create or replace function public.signups_check_open()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare d date; op timestamptz;
begin
  if new.session_key like 'x%' then
    select day into d from extra_sessions where id::text = substr(new.session_key, 2);
  else
    d := public.session_day(new.session_key);
  end if;
  if d is null then raise exception 'Termin nicht verfügbar'; end if;
  op := public.signup_opens(d);
  if now() < op then
    raise exception 'Anmeldung öffnet erst %', to_char(op at time zone 'Europe/Berlin', 'DD.MM. "um" HH24:MI "Uhr"');
  end if;
  return new;
end $function$;

revoke execute on function public.signups_check_open() from public, anon, authenticated;

drop trigger if exists signups_check_open on public.signups;
create trigger signups_check_open before insert on public.signups
  for each row execute function public.signups_check_open();
