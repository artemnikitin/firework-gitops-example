#!/usr/bin/env bash
#
# fc-init.sh: select and download a published Firework fc-init build.
# Sourced by build-images.sh; not run on its own.
#
# Firework CI publishes every main, pull request and release build of
# cmd/fc-init to ghcr.io/artemnikitin/firework-fc-init (see the Firework
# repository's docs/fc-init-builds.md). A build is selected by one of five
# forms:
#
#   main              newest build from Firework main            (moves)
#   main@<sha>        that commit, which must be on main          (fixed)
#   pr-<N>            newest build from PR N's head               (moves)
#   pr-<N>@<sha>      that commit, which must be a build of PR N  (fixed)
#   vX.Y.Z            the build of that release's tagged commit   (fixed)
#
# <sha> is the 7-character short form or the full 40 characters. A short SHA
# is matched only against published builds, never against GitHub commits.
#
# Requires: oras, jq, curl, and sha256sum or shasum.

FC_INIT_REPOSITORY="${FC_INIT_REPOSITORY:-ghcr.io/artemnikitin/firework-fc-init}"
FC_INIT_GITHUB_REPO="${FC_INIT_GITHUB_REPO:-artemnikitin/firework}"
FC_INIT_GITHUB_API="${FC_INIT_GITHUB_API:-https://api.github.com}"

FC_INIT_REVISION_KEY="org.opencontainers.image.revision"
FC_INIT_PR_KEY="io.github.artemnikitin.firework.pr"

# Set by fc_init_parse.
FC_INIT_KIND=""    # main, pr or release
FC_INIT_PR=""      # PR number for the pr kind
FC_INIT_SHA=""     # lower-case 7- or 40-character SHA for @ forms, else empty
FC_INIT_RELEASE="" # vX.Y.Z for the release kind

fc_init_error() {
    echo "ERROR: fc-init: $*" >&2
}

fc_init_warning() {
    if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
        echo "::warning title=fc-init::$*" >&2
    else
        echo "WARNING: fc-init: $*" >&2
    fi
}

fc_init_lower() {
    printf '%s' "$1" | tr 'A-F' 'a-f'
}

fc_init_parse_sha() {
    local ref="$1" sha
    sha="$(fc_init_lower "$2")"
    if [ "${#sha}" -ne 7 ] && [ "${#sha}" -ne 40 ]; then
        fc_init_error "'$ref': the commit must be 7 or 40 characters, got ${#sha}"
        return 1
    fi
    FC_INIT_SHA="$sha"
}

# fc_init_parse <ref>: split a selection into FC_INIT_KIND, FC_INIT_PR,
# FC_INIT_SHA and FC_INIT_RELEASE, or fail on anything else.
fc_init_parse() {
    local ref="$1"
    FC_INIT_KIND=""
    FC_INIT_PR=""
    FC_INIT_SHA=""
    FC_INIT_RELEASE=""

    if [ "$ref" = "main" ]; then
        FC_INIT_KIND="main"
    elif [[ "$ref" =~ ^main@([0-9a-fA-F]+)$ ]]; then
        FC_INIT_KIND="main"
        fc_init_parse_sha "$ref" "${BASH_REMATCH[1]}" || return 1
    elif [[ "$ref" =~ ^pr-([1-9][0-9]*)$ ]]; then
        FC_INIT_KIND="pr"
        FC_INIT_PR="${BASH_REMATCH[1]}"
    elif [[ "$ref" =~ ^pr-([1-9][0-9]*)@([0-9a-fA-F]+)$ ]]; then
        FC_INIT_KIND="pr"
        FC_INIT_PR="${BASH_REMATCH[1]}"
        fc_init_parse_sha "$ref" "${BASH_REMATCH[2]}" || return 1
    elif [[ "$ref" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        FC_INIT_KIND="release"
        FC_INIT_RELEASE="$ref"
    else
        fc_init_error "'$ref' is not a valid selection; use main, main@<sha>, pr-<N>, pr-<N>@<sha> or vX.Y.Z"
        return 1
    fi
}

# fc_init_check_fixed <source> <ref>: a committed value (fc-init.ref or a
# service's fc_init) must be a form that does not move.
fc_init_check_fixed() {
    local source="$1" ref="$2"
    if ! fc_init_parse "$ref"; then
        fc_init_error "in $source"
        return 1
    fi
    if [ "$FC_INIT_KIND" != "release" ] && [ -z "$FC_INIT_SHA" ]; then
        fc_init_error "$source: '$ref' moves, so it cannot be committed; use main@<sha>, pr-<N>@<sha> or vX.Y.Z, or remove it to use main"
        return 1
    fi
}

# fc_init_select <env ref> <service fc_init> <fc-init.ref value>: print the
# selection that applies, by precedence.
fc_init_select() {
    if [ -n "$1" ]; then
        printf '%s\n' "$1"
    elif [ -n "$2" ]; then
        printf '%s\n' "$2"
    elif [ -n "$3" ]; then
        printf '%s\n' "$3"
    else
        printf '%s\n' "main"
    fi
}

# fc_init_read_ref_file <file>: print the single value in fc-init.ref,
# ignoring blank lines and # comments. Prints nothing when the file is absent.
fc_init_read_ref_file() {
    local file="$1" values count
    [ -f "$file" ] || return 0
    values="$(sed -e 's/#.*//' -e 's/[[:space:]]//g' "$file" | grep -v '^$' || true)"
    count="$(printf '%s' "$values" | grep -c . || true)"
    if [ "$count" -gt 1 ]; then
        fc_init_error "$file must hold one value, found $count"
        return 1
    fi
    printf '%s' "$values"
}

# fc_init_init: create the per-run memo directory. Call it in the build's own
# shell (not in a $(...) subshell) before resolving anything, so a moving form
# resolves once per run and every service in that run gets the same commit.
fc_init_init() {
    if [ -z "${FC_INIT_RUN_DIR:-}" ]; then
        FC_INIT_RUN_DIR="$(mktemp -d)"
        export FC_INIT_RUN_DIR
    fi
}

fc_init_cleanup() {
    if [ -n "${FC_INIT_RUN_DIR:-}" ] && [ -d "$FC_INIT_RUN_DIR" ]; then
        rm -r -- "$FC_INIT_RUN_DIR"
    fi
}

# fc_init_manifest <tag>: print the manifest of <tag>. Returns 1 when the tag
# does not exist and 2 on any other registry failure.
fc_init_manifest() {
    local tag="$1" err out status=0
    err="$(mktemp)"
    out="$(oras manifest fetch "${FC_INIT_REPOSITORY}:${tag}" 2>"$err")" || status=$?
    if [ "$status" -eq 0 ]; then
        rm -- "$err"
        printf '%s\n' "$out"
        return 0
    fi
    if grep -qi 'not found' "$err"; then
        rm -- "$err"
        return 1
    fi
    cat "$err" >&2
    rm -- "$err"
    fc_init_error "could not read ${FC_INIT_REPOSITORY}:${tag}"
    return 2
}

fc_init_annotation() {
    jq -r --arg key "$1" '.annotations[$key] // ""'
}

# fc_init_tag_revision <tag> <missing message>: print the full SHA a tag
# points at.
fc_init_tag_revision() {
    local tag="$1" missing="$2" manifest status=0 revision
    manifest="$(fc_init_manifest "$tag")" || status=$?
    if [ "$status" -eq 1 ]; then
        fc_init_error "$missing"
        return 1
    elif [ "$status" -ne 0 ]; then
        return 1
    fi
    revision="$(fc_init_annotation "$FC_INIT_REVISION_KEY" <<<"$manifest")"
    if [[ ! "$revision" =~ ^[0-9a-f]{40}$ ]]; then
        fc_init_error "${FC_INIT_REPOSITORY}:${tag} has no valid ${FC_INIT_REVISION_KEY} annotation"
        return 1
    fi
    printf '%s\n' "$revision"
}

# fc_init_full_sha <sha>: expand a 7-character SHA against the published
# sha- tags, or check that a 40-character one is published.
fc_init_full_sha() {
    local sha="$1" tags matches count
    if [ "${#sha}" -eq 40 ]; then
        fc_init_tag_revision "sha-$sha" "commit $sha has no published fc-init build" >/dev/null || return 1
        printf '%s\n' "$sha"
        return 0
    fi

    tags="${FC_INIT_RUN_DIR:?call fc_init_init first}/tags"
    if [ ! -f "$tags" ]; then
        if ! oras repo tags "$FC_INIT_REPOSITORY" >"$tags.tmp"; then
            fc_init_error "could not list ${FC_INIT_REPOSITORY} tags"
            return 1
        fi
        mv -- "$tags.tmp" "$tags"
    fi
    matches="$(grep -E "^sha-${sha}[0-9a-f]{33}$" "$tags" || true)"
    count="$(printf '%s' "$matches" | grep -c . || true)"
    if [ "$count" -eq 0 ]; then
        fc_init_error "no published fc-init build matches commit $sha"
        return 1
    elif [ "$count" -gt 1 ]; then
        fc_init_error "commit $sha matches $count published builds; use the full SHA:"
        printf '%s\n' "$matches" | sed 's/^sha-/  /' >&2
        return 1
    fi
    printf '%s\n' "${matches#sha-}"
}

# fc_init_github <path>: GET a GitHub API path. Uses GH_TOKEN or GITHUB_TOKEN
# when set; unauthenticated calls are enough for a local build.
fc_init_github() {
    local token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
    local args=(-fsSL -H "Accept: application/vnd.github+json")
    if [ -n "$token" ]; then
        args+=(-H "Authorization: Bearer $token")
    fi
    curl "${args[@]}" "${FC_INIT_GITHUB_API}/$1"
}

fc_init_check_on_main() {
    local ref="$1" sha="$2" status
    if ! status="$(fc_init_github "repos/${FC_INIT_GITHUB_REPO}/compare/${sha}...main" | jq -r '.status')"; then
        fc_init_error "'$ref': could not ask GitHub whether $sha is on main"
        return 1
    fi
    case "$status" in
        ahead | identical) ;;
        *)
            fc_init_error "'$ref': $sha is not on Firework main (compare status: ${status:-unknown})"
            return 1
            ;;
    esac
}

fc_init_check_pr_build() {
    local ref="$1" sha="$2" pr="$3" manifest recorded
    manifest="$(fc_init_manifest "sha-$sha")" || return 1
    recorded="$(fc_init_annotation "$FC_INIT_PR_KEY" <<<"$manifest")"
    if [ "$recorded" != "$pr" ]; then
        local origin="main or a release"
        if [ -n "$recorded" ]; then
            origin="PR $recorded"
        fi
        fc_init_error "'$ref': the build of $sha was published from $origin, not PR $pr"
        return 1
    fi
}

# fc_init_resolve <ref>: print the full commit SHA of the selected build.
fc_init_resolve() {
    local ref="$1" memo sha
    memo="${FC_INIT_RUN_DIR:?call fc_init_init first}/resolved-$(printf '%s' "$ref" | tr -c 'A-Za-z0-9.-' '_')"
    if [ -f "$memo" ]; then
        cat "$memo"
        return 0
    fi

    fc_init_parse "$ref" || return 1
    if [ -n "$FC_INIT_SHA" ]; then
        sha="$(fc_init_full_sha "$FC_INIT_SHA")" || return 1
        if [ "$FC_INIT_KIND" = "main" ]; then
            fc_init_check_on_main "$ref" "$sha" || return 1
        else
            fc_init_check_pr_build "$ref" "$sha" "$FC_INIT_PR" || return 1
        fi
    elif [ "$FC_INIT_KIND" = "main" ]; then
        sha="$(fc_init_tag_revision main "no fc-init build from main is published")" || return 1
    elif [ "$FC_INIT_KIND" = "pr" ]; then
        sha="$(fc_init_tag_revision "pr-$FC_INIT_PR" "no fc-init build is published for PR $FC_INIT_PR")" || return 1
    else
        sha="$(fc_init_tag_revision "$FC_INIT_RELEASE" "fc-init release $FC_INIT_RELEASE is not published")" || return 1
    fi

    printf '%s\n' "$sha" >"$memo"
    printf '%s\n' "$sha"
}

fc_init_sha256_check() {
    local dir="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        (cd "$dir" && sha256sum --quiet -c SHA256SUMS)
    else
        (cd "$dir" && shasum -a 256 --quiet -c SHA256SUMS)
    fi
}

# fc_init_fetch <ref> <platform> <cache dir>: download the selected build into
# <cache dir>/<sha>/ (reused when it is already there and verifies) and print
# the path of the binary for <platform>.
fc_init_fetch() {
    local ref="$1" platform="$2" cache="$3" sha arch dir tmp
    case "$platform" in
        linux/amd64) arch=amd64 ;;
        linux/arm64) arch=arm64 ;;
        *)
            fc_init_error "unsupported platform $platform"
            return 1
            ;;
    esac

    sha="$(fc_init_resolve "$ref")" || return 1
    dir="$cache/$sha"

    if [ ! -f "$dir/fc-init-linux-$arch" ] || ! fc_init_sha256_check "$dir" >/dev/null 2>&1; then
        mkdir -p "$cache"
        tmp="$(mktemp -d "$cache/.pull.XXXXXX")"
        if ! oras pull --output "$tmp" "${FC_INIT_REPOSITORY}:sha-${sha}" >&2; then
            rm -r -- "$tmp"
            fc_init_error "could not download ${FC_INIT_REPOSITORY}:sha-${sha}"
            return 1
        fi
        if [ ! -f "$tmp/SHA256SUMS" ] || [ ! -f "$tmp/fc-init-linux-$arch" ] || ! fc_init_sha256_check "$tmp" >&2; then
            rm -r -- "$tmp"
            fc_init_error "build $sha failed SHA256SUMS verification"
            return 1
        fi
        chmod 755 "$tmp/fc-init-linux-amd64" "$tmp/fc-init-linux-arm64" 2>/dev/null || chmod 755 "$tmp/fc-init-linux-$arch"
        if [ -d "$dir" ]; then
            rm -r -- "$dir"
        fi
        mv -- "$tmp" "$dir"
    fi

    printf '%s\n' "$dir/fc-init-linux-$arch"
}

# fc_init_drift <source> <ref>: warn, never fail, when a committed PR build
# is from a PR that closed unmerged, or merged with a newer main build.
fc_init_drift() {
    local source="$1" ref="$2" pr_json state merged sha main_sha
    fc_init_parse "$ref" 2>/dev/null || return 0
    [ "$FC_INIT_KIND" = "pr" ] || return 0

    if ! pr_json="$(fc_init_github "repos/${FC_INIT_GITHUB_REPO}/pulls/${FC_INIT_PR}" 2>/dev/null)"; then
        fc_init_warning "$source: could not read Firework PR ${FC_INIT_PR} to check '$ref'"
        return 0
    fi
    state="$(jq -r '.state // ""' <<<"$pr_json" 2>/dev/null || true)"
    merged="$(jq -r '.merged // false' <<<"$pr_json" 2>/dev/null || true)"

    if [ "$state" = "closed" ] && [ "$merged" != "true" ]; then
        fc_init_warning "$source: '$ref' is a build of Firework PR ${FC_INIT_PR}, which closed without merging"
    elif [ "$merged" = "true" ]; then
        if sha="$(fc_init_resolve "$ref" 2>/dev/null)" &&
            main_sha="$(fc_init_resolve main 2>/dev/null)" &&
            [ "$sha" != "$main_sha" ]; then
            fc_init_warning "$source: '$ref' is a build of merged Firework PR ${FC_INIT_PR}; a newer main build is available (main@${main_sha:0:7})"
        fi
    fi
    return 0
}
