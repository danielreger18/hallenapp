# Hallen-App

Handy-Web-App (PWA) für die Hallensport-Gruppe des Vereins: Termine Mo + Di, Anmeldung mit Warteliste, „Ich bin da“, Vereinskasse mit Kassenbuch, EÜR und Export.

- **App:** `index.html` (läuft über GitHub Pages). `supabase.js` ist supabase-js 2.119.0 (UMD), lokal mitgeliefert.
- **Datenbank:** Supabase. Neues Projekt: `supabase-setup.sql` (enthält Update 1–4). Bestehendes Projekt: die Updates der Reihe nach.
- **Push:** Edge Function `supabase/functions/push-open/index.ts` + `supabase-update-5.sql`.
- Der Publishable key im Code ist öffentlich; der Schutz der Daten liegt in den RLS-Regeln der Datenbank.

## Rollen
| Rolle | Wer | Sieht / darf |
|---|---|---|
| `admin` | Technik (Regie) | Termine, Leute, Einstellungen. **Kein Geld** (keine Preise, Zahlungen, Buchungen, Belege). |
| `kasse` | Onkel, Kassenwart | Alles: zusätzlich Kasse, Kassenbuch, Bericht/Export, Preise. |
| Teilnehmer | Einladungslink | Nur Termine. Nichts vom Geld, auch kein „bezahlt“. |

Freischalten (einmalig, im Supabase SQL Editor, nachdem sich die Person in der App unter „Verwalter-Anmeldung“ registriert und die E-Mail bestätigt hat):

```sql
insert into public.admins (user_id, role) select id, 'kasse' from auth.users where email = 'EMAIL'
on conflict (user_id) do update set role = 'kasse';
```

## Buchhaltung
- Jede Buchung bekommt automatisch eine fortlaufende Beleg-Nr. `JJJJ-NNN` (Datenbank-Trigger, nie doppelt). Das Jahr einer Buchung ist danach fest.
- Buchungen sind bearbeitbar; jede Änderung wird in `booking_log` protokolliert. Gelöscht wird nie, nur storniert.
- „Bezahlt“ bei Teilnehmern erzeugt pro Zahltag eine Sammelbuchung (Bar, Kategorie aus den Einstellungen, Standard „Spenden“).
- Einzahlung Bargeld aufs Konto = Umbuchung (ändert das Ergebnis nicht), pro Monat abhakbar.
- Belege liegen im privaten Storage-Bucket `belege` (nur Kasse lesen/hochladen, kein Löschen).

## Anmeldung
Eintragen öffnet am eingestellten Wochentag/Uhrzeit (Standard Samstag 15:00, Berliner Zeit) für die Termine der Folgewoche. Die Datenbank prüft das; Reihenfolge = Zeitpunkt der Anmeldung, ab Platz 19 Warteliste.
