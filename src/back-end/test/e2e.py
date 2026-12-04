"""End-to-end check of ../front-end/index.html against the local database (testing only).

  ./test/reset.sh && python3 test/e2e.py
"""
import json
import os
import subprocess
import sys
import time

from playwright.sync_api import sync_playwright

HERE = os.path.dirname(os.path.abspath(__file__))
PSQL = ["su", "postgres", "-c"]
ALICE = "00000000-0000-0000-0000-0000000000a1"
REC = "00000000-0000-0000-0000-0000000000d0"
STAFF = "00000000-0000-0000-0000-00000000000a"
fails = []


def sql(q):
    out = subprocess.run(PSQL + ["psql -At -d fl_test -c \"" + q.replace('"', '\\"') + "\""], capture_output=True, text=True)
    if out.returncode:
        raise SystemExit(out.stderr)
    return out.stdout.strip()


def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + ("" if ok else "  -> " + str(detail)))
    if not ok:
        fails.append(name)


# accounts
sql("insert into public.staff_emails values ('staff@mtu.edu') on conflict do nothing")
sql("insert into auth.users (id, email) values ('%s','alice.smith@mtu.edu'), ('%s','pat@cat.com'), ('%s','staff@mtu.edu')" % (ALICE, REC, STAFF))
sql("update public.profiles set role='recruiter', booth_code='B03' where id='%s'" % REC)
tok = sql("select sign_token from public.booth_secrets where code='B03'")
ent = sql("select entrance_token from public.fair_secrets")


def serve(port, live):
    env = dict(os.environ)
    if live:
        env["FL_LIVE"] = "1"
    return subprocess.Popen([sys.executable, os.path.join(HERE, "e2e_server.py"), str(port)], env=env)


def page_for(browser, port, uid=None):
    ctx = browser.new_context(viewport={"width": 1280, "height": 900})
    ctx.route("https://fonts.googleapis.com/**", lambda r: r.abort())
    ctx.route("https://www.google.com/**", lambda r: r.abort())
    ctx.route("https://esm.sh/@supabase/**", lambda r: r.fulfill(status=200, content_type="text/javascript",
                                                                  body=open(os.path.join(HERE, "fake_supabase.js")).read()))
    p = ctx.new_page()
    p.errors = []
    p.on("pageerror", lambda e: p.errors.append(str(e)))
    p.on("console", lambda m: p.errors.append(m.text) if m.type == "error" and "ERR_FAILED" not in m.text and "Failed to load resource" not in m.text else None)
    if uid:
        p.goto("http://127.0.0.1:%d/" % port)
        p.evaluate("u => localStorage.setItem('fake_uid', u)", uid)
    return p


def v(p, expr):
    return p.evaluate("() => { const v = window.FL.app.renderVals(); return " + expr + "; }")


demo, live = serve(8098, False), serve(8099, True)
time.sleep(1.2)
try:
    with sync_playwright() as pw:
        browser = pw.chromium.launch(executable_path="/usr/bin/google-chrome", args=["--no-sandbox"])

        # 1. no config -> original offline demo still works
        p = page_for(browser, 8098)
        p.goto("http://127.0.0.1:8098/")
        p.wait_for_selector("header")
        time.sleep(0.8)
        check("demo: renders header", "372 employers" in p.inner_text("header"), p.inner_text("header")[:200])
        check("demo: FL.live is false", p.evaluate("window.FL && window.FL.live") is False)
        check("demo: no sign-in button", p.locator("text=Sign in").count() == 0)
        check("demo: no JS errors", not p.errors, p.errors)
        p.screenshot(path="/tmp/e2e_demo.png")

        # 2. live, signed out
        p = page_for(browser, 8099)
        p.goto("http://127.0.0.1:8099/")
        p.wait_for_function("window.FL && FL.bundle && FL.app")
        time.sleep(1)
        log = p.evaluate("window.__rpcLog")
        check("live anon: loads fair_bundle + booth_live", "fair_bundle" in log and "booth_live" in log, log)
        check("live anon: sign-in button", p.locator("button:has-text('Sign in')").count() == 1)
        check("live anon: clock from server (12:30)", "12:30" in p.inner_text("body"))
        check("live anon: demo +10 button hidden", p.locator("text=+10 min (demo)").count() == 0)
        v(p, "v.roles[1].pick()")
        time.sleep(0.3)
        check("live anon: Recruiter tab asks to sign in", "invite code" in p.inner_text("[aria-label='FairLine account']"))
        check("live anon: no JS errors", not p.errors, p.errors)

        # 3. student scans booth QR link, books a FastPass from the card
        p = page_for(browser, 8099, ALICE)
        p.goto("http://127.0.0.1:8099/?scan=B03&t=" + tok)
        p.wait_for_function("window.FL && FL.me && FL.app")
        time.sleep(1.5)
        check("student: scan link checks in", "Checked in as a walk-up" in p.inner_text("body"), p.evaluate("FL.app.state.checkMsg"))
        check("student: scan params removed from URL", "scan=" not in p.url, p.url)
        check("student: B03 marked met", p.evaluate("'B03' in FL.app.state.met"))
        check("student: DB has walk-up entry", sql("select kind||':'||status from queue_entries where student_id='%s'" % ALICE) == "walk:waiting")
        check("student: account button shows name", "Alice" in p.inner_text("body"))
        p.evaluate("FL.app.openBooth('A15')")
        time.sleep(0.2)
        v(p, "v.slots.length")  # triggers booth_windows fetch
        p.wait_for_function("FL.caps['A15']")
        time.sleep(0.3)
        slots = v(p, "v.slots.map(s => s.label + ' ' + s.sub)")
        check("student: A15 windows come from server", len(slots) > 0 and "2 left" in slots[0], slots)
        v(p, "v.slots[0].pick()")
        time.sleep(0.2)
        v(p, "v.book()")
        time.sleep(1.2)
        check("student: booked in DB", sql("select booth_code||'@'||start_min||'='||status from passes where student_id='%s'" % ALICE) == "A15@45=booked")
        check("student: pass shows in app", p.evaluate("FL.app.state.passes.map(p => p.code + p.status).join()") == "A15booked")
        # try to grab a FastPass at B03 while holding an upcoming one -> server refuses with a message
        p.evaluate("FL.app.openBooth('B03')")
        time.sleep(0.3)
        p.evaluate("FL.getPass(FL.app, 'B03')")
        time.sleep(0.8)
        check("student: server rule shown to user", "You hold a FastPass for MacLean-Fogg" in p.evaluate("FL.app.state.checkMsg"), p.evaluate("FL.app.state.checkMsg"))
        # entrance QR link
        p.goto("http://127.0.0.1:8099/?entrance=" + ent)
        p.wait_for_function("window.FL && FL.me && FL.app && FL.app.state.entranceScanned")
        check("student: entrance scan unlocks same-day", True)
        check("student: no JS errors", not p.errors, p.errors)
        p.screenshot(path="/tmp/e2e_student.png")

        # 4. recruiter runs the B03 line
        p = page_for(browser, 8099, REC)
        p.goto("http://127.0.0.1:8099/")
        p.wait_for_function("window.FL && FL.me && FL.app")
        v(p, "v.roles[1].pick()")
        p.wait_for_function("FL.app.state.recQ && FL.app.state.recQ.items.length")
        q = v(p, "v.recQueue.map(x => x.label)")
        check("recruiter: sees Alice in B03 line", q and q[0].startswith("Alice"), q)
        check("recruiter: booth auto-selected", p.evaluate("FL.app.state.sel") == "B03")
        v(p, "v.recNext()")
        time.sleep(1)
        check("recruiter: Next marks served in DB", sql("select status from queue_entries where student_id='%s'" % ALICE) == "served")
        v(p, "v.recBreak()")
        time.sleep(1)
        check("recruiter: break saved", sql("select on_break from booths where code='B03'") == "t")
        check("recruiter: no JS errors", not p.errors, p.errors)
        p.screenshot(path="/tmp/e2e_recruiter.png")

        # 5. staff dashboard + demo clock
        p = page_for(browser, 8099, STAFF)
        p.goto("http://127.0.0.1:8099/")
        p.wait_for_function("window.FL && FL.me && FL.app")
        v(p, "v.roles[2].pick()")
        p.wait_for_function("FL.app.state.kpi")
        k = v(p, "v.kpis.map(x => x.label + '=' + x.value)")
        check("staff: KPIs from server", "Booth check-ins=1" in k and "FastPasses issued=1" in k, k)
        p.screenshot(path="/tmp/e2e_staff.png")
        v(p, "v.roles[0].pick()")
        time.sleep(0.4)
        check("staff: +10 button visible in demo mode (student tab)", p.locator("text=+10 min (demo)").count() == 1)
        p.click("text=+10 min (demo)")
        time.sleep(1)
        check("staff: clock advanced", sql("select demo_now_min from fair") == "40")
        v(p, "v.clickers[0].plus()")
        time.sleep(1)
        check("staff: occupancy saved", sql("select count from occupancy where room='main'") == "25")
        check("staff: no JS errors", not p.errors, p.errors)
        browser.close()
finally:
    demo.terminate()
    live.terminate()

print("\n%d failure(s)" % len(fails))
sys.exit(1 if fails else 0)
