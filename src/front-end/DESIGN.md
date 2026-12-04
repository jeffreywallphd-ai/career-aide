# FairLine Front-End Design

FairLine is a career fair map for Michigan Tech students, recruiters and Career Services. This folder is a static site with no build step. It talks to a Supabase back end (see `../back-end/DESIGN.md`), or runs as a self-contained demo when `config.js` is blank.

## 1. Tech stack

| Layer | Technology | Notes |
|---|---|---|
| Markup and styles | HTML5, CSS | Styles are inline `style` strings plus small `<style>` blocks. No CSS files or framework. |
| Language | JavaScript (ES modules) | No TypeScript, bundler or `package.json`. |
| UI runtime | Preact-style library with `htm` tagged templates | Minified and inlined in `index.html`. Identified from the code; the version is not stated. It is not the React package. |
| Back-end client | `@supabase/supabase-js@2` | Loaded at run time from `https://esm.sh`. |
| QR generation | `qrcode@1.5.4` | Loaded from `esm.sh`, used only by `qr-signs.html`. |
| QR scanning | `BarcodeDetector` and `getUserMedia` | Where unsupported, the user scans with the phone camera app, which opens a link. |
| Compass | `DeviceOrientationEvent` | Orients the map on phones. |
| Browser storage | `localStorage` | `fl_pending_scan` holds a scan until sign-in (30 minute limit). supabase-js also persists the session. |
| Fonts | IBM Plex Sans and IBM Plex Mono | Google Fonts. |
| Hosting | Netlify (static) | `index.html` carries a Netlify comment and a `/.netlify/scripts/hud` script tag. |

## 2. Files

| File | Role | Depends on |
|---|---|---|
| `index.html` | The app: UI runtime, `Component` class, embedded fair data, map, filters, jobs, chat, recruiter and staff views | `config.js`, `fairline-backend.js`, Google Fonts |
| `config.js` | Sets `window.FAIRLINE_CONFIG`: `supabaseUrl`, `supabaseAnonKey`, `studentDomain` | Nothing |
| `fairline-backend.js` | Creates `window.FL`: sign-in, data loading, live updates, actions, QR handling, account panel, toasts | `config.js`, supabase-js |
| `qr-signs.html` | Staff page that prints booth and entrance QR signs | `config.js`, supabase-js, qrcode, an existing staff session |
| `demo/updated-frontend.html` | The app without back-end hooks. Standalone. | Google Fonts |

## 3. How the files connect

```mermaid
flowchart LR
  subgraph Browser
    CFG[config.js]
    IDX["index.html (Preact component)"]
    FL["fairline-backend.js (window.FL)"]
    QR[qr-signs.html]
    LS[(localStorage)]
  end
  CFG -->|FAIRLINE_CONFIG| FL
  CFG -->|FAIRLINE_CONFIG| QR
  IDX -->|"attach, actions"| FL
  FL -->|"setState, bundle"| IDX
  FL -->|opens link| QR
  FL <--> LS
  FL -->|"supabase-js: auth, rpc, realtime"| SB[(Supabase)]
  QR -->|"supabase-js: session, rpc"| SB
  ESM[esm.sh CDN] --> FL
  ESM --> QR
  IDX -->|favicons| GF[Google favicon service]
  IDX -->|fonts| FONTS[Google Fonts]
  IDX -->|outbound links| EXT["Indeed, h1bgrader, employer sites"]
```

### Load order
1. `index.html` loads `config.js` (classic script), which sets the configuration.
2. `fairline-backend.js` and the inline app are ES modules and run in document order. `window.FL` is created first, with `FL.live` true only if both the URL and key are set.
3. The component mounts into `#app` and calls `FL.attach(this)`.
4. If live, `init()` imports supabase-js, reads any scan link, calls `fair_bundle` and `booth_live`, restores the session, subscribes to Realtime and starts polling.

### Contract between `index.html` and `fairline-backend.js`
The page guards each hook with `window.FL && FL.live`.

| Direction | Interface |
|---|---|
| Page to FL | `attach`, `setRole`, `book`, `getPass`, `checkIn`, `call`, `recCall`, `staffCall`, `report`, `advance`, `canAdvance`, `capLeft`, `kpiCards` |
| Page reads | `FL.live`, `FL.bundle`, `FL.startHour`, `FL.startMinute` |
| FL to page | `app.setState(...)` with `walk`, `fp`, `brk`, `served`, `noshow`, `ratio`, `occ`, `now`, `passes`, `met`, `entranceScanned`, `recQ`, `merge`, `kpi`, `reports`, `checkMsg`, `role`, `sel`, `route`, `pick`, `here` |
| FL to page | Sets `app._db = null` so `db()` rebuilds from server data, and calls `app.openBooth(code)` after a booth scan |

The account button, account panel, scanner overlay and toasts are plain DOM elements outside the component tree.

## 4. Inside `index.html`

| Part | Responsibility |
|---|---|
| Inline UI runtime | Rendering and `htm` templates |
| `class Component` | All application state |
| `db()` | Builds employers, majors, jobs and industries from `FL.bundle`, falling back to embedded `FAIRDATA`, `JOBDATA` and `H1B` |
| `booth()`, `fit()`, `measureRoute()` | Map tiles, major matching, route drawing |
| `startCompass()`, `compassHeading()` | Phone compass |
| `answer()`, `ask()` | "Ask FairLine" chat. Rule-based, in the browser, with no API call. |
| `renderVals()` and `render` | View model and template |

Roles in the interface are Student, Recruiter and Career Services. The mobile layout applies below 760 px width.

## 5. Back-end connections

All server traffic goes through supabase-js. There is no custom REST server. Each function below is a Postgres function called with `supabase.rpc(name, args)`, which maps to `POST <supabaseUrl>/rest/v1/rpc/<name>`.

### 5.1 Authentication
| Call | Where | Purpose |
|---|---|---|
| `auth.signInWithOtp` | `fairline-backend.js` | Email magic link, redirecting to the current page |
| `auth.getSession` | `fairline-backend.js`, `qr-signs.html` | Restore the session |
| `auth.onAuthStateChange` | `fairline-backend.js` | React to sign-in and sign-out |
| `auth.signOut` | `fairline-backend.js` | Sign out |

### 5.2 RPC endpoints used

| Function (arguments) | Access | Triggered by |
|---|---|---|
| `fair_bundle()` | Public | Start-up, every 5 min, after a recruiter booth update |
| `booth_live()` | Public | Start-up, every 15 s, Realtime, after actions |
| `booth_windows(p_booth)` | Public | `FL.capLeft`, cached 15 s per booth |
| `my_state()` | Public (returns signed-out state) | Sign-in, every 30 s, Realtime |
| `redeem_invite(p_code)` | Signed in | Account panel |
| `book_pass(p_booth, p_start)` | Student or staff | Book a window |
| `get_pass_at_booth(p_booth)` | Student or staff | Get a pass at the booth |
| `move_pass(p_pass, p_start)` | Student or staff | Move a pass |
| `pass_front_of_line(p_pass)` | Student or staff | Keep a pass through a booth break |
| `cancel_pass(p_pass)` | Signed in, own pass | Cancel |
| `hide_finished_passes()` | Signed in | Clear expired passes |
| `scan_entrance(p_token)` | Student or staff | `?entrance=` link or scanner |
| `scan_booth(p_booth, p_token)` | Student or staff | `?scan=&t=` link or scanner |
| `report_booth(p_booth, p_kind)` | Signed in | Report wrong information |
| `recruiter_queue(p_booth)` | Booth recruiter or staff | Every 8 s and on booth or view change |
| `recruiter_next(p_booth, p_outcome)` | Booth recruiter or staff | Next or No-show |
| `recruiter_set_break(p_booth, p_on)` | Booth recruiter or staff | Break toggle |
| `recruiter_set_ratio(p_booth, p_ratio)` | Booth recruiter or staff | Merge ratio |
| `recruiter_update_booth(p_booth, p_sponsorship, p_levels)` | Booth recruiter or staff | Confirm sponsorship and levels |
| `staff_kpis()` | Staff | Dashboard, every 20 s |
| `staff_bump_occupancy(p_room, p_delta)` | Staff | Occupancy clickers |
| `staff_set_clock(p_min)` | Staff | Demo clock |
| `staff_create_invite(p_role, p_booth, p_max_uses, p_days)` | Staff | Account panel |
| `staff_qr_tokens()` | Staff | `qr-signs.html` |

Available in the database but not called by any front-end file: `fair_now`, `update_my_profile`, `leave_line`, `recruiter_add_walkups`, `staff_rotate_token`, `staff_upsert_booth`, `staff_resolve_report`.

### 5.3 Realtime and polling
Channel `fairline` listens for `postgres_changes` on `passes` (all events), `queue_entries` (all events) and `booths` (updates). Events are debounced by 400 ms, then refresh live counts, user state and the recruiter queue. `occupancy` is not subscribed and refreshes by polling. Polling pauses while the tab is hidden, except the 700 ms local check for booth or view changes.

### 5.4 QR links
| Link | Handling |
|---|---|
| `/?scan=<booth>&t=<token>` | Parsed, removed from the address bar, sent to `scan_booth` |
| `/?entrance=<token>` | Parsed, removed, sent to `scan_entrance` |

## 6. Key flows

```mermaid
sequenceDiagram
  participant S as Student
  participant P as index.html
  participant F as fairline-backend.js
  participant D as Supabase
  S->>F: Open booth QR link
  alt not signed in
    F->>F: save scan in localStorage
    F->>D: signInWithOtp
    D-->>S: email magic link
    S->>F: return through link
  end
  F->>D: rpc scan_booth
  D-->>F: user state and message
  F->>P: setState and openBooth
  D-->>F: Realtime change
  F->>D: rpc booth_live, my_state
```

## 7. Offline demo mode and failures
- With a blank `config.js`, `FL.live` is false: embedded data and simulated lines are used and nothing is sent to Supabase.
- If supabase-js cannot load, a message is shown and saved fair data is displayed.
- If `fair_bundle` fails, the embedded data remains.

## 8. Known gaps
- The chat, recap email and "email unconfirmed employers" button are demo features.
- The majors dropdown is built from the embedded list (`MAJLIST: FAIRDATA.majors`), even in live mode, so majors added in the database would not appear there.
- Report mapping exists: `reports.student_id` references `profiles.id`, so the database can link a report to a user account. The staff report list in the app does not show this ID.
- Reports from signed-out visitors show a thank-you but are not stored.
- There is no source for the minified inline code and no build pipeline.
- `win()` assumes 15 minute windows and a PM label.
