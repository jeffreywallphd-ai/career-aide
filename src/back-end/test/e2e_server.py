"""Local end-to-end harness (testing only, never deployed).

Serves ../front-end/ and a fake Supabase API: POST /rpc {fn, args, uid} runs
public.<fn>(...) in the local fl_test database as the `authenticated`
(or `anon`) role with auth.uid() = uid, so RLS and grants apply exactly
as they would on Supabase.
"""
import json
import os
import re
import sys
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

import psycopg2

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "front-end")
HERE = os.path.dirname(os.path.abspath(__file__))
DSN = "dbname=fl_test user=postgres password=pg host=127.0.0.1"


def run_rpc(fn, args, uid):
    if not re.fullmatch(r"[a-z_]+", fn):
        return None, {"message": "bad function name"}
    conn = psycopg2.connect(DSN)
    try:
        cur = conn.cursor()
        cur.execute("select set_config('request.jwt.claim.sub', %s, true)", (uid or "",))
        cur.execute("set local role " + ("authenticated" if uid else "anon"))
        parts, vals = [], []
        for k, v in (args or {}).items():
            if not re.fullmatch(r"p_[a-z_]+", k):
                return None, {"message": "bad arg " + k}
            if isinstance(v, list):
                parts.append(k + " => %s::text[]")
                vals.append(v)
            elif isinstance(v, dict):
                parts.append(k + " => %s::jsonb")
                vals.append(json.dumps(v))
            else:
                parts.append(k + " => %s")
                vals.append(v)
        cur.execute("select to_jsonb(public." + fn + "(" + ", ".join(parts) + "))", vals)
        row = cur.fetchone()
        conn.commit()
        return (row[0] if row else None), None
    except psycopg2.Error as e:
        conn.rollback()
        return None, {"message": (e.diag.message_primary or str(e))}
    finally:
        conn.close()


class H(SimpleHTTPRequestHandler):
    def __init__(self, *a, **k):
        super().__init__(*a, directory=ROOT, **k)

    def log_message(self, *a):
        pass

    def do_GET(self):
        if self.path.startswith("/__fake_supabase.js"):
            body = open(os.path.join(HERE, "fake_supabase.js"), "rb").read()
            self.send_response(200)
            self.send_header("Content-Type", "text/javascript")
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path.startswith("/config.js") and os.environ.get("FL_LIVE"):
            body = b"window.FAIRLINE_CONFIG = { supabaseUrl: 'http://fake', supabaseAnonKey: 'anon', studentDomain: 'mtu.edu' };"
            self.send_response(200)
            self.send_header("Content-Type", "text/javascript")
            self.end_headers()
            self.wfile.write(body)
            return
        return super().do_GET()

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        req = json.loads(self.rfile.read(n) or b"{}")
        data, err = run_rpc(req.get("fn"), req.get("args"), req.get("uid"))
        out = json.dumps({"data": data, "error": err}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(out)


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8099
    ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
