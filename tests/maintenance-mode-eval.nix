# Maintenance mode without a VM (runs on Linux and macOS):
#
# - the module evaluated for three hosts: what it adds to nginx (flag
#   check, error pages, the cookie map or its include) and to Traefik
#   (routers, middleware, the sync unit's arguments), and the assertion for
#   a token without nginx's map file;
# - the responder, started on a socket like systemd starts it, against the
#   settings those hosts produce: statuses, texts in both languages, brand,
#   reasons, Retry-After, the bypass form and its cookie;
# - traefik-sync.py on a flag directory: routers for valid names only, the
#   cookie exemption with a token, an owner-only file.
#
# `modules` is the directory holding the modules, `hardening` the module
# with the `hardening` sandbox option.
{
  pkgs,
  modules,
  hardening,
}:
let
  inherit (pkgs) lib;

  token = "test-token-0123456789abcdefghijklmnopqrstuvwxyz";

  # Only option values are read, so the rest of a system can stay
  # undefined.
  eval =
    extra:
    (import (pkgs.path + "/nixos/lib/eval-config.nix") {
      system = "x86_64-linux";
      modules = [
        (modules + "/maintenance-mode.nix")
        hardening
        {
          system.stateVersion = lib.trivial.release;
          services.nginx.enable = true;
          services.nginx.virtualHosts = {
            "a.example.com".locations."/".proxyPass = "http://127.0.0.1:8001";
            "b.example.com".locations."/".proxyPass = "http://127.0.0.1:8002";
          };
          services.traefik.enable = true;
          services.maintenanceMode = {
            enable = true;
            nginx.vhosts = [ "a.example.com" ];
            nginx.errorPagesOnly = [ "b.example.com" ];
            traefik = {
              enable = true;
              entryPoint = "web";
              names = [ "c.example.com" ];
            };
          };
        }
        extra
      ];
    }).config;

  # English defaults, no bypass.
  en = eval { };

  # German with a brand, an overridden text, a bypass token and a cookie
  # for the whole domain, and the catch-all router.
  de = eval {
    services.maintenanceMode = {
      language = "de";
      page.brand = "Example Lab";
      texts."503".text = "Back at ten.";
      bypass = {
        cookieName = "test_bypass";
        cookieDomain = "example.com";
        tokenFile = "/run/maintenance-token";
        nginxMapFile = "/run/maintenance-map.conf";
      };
      traefik.catchAll = true;
    };
  };

  # A token without nginx's map file.
  noMap = eval { services.maintenanceMode.bypass.tokenFile = "/run/maintenance-token"; };

  failed =
    cfg:
    map (a: a.message) (
      lib.filter (a: !a.assertion && lib.hasPrefix "services.maintenanceMode" a.message) cfg.assertions
    );

  vhost = cfg: name: cfg.services.nginx.virtualHosts.${name};
  traefikHttp = cfg: cfg.services.traefik.dynamicConfigOptions.http;
  syncArgs = cfg: cfg.systemd.services.maintenance-traefik-sync.serviceConfig.ExecStart;

  has = needle: hay: lib.hasInfix needle hay;

  expectations = [
    {
      what = "no assertion fails for the valid hosts";
      ok = failed en == [ ] && failed de == [ ];
    }
    {
      what = "a token without nginx's map file fails";
      ok =
        failed noMap == [
          "services.maintenanceMode.bypass: nginx vhosts need nginxMapFile next to tokenFile"
        ];
    }
    {
      what = "switch vhost: flag check, error page and bypass path";
      ok =
        has "if (-f /var/lib/maintenance/$server_name)" (vhost en "a.example.com").extraConfig
        && has "error_page 502 503 504 @maintenance_mode;" (vhost en "a.example.com").extraConfig
        && (vhost en "a.example.com").locations ? "^~ /_maintenance/"
        && (vhost en "a.example.com").locations ? "@maintenance_mode";
    }
    {
      what = "error-pages-only vhost: no switch";
      ok =
        !(has "return 503" (vhost en "b.example.com").extraConfig)
        && has "error_page 502 504 @maintenance_mode;" (vhost en "b.example.com").extraConfig
        && !((vhost en "b.example.com").locations ? "^~ /_maintenance/");
    }
    {
      what = "the cookie map: empty without a token, included with one";
      ok =
        has "map $cookie_maintenance_bypass $maintenance_mode_cookie" en.services.nginx.appendHttpConfig
        && has "include /run/maintenance-map.conf;" de.services.nginx.appendHttpConfig
        && has ''"TOKEN" 1;'' (de.services.maintenanceMode.bypass.nginxMap "TOKEN")
        && has "$cookie_test_bypass" (de.services.maintenanceMode.bypass.nginxMap "TOKEN");
    }
    {
      what = "Traefik: middleware, bypass router, catch-all only when asked";
      ok =
        (traefikHttp en).middlewares.maintenance-mode-errors.errors.query == "/_maintenance_status/{status}"
        && (traefikHttp en).routers.maintenance-mode-path.entryPoints == [ "web" ]
        && !((traefikHttp en).routers ? maintenance-mode-fallback)
        && (traefikHttp de).routers ? maintenance-mode-fallback
        && en.services.maintenanceMode.traefik.errorsMiddleware == "maintenance-mode-errors";
    }
    {
      what = "traefik-sync gets the entrypoint, cookie and token file";
      ok =
        has "web maintenance-mode maintenance_bypass ''" (syncArgs en)
        && has "web maintenance-mode test_bypass /run/maintenance-token" (syncArgs de);
    }
    {
      what = "nginx's map bucket holds the token only where one is used";
      ok = de.services.nginx.mapHashBucketSize == 128 && en.services.nginx.mapHashBucketSize == null;
    }
    {
      what = "the responder reads the token as a credential";
      ok =
        de.systemd.services.maintenance-responder.serviceConfig.LoadCredential == [
          "bypass-token:/run/maintenance-token"
        ]
        && !(en.systemd.services.maintenance-responder.serviceConfig ? LoadCredential);
    }
  ];

  failedExpectations = map (e: e.what) (lib.filter (e: !e.ok) expectations);

  settingsFile =
    name: cfg:
    pkgs.writeText "maintenance-mode-${name}.json" (
      builtins.toJSON cfg.services.maintenanceMode.responderSettings
    );

  scripts = modules + "/maintenance-mode";
in
assert lib.assertMsg (
  failedExpectations == [ ]
) "maintenance-mode: failed: ${lib.concatStringsSep "; " failedExpectations}";
pkgs.runCommand "maintenance-mode-eval"
  {
    nativeBuildInputs = [ pkgs.python3 ];
    # The responder listens on loopback.
    __darwinAllowLocalNetworking = true;
  }
  ''
    set -euo pipefail
    python3 -I -c 'import ast, sys; [ast.parse(open(f).read(), f) for f in sys.argv[1:]]' \
      ${scripts}/responder.py ${scripts}/traefik-sync.py
    h=${./maintenance-mode/harness.py}
    python3 -I $h responder ${scripts}/responder.py ${settingsFile "en" en} en
    python3 -I $h responder ${scripts}/responder.py ${settingsFile "de" de} de ${token}
    python3 -I $h sync ${scripts}/traefik-sync.py
    python3 -I $h sync ${scripts}/traefik-sync.py ${token}
    touch $out
  ''
