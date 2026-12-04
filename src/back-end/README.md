# FairLine backend (Supabase)

This turns the FairLine career fair map into a real multi-user app:

- **Fair data in a database.** Employers, booths, majors, jobs and sponsorship are loaded from Supabase, and Career Services can edit them without a redeploy.
- **FastPass and lines.** Booking, capacity, the 3-pass limit, grace periods, same-day spots and the FastPass/walk-up merge are all enforced on the server, so two students can't take the same last spot.
- **Check-ins and real KPIs.** Booth QR scans record visits and put the student in line. Recruiters run the line from their phone, and the Career Services dashboard shows real numbers.

If `config.js` is left blank, the page behaves exactly like the deployed demo.

## What's in here

| Path | What it is |
|---|---|
| `supabase/migrations/001_schema.sql` | Tables, row-level security and the sign-up trigger |
| `supabase/migrations/002_functions.sql` | Every server action (FastPass, scans, recruiter tools, staff tools) |
| `supabase/migrations/003_seed.sql` | The 372 employers, 132 majors and 277 jobs from the current site |
| `../front-end/index.html` | The current deployed FairLine page with backend hooks added |
| `../front-end/fairline-backend.js` | Sign-in, data loading, live updates, QR scan links |
| `../front-end/config.js` | **The only file you edit:** your Supabase URL and key |
| `../front-end/qr-signs.html` | Printable QR signs for every booth and the entrance (staff only) |
| `../front-end/demo/updated-frontend.html` | The current deployed version on its own, with no backend |
| `tools/make_seed.py`, `tools/patch_frontend.py` | Rebuild the seed and the wired page if the frontend changes |
| `test/` | Local Postgres tests and a headless-browser end-to-end test |

## Setup (about 20 minutes)

1. **Create a project** at supabase.com (the free tier is fine). Pick a US region.
2. **Run the SQL.** Open SQL Editor → New query, then paste and run `001_schema.sql`, `002_functions.sql` and `003_seed.sql`, in that order. The seed file is big, about 320 KB. If the editor struggles with it, use the Supabase CLI (`supabase db push`) instead.
3. **Make yourself staff.** Run:
   ```sql
   insert into public.staff_emails (email) values ('you@mtu.edu');
   ```
   Do this *before* your first sign-in. If you already signed in, also run `update public.profiles set role = 'staff' where email = 'you@mtu.edu';`
4. **Set up auth.** Go to Authentication → URL Configuration:
   - Site URL: `https://fairlinemap.netlify.app`
   - Redirect URLs: add `https://fairlinemap.netlify.app/**`

   Email sign-in with magic links is on by default. Supabase's built-in email sender has a very low hourly limit and is only meant for testing. Before the real fair, connect your own SMTP sender (Authentication → Emails → SMTP, for example Resend or SendGrid).
5. **Connect the page.** Copy Project URL and the anon / publishable key from Project Settings → API into `../front-end/config.js`. That key is meant to be public, because every rule is enforced in the database.
6. **Deploy** the `src/front-end/` folder to Netlify. Dragging the folder into the site's Deploys page works. `index.html`, `config.js`, `fairline-backend.js` and `qr-signs.html` must be deployed together.

## Who can do what

| Role | How someone gets it | Can |
|---|---|---|
| Visitor | Not signed in | Browse the map, filters and jobs; see live line lengths |
| Student | Signs in with an `@mtu.edu` email | Check in by QR, join lines, book or get FastPasses, report wrong info |
| Guest | Signs in with any other email | Same as a visitor, until they redeem an invite code |
| Recruiter | Guest plus an invite code for their booth | Run their own booth's line (Next / No-show / Break / merge ratio), confirm sponsorship and class levels |
| Career Services | Email listed in `staff_emails` | Everything: KPIs, occupancy clickers, invites, QR signs, demo clock, editing employers |

The database enforces all of this. The buttons in the page are only a convenience.

## Running the fair

- **Recruiter invites.** Sign in as staff, click the account button (bottom-left) and enter a booth code, e.g. `B03`. You get a code good for 5 uses over 14 days. Send it to that company's recruiters.
- **QR signs.** Account button → *Print booth & entrance QR signs*. That gives one sign per booth plus the entrance, two per letter page.
  - Scanning a booth sign checks the student in, adds the company to "Companies I met" and puts them in the walk-up line. If they're within their FastPass window, they go in the FastPass line instead.
  - "Get a FastPass at the booth" only works within 10 minutes of scanning that booth's sign.
  - If a sign's QR gets shared around, rotate it with `select staff_rotate_token('B03');` and reprint that sign.
- **People without the app.** Recruiters can add walk-ups so wait times stay honest: `recruiter_add_walkups`. This is in the backend, but the page has no button for it yet.
- **Fair clock.** The seed turns on a demo clock fixed at 12:30 PM so you can test any day. Staff see a "+10 min (demo)" button on the Student tab, and a switch in the account panel. For the real fair:
  ```sql
  update public.fair set starts_at = '2026-09-22 12:00 America/Detroit', demo_now_min = null;
  ```
- **Editing employers.** Use `staff_upsert_booth`, for example:
  ```sql
  select staff_upsert_booth('{"code":"A15","sponsorship":"yes"}');
  ```
  Or edit the `booths` table directly in the Supabase Table Editor. Pages pick up changes within 5 minutes, or on reload.

## Testing locally

You need Postgres 16 and Python with `playwright` and `psycopg2-binary`.

```bash
./test/run.sh          # migrations + 40-step SQL scenario (rules, permissions, queue order)
./test/reset.sh && python3 test/e2e.py   # real page in headless Chrome against the local DB
```

`test/supabase_stub.sql` fakes the parts of Supabase the migrations need (auth schema, roles). Never run it on Supabase.

## Not done yet

- The **Ask FairLine** chatbot, the recap email and the "email unconfirmed employers" button are still the demo versions.
- **Student questions and reports.** Reports from signed-in students are stored and shown to staff. Questions the bot can't answer are not saved yet.
- **Fallback data.** The page still contains the built-in employer data, so it can draw the map instantly before the database answers. Remove it once you trust the backend.
- **Privacy.** Recruiters see the first name, major and level of students in their line. Check with Career Services before collecting more (FERPA).
