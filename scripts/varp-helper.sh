#!/usr/bin/env bash
set -euo pipefail

proton_check(){
    # Standard ProtonPlus / Steam compatibilitytools.d path (no Steam installation needed)
    COMPAT_DIR="${HOME}/.local/share/Steam/compatibilitytools.d"
    mkdir -p "$COMPAT_DIR"

    # Optional: create ~/.steam/root symlink so tools checking either path find it
    mkdir -p "${HOME}/.steam"
    ln -sfn "${HOME}/.local/share/Steam" "${HOME}/.steam/root"

    install_github_release() {
        local name="$1"
        local repo="$2"
        local asset_regex="$3"
        local state_file="${COMPAT_DIR}/.${name}_version"

        # Check if any version of this proton is already installed
        if [ -n "$(find "${COMPAT_DIR}" -maxdepth 1 -type d -name "${name}*" -print -quit)" ]; then
            echo "${name} is already installed in ${COMPAT_DIR}. Skipping installation."
            return 0
        fi

        echo "Checking latest ${name} from ${repo}..."
        local json
        json=$(curl -fsSL "https://api.github.com/repos/${repo}/releases/latest")

        local tag
        tag=$(printf '%s' "$json" | grep -m1 '"tag_name":' | sed -E 's/.*"tag_name":\s*"([^"]+)".*/\1/' || true)

        local url
        url=$(printf '%s' "$json" | grep -E "\"browser_download_url\":\s*\"${asset_regex}\"" | head -n1 | sed -E 's/.*"browser_download_url":\s*"([^"]+)".*/\1/' || true)

        if [ -z "$tag" ] || [ -z "$url" ]; then
            echo "ERROR: Could not resolve latest release asset for ${name}."
            return 1
        fi

        echo "Downloading ${name} (${tag})..."
        local archive_name
        archive_name=$(basename "$url")
        local tmp_file="/tmp/${archive_name}"

        curl -fL --progress-bar "$url" -o "$tmp_file" || { echo "ERROR: Failed to download ${name}."; rm -f "$tmp_file"; return 1; }

        echo "Extracting ${archive_name} into ${COMPAT_DIR}..."
        case "$tmp_file" in
            *.tar.gz|*.tgz)
                tar -xzf "$tmp_file" -C "$COMPAT_DIR" || { echo "ERROR: Failed to extract ${archive_name}."; rm -f "$tmp_file"; return 1; }
                ;;
            *.tar.xz)
                tar -xJf "$tmp_file" -C "$COMPAT_DIR" || { echo "ERROR: Failed to extract ${archive_name}."; rm -f "$tmp_file"; return 1; }
                ;;
            *.tar.zst)
                tar --zstd -xf "$tmp_file" -C "$COMPAT_DIR" || { echo "ERROR: Failed to extract ${archive_name}."; rm -f "$tmp_file"; return 1; }
                ;;
            *)
                echo "ERROR: Unsupported archive format: $tmp_file"
                rm -f "$tmp_file"
                return 1
                ;;
        esac

        rm -f "$tmp_file"
        echo "$tag" > "$state_file"
        echo "Installed ${name} (${tag}) to ${COMPAT_DIR}."
    }

    # Track failures explicitly: when proton_check runs in a subshell whose
    # status is captured with ||, bash ignores set -e inside it, so a failing
    # install_github_release must be recorded here instead of aborting.
    local overall_status=0

    # 1. Install latest stable GE-Proton (includes FSR 4 support on 10.4+)
    install_github_release \
        "GE-Proton" \
        "GloriousEggroll/proton-ge-custom" \
        "https://.*\.tar\.gz" || overall_status=1

    # 2. Install latest stable FSR 4-capable Proton-CachyOS (x86_64 SLR build)
    install_github_release \
        "Proton-CachyOS" \
        "CachyOS/proton-cachyos" \
        "https://.*-slr-x86_64\.tar\.xz" || overall_status=1

    echo ""
    echo "Installed Proton tools in ${COMPAT_DIR}:"
    ls -1 "$COMPAT_DIR"

    return "$overall_status"
}

installer(){
    curl --version >/dev/null 2>&1 || { echo "Curl Error; Cannot proceed; fix - install curl"; exit 1; }
    git --version >/dev/null 2>&1 || { echo "Git Error; Cannot proceed; fix - install git"; exit 1; }
    timeout 2 bash -c '</dev/tcp/1.1.1.1/53' >/dev/null 2>&1 || { echo "Wifi Error; Cannot install GTA VI"; }

    curl -fsSL https://raw.githubusercontent.com/anagh9090/Varp-PS5/refs/heads/main/install.sh > install.sh || { echo "ERROR: Failed to download Varp install.sh"; exit 1; }
    chmod +x install.sh
    ./install.sh || { echo "Installation failed!"; exit 1; }
}

# Run both steps in subshells so a failure (non-zero exit) in one step can
# never prevent the other step from starting. Previously a failing curl in
# proton_check (set -e) killed the whole script before installer ran, and
# the old "cmd || echo && exit 1" checks exited 1 unconditionally.
cd "$HOME" || exit 1

proton_status=0
installer_status=0
( proton_check ) || proton_status=$?
( installer ) || installer_status=$?

if [ "$proton_status" -ne 0 ] || [ "$installer_status" -ne 0 ]; then
    echo "ERROR: Varp setup incomplete (proton_check=$proton_status installer=$installer_status)" >&2
    exit 1
fi

echo "Varp setup finished successfully."
