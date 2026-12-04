// FairLine ↔ Supabase glue.
// The page (index.html) calls into window.FL from small hooks guarded by `FL.live`.
// This file owns: sign-in, loading fair data, live line counts, QR scan links,
// and turning every button press into a database call.

const CFG = window.FAIRLINE_CONFIG || {};
const DOMAIN = CFG.studentDomain || 'mtu.edu';
const SUPABASE_JS = 'https://esm.sh/@supabase/supabase-js@2';
const PENDING_KEY = 'fl_pending_scan';

const FL = (window.FL = {
  live: !!(CFG.supabaseUrl && CFG.supabaseAnonKey),
  bundle: null,        // fair_bundle(): employers, majors, jobs, fair settings
  startHour: null,
  startMinute: 0,
  demo: false,         // staff demo clock is on
  app: null,           // the Preact component
  sb: null,            // Supabase client
  session: null,
  me: null,            // my_state().profile
  caps: {},            // booth -> { t, w: { start: spotsLeft } }
  capPending: {},
});

let pendingState = {};
function set(patch) {
  if (FL.app) FL.app.setState(patch);
  else Object.assign(pendingState, patch);
}

async function rpc(fn, args) {
  const { data, error } = await FL.sb.rpc(fn, args || {});
  if (error) throw new Error(error.message || 'Something went wrong. Try again.');
  return data;
}

const esc = (s) => String(s == null ? '' : s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
function debounce(fn, ms) { let t; return (...a) => { clearTimeout(t); t = setTimeout(() => fn(...a), ms); }; }
function roleName(r) { return { student: 'Student', recruiter: 'Recruiter', staff: 'Career Services', guest: 'Guest' }[r] || r; }

// =====================================================================
// State from the server → component state
// =====================================================================

function applyBundle(b) {
  FL.bundle = b;
  FL.startHour = b.fair.startHour;
  FL.startMinute = b.fair.startMinute;
  FL.demo = !!b.fair.demo;
  if (FL.app) FL.app._db = null;          // rebuild employers/majors/jobs from the database
  set({ now: b.fair.now, dataTick: Date.now() });
}

function applyLive(l) {
  if (!l) return;
  FL.demo = !!l.demo;
  const codes = FL.app ? Object.keys(FL.app.db().CO) : Object.keys((FL.bundle && FL.bundle.emp) || {});
  const walk = {}, fp = {}, brk = {}, served = {}, noshow = {}, ratio = {};
  codes.forEach((c) => { walk[c] = 0; fp[c] = 0; });
  Object.entries(l.booths || {}).forEach(([c, v]) => {
    walk[c] = v.walk; fp[c] = v.fp; ratio[c] = v.ratio;
    if (v.brk) brk[c] = true;
    if (v.served) served[c] = v.served;
    if (v.noshow) noshow[c] = v.noshow;
  });
  const occ = l.occ || {};
  set({ walk, fp, brk, served, noshow, ratio, now: l.now, occ: { main: occ.main || 0, over: occ.over || 0 } });
}

function roleAllowed(r) {
  if (r === 'student') return true;
  const mine = FL.me && FL.me.role;
  if (r === 'recruiter') return mine === 'recruiter' || mine === 'staff';
  if (r === 'staff') return mine === 'staff';
  return false;
}

function applyMine(s) {
  if (!s) return;
  FL.me = (s.signedIn && s.profile) || null;
  const patch = { now: s.now };
  if (FL.me) {
    patch.passes = s.passes || [];
    patch.met = s.met || {};
    patch.entranceScanned = !!FL.me.entranceScanned;
  } else {
    patch.passes = []; patch.met = {}; patch.entranceScanned = false;
  }
  if (s.message) patch.checkMsg = s.message;
  if (FL.app && !roleAllowed(FL.app.state.role)) patch.role = 'student';
  FL.caps = {};
  set(patch);
  renderAccount();
}

function applyRec(q) {
  if (!q || !FL.app) return;
  const st = FL.app.state;
  const items = (q.queue || []).map((e) => ({ kind: e.kind === 'fp' ? 'fp' : 'walk', label: e.label }))
    .concat((q.upcoming || []).map((u) => ({ kind: 'fp', label: u.label })));
  const walk = Object.assign({}, st.walk), fp = Object.assign({}, st.fp), brk = Object.assign({}, st.brk);
  const served = Object.assign({}, st.served), noshow = Object.assign({}, st.noshow), ratio = Object.assign({}, st.ratio);
  walk[q.booth] = q.walk; fp[q.booth] = q.fp; served[q.booth] = q.served; noshow[q.booth] = q.noshow; ratio[q.booth] = q.ratio;
  if (q.onBreak) brk[q.booth] = true; else delete brk[q.booth];
  set({ recQ: { booth: q.booth, items }, walk, fp, brk, served, noshow, ratio, merge: q.ratio === 1 ? '1:1' : '1:2' });
}

function applyKpi(k) {
  if (!k || k.checkins === undefined) return;
  const occ = k.occ || {};
  set({
    kpi: k,
    reports: (k.reports || []).slice().reverse().map((r) => ({ code: r.code, kind: r.kind })),
    occ: { main: (occ.main && occ.main.count) || 0, over: (occ.over && occ.over.count) || 0 },
  });
}

// =====================================================================
// Refreshers
// =====================================================================

async function loadBundle() {
  try { applyBundle(await rpc('fair_bundle')); }
  catch (e) { console.warn('[FairLine] using built-in fair data:', e.message); }
}
async function refreshLive() { try { applyLive(await rpc('booth_live')); } catch (e) { console.warn('[FairLine] live', e.message); } }
async function refreshMe() {
  try { applyMine(await rpc('my_state')); } catch (e) { console.warn('[FairLine] me', e.message); }
}
async function refreshRec() {
  if (!FL.app || !FL.me) return;
  const st = FL.app.state;
  if (st.role === 'student') return;
  const booth = st.sel;
  const ok = FL.me.role === 'staff' || (FL.me.role === 'recruiter' && FL.me.booth === booth);
  if (!ok) { set({ recQ: null }); return; }
  try { applyRec(await rpc('recruiter_queue', { p_booth: booth })); } catch (e) { console.warn('[FairLine] queue', e.message); }
}
async function refreshKpis() {
  if (!FL.app || !FL.me || FL.me.role !== 'staff' || FL.app.state.role !== 'staff') return;
  try { applyKpi(await rpc('staff_kpis')); } catch (e) { console.warn('[FairLine] kpis', e.message); }
}

// FastPass windows for one booth, fetched when the booth card is open.
FL.capLeft = function (code, start) {
  const c = FL.caps[code];
  const fresh = c && Date.now() - c.t < 15000;
  if (!fresh && !FL.capPending[code] && FL.sb) {
    FL.capPending[code] = true;
    rpc('booth_windows', { p_booth: code })
      .then((d) => { const w = {}; (d.windows || []).forEach((x) => { w[x.start] = x.left; }); FL.caps[code] = { t: Date.now(), w }; })
      .catch(() => { FL.caps[code] = { t: Date.now(), w: {} }; })
      .finally(() => { delete FL.capPending[code]; set({ capTick: Date.now() }); });
  }
  return c ? (c.w[start] || 0) : 0;
};

// =====================================================================
// Actions called from the page
// =====================================================================

function needSignIn(msg) {
  if (FL.session) return false;
  openAccount(msg || 'Sign in with your @' + DOMAIN + ' email to use FastPass and check-in.');
  return true;
}

FL.call = async function (app, fn, args) {
  if (needSignIn()) return null;
  try {
    const d = await rpc(fn, args);
    if (d && d.passes) applyMine(d);
    else if (d && d.message) set({ checkMsg: d.message });
    FL.caps = {};
    refreshLive();
    return d;
  } catch (e) {
    set({ checkMsg: e.message });
    toast(e.message);
    return null;
  }
};

function addToRoute(code) {
  const r = FL.app.state.route;
  if (r.indexOf(code) < 0) set({ route: r.concat([code]) });
}

FL.book = async function (app, code, start) {
  const d = await FL.call(app, 'book_pass', { p_booth: code, p_start: start });
  if (d) { set({ pick: null, checkMsg: 'FastPass booked for ' + app.win(start) + '.' }); addToRoute(code); }
};

FL.getPass = async function (app, code) {
  const d = await FL.call(app, 'get_pass_at_booth', { p_booth: code });
  if (d) addToRoute(code);
};

FL.checkIn = function (app, code) {
  if (needSignIn('Sign in with your @' + DOMAIN + ' email, then scan the QR code on the booth ' + code + ' sign.')) return;
  if ('BarcodeDetector' in window && navigator.mediaDevices) return openScanner(code);
  set({ checkMsg: 'Point your phone camera at the QR code on the booth ' + code + ' sign. It opens FairLine and checks you in.' });
};

FL.report = function (app, code, kind) {
  if (!FL.session) return;            // the page still shows "thanks"; anonymous reports are not stored
  rpc('report_booth', { p_booth: code, p_kind: kind }).catch((e) => toast(e.message));
};

FL.setRole = function (app, r) {
  if (!roleAllowed(r)) {
    openAccount(r === 'recruiter'
      ? 'Recruiters: sign in with your work email, then enter the invite code from Career Services.'
      : 'The Career Services view is for staff accounts.');
    return;
  }
  const patch = { role: r };
  if (r === 'recruiter' && FL.me.role === 'recruiter' && FL.me.booth) patch.sel = FL.me.booth;
  set(patch);
  setTimeout(() => { refreshRec(); refreshKpis(); }, 0);
};

FL.recCall = async function (app, fn, args) {
  try {
    const d = await rpc(fn, args);
    if (fn === 'recruiter_update_booth') { loadBundle(); toast('Saved. Students now see this as confirmed.'); }
    else applyRec(d);
    refreshLive();
  } catch (e) { toast(e.message); }
};

FL.staffCall = async function (app, fn, args) {
  try { applyKpi(await rpc(fn, args)); } catch (e) { toast(e.message); }
};

FL.advance = async function (app) {
  try {
    applyLive(await rpc('staff_set_clock', { p_min: Math.min((app.state.now || 0) + 10, 300) }));
    refreshMe();
  } catch (e) { toast(e.message); }
};
FL.canAdvance = () => !!(FL.me && FL.me.role === 'staff' && FL.demo);

FL.kpiCards = function (k) {
  return [
    { label: 'Booth check-ins', value: Number(k.checkins).toLocaleString(), note: 'from booth QR scans · ' + k.students + (k.students === 1 ? ' student' : ' students') },
    { label: 'FastPasses issued', value: k.issued, note: 'booked ahead or at the booth' },
    { label: 'No-show rate', value: k.noshowRate + '%', note: 'released or marked no-show' },
    { label: 'Sponsorship verified', value: k.verified + ' / ' + k.booths, note: 'employers with a confirmed answer' },
  ];
};

// =====================================================================
// QR scan links: ?scan=A15&t=<token>  and  ?entrance=<token>
// =====================================================================

function readScanFromUrl(href) {
  let u;
  try { u = new URL(href, location.href); } catch (e) { return null; }
  const p = u.searchParams;
  if (p.get('scan') && p.get('t')) return { booth: p.get('scan').toUpperCase(), token: p.get('t'), at: Date.now() };
  if (p.get('entrance')) return { entrance: p.get('entrance'), at: Date.now() };
  return null;
}

async function processScan(scan) {
  if (!scan) return;
  if (!FL.session) {
    try { localStorage.setItem(PENDING_KEY, JSON.stringify(scan)); } catch (e) { /* private mode */ }
    openAccount(scan.booth
      ? 'Sign in with your @' + DOMAIN + ' email to check in at booth ' + scan.booth + '. You only do this once.'
      : 'Sign in with your @' + DOMAIN + ' email to unlock same-day FastPass spots.');
    return;
  }
  try { localStorage.removeItem(PENDING_KEY); } catch (e) { /* ignore */ }
  try {
    const d = scan.entrance
      ? await rpc('scan_entrance', { p_token: scan.entrance })
      : await rpc('scan_booth', { p_booth: scan.booth, p_token: scan.token });
    applyMine(d);
    if (scan.entrance) set({ here: 'entrance' });
    if (scan.booth && FL.app) FL.app.openBooth(scan.booth);
    set({ checkMsg: d.message });
    toast(d.message);
    refreshLive();
  } catch (e) { toast(e.message); set({ checkMsg: e.message }); }
}

function takePendingScan() {
  const fromUrl = readScanFromUrl(location.href);
  if (fromUrl) {
    const u = new URL(location.href);
    ['scan', 't', 'entrance'].forEach((k) => u.searchParams.delete(k));
    history.replaceState(null, '', u.pathname + u.search + u.hash);
    return fromUrl;
  }
  try {
    const s = JSON.parse(localStorage.getItem(PENDING_KEY) || 'null');
    if (s && Date.now() - s.at < 30 * 60 * 1000) return s;
  } catch (e) { /* ignore */ }
  return null;
}

// In-app scanner for browsers with BarcodeDetector (Chrome on Android, etc.).
let scanner = null;
async function openScanner(code) {
  closeScanner();
  const wrap = document.createElement('div');
  wrap.setAttribute('role', 'dialog');
  wrap.setAttribute('aria-label', 'Scan booth QR code');
  wrap.style.cssText = 'position:fixed;inset:0;z-index:10001;background:rgba(20,20,20,0.92);display:flex;flex-direction:column;align-items:center;justify-content:center;gap:14px;padding:20px;font-family:"IBM Plex Sans",system-ui,sans-serif;color:#fff';
  wrap.innerHTML = '<div style="font-size:16px;font-weight:700">Scan the QR on the booth ' + esc(code) + ' sign</div>' +
    '<video playsinline muted style="width:min(86vw,420px);aspect-ratio:1;object-fit:cover;border-radius:14px;border:3px solid #FFCD00;background:#000"></video>' +
    '<button type="button" style="height:44px;padding:0 20px;border-radius:10px;border:1px solid #fff;background:transparent;color:#fff;font-size:15px;font-weight:600;cursor:pointer">Cancel</button>';
  document.body.appendChild(wrap);
  const video = wrap.querySelector('video');
  wrap.querySelector('button').onclick = closeScanner;
  try {
    const stream = await navigator.mediaDevices.getUserMedia({ video: { facingMode: 'environment' } });
    const detector = new window.BarcodeDetector({ formats: ['qr_code'] });
    scanner = { wrap, stream, timer: null };
    video.srcObject = stream;
    await video.play();
    scanner.timer = setInterval(async () => {
      try {
        const found = await detector.detect(video);
        if (!found.length) return;
        const scan = readScanFromUrl(found[0].rawValue);
        if (!scan) { toast('That QR code is not a FairLine booth sign.'); return; }
        closeScanner();
        processScan(scan);
      } catch (e) { /* keep trying */ }
    }, 350);
  } catch (e) {
    closeScanner();
    set({ checkMsg: 'Camera not available. Point your phone camera at the QR code on the booth ' + code + ' sign instead.' });
  }
}
function closeScanner() {
  if (!scanner) { const w = document.querySelector('[aria-label="Scan booth QR code"]'); if (w) w.remove(); return; }
  clearInterval(scanner.timer);
  scanner.stream && scanner.stream.getTracks().forEach((t) => t.stop());
  scanner.wrap.remove();
  scanner = null;
}

// =====================================================================
// Account button + panel (plain DOM, outside the Preact tree)
// =====================================================================

let acctBtn = null, acctPanel = null, panelMsg = '';
const FONT = 'font-family:"IBM Plex Sans",system-ui,sans-serif;';
const BTN = 'height:40px;padding:0 14px;border-radius:8px;font-size:14px;font-weight:600;cursor:pointer;' + FONT;
const BTN_DARK = BTN + 'background:#141414;color:#fff;border:1px solid #141414;';
const BTN_LIGHT = BTN + 'background:#fff;color:#141414;border:1px solid #B9B5AA;';
const INPUT = 'height:40px;padding:0 12px;border-radius:8px;border:1px solid #B9B5AA;font-size:15px;min-width:0;flex:1 1 auto;' + FONT;

function mountAccount() {
  if (acctBtn) return;
  acctBtn = document.createElement('button');
  acctBtn.type = 'button';
  acctBtn.style.cssText = 'position:fixed;left:12px;bottom:calc(12px + env(safe-area-inset-bottom,0px));z-index:9999;height:38px;padding:0 14px;border-radius:19px;border:1px solid #141414;background:#FFCD00;color:#141414;font-size:13px;font-weight:700;cursor:pointer;box-shadow:0 2px 10px rgba(0,0,0,0.18);' + FONT;
  acctBtn.onclick = () => (acctPanel ? closeAccount() : openAccount());
  document.body.appendChild(acctBtn);
  renderAccount();
}

function renderAccount() {
  if (!acctBtn) return;
  if (!FL.session) acctBtn.textContent = 'Sign in';
  else if (!FL.me) acctBtn.textContent = 'Signing in…';
  else acctBtn.textContent = '● ' + (FL.me.name || FL.me.email) + ' · ' + roleName(FL.me.role) + (FL.me.booth ? ' ' + FL.me.booth : '');
  if (acctPanel) fillPanel();
}

function openAccount(msg) {
  panelMsg = msg || '';
  if (!acctPanel) {
    acctPanel = document.createElement('div');
    acctPanel.setAttribute('role', 'dialog');
    acctPanel.setAttribute('aria-label', 'FairLine account');
    acctPanel.style.cssText = 'position:fixed;left:12px;bottom:calc(58px + env(safe-area-inset-bottom,0px));z-index:10000;width:min(360px,calc(100vw - 24px));max-height:calc(100vh - 90px);overflow:auto;box-sizing:border-box;padding:16px;border-radius:12px;background:#fff;border:1px solid #141414;box-shadow:0 8px 30px rgba(0,0,0,0.25);color:#141414;font-size:14px;line-height:1.45;' + FONT;
    document.body.appendChild(acctPanel);
  }
  fillPanel();
}
function closeAccount() { if (acctPanel) acctPanel.remove(); acctPanel = null; panelMsg = ''; }

function fillPanel() {
  const p = acctPanel;
  const note = panelMsg ? '<div style="padding:10px 12px;border-radius:8px;background:#FFF4D6;border:1px solid #E3C76A;margin-bottom:12px">' + esc(panelMsg) + '</div>' : '';
  const head = '<div style="display:flex;align-items:center;justify-content:space-between;margin-bottom:10px"><strong style="font-size:16px">FairLine account</strong><button type="button" data-a="close" aria-label="Close" style="border:0;background:none;font-size:20px;cursor:pointer;line-height:1">×</button></div>';

  if (!FL.session) {
    p.innerHTML = head + note +
      '<p style="margin:0 0 10px">Students: use your <strong>@' + esc(DOMAIN) + '</strong> email. Recruiters: use your work email, then enter the invite code from Career Services.</p>' +
      '<form data-a="signin" style="display:flex;gap:8px"><input type="email" required autocomplete="email" placeholder="you@' + esc(DOMAIN) + '" style="' + INPUT + '"><button style="' + BTN_DARK + '">Send link</button></form>' +
      '<div data-a="status" style="margin-top:10px;color:#3D3C38"></div>';
    p.querySelector('[data-a="signin"]').onsubmit = async (ev) => {
      ev.preventDefault();
      const email = p.querySelector('input').value.trim().toLowerCase();
      const status = p.querySelector('[data-a="status"]');
      status.textContent = 'Sending…';
      const { error } = await FL.sb.auth.signInWithOtp({ email, options: { emailRedirectTo: location.origin + location.pathname } });
      status.textContent = error ? error.message
        : 'Check ' + email + ' for a sign-in link. Open it on this device.' +
          (email.endsWith('@' + DOMAIN) ? '' : ' (Not an @' + DOMAIN + ' address, so you will need an invite code to do more than browse.)');
    };
  } else {
    const me = FL.me || {};
    let html = head + note +
      '<div style="margin-bottom:12px">' + esc(me.email || '') + '<br><strong>' + esc(roleName(me.role || 'guest')) + '</strong>' + (me.booth ? ' · booth ' + esc(me.booth) : '') + '</div>';
    if (me.role === 'guest' || me.role === 'recruiter') {
      html += '<form data-a="invite" style="display:flex;gap:8px;margin-bottom:12px"><input placeholder="Invite code" autocapitalize="characters" style="' + INPUT + '"><button style="' + BTN_DARK + '">' + (me.role === 'guest' ? 'Redeem' : 'Switch booth') + '</button></form>';
    }
    if (me.role === 'staff') {
      html += '<div style="border-top:1px solid #DDD9CF;padding-top:12px;margin-bottom:12px;display:flex;flex-direction:column;gap:8px">' +
        '<strong>Career Services tools</strong>' +
        '<form data-a="mkinvite" style="display:flex;gap:8px"><input placeholder="Booth, e.g. B03" style="' + INPUT + '"><button style="' + BTN_DARK + '">Recruiter invite</button></form>' +
        '<div data-a="invout" style="font-family:\'IBM Plex Mono\',monospace"></div>' +
        '<a href="qr-signs.html" target="_blank" rel="noopener" style="' + BTN_LIGHT + 'display:flex;align-items:center;justify-content:center;text-decoration:none">Print booth & entrance QR signs</a>' +
        '<button type="button" data-a="clock" style="' + BTN_LIGHT + '">' + (FL.demo ? 'Demo clock is on · switch to real time' : 'Real clock · switch to demo clock (12:30)') + '</button>' +
        '</div>';
    }
    html += '<button type="button" data-a="signout" style="' + BTN_LIGHT + 'width:100%">Sign out</button>';
    p.innerHTML = html;
    const inv = p.querySelector('[data-a="invite"]');
    if (inv) inv.onsubmit = async (ev) => {
      ev.preventDefault();
      try { applyMine(await rpc('redeem_invite', { p_code: inv.querySelector('input').value })); panelMsg = 'You are set up as a recruiter. Tap "Recruiter" at the top.'; fillPanel(); }
      catch (e) { panelMsg = e.message; fillPanel(); }
    };
    const mk = p.querySelector('[data-a="mkinvite"]');
    if (mk) mk.onsubmit = async (ev) => {
      ev.preventDefault();
      const booth = mk.querySelector('input').value.trim().toUpperCase();
      const out = p.querySelector('[data-a="invout"]');
      try { const code = await rpc('staff_create_invite', { p_role: 'recruiter', p_booth: booth, p_max_uses: 5, p_days: 14 }); out.textContent = booth + ' invite: ' + code + ' (5 uses, 14 days)'; }
      catch (e) { out.textContent = e.message; }
    };
    const clk = p.querySelector('[data-a="clock"]');
    if (clk) clk.onclick = async () => {
      try { applyLive(await rpc('staff_set_clock', { p_min: FL.demo ? null : 30 })); refreshMe(); fillPanel(); }
      catch (e) { toast(e.message); }
    };
    p.querySelector('[data-a="signout"]').onclick = async () => { await FL.sb.auth.signOut(); closeAccount(); };
  }
  p.querySelector('[data-a="close"]').onclick = closeAccount;
}

let toastEl = null, toastT = null;
function toast(msg) {
  if (!msg) return;
  if (!toastEl) {
    toastEl = document.createElement('div');
    toastEl.setAttribute('role', 'status');
    toastEl.style.cssText = 'position:fixed;left:50%;transform:translateX(-50%);bottom:calc(64px + env(safe-area-inset-bottom,0px));z-index:10002;max-width:min(520px,calc(100vw - 24px));padding:12px 16px;border-radius:10px;background:#141414;color:#fff;font-size:14px;box-shadow:0 6px 24px rgba(0,0,0,0.3);' + FONT;
    document.body.appendChild(toastEl);
  }
  toastEl.textContent = msg;
  toastEl.style.display = 'block';
  clearTimeout(toastT);
  toastT = setTimeout(() => { toastEl.style.display = 'none'; }, 5000);
}
FL.toast = toast;

// =====================================================================
// Start-up
// =====================================================================

FL.attach = function (app) {
  FL.app = app;
  if (Object.keys(pendingState).length) { const p = pendingState; pendingState = {}; app.setState(p); }
  if (FL.bundle) { app._db = null; app.setState({ dataTick: Date.now() }); }
  if (FL.live) mountAccount();
};

let lastWatch = '';
async function init() {
  let createClient;
  try { ({ createClient } = await import(SUPABASE_JS)); }
  catch (e) { console.error('[FairLine] could not load Supabase', e); toast('Could not reach the FairLine server. Showing saved fair data.'); return; }

  FL.sb = createClient(CFG.supabaseUrl, CFG.supabaseAnonKey, { auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: true } });
  const pendingScan = takePendingScan();

  loadBundle().then(refreshLive);

  const { data } = await FL.sb.auth.getSession();
  FL.session = data.session;
  renderAccount();
  if (FL.session) await refreshMe();
  if (pendingScan) processScan(pendingScan);

  FL.sb.auth.onAuthStateChange((event, session) => {
    const was = !!FL.session;
    FL.session = session;
    if (!session) { FL.me = null; applyMine({ signedIn: false, now: FL.app ? FL.app.state.now : 0 }); return; }
    if (!was || event === 'SIGNED_IN') {
      refreshMe().then(() => {
        const s = takePendingScan();
        if (s) processScan(s);
        if (acctPanel) { panelMsg = ''; fillPanel(); }
      });
    }
  });

  // live updates: database changes push here (RLS decides what each person receives)
  const bump = debounce(() => { refreshLive(); if (FL.session) { refreshMe(); refreshRec(); } }, 400);
  FL.sb.channel('fairline')
    .on('postgres_changes', { event: '*', schema: 'public', table: 'passes' }, bump)
    .on('postgres_changes', { event: '*', schema: 'public', table: 'queue_entries' }, bump)
    .on('postgres_changes', { event: 'UPDATE', schema: 'public', table: 'booths' }, bump)
    .subscribe();

  // polling as a safety net (and for the clock)
  setInterval(() => { if (!document.hidden) refreshLive(); }, 15000);
  setInterval(() => { if (!document.hidden && FL.session) refreshMe(); }, 30000);
  setInterval(() => { if (!document.hidden && FL.session) refreshRec(); }, 8000);
  setInterval(() => { if (!document.hidden && FL.session) refreshKpis(); }, 20000);
  setInterval(() => { if (!document.hidden) loadBundle(); }, 5 * 60000);
  // react quickly when the selected booth or the view changes
  setInterval(() => {
    if (!FL.app || !FL.session) return;
    const w = FL.app.state.role + '|' + FL.app.state.sel;
    if (w !== lastWatch) { lastWatch = w; refreshRec(); refreshKpis(); }
  }, 700);
}

if (FL.live) init();
