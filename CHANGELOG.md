# Changelog

## v0.1.1 – 2026-12-07

Switching several names in a row no longer fails.

- `maintenance-traefik-sync.service` has no start limit any more. Every `maintenance on|off` starts it once, so a few switches within 10 s exceeded systemd's default limit (5 starts) and the next command failed with "start of the service was attempted too often".

## v0.1.0 – 2026-11-30

First release: maintenance mode and error pages for the web front of a NixOS host, the same for nginx and Traefik.

- `maintenance on <name> "<reason>"`, `maintenance on all` and `maintenance off` switch names to a 503 page with the reason and `Retry-After`; the flags are files, so maintenance survives a reboot.
- nginx's and Traefik's own 502/504 show the same page when the service behind the proxy does not answer.
- Optional bypass cookie for testing in the browser.
- One small socket-activated responder renders every page; texts are built in for English and German.
