-- Hallen-App: Update 6 – Sicherheitshärtung (17.12.2026)
-- Ergebnis der Sicherheitsprüfung: überflüssige Tabellenrechte entziehen,
-- Geräte-Codes laufen nach 48 Stunden ab, fester Suchpfad für berlin_today.
-- Die App schreibt nie direkt in admins, expenses, incomes und legt keine settings-Zeilen an
-- oder löscht sie; diese Rechte werden nicht gebraucht (Zeilen-Regeln haben sie bisher blockiert).

-- 1) TRUNCATE (umgeht Zeilen-Regeln) für App-Rollen entziehen
revoke truncate on all tables in schema public from anon, authenticated;

-- 2) Schreibrechte auf das Nötige kürzen
revoke insert, update, delete on public.admins   from anon, authenticated;
revoke insert, delete         on public.settings from anon, authenticated;
revoke insert, update, delete on public.expenses from anon, authenticated;
revoke insert, update, delete on public.incomes  from anon, authenticated;

-- 3) Geräte-Codes mit Ablauf (48 Stunden)
alter table public.members add column if not exists claim_expires timestamptz;

create or replace function public.make_claim_code(mid uuid)
 returns text
 language plpgsql
 security definer
 set search_path to 'public', 'extensions'
as $function$
declare c text := upper(substr(encode(gen_random_bytes(6), 'hex'), 1, 8));
begin
  if not public.is_admin() then raise exception 'nur Verwalter'; end if;
  update members set claim_code = c, claim_expires = now() + interval '48 hours', user_id = null
   where id = mid and active;
  if not found then raise exception 'Person nicht gefunden'; end if;
  return c;
end $function$;

create or replace function public.claim_member(claim text)
 returns uuid
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare mid uuid;
begin
  if auth.uid() is null then raise exception 'nicht angemeldet'; end if;
  if public.my_member_id() is not null then raise exception 'Dieses Gerät ist schon jemandem zugeordnet'; end if;
  update members set user_id = null where user_id = auth.uid();   -- alte, entfernte Zuordnung lösen
  update members set user_id = auth.uid(), claim_code = null, claim_expires = null
   where active and claim_code is not null and claim_code = upper(trim(claim))
     and (claim_expires is null or claim_expires > now())
  returning id into mid;
  if mid is null then raise exception 'Code ungültig oder abgelaufen – bitte beim Verwalter neu holen'; end if;
  return mid;
end $function$;

-- bereits ausgegebene, noch offene Codes gelten ab jetzt 48 Stunden
update public.members set claim_expires = now() + interval '48 hours'
 where claim_code is not null and claim_expires is null;

-- 4) fester Suchpfad
alter function public.berlin_today() set search_path = public;
