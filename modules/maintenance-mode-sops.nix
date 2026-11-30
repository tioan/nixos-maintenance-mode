# The bypass token of modules/maintenance-mode.nix from sops-nix: the token
# as a sops secret (bypass.tokenFile), nginx's cookie map as a sops
# template owned by nginx (bypass.nginxMapFile), so the token stays out of
# the world-readable store. Needs sops-nix imported by the host.
{ config, lib, ... }:
let
  cfg = config.services.maintenanceMode;
  sopsCfg = cfg.sops;
  usesNginx = cfg.nginx.vhosts != [ ];
in
{
  imports = [ ./maintenance-mode.nix ];

  options.services.maintenanceMode.sops = {
    enable = lib.mkEnableOption "the bypass token from sops-nix";

    file = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "sops file with the token; null for sops.defaultSopsFile.";
    };

    secretName = lib.mkOption {
      type = lib.types.str;
      default = "maintenance_bypass_token";
      description = "Name of the sops secret holding the token.";
    };

    templateName = lib.mkOption {
      type = lib.types.str;
      default = "nginx-maintenance-bypass.conf";
      description = "Name of the sops template rendered as nginx's cookie map.";
    };
  };

  config = lib.mkIf (cfg.enable && sopsCfg.enable) {
    sops.secrets.${sopsCfg.secretName} = {
      restartUnits = [
        "maintenance-responder.service"
      ]
      ++ lib.optional cfg.traefik.enable "maintenance-traefik-sync.service";
    }
    // lib.optionalAttrs (sopsCfg.file != null) { sopsFile = sopsCfg.file; };

    # Rendered at activation, included by nginx at runtime (nginx -t runs on
    # the host, where it exists).
    sops.templates.${sopsCfg.templateName} = lib.mkIf usesNginx {
      owner = "nginx";
      content = cfg.bypass.nginxMap config.sops.placeholder.${sopsCfg.secretName};
      reloadUnits = [ "nginx.service" ];
    };

    services.maintenanceMode.bypass = {
      tokenFile = config.sops.secrets.${sopsCfg.secretName}.path;
      nginxMapFile = lib.mkIf usesNginx config.sops.templates.${sopsCfg.templateName}.path;
    };
  };
}
