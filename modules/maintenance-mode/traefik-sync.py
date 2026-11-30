"""Write Traefik's maintenance routers from the flag files (modules/maintenance-mode.nix).

The flags in the flag directory are the one source of truth; this turns them
into a dynamic-config file in Traefik's watched directory, which Traefik
picks up without a restart. Run by maintenance-traefik-sync.service: at
boot before Traefik, and by the `maintenance` command after every change.

Arguments: <flag dir> <output file> <owner> <entrypoint> <service>
           <cookie name> <token file or "">
"""

import json
import os
import pwd
import re
import sys

flag_dir, out, owner, entrypoint, service, cookie, token_file = sys.argv[1:8]

NAME_RE = re.compile(r"[a-z0-9][a-z0-9.-]{0,252}")

token = None
if token_file:
    try:
        with open(token_file, encoding="utf-8") as f:
            t = f.read().strip()
        if re.fullmatch(r"[A-Za-z0-9_-]{32,}", t):
            token = t
    except FileNotFoundError:
        pass

try:
    names = sorted(n for n in os.listdir(flag_dir) if NAME_RE.fullmatch(n))
except FileNotFoundError:
    names = []

# Requests that always reach the responder or the service: the bypass
# endpoints, and whoever holds the bypass cookie.
exempt = "!PathPrefix(`/_maintenance/`)"
if token:
    exempt += f" && !HeaderRegexp(`Cookie`, `(^|;\\s*){cookie}={token}(;|$)`)"

routers = {}
for name in names:
    if name == "all":
        rule = exempt
    else:
        rule = f"Host(`{name}`) && {exempt}"
    routers[f"maintenance-{name.replace('.', '-')}"] = {
        "entryPoints": [entrypoint],
        "rule": rule,
        # Above the routers of the services (keep theirs below 9000); "all"
        # above the single names.
        "priority": 10000 if name == "all" else 9000,
        "service": service,
    }

config = {"http": {"routers": routers}} if routers else {}

# Atomic replace; the temporary name has no .yml/.toml suffix, so Traefik's
# directory watch ignores it. JSON is valid YAML.
tmp = os.path.join(os.path.dirname(out), "." + os.path.basename(out) + ".tmp")
# A leftover from an interrupted run already belongs to the owner below;
# start from a fresh root-owned file.
try:
    os.unlink(tmp)
except FileNotFoundError:
    pass
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(config, f, indent=2)
# Owner only: the rule carries the bypass token, and the "traefik" group is
# what log readers often join to read the access log.
# chmod while root still owns the file: after the chown it is a foreign
# file, and changing its mode would need CAP_FOWNER, which the unit's
# sandbox does not grant.
pw = pwd.getpwnam(owner)
os.chmod(tmp, 0o600)
os.chown(tmp, pw.pw_uid, pw.pw_gid)
os.replace(tmp, out)
print(f"maintenance routers: {', '.join(names) or 'none'}")
