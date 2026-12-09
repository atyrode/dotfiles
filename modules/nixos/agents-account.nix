# PROTOTYPE, for the operator's 10-minute test only: omp's agents run as their
# own account, `agents`, while the operator's day-to-day stays as it is.
#
# What changes underneath, and only that:
#   - `omp`, typed in any of the operator's shells (Tern panes included), is a
#     launcher that starts the same omp in the same terminal as `agents`
#     (`sudo -u agents`, which the operator's sudo already allows; sudo resets
#     the environment, so his SSH agent and credentials stay behind). Started
#     in ~/<workspace>/... it opens the agents' own clone at the same place,
#     /home/agents/<workspace>/...; elsewhere, /home/agents. Panes Tern
#     restores with an absolute omp path, and every omp already running, stay
#     the operator's.
#   - `agents` is a normal account without sudo, outside wheel and Nix's
#     trusted users, with no operator credential and no access to /home/alex.
#     Its home is readable by the operator through the `agents` group.
#   - It works in clones of its own, under its own identity: its own SSH key
#     (/home/agents/.ssh/id_ed25519, created on first start), meant to be
#     added as a write deploy key on the repositories, never to the operator's
#     account; commits under "omp agents (dev-01)", unsigned.
#   - It is set up unprivileged, by a unit running as `agents` from declared
#     inputs only (the omp settings seed, AGENTS.md, extensions and skills
#     from the store). The one credential, the fleet's OMP auth broker token,
#     reaches it through systemd's LoadCredential.
#   - The agents' GitHub App broker answers `agents` as well as the operator.
#
# Nothing here touches the operator's login, sudo, SSH, home or running
# sessions. Rollback: `sudo agents-prototype-rollback`, then apply main.
{
  config,
  host,
  lib,
  pkgs,
  ...
}:
let
  operator = host.username;
  operatorHome = host.homeDirectory;
  account = "agents";
  uid = 1002;
  home = "/home/${account}";
  hm = config.home-manager.users.${operator};
  hmFiles = hm.home-files;
  ompPackage = hm.atyrode.agentTools.ompPackage;
  # The clones it works in, by the name of the operator's checkout they stand for.
  clones = {
    myParcelle = "git@github.com:tyrode-dev/myParcelle.git";
    nix-dotfiles = "git@github.com:atyrode/dotfiles.git";
  };
  # GitHub's published SSH host key: no trust on first use.
  knownHosts = pkgs.writeText "agents-known-hosts" ''
    github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
  '';
  ssh = "${lib.getExe pkgs.openssh} -i ${home}/.ssh/id_ed25519 -o IdentitiesOnly=yes -o UserKnownHostsFile=${knownHosts} -o StrictHostKeyChecking=yes";
  # A minimal configuration of its own: nothing of the operator's is included.
  gitConfig = pkgs.writeText "agents-gitconfig" ''
    [user]
    	name = omp agents (dev-01)
    	email = agents@dev-01.invalid
    [core]
    	sshCommand = ${ssh}
    [commit]
    	gpgsign = false
    [init]
    	defaultBranch = main
    [push]
    	autoSetupRemote = true
    [url "git@github.com:"]
    	pushInsteadOf = https://github.com/
  '';
  # The operator's tools (git, nix, bun, ...), the same build he uses: his profile is world-readable.
  path = "/etc/profiles/per-user/${operator}/bin:/run/current-system/sw/bin:/run/wrappers/bin";

  agentsOmp = pkgs.writeShellScript "omp-agents" ''
    # $1: the directory to start in (chosen by the launcher, within ${home}).
    cd -- "$1" || cd ${home}
    shift
    export PATH=${path}
    export ATYRODE_HOST=${lib.escapeShellArg (hm.home.sessionVariables.ATYRODE_HOST or "")}
    export ATYRODE_CAPABILITIES=${lib.escapeShellArg (hm.home.sessionVariables.ATYRODE_CAPABILITIES or "")}
    exec ${lib.getExe ompPackage} "$@"
  '';

  # Higher priority than Home Manager's omp in the operator's profile.
  launcher = lib.hiPrio (
    pkgs.writeShellScriptBin "omp" ''
      # omp runs as `${account}` (prototype; dotfiles modules/nixos/agents-account.nix).
      dir=${home}
      case $PWD/ in
        ${operatorHome}/*/*)
          rest=''${PWD#${operatorHome}/}
          [[ -d ${home}/$rest ]] && dir=${home}/$rest
          ;;
      esac
      exec /run/wrappers/bin/sudo -n -H -u ${account} \
        --preserve-env=TERM,COLORTERM,LANG,LC_ALL,TZ,TERM_PROGRAM,TERM_PROGRAM_VERSION \
        -- ${agentsOmp} "$dir" "$@"
    ''
  );

  # As `agents`, from declared inputs; the token from $CREDENTIALS_DIRECTORY.
  seed = pkgs.writeShellScript "agents-prototype-seed" ''
    set -euo pipefail
    umask 022
    install -d -m 0700 ${home}/.omp ${home}/.omp/agent ${home}/.ssh
    install -d -m 0755 ${home}/.config ${home}/.config/git ${home}/.agents
    rm -f ${home}/.omp/auth-broker.token
    install -m 0400 "$CREDENTIALS_DIRECTORY/omp-auth-broker-token" ${home}/.omp/auth-broker.token
    ${pkgs.omp-settings}/libexec/atyrode/omp-settings apply </dev/null
    ln -sfn ${hmFiles}/.omp/agent/AGENTS.md ${home}/.omp/agent/AGENTS.md
    ln -sfn ${hmFiles}/.omp/agent/secrets.yml ${home}/.omp/agent/secrets.yml
    ln -sfn ${hmFiles}/.omp/agent/extensions ${home}/.omp/agent/extensions
    ln -sfn ${hmFiles}/.agents/skills ${home}/.agents/skills
    ln -sfn ${gitConfig} ${home}/.config/git/config
    [[ -e ${home}/.ssh/id_ed25519 ]] || ${lib.getExe' pkgs.openssh "ssh-keygen"} -q -t ed25519 -N "" -C "agents@dev-01" -f ${home}/.ssh/id_ed25519
    # Clones once its key is a deploy key on the repository; until then it says so and goes on.
    ${lib.concatStrings (
      lib.mapAttrsToList (name: url: ''
        if [[ ! -d ${home}/${name}/.git ]]; then
          GIT_SSH_COMMAND=${lib.escapeShellArg ssh} ${lib.getExe pkgs.git} clone -q ${url} ${home}/${name} ||
            echo "agents: cannot clone ${url} yet: add ${home}/.ssh/id_ed25519.pub as a write deploy key there" >&2
        fi
      '') clones
    )}
  '';

  rollback = pkgs.writeShellScriptBin "agents-prototype-rollback" ''
    # Stops everything running as `${account}`, before applying main again (root).
    set -u
    loginctl disable-linger ${account} 2>/dev/null || true
    loginctl terminate-user ${account} 2>/dev/null || true
    systemctl stop agents-prototype-seed.service 2>/dev/null || true
    pkill -KILL -u ${account} 2>/dev/null || true
    echo "agents-prototype-rollback: nothing runs as ${account}. Apply main, then: userdel ${account} (if still there) and rm -rf ${home}."
  '';
in
{
  users.groups.${account}.gid = uid;
  users.users.${account} = {
    isNormalUser = true;
    inherit uid home;
    group = account;
    homeMode = "750";
    createHome = true;
    # ovnfs checkouts of its own; no wheel, no docker group.
    extraGroups = [ "ovnfs" ];
    linger = true;
  };
  # The operator reads the agents' clones and checkouts.
  users.users.${operator}.extraGroups = [ account ];

  assertions = [
    {
      assertion =
        !(builtins.elem "wheel" config.users.users.${account}.extraGroups)
        && !(builtins.elem account config.nix.settings.trusted-users);
      message = "${account} must not be in wheel or a Nix trusted user";
    }
  ];

  home-manager.users.${operator}.home.packages = [ launcher ];
  environment.systemPackages = [ rollback ];

  # The agents' GitHub App broker: the operator and `agents` (group), nobody else.
  systemd.sockets = lib.mkIf (config.atyrode.githubAgentBroker.clientId != null) (
    lib.genAttrs
      (map (owner: "github-agent-broker-${lib.toLower owner}") (
        lib.attrNames config.atyrode.githubAgentBroker.repositories
      ))
      (_: {
        socketConfig = {
          SocketGroup = account;
          SocketMode = lib.mkForce "0660";
        };
      })
  );

  systemd.services.agents-prototype-seed = {
    description = "The agents account's starting state (prototype)";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    restartTriggers = [ seed ];
    environment.HOME = home;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = account;
      Group = account;
      LoadCredential = [ "omp-auth-broker-token:/run/secrets/vars/omp-auth-broker/token" ];
      ExecStart = seed;
      # Clones can take a while; the activation does not wait on them.
      TimeoutStartSec = "15min";
    };
  };
}
