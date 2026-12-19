# Tiny HTTP server on the CI host: the VM posts progress lines here (see recovery-auto.sh).
import http.server, sys, time
LOG = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.end_headers(); self.wfile.write(b"ok")
    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode("utf-8", "replace")
        with open(LOG, "a") as f:
            for line in body.splitlines():
                f.write(time.strftime("%H:%M:%S ") + line + "\n")
        self.send_response(200); self.end_headers()
    def log_message(self, *a):
        pass
http.server.ThreadingHTTPServer(("0.0.0.0", 8099), H).serve_forever()
