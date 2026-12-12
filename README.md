# user-cache-tmpfs-offloader

Cross-distro installer that offloads `~/.cache/thumbnails` and the XDG screenshots directory (auto-detected via `xdg-user-dir PICTURES`, e.g. `~/Pictures/Screenshots` or localized variants such as `~/Изображения/Снимки экрана`) to RAM (`tmpfs`) via systemd `.mount` units and sets up a lightweight `inotifywait` user service for real-time FIFO size rotation.

## Why Use This? (Security & Performance)

* **Privacy & OpSec (Ephemeral Storage):** Thumbnails (`~/.cache/thumbnails`) are a silent leak sink for metadata and previews of every image, video, or document you have ever opened—even after the original files are deleted or unmounted from encrypted drives. The screenshots directory often contains temporary sensitive data (tokens, passwords, chats, seed-phrases). Storing both in RAM ensures zero disk footprint and automatic, trace-free wiping on reboot. Some might say this should be the default.
* **Reduced SSD Wear & Faster I/O:** Offloads frequent small-file writes to volatile memory, extending SSD lifespan and speeding up file manager thumbnail rendering.
* **OOM Protection via FIFO Rotation:** Unlike plain `tmpfs` mounts that fail with `No space left on device` when full, a lightweight `inotifywait` watcher evicts the oldest files in real time before hitting the memory cap.

## How It Works

The installer dynamically generates systemd `.mount` unit names using `systemd-escape` and stores the resolved paths plus the `ENABLE_THUMBNAILS` / `ENABLE_SCREENSHOTS` switches in `${XDG_STATE_HOME:-~/.local/state}/user-cache-tmpfs-offloader/paths.env`, so install, uninstall and the rotation worker all use the same XDG-derived paths and target selection even if the locale changes.

1. **Systemd RAM Mounts:** Deploys up to two system `.mount` units that bind `~/.cache/thumbnails` (capped at **512 MB**) and the chosen screenshots directory, e.g. `~/Pictures/Screenshots` or localized variants such as `~/Изображения/Снимки экрана` (capped at **256 MB**), to `tmpfs` at boot with strict user-only permissions (`0700`). Only the selected targets get a unit, a directory cleanup and a mount; disabled targets are left completely untouched.
2. **Real-Time FIFO Watcher:** Installs a user systemd service running `inotifywait` on the enabled targets only. Whenever new files appear and directory usage crosses the soft threshold (**450 MB** for thumbnails, **220 MB** for screenshots), the oldest files are automatically pruned.

> [!WARNING]
All existing files in the enabled target directories are wiped during installation, and any new files saved there will be **permanently lost upon reboot or shutdown**. Do not use this for screenshots you intend to keep long-term without moving them elsewhere. That said, it is good practice to sort and move important captures explicitly anyway - rather than letting them accumulate in a shapeless pile.


## Structure

```text
.
├── src/
│   ├── bin/
│   │   └── tmpfs-bind-mounts-fifo-rotation.sh          # Real-time FIFO rotation watcher
│   └── systemd/
│       ├── system/
│       │   ├── thumbnails.mount.template               # System tmpfs mount template (~/.cache/thumbnails)
│       │   └── screenshots.mount.template              # System tmpfs mount template (chosen screenshots directory)
│       └── user/
│           └── tmpfs-bind-mounts-fifo-rotation.service # User systemd service unit
├── install.sh                                          # Automated deployment for current user (USER / UID)
├── uninstall.sh                                        # Clean removal of systemd units, scripts, and mounts
└── README.md
```

## Prerequisites

Install `inotify-tools`:

```bash
# Arch Linux
sudo pacman -S inotify-tools

# Debian / Ubuntu
sudo apt install inotify-tools

# Fedora
sudo dnf install inotify-tools
```

Anyway, both the installer and the resulting `.sh` / `.service` files contain checks for `inotify-tools` existence in the system. If it is not installed, execution will safely stop with a clear error message, and the service won't enter a restart loop.

## Installation & Removal

Clone the repository and run as a regular user (the script will prompt for `sudo` only when creating system `.mount` units):

```bash
git clone https://github.com/hopsayer/user-cache-tmpfs-offloader.git
cd user-cache-tmpfs-offloader
./install.sh
```

### Choosing directories

Run without flags and the installer asks interactively (plain Bash prompts, no `whiptail` or other extra dependencies):

```text
Enable thumbnails tmpfs offload (/home/user/.cache/thumbnails)? [Y/n]:
Enable screenshots tmpfs offload? [Y/n]:
```

Pressing Enter accepts the default (yes). Pressing Enter on both prompts keeps the behaviour of earlier versions: both directories are enabled.

If screenshots are enabled and `--screenshots-dir` was not passed, the installer lists the subdirectories of your XDG Pictures directory and asks once:

```text
Pictures dir: /home/user/Изображения
Subdirectories found:
  1) /home/user/Изображения/Снимки экрана
  2) /home/user/Изображения/Screenshots
Enter number, full path, or leave empty to skip:
```

Enter a number to pick one of the listed directories, a full path to use something else, or nothing to skip screenshots. Localized directory names are never guessed: if nothing is entered non-interactively and no path was given, the screenshots target is skipped with a warning.

If both targets end up disabled, the installer prints `Nothing selected, exiting.` and changes nothing (no `sudo`, no cleanup, no `paths.env`).

### Flags

Useful for scripted or non-interactive installs. When flags conflict, the **last one wins**.

| Flag | Effect |
| --- | --- |
| `--only-thumbnails`, `--no-screenshots` | Enable thumbnails, disable screenshots. `SCREENSHOTS_DIR` and `SCREENSHOTS_MOUNT_UNIT` stay empty in `paths.env`; that directory is never touched and no unit is created for it. |
| `--only-screenshots`, `--no-thumbnails` | Enable screenshots, disable thumbnails. |
| `--all` | Enable both targets (default when run non-interactively without flags). |
| `--screenshots-dir PATH` | Use `PATH` as the screenshots directory instead of asking. |

Examples:

```bash
./install.sh --only-thumbnails
./install.sh --all --screenshots-dir "$HOME/Pictures/Screenshots"
./install.sh --only-screenshots --screenshots-dir "$HOME/Screenshots"
```

`uninstall.sh` and the FIFO rotation worker read `ENABLE_THUMBNAILS` / `ENABLE_SCREENSHOTS` from `paths.env` and only handle the enabled targets (state files from older versions without these keys are treated as "both enabled").

To completely revert changes and return directories back to regular disk storage:

```bash
./uninstall.sh
```

## Verification

After installation, use the following manual checks.

### Mounts

Check that thumbnails are mounted in tmpfs:

```bash
findmnt "${XDG_CACHE_HOME:-$HOME/.cache}/thumbnails"
```

If screenshots were enabled during installation, replace `/path/to/screenshots` with the chosen directory and check it too:

```bash
findmnt "/path/to/screenshots"
```

### Systemd units

Source the saved state file to obtain the generated unit names, then list mount units:

```bash
STATE_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/user-cache-tmpfs-offloader/paths.env"
source "$STATE_FILE"

systemctl list-units --type=mount | grep -F "$THUMBNAILS_MOUNT_UNIT"

if [[ -n "$SCREENSHOTS_MOUNT_UNIT" ]]; then
    systemctl list-units --type=mount | grep -F "$SCREENSHOTS_MOUNT_UNIT"
fi
```

Check the FIFO rotation user service:

```bash
systemctl --user status tmpfs-bind-mounts-fifo-rotation.service
```

### Manual FIFO rotation test

> [!WARNING]
> The commands below intentionally write hundreds of megabytes into tmpfs and will trigger FIFO rotation. Do not run them while low on RAM.

The FIFO worker uses soft thresholds from `tmpfs-bind-mounts-fifo-rotation.sh`:

- thumbnails: 460800 KiB (450 MiB)
- screenshots: 225280 KiB (220 MiB)

Thumbnails:

```bash
THUMB_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/thumbnails"
dd if=/dev/zero of="$THUMB_DIR/fifo-test-oldest.bin" bs=1M count=160 status=progress
sleep 1
dd if=/dev/zero of="$THUMB_DIR/fifo-test-middle.bin" bs=1M count=160 status=progress
sleep 1
dd if=/dev/zero of="$THUMB_DIR/fifo-test-newest.bin" bs=1M count=160 status=progress
sleep 2
ls -l "$THUMB_DIR"/fifo-test-*.bin
```

The oldest file (`fifo-test-oldest.bin`) should be deleted; the middle and newest files should remain.

If screenshots were enabled, repeat with the screenshots directory using 80 MiB files:

```bash
SCREEN_DIR="/path/to/screenshots"
dd if=/dev/zero of="$SCREEN_DIR/fifo-test-oldest.bin" bs=1M count=80 status=progress
sleep 1
dd if=/dev/zero of="$SCREEN_DIR/fifo-test-middle.bin" bs=1M count=80 status=progress
sleep 1
dd if=/dev/zero of="$SCREEN_DIR/fifo-test-newest.bin" bs=1M count=80 status=progress
sleep 2
ls -l "$SCREEN_DIR"/fifo-test-*.bin
```

Again, the oldest file should be gone.

## Contributing (Help Wanted)

Pull requests and feature ideas are welcome! If you'd like to improve configurability or add support for custom directories, check out [`TODO.txt`](TODO.txt) for planned enhancements.
