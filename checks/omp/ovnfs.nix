{
  homeConfigs,
  lib,
  nixosConfigs,
  pkgs,
}:

let
  cli = lib.getExe pkgs.ovnfs;
  policy = import ../../modules/shared/earlyoom-policy.nix;
  # The client homes install, aimed at fixtures: a unit file that exists, and a
  # systemctl that reports whatever the check says the unit is doing.
  guardedBy =
    state:
    pkgs.ovnfs-guard.override {
      unitFile = "${pkgs.writeText "ovnfs.service" ""}";
      systemctl = "${pkgs.writeShellScript "systemctl" "echo ${state}"}";
    };
  # An ovnfs whose daemon is a table of checkout name -> source folder (the
  # files in $FAKE_SOURCES): the real one needs a FUSE or NFS mount, which the
  # sandbox cannot give. It records the commands that reach it, which is what
  # the protected-source checks assert on. `source` answers like the real one.
  fakeOvnfs =
    pkgs.runCommand "fake-ovnfs"
      {
        version = "fixture";
        meta = {
          inherit (pkgs.ovnfs.meta) description license platforms;
          mainProgram = "ovnfs";
        };
      }
      ''
        mkdir -p "$out/bin"
        ln -s ${pkgs.writeShellScript "ovnfs" ''
          all=$*
          while [ "$#" -gt 0 ]; do
            case $1 in
              --json | --json=* | --state=* | --mount=* | --color=*) ;;
              --state | --mount | --color) shift ;;
              *) break ;;
            esac
            shift
          done
          verb=$1
          shift
          case $verb in
            status) exit 0 ;;
            source)
              echo "$all" >>"$FAKE_SOURCE_LOG"
              [ "$1" = -- ] && shift
              [ -f "$FAKE_SOURCES/$1" ] || { echo "source: no checkout $1" >&2; exit 1; }
              printf '{"checkout":"%s","source":"%s"}\n' "$1" "$(cat "$FAKE_SOURCES/$1")"
              ;;
            *) echo "$verb''${*:+ $*}" >>"$FAKE_REACHED" ;;
          esac
        ''} "$out/bin/ovnfs"
      '';
  # The installed guard, over that daemon, with the unit reported active.
  protectedBy =
    protectedSources:
    pkgs.ovnfs-guard.override {
      ovnfs = fakeOvnfs;
      unitFile = "${pkgs.writeText "ovnfs.service" ""}";
      systemctl = "${pkgs.writeShellScript "systemctl" "echo active"}";
      inherit protectedSources;
    };
  checkHome = name: home: ''
    echo "Checking the ovnfs home for ${name}"
    export HOME="$TMPDIR/${name}"
    mkdir -p "$HOME/.o2"
    ln -s ${home.home.file.".o2/ovnfs.yml".source} "$HOME/.o2/ovnfs.yml"
    test "$(${cli} config list --global)" = 'git_hooks=true'
    test -s ${home.home.file.".agents/skills/ovnfs".source}/SKILL.md
    test -s ${home.home.file.".claude/skills/ovnfs".source}/SKILL.md
  '';
in
assert lib.all (
  home:
  # The guard that refuses to write into the operator's shared myParcelle
  # checkout, in every home that installs ovnfs.
  builtins.elem (pkgs.ovnfs-guard.override {
    protectedSources = [ "${home.home.homeDirectory}/myParcelle" ];
  }) home.home.packages
  && !builtins.elem pkgs.ovnfs home.home.packages
) (builtins.attrValues homeConfigs);
assert lib.all (
  { name, machine }:
  let
    inherit (machine.config) security systemd users;
    inherit (homeConfigs.${name}.home) username homeDirectory;
    wrapper = security.wrappers.fusermount3;
    daemon = systemd.services.ovnfs;
    unit = daemon.serviceConfig;
    path = lib.splitString ":" daemon.environment.PATH;
  in
  wrapper.setuid
  && wrapper.owner == "root"
  && wrapper.permissions == "u+rx,g+x"
  && builtins.elem wrapper.group users.users.${username}.extraGroups
  && !(builtins.elem wrapper.group (users.users.tern-workspace.extraGroups or [ ]))
  && wrapper.group != (users.users.tern-workspace.group or null)
  && users.groups.${wrapper.group}.members == [ username ]
  && lib.all (user: user.name == username || user.group != wrapper.group) (
    builtins.attrValues users.users
  )
  && unit.User == username
  && daemon.environment.HOME == homeDirectory
  && builtins.head path == security.wrapperDir
  && builtins.elem "${lib.getBin pkgs.git}/bin" path
  && builtins.elem "${lib.getBin pkgs.jujutsu}/bin" path
  && unit.ExecStart == "${cli} serve --idle-exit 0"
  # An earlyoom or kernel stop must bring the daemon back, and not be what
  # earlyoom picks first.
  && unit.Restart == "always"
  && daemon.unitConfig.StartLimitBurst > 0
  && daemon.unitConfig.StartLimitIntervalSec > 0
  && unit.OOMScoreAdjust < 0
  && builtins.match ".*[|(]ovnfs[|)].*" policy.system.ignore != null
  && builtins.match ".*[|(]ovnfs[|)].*" policy.user.avoid != null
  &&
    unit.ExecStop == [
      "-${lib.getExe' pkgs.coreutils "kill"} -TERM $MAINPID"
      "-${lib.getExe' pkgs.coreutils "timeout"} 5s ${lib.getExe' pkgs.coreutils "tail"} --pid $MAINPID -f /dev/null"
    ]
  && unit.KillSignal == "SIGTERM"
  && unit.KillMode == "mixed"
  && builtins.isInt unit.TimeoutStopSec
  && unit.TimeoutStopSec > 0
  && builtins.elem "multi-user.target" daemon.wantedBy
  && builtins.elem "suid-sgid-wrappers.service" daemon.after
  &&
    lib.all
      (
        option:
        builtins.elem (unit.${option} or false) [
          false
          "no"
        ]
      )
      [
        "NoNewPrivileges"
        "PrivateDevices"
        "PrivateMounts"
        "PrivateTmp"
        "PrivateUsers"
        "ProtectHome"
        "ProtectSystem"
        "RestrictSUIDSGID"
      ]
) (lib.mapAttrsToList (name: machine: { inherit name machine; }) nixosConfigs);
pkgs.runCommand "check-ovnfs" { nativeBuildInputs = [ pkgs.jq ]; } ''
  ${cli} --json version | jq -e --arg version 'v${lib.getVersion pkgs.ovnfs}' '.version == $version'
  ${lib.concatStrings (lib.mapAttrsToList checkHome homeConfigs)}

  # Where the unit owns the daemon, a client that finds it stopped says so and
  # exits 69 instead of starting a private `ovnfs serve`; it never leaves a
  # daemon log or socket behind. Reading the version needs no daemon at all.
  export HOME="$TMPDIR/guard"
  mkdir -p "$HOME"
  set +e
  ${lib.getExe' (guardedBy "inactive") "ovnfs"} ls 2>"$TMPDIR/guard.err"
  status=$?
  set -e
  test "$status" = 69
  grep -Fq 'ovnfs.service is inactive' "$TMPDIR/guard.err"
  grep -Fq 'not starting a private daemon' "$TMPDIR/guard.err"
  set +e
  ${lib.getExe' (guardedBy "inactive") "ovnfs"} start 2>"$TMPDIR/guard.err"
  test "$?" = 69
  set -e
  grep -Fq 'systemctl status ovnfs.service' "$TMPDIR/guard.err"
  test ! -e "$HOME/.local/state/ovnfs"
  ${lib.getExe' (guardedBy "inactive") "ovnfs"} --json version | jq -e --arg version 'v${lib.getVersion pkgs.ovnfs}' '.version == $version'
  # The client itself never spawns a daemon when told not to (a daemon that
  # exits between the wrapper's probe and the request): it fails, leaving no
  # serve log or socket.
  export HOME="$TMPDIR/noautostart"
  mkdir -p "$HOME"
  if OVNFS_NO_AUTOSTART=1 ${cli} ls 2>/dev/null; then exit 1; fi
  test ! -e "$HOME/.local/state/ovnfs/serve.log"
  test ! -e "$HOME/.local/state/ovnfs/admin.sock"
  # Without the unit (macbook, portable profiles) it is the plain client.
  ${
    lib.getExe (pkgs.ovnfs-guard.override { unitFile = "/nonexistent/ovnfs.service"; })
  } --json version | jq -e '.version != null'
  # A protected source folder is never written through ovnfs: `apply`, `land`,
  # their raw `ctl` forms and `config set|unset|edit` run inside it are refused
  # (exit 77), whatever the flags, for a private daemon too, and the folder a
  # checkout was opened on is asked of the daemon. The daemon here is a table.
  export HOME="$TMPDIR/protect-home"
  T="$TMPDIR/protect"
  PROT="$T/home/myParcelle"
  mkdir -p "$HOME" "$PROT/sub" "$T/home/other" "$T/home/myParcelle-preview" "$T/sources"
  ln -s "$PROT" "$T/home/alias"
  export FAKE_SOURCES="$T/sources" FAKE_REACHED="$T/reached" FAKE_SOURCE_LOG="$T/source.log"
  checkout() { printf '%s' "$2" > "$FAKE_SOURCES/$1"; }
  checkout root-co "$PROT"
  checkout sub-co "$PROT/sub"
  checkout alias-co "$T/home/alias"
  checkout dotdot-co "$T/home/other/../myParcelle"
  checkout parent-co "$T/home"
  checkout other-co "$T/home/other"
  checkout sibling-co "$T/home/myParcelle-preview"
  checkout up-co "$T/home/myParcelle/../other"
  # The wrapper homes install, over the table, aimed at the folder above (the
  # folder itself is only known at run time).
  forge() {
    cp "$1" "$T/$2"
    chmod u+w "$T/$2"
    sed -i "s|^protected=(.*)\$|protected=('$PROT')|" "$T/$2"
    grep -Fq "protected=('$PROT')" "$T/$2"
  }
  forge ${lib.getExe (protectedBy [ "/nonexistent" ])} managed
  forge ${
    lib.getExe (
      pkgs.ovnfs-guard.override {
        ovnfs = fakeOvnfs;
        unitFile = "/nonexistent/ovnfs.service";
        protectedSources = [ "/nonexistent" ];
      }
    )
  } plain
  guard="$T/managed"
  refused() {
    : > "$FAKE_REACHED"
    set +e
    "$guard" "$@" >"$T/out" 2>"$T/err"
    rc=$?
    set -e
    if [ "$rc" != 77 ] || [ -s "$FAKE_REACHED" ]; then
      echo "expected a refusal (77) before ovnfs: $*" >&2
      echo "exit $rc, reached: $(cat "$FAKE_REACHED")" >&2
      cat "$T/err" >&2
      exit 1
    fi
    grep -Fq "$PROT" "$T/err"
    grep -Fq 'pushing a branch' "$T/err"
    grep -Fq 'git pull' "$T/err"
  }
  reaches() {
    want=$1
    shift
    : > "$FAKE_REACHED"
    if ! "$guard" "$@" >"$T/out" 2>"$T/err" || [ "$(cat "$FAKE_REACHED")" != "$want" ]; then
      echo "expected ovnfs to receive '$want' from: $*" >&2
      echo "reached: $(cat "$FAKE_REACHED")" >&2
      cat "$T/err" >&2
      exit 1
    fi
  }
  for co in root-co sub-co alias-co dotdot-co parent-co; do
    refused apply "$co"
    refused apply --dry-run "$co"
    refused apply "$co" --atomic
    refused apply --branch=x "$co"
    refused apply --branch x "$co"
    refused apply "$co" --branch x
    refused --json apply "$co"
    refused --color never apply "$co"
    refused --color=never apply "$co"
    refused apply --dry-run --atomic --branch=x "$co"
    for flag in --dry-run --markers --rebase --skip-dirty; do refused land "$flag" "$co"; done
    refused land "$co"
    refused ctl apply "{\"checkout\":\"$co\"}"
    refused ctl land "{\"checkout\":\"$co\",\"dry_run\":true}"
    refused --json ctl apply "{\"checkout\":\"$co\"}"
    # The daemon reads keys without regard to case.
    refused ctl apply "{\"Checkout\":\"$co\"}"
    refused ctl land "{\"CHECKOUT\":\"$co\"}"
    refused ctl APPLY "{\"checkout\":\"$co\"}"
    # A private daemon resolves the same folders, and is asked with the same flags.
    : > "$FAKE_SOURCE_LOG"
    refused --state "$T/state" apply "$co"
    grep -Fxq -- "--state $T/state --json source -- $co" "$FAKE_SOURCE_LOG"
    : > "$FAKE_SOURCE_LOG"
    refused apply --mount="$T/mount" "$co"
    grep -Fxq -- "--mount=$T/mount --json source -- $co" "$FAKE_SOURCE_LOG"
    OVNFS_STATE="$T/state" refused land "$co"
    OVNFS_MOUNT="$T/mount" refused ctl apply "{\"checkout\":\"$co\"}"
    guard="$T/plain" refused apply "$co"
  done
  # Fail closed when the checkout or its folder cannot be known.
  refused apply
  refused land
  refused apply other-co sub-co
  refused apply nosuch
  refused land nosuch
  refused apply -- --dry-run
  refused apply --unknown-flag other-co
  refused --unknown-flag apply other-co
  refused --unknown-flag ctl apply '{"checkout":"other-co"}'
  refused ctl apply
  refused ctl apply '{}'
  refused ctl apply 'not json'
  refused ctl apply '[]'
  refused ctl apply '{"checkout":5}'
  refused ctl apply '{"checkout":"nosuch"}'
  refused ctl apply '{"checkout":"other-co","Checkout":"root-co"}'
  refused ctl apply '{"checkout":"other-co","Checkout":"other-co"}'
  refused ctl land '{"chec\u212Aout":"root-co"}'
  refused ctl apply '{"checkout":"other-co"}' extra
  # Other folders, including a sibling that merely starts with the same name and
  # one reached by `..` out of the protected folder, are not affected.
  for co in other-co sibling-co up-co; do
    reaches "apply $co" apply "$co"
    reaches "apply --dry-run $co" apply --dry-run "$co"
    reaches "land --markers $co" land --markers "$co"
    reaches "land $co --rebase" land "$co" --rebase
    reaches "apply --branch x $co" --json apply --branch x "$co"
    reaches "apply $co" --state "$T/state" apply "$co"
    reaches "ctl apply {\"checkout\":\"$co\"}" ctl apply "{\"checkout\":\"$co\"}"
    reaches "ctl land {\"Checkout\":\"$co\"}" ctl land "{\"Checkout\":\"$co\"}"
  done
  guard="$T/plain" reaches "apply other-co" apply other-co
  # Everything else that names the protected folder's checkouts passes: it
  # registers a remote, reads, or writes the checkout, never the folder.
  for co in root-co sub-co; do
    reaches "pull $co" pull "$co"
    reaches "rm $co" rm "$co"
    reaches "diff -p $co" diff -p "$co"
    reaches "snap $co" snap "$co"
    reaches "ctl diff {\"checkout\":\"$co\"}" ctl diff "{\"checkout\":\"$co\"}"
    reaches "ctl pull {\"checkout\":\"$co\"}" ctl pull "{\"checkout\":\"$co\"}"
  done
  reaches "new --name x $PROT" new --name x "$PROT"
  reaches "ls" ls
  # Help for the guarded commands is not a write.
  reaches "apply --help" apply --help
  reaches "land -h root-co" land -h root-co
  reaches "ctl --help" ctl --help
  reaches "config set --help" config set --help
  # Editing the folder's own .o2/ovnfs.yml from inside it, whichever way in.
  for dir in "$PROT" "$PROT/sub" "$T/home/alias"; do
    for sub in "set git_hooks true" "set git_hooks true --local" "set --append rules x" "unset git_hooks" "edit" "--json set git_hooks true" "set git_hooks true --global --local"; do
      # shellcheck disable=SC2086
      (cd "$dir" && refused config $sub)
    done
    (cd "$dir" && refused --state "$T/state" config set git_hooks true)
    # The dotfiles-managed ~/.o2/ovnfs.yml is not the folder's.
    (cd "$dir" && reaches "config set --global git_hooks true" config set --global git_hooks true)
    (cd "$dir" && reaches "config set git_hooks true --global" config set git_hooks true --global)
    (cd "$dir" && reaches "config list" config list)
    (cd "$dir" && reaches "config get git_hooks" config get git_hooks)
    (cd "$dir" && reaches "ls" ls)
  done
  for dir in "$T/home" "$T/home/other" "$T/home/myParcelle-preview"; do
    (cd "$dir" && reaches "config set git_hooks true" config set git_hooks true)
    (cd "$dir" && reaches "config set --local git_hooks true" config set --local git_hooks true)
  done
  # `--` ends the flags: a later --global is a value, not the scope.
  (cd "$PROT" && refused config set rules -- --global)
  # The package argument is what the module sets: a wrapper without protected
  # folders is the plain client.
  cp ${
    lib.getExe (
      pkgs.ovnfs-guard.override {
        ovnfs = fakeOvnfs;
        unitFile = "/nonexistent/ovnfs.service";
      }
    )
  } "$T/open"
  guard="$T/open" reaches "apply root-co" apply root-co
  # A wrapper built with its folder baked in refuses it, and says so.
  guard=${lib.getExe (protectedBy [ "/nonexistent/protected/myParcelle" ])}
  checkout baked-co /nonexistent/protected/myParcelle/sub
  set +e
  "$guard" apply baked-co 2>"$T/err"
  test "$?" = 77
  set -e
  grep -Fq '/nonexistent/protected/myParcelle is never written through ovnfs' "$T/err"
  touch "$out"
''
