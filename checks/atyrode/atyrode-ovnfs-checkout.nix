# `atyrode ovnfs checkout` against real Git repositories and a stand-in daemon
# (fake-ovnfs.py): the template it forks, when it refuses one, what it removes.
# That forks share the daemon's memory is ovnfs's own behaviour and needs a
# mount, so it is not checked here.
{ atyrode, pkgs }:

pkgs.runCommand "check-atyrode-ovnfs-checkout"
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
    export HOME="$TMPDIR/home" FAKE_OVNFS="$TMPDIR/ovnfs"
    mkdir -p "$HOME" "$FAKE_OVNFS/co" "$TMPDIR/bin"
    cat > "$TMPDIR/bin/ovnfs" <<EOF
    #!${pkgs.runtimeShell}
    exec ${pkgs.python3.interpreter} ${./fake-ovnfs.py} "\$@"
    EOF
    chmod +x "$TMPDIR/bin/ovnfs"
    export PATH="$TMPDIR/bin:$PATH"
    git config --global user.name Test
    git config --global user.email test@example.invalid
    git config --global init.defaultBranch main

    origin="$TMPDIR/origin.git"
    url="file://$origin"
    git init -q --bare "$origin"
    git clone -q "$url" "$TMPDIR/app" 2>/dev/null
    printf 'node_modules/\nlocal.env\n' > "$TMPDIR/app/.gitignore"
    git -C "$TMPDIR/app" add .gitignore
    git -C "$TMPDIR/app" commit -qm one
    git -C "$TMPDIR/app" push -qu origin main 2>/dev/null
    git -C "$TMPDIR/app" remote set-head origin main
    # The folder stays behind: the default branch moves on origin only.
    git clone -q "$url" "$TMPDIR/writer"
    push() {
      echo "$1" >> "$TMPDIR/writer/log"
      git -C "$TMPDIR/writer" add log
      git -C "$TMPDIR/writer" commit -qm "$1"
      git -C "$TMPDIR/writer" push -q origin main 2>/dev/null
    }
    push two

    today="$(date -u +%Y%m%d)"
    tpl="tpl-app-$today"
    checkout() { atyrode ovnfs checkout "$@" --origin "$url" --repo "$TMPDIR/app" 2>"$TMPDIR/err"; }
    fail() { echo "FAIL: $1" >&2; cat "$TMPDIR/err" "$FAKE_OVNFS/calls.log" >&2; exit 1; }
    names() { ovnfs ls --json | jq -r '[.checkouts[].name] | sort | join(" ")'; }
    tip() { git -C "$TMPDIR/writer" rev-parse HEAD; }

    # Two callers at once: one template, two forks.
    checkout first --branch topic > "$TMPDIR/first" &
    a=$!
    checkout second > "$TMPDIR/second" &
    b=$!
    wait $a || fail 'first concurrent caller'
    wait $b || fail 'second concurrent caller'
    test "$(names)" = "first second $tpl" || fail "one template expected: $(names)"
    first="$(cat "$TMPDIR/first")" second="$(cat "$TMPDIR/second")"
    test "$(git -C "$first" symbolic-ref --short HEAD)" = topic || fail 'first is not on its branch'
    test "$(git -C "$first" rev-parse HEAD)" = "$(tip)" || fail 'first is not at the default branch'
    ! git -C "$second" symbolic-ref -q HEAD >/dev/null || fail 'second is not detached'

    # The template stays where it was; a later checkout still gets the new tip.
    push three
    later="$(checkout later)" || fail 'later checkout'
    test "$(git -C "$later" rev-parse HEAD)" = "$(tip)" || fail 'later is not at the fetched tip'
    test "$(git -C "$FAKE_OVNFS/co/$tpl" rev-parse HEAD)" != "$(tip)" || fail 'the template moved'
    test "$(grep -c '^new ' "$FAKE_OVNFS/calls.log")" -ge 1
    ! grep -q '^new .*--name \(first\|second\|later\)' "$FAKE_OVNFS/calls.log" || fail 'a checkout was not a fork'

    # A changed template is not forked and, being someone's work, stays and is named.
    echo stray > "$FAKE_OVNFS/co/$tpl/stray"
    jq --arg name "$tpl" '(.checkouts[] | select(.name == $name)).touched = "2099-01-01T00:00:00Z"' \
      "$FAKE_OVNFS/state.json" > "$TMPDIR/state" && cp "$TMPDIR/state" "$FAKE_OVNFS/state.json"
    third="$(checkout third)" || fail 'checkout beside a changed template'
    test ! -e "$third/stray" || fail 'a fork carries what was written in the template'
    grep -q "$tpl (it was written since it was made)" "$TMPDIR/err" || fail 'the changed template was not named'
    test "$(names)" = "first later second third $tpl $tpl-2" || fail "one new template expected: $(names)"

    # A ref written into a template moves neither HEAD nor touched.
    own="$(git -C "$FAKE_OVNFS/co/$tpl-2" commit-tree -m stray -p HEAD 'HEAD^{tree}')"
    git -C "$FAKE_OVNFS/co/$tpl-2" update-ref refs/tags/stray "$own"
    fourth="$(checkout fourth)" || fail 'checkout beside a template with a stray tag'
    ! git -C "$fourth" rev-parse -q --verify refs/tags/stray >/dev/null || fail 'a fork carries a stray ref'

    # A capture finished long after it was created is still forked.
    ovnfs rm -- "$tpl-2"
    created="$(grep -c '^new ' "$FAKE_OVNFS/calls.log")"
    FAKE_OVNFS_FINISHED=2099-01-01T00:00:00Z checkout slow >/dev/null || fail 'checkout from a slow capture'
    FAKE_OVNFS_FINISHED=2099-01-01T00:00:00Z checkout slower >/dev/null || fail 'second checkout from a slow capture'
    test "$(grep -c '^new ' "$FAKE_OVNFS/calls.log")" = $((created + 1)) || fail 'a slow template was not forked'

    # A template that is never clean is kept, named, and no further one is made:
    # the checkouts open on captures of their own.
    ovnfs rm -- "$tpl-2"
    created="$(grep -c '^new ' "$FAKE_OVNFS/calls.log")"
    own_capture="$(FAKE_OVNFS_UNCLEAN=1 checkout unclean)" || fail 'a bad template stopped the checkout'
    test "$(git -C "$own_capture" rev-parse HEAD)" = "$(tip)" || fail 'the fallback is not at the tip'
    test "$(grep -c '^new ' "$FAKE_OVNFS/calls.log")" = $((created + 2)) || fail 'more than one template was made'
    grep -q "$tpl-2 (it is not a clean checkout)" "$TMPDIR/err" || fail 'the template was not named'
    FAKE_OVNFS_UNCLEAN=1 checkout unclean-again >/dev/null || fail 'second checkout beside a bad template'
    test "$(grep -c '^new ' "$FAKE_OVNFS/calls.log")" = $((created + 3)) || fail 'another template was made'
    rm "$FAKE_OVNFS/co/$tpl-2/stray"
    ovnfs rm -- "$tpl-2"

    # Refusals leave nothing behind.
    before="$(names)"
    ! checkout tpl-mine || fail 'a template name was accepted'
    ! checkout other --branch main || fail 'an existing branch was accepted'
    ! checkout first || fail 'a taken name was accepted'
    ! atyrode ovnfs checkout other --origin file:///elsewhere --repo "$TMPDIR/app" 2>"$TMPDIR/err" || fail 'a wrong origin was accepted'
    test "$(names)" = "$before" || fail "a refusal changed checkouts: $(names)"

    # Earlier days' templates go by themselves, with the snapshots nothing sits
    # on; a written one, another folder's and today's stay.
    jq --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg source "$TMPDIR/app" '
      .checkouts += [
        {name:"tpl-app-20200101", id:"ID-OLD", path:"/absent", source:$source, git:true, created:$now, touched:$now},
        {name:"tpl-app-20200102", id:"ID-WRITTEN", path:"/absent", source:$source, git:true, created:"2020-01-02T00:00:00Z", touched:$now},
        {name:"tpl-app-20200103", id:"ID-ELSE", path:"/absent", source:"/else", git:true, created:$now, touched:$now}
      ] | .snapshots += [
        {id:"s-free", checkout:"tpl-app-20200101", created:$now, orphan:true},
        {id:"s-under", checkout:"tpl-app-20200104", created:$now, orphan:true, dependent_snapshots:["s-over"]},
        {id:"s-over", checkout:"tpl-app-20200104", created:$now, orphan:true},
        {id:"s-used", checkout:"tpl-app-20200105", created:$now, orphan:true, dependent_checkouts:["first"]},
        {id:"s-other", checkout:"tpl-web-20200101", created:$now, orphan:true}
      ]' "$FAKE_OVNFS/state.json" > "$TMPDIR/state" && cp "$TMPDIR/state" "$FAKE_OVNFS/state.json"
    records="$HOME/.local/state/atyrode/ovnfs-templates"
    mkdir -p "$records"
    stamp="$(jq -r '.checkouts[] | select(.id == "ID-OLD").touched' "$FAKE_OVNFS/state.json")"
    echo "ID-OLD 0 $stamp" > "$records/tpl-app-20200101"
    echo "ID-WRITTEN 0 2020-01-02T00:00:00Z" > "$records/tpl-app-20200102"
    echo "ID-ELSE 0 $stamp" > "$records/tpl-app-20200103"
    # ID-OLD is a clean copy; ID-LAST holds the last copy of a commit under a mirror.
    for dir in gone last; do
      git clone -q "$url" "$FAKE_OVNFS/$dir"
      git -C "$FAKE_OVNFS/$dir" checkout -q --detach
    done
    git -C "$FAKE_OVNFS/last" update-ref refs/remotes/ovnfs/gone/HEAD \
      "$(git -C "$FAKE_OVNFS/last" commit-tree -m only -p HEAD 'HEAD^{tree}')"
    echo "ID-LAST 0 $stamp" > "$records/tpl-app-20200106"
    jq --arg gone "$FAKE_OVNFS/gone" --arg last "$FAKE_OVNFS/last" --arg now "$stamp" --arg source "$TMPDIR/app" '
      (.checkouts[] | select(.id == "ID-OLD")).path = $gone
      | .checkouts += [{name:"tpl-app-20200106", id:"ID-LAST", path:$last, source:$source, git:true, created:$now, touched:$now}]
    ' "$FAKE_OVNFS/state.json" > "$TMPDIR/state" && cp "$TMPDIR/state" "$FAKE_OVNFS/state.json"
    checkout fifth >/dev/null || fail 'checkout with old templates about'
    left="$(names)"
    [[ " $left " != *" tpl-app-20200101 "* ]] || fail "an old template stayed: $left"
    [[ " $left " == *" tpl-app-20200102 tpl-app-20200103 tpl-app-20200106 "* && " $left " == *" $tpl "* ]] || fail "a template was lost: $left"
    test "$(jq -r '[.snapshots[].id | select(startswith("s-"))] | sort | join(" ")' "$FAKE_OVNFS/state.json")" = 's-other s-used' \
      || fail "snapshots: $(jq -c .snapshots "$FAKE_OVNFS/state.json")"

    # Clean keeps today's templates and judges a fork against the folder, also
    # once its template is gone: a stash, a discarded save, a side branch and an
    # ignored file the folder holds came with the copy.
    git -C "$TMPDIR/app" switch -qc side
    echo side >> "$TMPDIR/app/.gitignore"
    git -C "$TMPDIR/app" commit -qam side
    git -C "$TMPDIR/app" switch -q main
    echo wip >> "$TMPDIR/app/.gitignore"
    git -C "$TMPDIR/app" stash push -qm wip
    git -C "$TMPDIR/app" update-ref --create-reflog refs/omp/discarded stash@{0}
    echo key=1 > "$TMPDIR/app/local.env"
    fork="$(checkout sixth)" || fail 'sixth'
    for ref in refs/stash refs/omp/discarded; do
      git -C "$fork" fetch -q "$TMPDIR/app" "+$ref:$ref"
      git -C "$fork" update-ref --create-reflog "$ref" "$(git -C "$TMPDIR/app" rev-parse "$ref")" 2>/dev/null || true
    done
    git -C "$fork" fetch -q "$TMPDIR/app" +refs/heads/side:refs/heads/side
    cp -p "$TMPDIR/app/local.env" "$fork/local.env"
    # Clean reads only what these name.
    atyrode ovnfs clean --dry-run --min-age-hours 0 >"$TMPDIR/clean" 2>"$TMPDIR/err" || fail 'clean'
    grep -q "^would remove sixth " "$TMPDIR/clean" || fail "a fork was not removable: $(cat "$TMPDIR/clean")"
    grep -qxF "skip $tpl: template" "$TMPDIR/clean" || fail "today's template: $(cat "$TMPDIR/clean")"
    used="$(sed -n 's/^fork \(tpl-[^ ]*\) --name sixth$/\1/p' "$FAKE_OVNFS/calls.log")"
    ovnfs rm -- "$used" 2>/dev/null || fail 'remove the template'
    atyrode ovnfs clean --dry-run --min-age-hours 0 >"$TMPDIR/clean" 2>"$TMPDIR/err" || fail 'clean'
    grep -q "^would remove sixth " "$TMPDIR/clean" || fail "removing the template kept the fork: $(cat "$TMPDIR/clean")"

    mkdir "$out"
  ''
