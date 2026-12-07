# Maintenance mode for a host's web services, the same for nginx and
# Traefik: a flag file switches a name to a 503 page, and the proxy shows
# the same page (with 502/504) when the service behind it does not answer.
#
# The pieces:
#  - Flags: /var/lib/maintenance/<fqdn> or /var/lib/maintenance/all, the
#    file's content is the reason shown on the page. Persistent on purpose:
#    a reboot in the middle of maintenance keeps the service closed.
#    Set with `maintenance on|off|status` on the host.
#  - Responder (maintenance-mode/responder.py): socket-activated, loopback
#    only, renders the page for both proxies - one place that decides
#    between maintenance and failure, instead of one nginx and one Traefik
#    version.
#  - nginx (option nginx.vhosts): checks the flag on every request -
#    `if (-f ...)` is evaluated per request (no open_file_cache here), so
#    switching needs no reload. Its own 502/504 go to the same page; the
#    service's own error responses pass untouched (proxy_intercept_errors
#    stays off - an S3 server's XML errors, an OIDC provider's JSON).
#  - Traefik (option traefik.enable): has no file test, so a oneshot turns
#    the flags into routers in a watched directory (maintenance-mode/
#    traefik-sync.py); Traefik picks them up without a restart.
#  - Bypass (option bypass.tokenFile): whoever holds the cookie with the
#    token sees the service anyway. A convenience for testing in the
#    browser, not a security boundary: the service's own login, the proxy's
#    SSO and allow/deny all still apply. maintenance-mode-sops.nix takes the
#    token from sops-nix.
#
# Caveat for nginx vhosts with allow/deny: the check is a rewrite-phase
# `return`, which runs before allow/deny (the access phase), so the page
# would also reach clients the vhost otherwise refuses. Only list vhosts
# whose port only allowed clients reach anyway.
#
# The units use the `hardening` sandbox option of
# github:tioan/nixos-textfile-metrics (nixosModules.hardening); the flake's
# nixosModules import it.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.maintenanceMode;
  bypass = cfg.bypass;

  flagDir = "/var/lib/maintenance";
  hasToken = bypass.tokenFile != null;

  responderUrl = "http://127.0.0.1:${toString cfg.port}";

  python = pkgs.python3;

  # The names Traefik objects carry; the middleware's is exported as
  # traefik.errorsMiddleware.
  traefikService = "maintenance-mode";

  builtinTexts = import ./maintenance-mode/texts.nix;

  responderConfig = pkgs.writeText "maintenance-mode.json" (builtins.toJSON cfg.responderSettings);

  nginxCfg = config.services.nginx;
  nginxNames = map (
    n:
    let
      v = nginxCfg.virtualHosts.${n};
    in
    if v.serverName != null then v.serverName else n
  ) cfg.nginx.vhosts;
  knownNames = lib.unique (nginxNames ++ cfg.traefik.names);

  # --- Traefik: own static config pointing at a directory ------------------
  # The NixOS module always sets providers.file.filename to its generated
  # dynamic config (recursiveUpdate, not overridable), and Traefik takes a
  # filename or a directory, not both. So the static config is generated
  # here instead, with the module's dynamic config linked into the
  # directory next to the maintenance routers.
  traefikCfg = config.services.traefik;
  toml = pkgs.formats.toml { };
  traefikDynamicFile = toml.generate "traefik-dynamic.toml" traefikCfg.dynamicConfigOptions;
  traefikStaticFile = toml.generate "traefik-static.toml" (
    lib.recursiveUpdate traefikCfg.staticConfigOptions {
      providers.file = {
        directory = cfg.traefik.dynamicDir;
        watch = true;
      };
    }
  );

  maintenanceCli = pkgs.writeShellApplication {
    name = "maintenance";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.systemd
    ];
    text = ''
      dir=${flagDir}
      known=(${lib.escapeShellArgs knownNames})
      traefik=${lib.boolToString cfg.traefik.enable}

      usage() {
        echo "usage: maintenance on <fqdn|all> [reason ...]" >&2
        echo "       maintenance off <fqdn|all>" >&2
        echo "       maintenance status" >&2
        exit 1
      }

      check_name() {
        [[ "$1" =~ ^[a-z0-9][a-z0-9.-]*$ ]] || { echo "invalid name: $1" >&2; exit 1; }
        [ "$1" = all ] && return 0
        local k
        for k in "''${known[@]}"; do [ "$k" = "$1" ] && return 0; done
        echo "warning: $1 is not a maintenance name on $(hostname) (known: ''${known[*]:-none})" >&2
      }

      sync() {
        if [ "$traefik" = true ]; then systemctl start maintenance-traefik-sync.service; fi
      }

      case "''${1:-}" in
        on)
          [ $# -ge 2 ] || usage
          check_name "$2"
          name=$2; shift 2
          printf '%s\n' "$*" > "$dir/.$name.tmp"
          chmod 0644 "$dir/.$name.tmp"
          mv "$dir/.$name.tmp" "$dir/$name"
          sync
          echo "maintenance on: $name''${*:+ ($*)}"
          ;;
        off)
          [ $# -eq 2 ] || usage
          check_name "$2"
          rm -f "$dir/$2"
          sync
          echo "maintenance off: $2"
          ;;
        status)
          found=0
          for f in "$dir"/*; do
            [ -f "$f" ] || continue
            found=1
            printf '%s\t%s\t%s\n' "$(basename "$f")" "$(date -r "$f" '+%F %R')" "$(head -c 200 "$f")"
          done
          [ $found = 1 ] || echo "no maintenance on $(hostname)"
          ;;
        *) usage ;;
      esac
    '';
  };
in
{
  options.services.maintenanceMode = {
    enable = lib.mkEnableOption "maintenance mode and error pages for the host's web front (nginx/Traefik)";

    port = lib.mkOption {
      type = lib.types.port;
      default = 8089;
      description = "Loopback port of the responder that renders the maintenance and error pages.";
    };

    retryAfter = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
      description = "Retry-After (seconds) on the 503 maintenance page.";
    };

    responderSettings = lib.mkOption {
      type = lib.types.attrs;
      internal = true;
      readOnly = true;
      default = {
        inherit flagDir;
        template = "${cfg.page.template}";
        inherit (cfg) language retryAfter;
        inherit (cfg.page) brand;
        texts = lib.recursiveUpdate builtinTexts.${cfg.language} cfg.texts;
        inherit (bypass) cookieName cookieDomain cookieMaxAge;
      };
      description = "The responder's configuration, written to its JSON file (read by the tests).";
    };

    language = lib.mkOption {
      type = lib.types.enum (lib.attrNames builtinTexts);
      default = "en";
      description = "Language of the built-in page texts, and the page's `lang` attribute.";
    };

    texts = lib.mkOption {
      type = lib.types.attrsOf (lib.types.attrsOf lib.types.str);
      default = { };
      example = lib.literalExpression ''
        {
          "503".text = "Back at 10 pm.";
          form.submit = "Go";
        }
      '';
      description = ''
        Page texts that replace single entries of the built-in ones for
        `language` (maintenance-mode/texts.nix): per status ("503", "502",
        "504", "404", "403", "200") `label`, `title` and `text`, and
        `form.submit`. @SCOPE@ in a text becomes the bypass cookie's scope.
      '';
    };

    page = {
      brand = lib.mkOption {
        type = lib.types.str;
        default = "";
        example = "Example Lab";
        description = "Name shown above the status code and in the title; empty leaves both out.";
      };

      template = lib.mkOption {
        type = lib.types.path;
        default = ./maintenance-mode/page.html;
        defaultText = lib.literalExpression "./maintenance-mode/page.html";
        description = ''
          HTML template of every page. Placeholders: @LANG@, @STATUS@,
          @LABEL@, @TITLE@, @TITLE_SUFFIX@, @BRAND@, @TEXT@, @REASON@ (the
          reason and, on the bypass page, the form), @HOST@.
        '';
      };
    };

    bypass = {
      tokenFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/run/secrets/maintenance_bypass_token";
        description = ''
          Runtime path of the bypass token (32 to 100 characters of
          `[A-Za-z0-9_-]`; with nginx, longer keys need a larger
          services.nginx.mapHashBucketSize than the 128 set here), read by
          root. null disables the bypass. With
          nginx vhosts, `nginxMapFile` must be set too.
        '';
      };

      nginxMapFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Runtime path of a file nginx includes in its http block, readable
          by nginx: the text of `nginxMap` applied to the token. Kept out of
          the world-readable store, so it is rendered at runtime (a sops-nix
          or agenix template). maintenance-mode-sops.nix sets it.
        '';
      };

      nginxMap = lib.mkOption {
        type = lib.types.functionTo lib.types.str;
        readOnly = true;
        default = token: ''
          map $cookie_${bypass.cookieName} $maintenance_mode_cookie {
            default "";
            "${token}" 1;
          }
        '';
        defaultText = lib.literalExpression "token: \"map $cookie_<cookieName> $maintenance_mode_cookie { ... }\"";
        description = "The content of `nginxMapFile` for a given token (or a template placeholder).";
      };

      cookieName = lib.mkOption {
        type = lib.types.strMatching "[A-Za-z0-9_]+";
        default = "maintenance_bypass";
        description = "Name of the bypass cookie.";
      };

      cookieDomain = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "example.com";
        description = "Domain of the bypass cookie, one cookie for every service below it; null for a host-only cookie.";
      };

      cookieMaxAge = lib.mkOption {
        type = lib.types.ints.positive;
        default = 43200;
        description = "Lifetime of the bypass cookie in seconds (default 12 h).";
      };
    };

    nginx = {
      vhosts = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "cloud.example.com" ];
        description = ''
          nginx virtualHosts (attribute names) that can be switched to
          maintenance and show the error page for nginx's own 502/504. The
          flag is looked up by the vhost's server name. Mind the allow/deny
          caveat in the module header.
        '';
      };

      errorPagesOnly = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "nginx virtualHosts that only get the 502/504 page, no maintenance switch.";
      };
    };

    traefik = {
      enable = lib.mkEnableOption "maintenance routers and the 502/504 page in Traefik";

      entryPoint = lib.mkOption {
        type = lib.types.str;
        example = "websecure";
        description = ''
          The entrypoint the maintenance routers, the bypass path and the
          catch-all router live on. Only that one: an entrypoint whose
          names must never answer with a maintenance page (a control plane,
          say) stays outside.
        '';
      };

      names = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Names Traefik serves on the entrypoint - only for the `maintenance` command's sanity check.";
      };

      catchAll = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Give names no other router serves on the entrypoint the
          maintenance page instead of Traefik's bare 404 - for a front
          that other proxies switch services to while their own host is
          down.
        '';
      };

      dynamicDir = lib.mkOption {
        type = lib.types.str;
        default = "/run/traefik-dynamic";
        description = "Directory Traefik's file provider watches.";
      };

      errorsMiddleware = lib.mkOption {
        type = lib.types.str;
        readOnly = true;
        default = "maintenance-mode-errors";
        description = "Name of the errors middleware for 502/504; add it to the routers that should show the page.";
      };
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        assertions =
          map (n: {
            # A typo would silently create a new vhost with only this
            # module's locations in it.
            assertion = nginxCfg.virtualHosts ? ${n} && nginxCfg.virtualHosts.${n}.locations ? "/";
            message = "services.maintenanceMode.nginx: virtualHost ${n} does not exist (or has no location /)";
          }) (cfg.nginx.vhosts ++ cfg.nginx.errorPagesOnly)
          ++ [
            {
              assertion = hasToken -> cfg.nginx.vhosts == [ ] || bypass.nginxMapFile != null;
              message = "services.maintenanceMode.bypass: nginx vhosts need nginxMapFile next to tokenFile";
            }
          ];

        systemd.tmpfiles.rules = [ "d ${flagDir} 0755 root root -" ];

        environment.systemPackages = [ maintenanceCli ];

        systemd.sockets.maintenance-responder = {
          description = "Maintenance and error page responder";
          wantedBy = [ "sockets.target" ];
          listenStreams = [ "127.0.0.1:${toString cfg.port}" ];
        };

        systemd.services.maintenance-responder = {
          description = "Maintenance and error page responder";
          requires = [ "maintenance-responder.socket" ];
          environment.PYTHONUNBUFFERED = "1";
          serviceConfig = {
            ExecStart = "${python.interpreter} -I ${./maintenance-mode/responder.py} ${responderConfig}";
            LoadCredential = lib.mkIf hasToken [ "bypass-token:${bypass.tokenFile}" ];
            DynamicUser = true;
            Restart = "on-failure";
          };
          # Its socket listens on loopback, so nothing else may reach it
          # either.
          hardening = {
            enable = true;
            level = "strict";
            network = "loopback";
          };
        };
      }

      # --- nginx ---------------------------------------------------------------
      (lib.mkIf (cfg.nginx.vhosts != [ ] || cfg.nginx.errorPagesOnly != [ ]) {
        # Who skips the check: the bypass endpoints themselves, and the
        # holder of the cookie. nginx's `if` has no "and"/"or", so the parts
        # are combined in maps; an empty value is false.
        services.nginx.appendHttpConfig = ''
          map $uri $maintenance_mode_path {
            ~^/_maintenance/ 1;
            default "";
          }
          ${
            if hasToken && bypass.nginxMapFile != null then
              "include ${bypass.nginxMapFile};"
            else
              ''
                map $cookie_${bypass.cookieName} $maintenance_mode_cookie {
                  default "";
                }''
          }
          map "$maintenance_mode_path$maintenance_mode_cookie" $maintenance_mode_exempt {
            "" "";
            default 1;
          }
        '';

        # The token is a map key; nginx's default bucket (the CPU's cache
        # line, often 64 bytes) holds keys up to about 45 characters only.
        services.nginx.mapHashBucketSize = lib.mkIf (hasToken && bypass.nginxMapFile != null) (
          lib.mkDefault 128
        );

        services.nginx.virtualHosts = lib.mkMerge (
          map (n: {
            ${n} = {
              # $server_name rather than the name at build time: same flag for
              # every vhost of one name (several listeners of one service).
              extraConfig = lib.mkAfter ''
                set $maintenance_mode "";
                if (-f ${flagDir}/all) { set $maintenance_mode 1; }
                if (-f ${flagDir}/$server_name) { set $maintenance_mode 1; }
                if ($maintenance_mode_exempt) { set $maintenance_mode ""; }
                if ($maintenance_mode) { return 503; }
                error_page 502 503 504 @maintenance_mode;
              '';
              locations."^~ /_maintenance/" = {
                proxyPass = responderUrl;
                recommendedProxySettings = false;
                extraConfig = ''
                  proxy_set_header Host $host;
                '';
              };
            };
          }) cfg.nginx.vhosts
          ++ map (n: {
            ${n}.extraConfig = lib.mkAfter ''
              error_page 502 504 @maintenance_mode;
            '';
          }) cfg.nginx.errorPagesOnly
          ++ map (n: {
            # The status goes along as a header: a named location's
            # proxy_pass cannot carry a path. GET without the body - an S3 PUT
            # that ran into a 502 has nothing to send to the page.
            ${n}.locations."@maintenance_mode" = {
              proxyPass = responderUrl;
              recommendedProxySettings = false;
              extraConfig = ''
                proxy_method GET;
                proxy_pass_request_body off;
                proxy_set_header Content-Length "";
                proxy_set_header Host $host;
                proxy_set_header X-Maintenance-Status $status;
              '';
            };
          }) (cfg.nginx.vhosts ++ cfg.nginx.errorPagesOnly)
        );
      })

      # --- Traefik -------------------------------------------------------------
      (lib.mkIf cfg.traefik.enable {
        services.traefik.staticConfigFile = traefikStaticFile;

        services.traefik.dynamicConfigOptions.http = {
          services.${traefikService}.loadBalancer.servers = [ { url = responderUrl; } ];

          # Only 502/504: unlike nginx's error_page, this middleware also
          # replaces the service's own responses, and a 503 with JSON from
          # an API should stay JSON.
          middlewares.${cfg.traefik.errorsMiddleware}.errors = {
            status = [
              "502"
              "504"
            ];
            service = traefikService;
            query = "/_maintenance_status/{status}";
          };

          routers = {
            # The bypass form, always reachable, whatever else matches.
            maintenance-mode-path = {
              entryPoints = [ cfg.traefik.entryPoint ];
              rule = "PathPrefix(`/_maintenance/`)";
              priority = 20000;
              service = traefikService;
            };
          }
          // lib.optionalAttrs cfg.traefik.catchAll {
            # Names nothing else serves get the maintenance page instead of a
            # bare 404.
            maintenance-mode-fallback = {
              entryPoints = [ cfg.traefik.entryPoint ];
              rule = "PathPrefix(`/`)";
              priority = 1;
              service = traefikService;
            };
          };
        };

        systemd.tmpfiles.rules = [
          "d ${cfg.traefik.dynamicDir} 0750 traefik traefik -"
          "L+ ${cfg.traefik.dynamicDir}/nixos.toml - - - - ${traefikDynamicFile}"
        ];

        systemd.services.maintenance-traefik-sync = {
          description = "Write Traefik's maintenance routers from the flag files";
          wantedBy = [ "traefik.service" ];
          before = [ "traefik.service" ];
          after = [ "systemd-tmpfiles-setup.service" ];
          # Every `maintenance on|off` starts this unit once, so switching a
          # few names in a row exceeds systemd's default start limit (5
          # starts in 10 s) and the command fails. The sync is idempotent,
          # cheap and has no Restart=, so there is no loop to guard against.
          startLimitIntervalSec = 0;
          serviceConfig = {
            Type = "oneshot";
            ExecStart = lib.escapeShellArgs [
              python.interpreter
              "-I"
              "${./maintenance-mode/traefik-sync.py}"
              flagDir
              "${cfg.traefik.dynamicDir}/maintenance.yml"
              "traefik"
              cfg.traefik.entryPoint
              traefikService
              bypass.cookieName
              (if hasToken then bypass.tokenFile else "")
            ];
          };
          # Root, but it may only write Traefik's dynamic directory (0750
          # traefik, hence CAP_DAC_OVERRIDE) and hand its file to traefik
          # (CAP_CHOWN).
          hardening = {
            enable = true;
            level = "strict";
            capabilities = [
              "CAP_CHOWN"
              "CAP_DAC_OVERRIDE"
            ];
            systemCalls = [ "@chown" ];
            writablePaths = [ cfg.traefik.dynamicDir ];
          };
        };

        # The directory is watched, but a changed dynamic config should not
        # depend on that: restart like the module does when its file changes.
        systemd.services.traefik.restartTriggers = [ traefikDynamicFile ];
      })
    ]
  );
}
