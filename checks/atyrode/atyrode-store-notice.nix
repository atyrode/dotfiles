{ atyrode, pkgs }:

let
  fixtures = import ../lib/atyrode-fixtures.nix { inherit pkgs; };
in
pkgs.runCommand "check-atyrode-store-notice"
  {
    nativeBuildInputs = [
      atyrode
      pkgs.jq
    ];
  }
  ''
    ${fixtures.base}
    receipt="$XDG_STATE_HOME/atyrode/store.json"

    # Dead paths: two large ones, a small one, and one collected since the
    # listing, which nix reports as not valid.
    cat > "$TMPDIR/bin/nix-store" <<'EOF2'
    #!${pkgs.runtimeShell}
    [[ "$*" == "--gc --print-dead" ]] || exit 2
    [[ "''${STUB_STORE_FAIL:-0}" != 1 ]] || exit 1
    printf '%s\n' /nix/store/aaa-big /nix/store/bbb-big /nix/store/ccc-small /nix/store/ddd-gone
    EOF2
    cat > "$TMPDIR/bin/nix" <<'EOF2'
    #!${pkgs.runtimeShell}
    [[ "$1 $2" == "path-info --json" ]] || exit 2
    shift 2
    [[ "''${STUB_NIX_FAIL:-0}" != 1 ]] || { echo "error: cannot connect to the daemon" >&2; exit 1; }
    for p in "$@"; do
      [[ "$p" != *gone ]] || { echo "error: path '$p' is not valid" >&2; exit 1; }
    done
    size() {
      case "$1" in
        /nix/store/aaa-big) echo 30000000000 ;;
        /nix/store/bbb-big) echo 25000000000 ;;
        *) echo 1000 ;;
      esac
    }
    if [[ "''${STUB_SHAPE:-object}" == object ]]; then
      for p in "$@"; do printf '%s\t%s\n' "$p" "$(size "$p")"; done \
        | ${pkgs.jq}/bin/jq -Rn '[inputs | split("\t") | {(.[0]): {narSize: (.[1] | tonumber)}}] | add'
    else
      for p in "$@"; do printf '%s\t%s\n' "$p" "$(size "$p")"; done \
        | ${pkgs.jq}/bin/jq -Rn '[inputs | split("\t") | {path: .[0], narSize: (.[1] | tonumber)}]'
    fi
    EOF2
    cat > "$TMPDIR/bin/df" <<'EOF2'
    #!${pkgs.runtimeShell}
    printf '%s\n' 'Filesystem 1024-blocks Used Available Capacity Mounted on'
    printf '%s\n' "/dev/stub 100 41 59 ''${STUB_DF_PCT:-41}% /nix"
    EOF2
    chmod +x "$TMPDIR/bin/nix-store" "$TMPDIR/bin/nix" "$TMPDIR/bin/df"
    export ATYRODE_NIX_STORE="$TMPDIR/bin/nix-store" ATYRODE_NIX="$TMPDIR/bin/nix" ATYRODE_DF="$TMPDIR/bin/df"

    # Both path-info shapes sum to the same figure, and the invalid path is
    # skipped rather than failing the batch or hiding the rest of it.
    for shape in object array; do
      rm -f "$receipt"
      STUB_SHAPE=$shape atyrode __store-check --record >/dev/null
      test "$(jq -r .reclaimable_bytes "$receipt")" = 55000001000 \
        || { echo "$shape shape: wrong reclaimable bytes: $(cat "$receipt")" >&2; exit 1; }
      test "$(jq -r .disk_used_pct "$receipt")" = 41 \
        || { echo "$shape shape: wrong disk percent: $(cat "$receipt")" >&2; exit 1; }
      jq -e '.timestamp | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z$")' "$receipt" >/dev/null \
        || { echo "receipt lacks a timestamp: $(cat "$receipt")" >&2; exit 1; }
    done
    # Without --record nothing is written.
    rm -f "$receipt"
    atyrode __store-check >/dev/null
    test ! -e "$receipt" || { echo "a look without --record must not write a receipt" >&2; exit 1; }

    # A failed measurement leaves the previous receipt as it was and fails.
    atyrode __store-check --record >/dev/null
    before="$(cat "$receipt")"
    for failure in STUB_STORE_FAIL STUB_NIX_FAIL; do
      if env "$failure=1" atyrode __store-check --record >/dev/null 2>&1; then
        echo "$failure: a failed measurement must exit non-zero" >&2; exit 1
      fi
      test "$(cat "$receipt")" = "$before" \
        || { echo "$failure: a failed measurement replaced the receipt" >&2; exit 1; }
    done
    test -z "$(ls -A "$XDG_STATE_HOME/atyrode" | grep -v '^store.json$' || true)" \
      || { echo "a measurement left temporary files behind" >&2; exit 1; }

    # The notice reads the receipt alone: the stubs above are gone from the
    # environment, and a missing receipt says nothing.
    unset ATYRODE_NIX_STORE ATYRODE_NIX ATYRODE_DF
    notice() {
      printf '{"reclaimable_bytes":%s,"disk_used_pct":%s,"timestamp":"2026-01-01T00:00:00Z"}\n' "$1" "$2" > "$receipt"
      atyrode __update-notice
    }
    rm -f "$receipt"
    test -z "$(atyrode __update-notice)" || { echo "no receipt must print nothing" >&2; exit 1; }
    test -z "$(notice 49999999999 85)" || { echo "below both thresholds must print nothing" >&2; exit 1; }
    test -z "$(notice 0 0)" || { echo "an empty store must print nothing" >&2; exit 1; }
    line="$(notice 50000000000 10)"
    grep -qF 'atyrode: ~50 GB reclaimable in /nix/store (disk 10% full) -- review: atyrode clean --dry-run; take: atyrode clean' <<<"$line" \
      || { echo "50 GB must notice: $line" >&2; exit 1; }
    test "$(wc -l <<<"$line")" = 1 || { echo "the notice must be one line: $line" >&2; exit 1; }
    line="$(notice 1000 86)"
    grep -qF '(disk 86% full)' <<<"$line" || { echo "86% full must notice: $line" >&2; exit 1; }
    test -z "$(printf '{"reclaimable_bytes":"x"}' > "$receipt"; atyrode __update-notice)" \
      || { echo "an unreadable receipt must print nothing" >&2; exit 1; }
    touch "$out"
  ''
