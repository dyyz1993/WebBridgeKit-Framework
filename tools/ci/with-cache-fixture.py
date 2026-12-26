"""Run the persistent-cache tests against a local, disposable two-resource app."""

import json
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

BASE = "/test_resources/cases/persistent_with_id/"
MANIFEST = {
    "appid": "com.test.persistent",
    "persistent": True,
    "name": "持久化测试 (有 AppID)",
    "version": "1.0",
    "resources": {"site.css": "site.css", "app.js": "app.js"},
}
PAGE = b"""<!doctype html><html lang="en"><head><title>Cache test</title>
<link rel="stylesheet" href="site.css"></head>
<body><main>Persistent cache</main><script src="app.js"></script></body></html>"""
FILES = {
    BASE: ("text/html", PAGE),
    BASE + "index.html": ("text/html", PAGE),
    BASE + "manifest.json": ("application/json", json.dumps(MANIFEST).encode()),
    BASE + "site.css": ("text/css", b"main { font-weight: bold }"),
    BASE + "app.js": ("text/javascript", b"document.title = 'Cached page'"),
}


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        item = FILES.get(urlsplit(self.path).path)
        if item is None:
            self.send_error(404)
            return
        content_type, data = item
        self.send_response(200)
        self.send_header("Content-Type", content_type + "; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def main(command):
    if not command:
        sys.exit("Expected a test command")
    # Fail on a busy port. Never stop or reuse a developer's other service.
    with ThreadingHTTPServer(("127.0.0.1", 8081), Handler) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            return subprocess.run(command).returncode
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
