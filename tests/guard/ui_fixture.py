#!/usr/bin/env python3
"""Serves web/index.html with fixture JSON for /api/status and /api/guard.  usage: ui_fixture.py PORT FIXTURE_DIR INDEX_HTML"""
import http.server, sys
port, fx, index = int(sys.argv[1]), sys.argv[2], sys.argv[3]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        p = self.path.split("?")[0]
        if p == "/wrap":
            h = self.path.split("h=")[1].split("&")[0]; q = "/?guard" if "guard" in self.path else "/"
            body, ct = ('<body style="margin:0"><iframe src="%s" width="390" height="%s" style="border:0;display:block"></iframe>' % (q, h)).encode(), "text/html"
        elif p == "/": body, ct = open(index, "rb").read(), "text/html"
        elif p in ("/api/status", "/api/guard"): body, ct = open(fx + p.replace("/api/", "/") + ".json", "rb").read(), "application/json"
        else: self.send_response(404); self.end_headers(); return
        self.send_response(200); self.send_header("Content-Type", ct); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_POST(self): self.send_response(200); self.end_headers(); self.wfile.write(b'{"ok":true}')
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
