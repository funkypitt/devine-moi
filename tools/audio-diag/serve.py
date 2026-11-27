#!/usr/bin/env python3
"""Serve a folder and print what the diagnostic page posts to /report."""
import http.server, sys, functools
class H(http.server.SimpleHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get('Content-Length', 0))).decode('utf-8', 'replace')
        print('===== AUDIO DIAG REPORT =====\n' + body + '\n===== END =====', flush=True)
        open('audio-diag-report.txt', 'w').write(body + '\n')
        self.send_response(204); self.end_headers()
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(('127.0.0.1', 8123), functools.partial(H, directory=sys.argv[1])).serve_forever()
