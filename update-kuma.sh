#!/usr/bin/env bash
# KUMA Timer — kiosk update helper.
# KUMA-UPDATE-SCRIPT: 4
# (Raise the number above with every change: the app replaces an older installed copy.)
#
# Stops the running kiosk, replaces the AppImage, and starts it again.
# Keeps the previous AppImage as .bak so you can roll back if the new build
# doesn't start.
#
# Usage:
#   sudo /opt/kuma-timer/update-kuma.sh                       # auto: latest release
#   sudo /opt/kuma-timer/update-kuma.sh <path-to-new-AppImage>
#   sudo /opt/kuma-timer/update-kuma.sh <URL-of-new-AppImage>
#   sudo /opt/kuma-timer/update-kuma.sh --pre                 # newest, pre-releases too
#
# With no argument the script resolves the newest stable release on
# pltech-dev/kuma-timer-releases and downloads its aarch64 AppImage. This
# is what the web-admin "Update now" button calls.

set -euo pipefail

INSTALL_DIR="/opt/kuma-timer"
BIN_NAME="KUMA-Timer.AppImage"
SERVICE_NAME="kuma-kiosk"
GH_API="https://api.github.com/repos/pltech-dev/kuma-timer-releases"
GH_DL="https://github.com/pltech-dev/kuma-timer-releases/releases/download"
APPIMAGE_ASSET="KUMA-Timer-linux-aarch64.AppImage"

if [[ "$EUID" -ne 0 ]]; then
    echo "This script must run as root.  sudo $0 $*"
    exit 1
fi

# Run in our OWN systemd unit. Started from the web-admin the script is a child of
# the kiosk service, so `systemctl stop` below would kill it (same cgroup) before the
# AppImage is swapped — the update then silently never happened.
if [[ -z "${KUMA_UPDATE_DETACHED:-}" ]] && command -v systemd-run >/dev/null 2>&1; then
    systemd-run --unit=kuma-update --collect --quiet --no-block \
        --setenv=KUMA_UPDATE_DETACHED=1 "$0" "$@"
    echo "Update started in the background. It takes a few minutes: do NOT reboot."
    echo "The kiosk restarts by itself. Follow it with:  journalctl -u kuma-update -f"
    exit 0
fi

# Progress for the web-admin (it polls /api/admin/pi-update/status).
STATUS_FILE="/run/kuma-update.json"
status() {   # status <phase> <percent|-1> <message>
    printf '{"phase":"%s","percent":%s,"message":"%s","ts":%s}\n' "$1" "$2" "$3" "$(date +%s)" \
        > "$STATUS_FILE.tmp" 2>/dev/null && mv "$STATUS_FILE.tmp" "$STATUS_FILE" && chmod 644 "$STATUS_FILE" || true
}
fail() { status error -1 "$1"; echo "ERROR: $1"; exit 1; }
status starting 0 "Looking up the latest release"

ALLOW_PRE=0
if [[ "${1:-}" == "--pre" ]]; then
    ALLOW_PRE=1
    shift
fi

if [[ $# -ge 1 ]]; then
    SOURCE="$1"
else
    # Newest release that carries the Pi image. Test builds (pre-releases) only with
    # --pre, so publishing one never reaches customers who press "Update". The list
    # endpoint is used because the repo also holds releases without a Pi image.
    echo "→ Looking up latest KUMA release…"
    LATEST_TAG="$(curl -fsSL "$GH_API/releases?per_page=30" \
      | python3 -c 'import json, sys; rel=json.load(sys.stdin); a=sys.argv[1]; pre=sys.argv[2]=="1"; ok=[r for r in rel if not r.get("draft") and (pre or not r.get("prerelease")) and any(x["name"]==a for x in r.get("assets", []))]; print(sorted(ok, key=lambda r: r["published_at"], reverse=True)[0]["tag_name"])' "$APPIMAGE_ASSET" "$ALLOW_PRE" \
      2>/dev/null || true)"
    if [[ -z "$LATEST_TAG" ]]; then
        status error -1 "Couldn't find a release with the Pi image"
        echo "ERROR: couldn't resolve latest release tag from GitHub."
        echo "       Check internet connectivity, or pass a URL/path explicitly."
        exit 1
    fi
    echo "  → $LATEST_TAG"
    SOURCE="$GH_DL/$LATEST_TAG/$APPIMAGE_ASSET"
fi

# Resolve the currently-running user's kiosk service (there's exactly one instance)
ACTIVE_SVC="$(systemctl list-units --type=service --state=active --plain --no-legend 2>/dev/null \
    | awk -v svc="$SERVICE_NAME" '$1 ~ "^"svc"@" {print $1; exit}')"

if [[ -z "$ACTIVE_SVC" ]]; then
    echo "(warning) no running ${SERVICE_NAME}@... service found — will still swap binary"
fi

# ── 1. Fetch the new AppImage into a temp location ────────────────────────────
TMP="$(mktemp -t kuma-update-XXXXXX.AppImage)"
trap 'rm -f "$TMP"' EXIT

if [[ "$SOURCE" =~ ^https?:// ]]; then
    echo "Downloading  $SOURCE"
    TOTAL="$(curl -fsSLI "$SOURCE" 2>/dev/null | tr -d '\r' | awk 'tolower($1)=="content-length:"{v=$2} END{print v+0}')"
    curl -fsL -o "$TMP" "$SOURCE" &
    CURL_PID=$!
    while kill -0 "$CURL_PID" 2>/dev/null; do
        SZ="$(stat -c %s "$TMP" 2>/dev/null || echo 0)"
        if [[ "${TOTAL:-0}" -gt 0 ]]; then status downloading $(( SZ * 100 / TOTAL )) "Downloading"; else status downloading -1 "Downloading"; fi
        sleep 1
    done
    wait "$CURL_PID" || fail "Download failed (check the Pi's internet connection)"
else
    if [[ ! -f "$SOURCE" ]]; then
        echo "ERROR: file not found: $SOURCE"
        exit 1
    fi
    cp "$SOURCE" "$TMP"
fi

# Sanity check — must be an AppImage
if ! file "$TMP" | grep -qE 'ELF.*executable'; then
    status error -1 "Downloaded file is not a valid AppImage"
    echo "ERROR: downloaded file is not an ELF executable."
    file "$TMP"
    exit 1
fi
chmod +x "$TMP"

# Service setting that older installs lack: signal only the app on stop. Signalling
# the whole group also kills the AppImage's file system under it, and the app
# crashes before it has saved.
DROPIN_DIR="/etc/systemd/system/${SERVICE_NAME}@.service.d"
if [[ ! -f "$DROPIN_DIR/10-stop.conf" ]]; then
    { mkdir -p "$DROPIN_DIR" \
        && printf '[Service]\nKillMode=mixed\nTimeoutStopSec=30\n' > "$DROPIN_DIR/10-stop.conf" \
        && systemctl daemon-reload; } || echo "(warning) could not update the service settings"
fi

# ── 2. Stop the service (if running) ──────────────────────────────────────────
status installing 100 "Installing — the kiosk restarts"
if [[ -n "$ACTIVE_SVC" ]]; then
    echo "Stopping  $ACTIVE_SVC"
    systemctl stop "$ACTIVE_SVC"
fi

# ── 3. Swap with rollback-friendly .bak ───────────────────────────────────────
if [[ -f "$INSTALL_DIR/$BIN_NAME" ]]; then
    mv "$INSTALL_DIR/$BIN_NAME" "$INSTALL_DIR/$BIN_NAME.bak"
fi
mv "$TMP" "$INSTALL_DIR/$BIN_NAME"
chmod +x "$INSTALL_DIR/$BIN_NAME"
chown "$(stat -c %U "$INSTALL_DIR")":"$(stat -c %G "$INSTALL_DIR")" "$INSTALL_DIR/$BIN_NAME"

# ── 4. Restart ────────────────────────────────────────────────────────────────
if [[ -n "$ACTIVE_SVC" ]]; then
    echo "Starting  $ACTIVE_SVC"
    systemctl start "$ACTIVE_SVC"

    # Quick health check — service should be active within 5 s
    sleep 5
    if ! systemctl is-active --quiet "$ACTIVE_SVC"; then
        status error -1 "New version did not start — rolled back"
        echo "── UPDATE FAILED: service did not come up. Rolling back. ──"
        mv "$INSTALL_DIR/$BIN_NAME" "$INSTALL_DIR/$BIN_NAME.broken"
        mv "$INSTALL_DIR/$BIN_NAME.bak" "$INSTALL_DIR/$BIN_NAME"
        systemctl start "$ACTIVE_SVC"
        echo "Restored previous AppImage. The failing build is at $INSTALL_DIR/$BIN_NAME.broken"
        exit 1
    fi
fi

status done 100 "Updated"
echo ""
echo "✓ KUMA Timer updated."
echo "  Previous version kept at:  $INSTALL_DIR/$BIN_NAME.bak"
echo "  Rollback (if needed):      sudo $0 $INSTALL_DIR/$BIN_NAME.bak"
