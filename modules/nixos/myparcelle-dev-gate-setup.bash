#!/usr/bin/env bash
# Settings of the sign-in in front of development, entered by the operator in his own terminal on dev-01.
#   gate-setup.sh           first time: Google client, allowed addresses, one generated key
#                           again: Enter keeps what is stored; the list of people is left alone
#   gate-setup.sh add       allow one more address
#   gate-setup.sh remove    remove one address (refused at that person's next click)
#   gate-setup.sh status    which settings exist, never their values
# Nothing is switched on here. Values are typed or generated, kept in memory, handed over by standard input and
# stored in root's private files: never in an argument, a log or a temporary file. Safe to run again.
set -euo pipefail
set +x +a # neither traced nor exported, whatever the caller's shell does
umask 077
export LC_ALL=C

DIR=/var/lib/dev-gate
RETURN=https://myparcelle.tyrode.dev/oauth2/callback
unset client_id client_pass cookie_key people reply answer

stop() {
  printf '\nSTOP: %s\n' "$1" >&2
  exit 1
}
say() { printf '%s\n' "$*"; }

step="${1:-setup}"
case "$step" in setup | add | remove | status) ;; *)
  sed -n '3,7p' "$0"
  exit 2
  ;;
esac
[ "$#" -le 1 ] || stop "type the address when asked, not on the command line"
if env | cut -d= -f1 | grep -qE '^(CLAUDECODE|CLAUDE_|CODEX_|OMP_|OPENCODE_|ANTIGRAVITY_|GEMINI_CLI)'; then
  stop "run this in your own terminal, not through an agent"
fi
[ -t 0 ] && [ -t 1 ] || stop "run this in your own terminal"
for tool in sudo curl ip jq install; do command -v "$tool" >/dev/null || stop "missing tool: $tool"; done
ip -4 -o addr | grep -qF ' @ipv4@/' || stop "this machine is not dev-01"
sudo -v || stop "administrator rights are needed"

# ---- root's private files -------------------------------------------------------------------------------------------
has() { sudo test -s "$DIR/$1"; }
group_or_root() { if getent group "$1" >/dev/null; then echo "$1"; else echo root; fi; }
# Reads the content on standard input. The secrets go straight to their final file; `install` creates it private.
put() { sudo install -T -o root -g "$2" -m "$3" /dev/stdin "$DIR/$1" || stop "could not store $1"; }
# The running gate watches this one, so it changes in one step.
put_people() {
  put people.new "$(group_or_root dev-gate)" 0640
  sudo mv -fT "$DIR/people.new" "$DIR/people" || stop "could not store the list"
}
new_key() { head -c 32 /dev/urandom | base64 -w0 | tr '+/' '-_' | tr -d '='; }
# In bash, not grep: an argument is visible to every account.
listed() { [[ $'\n'"$people"$'\n' == *$'\n'"$1"$'\n'* ]]; }
# Google does not tell this command whether a project is in test mode.
audience() {
  say
  say "One thing only you can see: at Google, open the page \"Audience\" of this client's project."
  say "If it says \"Testing\" (« Test »), add every allowed address to its test users, or Google turns them away."
}
count() { grep -c . <<<"$1" || true; }
running() { systemctl is-active --quiet dev-gate.service; }

# ---- questions ------------------------------------------------------------------------------------------------------
ask() { # NAME PATTERN LABEL HINT [hidden]
  local -n into="$1"
  local _
  for _ in 1 2 3; do
    if [ "${5:-}" = hidden ]; then
      IFS= read -rsp "$3: " reply
      echo
    else IFS= read -rp "$3: " reply; fi
    reply="${reply//[[:space:]]/}"
    if [ -z "$reply" ] && [ -n "$into" ]; then
      say "  kept"
      return
    fi
    if [[ $reply =~ $2 ]]; then
      into="$reply"
      reply=
      return
    fi
    say "  That does not look right: $4"
  done
  reply=
  stop "nothing was stored"
}
MAIL='^[a-z0-9][a-z0-9._%+-]*@[a-z0-9-]+(\.[a-z0-9-]+)+$'
ask_mail() { # LABEL; answers in $answer, empty when he just presses Enter
  while :; do
    IFS= read -rp "$1: " answer
    answer="${answer//[[:space:]]/}"
    answer="${answer,,}"
    [ -n "$answer" ] || return 0
    [[ $answer =~ $MAIL ]] && return 0
    say "  That is not an e-mail address. Try again."
  done
}

# ---- Google ---------------------------------------------------------------------------------------------------------
# Two harmless questions: does Google know this client with this return address, and does the secret belong to it?
# The second sends a made-up code; a right secret gets "invalid_grant". Values reach curl by standard input.
check_google() {
  local page verdict
  refused=''
  page="$(printf 'url = "https://accounts.google.com/o/oauth2/v2/auth?response_type=code&scope=openid%%20email&state=check&client_id=%s&redirect_uri=%s"\n' "$client_id" "$RETURN" |
    curl -q -sS -m 20 -o /dev/null -w '%{http_code} %{redirect_url}' -K - 2>/dev/null)" || page=
  case "$page" in
    *"/signin/oauth/error"*) say "Google: NOT YET. It does not know this client with the return address $RETURN" ;;
    302*) say "Google: the client and its return address are known." ;;
    *) say "Google: no clear answer about the client; it is checked again when the gate is switched on." ;;
  esac
  verdict="$(printf 'data-urlencode = "client_id=%s"\ndata-urlencode = "client_secret=%s"\ndata-urlencode = "redirect_uri=%s"\ndata = "grant_type=authorization_code&code=made-up"\n' "$client_id" "$client_pass" "$RETURN" |
    curl -q -sS -m 20 -K - https://oauth2.googleapis.com/token 2>/dev/null | jq -r '.error // empty' 2>/dev/null)" || verdict=
  case "$verdict" in
    invalid_grant) say "Google: the secret belongs to this client." ;;
    invalid_client | unauthorized_client) say "Google: NOT YET. It refuses this client and secret together." ;;
    redirect_uri_mismatch) say "Google: NOT YET. The return address is missing from the client: $RETURN" ;;
    *) say "Google: no clear answer about the secret; it is checked again when the gate is switched on." ;;
  esac
  case "$page$verdict" in
    # Google's words for "redirect_uri_mismatch" in its error page, and in its answer.
    *"authError=ChVyZWRpcmVjdF91cmlfbWlzbWF0"* | *redirect_uri_mismatch)
      refused=other
      ;;
    *"/signin/oauth/error"* | *invalid_client | *unauthorized_client)
      refused=1
      say "Check the client at Google, wait five minutes (a new client takes time), then run this command again."
      ;;
  esac
}

show() {
  local name
  for name in client.env people; do
    if has "$name"; then say "  $name: stored"; else say "  $name: MISSING"; fi
  done
  if has people; then say "  people allowed: $(sudo grep -c . "$DIR/people")"; fi
  if sudo test -e "$DIR/on"; then say "  gate: ON"; else say "  gate: off"; fi
}

if [ "$step" != status ]; then sudo install -d -o root -g root -m 0711 "$DIR"; fi

case "$step" in
  status) show ;;

  setup)
    client_id='' client_pass='' cookie_key='' people=''
    if has client.env; then
      while IFS='=' read -r name value; do
        case "$name" in
          OAUTH2_PROXY_CLIENT_ID) client_id="$value" ;;
          OAUTH2_PROXY_CLIENT_SECRET) client_pass="$value" ;;
          OAUTH2_PROXY_COOKIE_SECRET) cookie_key="$value" ;;
        esac
      done < <(sudo cat "$DIR/client.env")
      say "A Google client is already stored. Press Enter to keep a value."
    fi
    ask client_id '^[0-9]+-[a-z0-9]+\.apps\.googleusercontent\.com$' "Google client ID" "it ends with .apps.googleusercontent.com"
    # Public: every sign-in to dev shows it.
    case "$client_id" in
      321535103600-gqtl67em*) stop "that is the client of dev's own sign-in. Create a new one for the gate. Nothing was changed" ;;
    esac
    ask client_pass '^GOCSPX-[A-Za-z0-9_-]{20,}$' "Google client secret (stays invisible)" "it starts with GOCSPX-" hidden
    check_google
    # Another application's client, such as « Tyrode auth », exists but lacks the gate's return address.
    if [ "$refused" = other ]; then stop "nothing was stored. If this is the new client, add that return address at Google and wait five minutes. If it is « Tyrode auth » or another one already in use, create a new one"; fi
    # A working gate is never moved to settings Google refuses.
    if [ -n "$refused" ] && has client.env; then stop "nothing was changed, the stored settings stay"; fi
    if ! has people; then
      say "Addresses allowed in: the main address of each Google account, yours included. Empty line to finish."
      while :; do
        ask_mail "Address $(($(count "$people") + 1))"
        if [ -z "$answer" ]; then
          [ -n "$people" ] && break
          say "  At least one is needed."
          continue
        fi
        if listed "$answer"; then
          say "  Already there."
          continue
        fi
        people="${people:+$people$'\n'}$answer"
      done
    fi
    [ -n "$cookie_key" ] || cookie_key="$(new_key)"
    printf 'OAUTH2_PROXY_CLIENT_ID=%s\nOAUTH2_PROXY_CLIENT_SECRET=%s\nOAUTH2_PROXY_COOKIE_SECRET=%s\n' "$client_id" "$client_pass" "$cookie_key" |
      put client.env root 0600
    [ -z "$people" ] || printf '%s\n' "$people" | put_people
    say
    say "Stored on dev-01:"
    show
    audience
    if running; then
      sudo systemctl restart dev-gate.service
      say "The gate restarted with these settings."
    fi
    ;;

  add | remove)
    has people || stop "no list yet: run this command without a word first"
    people="$(sudo cat "$DIR/people")"
    ask_mail "Address to $step"
    [ -n "$answer" ] || stop "nothing changed"
    if listed "$answer"; then known=1; else known=; fi
    if [ "$step" = add ]; then
      [ -z "$known" ] || stop "already on the list, nothing changed"
      people="$people"$'\n'"$answer"
    else
      [ -n "$known" ] || stop "not on the list, nothing changed"
      people=$'\n'"$people"$'\n'
      people="${people/$'\n'"$answer"$'\n'/$'\n'}"
      people="${people#$'\n'}"
      people="${people%$'\n'}"
      [ -n "$people" ] || stop "that is the last address: use \"sudo systemctl stop dev-gate\" to keep everyone out"
    fi
    printf '%s\n' "$people" | put_people
    say "Done. People allowed: $(count "$people"). It applies at once, no restart."
    if [ "$step" = add ]; then audience; fi
    ;;
esac
