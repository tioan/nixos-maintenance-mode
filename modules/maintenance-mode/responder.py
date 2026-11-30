"""Maintenance and error page responder (modules/maintenance-mode.nix).

Socket-activated by systemd (fd 3), loopback only; nginx and Traefik hand
it the requests they do not want to (or cannot) send to the service:

  /_maintenance/bypass          GET: a form for the token; POST key=K: sets
                                the bypass cookie if K is the token. A form
                                rather than ?key=: query strings end up in
                                access logs.
  /_maintenance/clear           removes it again
  /_maintenance_status/502|504  error page with that status (Traefik's
                                errors middleware)
  /_maintenance_status/404      not-found page, for a router that sends
                                paths a name does not serve here
  X-Maintenance-Status: 502|504 same, from nginx's error_page
  anything else                 503 maintenance page, with the reason from
                                the flag file of the requested name (or "all")

Usage: responder.py <config.json>, the file written by the module (flag
directory, page template, texts, cookie, Retry-After). The bypass token,
if any, comes as the systemd credential "bypass-token".
"""

import hmac
import html
import json
import os
import re
import socket
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

with open(sys.argv[1], encoding="utf-8") as f:
    CONFIG = json.load(f)

MAINT_DIR = CONFIG["flagDir"]
COOKIE = CONFIG["cookieName"]
COOKIE_DOMAIN = CONFIG["cookieDomain"]  # None: host-only cookie
COOKIE_MAX_AGE = int(CONFIG["cookieMaxAge"])
RETRY_AFTER = str(CONFIG["retryAfter"])
TEXTS = CONFIG["texts"]
LANG = CONFIG["language"]
BRAND = CONFIG["brand"]

with open(CONFIG["template"], encoding="utf-8") as f:
    TEMPLATE = f.read()

PLACEHOLDER_RE = re.compile(r"@([A-Z_]+)@")


def read_token():
    creds = os.environ.get("CREDENTIALS_DIRECTORY")
    if not creds:
        return None
    try:
        with open(os.path.join(creds, "bypass-token"), encoding="utf-8") as f:
            token = f.read().strip()
    except FileNotFoundError:
        return None
    # The same check the nginx map and the Traefik rule rely on: the token
    # goes into a regex and a map key unquoted.
    return token if re.fullmatch(r"[A-Za-z0-9_-]{32,}", token) else None


TOKEN = read_token()

HOST_RE = re.compile(r"[a-z0-9][a-z0-9.-]{0,252}")


def flag_reason(host):
    """Reason text of the flag for host (or "all"); None without a flag."""
    for name in (host, "all"):
        if not name:
            continue
        try:
            with open(os.path.join(MAINT_DIR, name), encoding="utf-8") as f:
                return f.read().strip()
        except (FileNotFoundError, IsADirectoryError):
            continue
    return None


def render(template, values):
    """Replace @NAME@ placeholders in one pass, so a value that happens to
    contain one is not replaced again."""
    return PLACEHOLDER_RE.sub(lambda m: values.get(m.group(1), m.group(0)), template)


class Handler(BaseHTTPRequestHandler):
    server_version = "maintenance-mode"
    sys_version = ""

    def log_message(self, fmt, *args):
        # journald adds the timestamp; the client is always the proxy.
        print(fmt % args, flush=True)

    def host(self):
        h = (self.headers.get("Host") or "").split(":", 1)[0].lower()
        return h if HOST_RE.fullmatch(h) else ""

    def form(self):
        submit = html.escape(TEXTS["form"]["submit"])
        return (
            '<form method="post" action="/_maintenance/bypass">'
            '<p><input type="password" name="key" autocomplete="off" required'
            ' style="width:100%;padding:.5rem;font:inherit"></p>'
            f'<p><button type="submit" style="padding:.5rem 1rem;font:inherit">{submit}</button></p>'
            "</form>"
        )

    def page(self, status, reason=None, form=False):
        t = TEXTS[str(status)]
        scope = COOKIE_DOMAIN or self.host() or "-"
        text = render(html.escape(t["text"]), {"SCOPE": html.escape(scope)})
        extra = f'<p class="reason">{html.escape(reason)}</p>' if reason else ""
        if form:
            extra += self.form()
        body = render(
            TEMPLATE,
            {
                "LANG": html.escape(LANG),
                "STATUS": "" if status == 200 else str(status),
                "LABEL": html.escape(t["label"]),
                "TITLE": html.escape(t["title"]),
                "TITLE_SUFFIX": f" – {html.escape(BRAND)}" if BRAND else "",
                "BRAND": f'<p class="brand">{html.escape(BRAND)}</p>' if BRAND else "",
                "TEXT": text,
                "REASON": extra,
                "HOST": html.escape(self.host() or "–"),
            },
        ).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        if status == 503:
            self.send_header("Retry-After", RETRY_AFTER)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def redirect_home(self, cookie):
        self.send_response(303)
        self.send_header("Location", "/")
        self.send_header("Set-Cookie", cookie)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", "0")
        self.end_headers()

    def cookie(self, value, max_age):
        domain = f" Domain={COOKIE_DOMAIN};" if COOKIE_DOMAIN else ""
        return (
            f"{COOKIE}={value};{domain} Path=/; Max-Age={max_age};"
            " Secure; HttpOnly; SameSite=Lax"
        )

    def handle_any(self):
        url = urlsplit(self.path)
        if url.path == "/_maintenance/bypass":
            if self.command != "POST":
                self.page(200, form=True)
                return
            length = min(int(self.headers.get("Content-Length") or 0), 4096)
            body = self.rfile.read(length).decode("utf-8", "replace")
            key = parse_qs(body).get("key", [""])[0]
            if TOKEN and hmac.compare_digest(key.encode(), TOKEN.encode()):
                self.redirect_home(self.cookie(TOKEN, COOKIE_MAX_AGE))
            else:
                self.page(403, form=True)
            return
        if url.path == "/_maintenance/clear":
            self.redirect_home(self.cookie("", 0))
            return

        m = re.fullmatch(r"/_maintenance_status/(\d{3})", url.path)
        status = m.group(1) if m else self.headers.get("X-Maintenance-Status", "")
        if status in ("404", "502", "504"):
            self.page(int(status))
            return
        self.page(503, flag_reason(self.host()))

    do_GET = do_HEAD = do_POST = do_PUT = do_DELETE = do_PATCH = do_OPTIONS = handle_any


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def server_bind(self):
        # The socket is systemd's (maintenance-responder.socket), already
        # bound and listening.
        pass


def main():
    server = Server(("127.0.0.1", 0), Handler, bind_and_activate=False)
    server.socket = socket.fromfd(3, socket.AF_INET, socket.SOCK_STREAM)
    server.serve_forever()


if __name__ == "__main__":
    main()
