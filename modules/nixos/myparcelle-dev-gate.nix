# One sign-in in front of everything myParcelle serves for development: dev,
# its sign-in site, the interface catalog and every pull-request preview.
#
# Caddy asks oauth2-proxy (`dev-gate.service`, loopback) before it forwards a
# request. People sign in with Google and are admitted by name. The gate has no
# link with myParcelle's production, and the application learns nothing from it:
# no name, address or token is copied to the request, and the gate's own cookies
# are removed before forwarding.
#
# Installed, it is OFF. One root-owned file, `/var/lib/dev-gate/on`, switches it:
# Caddy looks at it on every request, so neither switching nor a Caddy restart
# needs a rebuild, and the state survives both.
#   sudo systemctl start dev-gate-on    checks, switches, tests itself, and goes
#                                       back to off if an essential line fails
#   sudo systemctl start dev-gate-off   off, at once
#   journalctl -u dev-gate-on -o cat    what it saw
#
# The settings (Google client, people, keys) are private files the operator
# writes with `bash /etc/dev-gate/setup`; nothing in this repository holds them.
{
  host,
  lib,
  machineDirectory,
  pkgs,
  ...
}:
let
  address = import (machineDirectory + "/address.nix");
  inherit (address) ipv4 previewIPv4;
  dev = "myparcelle.tyrode.dev";
  auth = "auth.${dev}";
  state = "/var/lib/dev-gate";
  starting = "/run/dev-gate.starting";
  # One empty file per capture taken from CI, named by 43 random characters. The
  # operator's account makes them (myParcelle's `review:remote`), the browser in
  # CI shows the name as a cookie, and the file is gone within two hours (a run may
  # queue for over one). A pass opens the gate only: dev's own sign-in still applies.
  passes = "/run/dev-gate-passes";
  # Below 1024, so no other account can take the port while the gate restarts.
  port = 978;
  listen = "127.0.0.1:${toString port}";
  cookie = "__Secure-dev_gate";
  refusal = "Sign in to development first.";

  # The host's own addresses only. A process here already reaches the loopback
  # upstreams without Caddy, so this admits nobody new. NEVER add the preview
  # network (previewIPv4.guest): it runs code nobody has reviewed.
  own = [
    ipv4
    "127.0.0.1"
    "::1"
  ]
  ++ lib.optional (address ? ipv6) address.ipv6;

  switchedOn = ''
    file {
      root ${state}
      try_files /on
    }
  '';

  pages = pkgs.runCommand "dev-gate-pages" { } ''
    install -Dm444 ${./myparcelle-dev-gate-refused.html} "$out/error.html"
  '';

  curl = "${lib.getExe pkgs.curl} -q --noproxy '*' -s -m 20";
  common = ''
    set -euo pipefail
    # A visitor from elsewhere: the preview network is the one source on this
    # machine that Caddy does not see as the machine itself.
    stranger() { ip netns exec myparcelle-preview ${curl} --resolve '*:443:${ipv4}' "$@"; }
    itself() { ${curl} --resolve '*:443:${ipv4}' "$@"; }
    code() { "$@" -o /dev/null -w '%{http_code}' || true; }
  '';

  on = pkgs.writeShellApplication {
    name = "dev-gate-on";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.iproute2
      pkgs.jq
      pkgs.systemd
    ];
    text = ''
      ${common}
      pass="" changed=""
      finish() {
        local result=$?
        trap - EXIT
        rm -f ${starting}
        [[ -z $pass ]] || rm -f "${passes}/$pass"
        if [[ $result != 0 && -n $changed ]]; then
          rm -f ${state}/on
          systemctl stop dev-gate.service || true
          echo "The gate is OFF. Development answers as before."
        elif [[ $result != 0 && -e ${state}/on ]]; then
          echo "Nothing was changed: the gate is still ON."
        elif [[ $result != 0 ]]; then
          echo "Nothing was changed: the gate is still OFF."
        fi
        exit "$result"
      }
      trap finish EXIT
      trap 'exit 1' HUP INT TERM
      refuse() { echo "STOP: $1"; exit 1; }

      page='Accept: text/html'

      # 1. Before anything changes.
      for name in client.env people; do
        [[ -s ${state}/$name ]] || refuse "$name is missing: run  bash /etc/dev-gate/setup"
      done
      grep -q '@' ${state}/people || refuse "nobody is allowed in yet: run  bash /etc/dev-gate/setup"
      ip netns exec myparcelle-preview true || refuse "the preview network is missing, so a stranger cannot be tried (myparcelle-preview-fence.service)"
      [[ $(code itself https://${dev}/api/v1/health) == 200 ]] || refuse "dev itself does not answer, so nothing could be checked"
      client_id="" client_pass=""
      while IFS='=' read -r name value; do
        case $name in
          OAUTH2_PROXY_CLIENT_ID) client_id=$value ;;
          OAUTH2_PROXY_CLIENT_SECRET) client_pass=$value ;;
        esac
      done <${state}/client.env
      # A made-up code: Google answers invalid_grant when the client, the secret
      # and the return address belong together. By standard input, never argv.
      verdict=$(printf 'data-urlencode = "client_id=%s"\ndata-urlencode = "client_secret=%s"\ndata-urlencode = "redirect_uri=https://${dev}/oauth2/callback"\ndata = "grant_type=authorization_code&code=made-up"\n' "$client_id" "$client_pass" |
        ${curl} -K - https://oauth2.googleapis.com/token | jq -r '.error // empty') || verdict=
      [[ $verdict == invalid_grant ]] || refuse "Google does not accept the client, its secret or its return address (''${verdict:-no answer})"

      # 2. The gate itself, while nobody passes through it yet.
      changed=1
      touch ${starting}
      systemctl restart dev-gate.service
      for _ in {1..40}; do
        [[ $(code ${curl} http://${listen}/ping) != 200 ]] || break
        sleep 0.25
      done
      [[ $(code ${curl} http://${listen}/ping) == 200 ]] || refuse "the gate does not answer: journalctl -u dev-gate"

      # 3. Switch, then look at every line from outside.
      touch ${state}/on
      bad=0
      line() { # NAME WANTED GOT
        if [[ $3 == "$2" ]]; then echo "ok    $1"; else echo "FAIL  $1: wanted $2, got $3"; bad=$((bad + 1)); fi
      }
      gated() { # NAME CURL-ARGUMENTS: the request must be stopped by the gate
        local name=$1 got
        shift
        got=$(stranger -H "$page" -o /dev/null -w '%{http_code} %{redirect_url}' "$@") || true
        [[ $got != "302 https://${dev}/oauth2/start?rd="* ]] || got=stopped
        line "$name" stopped "$got"
      }
      reached() { # NAME CURL-ARGUMENTS: anything but the gate's own answer or an error of Caddy
        local name=$1 got body
        shift
        got=$(stranger -w '\n%{http_code}' "$@") || true
        body=''${got%$'\n'*} got=''${got##*$'\n'}
        if [[ $body == "${refusal}" || $got == 302 || $got == 5?? || $got == 000 ]]; then got="stopped ($got)"; else got=reached; fi
        line "$name" reached "$got"
      }
      gated "stranger, dev home page" https://${dev}/
      gated "stranger, interface catalog" https://${dev}/storybook/
      gated "stranger, sign-in site" https://${auth}/realms/myparcelle/account/
      line "stranger, data request" 401 "$(code stranger https://${dev}/api/v1/health)"
      line "stranger, invented pass" 401 "$(code stranger -b '${cookie}_pass=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' https://${dev}/api/v1/health)"
      google=$(stranger -o /dev/null -w '%{redirect_url}' 'https://${dev}/oauth2/start?rd=https%3A%2F%2F${dev}%2F') || true
      case $google in
        https://accounts.google.com/*"client_id=$client_id"*) line "the gate sends people to Google" yes yes ;;
        *) line "the gate sends people to Google" yes no ;;
      esac
      case $(printf 'url = "%s"\n' "$google" | ${curl} -o /dev/null -w '%{http_code} %{redirect_url}' -K - || true) in
        *"/signin/oauth/error"* | 4* | 5* | 000*) line "Google knows the client and return address" yes no ;;
        *) line "Google knows the client and return address" yes yes ;;
      esac
      line "this machine, dev" 200 "$(code itself https://${dev}/)"
      line "this machine, dev's sign-in site" 200 "$(code itself https://${auth}/realms/myparcelle/.well-known/openid-configuration)"
      line "previews, sign-in description" 200 "$(code stranger https://${auth}/realms/myparcelle/.well-known/openid-configuration)"
      line "previews, sign-in keys" 200 "$(code stranger https://${auth}/realms/myparcelle/protocol/openid-connect/certs)"
      reached "previews, sign-in tokens" -d grant_type=none https://${auth}/realms/myparcelle/protocol/openid-connect/token
      pass=$(head -c 32 /dev/urandom | base64 -w0 | tr '+/' '-_' | tr -d '=')
      touch "${passes}/$pass"
      line "captures from CI, with a pass" 200 "$(code stranger -b "${cookie}_pass=$pass" https://${dev}/api/v1/health)"
      rm -f "${passes}/$pass"
      line "captures from CI, pass withdrawn" 401 "$(code stranger -b "${cookie}_pass=$pass" https://${dev}/api/v1/health)"
      reached "GitHub webhook" -d '{}' https://${dev}/_hooks/github
      asked=$(code ${curl} 'http://127.0.0.1:7899/__preview/ask?domain=pr-0.preview.${dev}')
      case $asked in 302 | 401 | 000) ;; *) asked=answers ;; esac
      line "certificates of previews, permission" answers "$asked"
      router=/home/myparcelle-dev/myparcelle-previews/router/Caddyfile
      preview=$(grep -oE 'pr-[1-9][0-9]*\.preview\.myparcelle\.tyrode\.dev' "$router" 2>/dev/null | sort -u | head -n 1) || true
      if [[ -n $preview ]]; then
        gated "stranger, $preview" "https://$preview/"
        line "this machine, $preview" 200 "$(code itself "https://$preview/api/v1/health")"
      else
        echo "--    no preview is being served, so none was tried"
      fi
      [[ $bad == 0 ]] || refuse "$bad essential line(s) failed"
      echo "The gate is ON for $(grep -c '@' ${state}/people) people."
    '';
  };

  off = pkgs.writeShellApplication {
    name = "dev-gate-off";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.iproute2
      pkgs.systemd
    ];
    text = ''
      rm -f ${state}/on
      ${common}
      systemctl stop dev-gate.service || true
      echo "The gate is OFF. A stranger opening dev now gets $(code stranger https://${dev}/)."
    '';
  };
in
{
  users.users.dev-gate = {
    isSystemUser = true;
    group = "dev-gate";
  };
  users.groups.dev-gate = { };

  # Traversable: Caddy looks at `on`.
  # Passes can be looked up by name but not listed, except by their maker.
  systemd.tmpfiles.rules = [
    "d ${state} 0711 root root -"
    "d ${passes} 0710 ${host.username} caddy -"
  ];
  environment.etc."dev-gate/setup".source = pkgs.replaceVars ./myparcelle-dev-gate-setup.bash {
    inherit ipv4;
  };

  services.caddy.extraConfig = ''
    # Stops whoever has not signed in; used by every development site
    # (modules/nixos/myparcelle-dev-gate.nix).
    (dev_gate) {
      @devGated {
        ${switchedOn}
        not remote_ip ${lib.concatStringsSep " " own}
        not {
          vars_regexp {http.request.cookie.${cookie}_pass} ^[A-Za-z0-9_-]{43}$
          file {
            root ${passes}
            try_files /{http.request.cookie.${cookie}_pass}
          }
        }
      }
      forward_auth @devGated ${listen} {
        uri /oauth2/auth
        @signedOut status 401
        handle_response @signedOut {
          header Cache-Control no-store
          @page {
            method GET HEAD
            header Accept *text/html*
          }
          redir @page https://${dev}/oauth2/start?rd=https%3A%2F%2F{host}{http.request.uri_escaped} 302
          respond "${refusal}" 401
        }
      }
      # The gate's session and a capture's pass end here, on or off.
      request_header Cookie "(?i)(^|;\s*)${cookie}[^=;]*=[^;]*" ""
      request_header Cookie "^;\s*" ""
    }
    # The gate's own pages, on one site: Google knows a single return address.
    (dev_gate_door) {
      @devGateDoor {
        ${switchedOn}
        path /oauth2/*
      }
      handle @devGateDoor {
        reverse_proxy ${listen}
      }
    }
    # What a preview's server asks dev's Keycloak. Reach, not trust: Keycloak
    # still authenticates each call.
    (dev_gate_previews) {
      @previewServer {
        remote_ip ${previewIPv4.guest}
        path /realms/myparcelle/.well-known/openid-configuration /realms/myparcelle/protocol/openid-connect/token /realms/myparcelle/protocol/openid-connect/certs /realms/myparcelle/protocol/openid-connect/userinfo
      }
    }
  '';

  systemd.timers.dev-gate-passes = {
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = "*:0/5";
  };
  systemd.services = {
    dev-gate = {
      description = "Sign-in in front of myParcelle development";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];
      unitConfig.ConditionPathExists = [
        "|${state}/on"
        "|${starting}"
      ];
      serviceConfig = {
        User = "dev-gate";
        Group = "dev-gate";
        # The setup command may have run before this account existed.
        ExecStartPre = "+${pkgs.coreutils}/bin/chown root:dev-gate ${state}/people";
        EnvironmentFile = "${state}/client.env";
        ExecStart = lib.escapeShellArgs [
          (lib.getExe pkgs.oauth2-proxy)
          "--provider=google"
          "--scope=openid email"
          # Lets someone with several Google accounts pick the admitted one.
          "--prompt=select_account"
          "--code-challenge-method=S256"
          "--http-address=${listen}"
          "--reverse-proxy=true"
          "--trusted-proxy-ip=127.0.0.1"
          "--redirect-url=https://${dev}/oauth2/callback"
          "--whitelist-domain=${dev}"
          "--whitelist-domain=.${dev}"
          # Watched: a removed person is refused at the next request.
          "--authenticated-emails-file=${state}/people"
          "--cookie-name=${cookie}"
          "--cookie-domain=.${dev}"
          "--cookie-secure=true"
          "--cookie-httponly=true"
          "--cookie-samesite=lax"
          "--cookie-expire=168h"
          "--cookie-csrf-per-request=true"
          # No Google token is kept, not even in the encrypted cookie.
          "--session-cookie-minimal=true"
          "--upstream=static://202"
          "--skip-provider-button=true"
          "--request-logging=false"
          # What a refused person reads: whom to ask.
          "--custom-templates-dir=${pages}"
        ];
        Restart = "always";
        RestartSec = 2;
        AmbientCapabilities = "CAP_NET_BIND_SERVICE";
        CapabilityBoundingSet = "CAP_NET_BIND_SERVICE";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        MemoryMax = "256M";
      };
    };
    dev-gate-passes = {
      description = "Withdraw the lapsed passes of CI captures";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.findutils}/bin/find ${passes} -type f -mmin +115 -delete";
      };
    };
    dev-gate-on = {
      description = "Switch on the sign-in in front of myParcelle development";
      # Its network plays the stranger.
      wants = [ "myparcelle-preview-fence.service" ];
      after = [ "myparcelle-preview-fence.service" ];
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe on;
        TimeoutStartSec = 300;
      };
    };
    dev-gate-off = {
      description = "Switch off the sign-in in front of myParcelle development";
      restartIfChanged = false;
      conflicts = [ "dev-gate-on.service" ];
      after = [ "dev-gate-on.service" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe off;
      };
    };
  };
}
