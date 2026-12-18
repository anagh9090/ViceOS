#!/bin/bash

TARGET_USER="vice"
HELPER_SCRIPT="/home/${TARGET_USER}/varp-helper.sh"
DESKTOP_DIR="/home/${TARGET_USER}/Desktop"
DESKTOP_FILE="${DESKTOP_DIR}/GTA.desktop"
ICON_DEST="/usr/share/icons/GTA_LOGO.jpeg"

# Advisory prechecks only: warn and CONTINUE. Never exit before the helper
# has been started (the helper rechecks everything itself), and never let
# a failed precheck/helper stop the GTA icon + desktop entry below.
# NOTE: the old "cmd || echo ... && exit 1" form always exited 1 due to
# ||/&& precedence, even when the command succeeded.
ping -V >/dev/null 2>&1 || echo "WARNING: Ping Error; Cannot proceed; fix - install ping (continuing anyway)"
curl --version >/dev/null 2>&1 || echo "WARNING: Curl Error; Cannot proceed; fix - install curl (continuing anyway)"
git --version >/dev/null 2>&1 || echo "WARNING: Git Error; Cannot proceed; fix - install git (continuing anyway)"
ping -c 1 8.8.8.8 >/dev/null 2>&1 || echo "WARNING: Wifi Error; Cannot install GTA VI (continuing anyway)"

# --- Start the Varp helper in ~ (always attempted) ---
HELPER_STATUS=0
if [ ! -f "$HELPER_SCRIPT" ]; then
    echo "ERROR: Missing $HELPER_SCRIPT"
    HELPER_STATUS=1
else
    chmod +x "$HELPER_SCRIPT" 2>/dev/null || true
    if [ "$(id -u)" -eq 0 ]; then
        chown "${TARGET_USER}:${TARGET_USER}" "$HELPER_SCRIPT" 2>/dev/null || true
    fi

    echo "Starting Varp helper: $HELPER_SCRIPT"
    # Run interactively as 'vice' so $HOME is /home/vice and y/n prompts work
    # normally. As root use runuser; already running as the user, run directly.
    if [ "$(id -u)" -eq 0 ]; then
        runuser -u "$TARGET_USER" -- env HOME="/home/${TARGET_USER}" bash "$HELPER_SCRIPT"
    else
        env HOME="/home/${TARGET_USER}" bash "$HELPER_SCRIPT"
    fi
    HELPER_STATUS=$?

    if [ "$HELPER_STATUS" -ne 0 ]; then
        echo "WARNING: $HELPER_SCRIPT failed with exit code $HELPER_STATUS (continuing to create the GTA desktop entry)"
    fi
fi

# --- GTA logo + desktop entry (always attempted, even if setup failed) ---
DESKTOP_STATUS=0

ICON_SRC=""
for candidate in "/opt/viceos/GTA_LOGO.jpeg" "./GTA_LOGO.jpeg" "/home/${TARGET_USER}/GTA_LOGO.jpeg" "$HOME/GTA_LOGO.jpeg"; do
    if [ -f "$candidate" ]; then
        ICON_SRC="$candidate"
        break
    fi
done

if [ -n "$ICON_SRC" ]; then
    sudo mkdir -p /usr/share/icons
    if sudo cp "$ICON_SRC" "$ICON_DEST"; then
        echo "Copied GTA logo: $ICON_SRC -> $ICON_DEST"
    else
        echo "WARNING: Failed to copy GTA logo to $ICON_DEST"
        DESKTOP_STATUS=1
    fi
else
    echo "WARNING: GTA_LOGO.jpeg not found (checked /opt/viceos/GTA_LOGO.jpeg, ./GTA_LOGO.jpeg, /home/${TARGET_USER}/GTA_LOGO.jpeg)"
    DESKTOP_STATUS=1
fi

write_desktop_entry() {
cat <<EOF
[Desktop Entry]
Version=1.0
Type=Application
Name=GTA VI
Comment=Launch game in fullscreen via Varp
Icon=${ICON_DEST}
Exec=gamescope -f -- /home/${TARGET_USER}/Game/play.sh
Path=/home/${TARGET_USER}/Game/
Terminal=true
Categories=Game;
StartupNotify=false
EOF
}

if [ "$(id -u)" -eq 0 ]; then
    sudo install -d -o "$TARGET_USER" -g "$TARGET_USER" "$DESKTOP_DIR"
    if write_desktop_entry | runuser -u "$TARGET_USER" -- tee "$DESKTOP_FILE" >/dev/null; then
        echo "Created $DESKTOP_FILE"
    else
        echo "WARNING: Failed to create $DESKTOP_FILE"
        DESKTOP_STATUS=1
    fi
else
    mkdir -p "$DESKTOP_DIR"
    if write_desktop_entry > "$DESKTOP_FILE"; then
        echo "Created $DESKTOP_FILE"
    else
        echo "WARNING: Failed to create $DESKTOP_FILE"
        DESKTOP_STATUS=1
    fi
fi

if [ -f "$DESKTOP_FILE" ]; then
    chmod 0644 "$DESKTOP_FILE" 2>/dev/null || true
    if [ "$(id -u)" -eq 0 ]; then
        chown "${TARGET_USER}:${TARGET_USER}" "$DESKTOP_FILE" 2>/dev/null || true
    fi
fi

if [ "$HELPER_STATUS" -ne 0 ]; then
    echo "ERROR: Varp setup finished with errors (helper exit code $HELPER_STATUS); GTA desktop entry was still created where possible." >&2
    exit "$HELPER_STATUS"
fi
if [ "$DESKTOP_STATUS" -ne 0 ]; then
    echo "ERROR: Varp helper ran successfully but the GTA logo/desktop entry step failed." >&2
    exit 1
fi

echo "Varp setup finished successfully."
exit 0
