# PROTOTYPE, for the operator's 10-minute test only: omp's agents run as their
# own account, `agents`, while the operator's day-to-day stays as it is.
#
# What changes underneath, and only that:
#   - `omp`, typed in any of the operator's shells (Tern panes included), is a
#     launcher that starts the same omp, in the same directory and terminal,
#     as `agents` (`sudo -u agents`, which the operator's sudo already
#     allows). Panes Tern restores with an absolute omp path, and every omp
#     already running, stay the operator's.
#   - `agents` is a normal account without sudo, outside wheel and Nix's
#     trusted users, with no operator credential: no `gh` login, no Clever
#     login, no age key, not the operator's SSH or signing key, and no read of
#     /home/alex beyond the workspaces below.
#   - It works in the operator's own checkouts (~/myParcelle, ~/nix-dotfiles):
#     ACLs give it read/write there, and new files stay writable by both. It
#     can traverse /home/alex but not list it. Its own checkouts (ovnfs) are
#     under /home/agents, which the operator reads through the `agents` group.
#   - Its omp starts from a copy of the operator's omp settings and skills
#     (no credentials, no sessions) and the fleet's OMP auth broker token. git
#     uses the operator's configuration with the account's own SSH key
#     (/home/agents/.ssh/id_ed25519, created on first start, to be added to
#     the operator's GitHub account for authentication and signing).
#   - The agents' GitHub App broker answers `agents` as well as the operator.
#
# Nothing here touches the operator's login, sudo, SSH, home or running
# sessions. `agents-prototype-rollback` (root) removes the ACLs; applying main
# again removes the account, the launcher and the units.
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
  home = "/home/${account}";
  hm = config.home-manager.users.${operator};
  hmFiles = hm.home-files;
  # The operator's workspaces agents work in. Paths, not globs: nothing else
  # under /home/alex is granted.
  workspaces = map (name: "${operatorHome}/${name}") [
    "myParcelle"
    "nix-dotfiles"
  ];
  # Read-only: the myParcelle quota guard omp's agent shells run, which
  # Home Manager keeps under the operator's data home.
  readable = [ "${operatorHome}/.local/share/atyrode/gh-guard" ];
  ompPackage = hm.atyrode.agentTools.ompPackage;
  # The operator's tools (git, nix, bun, ...), the same build he uses: his profile is world-readable.
  path = "/etc/profiles/per-user/${operator}/bin:/run/current-system/sw/bin";
  acl = lib.getExe' pkgs.acl "setfacl";

  agentsOmp = pkgs.writeShellScript "omp-agents" ''
    export PATH=${path}:/run/wrappers/bin
    export ATYRODE_HOST=${lib.escapeShellArg (hm.home.sessionVariables.ATYRODE_HOST or "")}
    export ATYRODE_CAPABILITIES=${
      lib.escapeShellArg (hm.home.sessionVariables.ATYRODE_CAPABILITIES or "")
    }
    export GIT_CONFIG_GLOBAL=${home}/.config/git/config
    exec ${lib.getExe ompPackage} "$@"
  '';

  # Higher priority than Home Manager's omp in the operator's profile.
  launcher = lib.hiPrio (
    pkgs.writeShellScriptBin "omp" ''
      # omp runs as `${account}` (prototype; see dotfiles modules/nixos/agents-account.nix).
      # The operator's SSH agent and credentials stay behind: sudo resets the environment.
      exec /run/wrappers/bin/sudo -n -H -u ${account} \
        --preserve-env=TERM,COLORTERM,LANG,LC_ALL,TZ,TERM_PROGRAM,TERM_PROGRAM_VERSION \
        -- ${agentsOmp} "$@"
    ''
  );

  gitConfig = pkgs.writeText "agents-gitconfig" ''
    [include]
    	path = ${hmFiles}/.config/git/config
    [core]
    	sshCommand = ${lib.getExe pkgs.openssh} -i ${home}/.ssh/id_ed25519 -o IdentitiesOnly=yes
    	hooksPath = ${hmFiles}/.config/git/hooks
    [user]
    	signingkey = ${home}/.ssh/id_ed25519.pub
    [gpg "ssh"]
    	allowedSignersFile = ${hmFiles}/.config/git/allowed_signers
    [credential "https://github.com"]
    	helper =
    [credential "https://gist.github.com"]
    	helper =
    [safe]
    	directory = *
  '';

  # Root, at each start of the account's setup: what the account starts from.
  seed = pkgs.writeShellScript "agents-prototype-seed" ''
    set -euo pipefail
    install -d -o ${account} -g ${account} -m 0700 ${home}/.omp ${home}/.omp/agent ${home}/.ssh ${home}/.config ${home}/.config/git
    # The fleet's OMP auth broker token (the operator's broker listens on loopback).
    install -o ${account} -g ${account} -m 0400 /run/secrets/vars/omp-auth-broker/token ${home}/.omp/auth-broker.token
    # Settings and skills, never credentials (agent.db) or sessions; never over the account's own later edits.
    for name in config.yml models.yml; do
      if [[ -f ${operatorHome}/.omp/agent/$name && ! -e ${home}/.omp/agent/$name ]]; then
        install -o ${account} -g ${account} -m 0600 ${operatorHome}/.omp/agent/$name ${home}/.omp/agent/$name
      fi
    done
    if [[ -d ${operatorHome}/.omp/agent/managed-skills && ! -e ${home}/.omp/agent/managed-skills ]]; then
      cp -r ${operatorHome}/.omp/agent/managed-skills ${home}/.omp/agent/managed-skills
      chown -R ${account}:${account} ${home}/.omp/agent/managed-skills
    fi
    ln -sfn ${hmFiles}/.omp/agent/AGENTS.md ${home}/.omp/agent/AGENTS.md
    ln -sfn ${hmFiles}/.omp/agent/secrets.yml ${home}/.omp/agent/secrets.yml
    ln -sfn ${hmFiles}/.omp/agent/extensions ${home}/.omp/agent/extensions
    ln -sfn ${gitConfig} ${home}/.config/git/config
    if [[ ! -e ${home}/.ssh/id_ed25519 ]]; then
      ${pkgs.util-linux}/bin/runuser -u ${account} -- ${lib.getExe' pkgs.openssh "ssh-keygen"} -q -t ed25519 -N "" -C "agents@dev-01" -f ${home}/.ssh/id_ed25519
    fi
  '';

  # Root: the operator's workspaces. Recursive over large trees (node_modules), so it runs beside the activation,
  # not inside it: traverse his home, read/write the workspaces (new files too, for both).
  grant = pkgs.writeShellScript "agents-prototype-acl" ''
    set -euo pipefail
    ${acl} -m u:${account}:x ${operatorHome} ${operatorHome}/.local ${operatorHome}/.local/share ${operatorHome}/.local/share/atyrode
    ${lib.concatMapStrings (dir: ''
      if [[ -d ${dir} ]]; then
        ${acl} -R -m u:${account}:rwX,d:u:${account}:rwX,d:u:${operator}:rwX,m:rwx ${dir}
      fi
    '') workspaces}
    ${lib.concatMapStrings (dir: ''
      if [[ -d ${dir} ]]; then
        ${acl} -R -m u:${account}:rX ${dir}
      fi
    '') readable}
  '';

  rollback = pkgs.writeShellScriptBin "agents-prototype-rollback" ''
    # Removes what the prototype granted on the operator's home (run as root,
    # before or after applying main again). The account's own home is left for
    # inspection; remove it with `rm -rf ${home}` once done.
    set -euo pipefail
    ${acl} -x u:${account} ${operatorHome} ${operatorHome}/.local ${operatorHome}/.local/share ${operatorHome}/.local/share/atyrode 2>/dev/null || true
    for dir in ${lib.escapeShellArgs (workspaces ++ readable)}; do
      [[ -d $dir ]] && ${acl} -R -x u:${account},d:u:${account} "$dir" 2>/dev/null || true
    done
    echo "agents-prototype-rollback: ACLs removed from ${operatorHome}"
  '';
in
{
  users.groups.${account} = { };
  users.users.${account} = {
    isNormalUser = true;
    uid = 1002;
    group = account;
    inherit home;
    homeMode = "750";
    createHome = true;
    # ovnfs checkouts of its own; no wheel, no docker group.
    extraGroups = [ "ovnfs" ];
    linger = true;
  };
  # The operator reads the agents' checkouts.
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

  systemd.services.agents-prototype-acl = {
    description = "The agents account's access to the operator's workspaces (prototype)";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];
    restartTriggers = [ grant ];
    serviceConfig = {
      Type = "simple";
      ExecStart = grant;
    };
  };

  systemd.services.agents-prototype-seed = {
    description = "The agents account's starting state (prototype)";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];
    restartTriggers = [ seed ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = seed;
    };
  };
}
