"""Turn the deployed FairLine page into the Supabase-connected version.

Usage: python3 tools/patch_frontend.py tools/original-index.html ../front-end/index.html

Every edit is a guarded hook: `if (window.FL && FL.live) ...`. With config.js left
blank, FL.live is false and the page behaves exactly like the original demo.
Each replacement must match exactly once, so if the source changes the script
stops instead of silently producing a broken page.
"""
import sys

src, dst = sys.argv[1], sys.argv[2]
s = open(src, encoding="utf-8").read()
LIVE = "(window.FL && FL.live)"


def rep(old, new, count=1):
    global s
    n = s.count(old)
    if n != count:
        raise SystemExit("expected %d match(es), found %d for:\n%s" % (count, n, old[:200]))
    s = s.replace(old, new)


# ---------------------------------------------------------------- page shell
# drop the comment Netlify injects (it re-adds it on deploy)
start = s.find("<!-- This site is hosted on Netlify.")
if start >= 0:
    s = s[:start] + s[s.find("-->", start) + 3:]
rep('<div id="app"></div>',
    '<div id="app"></div>\n<script src="config.js"></script>\n<script type="module" src="fairline-backend.js"></script>')

# ---------------------------------------------------------------- initial state
rep("    var walk = {}, fp = {};",
    "    var walk = {}, fp = {};\n    var LIVE0 = " + LIVE + ";")
rep("      walk[k] = cr === 'high' ? 14 : (cr === 'med' ? 7 : 2);\n      fp[k] = cr === 'low' ? 0 : 2;",
    "      walk[k] = LIVE0 ? 0 : (cr === 'high' ? 14 : (cr === 'med' ? 7 : 2));\n      fp[k] = LIVE0 ? 0 : (cr === 'low' ? 0 : 2);")
rep("reports: [{ code: 'C58', kind: 'Major tag wrong' }, { code: 'A47', kind: 'Major tag wrong' }, { code: 'C49', kind: 'Says all majors' }],",
    "reports: LIVE0 ? [] : [{ code: 'C58', kind: 'Major tag wrong' }, { code: 'A47', kind: 'Major tag wrong' }, { code: 'C49', kind: 'Says all majors' }],")
rep("occ: { main: 612, over: 240 }", "occ: LIVE0 ? { main: 0, over: 0 } : { main: 612, over: 240 }")
rep("componentDidMount() {\n    var self = this;",
    "componentDidMount() {\n    var self = this;\n    if (window.FL) window.FL.attach(this);")

# ---------------------------------------------------------------- data from the database
rep("    var IND = {", "    var LIVE = (typeof window !== 'undefined' && window.FL && window.FL.bundle) || null;\n    var SRC = LIVE || FAIRDATA;\n    var IND = {")
rep("    var MAJ = {}, MCOUNT = {};", "    if (LIVE && LIVE.ind) IND = LIVE.ind;\n    var MAJ = {}, MCOUNT = {};")
rep("FAIRDATA.majors.forEach(", "SRC.majors.forEach(")
rep("Object.keys(FAIRDATA.emp).forEach(function (code) {\n      var e = FAIRDATA.emp[code];\n      var v = e.m.map(function (i) { return FAIRDATA.majors[i]; });",
    "Object.keys(SRC.emp).forEach(function (code) {\n      var e = SRC.emp[code];\n      var v = e.m.map(function (i) { return SRC.majors[i]; });")
rep("var crowd = v.length >= 30 ? 'high' : (v.length >= 15 ? 'med' : 'low');",
    "var crowd = e.crowd || (v.length >= 30 ? 'high' : (v.length >= 15 ? 'med' : 'low'));")
rep("spon: 'unknown', src: '', date: '', crowd: crowd, avg: crowd === 'high' ? 3 : 4,",
    "spon: e.spon || 'unknown', src: e.src || '', date: e.date || '', crowd: crowd, avg: e.avg || (crowd === 'high' ? 3 : 4),")
rep("    var JOBS = {};", "    var JSRC = (LIVE && LIVE.jobs) || JOBDATA;\n    var JOBS = {};")
rep("Object.keys(JOBDATA.jobs).forEach(function (code) {\n      JOBS[code] = JOBDATA.jobs[code].map(",
    "Object.keys(JSRC.jobs).forEach(function (code) {\n      JOBS[code] = JSRC.jobs[code].map(")
rep("return FAIRDATA.majors[i]; }) }; });", "return SRC.majors[i]; }) }; });")
rep("(JOBDATA.searched || [])", "(JSRC.searched || [])")
rep("JOBSASOF: JOBDATA.asOf", "JOBSASOF: JSRC.asOf")
rep("/*ENDH1B*/;", "/*ENDH1B*/;\n    if (LIVE) { H1B = {}; Object.keys(SRC.emp).forEach(function (k) { if (SRC.emp[k].h1b) H1B[k] = SRC.emp[k].h1b; }); }")
rep("'Any major (all 372 employers)'", "'Any major (all ' + Object.keys(d.CO).length + ' employers)'")
rep("' of 372 employers searched so far)", "' of ' + Object.keys(d.CO).length + ' employers searched so far)")
rep("Student Development Complex · 372 employers", "${v.venueLine}")

# ---------------------------------------------------------------- fair clock in the fair's own time zone
rep("fmt(m) { var h = 12 + Math.floor(m / 60); var mm = m % 60; return (h > 12 ? h - 12 : h) + ':' + (mm < 10 ? '0' + mm : mm); }",
    "fmt(m) { var F = window.FL || {}; var t = (F.startHour == null ? 12 : F.startHour) * 60 + (F.startMinute || 0) + m; var h = Math.floor(t / 60) % 24; var mm = t % 60; h = h % 12 === 0 ? 12 : h % 12; return h + ':' + (mm < 10 ? '0' + mm : mm); }")

# ---------------------------------------------------------------- FastPass capacity comes from the server
rep("  cap(code, start) {\n", "  cap(code, start) {\n    if " + LIVE + " return FL.capLeft(code, start);\n")
rep("var left = this.cap(code, t) + (st.entranceScanned ? 1 : 0);",
    "var left = this.cap(code, t) + (st.entranceScanned && !" + LIVE + " ? 1 : 0);")
rep("var sameDay = st.entranceScanned ? 1 : 0;", "var sameDay = st.entranceScanned && !" + LIVE + " ? 1 : 0;")

# ---------------------------------------------------------------- lines: per-booth ratio, real queue for recruiters
rep("var ratio = st.merge === '1:1' ? 1 : 2;", "var ratio = (" + LIVE + " && st.ratio && st.ratio[code]) || (st.merge === '1:1' ? 1 : 2);", count=2)
rep("  queueFor(code) {\n    var st = this.state;",
    "  queueFor(code) {\n    var st = this.state;\n    if " + LIVE + " return (st.recQ && st.recQ.booth === code) ? st.recQ.items : [];")

# ---------------------------------------------------------------- actions → Supabase
rep("pick: function () { self.setState({ role: r[0] }); }",
    "pick: function () { if " + LIVE + " return FL.setRole(self, r[0]); self.setState({ role: r[0] }); }")
rep("      advance: function () {\n", "      advance: function () {\n        if " + LIVE + " return FL.advance(self);\n")
rep("      getPass: function () {\n        if (!fpOk) return;\n",
    "      getPass: function () {\n        if (!fpOk) return;\n        if " + LIVE + " return FL.getPass(self, st.sel);\n")
rep("      checkIn: function () {\n", "      checkIn: function () {\n        if " + LIVE + " return FL.checkIn(self, st.sel);\n")
rep("      book: function () {\n        if (!bookReady) return;\n",
    "      book: function () {\n        if (!bookReady) return;\n        if " + LIVE + " return FL.book(self, st.sel, st.pick.start);\n")
rep("cancelPass: function () { self.setState(",
    "cancelPass: function () { if " + LIVE + " return FL.call(self, 'cancel_pass', { p_pass: myPass.id }); self.setState(")
rep("pick: function () { self.setState({ passes: st.passes.map(function (p) { return p === myPass ? { code: p.code, start: tm, status: 'booked' } : p; }) }); }",
    "pick: function () { if " + LIVE + " return FL.call(self, 'move_pass', { p_pass: myPass.id, p_start: tm }); self.setState({ passes: st.passes.map(function (p) { return p === myPass ? { code: p.code, start: tm, status: 'booked' } : p; }) }); }")
rep("rebookFront: function () {", "rebookFront: function () { if " + LIVE + " return FL.call(self, 'pass_front_of_line', { p_pass: myPass.id });")
rep("clearExpired: function () {", "clearExpired: function () { if " + LIVE + " return FL.call(self, 'hide_finished_passes', {});")
rep("pick: function () { self.setState({ reports: st.reports.concat(",
    "pick: function () { if " + LIVE + " FL.report(self, st.sel, kd); self.setState({ reports: st.reports.concat(")
rep("scanEntrance: function () { self.setState({ here: 'entrance', entranceScanned: true }); }",
    "scanEntrance: function () { self.setState(" + LIVE + " ? { here: 'entrance' } : { here: 'entrance', entranceScanned: true }); }")
rep("if (cur.id === 'A') self.setState({ here: 'entrance', entranceScanned: true });",
    "if (cur.id === 'A') self.setState(" + LIVE + " ? { here: 'entrance' } : { here: 'entrance', entranceScanned: true });")

# recruiter
rep("recNext: function () { self.recAct('next'); },",
    "recNext: function () { if " + LIVE + " return FL.recCall(self, 'recruiter_next', { p_booth: st.sel, p_outcome: 'served' }); self.recAct('next'); },")
rep("recNoShowFn: function () { self.recAct('noshow'); },",
    "recNoShowFn: function () { if " + LIVE + " return FL.recCall(self, 'recruiter_next', { p_booth: st.sel, p_outcome: 'noshow' }); self.recAct('noshow'); },")
rep("recBreak: function () {", "recBreak: function () { if " + LIVE + " return FL.recCall(self, 'recruiter_set_break', { p_booth: st.sel, p_on: !st.brk[st.sel] });")
rep("pick: function () { self.setState({ merge: m }); }",
    "pick: function () { if " + LIVE + " FL.recCall(self, 'recruiter_set_ratio', { p_booth: st.sel, p_ratio: m === '1:1' ? 1 : 2 }); self.setState({ merge: m }); }")
rep("      self.setState({ over: ov });\n",
    "      self.setState({ over: ov });\n      if " + LIVE + " FL.recCall(self, 'recruiter_update_booth', { p_booth: st.sel, p_sponsorship: patch.spon || null, p_levels: patch.deg || null });\n")

# Career Services
rep("var bump = function (dlt) {", "var bump = function (dlt) { if " + LIVE + " return FL.staffCall(self, 'staff_bump_occupancy', { p_room: g[0], p_delta: dlt });")
rep("      { label: 'Sponsorship verified', value: verified + ' / ' + codes.length, note: 'employers with a confirmed answer' }\n    ];",
    "      { label: 'Sponsorship verified', value: verified + ' / ' + codes.length, note: 'employers with a confirmed answer' }\n    ];\n    if (" + LIVE + " && st.kpi) kpis = FL.kpiCards(st.kpi, verified, codes.length);")
rep("var series = [180, 340, 470, 560, 620, 600];",
    "var series = (" + LIVE + " && st.kpi) ? (st.kpi.occSeries || []).slice(0, -1).concat([0, 0, 0, 0, 0, 0, 0, 0, 0, 0]).slice(0, 10) : [180, 340, 470, 560, 620, 600];")

# view values used by the template
rep("      fairClock: this.fmt(st.now) + ' PM',",
    "      fairClock: this.fmt(st.now) + ' PM',\n      showAdvance: !" + LIVE + " || FL.canAdvance(),\n      venueLine: (" + LIVE + " && FL.bundle ? FL.bundle.fair.venue : 'Student Development Complex') + ' · ' + Object.keys(d.CO).length + ' employers',")

# ---------------------------------------------------------------- template: demo clock button only when allowed
old_btn_start = s.find('<button type="button" onClick=${v.advance}')
old_btn_end = s.find("+10 min (demo)</button>", old_btn_start) + len("+10 min (demo)</button>")
assert old_btn_start > 0 and old_btn_end > old_btn_start
btn = s[old_btn_start:old_btn_end]
s = s[:old_btn_start] + "${v.showAdvance ? html`" + btn + "` : null}" + s[old_btn_end:]

open(dst, "w", encoding="utf-8").write(s)
print("patched ->", dst, len(s), "bytes")
