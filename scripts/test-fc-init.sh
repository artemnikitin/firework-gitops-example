#!/usr/bin/env bash

# Regression checks for fc-init selection (scripts/fc-init.sh) and the
# committed-value checks in scripts/build-images.sh.
#
# Every form must resolve to the expected commit with both a 7-character and a
# full SHA; other lengths, an ambiguous or unpublished short SHA, and a
# mismatched main@ or pr-<N>@ must fail; a release that is not published must
# fail clearly; a downloaded build must match its SHA256SUMS; and a moving
# form must not be committable.
#
# Runs against a fake registry and a fake GitHub API: `oras` and `curl` are
# stubbed on PATH, so no network access is needed.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

WORKDIR="$(mktemp -d)"
trap 'rm -r -- "$WORKDIR"' EXIT

REGISTRY="$WORKDIR/registry"
GITHUB="$WORKDIR/github"
mkdir -p "$WORKDIR/bin" "$REGISTRY/files" "$GITHUB"

cat >"$WORKDIR/bin/oras" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ -n "${FAKE_REGISTRY_DOWN:-}" ]; then
    echo "Error: dial tcp: connection refused" >&2
    exit 1
fi
case "$1" in
    manifest)
        tag="${3##*:}"
        if [ -f "$FAKE_REGISTRY/$tag.json" ]; then
            cat "$FAKE_REGISTRY/$tag.json"
        else
            echo "Error: $3: not found" >&2
            exit 1
        fi
        ;;
    repo)
        for f in "$FAKE_REGISTRY"/*.json; do
            basename "$f" .json
        done
        ;;
    pull)
        # oras pull --output <dir> <ref>
        tag="${4##*:}"
        cp "$FAKE_REGISTRY/files/$tag"/* "$3"/
        ;;
    *)
        echo "unexpected oras call: $*" >&2
        exit 1
        ;;
esac
EOF

cat >"$WORKDIR/bin/curl" <<'EOF'
#!/usr/bin/env bash
url="${*: -1}"
path="${url#https://api.github.com/}"
file="$FAKE_GITHUB/$(printf '%s' "$path" | tr '/' '_').json"
if [ -f "$file" ]; then
    cat "$file"
else
    echo "curl: (22) The requested URL returned error: 404" >&2
    exit 22
fi
EOF
chmod +x "$WORKDIR/bin/oras" "$WORKDIR/bin/curl"

export PATH="$WORKDIR/bin:$PATH"
export FAKE_REGISTRY="$REGISTRY" FAKE_GITHUB="$GITHUB"
unset GITHUB_ACTIONS GH_TOKEN GITHUB_TOKEN FC_INIT_REF FC_INIT_BIN FC_INIT_VERSION

# publish <sha> [pr]: a published build of <sha>, optionally recorded as a
# build of PR <pr>.
publish() {
    local sha="$1" pr="${2:-}" dir="$REGISTRY/files/sha-$1"
    mkdir -p "$dir"
    printf 'amd64 %s\n' "$sha" >"$dir/fc-init-linux-amd64"
    printf 'arm64 %s\n' "$sha" >"$dir/fc-init-linux-arm64"
    (cd "$dir" && shasum -a 256 fc-init-linux-amd64 fc-init-linux-arm64 >SHA256SUMS)
    jq -n --arg sha "$sha" --arg pr "$pr" '{
        annotations: ({
            "org.opencontainers.image.revision": $sha,
            "org.opencontainers.image.source": "https://github.com/artemnikitin/firework"
        } + (if $pr == "" then {} else {"io.github.artemnikitin.firework.pr": $pr} end))
    }' >"$REGISTRY/sha-$sha.json"
}

# tag <tag> <sha>: point a moving or release tag at a published build.
tag() {
    cp "$REGISTRY/sha-$2.json" "$REGISTRY/$1.json"
    mkdir -p "$REGISTRY/files/$1"
    cp "$REGISTRY/files/sha-$2"/* "$REGISTRY/files/$1"/
}

github() {
    printf '%s\n' "$2" >"$GITHUB/$(printf '%s' "$1" | tr '/' '_').json"
}

MAIN_OLD=1111111aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
MAIN_NEW=2222222bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
PR_SHA=3333333ccccccccccccccccccccccccccccccccc
TWIN_A=4444444ddddddddddddddddddddddddddddddddd
TWIN_B=4444444eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
CLOSED_SHA=5555555fffffffffffffffffffffffffffffffff
UNPUBLISHED=6666666aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

publish "$MAIN_OLD"
publish "$MAIN_NEW"
publish "$PR_SHA" 12
publish "$TWIN_A"
publish "$TWIN_B"
publish "$CLOSED_SHA" 13
tag main "$MAIN_NEW"
tag pr-12 "$PR_SHA"
tag v1.0.0 "$MAIN_OLD"

repo="repos/artemnikitin/firework"
github "$repo/compare/$MAIN_OLD...main" '{"status": "ahead"}'
github "$repo/compare/$MAIN_NEW...main" '{"status": "identical"}'
github "$repo/compare/$PR_SHA...main" '{"status": "diverged"}'
github "$repo/pulls/12" '{"state": "closed", "merged": true}'
github "$repo/pulls/13" '{"state": "closed", "merged": false}'

FAILURES=0

print_indented() {
    while IFS= read -r line; do
        printf '    %s\n' "$line"
    done <<<"$1"
}

# lib <command...>: run a command with scripts/fc-init.sh loaded.
lib() {
    (
        # shellcheck source=scripts/fc-init.sh
        source "$REPO_ROOT/scripts/fc-init.sh"
        FC_INIT_RUN_DIR=""
        fc_init_init
        trap fc_init_cleanup EXIT
        "$@"
    )
}

# expect <desc> <expected output|FAIL> <expected text in output or ""> <command...>
expect() {
    local desc="$1" expected="$2" contains="$3"
    shift 3
    local output status=0
    output="$("$@" 2>&1)" || status=$?

    if [ "$expected" = "FAIL" ]; then
        if [ "$status" -eq 0 ]; then
            echo "FAIL: $desc: expected a non-zero exit, got 0"
            print_indented "$output"
            FAILURES=$((FAILURES + 1))
            return
        fi
    elif [ "$status" -ne 0 ]; then
        echo "FAIL: $desc: exit $status"
        print_indented "$output"
        FAILURES=$((FAILURES + 1))
        return
    elif [ "$(printf '%s\n' "$output" | tail -n 1)" != "$expected" ]; then
        echo "FAIL: $desc: expected '$expected'"
        print_indented "$output"
        FAILURES=$((FAILURES + 1))
        return
    fi

    if [ -n "$contains" ] && [[ "$output" != *"$contains"* ]]; then
        echo "FAIL: $desc: output does not mention '$contains'"
        print_indented "$output"
        FAILURES=$((FAILURES + 1))
        return
    fi
    echo "ok: $desc"
}

# Resolution of every form.
expect "main resolves to the main tag" "$MAIN_NEW" "" lib fc_init_resolve main
expect "main@<short> on main" "$MAIN_OLD" "" lib fc_init_resolve "main@${MAIN_OLD:0:7}"
expect "main@<full> on main" "$MAIN_NEW" "" lib fc_init_resolve "main@$MAIN_NEW"
expect "main@<short> accepts upper case" "$MAIN_OLD" "" lib fc_init_resolve "main@$(printf '%s' "${MAIN_OLD:0:7}" | tr 'a-f' 'A-F')"
expect "main@ of a commit not on main fails" FAIL "not on Firework main" lib fc_init_resolve "main@${PR_SHA:0:7}"
expect "pr-<N> resolves to the PR tag" "$PR_SHA" "" lib fc_init_resolve pr-12
expect "pr-<N>@<short> of that PR" "$PR_SHA" "" lib fc_init_resolve "pr-12@${PR_SHA:0:7}"
expect "pr-<N>@<full> of that PR" "$PR_SHA" "" lib fc_init_resolve "pr-12@$PR_SHA"
expect "pr-<N>@ of another PR's build fails" FAIL "published from PR 12, not PR 99" lib fc_init_resolve "pr-99@${PR_SHA:0:7}"
expect "pr-<N>@ of a main build fails" FAIL "main or a release" lib fc_init_resolve "pr-12@${MAIN_NEW:0:7}"
expect "pr-<N> without a published build fails" FAIL "no fc-init build is published for PR 77" lib fc_init_resolve pr-77
expect "published release resolves" "$MAIN_OLD" "" lib fc_init_resolve v1.0.0
expect "unpublished release fails clearly" FAIL "release v9.9.9 is not published" lib fc_init_resolve v9.9.9

# SHA lengths and matching.
expect "6-character SHA rejected" FAIL "7 or 40 characters, got 6" lib fc_init_resolve "main@${MAIN_OLD:0:6}"
expect "8-character SHA rejected" FAIL "7 or 40 characters, got 8" lib fc_init_resolve "main@${MAIN_OLD:0:8}"
expect "39-character SHA rejected" FAIL "7 or 40 characters, got 39" lib fc_init_resolve "main@${MAIN_OLD:0:39}"
expect "ambiguous short SHA fails" FAIL "matches 2 published builds" lib fc_init_resolve "main@4444444"
expect "unpublished short SHA fails" FAIL "no published fc-init build matches commit ${UNPUBLISHED:0:7}" lib fc_init_resolve "main@${UNPUBLISHED:0:7}"
expect "unpublished full SHA fails" FAIL "has no published fc-init build" lib fc_init_resolve "main@$UNPUBLISHED"
expect "invalid form fails" FAIL "not a valid selection" lib fc_init_resolve "release-1"
expect "registry failure is not 'not published'" FAIL "could not read" env FAKE_REGISTRY_DOWN=1 bash -c "source '$REPO_ROOT/scripts/fc-init.sh'; fc_init_init; fc_init_resolve main"

# A moving form resolves once per run.
resolve_twice() {
    local first second
    first="$(fc_init_resolve main)"
    tag main "$MAIN_OLD"
    second="$(fc_init_resolve main)"
    tag main "$MAIN_NEW"
    [ "$first" = "$second" ] && printf '%s\n' "$second"
}
expect "main resolves once per run" "$MAIN_NEW" "" lib resolve_twice

# Download and verification.
FC_CACHE="$WORKDIR/cache"
expect "fetch prints the platform binary" "$FC_CACHE/$MAIN_NEW/fc-init-linux-arm64" "" lib fc_init_fetch main linux/arm64 "$FC_CACHE"
expect "fetched binary is the build's" "arm64 $MAIN_NEW" "" cat "$FC_CACHE/$MAIN_NEW/fc-init-linux-arm64"
printf 'tampered\n' >"$REGISTRY/files/sha-$MAIN_OLD/fc-init-linux-amd64"
expect "checksum mismatch fails" FAIL "failed SHA256SUMS verification" lib fc_init_fetch "main@$MAIN_OLD" linux/amd64 "$FC_CACHE"
expect "unsupported platform fails" FAIL "unsupported platform" lib fc_init_fetch main linux/riscv64 "$FC_CACHE"

# Precedence: FC_INIT_REF, then the service's fc_init, then fc-init.ref, then main.
expect "FC_INIT_REF wins" "pr-12" "" lib fc_init_select pr-12 "main@abcdef1" v1.0.0
expect "service fc_init next" "main@abcdef1" "" lib fc_init_select "" "main@abcdef1" v1.0.0
expect "fc-init.ref next" "v1.0.0" "" lib fc_init_select "" "" v1.0.0
expect "main by default" "main" "" lib fc_init_select "" "" ""

# Committed values, checked through build-images.sh in a scratch repository.
SANDBOX="$WORKDIR/repo"
mkdir -p "$SANDBOX/scripts" "$SANDBOX/tenants/t1"
cp "$REPO_ROOT/scripts/build-images.sh" "$REPO_ROOT/scripts/fc-init.sh" "$SANDBOX/scripts/"
printf 'source_image: "example:1"\n' >"$SANDBOX/tenants/t1/a.yaml"

check() {
    local ref_file="$1" service_value="$2"
    shift 2
    if [ -n "$ref_file" ]; then
        printf '# pinned fc-init build\n%s\n' "$ref_file" >"$SANDBOX/fc-init.ref"
    elif [ -f "$SANDBOX/fc-init.ref" ]; then
        rm -- "$SANDBOX/fc-init.ref"
    fi
    if [ -n "$service_value" ]; then
        printf 'source_image: "example:1"\nfc_init: "%s"  # build-only\n' "$service_value" >"$SANDBOX/tenants/t1/b.yaml"
    elif [ -f "$SANDBOX/tenants/t1/b.yaml" ]; then
        rm -- "$SANDBOX/tenants/t1/b.yaml"
    fi
    env "$@" bash "$SANDBOX/scripts/build-images.sh" --check-fc-init
}

expect "no committed values" "fc-init selections are valid." "" check "" ""
expect "fixed fc-init.ref and fc_init" "fc-init selections are valid." "" check v1.0.0 "pr-12@${PR_SHA:0:7}"
expect "moving fc-init.ref rejected" FAIL "fc-init.ref: 'main' moves" check main ""
expect "moving fc_init rejected" FAIL "fc_init: 'pr-12' moves" check "" pr-12
expect "malformed fc_init rejected" FAIL "7 or 40 characters" check "" "main@abc"
expect "two values in fc-init.ref rejected" FAIL "must hold one value" check "v1.0.0
v1.0.1" ""
expect "FC_INIT_VERSION points to FC_INIT_REF" FAIL "use FC_INIT_REF=v1.2.3" check "" "" FC_INIT_VERSION=1.2.3
expect "FC_INIT_REF ignored in CI" "fc-init selections are valid." "FC_INIT_REF is ignored in CI" check "" "" GITHUB_ACTIONS=true FC_INIT_REF=pr-12

# Drift warnings never fail the run.
expect "merged PR with newer main warns" "fc-init selections are valid." "a newer main build is available" check "" "pr-12@${PR_SHA:0:7}"
expect "PR closed unmerged warns" "fc-init selections are valid." "closed without merging" check "pr-13@${CLOSED_SHA:0:7}" ""
expect "unreadable PR warns" "fc-init selections are valid." "could not read Firework PR 14" check "pr-14@${PR_SHA:0:7}" ""

if [ "$FAILURES" -gt 0 ]; then
    echo "$FAILURES check(s) failed"
    exit 1
fi
echo "All fc-init selection checks passed."
