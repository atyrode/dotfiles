# The update-check skill's command: it tells the operator about a candidate once
# per machine, whichever session sees it first, and keeps its ledger private.
# Runs against a fake `gh`; see update-check-test.bash for the contract.
{ pkgs }:

let
  stubs = pkgs.symlinkJoin {
    name = "update-check-stubs";
    paths = [
      (pkgs.writeShellScriptBin "gh" ''
        set -euo pipefail
        [ ! -e "$FIXTURES/offline" ] || { echo "gh: offline" >&2; exit 1; }
        case "$1" in
          api)
            target="''${!#}"
            case "$*" in
              *--jq*)
                case "$2" in
                  repos/can1357/oh-my-pi/*) name=omp ;;
                  repos/openai/codex/*) name=codex ;;
                  repos/stencil-hq/ovnfs/*) name=ovnfs ;;
                esac
                cat "$FIXTURES/release-$name"
                ;;
              *)
                name="''${target#repos/atyrode/dotfiles/contents/pkgs/}"
                cat "$FIXTURES/pin-''${name%%/*}"
                ;;
            esac
            ;;
          pr)
            while [ "$1" != --jq ]; do shift; done
            ${pkgs.jq}/bin/jq -r "$2" "$FIXTURES/prs.json"
            ;;
        esac
      '')
      (pkgs.writeShellScriptBin "omp" ''
        if [ -e "$FIXTURES/local-omp" ]; then
          printf 'omp/%s\n' "$(cat "$FIXTURES/local-omp")"
        else
          sed -nE 's/.*"(.*)".*/omp\/\1/p' "$FIXTURES/pin-omp"
        fi
      '')
    ];
  };
in
pkgs.runCommand "check-update-check" { } ''
  mkdir "$TMPDIR/fixtures"
  PATH=${stubs}/bin:${pkgs.jq}/bin:$PATH bash ${./update-check-test.bash} \
    ${../../modules/home/agents/skills/update-check/check.sh} "$TMPDIR/fixtures"
  mkdir "$out"
''
