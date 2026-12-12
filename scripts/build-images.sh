#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

TARGET_PLATFORM="${TARGET_PLATFORM:-linux/amd64}"
FC_INIT_BIN_INPUT="${FC_INIT_BIN:-}"
if [[ -n "$FC_INIT_BIN_INPUT" && "$FC_INIT_BIN_INPUT" != /* ]]; then
    FC_INIT_BIN_INPUT="$REPO_ROOT/$FC_INIT_BIN_INPUT"
fi

configure_tool_paths() {
    if command -v mkfs.ext4 >/dev/null 2>&1; then
        return
    fi

    if command -v brew >/dev/null 2>&1; then
        local e2fsprogs_prefix
        e2fsprogs_prefix="$(brew --prefix e2fsprogs 2>/dev/null || true)"
        if [ -n "$e2fsprogs_prefix" ]; then
            export PATH="${e2fsprogs_prefix}/sbin:${e2fsprogs_prefix}/bin:${PATH}"
        fi
    fi
}

platform_arch() {
    local platform="$1"

    case "$platform" in
        linux/amd64)
            printf '%s\n' "amd64"
            ;;
        linux/arm64)
            printf '%s\n' "arm64"
            ;;
        *)
            echo "ERROR: unsupported target platform: $platform" >&2
            echo "Supported platforms: linux/amd64, linux/arm64" >&2
            exit 1
            ;;
    esac
}

# A local fc-init binary (FC_INIT_BIN) replaces selection for every service.
# Otherwise each service gets the published Firework build its selection
# names; see scripts/fc-init.sh for the forms.
check_fc_init_overrides() {
    if [ -n "${FC_INIT_VERSION:-}" ]; then
        echo "ERROR: FC_INIT_VERSION is no longer supported; use FC_INIT_REF=v${FC_INIT_VERSION#v}" >&2
        exit 1
    fi
    if [ -n "${FC_INIT_REF:-}" ] && [ "${GITHUB_ACTIONS:-}" = "true" ]; then
        echo "::warning title=fc-init::FC_INIT_REF is ignored in CI; CI builds use only committed fc_init and fc-init.ref values."
        FC_INIT_REF=""
    fi
    if [ -n "$FC_INIT_BIN_INPUT" ] && [ ! -x "$FC_INIT_BIN_INPUT" ]; then
        echo "ERROR: FC_INIT_BIN is not executable: $FC_INIT_BIN_INPUT" >&2
        exit 1
    fi
}

# Committed values must not move: check fc-init.ref and every service's
# fc_init, including services this run would skip.
check_committed_fc_init_refs() {
    local failed=0 svc_file value
    REPO_FC_INIT_REF="$(fc_init_read_ref_file "$FC_INIT_REF_FILE")" || failed=1
    if [ -n "$REPO_FC_INIT_REF" ]; then
        fc_init_check_fixed "fc-init.ref" "$REPO_FC_INIT_REF" || failed=1
    fi
    for svc_file in tenants/*/*.yaml tenants/*/*.yml; do
        [ -f "$svc_file" ] || continue
        value="$(yaml_value "$svc_file" fc_init "")"
        if [ -n "$value" ]; then
            fc_init_check_fixed "$svc_file: fc_init" "$value" || failed=1
        fi
    done
    [ "$failed" -eq 0 ] || exit 1
}

# Warn, without failing, about committed PR builds that drifted from main.
warn_fc_init_drift() {
    local svc_file value
    if [ -n "$REPO_FC_INIT_REF" ]; then
        fc_init_drift "fc-init.ref" "$REPO_FC_INIT_REF"
    fi
    for svc_file in tenants/*/*.yaml tenants/*/*.yml; do
        [ -f "$svc_file" ] || continue
        value="$(yaml_value "$svc_file" fc_init "")"
        if [ -n "$value" ]; then
            fc_init_drift "$svc_file" "$value"
        fi
    done
}

# Prints the fc-init binary for one service, downloading it when needed.
fc_init_for_service() {
    local svc_file="$1" platform="$2" label="$3" ref sha bin
    if [ -n "$FC_INIT_BIN_INPUT" ]; then
        echo "fc-init for ${label} (${platform}): local binary $FC_INIT_BIN_INPUT" >&2
        printf '%s\n' "$FC_INIT_BIN_INPUT"
        return
    fi
    ref="$(fc_init_select "${FC_INIT_REF:-}" "$(yaml_value "$svc_file" fc_init "")" "$REPO_FC_INIT_REF")"
    bin="$(fc_init_fetch "$ref" "$platform" "$FC_INIT_CACHE_DIR")" || exit 1
    sha="$(fc_init_resolve "$ref")" || exit 1
    echo "fc-init for ${label} (${platform}): ${ref} -> ${sha}" >&2
    printf '%s\n' "$bin"
}

GLOBAL_PIPELINE_PATHS=(
    "scripts/docker-to-rootfs.sh"
    "scripts/build-images.sh"
    "scripts/fc-init.sh"
    "scripts/firework-prestart"
    "fc-init.ref"
    "Makefile"
    ".github/workflows/build-images.yaml"
)

# A usable comparison SHA lets us skip per-service builds when nothing
# relevant changed. Any failure here (no git repo, bad/missing SHA, forced
# rebuild) must fall back to building everything - that's today's behavior
# and is always correct, just not optimized.
diff_base_usable() {
    [ "${FORCE_REBUILD:-false}" != "true" ] || return 1
    [ -n "${COMPARE_BASE_SHA:-}" ] || return 1
    git rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 1
    git cat-file -e "${COMPARE_BASE_SHA}^{commit}" 2>/dev/null || return 1
    return 0
}

# Returns success (0) when it is safe to consider skipping unchanged
# per-service builds, i.e. none of the shared pipeline inputs changed.
skip_eligible() {
    diff_base_usable || return 1
    git diff --quiet "$COMPARE_BASE_SHA" -- "${GLOBAL_PIPELINE_PATHS[@]}" 2>/dev/null
}

overlay_arg_for() {
    local tenant_id="$1"
    local base_name="$2"

    if [ -d "configs/${base_name}" ] && [ -d "configs/${tenant_id}-${base_name}" ]; then
        printf '%s\n' "configs/${base_name}:configs/${tenant_id}-${base_name}"
    elif [ -d "configs/${tenant_id}-${base_name}" ]; then
        printf '%s\n' "configs/${tenant_id}-${base_name}"
    elif [ -d "configs/${base_name}" ]; then
        printf '%s\n' "configs/${base_name}"
    fi
}

yaml_value() {
    local file="$1"
    local key="$2"
    local default_value="$3"

    if command -v yq >/dev/null 2>&1; then
        yq ".${key} // \"${default_value}\"" "$file"
        return
    fi

    if command -v ruby >/dev/null 2>&1; then
        ruby -ryaml -e '
          file, key, default_value = ARGV
          data = YAML.load_file(file) || {}
          value = data[key]
          print(value.nil? ? default_value : value)
        ' "$file" "$key" "$default_value"
        return
    fi

    awk -v key="$key" -v default_value="$default_value" '
      BEGIN { value = default_value }
      $0 ~ "^[[:space:]]*" key ":" {
        sub("^[[:space:]]*" key ":[[:space:]]*", "")
        gsub(/^"|"$/, "")
        value = $0
        exit
      }
      END { print value }
    ' "$file"
}

build_images() {
    local platform="$1"

    for tenant_dir in tenants/*/; do
        [ -d "$tenant_dir" ] || continue
        local tenant_id
        tenant_id="$(basename "$tenant_dir")"
        echo "::group::Tenant: $tenant_id ($platform)"

        for svc_file in "${tenant_dir}"*.yaml "${tenant_dir}"*.yml; do
            [ -f "$svc_file" ] || continue

            local base_name
            base_name="$(basename "${svc_file%.*}")"

            if [ "$SKIP_ELIGIBLE" = "true" ]; then
                # Always pass both overlay paths, even if absent on disk right now:
                # a deleted overlay dir must still show up in the diff, or its
                # removal would be invisible to the skip check.
                local svc_paths=("$svc_file" "configs/${base_name}" "configs/${tenant_id}-${base_name}")

                if git diff --quiet "$COMPARE_BASE_SHA" -- "${svc_paths[@]}" 2>/dev/null; then
                    echo "Skipping ${tenant_id}-${base_name} ($platform) - no changes since $COMPARE_BASE_SHA"
                    continue
                fi
            fi

            local source_image
            source_image="$(yaml_value "$svc_file" source_image "")"
            if [ -z "$source_image" ]; then
                echo "Skipping ${tenant_id}-${base_name} - no source_image"
                continue
            fi

            local size_mb
            size_mb="$(yaml_value "$svc_file" rootfs_size_mb 512)"

            local output
            output="${tenant_id}-${base_name}-rootfs.ext4"

            local overlay_arg
            overlay_arg="$(overlay_arg_for "$tenant_id" "$base_name")"

            local fc_init_bin
            fc_init_bin="$(fc_init_for_service "$svc_file" "$platform" "${tenant_id}-${base_name}")"

            echo "Building $output from $source_image"
            bash ./scripts/docker-to-rootfs.sh "$source_image" "$output" "$size_mb" \
                "${overlay_arg:-}" "$fc_init_bin" "$platform"
        done

        echo "::endgroup::"
    done
}

configure_tool_paths
platform_arch "$TARGET_PLATFORM" >/dev/null

# shellcheck source=scripts/fc-init.sh
source "$SCRIPT_DIR/fc-init.sh"
FC_INIT_REF_FILE="$REPO_ROOT/fc-init.ref"
FC_INIT_CACHE_DIR="$REPO_ROOT/.cache/fc-init"
REPO_FC_INIT_REF=""
fc_init_init
trap fc_init_cleanup EXIT

check_fc_init_overrides
check_committed_fc_init_refs

if [ "${1:-}" = "--check-fc-init" ]; then
    warn_fc_init_drift
    echo "fc-init selections are valid."
    exit 0
fi

SKIP_ELIGIBLE=false
if skip_eligible; then
    SKIP_ELIGIBLE=true
elif diff_base_usable; then
    echo "Shared pipeline inputs changed since $COMPARE_BASE_SHA; building every image."
fi

build_images "$TARGET_PLATFORM"
