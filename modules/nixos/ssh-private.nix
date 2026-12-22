# SSH on the private network only, for a host whose registry entry sets
# `privateSsh` (fleet/hosts.nix). Without that line this module declares
# nothing.
#
# Declared, it is still OPEN: an apply never closes SSH. Closing is a trial that
# reopens by itself after ten minutes unless it is confirmed, and confirming
# needs a login of the operator over the private network since the trial began.
#   sudo systemctl start ssh-private-try    close; reopens in ten minutes
#   sudo systemctl start ssh-private-keep   confirm, from that new login
#   sudo systemctl start ssh-private-open   open again, at once
#   journalctl -u 'ssh-private*' -o cat     what they saw
#
# Closed, port 22 answers the fleet overlay, this machine itself, and the CI
# hosts, which are not on the overlay and reach this host's registrar and its
# greeting (docs/ci-hosts.md, modules/nixos/operator-alerts.nix) from their own
# addresses. Connections already established stay up.
#
# The rules are a table of their own in front of the firewall, whichever backend
# that uses. They only ever take away: removing the table is the way back, and a
# generation from before `privateSsh` has no table.
{
  config,
  host,
  lib,
  pkgs,
  ...
}:
let
  enabled = host.privateSsh or false;
  overlay = "fleet";
  own = builtins.head (
    lib.splitString "/" (builtins.head config.networking.wireguard.interfaces.${overlay}.ips)
  );
  ciAddresses = map (name: import (../../fleet/machines + "/${name}/address.nix")) (
    import ../../fleet/ci-hosts.nix
  );
  addresses = family: lib.concatMapStringsSep ", " (address: address.${family}) ciAddresses;

  table = "inet ssh_private";
  # The confirmed state survives a reboot; a trial does not.
  keep = "/var/lib/ssh-private/keep";
  trial = "/run/ssh-private.trial";
  minutes = 10;

  rules = pkgs.writeText "ssh-private.nft" ''
    table ${table}
    delete table ${table}
    table ${table} {
      chain input {
        type filter hook input priority -150; policy accept;
        tcp dport 22 jump ssh
      }
      chain ssh {
        ct state established,related accept
        iifname { "lo", "${overlay}" } accept
        ip saddr { ${addresses "ipv4"} } accept
        ip6 saddr { ${addresses "ipv6"} } accept
        counter drop
      }
    }
  '';

  command =
    name: text:
    lib.getExe (
      pkgs.writeShellApplication {
        inherit name;
        runtimeInputs = [
          pkgs.coreutils
          pkgs.gawk
          pkgs.nftables
          pkgs.systemd
          pkgs.util-linux
        ];
        text = ''
          # One at a time: the timer may fire while a trial is being confirmed.
          exec 9>/run/ssh-private.lock
          flock 9
          ${text}
        '';
      }
    );
  refuse = ''refuse() { echo "STOP: $1"; exit 1; }'';
  # The table goes first, so nothing systemd says can keep SSH closed.
  reopen = ''
    rm -f ${keep} ${trial}
    nft destroy table ${table}
    systemctl stop ssh-private.service
  '';

  try = command "ssh-private-try" ''
    ${refuse}
    [[ ! -e ${keep} ]] || refuse "SSH is already private for good."
    failed() {
      ${reopen}
      echo "The trial did not start. SSH is open as before."
    }
    trap failed ERR
    # The way back is armed before anything closes.
    systemctl restart ssh-private-reopen.timer
    systemctl is-active --quiet ssh-private-reopen.timer
    touch ${trial}
    systemctl restart ssh-private.service
    nft list table ${table} >/dev/null
    echo "SSH is private for ${toString minutes} minutes, then open again."
    echo "To keep it: log in over the private network now, then  sudo systemctl start ssh-private-keep"
  '';

  confirm = command "ssh-private-keep" ''
    ${refuse}
    [[ ! -e ${keep} ]] || { echo "SSH is already private for good."; exit 0; }
    if [[ ! -e ${trial} ]] || ! nft list table ${table} >/dev/null 2>&1; then
      refuse "no trial is running: sudo systemctl start ssh-private-try"
    fi
    # Only sshd's root process writes these lines as root. A login from this
    # machine to itself proves nothing.
    journalctl --sync
    journalctl _UID=0 -t sshd-session --since "@$(stat -c %Y ${trial})" -o cat --no-pager |
      awk -v user=${lib.escapeShellArg host.username} -v own=${own} -v net=${lib.removeSuffix ":1" own}: '
        $1 == "Accepted" && $4 == user && index($6, net) == 1 && $6 != own { seen = 1 }
        END { exit !seen }
      ' || refuse "no login of ${host.username} over the private network since the trial began. It still reopens by itself."
    touch ${keep}
    rm -f ${trial}
    systemctl stop ssh-private-reopen.timer
    echo "SSH is private for good. To open it: sudo systemctl start ssh-private-open"
  '';

  open = command "ssh-private-open" ''
    ${reopen}
    systemctl stop ssh-private-reopen.timer
    echo "SSH is open."
  '';

  lapse = command "ssh-private-reopen" ''
    [[ ! -e ${keep} ]] || exit 0
    ${reopen}
    echo "The trial was not confirmed. SSH is open again."
  '';

  action = description: script: {
    inherit description;
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = script;
    };
  };
in
{
  config = lib.mkIf enabled {
    assertions = [
      {
        assertion =
          config.networking.wireguard.interfaces ? ${overlay}
          && lib.hasSuffix "::1" own
          && ciAddresses != [ ];
        message = "privateSsh needs this host to be the controller of the ${overlay} overlay.";
      }
      {
        assertion = !(config.networking.nftables.enable && config.networking.nftables.flushRuleset);
        message = "privateSsh keeps its own nftables table; a firewall that flushes every table would drop it.";
      }
    ];

    systemd.tmpfiles.rules = [ "d ${builtins.dirOf keep} 0755 root root -" ];

    systemd.services = {
      ssh-private = {
        description = "Answer SSH on the private network only";
        wantedBy = [ "multi-user.target" ];
        before = [ "sshd.service" ];
        unitConfig.ConditionPathExists = [
          "|${keep}"
          "|${trial}"
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${lib.getExe pkgs.nftables} --file ${rules}";
          ExecStop = "${lib.getExe pkgs.nftables} destroy table ${table}";
        };
      };
      ssh-private-try = action "Try SSH on the private network only" try;
      ssh-private-keep = action "Keep SSH on the private network only" confirm;
      ssh-private-open = action "Open SSH again" open;
      ssh-private-reopen = action "Open SSH again after an unconfirmed trial" lapse;
    };
    systemd.timers.ssh-private-reopen = {
      description = "End an unconfirmed trial of private SSH";
      timerConfig = {
        OnActiveSec = "${toString minutes}min";
        AccuracySec = "1s";
      };
    };
  };
}
