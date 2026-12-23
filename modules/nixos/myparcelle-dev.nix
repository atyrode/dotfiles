# Only the public edge belongs to the machine. The development checkout owns
# its application and isolated identity service; neither upstream is exposed
# beyond loopback, and an absent checkout answers 502 rather than a fallback.
#
# The application edge is TLS, compression and forwarding, nothing else: the
# application owns caching (fingerprinted assets immutable, documents
# revalidated, invitation shells never stored) and the admin gate on
# /storybook/, exactly as on production. A path block or a cache header here
# made the development surface answer differently from production for no
# reason a reviewer could see (2026-09-07: a 404 on the interface catalog).
# The `dev_gate` imports are the optional sign-in in front of all three sites
# (modules/nixos/myparcelle-dev-gate.nix); switched off, they change nothing.
#
# Pull-request previews (myParcelle's deploy/README.md § Pull-request
# previews) are `pr-<n>.preview.myparcelle.tyrode.dev`, forwarded whole to the
# loopback router myParcelle's `scripts/preview/` tooling generates on 4300 as
# previews come and go, under one wildcard certificate. The extra `preview.`
# label keeps the wildcard off `auth.myparcelle.tyrode.dev`: Caddy 2.10+ skips issuing a managed name a
# wildcard site covers, which would leave development sign-in without a
# certificate. DNS: one `*.preview.myparcelle.tyrode.dev` A record.
{ lib, ... }:
let
  # The account that manages the zone's records from this machine
  # (modules/nixos/cloudflare-dns.nix).
  dnsToken = "/run/secrets/vars/cloudflare-dns/api-token";
in
{
  # One certificate for every preview, so that neither the public certificate
  # logs nor the TLS connection tell which previews exist.
  security.acme = {
    acceptTerms = true;
    certs."preview.myparcelle.tyrode.dev" = {
      domain = "*.preview.myparcelle.tyrode.dev";
      email = null;
      dnsProvider = "cloudflare";
      credentialFiles.CLOUDFLARE_DNS_API_TOKEN_FILE = dnsToken;
    };
  };
  systemd.services."acme-order-renew-preview.myparcelle.tyrode.dev" = {
    after = [ "sops-install-secrets.service" ];
    unitConfig.ConditionFileNotEmpty = dnsToken;
    # Cloudflare accepts this token from the machine's IPv4 address only.
    serviceConfig.RestrictAddressFamilies = lib.mkForce [
      "AF_INET"
      "AF_UNIX"
      "AF_NETLINK"
    ];
  };

  services.caddy.virtualHosts = {
    "myparcelle.tyrode.dev".extraConfig = ''
      import dev_gate_traces
      # The CI webhook: exactly this method and path, a 1 MB body at most, case-sensitive on the raw request URI, to the loopback receiver
      # (myParcelle scripts/ci/status-hook.ts, the operator's user unit myparcelle-ci-hook). The receiver
      # authenticates every delivery by GitHub's HMAC signature; nothing else of the host reaches it.
      @ciHook {
        expression `{http.request.method} == "POST" && {http.request.orig_uri} == "/_hooks/github"`
      }
      handle @ciHook {
        request_body {
          max_size 1MB
        }
        reverse_proxy 127.0.0.1:4310 {
          import dev_gate_hook_refused
        }
      }
      import dev_gate_door
      # The mailbox that keeps every mail dev sends (myParcelle's
      # deploy/dev-surface.md § A made-up person). Those mails hold sign-in links:
      # the gate first, then the application, which asks for an administrator.
      @mailbox path /admin/courrier /admin/courrier/*
      handle @mailbox {
        route {
          import dev_gate
          forward_auth 127.0.0.1:4173 {
            uri /api/v1/auth/guard
            # Always this address, never the one asked for: Caddy matches the
            # decoded path, the application reads the raw one, and for
            # /%61dmin/courrier/ it would accept any user.
            header_up X-Forwarded-Uri /admin/courrier/
            # A person's session only, no agent's token.
            header_up -Authorization
            # The question is never itself a WebSocket.
            header_up -Connection
            header_up -Upgrade
          }
          header >Cache-Control no-store
          reverse_proxy 127.0.0.1:8026 {
            header_up -Cookie
            header_up -Authorization
          }
        }
      }
      handle {
        import dev_gate
        encode zstd gzip
        reverse_proxy 127.0.0.1:4173
      }
    '';
    "auth.myparcelle.tyrode.dev".extraConfig = ''
      import dev_gate_traces
      import dev_gate_previews
      handle @previewServer {
        reverse_proxy 127.0.0.1:8082
      }
      handle {
        import dev_gate
        @public path /realms/myparcelle/* /resources/* /robots.txt
        handle @public {
          reverse_proxy 127.0.0.1:8082
        }
        respond 404
      }
    '';
    "*.preview.myparcelle.tyrode.dev" = {
      useACMEHost = "preview.myparcelle.tyrode.dev";
      extraConfig = ''
        import dev_gate_traces
        import dev_gate
        encode zstd gzip
        reverse_proxy 127.0.0.1:4300
      '';
    };
  };
}
