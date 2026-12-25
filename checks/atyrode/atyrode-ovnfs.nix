{ atyrode, pkgs }:

pkgs.runCommand "check-atyrode-ovnfs"
  {
    nativeBuildInputs = [
      atyrode
      pkgs.git
      pkgs.jq
      pkgs.python3
    ];
  }
  ''
    set -euo pipefail
    export HOME="$TMPDIR/home"
    export XDG_CONFIG_HOME="$HOME/.config"
    export XDG_STATE_HOME="$HOME/.local/state"
    mkdir -p "$HOME" "$XDG_CONFIG_HOME/atyrode" "$TMPDIR/bin" "$TMPDIR/user-bin"

    # Helper layout contract: ovnfs-procs lives in libexec/atyrode, never bin/.
    test -x "${atyrode}/libexec/atyrode/ovnfs-procs" \
      || { echo "FAIL: ovnfs-procs missing from libexec/atyrode" >&2; exit 1; }
    test ! -e "${atyrode}/bin/ovnfs-procs" \
      || { echo "FAIL: ovnfs-procs must not be installed in bin/" >&2; exit 1; }

    # Wrapper contract: ATYRODE_ORIG_PATH is captured before prefixing gitMinimal,
    # and cmp (diffutils) + sed (gnused) are available on the wrapped PATH.
    grep -qF 'ATYRODE_ORIG_PATH=' "${atyrode}/bin/atyrode" \
      || { echo "FAIL: wrapper must capture ATYRODE_ORIG_PATH" >&2; exit 1; }
    grep -qF 'diffutils' "${atyrode}/bin/atyrode" \
      || { echo "FAIL: wrapper must include diffutils" >&2; exit 1; }
    grep -qF 'gnused' "${atyrode}/bin/atyrode" \
      || { echo "FAIL: wrapper must include gnused" >&2; exit 1; }

    # Verify ovnfs-procs unit behavior (macOS lsof -F pn parsing and Linux deleted FDs).
    python3 - "${atyrode}/libexec/atyrode/ovnfs-procs" "$TMPDIR" <<'PY'
    import importlib.machinery
    import importlib.util
    import os
    import sys

    helper_path, tmpdir = sys.argv[1], sys.argv[2]
    loader = importlib.machinery.SourceFileLoader("ovnfs_procs", helper_path)
    spec = importlib.util.spec_from_loader("ovnfs_procs", loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)

    prefixes = mod._normalize_prefixes("/tmp/checkouts/foo/")
    lsof_output = "\n".join([
        "p101",
        "n/tmp/checkouts/foo-bar/file",
        "nlocalhost:8080",
        "p202",
        "n/tmp/checkouts/foo",
        "n/tmp/checkouts/foo/nested/file",
        "p303",
        "n/tmp/checkouts/foo/sub (deleted)",
        "p999",
        "n/tmp/checkouts/foo/self",
    ])
    parsed = mod.parse_lsof_fpn(lsof_output, prefixes, self_pid=999)
    assert [pid for pid, _ in parsed] == [202, 303], f"unexpected lsof parse: {parsed}"

    # Synthetic Linux /proc tree with a deleted file descriptor inside checkout.
    proc_root = os.path.join(tmpdir, "fake-proc")
    os.makedirs(os.path.join(proc_root, "404", "fd"))
    os.symlink("/tmp/checkouts/other", os.path.join(proc_root, "404", "cwd"))
    os.symlink("/tmp/checkouts/foo/gone (deleted)", os.path.join(proc_root, "404", "fd", "3"))
    os.makedirs(os.path.join(proc_root, "505", "fd"))
    os.symlink("/tmp/checkouts/foo-bar", os.path.join(proc_root, "505", "cwd"))
    linux_matches = mod._scan_linux_proc(prefixes, self_pid=999, proc_root=proc_root)
    assert [pid for pid, _ in linux_matches] == [404], f"unexpected proc scan: {linux_matches}"
    PY

    ${pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isLinux ''
      # Real Linux /proc check: cwd and open FD detection + sibling prefix isolation.
      mkdir -p "$TMPDIR/proc-check/target" "$TMPDIR/proc-check/target-sibling"
      : > "$TMPDIR/proc-check/target/open.txt"
      test -z "$("${atyrode}/libexec/atyrode/ovnfs-procs" "$TMPDIR/proc-check/target")" \
        || { echo "FAIL: idle directory reported busy" >&2; exit 1; }

      (cd "$TMPDIR/proc-check/target-sibling" && exec sleep 30) &
      sibling_pid=$!
      sleep 0.1
      sibling_out="$("${atyrode}/libexec/atyrode/ovnfs-procs" "$TMPDIR/proc-check/target")"
      kill "$sibling_pid" 2>/dev/null || true
      wait "$sibling_pid" 2>/dev/null || true
      test -z "$sibling_out" \
        || { echo "FAIL: sibling prefix falsely reported busy: $sibling_out" >&2; exit 1; }

      (cd "$TMPDIR/proc-check/target" && exec sleep 30) &
      cwd_pid=$!
      sleep 0.1
      cwd_out="$("${atyrode}/libexec/atyrode/ovnfs-procs" "$TMPDIR/proc-check/target")"
      kill "$cwd_pid" 2>/dev/null || true
      wait "$cwd_pid" 2>/dev/null || true
      grep -q "^$cwd_pid	" <<<"$cwd_out" \
        || { echo "FAIL: cwd holder not detected: $cwd_out" >&2; exit 1; }

      sleep 30 < "$TMPDIR/proc-check/target/open.txt" &
      fd_pid=$!
      sleep 0.1
      fd_out="$("${atyrode}/libexec/atyrode/ovnfs-procs" "$TMPDIR/proc-check/target")"
      kill "$fd_pid" 2>/dev/null || true
      wait "$fd_pid" 2>/dev/null || true
      grep -q "^$fd_pid	" <<<"$fd_out" \
        || { echo "FAIL: open FD holder not detected: $fd_out" >&2; exit 1; }
    ''}

    # Helper to construct real git repos backed by a bare origin remote.
    git config --global user.name "Test"
    git config --global user.email "test@example.invalid"
    git config --global init.defaultBranch main

    origin_repo="$TMPDIR/origin.git"
    git init --bare "$origin_repo" >/dev/null
    seed_repo="$TMPDIR/seed"
    git clone "$origin_repo" "$seed_repo" >/dev/null 2>&1
    echo "hello" > "$seed_repo/README.md"
    git -C "$seed_repo" add README.md
    git -C "$seed_repo" commit -m "init" >/dev/null
    git -C "$seed_repo" push -u origin main >/dev/null 2>&1
    origin_url="file://$origin_repo"
    git -C "$seed_repo" remote set-url origin "$origin_url"

    make_checkout() {
      local dest="$1"
      git clone "$origin_repo" "$dest" >/dev/null 2>&1
      git -C "$dest" remote set-url origin "$origin_url"
    }

    mkdir -p "$TMPDIR/checkouts"
    old_ts="2020-01-01T00:00:00.123456789Z"
    new_ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

    make_checkout "$TMPDIR/checkouts/clean-old"
    make_checkout "$TMPDIR/checkouts/clean-recent"
    make_checkout "$TMPDIR/checkouts/dirty-tracked"
    echo "edit" >> "$TMPDIR/checkouts/dirty-tracked/README.md"
    make_checkout "$TMPDIR/checkouts/dirty-untracked"
    echo "new" > "$TMPDIR/checkouts/dirty-untracked/untracked.txt"
    stash_edit() { # repo message
      echo "$2" >> "$1/README.md"
      git -C "$1" stash push -m "$2" >/dev/null
    }
    # A source folder with two stashes, and checkouts that start as copies of it
    # (.git and stash list included), as ovnfs opens them.
    stash_source="$TMPDIR/stash-source"
    make_checkout "$stash_source"
    stash_edit "$stash_source" "source-one"
    stash_edit "$stash_source" "source-two"
    cp -r "$stash_source" "$TMPDIR/checkouts/stash-copied"
    cp -r "$stash_source" "$TMPDIR/checkouts/stash-both"
    stash_edit "$TMPDIR/checkouts/stash-both" "own"
    cp -r "$stash_source" "$TMPDIR/checkouts/stash-unreadable"
    # The source drops the older of two copied stashes: only the checkout's
    # reflog still holds it, below a top entry the source does list.
    dropped_source="$TMPDIR/dropped-source"
    cp -r "$stash_source" "$dropped_source"
    cp -r "$dropped_source" "$TMPDIR/checkouts/stash-dropped"
    git -C "$dropped_source" stash drop 'stash@{1}' >/dev/null
    make_checkout "$TMPDIR/checkouts/stashed"
    stash_edit "$TMPDIR/checkouts/stashed" "wip"
    make_checkout "$TMPDIR/checkouts/unpushed"
    echo "local" >> "$TMPDIR/checkouts/unpushed/README.md"
    git -C "$TMPDIR/checkouts/unpushed" commit -am "local only" >/dev/null
    make_checkout "$TMPDIR/checkouts/only-origin-head"
    echo "only-head" >> "$TMPDIR/checkouts/only-origin-head/README.md"
    git -C "$TMPDIR/checkouts/only-origin-head" commit -am "local" >/dev/null
    git -C "$TMPDIR/checkouts/only-origin-head" update-ref --no-deref refs/remotes/origin/HEAD HEAD
    git -C "$TMPDIR/checkouts/only-origin-head" update-ref -d refs/remotes/origin/main
    make_checkout "$TMPDIR/checkouts/busy-cwd"
    make_checkout "$TMPDIR/checkouts/refused"
    # Copied names: a mirror and a dropped branch nobody else holds, a mirror of a
    # commit the origin has, and an origin that cannot be asked.
    stray() { git -C "$TMPDIR/checkouts/$1" commit-tree -m "only here $1" -p HEAD 'HEAD^{tree}'; }
    # An own branch the folder has only as a copy of a branch the origin dropped.
    make_checkout "$TMPDIR/checkouts/own-under-origin"
    own="$(stray own-under-origin)"
    git -C "$TMPDIR/checkouts/own-under-origin" update-ref refs/heads/wip "$own"
    git -C "$seed_repo" fetch -q "$TMPDIR/checkouts/own-under-origin" "$own"
    git -C "$seed_repo" update-ref refs/remotes/origin/wip "$own"
    for name in last-mirror last-origin served-mirror unasked unasked-origin pair-b pair-c; do
      make_checkout "$TMPDIR/checkouts/$name"
    done
    git -C "$TMPDIR/checkouts/unasked-origin" update-ref refs/remotes/origin/gone "$(stray unasked-origin)"
    git -C "$TMPDIR/checkouts/unasked-origin" remote set-url origin "file://$TMPDIR/absent.git"
    # Two checkouts whose copied mirrors name one commit the folder names only by
    # their mirrors: neither may be let go on the other's word.
    pair="$(stray pair-b)"
    git -C "$seed_repo" fetch -q "$TMPDIR/checkouts/pair-b" "$pair"
    for name in b c; do
      git -C "$seed_repo" update-ref "refs/remotes/ovnfs/pair-$name/HEAD" "$pair"
      git -C "$TMPDIR/checkouts/pair-$name" fetch -q "$seed_repo" "$pair"
    done
    git -C "$TMPDIR/checkouts/pair-b" update-ref refs/remotes/ovnfs/pair-c/HEAD "$pair"
    git -C "$TMPDIR/checkouts/pair-c" update-ref refs/remotes/ovnfs/pair-b/HEAD "$pair"
    git -C "$TMPDIR/checkouts/last-mirror" update-ref refs/remotes/ovnfs/gone/HEAD "$(stray last-mirror)"
    git -C "$TMPDIR/checkouts/last-origin" update-ref refs/remotes/origin/gone "$(stray last-origin)"
    served="$(stray served-mirror)"
    git -C "$TMPDIR/checkouts/served-mirror" push -q origin "$served:refs/pull/7/head" 2>/dev/null
    git -C "$TMPDIR/checkouts/served-mirror" update-ref refs/remotes/ovnfs/gone/HEAD "$served"
    git -C "$TMPDIR/checkouts/unasked" update-ref refs/remotes/ovnfs/gone/HEAD "$(stray unasked)"
    git -C "$TMPDIR/checkouts/unasked" remote set-url origin "file://$TMPDIR/absent.git"
    mkdir -p "$TMPDIR/checkouts/non-git"

    # Commits and ignored files. The source has an unpushed side branch and
    # ignored content; `cp -a` copies both, with modification times, as ovnfs does.
    keep_source="$TMPDIR/keep-source"
    make_checkout "$keep_source"
    printf 'var/\ntest-results/\nnode_modules/\ndist/\n' >> "$keep_source/.git/info/exclude"
    git -C "$keep_source" switch -qc side
    git -C "$keep_source" commit -q --allow-empty -m "side"
    git -C "$keep_source" switch -q main
    mkdir -p "$keep_source/var"
    git -C "$keep_source" update-ref refs/salvage/old "$(git -C "$keep_source" commit-tree -p HEAD -m salvage 'HEAD^{tree}')"
    save() { # repo message: what the git guard does with discarded changes
      git -C "$1" update-ref --create-reflog refs/omp/discarded \
        "$(git -C "$1" commit-tree -p HEAD -m "$2" 'HEAD^{tree}')"
    }
    save "$keep_source" "source-save"
    # Held by a tag, and in the source only by another checkout's ref.
    held="$(git -C "$keep_source" commit-tree -p HEAD -m held 'HEAD^{tree}')"
    git -C "$keep_source" update-ref refs/remotes/ovnfs/peer/held "$held"
    echo "copied" > "$keep_source/var/notes"
    ln -s notes "$keep_source/var/link"

    # Without the folder's mirror: that one holds nothing, and its case is below.
    copy_of_source() {
      cp -a "$keep_source" "$TMPDIR/checkouts/$1"
      git -C "$TMPDIR/checkouts/$1" update-ref -d refs/remotes/ovnfs/peer/held
    }
    add_file() { # checkout relative_path
      mkdir -p "$(dirname "$TMPDIR/checkouts/$1/$2")"
      echo "own" > "$TMPDIR/checkouts/$1/$2"
    }
    copy_of_source side-copied
    copy_of_source side-own
    # ovnfs copies the saves' ref without its reflog.
    copy_of_source save-copied
    rm "$TMPDIR/checkouts/save-copied/.git/logs/refs/omp/discarded"
    copy_of_source save-own
    save "$TMPDIR/checkouts/save-own" "own-save"
    copy_of_source tag-in-other
    git -C "$TMPDIR/checkouts/tag-in-other" tag held "$held"
    copy_of_source ref-own
    git -C "$TMPDIR/checkouts/ref-own" update-ref refs/rv/saved \
      "$(git -C "$keep_source" rev-parse HEAD)"
    git -C "$TMPDIR/checkouts/ref-own" update-ref refs/rv/saved \
      "$(git -C "$TMPDIR/checkouts/ref-own" commit-tree -p HEAD -m mine 'HEAD^{tree}')"
    copy_of_source ignored-dist-in-var
    add_file ignored-dist-in-var var/captures/dist/x.png
    # The source's save ref moves on; its reflog still lists the copied save.
    save "$keep_source" "source-later-save"
    git -C "$TMPDIR/checkouts/side-own" switch -qc mine
    git -C "$TMPDIR/checkouts/side-own" commit -q --allow-empty -m "mine"
    git -C "$TMPDIR/checkouts/side-own" switch -q main
    copy_of_source side-unreadable
    git -C "$TMPDIR/checkouts/side-unreadable" update-ref -d refs/omp/discarded
    copy_of_source tag-own
    git -C "$TMPDIR/checkouts/tag-own" switch -q --detach
    git -C "$TMPDIR/checkouts/tag-own" commit -q --allow-empty -m "tagged"
    git -C "$TMPDIR/checkouts/tag-own" tag kept
    git -C "$TMPDIR/checkouts/tag-own" switch -q main
    copy_of_source other-checkout-ref
    git -C "$TMPDIR/checkouts/other-checkout-ref" switch -qc mine
    git -C "$TMPDIR/checkouts/other-checkout-ref" commit -q --allow-empty -m "mine"
    git -C "$TMPDIR/checkouts/other-checkout-ref" update-ref refs/remotes/ovnfs/peer/mine mine
    git -C "$TMPDIR/checkouts/other-checkout-ref" switch -q main
    copy_of_source stash-broken
    echo "0000000000000000000000000000000000000001" > "$TMPDIR/checkouts/stash-broken/.git/refs/stash"
    copy_of_source ignored-own
    add_file ignored-own var/captures/shot.png
    copy_of_source ignored-changed
    echo "changed here" > "$TMPDIR/checkouts/ignored-changed/var/notes"
    copy_of_source ignored-unreadable
    git -C "$TMPDIR/checkouts/ignored-unreadable" branch -qD side
    git -C "$TMPDIR/checkouts/ignored-unreadable" update-ref -d refs/omp/discarded
    git -C "$TMPDIR/checkouts/ignored-unreadable" update-ref -d refs/salvage/old
    copy_of_source ignored-locked
    mkdir "$TMPDIR/checkouts/ignored-locked/var/locked"
    chmod 000 "$TMPDIR/checkouts/ignored-locked/var/locked"
    rebuildable="node_modules/m/i.js web/dist/a.js var/tsgo/b test-results/gate.json test-results/gate/types.log test-results/verify-receipt.json"
    copy_of_source ignored-rebuildable
    copy_of_source ignored-report
    for file in $rebuildable; do
      add_file ignored-rebuildable "$file"
      add_file ignored-report "$file"
    done
    add_file ignored-report test-results/trace.zip

    # Build listing JSON consumed by our stub ovnfs binary.
    jq -n \
      --arg root "$TMPDIR/checkouts" \
      --arg seed_repo "$seed_repo" \
      --arg old_ts "$old_ts" \
      --arg new_ts "$new_ts" \
      --arg stash_source "$stash_source" \
      --arg dropped_source "$dropped_source" \
      --arg keep_source "$keep_source" \
      '{
        checkouts: [
          {name:"clean-old",        id:"ID-OLD",      path:($root+"/clean-old"),        git:true,  touched:$old_ts},
          {name:"clean-recent",     id:"ID-RECENT",   path:($root+"/clean-recent"),     git:true,  touched:$new_ts},
          {name:"dirty-tracked",    id:"ID-TRACKED",  path:($root+"/dirty-tracked"),    git:true,  touched:$old_ts},
          {name:"dirty-untracked",  id:"ID-UNTRACK",  path:($root+"/dirty-untracked"),  git:true,  touched:$old_ts},
          {name:"stashed",          id:"ID-STASH",    path:($root+"/stashed"),          git:true,  touched:$old_ts, source:$stash_source},
          {name:"stash-copied",     id:"ID-COPIED",   path:($root+"/stash-copied"),     git:true,  touched:$old_ts, source:$stash_source},
          {name:"stash-both",       id:"ID-BOTH",     path:($root+"/stash-both"),       git:true,  touched:$old_ts, source:$stash_source},
          {name:"stash-dropped",    id:"ID-DROPPED",  path:($root+"/stash-dropped"),    git:true,  touched:$old_ts, source:$dropped_source},
          {name:"stash-unreadable", id:"ID-NOSOURCE", path:($root+"/stash-unreadable"), git:true,  touched:$old_ts, source:($root+"/gone")},
          {name:"unpushed",         id:"ID-UNPUSHED", path:($root+"/unpushed"),         git:true,  touched:$old_ts},
          {name:"only-origin-head", id:"ID-SYMREF",   path:($root+"/only-origin-head"), git:true,  touched:$old_ts},
          {name:"busy-cwd",         id:"ID-BUSY",     path:($root+"/busy-cwd"),         git:true,  touched:$old_ts},
          {name:"last-mirror",      id:"ID-MIRROR",   path:($root+"/last-mirror"),      git:true,  touched:$old_ts},
          {name:"last-origin",      id:"ID-ORIGIN",   path:($root+"/last-origin"),      git:true,  touched:$old_ts},
          {name:"served-mirror",    id:"ID-SERVED",   path:($root+"/served-mirror"),    git:true,  touched:$old_ts},
          {name:"unasked",          id:"ID-UNASKED",  path:($root+"/unasked"),          git:true,  touched:$old_ts},
          {name:"own-under-origin", id:"ID-OWNORIGIN", path:($root+"/own-under-origin"), git:true, touched:$old_ts, source:$seed_repo},
          {name:"unasked-origin",   id:"ID-UNORIGIN", path:($root+"/unasked-origin"),   git:true,  touched:$old_ts},
          {name:"pair-b",           id:"ID-PAIRB",    path:($root+"/pair-b"),           git:true,  touched:$old_ts, source:$seed_repo},
          {name:"pair-c",           id:"ID-PAIRC",    path:($root+"/pair-c"),           git:true,  touched:$old_ts, source:$seed_repo},
          {name:"refused",          id:"ID-REFUSED",  path:($root+"/refused"),          git:true,  touched:$old_ts},
          {name:"non-git",          id:"ID-NONGIT",   path:($root+"/non-git"),          git:false, touched:$old_ts}
        ],
        snapshots: []
      }
      | .checkouts += [
          ["side-copied", "side-own", "side-unreadable", "save-copied", "save-own",
           "tag-in-other", "ref-own", "ignored-dist-in-var", "tag-own", "other-checkout-ref",
           "stash-broken", "ignored-own",
           "ignored-changed", "ignored-unreadable", "ignored-locked", "ignored-rebuildable",
           "ignored-report"][]
          | {name:., id:("ID-"+.), path:($root+"/"+.), git:true, touched:$old_ts,
             source:(if endswith("-unreadable") then $root+"/gone" else $keep_source end)}
        ]' > "$TMPDIR/ovnfs-list.json"

    cat > "$TMPDIR/bin/ovnfs" <<EOF
    #!${pkgs.runtimeShell}
    set -euo pipefail
    printf 'OVNFS_NO_AUTOSTART=%s argv=%s\n' "\''${OVNFS_NO_AUTOSTART:-}" "\$*" >> "$TMPDIR/ovnfs-calls.log"
    case "\''${1:-}" in
      status)
        if [[ "\''${OVNFS_STUB_DOWN:-0}" == 1 ]]; then exit 1; fi
        echo "daemon stub"
        ;;
      ls)
        cat "$TMPDIR/ovnfs-list.json"
        ;;
      rm)
        for arg in "\$@"; do
          if [[ "\$arg" == --force || "\$arg" == -f ]]; then
            echo "FAIL: --force must never be passed to ovnfs rm" >&2
            exit 99
          fi
        done
        printf '%s\n' "\$*" >> "$TMPDIR/ovnfs-rm.log"
        if [[ "\$*" == *"refused"* ]]; then
          echo "refused by stub" >&2
          exit 1
        fi
        ;;
      prune)
        echo "FAIL: ovnfs prune must never be invoked" >&2
        exit 99
        ;;
      fork)
        name=""
        prev=""
        for arg in "\$@"; do
          if [[ "\$prev" == --name ]]; then name="\$arg"; fi
          prev="\$arg"
        done
        dest="$TMPDIR/session-checkout-\$name"
        printf '%s\n' "\$dest"
        ;;
      *)
        echo "unexpected ovnfs subcommand: \$*" >&2
        exit 64
        ;;
    esac
    EOF
    chmod +x "$TMPDIR/bin/ovnfs"

    # Validation errors.
    for bad in "--min-age-hours -1" "--min-age-hours abc" "--unknown-flag"; do
      set +e
      # shellcheck disable=SC2086
      PATH="$TMPDIR/bin:$PATH" atyrode ovnfs clean $bad >/dev/null 2>&1
      rc=$?
      set -e
      test "$rc" = 64 || { echo "FAIL: expected exit 64 for '$bad', got $rc" >&2; exit 1; }
    done

    # Daemon-down path: must check OVNFS_NO_AUTOSTART=1 status and exit 0 without calling ls/rm.
    : > "$TMPDIR/ovnfs-calls.log"
    OVNFS_STUB_DOWN=1 PATH="$TMPDIR/bin:$PATH" atyrode ovnfs clean >/dev/null 2>"$TMPDIR/down.err"
    grep -qxF 'OVNFS_NO_AUTOSTART=1 argv=status' "$TMPDIR/ovnfs-calls.log" \
      || { echo "FAIL: daemon-down must only probe OVNFS_NO_AUTOSTART=1 status: $(cat "$TMPDIR/ovnfs-calls.log")" >&2; exit 1; }

    # Record .git/index mtime before dry-run to prove GIT_OPTIONAL_LOCKS=0 leaves it untouched.
    python3 -c 'import os,sys; os.utime(sys.argv[1], (1609459200, 1609459200))' "$TMPDIR/checkouts/clean-old/.git/index"
    index_mtime_before="$(python3 -c 'import os,sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$TMPDIR/checkouts/clean-old/.git/index")"

    # Keep a live process inside busy-cwd.
    (cd "$TMPDIR/checkouts/busy-cwd" && exec sleep 30) &
    busy_pid=$!
    sleep 0.1

    # Dry-run: never invokes ovnfs rm.
    : > "$TMPDIR/ovnfs-rm.log"
    PATH="$TMPDIR/bin:$PATH" atyrode ovnfs clean --dry-run >"$TMPDIR/dry.out" 2>"$TMPDIR/dry.err"
    test ! -s "$TMPDIR/ovnfs-rm.log" \
      || { echo "FAIL: dry-run must not call ovnfs rm: $(cat "$TMPDIR/ovnfs-rm.log")" >&2; exit 1; }
    grep -qxF 'would remove clean-old (id=ID-OLD touched='"$old_ts"')' "$TMPDIR/dry.out" \
      || { echo "FAIL: clean-old missing from dry-run: $(cat "$TMPDIR/dry.out")" >&2; exit 1; }
    grep -qxF 'skip clean-recent: recent' "$TMPDIR/dry.out"
    grep -qxF 'skip dirty-tracked: dirty' "$TMPDIR/dry.out"
    grep -qxF 'skip dirty-untracked: dirty' "$TMPDIR/dry.out"
    grep -qxF 'skip stashed: stash' "$TMPDIR/dry.out"
    grep -qxF 'would remove stash-copied (id=ID-COPIED touched='"$old_ts"')' "$TMPDIR/dry.out" \
      || { echo "FAIL: copied stash must not keep a checkout: $(cat "$TMPDIR/dry.out")" >&2; exit 1; }
    grep -qxF 'skip stash-both: stash' "$TMPDIR/dry.out"
    grep -qxF 'skip stash-dropped: stash' "$TMPDIR/dry.out"
    grep -qxF 'skip stash-unreadable: stash' "$TMPDIR/dry.out"
    for verdict in \
      'would remove side-copied (' \
      'skip side-own: unpushed-branch' \
      'skip side-unreadable: unpushed-branch' \
      'skip tag-own: unpushed-branch' \
      'skip other-checkout-ref: unpushed-branch' \
      'skip stash-broken: stash' \
      'would remove save-copied (' \
      'skip save-own: discarded-saves' \
      'skip tag-in-other: unpushed-branch' \
      'skip ref-own: unpushed-branch' \
      'skip ignored-dist-in-var: own ignored files (1 files, 4B)' \
      'would remove ignored-rebuildable (' \
      'skip ignored-own: own ignored files (1 files, 4B)' \
      'skip ignored-changed: own ignored files (1 files, 13B)' \
      'skip ignored-report: own ignored files (1 files, 4B)' \
      'skip ignored-unreadable: own ignored files (2 files, 7B)' \
      'skip ignored-locked: ignored-unknown'; do
      grep -qF "$verdict" "$TMPDIR/dry.out" \
        || { echo "FAIL: expected '$verdict': $(cat "$TMPDIR/dry.out")" >&2; exit 1; }
    done
    grep -qxF 'skip unpushed: unpushed' "$TMPDIR/dry.out"
    grep -qxF 'skip only-origin-head: unpushed' "$TMPDIR/dry.out"
    grep -qxF 'skip busy-cwd: busy' "$TMPDIR/dry.out"
    grep -qxF 'skip non-git: non-git' "$TMPDIR/dry.out"
    for name in last-mirror last-origin; do
      grep -q "^skip $name: last copies (1 commits: [0-9a-f]\{40\})$" "$TMPDIR/dry.out" \
        || { echo "FAIL: $name: $(cat "$TMPDIR/dry.out")" >&2; exit 1; }
    done
    grep -q '^would remove served-mirror ' "$TMPDIR/dry.out" \
      || { echo "FAIL: served-mirror: $(cat "$TMPDIR/dry.out")" >&2; exit 1; }
    for name in unasked unasked-origin; do
      grep -q "^skip $name: remote-unknown" "$TMPDIR/dry.out" \
        || { echo "FAIL: $name: $(cat "$TMPDIR/dry.out")" >&2; exit 1; }
    done
    grep -q "^skip own-under-origin: last copies (1 commits: $own)$" "$TMPDIR/dry.out" \
      || { echo "FAIL: own-under-origin: $(cat "$TMPDIR/dry.out")" >&2; exit 1; }
    for name in pair-b pair-c; do
      grep -q "^skip $name: last copies (1 commits: $pair)$" "$TMPDIR/dry.out" \
        || { echo "FAIL: $name: $(cat "$TMPDIR/dry.out")" >&2; exit 1; }
    done

    index_mtime_after="$(python3 -c 'import os,sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$TMPDIR/checkouts/clean-old/.git/index")"
    test "$index_mtime_before" = "$index_mtime_after" \
      || { echo "FAIL: git index mtime changed ($index_mtime_before -> $index_mtime_after)" >&2; exit 1; }

    # Real run: removes only clean-old and stash-copied with --if-id and --if-touched, refuses `refused` without --force.
    : > "$TMPDIR/ovnfs-rm.log"
    PATH="$TMPDIR/bin:$PATH" atyrode ovnfs clean >"$TMPDIR/run.out" 2>"$TMPDIR/run.err"
    grep -qxF 'removed clean-old' "$TMPDIR/run.out" \
      || { echo "FAIL: expected clean-old removed: $(cat "$TMPDIR/run.out")" >&2; exit 1; }
    grep -qxF 'removed stash-copied' "$TMPDIR/run.out" \
      || { echo "FAIL: expected stash-copied removed: $(cat "$TMPDIR/run.out")" >&2; exit 1; }
    grep -qxF 'skip refused: rm-refused' "$TMPDIR/run.out" \
      || { echo "FAIL: expected refused skipped as rm-refused: $(cat "$TMPDIR/run.out")" >&2; exit 1; }
    grep -qxF 'rm --if-id ID-OLD --if-touched '"$old_ts"' -- clean-old' "$TMPDIR/ovnfs-rm.log" \
      || { echo "FAIL: unexpected rm argv: $(cat "$TMPDIR/ovnfs-rm.log")" >&2; exit 1; }
    grep -q -- '-- served-mirror$' "$TMPDIR/ovnfs-rm.log"
    ! grep -qE -- '-- (last-mirror|last-origin|unasked|unasked-origin|pair-b|pair-c|own-under-origin)$' "$TMPDIR/ovnfs-rm.log"
    test "$(wc -l < "$TMPDIR/ovnfs-rm.log")" = 7 \
      || { echo "FAIL: unexpected number of rm calls: $(cat "$TMPDIR/ovnfs-rm.log")" >&2; exit 1; }

    kill "$busy_pid" 2>/dev/null || true
    wait "$busy_pid" 2>/dev/null || true

    # A private copy left broken by a killed run is made again.
    for cache in "$HOME"/.cache/atyrode/ovnfs-remote/*.git; do
      rm "$cache/HEAD"
      : > "$cache/packed-refs.lock"
    done
    PATH="$TMPDIR/bin:$PATH" atyrode ovnfs clean --dry-run >"$TMPDIR/healed.out" 2>"$TMPDIR/healed.err"
    grep -q '^would remove served-mirror ' "$TMPDIR/healed.out" \
      || { echo "FAIL: broken copy not healed: $(cat "$TMPDIR/healed.out")" >&2; exit 1; }

    # A branch written while the origin is fetched keeps the checkout. git runs
    # this hook for the fetch of an empty private copy.
    make_checkout "$TMPDIR/checkouts/late"
    served="$(stray late)"
    git -C "$TMPDIR/checkouts/late" push -q origin "$served:refs/pull/8/head" 2>/dev/null
    git -C "$TMPDIR/checkouts/late" update-ref refs/remotes/ovnfs/gone/HEAD "$served"
    cat > "$TMPDIR/late-hook" <<EOF
    #!${pkgs.runtimeShell}
    (
      unset GIT_DIR GIT_OBJECT_DIRECTORY GIT_QUARANTINE_PATH
      cd "$TMPDIR/checkouts/late"
      git update-ref refs/heads/late "\$(git commit-tree -p HEAD -m late 'HEAD^{tree}')"
    ) >/dev/null 2>&1
    exec "\$@"
    EOF
    chmod +x "$TMPDIR/late-hook"
    git config --global uploadpack.packObjectsHook "$TMPDIR/late-hook"
    jq -n --arg path "$TMPDIR/checkouts/late" --arg ts "$old_ts" \
      '{checkouts:[{name:"late", id:"ID-LATE", path:$path, git:true, touched:$ts}], snapshots:[]}' \
      > "$TMPDIR/ovnfs-list.json"
    rm -rf "$HOME/.cache/atyrode/ovnfs-remote"
    : > "$TMPDIR/ovnfs-rm.log"
    PATH="$TMPDIR/bin:$PATH" atyrode ovnfs clean >"$TMPDIR/late.out" 2>"$TMPDIR/late.err"
    git config --global --unset uploadpack.packObjectsHook
    git -C "$TMPDIR/checkouts/late" rev-parse -q --verify refs/heads/late >/dev/null \
      || { echo "FAIL: the hook did not run" >&2; exit 1; }
    test ! -s "$TMPDIR/ovnfs-rm.log" \
      || { echo "FAIL: removed a branch written during the fetch: $(cat "$TMPDIR/late.out")" >&2; exit 1; }

    # Session lifecycle tests: PATH restoration, exit-code propagation, and safe exit cleanup.
    # Place a fake `git` in user-bin that delegates to real git so session's git calls work
    # AND omp can verify its PATH starts with user-bin (not gitMinimal).
    cat > "$TMPDIR/user-bin/git" <<EOF
    #!${pkgs.runtimeShell}
    exec ${pkgs.git}/bin/git "\$@"
    EOF
    chmod +x "$TMPDIR/user-bin/git"

    cat > "$TMPDIR/bin/omp" <<EOF
    #!${pkgs.runtimeShell}
    printf '%s\n' "\$PATH" > "$TMPDIR/omp-path.txt"
    printf '%s\n' "\$PWD" > "$TMPDIR/omp-pwd.txt"
    case "\''${TEST_OMP_MODE:-clean}" in
      dirty) echo "wip" > dirty.txt ;;
      unpushed)
        echo "commit" > c.txt
        git add c.txt
        git commit -m "unpushed" >/dev/null
        ;;
      lastcopy)
        git update-ref refs/remotes/ovnfs/gone/HEAD "\$(git commit-tree -p HEAD -m mirrored 'HEAD^{tree}')"
        ;;
      busy)
        sleep 30 &
        echo "\$!" > "$TMPDIR/omp-bg.pid"
        ;;
      fail) exit 42 ;;
      HUP | TERM | KILL) kill -s "\$TEST_OMP_MODE" "\$\$" ;;
      # What OMP's own handler does with SIGTERM.
      caught) exit 143 ;;
      wrapper) kill -s TERM "\$PPID" ;;
    esac
    exit 0
    EOF
    chmod +x "$TMPDIR/bin/omp"

    run_session_case() {
      local name="$1" mode="$2" expected_rc="$3"
      local dest="$TMPDIR/session-checkout-$name"
      make_checkout "$dest"
      # The session forks the day's template of the source folder.
      local template="tpl-seed-$(date -u +%Y%m%d)"
      if [[ ! -d "$TMPDIR/$template" ]]; then
        make_checkout "$TMPDIR/$template"
        git -C "$TMPDIR/$template" checkout -q --detach origin/main
      fi
      local records="$HOME/.local/state/atyrode/ovnfs-templates"
      mkdir -p "$records"
      echo "ID-TPL $(git -C "$TMPDIR/$template" rev-parse HEAD) $new_ts" > "$records/$template"
      jq -n --arg name "$name" --arg id "ID-$name" --arg path "$dest" --arg ts "$new_ts" \
        --arg template "$template" --arg tpl_path "$TMPDIR/$template" --arg source "$seed_repo" \
        '{checkouts:[
          {name:$name, id:$id, path:$path, git:true, touched:$ts},
          {name:$template, id:"ID-TPL", path:$tpl_path, source:$source, git:true, created:$ts, touched:$ts}
        ], snapshots:[]}' \
        > "$TMPDIR/ovnfs-list.json"
      : > "$TMPDIR/ovnfs-rm.log"
      set +e
      TEST_OMP_MODE="$mode" PATH="$TMPDIR/user-bin:$TMPDIR/bin:$PATH" \
        atyrode session "$name" --origin "$origin_url" --repo "$seed_repo" >"$TMPDIR/sess-$name.out" 2>"$TMPDIR/sess-$name.err"
      local rc=$?
      set -e
      test "$rc" = "$expected_rc" \
        || { echo "FAIL: session $name exited $rc, expected $expected_rc: $(cat "$TMPDIR/sess-$name.err")" >&2; exit 1; }
    }

    # Clean session: removes checkout with --if-id / --if-touched and restores PATH.
    run_session_case sess-clean clean 0
    grep -qxF 'rm --if-id ID-sess-clean --if-touched '"$new_ts"' -- sess-clean' "$TMPDIR/ovnfs-rm.log" \
      || { echo "FAIL: clean session did not remove checkout: $(cat "$TMPDIR/ovnfs-rm.log")" >&2; exit 1; }
    case "$(cat "$TMPDIR/omp-path.txt")" in
      "$TMPDIR/user-bin:"*) ;;
      *) echo "FAIL: omp did not inherit original PATH: $(cat "$TMPDIR/omp-path.txt")" >&2; exit 1 ;;
    esac
    ! grep -q 'git-minimal' "$TMPDIR/omp-path.txt" \
      || { echo "FAIL: omp inherited gitMinimal in PATH: $(cat "$TMPDIR/omp-path.txt")" >&2; exit 1; }

    # OMP did not end by itself, or failed: the clean checkout is kept, the exit
    # status preserved and the way back printed.
    for end in fail:42 HUP:129 TERM:143 KILL:137 caught:143 wrapper:0; do
      mode="''${end%:*}"
      run_session_case "sess-$mode" "$mode" "''${end#*:}"
      test ! -s "$TMPDIR/ovnfs-rm.log" \
        || { echo "FAIL: $mode removed the checkout: $(cat "$TMPDIR/ovnfs-rm.log")" >&2; exit 1; }
      grep -qF "cd $TMPDIR/session-checkout-sess-$mode && omp --continue" "$TMPDIR/sess-sess-$mode.err" "$TMPDIR/sess-sess-$mode.out" \
        || { echo "FAIL: $mode did not say how to go back: $(cat "$TMPDIR/sess-sess-$mode.err")" >&2; exit 1; }
    done

    # Dirty session: kept.
    run_session_case sess-dirty dirty 0
    test ! -s "$TMPDIR/ovnfs-rm.log" \
      || { echo "FAIL: dirty session checkout was removed: $(cat "$TMPDIR/ovnfs-rm.log")" >&2; exit 1; }

    # Unpushed session: kept.
    run_session_case sess-unpushed unpushed 0
    test ! -s "$TMPDIR/ovnfs-rm.log" \
      || { echo "FAIL: unpushed session checkout was removed: $(cat "$TMPDIR/ovnfs-rm.log")" >&2; exit 1; }

    # Busy session: kept.
    # The cleanup on exit judges copied names as clean does.
    run_session_case sess-last lastcopy 0
    test ! -s "$TMPDIR/ovnfs-rm.log" \
      || { echo "FAIL: a session removed the last copy: $(cat "$TMPDIR/ovnfs-rm.log")" >&2; exit 1; }
    grep -q 'last copies' "$TMPDIR/sess-sess-last.err" \
      || { echo "FAIL: the session did not name it: $(cat "$TMPDIR/sess-sess-last.err")" >&2; exit 1; }

    run_session_case sess-busy busy 0
    bg_pid="$(cat "$TMPDIR/omp-bg.pid")"
    kill "$bg_pid" 2>/dev/null || true
    wait "$bg_pid" 2>/dev/null || true
    test ! -s "$TMPDIR/ovnfs-rm.log" \
      || { echo "FAIL: busy session checkout was removed: $(cat "$TMPDIR/ovnfs-rm.log")" >&2; exit 1; }

    chmod 700 "$TMPDIR/checkouts/ignored-locked/var/locked"
    mkdir "$out"
  ''
