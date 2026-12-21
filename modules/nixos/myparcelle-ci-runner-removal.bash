# shellcheck shell=bash
# The removal protocol for an idle CI runner, shared by the admission drain
# (./myparcelle-ci-drain.bash) and the release-first surplus check
# (./myparcelle-ci-release-signal.bash). Each script's Nix file prepends the
# variables used below (api, repository, token_file, runner_log) and defines
# github: the drain calls the transport directly, the signal accounts each call.
#
# The token reaches curl on stdin only (never argv, environment or a file);
# nothing here prints it or a GitHub response body.
#
# shellcheck disable=SC2154,SC2034

# runner_http METHOD RUNNER_ID: sets code (000 without an answer), body and
# runner_headers (curl's JSON header object). Separate the headers from the
# body with a record separator: header JSON itself may span multiple lines.
runner_http() {
  local response
  response=$(printf 'Authorization: Bearer %s\n' "$(<"$token_file")" |
    curl -q --silent --show-error --max-time 30 -H @- -X "$1" \
      -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
      --write-out $'\036%{header_json}\n%{http_code}' \
      "$api/repos/$repository/actions/runners/$2") || response=$'\036{}\n000'
  code=${response##*$'\n'}
  response=${response%$'\n'*}
  runner_headers=${response##*$'\036'}
  body=${response%$'\036'*}
}

# runner_busy RUNNER_ID: sets busy to yes or no; fails unless GitHub says so.
runner_busy() {
  github GET "$1" || code=000
  [[ $code == 200 ]] || return 1
  case $(jq -r '.busy' <<<"$body" 2>/dev/null || true) in
    true) busy=yes ;;
    false) busy=no ;;
    *) return 1 ;;
  esac
}

# job_started SLOT: 0 when the slot's runner log shows a job reached it (the
# Worker process starts only for a job, as myparcelle-ci-job-weight.sh relies
# on), 1 when it does not, 2 when the log cannot be read.
job_started() {
  local log
  log=$("$runner_log" "$1") || return 2
  if grep -q -e '^\[WORKER ' -e 'Running job: ' <<<"$log"; then
    return 0
  fi
  return 1
}

# job_after_removal SLOT: sets removal after GitHub accepted a removal: removed
# (no job reached the runner), removed_job (one did: it may fail) or
# removed_unreadable (the log cannot rule one out).
job_after_removal() {
  local rc=0
  job_started "$1" || rc=$?
  case $rc in
    0) removal=removed_job ;;
    1) removal=removed ;;
    *) removal=removed_unreadable ;;
  esac
}

# remove_runner SLOT RUNNER_ID PRECHECK [MARKER]: sets removal and removal_code.
# A runner GitHub reports busy is never deleted. With PRECHECK=yes the slot's own
# runner log must also show no job before the DELETE. 2xx from GitHub to the
# deletion is the only proof the registration was removed, and even then the
# log is read again: GitHub has been seen accepting the removal of a runner that
# had just been given a job. MARKER, when named, is written right after the 2xx,
# before that log read, so a removal that could not be finished can be resumed.
#   unreadable          GitHub did not answer the read with a busy flag (removal_code: HTTP status)
#   busy                the runner is running a job; nothing was removed
#   job_first           PRECHECK found a job in the log; nothing was removed
#   log_unreadable      PRECHECK could not read the log; nothing was removed
#   busy_refused        GitHub refused the removal and reports the runner busy (removal_code)
#   refused             GitHub refused the removal and does not report it busy (removal_code)
#   removed | removed_job | removed_unreadable   see job_after_removal
remove_runner() {
  local slot=$1 id=$2 precheck=$3 marker=${4:-} rc=0 refused
  removal_code=
  if ! runner_busy "$id"; then
    removal=unreadable
    removal_code=$code
    return 0
  fi
  if [[ $busy == yes ]]; then
    removal=busy
    return 0
  fi
  if [[ $precheck == yes ]]; then
    job_started "$slot" || rc=$?
    case $rc in
      0)
        removal=job_first
        return 0
        ;;
      1) ;;
      *)
        removal=log_unreadable
        return 0
        ;;
    esac
  fi
  github DELETE "$id" || code=000
  if [[ $code != 2?? ]]; then
    refused=$code
    removal_code=$refused
    if runner_busy "$id" && [[ $busy == yes ]]; then
      removal=busy_refused
    else
      removal=refused
    fi
    return 0
  fi
  [[ -z $marker ]] || printf '%s\n' "$id" >"$marker"
  job_after_removal "$slot"
}
