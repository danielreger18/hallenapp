// Hallen-App: Edge Function "push-open"
// Aktionen (POST, JSON-Body):
//   {action:"key"}   -> öffentlicher VAPID-Schlüssel für die App (wird beim ersten Mal erzeugt)
//   {action:"test"}  -> Test-Mitteilung an die eigenen Geräte (angemeldeter Nutzer)
//   {action:"send"}  -> Mitteilung "Anmeldung offen" an alle (nur mit x-cron-secret aus der Datenbank)
// Einstellung in Supabase: "Verify JWT" / "Enforce JWT verification" AUS (die Prüfung macht die Funktion selbst).
import webpush from "npm:web-push@3.6.7";
import postgres from "npm:postgres@3.4.5";

const sql = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 2 });
const SUPA = Deno.env.get("SUPABASE_URL")!;
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-cron-secret",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });

type Cfg = { vapid_public: string; vapid_private: string; subject: string; cron_secret: string };
type Sub = { endpoint: string; p256dh: string; auth: string };

async function config(): Promise<Cfg> {
  let [c] = await sql`select * from public.push_config where id = 1`;
  if (!c) throw new Error("push_config fehlt – bitte supabase-update-5.sql ausführen");
  if (!c.vapid_public) {
    const k = webpush.generateVAPIDKeys();
    await sql`update public.push_config set vapid_public = ${k.publicKey}, vapid_private = ${k.privateKey}
              where id = 1 and vapid_public is null`;
    [c] = await sql`select * from public.push_config where id = 1`;
  }
  return c as unknown as Cfg;
}

async function sendTo(c: Cfg, subs: Sub[], payload: Record<string, string>) {
  webpush.setVapidDetails(c.subject, c.vapid_public, c.vapid_private);
  let ok = 0, gone = 0, fail = 0;
  await Promise.all(subs.map(async (s) => {
    try {
      await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } },
        JSON.stringify(payload), { TTL: 6 * 3600, urgency: "high" });
      ok++;
    } catch (e) {
      const code = (e as { statusCode?: number }).statusCode;
      if (code === 404 || code === 410) { gone++; await sql`delete from public.push_subs where endpoint = ${s.endpoint}`; }
      else { fail++; console.error("push failed", code, String((e as Error).message || e)); }
    }
  }));
  return { ok, gone, fail };
}

async function userFrom(req: Request): Promise<string | null> {
  const auth = req.headers.get("authorization"), apikey = req.headers.get("apikey");
  if (!auth || !apikey) return null;
  const r = await fetch(SUPA + "/auth/v1/user", { headers: { Authorization: auth, apikey } });
  if (!r.ok) return null;
  const u = await r.json();
  return u?.id ?? null;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const body = await req.json().catch(() => ({}));
    const c = await config();

    if (body.action === "key") return json({ publicKey: c.vapid_public });

    if (body.action === "test") {
      const uid = await userFrom(req);
      if (!uid) return json({ error: "nicht angemeldet" }, 401);
      const subs = await sql<Sub[]>`select endpoint, p256dh, auth from public.push_subs where user_id = ${uid}`;
      if (!subs.length) return json({ error: "Auf diesem Konto ist kein Gerät für Mitteilungen angemeldet" }, 400);
      return json(await sendTo(c, subs, { title: "Hallensport", body: "Test: Mitteilungen funktionieren.", tag: "test" }));
    }

    if (body.action === "send") {
      if (req.headers.get("x-cron-secret") !== c.cron_secret) return json({ error: "forbidden" }, 403);
      // nur einmal pro Tag (auch wenn der Zeitplan mehrfach aufruft)
      const claimed = await sql`update public.push_config set last_sent = public.berlin_today()
                                where id = 1 and last_sent is distinct from public.berlin_today() returning 1`;
      if (!claimed.length) return json({ skipped: true });
      const [info] = await sql`
        select to_char(public.berlin_today() + (8 - extract(isodow from public.berlin_today())::int), 'DD.MM.') as mon,
               (select max_players from public.settings where id = 1) as mx`;
      // nur an aktive Teilnehmer und freigeschaltete Verwalter
      const subs = await sql<Sub[]>`select p.endpoint, p.p256dh, p.auth from public.push_subs p
        where exists (select 1 from public.members m where m.user_id = p.user_id and m.active)
           or exists (select 1 from public.admins a where a.user_id = p.user_id)`;
      const res = await sendTo(c, subs, {
        title: "Anmeldung offen",
        body: `Die Termine ab Mo ${info.mon} sind freigeschaltet. Wer zuerst kommt: max. ${info.mx} Plätze.`,
        tag: "anmeldung",
      });
      return json(res);
    }

    return json({ error: "unbekannte Aktion" }, 400);
  } catch (e) {
    console.error(e);
    return json({ error: String((e as Error).message || e) }, 500);
  }
});
