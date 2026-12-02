-- Hallen-App: Update 5 – Push-Mitteilung bei Freischaltung (nach Update 4 und NACH dem Anlegen der Edge Function "push-open")
-- Jeden Samstag um 15:00 (Einstellung "Anmeldung öffnet") bekommen alle, die Mitteilungen eingeschaltet haben, eine Push-Nachricht.
-- Die Schlüssel (VAPID) erzeugt die Edge Function beim ersten Aufruf selbst und legt sie in push_config ab.
-- Niemand muss einen geheimen Schlüssel kopieren.

create table if not exists public.push_subs (
  endpoint text primary key check (endpoint ~ '^https://' and char_length(endpoint) <= 1000),
  user_id uuid not null references auth.users(id) on delete cascade,
  p256dh text not null check (char_length(p256dh) <= 200),
  auth text not null check (char_length(auth) <= 100),
  created_at timestamptz not null default now()
);

create table if not exists public.push_config (
  id int primary key default 1 check (id = 1),
  vapid_public text,
  vapid_private text,
  subject text not null default 'https://danielreger18.github.io/hallenapp/',
  cron_secret text not null default encode(gen_random_bytes(24), 'hex'),
  last_sent date
);
insert into public.push_config default values on conflict (id) do nothing;

-- Kein direkter Zugriff aus der App (nur die Edge Function liest diese Tabellen, mit Datenbank-Rechten)
alter table public.push_subs enable row level security;
alter table public.push_config enable row level security;
revoke all on public.push_subs, public.push_config from anon, authenticated;

-- Gerät für Mitteilungen anmelden / abmelden (Teilnehmer und Verwalter)
create or replace function public.save_push(p_endpoint text, p_p256dh text, p_auth text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.is_member_or_admin() then raise exception 'nicht erlaubt'; end if;
  insert into push_subs (endpoint, user_id, p256dh, auth) values (p_endpoint, auth.uid(), p_p256dh, p_auth)
  on conflict (endpoint) do update set user_id = excluded.user_id, p256dh = excluded.p256dh, auth = excluded.auth;
end $$;

create or replace function public.delete_push(p_endpoint text) returns void
language sql security definer set search_path = public as $$
  delete from push_subs where endpoint = p_endpoint and user_id = auth.uid()
$$;

revoke execute on function public.save_push(text, text, text), public.delete_push(text) from anon, public;
grant execute on function public.save_push(text, text, text), public.delete_push(text) to authenticated;

-- Zeitplan: jede Minute prüfen; nur zur Freischaltzeit (Berliner Zeit) wird die Edge Function aufgerufen.
create extension if not exists pg_net with schema extensions;
create extension if not exists pg_cron with schema pg_catalog;

select cron.schedule('halle-anmeldung-push', '* * * * *', $cron$
  select net.http_post(
    url := 'https://bnpfkgwyfzvssqxkheqb.supabase.co/functions/v1/push-open',
    headers := jsonb_build_object('Content-Type', 'application/json',
                                  'x-cron-secret', (select cron_secret from public.push_config where id = 1)),
    body := '{"action":"send"}'::jsonb)
  from public.settings s, public.push_config c
  where s.id = 1 and c.id = 1
    and extract(isodow from now() at time zone 'Europe/Berlin') = s.open_dow
    and (now() at time zone 'Europe/Berlin')::time >= s.open_time
    and (now() at time zone 'Europe/Berlin')::time < s.open_time + interval '10 minutes'
    and c.last_sent is distinct from public.berlin_today()
$cron$);

-- Prüfen: select * from cron.job;   Verlauf: select * from cron.job_run_details order by start_time desc limit 5;
-- Abschalten: select cron.unschedule('halle-anmeldung-push');
