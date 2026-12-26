{
  config,
  host,
  hostId,
  homeModules,
  lib,
  machineDirectory,
  pkgs,
  ...
}:

let
  inherit (host) homeDirectory username;

  # Where the machine answers, read from its own directory under `fleet/`
  # because that is the only place in this public repository a machine states
  # its address; `fleet/machines/<host>/address.nix` says why.
  machineAddress = import (machineDirectory + "/address.nix");

  # Which public keys may open a session on this machine. The registry under
  # `modules/home/ssh/` is the fleet's reviewed key material, so a key reaches
  # a machine only through a reviewed commit. sshd here reads none of the
  # operator's home directory, so registration is access: every registered key
  # is declared below or cannot connect at all.
  registryFields =
    line:
    lib.filter (field: builtins.isString field && field != "") (builtins.split "[[:space:]]+" line);
  registryLines =
    file:
    lib.filter (line: line != "" && !lib.hasPrefix "#" line) (
      lib.splitString "\n" (builtins.readFile file)
    );
  reviewedKeys = map (fields: {
    inherit fields;
    name = builtins.elemAt fields 0;
    keytype = builtins.elemAt fields 1;
    key = builtins.elemAt fields 2;
  }) (map registryFields (registryLines ../home/ssh/fleet-keys));
  reviewedPublicKeys = map (entry: "${entry.keytype} ${entry.key} ${entry.name}") reviewedKeys;

  # Which public keys may run ONE command on this machine and nothing else
  # (`modules/home/ssh/deploy-keys`): rendered with a forced command and every
  # forwarding refused, so the automation holding the private half -- a GitHub
  # workflow -- can trigger that script and cannot open a shell. Each row names
  # the account whose authorized-keys file holds it, so a deploy key opens the
  # least-privileged account that can run its command and never the operator's.
  # Rows naming another host are not rendered here.
  deployKeys = map (fields: {
    inherit fields;
    name = builtins.elemAt fields 0;
    hostId = builtins.elemAt fields 1;
    user = builtins.elemAt fields 2;
    keytype = builtins.elemAt fields 3;
    key = builtins.elemAt fields 4;
    command = builtins.elemAt fields 5;
  }) (map registryFields (registryLines ../home/ssh/deploy-keys));
  hostDeployKeys = lib.filter (entry: entry.hostId == hostId) deployKeys;
  deployUsers = lib.unique (map (entry: entry.user) hostDeployKeys);
  deployPublicKeys =
    user:
    map (
      entry:
      ''command="${entry.command}",no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty ${entry.keytype} ${entry.key} ${entry.name}''
    ) (lib.filter (entry: entry.user == user) hostDeployKeys);

  ternWorkspace = import ../../fleet/tern-workspace.nix;
  expectedPublicTCPPorts = [
    22
  ]
  ++ lib.optionals config.services.caddy.enable [
    80
    443
  ];
  expectedPublicUDPPorts = lib.sort builtins.lessThan (
    lib.unique (
      lib.mapAttrsToList (_name: interface: interface.listenPort) config.networking.wireguard.interfaces
      ++ lib.optional (
        config.systemd.services ? "wireguard-${ternWorkspace.interface}"
        && ternWorkspace.serverPublicKey != null
      ) ternWorkspace.port
    )
  );
in
{
  assertions = [
    {
      assertion = host.activation == "nixos";
      message = "${hostId} must be owned by the nixos activation backend";
    }
    {
      assertion = host.hostname != null;
      message = "${hostId} must declare the hostname it answers to";
    }
    {
      assertion = builtins.elem "containers" host.capabilities;
      message = "${hostId} runs a container engine, so its registry entry must select the containers capability";
    }
    {
      assertion =
        reviewedKeys != [ ]
        && lib.all (
          entry: builtins.length entry.fields == 3 && lib.hasPrefix "ssh-ed25519" entry.keytype
        ) reviewedKeys;
      message = "${hostId} requires modules/home/ssh/fleet-keys to hold reviewed Ed25519 keys in the NAME KEYTYPE KEY shape";
    }
    {
      assertion = lib.all (
        entry:
        builtins.length entry.fields == 6
        && lib.hasPrefix "ssh-ed25519" entry.keytype
        && lib.hasPrefix "/" entry.command
      ) deployKeys;
      message = "${hostId} requires modules/home/ssh/deploy-keys rows in the NAME HOST USER KEYTYPE KEY COMMAND shape, with an absolute command";
    }
    {
      # Never the operator's account: the point of the forced command is that
      # its holder reaches less than a session of the account that owns the
      # machine. The account itself is declared by the module that needs it
      # (NixOS refuses a user that is neither normal nor a system user).
      assertion = lib.all (user: user != username) deployUsers;
      message = "${hostId} deploy keys must name an account other than ${username}";
    }
    {
      assertion =
        config.services.openssh.authorizedKeysFiles == [
          "/etc/ssh/authorized_keys.d/%u"
        ];
      message = "${hostId} accepts only root-owned declarative SSH key files";
    }
    {
      assertion = !(builtins.elem 5353 config.networking.firewall.allowedUDPPorts);
      message = "${hostId} must never open mDNS (UDP 5353) on its public uplink";
    }
    {
      assertion =
        lib.sort builtins.lessThan config.networking.firewall.allowedTCPPorts == expectedPublicTCPPorts;
      message = "${hostId} must expose only the reviewed public TCP ports (${
        lib.concatMapStringsSep ", " toString expectedPublicTCPPorts
      })";
    }
    {
      assertion =
        lib.sort builtins.lessThan config.networking.firewall.allowedUDPPorts == expectedPublicUDPPorts;
      message = "${hostId} must expose only the reviewed public UDP WireGuard listener ports (${
        lib.concatMapStringsSep ", " toString expectedPublicUDPPorts
      })";
    }
  ];

  nixpkgs.hostPlatform = host.system;

  hardware.facter.reportPath = machineDirectory + "/facter.json";

  # How clan reaches the machine: its name, never its address. An address is
  # a fact that changes when the machine is rehosted, and clan's own default
  # for this option is the machine's fully qualified name for exactly that
  # reason -- with a name, moving the machine costs a DNS record and no
  # commit, and everything that addresses it keeps working. The account is
  # the operator's, not root: root has no password and no SSH login, and
  # activation escalates through sudo.
  # A host with `privateSsh` is reached by its name on the overlay instead.
  clan.core.networking.targetHost = "${username}@${
    if host.privateSsh or false then "${host.hostname}.fleet" else config.networking.fqdn
  }";

  networking = {
    hostName = host.hostname;
    inherit (machineAddress) domain;
    # The reviewed public-VPS exposure is TCP 22 (a machine serving the web
    # adds 80 + 443 in modules/nixos/public-web-edge.nix, docs/hosts.md lists
    # the vhosts). Also allow the UDP listeners of Clan's declared WireGuard
    # interfaces; modules/nixos/tern-workspace-network.nix adds its own listener
    # at normal priority. clan-core's recommended-defaults (including mDNS UDP
    # 5353) are disabled in modules/shared/clan-machine.nix, and the assertions
    # above guard the exact merged allowlists without mkForce.
    firewall = {
      enable = true;
      allowedTCPPorts = [ 22 ];
      allowedUDPPorts = lib.mapAttrsToList (
        _name: interface: interface.listenPort
      ) config.networking.wireguard.interfaces;
    };
  };

  # Keep Avahi's firewall rule off even if a module ever enables Avahi.
  services.avahi.openFirewall = false;

  services.openssh = {
    enable = true;
    openFirewall = false;
    authorizedKeysCommand = "none";
    authorizedKeysInHomedir = false;
    # The key is machine-specific and never enters Git or the Nix store: the
    # installer generates it in RAM and places the private half on the new
    # root before the first boot (docs/hosts.md § Installing a NixOS machine).
    hostKeys = [
      {
        path = "/etc/ssh/ssh_host_ed25519_key";
        type = "ed25519";
      }
    ];
    settings = {
      # The deploy-key accounts take only their forced command (no session key).
      AllowUsers = [ username ] ++ deployUsers;
      AuthenticationMethods = "publickey";
      HostbasedAuthentication = false;
      KbdInteractiveAuthentication = false;
      PasswordAuthentication = false;
      PermitEmptyPasswords = false;
      PermitRootLogin = "no";
      PubkeyAuthentication = true;
      TrustedUserCAKeys = "none";
    };
  };

  users = {
    mutableUsers = false;
    users = lib.mkMerge [
      {
        root.hashedPassword = "!";
        ${username} = {
          extraGroups = [ "wheel" ];
          hashedPassword = "!";
          home = homeDirectory;
          isNormalUser = true;
          openssh.authorizedKeys.keys = reviewedPublicKeys;
          shell = pkgs.zsh;
          linger = true;
        };
      }
      (lib.genAttrs deployUsers (user: {
        openssh.authorizedKeys.keys = deployPublicKeys user;
      }))
    ];
  };
  security.sudo.wheelNeedsPassword = false;
  programs.zsh.enable = true;

  # The host selects the `containers` capability. NixOS owns its operational
  # system boundary: a persistent rootless per-user engine, never rootful
  # Docker and never docker-group membership.
  virtualisation.docker.rootless = {
    enable = true;
    setSocketVariable = true;
  };

  # A file already at a path Home Manager now links -- a hand-placed
  # credential file, for one -- is moved
  # aside as <name>.backup instead of failing the activation, as on the other
  # classes. The apply that first places a var must not stop halfway because
  # the machine had the value before the fleet did.
  home-manager.backupFileExtension = "backup";
  home-manager.users.${username} = {
    imports = homeModules;
    home = {
      inherit homeDirectory username;
    };
  };

  # Nobody logs into these machines to run `atyrode clean`, so the store and the
  # boot menu are bounded here instead (ADR 0007, server amendment): nh's own
  # clean, weekly, always keeping the newest ten generations and anything from
  # the last two weeks, so a rollback window survives.
  programs.nh.clean = {
    enable = true;
    dates = "weekly";
    extraArgs = "--keep 10 --keep-since 14d";
  };
  boot.loader.grub.configurationLimit = 10;

  # A crashing browser or test runner otherwise fills the disk with core files
  # (4 GB in ten days); keep the most recent ones within a fixed budget.
  systemd.coredump.settings.Coredump.MaxUse = "1G";

  nix.settings = {
    # Hard-link identical files at write time; the store otherwise keeps every
    # copy of what packages share.
    auto-optimise-store = true;
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    # Clan copies the closure before sudo activation. This personal-development
    # administrator is already root-equivalent through passwordless sudo; make
    # that same declared authority explicit at the Nix daemon boundary. Forced
    # so the daemon trusts exactly the set the registry declares, rather than
    # that set plus whatever a module default contributed.
    trusted-users = lib.mkForce host.nixTrustedUsers;
  };
  system.stateVersion = "26.05";

  # A machine on a public uplink is never updated by a command that happened
  # to run: clan refuses to deploy it unless the operator names it.
  clan.core.deployment.requireExplicitUpdate = true;
}
