# Maintenance mode in a VM: nginx (port 80) and Traefik (entrypoint "web",
# port 8080) in front of a live backend (:8001) and a dead one (:8002).
#
# - nginx: a.example.com can be switched, b.example.com only gets the error
#   pages; Traefik: c.example.com live, d.example.com dead, catch-all on.
# - The service's own 503 passes untouched; nginx's and Traefik's 502 show
#   the page.
# - `maintenance on|off` per name and for all: 503 with reason and
#   Retry-After, other names untouched; Traefik switches without a restart.
# - Bypass: the cookie with the token (plain files here, as a sops-nix or
#   agenix template would render them) passes both proxies, the form sets
#   it, a wrong one does not pass.
#
# `modules` is the directory holding the modules, `hardening` the module
# with the `hardening` sandbox option.
{
  pkgs,
  modules,
  hardening,
}:
let
  token = "test-token-0123456789abcdefghijklmnopqrstuvwxyz";

  backend = pkgs.writeText "backend.py" ''
    from http.server import BaseHTTPRequestHandler, HTTPServer

    class H(BaseHTTPRequestHandler):
        def do_GET(self):
            status, body = (503, b"own 503") if self.path == "/own503" else (200, b"backend ok")
            self.send_response(status)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    HTTPServer(("127.0.0.1", 8001), H).serve_forever()
  '';
in
pkgs.testers.runNixOSTest {
  name = "maintenance-mode";

  nodes.machine =
    { config, ... }:
    {
      imports = [
        (modules + "/maintenance-mode.nix")
        hardening
      ];

      environment.systemPackages = [ pkgs.curl ];

      systemd.services.backend = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3.interpreter} ${backend}";
      };

      # Stand-ins for what a secrets tool renders at runtime.
      environment.etc."maintenance-token" = {
        text = token;
        mode = "0400";
      };
      environment.etc."maintenance-map.conf" = {
        text = config.services.maintenanceMode.bypass.nginxMap token;
        mode = "0400";
        user = "nginx";
      };

      services.nginx = {
        enable = true;
        virtualHosts = {
          "a.example.com".locations."/".proxyPass = "http://127.0.0.1:8001";
          "b.example.com".locations."/".proxyPass = "http://127.0.0.1:8002";
        };
      };

      services.traefik = {
        enable = true;
        staticConfigOptions.entryPoints.web.address = ":8080";
        dynamicConfigOptions.http =
          let
            router = host: service: {
              entryPoints = [ "web" ];
              rule = "Host(`${host}`)";
              middlewares = [ config.services.maintenanceMode.traefik.errorsMiddleware ];
              inherit service;
            };
          in
          {
            routers.c = router "c.example.com" "live";
            routers.d = router "d.example.com" "dead";
            services.live.loadBalancer.servers = [ { url = "http://127.0.0.1:8001"; } ];
            services.dead.loadBalancer.servers = [ { url = "http://127.0.0.1:8002"; } ];
          };
      };

      services.maintenanceMode = {
        enable = true;
        nginx.vhosts = [ "a.example.com" ];
        nginx.errorPagesOnly = [ "b.example.com" ];
        traefik = {
          enable = true;
          entryPoint = "web";
          names = [
            "c.example.com"
            "d.example.com"
          ];
          catchAll = true;
        };
        bypass = {
          tokenFile = "/etc/maintenance-token";
          nginxMapFile = "/etc/maintenance-map.conf";
        };
      };
    };

  testScript = ''
    token = "${token}"

    def curl(host, port=80, path="/", extra=""):
        out = machine.succeed(
            f"curl -s -w '\\n%{{http_code}}' {extra} -H 'Host: {host}' http://127.0.0.1:{port}{path}"
        )
        body, _, code = out.rpartition("\n")
        return code, body

    def expect(host, code, port=80, path="/", extra="", contains=None):
        got, body = curl(host, port, path, extra)
        assert got == code, f"{host}:{port}{path}: {got}, expected {code}: {body[:300]}"
        if contains:
            assert contains in body, f"{host}:{port}{path}: no {contains!r} in {body[:300]}"
        return body

    machine.wait_for_unit("backend.service")
    machine.wait_for_unit("nginx.service")
    machine.wait_for_unit("traefik.service")
    machine.wait_for_open_port(8001)
    machine.wait_for_open_port(80)
    machine.wait_for_open_port(8080)

    with subtest("normal operation"):
        expect("a.example.com", "200", contains="backend ok")
        machine.wait_until_succeeds(
            "curl -sf -H 'Host: c.example.com' http://127.0.0.1:8080/ | grep -q 'backend ok'"
        )

    with subtest("the service's own 503 passes untouched"):
        expect("a.example.com", "503", path="/own503", contains="own 503")
        expect("c.example.com", "503", port=8080, path="/own503", contains="own 503")

    with subtest("502 page for a dead backend"):
        expect("b.example.com", "502", contains="Not reachable right now")
        expect("d.example.com", "502", port=8080, contains="Not reachable right now")

    with subtest("catch-all on the Traefik entrypoint"):
        expect("unknown.example.com", "503", port=8080, contains="Down for maintenance")

    with subtest("nginx: one name in maintenance"):
        machine.succeed("maintenance on a.example.com Upgrade until ten")
        expect("a.example.com", "503", contains="Upgrade until ten")
        headers = machine.succeed("curl -sI -H 'Host: a.example.com' http://127.0.0.1/")
        assert "Retry-After: 300" in headers, headers
        expect("b.example.com", "502")
        expect("c.example.com", "200", port=8080)
        assert "a.example.com" in machine.succeed("maintenance status")

    with subtest("nginx: bypass"):
        expect("a.example.com", "200", extra=f"-b 'maintenance_bypass={token}'", contains="backend ok")
        expect("a.example.com", "503", extra="-b 'maintenance_bypass=wrong'")
        expect("a.example.com", "200", path="/_maintenance/bypass", contains="Continue")
        out = machine.succeed(
            f"curl -s -D - -o /dev/null -d key={token} -H 'Host: a.example.com' http://127.0.0.1/_maintenance/bypass"
        )
        assert f"maintenance_bypass={token};" in out, out
        expect("a.example.com", "403", path="/_maintenance/bypass", extra="-d key=wrong")

    with subtest("nginx: back from maintenance"):
        machine.succeed("maintenance off a.example.com")
        expect("a.example.com", "200")

    with subtest("Traefik: switching without a restart"):
        pid = machine.succeed("systemctl show -P MainPID traefik.service").strip()
        machine.succeed("maintenance on c.example.com Database migration")
        machine.wait_until_succeeds(
            "curl -s -H 'Host: c.example.com' http://127.0.0.1:8080/ | grep -q 'Database migration'"
        )
        expect("c.example.com", "503", port=8080)
        expect("d.example.com", "502", port=8080)
        expect("c.example.com", "200", port=8080, extra=f"-b 'maintenance_bypass={token}'")
        expect("c.example.com", "200", port=8080, path="/_maintenance/bypass", contains="Continue")
        machine.succeed("maintenance off c.example.com")
        machine.wait_until_succeeds(
            "curl -sf -H 'Host: c.example.com' http://127.0.0.1:8080/ | grep -q 'backend ok'"
        )
        assert machine.succeed("systemctl show -P MainPID traefik.service").strip() == pid

    with subtest("all"):
        machine.succeed("maintenance on all Moving")
        expect("a.example.com", "503", contains="Moving")
        machine.wait_until_succeeds(
            "curl -s -H 'Host: c.example.com' http://127.0.0.1:8080/ | grep -q Moving"
        )
        machine.succeed("maintenance off all")
        expect("a.example.com", "200")
        machine.wait_until_succeeds(
            "curl -sf -H 'Host: c.example.com' http://127.0.0.1:8080/ | grep -q 'backend ok'"
        )

    with subtest("many switches in a row stay below the start limit"):
        # Each on/off starts maintenance-traefik-sync.service; systemd's
        # default limit is 5 starts in 10 s.
        for _ in range(6):
            machine.succeed("maintenance on c.example.com Burst")
            machine.succeed("maintenance off c.example.com")
        machine.wait_until_succeeds(
            "curl -sf -H 'Host: c.example.com' http://127.0.0.1:8080/ | grep -q 'backend ok'"
        )

    with subtest("the command warns about unknown names"):
        out = machine.succeed("maintenance on nope.example.com 2>&1")
        assert "not a maintenance name" in out, out
        machine.succeed("maintenance off nope.example.com")
        machine.fail("maintenance on 'Bad Name'")
  '';
}
