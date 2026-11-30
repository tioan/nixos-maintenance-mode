"""Run the responder and traefik-sync.py outside systemd, for
tests/maintenance-mode-eval.nix.

Usage:
  harness.py responder <responder.py> <settings.json> <case> [token]
  harness.py sync <traefik-sync.py> [token]

The responder gets a listening socket as fd 3, the way systemd hands it
over, and a temporary flag directory instead of /var/lib/maintenance.
"""

import http.client
import json
import os
import pwd
import socket
import subprocess
import sys
import tempfile


def check(cond, what):
    if not cond:
        sys.exit(f"FAIL: {what}")
    print(f"ok: {what}")


class Responder:
    def __init__(self, script, settings, token):
        self.tmp = tempfile.mkdtemp()
        self.flags = os.path.join(self.tmp, "flags")
        os.mkdir(self.flags)
        with open(settings, encoding="utf-8") as f:
            cfg = json.load(f)
        cfg["flagDir"] = self.flags
        conf = os.path.join(self.tmp, "settings.json")
        with open(conf, "w", encoding="utf-8") as f:
            json.dump(cfg, f)
        env = dict(os.environ)
        if token:
            creds = os.path.join(self.tmp, "creds")
            os.mkdir(creds)
            with open(os.path.join(creds, "bypass-token"), "w", encoding="utf-8") as f:
                f.write(token + "\n")
            env["CREDENTIALS_DIRECTORY"] = creds
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock.bind(("127.0.0.1", 0))
        sock.listen(16)
        self.port = sock.getsockname()[1]
        fd = sock.detach()
        if fd != 3:
            os.dup2(fd, 3)
            os.close(fd)
        os.set_inheritable(3, True)
        self.proc = subprocess.Popen(
            [sys.executable, "-I", script, conf], pass_fds=(3,), env=env
        )
        os.close(3)

    def flag(self, name, reason):
        with open(os.path.join(self.flags, name), "w", encoding="utf-8") as f:
            f.write(reason + "\n")

    def unflag(self, name):
        os.unlink(os.path.join(self.flags, name))

    def req(self, method, path, host="a.example.com", body=None, headers=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        h = {"Host": host}
        if body is not None:
            h["Content-Type"] = "application/x-www-form-urlencoded"
        h.update(headers or {})
        conn.request(method, path, body=body, headers=h)
        r = conn.getresponse()
        data = r.read().decode("utf-8")
        conn.close()
        return r.status, r, data

    def stop(self):
        self.proc.terminate()
        self.proc.wait()


def case_en(r):
    s, resp, body = r.req("GET", "/")
    check(s == 503, "en: plain request answers 503")
    check(resp.getheader("Retry-After") == "300", "en: Retry-After 300")
    check(resp.getheader("Cache-Control") == "no-store", "en: no-store")
    check('<html lang="en">' in body, "en: lang attribute")
    check("<title>Down for maintenance</title>" in body, "en: title without brand")
    check('class="brand"' not in body, "en: no brand line")
    check('class="reason"' not in body, "en: no reason without a flag")

    r.flag("a.example.com", "Upgrade until 22:00")
    _, _, body = r.req("GET", "/some/path")
    check("Upgrade until 22:00" in body, "en: reason from the name's flag")
    _, _, body = r.req("GET", "/", host="b.example.com")
    check('class="reason"' not in body, "en: other name has no reason")
    r.flag("all", "Move <b>now</b>")
    _, _, body = r.req("GET", "/", host="b.example.com")
    check("Move &lt;b&gt;now&lt;/b&gt;" in body, "en: reason from all, escaped")
    r.unflag("all")
    r.unflag("a.example.com")

    s, resp, body = r.req("GET", "/_maintenance_status/502")
    check(s == 502 and "Not reachable right now" in body, "en: 502 via path")
    check(resp.getheader("Retry-After") is None, "en: no Retry-After on 502")
    s, _, _ = r.req("GET", "/", headers={"X-Maintenance-Status": "504"})
    check(s == 504, "en: 504 via header")
    s, _, body = r.req("GET", "/_maintenance_status/404")
    check(s == 404 and "Not found" in body, "en: 404 via path")
    s, _, _ = r.req("GET", "/_maintenance_status/200")
    check(s == 503, "en: unknown status falls back to 503")

    s, _, body = r.req("GET", "/_maintenance/bypass")
    check(s == 200 and ">Continue</button>" in body, "en: bypass form")
    check("every service under a.example.com" in body, "en: host-only scope")
    s, _, _ = r.req("POST", "/_maintenance/bypass", body="key=" + "x" * 40)
    check(s == 403, "en: no token, every key refused")
    s, resp, body = r.req("HEAD", "/")
    check(s == 503 and body == "", "en: HEAD without body")
    s, resp, _ = r.req("GET", "/_maintenance/clear")
    cookie = resp.getheader("Set-Cookie")
    check(s == 303 and cookie.startswith("maintenance_bypass=;"), "en: clear")
    check("Domain=" not in cookie and "Max-Age=0" in cookie, "en: host-only cookie removed")


def case_de(r, token):
    s, _, body = r.req("GET", "/")
    check(s == 503 and '<html lang="de">' in body, "de: lang attribute")
    check("<title>Wird gerade gewartet – Example Lab</title>" in body, "de: title with brand")
    check('<p class="brand">Example Lab</p>' in body, "de: brand line")
    check("Back at ten." in body, "de: overridden text")
    check("Wartung" in body, "de: built-in label kept")

    s, _, body = r.req("GET", "/_maintenance/bypass")
    check(">Weiter</button>" in body and "unter example.com" in body, "de: form and cookie domain")
    s, _, body = r.req("POST", "/_maintenance/bypass", body="key=wrong-" + "x" * 40)
    check(s == 403 and "Schlüssel ungültig" in body, "de: wrong key refused")
    s, resp, _ = r.req("POST", "/_maintenance/bypass", body="key=" + token)
    cookie = resp.getheader("Set-Cookie") or ""
    check(s == 303 and resp.getheader("Location") == "/", "de: right key redirects home")
    check(cookie.startswith(f"test_bypass={token};"), "de: cookie carries the token")
    check("Domain=example.com;" in cookie and "Max-Age=43200;" in cookie, "de: cookie domain and age")
    check("Secure" in cookie and "HttpOnly" in cookie, "de: cookie flags")


def responder(script, settings, case, token=None):
    r = Responder(script, settings, token)
    try:
        if case == "en":
            case_en(r)
        else:
            case_de(r, token)
    finally:
        r.stop()


def sync(script, token=None):
    tmp = tempfile.mkdtemp()
    flags = os.path.join(tmp, "flags")
    os.mkdir(flags)
    out = os.path.join(tmp, "dyn", "maintenance.yml")
    os.mkdir(os.path.dirname(out))
    token_file = ""
    if token:
        token_file = os.path.join(tmp, "token")
        with open(token_file, "w", encoding="utf-8") as f:
            f.write(token + "\n")
    owner = pwd.getpwuid(os.getuid()).pw_name

    def run():
        subprocess.run(
            [sys.executable, "-I", script, flags, out, owner, "web", "svc", "test_bypass", token_file],
            check=True,
        )
        with open(out, encoding="utf-8") as f:
            return json.load(f)

    check(run() == {}, "sync: no flags, empty config")
    for n in ("a.example.com", "all", "Bad_Name", ".hidden.tmp"):
        open(os.path.join(flags, n), "w").close()
    routers = run()["http"]["routers"]
    check(sorted(routers) == ["maintenance-a-example-com", "maintenance-all"], "sync: valid names only")
    a = routers["maintenance-a-example-com"]
    check(a["entryPoints"] == ["web"] and a["service"] == "svc", "sync: entrypoint and service")
    check(a["rule"].startswith("Host(`a.example.com`) && !PathPrefix(`/_maintenance/`)"), "sync: name rule")
    check(routers["maintenance-all"]["priority"] > a["priority"], "sync: all above single names")
    if token:
        check(f"test_bypass={token}" in a["rule"], "sync: cookie exemption with token")
    else:
        check("HeaderRegexp" not in a["rule"], "sync: no cookie exemption without token")
    check(oct(os.stat(out).st_mode & 0o777) == "0o600", "sync: owner-only file")


if __name__ == "__main__":
    if sys.argv[1] == "responder":
        responder(*sys.argv[2:])
    else:
        sync(*sys.argv[2:])
