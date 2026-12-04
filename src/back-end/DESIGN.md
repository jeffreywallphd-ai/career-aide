# FairLine Back-End Design

The back end is a Supabase project defined by SQL. There is no application server: business rules live in Postgres functions that the browser calls. See `../front-end/DESIGN.md` for the client side.

## 1. Tech stack

| Layer | Technology |
|---|---|
| Platform | Supabase (Postgres, Auth, auto-generated RPC API, Realtime) |
| Database logic | SQL and PL/pgSQL, `SECURITY DEFINER` functions |
| Extension | `pgcrypto` (random tokens and invite codes) |
| Auth | Email magic link; role assigned by a trigger on `auth.users` |
| Tooling | Python 3 (`make_seed.py`, `patch_frontend.py`) |
| Tests | PostgreSQL 16, Bash, Python with `psycopg2` and `playwright` |

## 2. Files

| File | Role |
|---|---|
| `supabase/migrations/001_schema.sql` | Types, tables, indexes, row-level security, sign-up trigger, Realtime publication |
| `supabase/migrations/002_functions.sql` | Server functions and execute grants |
| `supabase/migrations/003_seed.sql` | Fair settings and reference data (372 employers, 132 majors, 277 jobs) |
| `tools/make_seed.py` | Builds the seed from data embedded in a front-end HTML file |
| `tools/patch_frontend.py` | Adds back-end hooks to an unwired front-end HTML file |
| `test/supabase_stub.sql` | Local stand-in for Supabase roles and `auth`. Never run on Supabase. |
| `test/reset.sh`, `test/run.sh`, `test/scenario.sql` | Rebuild the local database and run the rule scenario |
| `test/e2e_server.py`, `test/fake_supabase.js`, `test/e2e.py` | Serve `../front-end`, fake the Supabase client and drive a headless browser |

Run order for migrations: `001`, `002`, `003`.

## 3. How the files connect

```mermaid
flowchart TD
  subgraph migrations["supabase/migrations"]
    M1[001_schema.sql] --> M2[002_functions.sql] --> M3[003_seed.sql]
  end
  HTML["unwired front-end HTML"]
  HTML --> SEED[tools/make_seed.py]
  SEED -->|generates| M3
  HTML --> PATCH[tools/patch_frontend.py]
  PATCH -->|generates| IDX["../front-end/index.html"]
  RUN[test/run.sh] --> RESET[test/reset.sh]
  RUN --> SCEN[test/scenario.sql]
  RESET --> STUB[test/supabase_stub.sql]
  RESET --> migrations
  STUB --> DB[(local fl_test database)]
  migrations --> DB
  SCEN --> DB
  E2E[test/e2e.py] -->|starts| SRV[test/e2e_server.py]
  E2E -->|"setup and checks via psql"| DB
  E2E -->|substitutes for supabase-js| FAKE[test/fake_supabase.js]
  SRV -->|serves| FEDIR["../front-end"]
  SRV -->|"POST /rpc via psycopg2"| DB
  FAKE -->|POST /rpc| SRV
```

- `002` needs the tables and types from `001`; `003` fills those tables.
- In tests, `supabase_stub.sql` must run before the migrations.
- `e2e.py` expects a freshly reset database.

## 4. Architecture

```mermaid
flowchart LR
  FE["Front end (static site)"]
  subgraph Supabase
    AUTH[Auth]
    API["RPC API"]
    RT[Realtime]
    subgraph Postgres
      FN[SECURITY DEFINER functions]
      TB[(Tables with RLS)]
      TR[handle_new_user trigger]
    end
  end
  MAIL[Email sender]
  FE -->|magic link request| AUTH
  AUTH --> MAIL
  AUTH --> TR
  TR --> TB
  FE -->|"rpc + anon key or user token"| API
  API --> FN
  FN --> TB
  TB -->|publication| RT
  RT -->|changes filtered by RLS| FE
```

## 5. Data model

```mermaid
erDiagram
  industries ||--o{ booths : classifies
  booths ||--|| booth_secrets : has
  booths ||--o{ jobs : lists
  booths ||--o{ passes : receives
  booths ||--o{ queue_entries : queues
  booths ||--o{ checkins : records
  booths ||--o{ reports : about
  booths ||--o{ scans : scanned
  booths ||--o{ invites : for
  booths |o--o{ profiles : staffed_by
  profiles ||--o{ passes : holds
  profiles |o--o{ queue_entries : waits
  profiles ||--o{ checkins : makes
  profiles ||--o{ scans : makes
  profiles |o--o{ reports : files
  passes |o--o{ queue_entries : links
  occupancy ||--o{ occupancy_log : history
```

| Group | Tables |
|---|---|
| Fair settings | `fair` (one row), `fair_secrets` |
| Reference data | `industries`, `majors`, `booths`, `booth_secrets`, `jobs` |
| People | `profiles` (linked to `auth.users`), `staff_emails`, `invites` |
| Lines | `passes`, `queue_entries` |
| Activity | `scans`, `checkins`, `reports` |
| Rooms | `occupancy`, `occupancy_log` |

`booths.majors` and `jobs.majors` are integer arrays of `majors.id`, without a foreign key.

Enums: `user_role` (guest, student, recruiter, staff), `pass_status` (booked, arrived, served, noshow, released, cancelled), `queue_kind` (walk, fp), `queue_status` (waiting, served, noshow, left), `spon_status` (yes, no, unknown).

## 6. Security model
- Row-level security is enabled on every table. Insert, update and delete are revoked from `anon` and `authenticated`, so writes go through functions.
- `fair`, `industries`, `majors`, `booths` (active ones, or all for staff), `jobs` and `occupancy` are publicly readable.
- Users read their own profile, passes, queue entries, check-ins and scans. Recruiters also read their booth's passes, queue entries and check-ins. Staff read all of these, plus reports, invites, the occupancy log and the staff list.
- `fair_secrets` and `booth_secrets` have no read policy.
- Function execution is revoked by default, then granted per role.
- Roles: an email in `staff_emails` becomes staff, `@mtu.edu` becomes student, anything else is a guest until redeeming an invite.
- The `mtu.edu` rule is written into `handle_new_user`; changing `studentDomain` in the front end does not change it.

## 7. Functions

| Access | Functions |
|---|---|
| Public (`anon`, `authenticated`) | `fair_now`, `fair_bundle`, `booth_live`, `booth_windows`, `my_state`, `my_role`, `my_booth` |
| Signed in | `update_my_profile`, `redeem_invite`, `cancel_pass`, `hide_finished_passes`, `leave_line`, `report_booth` |
| Student or staff | `book_pass`, `get_pass_at_booth`, `move_pass`, `pass_front_of_line`, `scan_entrance`, `scan_booth` |
| Booth recruiter or staff | `recruiter_queue`, `recruiter_next`, `recruiter_add_walkups`, `recruiter_set_break`, `recruiter_set_ratio`, `recruiter_update_booth` |
| Staff | `staff_kpis`, `staff_set_clock`, `staff_bump_occupancy`, `staff_create_invite`, `staff_qr_tokens`, `staff_rotate_token`, `staff_upsert_booth`, `staff_resolve_report` |

Access above "Public" is checked inside each function; the database grant for those is to `authenticated`. Names starting with `_`, plus `expire_passes` and `handle_new_user`, are internal.

### Main response shapes
| Function | Returns |
|---|---|
| `fair_bundle` | `fair`, `ind`, `majors`, `emp`, `jobs` |
| `booth_live` | `now`, `demo`, `booths` (walk, fp, served, noshow, brk, ratio), `occ` |
| `booth_windows` | `booth`, `now`, `sameDay`, `windows` (start, left) |
| `my_state` | `signedIn`, `now`, `profile`, `passes`, `met`, `lines` |
| `recruiter_queue` | `booth`, `name`, `onBreak`, `ratio`, `now`, counts, `queue`, `upcoming` |
| `staff_kpis` | check-in, pass, no-show and sponsorship figures, `occ`, `occSeries`, `topLines`, `reports` |

## 8. Connections to the front end and external services

### Interfaces
| Interface | Protocol | Front-end user | Back-end target |
|---|---|---|---|
| Auth | HTTPS, `<supabaseUrl>/auth/v1` | `fairline-backend.js`, `qr-signs.html` (session) | Supabase Auth, then the `handle_new_user` trigger for new users |
| RPC | HTTPS `POST <supabaseUrl>/rest/v1/rpc/<name>` | `fairline-backend.js`, `qr-signs.html` | Functions in `002_functions.sql` |
| Realtime | WebSocket, `<supabaseUrl>/realtime/v1` | `fairline-backend.js` | `supabase_realtime` publication: `passes`, `queue_entries`, `booths`, `occupancy` |

The browser sends the public anon key, plus the user's token once signed in. The front end subscribes to every published table except `occupancy`.

### External tools and services
| Service | Used for | Configured in |
|---|---|---|
| Supabase | Database, Auth, RPC, Realtime | `../front-end/config.js`; migrations run in the SQL Editor or with the Supabase CLI |
| SMTP provider (for example Resend or SendGrid) | Magic link email for a real fair | Supabase dashboard; not set up in this code |
| Netlify | Hosting the static front end; Site URL for sign-in redirects | Netlify and Supabase dashboards |

### Endpoint map
Tables listed are those named directly in each function; helpers add their own. `expire_passes` updates `passes`, and `_book` locks a booth row and inserts into `passes`.

| Function | Called by | Reads | Writes | Helpers |
|---|---|---|---|---|
| `fair_now()` | none | `fair` | - | - |
| `fair_bundle()` | `fairline-backend.js` | `booths`, `fair`, `industries`, `jobs`, `majors` | - | - |
| `booth_live()` | `fairline-backend.js` | `booths`, `fair`, `occupancy`, `queue_entries` | - | `expire_passes` |
| `booth_windows(p_booth)` | `fairline-backend.js` | `booths`, `fair`, `passes`, `profiles` | - | - |
| `my_state()` | `fairline-backend.js` | `checkins`, `passes`, `profiles`, `queue_entries` | - | `expire_passes` |
| `update_my_profile(p_name, p_major, p_level)` | none | - | `profiles` | `my_state` |
| `redeem_invite(p_code)` | `fairline-backend.js` | - | `invites`, `profiles` | `my_state` |
| `book_pass(p_booth, p_start)` | `fairline-backend.js` | - | - | `_book`, `expire_passes`, `my_state` |
| `get_pass_at_booth(p_booth)` | `fairline-backend.js` | `booths`, `fair`, `passes`, `scans` | - | `_book`, `booth_windows`, `expire_passes`, `my_state` |
| `cancel_pass(p_pass)` | `fairline-backend.js` | - | `passes`, `queue_entries` | `my_state` |
| `move_pass(p_pass, p_start)` | `fairline-backend.js` | - | `passes` | `_book`, `my_state` |
| `pass_front_of_line(p_pass)` | `fairline-backend.js` | - | `passes`, `queue_entries` | `my_state` |
| `hide_finished_passes()` | `fairline-backend.js` | - | `passes` | `expire_passes`, `my_state` |
| `scan_entrance(p_token)` | `fairline-backend.js` | `fair_secrets` | `profiles`, `scans` | `my_state` |
| `scan_booth(p_booth, p_token)` | `fairline-backend.js` | `booth_secrets`, `booths`, `fair` | `checkins`, `passes`, `queue_entries`, `scans` | `expire_passes`, `my_state` |
| `leave_line(p_booth)` | none | - | `queue_entries` | `my_state` |
| `report_booth(p_booth, p_kind)` | `fairline-backend.js` | - | `reports` | - |
| `recruiter_queue(p_booth)` | `fairline-backend.js` | `booths`, `passes`, `profiles`, `queue_entries` | - | `_queue_order`, `expire_passes` |
| `recruiter_next(p_booth, p_outcome)` | `fairline-backend.js` | - | `booths`, `passes`, `queue_entries` | `_queue_order`, `recruiter_queue` |
| `recruiter_add_walkups(p_booth, p_count)` | none | - | `queue_entries` | `recruiter_queue` |
| `recruiter_set_break(p_booth, p_on)` | `fairline-backend.js` | - | `booths` | `recruiter_queue` |
| `recruiter_set_ratio(p_booth, p_ratio)` | `fairline-backend.js` | - | `booths` | `recruiter_queue` |
| `recruiter_update_booth(p_booth, p_sponsorship, p_levels)` | `fairline-backend.js` | `fair` | `booths` | - |
| `staff_kpis()` | `fairline-backend.js` | `booths`, `checkins`, `occupancy`, `occupancy_log`, `passes`, `queue_entries`, `reports`, `scans` | - | `expire_passes` |
| `staff_set_clock(p_min)` | `fairline-backend.js` | - | `fair` | `booth_live` |
| `staff_bump_occupancy(p_room, p_delta)` | `fairline-backend.js` | - | `occupancy`, `occupancy_log` | `staff_kpis` |
| `staff_create_invite(p_role, p_booth, p_max_uses, p_days)` | `fairline-backend.js` | - | `invites` | - |
| `staff_qr_tokens()` | `qr-signs.html` | `booth_secrets`, `booths`, `fair_secrets` | - | - |
| `staff_rotate_token(p_booth)` | none | - | `booth_secrets`, `fair_secrets` | `staff_qr_tokens` |
| `staff_upsert_booth(p)` | none | - | `booth_secrets`, `booths` | - |
| `staff_resolve_report(p_report)` | none | - | `reports` | `staff_kpis` |

## 9. Business rules
Defaults come from the `fair` and `booths` tables.

- Time is measured in minutes since the fair opened; `demo_now_min` overrides the real clock.
- The fair lasts 300 minutes with 15 minute FastPass windows.
- Each booth offers 2 passes per window, plus 1 same-day spot for users who scanned the entrance in the last 12 hours.
- A user holds at most 3 active passes, one per booth and one per window.
- Booking locks the booth row, so concurrent requests cannot take the same last spot.
- Check-in opens 5 minutes before a window. A booked pass is released more than 20 minutes after its start.
- A pass issued at the booth requires a scan of that booth within 10 minutes.
- The line serves one FastPass, then `merge_ratio` (1 or 2) walk-ups.
- `expire_passes` runs when certain functions are called, including the public `booth_live`. The migrations define no scheduled job.

## 10. Testing
From this folder, with local PostgreSQL 16 (the scripts use `su postgres`, so they expect Linux):

```bash
./test/run.sh
./test/reset.sh && python3 test/e2e.py
```

The browser test also needs the local `postgres` password that `e2e_server.py` expects. It uses a fake Supabase client, so it does not exercise real Auth or Realtime.

## 11. Known gaps
- `tools/original-index.html`, named in both Python tools, is not included. `../front-end/demo/updated-frontend.html` works as input.
- `patch_frontend.py` output lacks the Netlify additions found in `../front-end/index.html`.
- Several functions have no front-end control: `update_my_profile`, `leave_line`, `recruiter_add_walkups`, `staff_rotate_token`, `staff_upsert_booth`, `staff_resolve_report`.
- Unanswered chat questions are not stored.
- Report mapping exists: `reports.student_id` references `profiles.id`, so the database can link a report to a user account. The staff report list in the app does not show this ID.
- Recruiters see names, majors and levels of students in line. Review this for FERPA before collecting more.
- Supabase's built-in email sender is rate limited; use a dedicated SMTP sender for a real fair.
