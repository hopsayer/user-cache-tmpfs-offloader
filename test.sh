#!/bin/bash
set -e

STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}/user-cache-tmpfs-offloader"
STATE_FILE="$STATE_HOME/paths.env"

if [[ -f "$STATE_FILE" ]]; then
    # shellcheck source=/dev/null
    source "$STATE_FILE"
else
    THUMBNAILS_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/thumbnails"
    SCREENSHOTS_DIR="$HOME/Pictures/Screenshots"
    THUMBNAILS_MOUNT_UNIT="$(systemd-escape -p --suffix=mount "$THUMBNAILS_DIR")"
    SCREENSHOTS_MOUNT_UNIT="$(systemd-escape -p --suffix=mount "$SCREENSHOTS_DIR")"
fi

THUMB_DIR="$THUMBNAILS_DIR"
SCREEN_DIR="$SCREENSHOTS_DIR"
SERVICE_NAME="tmpfs-bind-mounts-fifo-rotation.service"

cleanup() {
    rm -f "$SCREEN_DIR"/test_fifo_*.bin
}
trap cleanup EXIT

echo ">>> Running verification checks..."

# 1. Check tmpfs mounts
for dir in "$THUMB_DIR" "$SCREEN_DIR"; do
    fs_type=$(df -T "$dir" | awk 'NR==2 {print $2}')
    if [ "$fs_type" != "tmpfs" ]; then
        echo "[FAIL] $dir is mounted as '$fs_type', expected 'tmpfs'." >&2
        exit 1
    fi
    echo "[PASS] $dir is mounted in tmpfs."
done

# 1b. Check that paths with spaces/non-ASCII are escaped into unit names
if [[ "$SCREEN_DIR" == *" "* ]] || printf '%s' "$SCREEN_DIR" | LC_ALL=C grep -q '[^ -~]'; then
    if [[ "$SCREENSHOTS_MOUNT_UNIT" == *" "* ]] || printf '%s' "$SCREENSHOTS_MOUNT_UNIT" | LC_ALL=C grep -q '[^ -~]'; then
        echo "[FAIL] systemd mount unit name was not escaped correctly: $SCREENSHOTS_MOUNT_UNIT" >&2
        exit 1
    fi
    echo "[PASS] Non-ASCII/space path correctly escaped to unit name $SCREENSHOTS_MOUNT_UNIT."
fi

# 2. Check user service status
if ! systemctl --user is-active --quiet "$SERVICE_NAME"; then
    echo "[FAIL] User service $SERVICE_NAME is not running." >&2
    exit 1
fi
echo "[PASS] User service $SERVICE_NAME is active."

# 3. Test real-time FIFO rotation (240 MB total > 220 MB threshold)
echo ">>> Testing FIFO rotation on $SCREEN_DIR (takes ~3 seconds)..."
fallocate -l 80M "$SCREEN_DIR/test_fifo_1_oldest.bin" && sleep 1
fallocate -l 80M "$SCREEN_DIR/test_fifo_2_middle.bin" && sleep 1
fallocate -l 80M "$SCREEN_DIR/test_fifo_3_newest.bin" && sleep 1

if [ -e "$SCREEN_DIR/test_fifo_1_oldest.bin" ]; then
    echo "[FAIL] Oldest test file was not rotated out." >&2
    exit 1
fi

if [ ! -e "$SCREEN_DIR/test_fifo_2_middle.bin" ] || [ ! -e "$SCREEN_DIR/test_fifo_3_newest.bin" ]; then
    echo "[FAIL] Newer test files were unexpectedly deleted." >&2
    exit 1
fi

echo "[PASS] FIFO rotation works: oldest file deleted, newer files preserved."
echo ">>> All checks passed!"
