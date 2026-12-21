# A runner slot's mint step with the registrar on (./myparcelle-ci-host.nix runs it as ExecStartPre,
# ./myparcelle-ci-registrar.nix is the command it calls): the text of the script, a function so the check
# can run it against a fake registrar and a fake `sleep`.
#
# With the registrar the host holds no token: a slot asks dev-01 for a registration by name
# (`<host>-<slot>-<epoch>`; the broker takes the group and the labels from its own configuration, so the
# label list the unit passes is not sent). A mint whose answer was lost may have registered a runner, so
# a failure that may have reached the broker looks the name up with `find` and deletes what it finds;
# one the registrar was unreachable for (exit 75: the connection or the broker's socket failed before
# any request) is known to have registered nothing. The retry is the slot's own restart (Restart=always, 5 s).
#
# Every failure that reached the broker also costs the socket one of its `requestsPerHour` (600), and a
# looping slot would spend them all: the unit's runtime state directory keeps a count of failures in a
# row (it survives the restart, and a mint that registers clears it), and the failing step waits
# `min(5 * 2^n, 300)` seconds before it exits (design decision 7C). An unreachable registrar costs
# no request and is not delayed: the slot comes back within 5 s of the registrar.
#
# A slot that may register release-first (its unit passes a label list as the second argument, `-` when it
# may not) asks the release-first helper first; on `release` the name is `<host>-<slot>-rf-<epoch>`, which is
# all the broker needs to register it with the release-first labels (it never reads the unit's label list).
# The helper answers `normal` on any doubt.
#
# The wait is taken in steps of 5 s, and the admission drain's flag ends it: a slot that finds the flag set
# exits at once (no runner was registered, so there is nothing to remove), the unit's ExecCondition keeps it
# from starting again, and `drain on` and `wait` are not held up behind a five-minute sleep.
{
  hostId,
  command,
  sleep,
  flag,
  # The release-first helper (./myparcelle-ci-release-signal.nix): `<releaseSignal> decide SLOT`.
  releaseSignal,
}:
''
  slot=$1
  release_labels=''${2:--}
  suffix=
  if [[ $release_labels != - && $(${releaseSignal} decide "$slot") == release ]]; then
    suffix=-rf
  fi
  name="${hostId}-$slot$suffix-$(date +%s)"
  state="$STATE_DIRECTORY/mint-failures"
  umask 077
  cleanup() {
    local found id
    found=$(${command} find "$name" 2>/dev/null) || return 0
    while read -r id; do
      ${command} delete "$id" >/dev/null 2>&1 || true
    done < <(jq -r '.runners[]?.id | select(type == "number" and . > 0 and floor == .)' <<<"$found" 2>/dev/null)
  }
  # The count of failures in a row, then the wait it earns: 5, 10, 20 ... 300 seconds.
  failed() {
    local n=0 delay=5 i waited=0 step
    [[ -s $state ]] && n=$(<"$state")
    [[ $n =~ ^[0-9]+$ ]] || n=0
    for ((i = 0; i < n && delay < 300; i++)); do delay=$((delay * 2)); done
    ((delay <= 300)) || delay=300
    printf '%s\n' "$((n + 1))" >"$state"
    echo "myparcelle-ci: failure $((n + 1)) in a row; the slot waits $delay s before it retries" >&2
    while ((waited < delay)); do
      [[ ! -e ${flag} ]] || {
        echo "myparcelle-ci: the drain flag is set; the slot stops waiting" >&2
        exit 1
      }
      step=$((delay - waited < 5 ? delay - waited : 5))
      ${sleep} "$step"
      waited=$((waited + step))
    done
    exit 1
  }
  rc=0
  response=$(${command} mint "$name") || rc=$?
  if ((rc != 0)); then
    echo "myparcelle-ci: the registrar did not register $name (exit $rc); the slot retries" >&2
    ((rc == 75)) && exit 1
    cleanup
    failed
  fi
  if ! id=$(jq -er '.runner.id | select(type == "number" and . > 0 and floor == .)' <<<"$response") ||
    ! config=$(jq -er '.encoded_jit_config | strings | select(test("^[A-Za-z0-9+/=]+$"))' <<<"$response"); then
    echo "myparcelle-ci: the registrar's answer for $name is not a registration; the slot retries" >&2
    cleanup
    failed
  fi
  rm -f "$state"
  printf '%s\n' "$id" >"$RUNTIME_DIRECTORY/runner-id"
  printf '%s\n' "$config" >"$RUNTIME_DIRECTORY/jitconfig"
''
