# nixos-maintenance-mode

Maintenance mode and error pages for the web front of a NixOS host, the same for nginx and Traefik.

- `maintenance on cloud.example.com "Upgrade, back at 10 pm"` on the host switches that name to a 503 page with the reason and `Retry-After`. The service itself keeps running. `maintenance on all` switches every name. `maintenance off` switches back.
- The flags are files (`/var/lib/maintenance/<name>`, the content is the reason), so maintenance survives a reboot. Switching needs no reload: nginx tests the file on every request, and a oneshot turns the flags into Traefik routers in a watched directory.
- When the service behind the proxy does not answer, nginx's and Traefik's own 502/504 show the same page. The service's own error responses pass untouched: a JSON 503 from an API stays JSON.
- Optional bypass: whoever holds a cookie with a secret token sees the service anyway. The page at `/_maintenance/bypass` sets it, `/_maintenance/clear` removes it. This is a convenience for testing in the browser, not a security boundary.
- One small responder (Python, socket-activated, loopback only, sandboxed) renders every page. Texts are built in for English and German and can be overridden one by one.

## Usage

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    maintenance-mode.url = "github:tioan/nixos-maintenance-mode/v0.1.0";
    maintenance-mode.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    { nixpkgs, maintenance-mode, ... }:
    {
      nixosConfigurations.web = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          maintenance-mode.nixosModules.default
          ./configuration.nix
        ];
      };
    };
}
```

nginx, with one service that can be switched and one that only gets the error pages:

```nix
{
  services.nginx.virtualHosts = {
    "cloud.example.com".locations."/".proxyPass = "http://127.0.0.1:9200";
    "s3.example.com".locations."/".proxyPass = "http://127.0.0.1:3900";
  };

  services.maintenanceMode = {
    enable = true;
    nginx.vhosts = [ "cloud.example.com" ];
    nginx.errorPagesOnly = [ "s3.example.com" ];
  };
}
```

Traefik: name the entrypoint and add the errors middleware to the routers that should show the 502/504 page:

```nix
{ config, ... }:
{
  services.traefik.dynamicConfigOptions.http.routers.grafana = {
    entryPoints = [ "websecure" ];
    rule = "Host(`grafana.example.com`)";
    middlewares = [ config.services.maintenanceMode.traefik.errorsMiddleware ];
    service = "grafana";
  };

  services.maintenanceMode = {
    enable = true;
    traefik = {
      enable = true;
      entryPoint = "websecure";
      names = [ "grafana.example.com" ];
    };
  };
}
```

On the host:

```
maintenance on grafana.example.com "Upgrade to 12.x, back in 20 minutes"
maintenance status
maintenance off grafana.example.com
```

### Bypass token from sops-nix

With [sops-nix](https://github.com/Mic92/sops-nix) imported, `nixosModules.sops` takes the token from a sops secret and renders nginx's cookie map as a sops template, so the token never lands in the world-readable store:

```nix
{
  imports = [ maintenance-mode.nixosModules.sops ];

  services.maintenanceMode = {
    enable = true;
    nginx.vhosts = [ "cloud.example.com" ];
    sops = {
      enable = true;
      file = ./secrets/maintenance.yaml; # key maintenance_bypass_token
    };
    # One cookie for every service under the domain; null (the default)
    # keeps it to the one name.
    bypass.cookieDomain = "example.com";
  };
}
```

The token must be 32 to 100 characters of `[A-Za-z0-9_-]` (with a token, the module raises nginx's `map_hash_bucket_size` to 128 by default, which holds keys up to about 100 characters), for example `openssl rand -base64 48 | tr '+/' '-_' | tr -d '='`.

With another secrets tool, set `bypass.tokenFile` to the token's runtime path. For nginx, also set `bypass.nginxMapFile` to a runtime file (readable by nginx) with the text of `config.services.maintenanceMode.bypass.nginxMap "<token>"`, rendered by that tool's templating.

### Texts and language

```nix
{
  services.maintenanceMode = {
    language = "de"; # built in: "en" (default), "de"
    page.brand = "Example Lab"; # shown above the status and in the title
    texts."503".text = "Back at 10 pm.";
  };
}
```

`texts` replaces single entries of the built-in texts (`modules/maintenance-mode/texts.nix`): per status (`"503"`, `"502"`, `"504"`, `"404"`, `"403"`, `"200"`) a `label`, `title` and `text`, plus `form.submit`. For another language, pick the closest built-in one and replace every entry. `page.template` replaces the HTML page; its placeholders are listed in the option's description.

## Options

All under `services.maintenanceMode`:

| Option | Default | |
|---|---|---|
| `enable` | `false` | Responder, flag directory, `maintenance` command |
| `port` | `8089` | Loopback port of the responder |
| `retryAfter` | `300` | `Retry-After` on the 503 page, seconds |
| `language` | `"en"` | Built-in texts and the page's `lang`: `"en"`, `"de"` |
| `texts` | `{ }` | Single texts replacing the built-in ones |
| `page.brand` | `""` | Name above the status and in the title; empty leaves it out |
| `page.template` | built in | HTML template of every page |
| `nginx.vhosts` | `[ ]` | nginx virtualHosts (attribute names) that can be switched; also get the 502/504 page |
| `nginx.errorPagesOnly` | `[ ]` | nginx virtualHosts that only get the 502/504 page |
| `traefik.enable` | `false` | Maintenance routers and the errors middleware in Traefik |
| `traefik.entryPoint` | - | Entrypoint of the maintenance routers (required with Traefik) |
| `traefik.names` | `[ ]` | Names Traefik serves, for the command's sanity check |
| `traefik.catchAll` | `false` | Names no router serves get the maintenance page instead of a 404 |
| `traefik.dynamicDir` | `"/run/traefik-dynamic"` | Directory Traefik's file provider watches |
| `traefik.errorsMiddleware` | `"maintenance-mode-errors"` | Read-only: the middleware's name for your routers |
| `bypass.tokenFile` | `null` | Runtime path of the token; null disables the bypass |
| `bypass.nginxMapFile` | `null` | Runtime path of nginx's cookie map (with nginx vhosts and a token) |
| `bypass.nginxMap` | | Read-only: the map's text for a given token |
| `bypass.cookieName` | `"maintenance_bypass"` | Name of the cookie |
| `bypass.cookieDomain` | `null` | Cookie for every name under this domain; null: host-only |
| `bypass.cookieMaxAge` | `43200` | Lifetime of the cookie, seconds |
| `sops.enable` | `false` | (`nixosModules.sops`) the token from sops-nix |
| `sops.file` | `null` | sops file with the token; null for `sops.defaultSopsFile` |
| `sops.secretName` | `"maintenance_bypass_token"` | Name of the secret |
| `sops.templateName` | `"nginx-maintenance-bypass.conf"` | Name of the template for nginx's map |

## Caveats

- **nginx and `allow`/`deny`:** the maintenance check is a rewrite-phase `return`, which runs before `allow`/`deny`. A switched vhost answers its maintenance page to clients it would otherwise refuse. List only vhosts whose port only allowed clients reach anyway.
- **Traefik's static config:** the NixOS Traefik module points its file provider at one generated file; maintenance routers need a watched directory. With `traefik.enable`, this module sets `services.traefik.staticConfigFile` to the module's static options with `providers.file.directory`, and links the module's dynamic config into that directory. A `staticConfigFile` of your own conflicts with it.
- **Router priorities:** the maintenance routers use priority 9000 (a name) and 10000 (`all`), the bypass path 20000. Keep your own routers below 9000.
- **Errors middleware:** Traefik's errors middleware also replaces the service's own 502/504, unlike nginx's `error_page`. That is why it only handles 502 and 504.

## Tests

`nix flake check` runs `maintenance-mode-eval` on Linux and macOS (the module's nginx and Traefik output, the responder on a socket in both languages, the Traefik sync) and, on x86_64-linux, the NixOS VM test `maintenance-mode`: nginx and Traefik in front of a live and a dead backend, flags, reasons, bypass, error pages, Traefik switching without a restart.

The units use the `hardening` sandbox option from [nixos-textfile-metrics](https://github.com/tioan/nixos-textfile-metrics); the flake's modules import it.

## License

MIT
