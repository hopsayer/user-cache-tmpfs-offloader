# user-cache-tmpfs-offloader

Cross-distro installer that offloads any directory you choose to RAM (`tmpfs`) via systemd `.mount` units and sets up a lightweight `inotifywait` user service for real-time FIFO size rotation. By default it proposes a small set of sensible targets, such as `~/.cache/thumbnails` and screenshot folders found inside your XDG Pictures directory (`xdg-user-dir PICTURES`, so localized names like `~/Изображения/Снимки экрана` work too), but you can pick any other directory as well.

## Why Use This? (Security & Performance)

* **Privacy & OpSec (Ephemeral Storage):** Thumbnails (`~/.cache/thumbnails`) are a silent leak sink for metadata and previews of every image, video, or document you have ever opened—even after the original files are deleted or unmounted from encrypted drives. The screenshots directory often contains temporary sensitive data (tokens, passwords, chats, seed-phrases). Storing both in RAM ensures zero disk footprint and automatic, trace-free wiping on reboot. Some might say this should be the default.
* **Reduced SSD Wear & Faster I/O:** Offloads frequent small-file writes to volatile memory, extending SSD lifespan and speeding up file manager thumbnail rendering.
* **OOM Protection via FIFO Rotation:** Unlike plain `tmpfs` mounts that fail with `No space left on device` when full, a lightweight `inotifywait` watcher evicts the oldest files in real time before hitting the memory cap.

## How It Works

The installer is interactive by default (see [Non-interactive use](#non-interactive-use)). It dynamically generates systemd `.mount` unit names using `systemd-escape` and stores the chosen paths, their RAM caps and the unit names in `${XDG_STATE_HOME:-~/.local/state}/user-cache-tmpfs-offloader/paths.env`, so install, uninstall and the rotation worker all use the same target list even if the locale changes. A full log of the run is kept in `${XDG_STATE_HOME:-~/.local/state}/user-cache-tmpfs-offloader/install.log` (overwritten on every install).

1. **Systemd RAM Mounts:** Deploys one system `.mount` unit per chosen directory, mounting it as `tmpfs` at boot with strict user-only permissions (`0700`). Each target gets its own size cap (defaults: **512 MB** for directories recognised as a cache, **256 MB** otherwise).
2. **Real-Time FIFO Watcher:** Installs a user systemd service running `inotifywait` on every chosen target. Whenever new files appear and a directory's usage crosses its soft threshold (88% of the configured cap, i.e. ~450 MB for the 512 MB default), the oldest files are automatically pruned. Rotation is silent by design: it only evicts files, with no notifications or log output.
3. **Existing contents:** Directories that look like a cache (e.g. `~/.cache/thumbnails`) are a regenerable cache and are wiped without asking. For every other target the installer asks whether to keep the current contents; if kept, the directory is renamed to `<dir>-backup` (an instant rename on the same filesystem), mounted, and then the newest files are moved back until 88% of the cap is used. Whatever does not fit stays in `<dir>-backup`, and the installer then asks whether to delete that leftover copy. If everything fits, the backup directory is removed automatically. Because files are renamed rather than copied, their mtimes survive, so the FIFO ordering stays as it was.
4. **File manager visibility:** gvfs/Nautilus lists mounted tmpfs directories as removable drives unless they are hidden. For every target outside a hidden directory (paths without a `/.` component) the installer maintains a marker-delimited block in `/etc/fstab` with `noauto,x-gvfs-hide`; the systemd `.mount` unit still performs the actual mount. The block is rewritten idempotently on reinstall and removed by `uninstall.sh`.
5. **Failure handling:** When the installation fails midway, staged directories, the units created so far and the `/etc/fstab` changes are rolled back; the failing step, command and exit code are recorded in the log.

> [!WARNING]
Any files stored in the tmpfs mounts are **permanently lost upon reboot or shutdown** — including the contents restored from `<dir>-backup`. Keeping the contents only rescues them from the initial wipe; move anything important out of tmpfs manually. `./uninstall.sh` unmounts the tmpfs mounts: by default it first copies their current contents to `<dir>-backup` on disk, unmounts, and moves them back into `<dir>`; in a terminal it asks before doing so and requires confirmation to unmount without saving. On a failed installation the staged contents, units and fstab changes are rolled back automatically. To undo a completed installation, run `./uninstall.sh`.


## Structure

```text
.
├── src/
│   ├── bin/
│   │   ├── tmpfs-bind-mounts-fifo-rotation.sh          # Real-time FIFO rotation watcher
│   │   └── tmpfs-offloader-fstab.sh                    # Managed fstab block for x-gvfs-hide
│   └── systemd/
│       ├── system/
│       │   └── tmpfs.mount.template                     # System tmpfs mount template (one per target)
│       └── user/
│           └── tmpfs-bind-mounts-fifo-rotation.service # User systemd service unit
├── docs/
│   └── non-interactive.md                              # --target / --keep-content reference
├── install.sh                                          # Deployment for current user (USER / UID)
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

Clone the repository and run as a regular user in a terminal (the script will prompt for `sudo` only when creating system `.mount` units). Without options the installer is interactive and refuses to run without a TTY.

```bash
git clone https://github.com/hopsayer/user-cache-tmpfs-offloader.git
cd user-cache-tmpfs-offloader
./install.sh
```

### Choosing directories

First the installer proposes candidates and shows them as a toggleable list (plain Bash prompts, no `whiptail` or other extra dependencies):

```text
Targets:
   1) [x] /home/user/.cache/thumbnails
   2) [ ] /home/user/Pictures/Wallpapers
   3) [x] /home/user/Изображения/Снимки экрана
  c) add a custom path
Numbers toggle entries, 'c' adds a path, Enter accepts.
Selection:
```

`~/.cache/thumbnails` and any Pictures subdirectory whose name looks like a screenshots folder (`screen`, `сним`, `скрин`, `snim`) are preselected; other Pictures subdirectories are listed but off. Enter numbers separated by spaces to toggle entries, `c` to add any path of your own (it is created if missing), or press Enter to accept. If nothing is selected, the installer prints `Nothing selected, exiting.` and changes nothing.

Then, for every selected target, it asks for the RAM cap (a bare number means MiB) and — unless the directory was recognised as a cache — whether to keep the current contents:

```text
RAM cap for /home/user/.cache/thumbnails [512M]:
RAM cap for /home/user/Изображения/Снимки экрана [256M]:
Existing contents of /home/user/.cache/thumbnails will be removed (cache, regenerated automatically).
Keep current contents of /home/user/Изображения/Снимки экрана? (whatever does not fit in RAM stays in /home/user/Изображения/Снимки экрана-backup) [Y/n]:
```

Pressing Enter accepts the defaults. If anything did not fit in RAM, the installer reports the leftover directory at the end and asks whether to delete it (default: keep).

`uninstall.sh` and the FIFO rotation worker read the target list from `paths.env`. Because `uninstall.sh` unmounts tmpfs mounts, it rescues their contents to `<dir>-backup` on disk and moves them back after unmounting (it asks first when run in a terminal; `-y` accepts the default rescue without prompting, without skipping the rescue).

### Non-interactive use

Passing `--target` disables every prompt, which is handy for scripted installs and for driving the installer from an agent. See [`docs/non-interactive.md`](docs/non-interactive.md) for the options and examples; `./install.sh --help` prints the same summary.

To completely revert changes and return directories back to regular disk storage:

```bash
./uninstall.sh
```

## Verification

After installation, use the following manual checks.

### Mounts

Print every configured target from the state file and check that it is mounted in tmpfs:

```bash
STATE_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/user-cache-tmpfs-offloader/paths.env"
source "$STATE_FILE"

for (( n = 1; n <= TARGET_COUNT; n++ )); do
    p="TARGET_${n}_PATH"
    findmnt "${!p}"
done
```

### Systemd units

Source the saved state file to obtain the generated unit names, then list mount units:

```bash
STATE_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/user-cache-tmpfs-offloader/paths.env"
source "$STATE_FILE"

for (( n = 1; n <= TARGET_COUNT; n++ )); do
    u="TARGET_${n}_UNIT"
    systemctl list-units --type=mount | grep -F "${!u}"
done
```

Check the FIFO rotation user service:

```bash
systemctl --user status tmpfs-bind-mounts-fifo-rotation.service
```

### Install log

The installer writes its full output to `${XDG_STATE_HOME:-~/.local/state}/user-cache-tmpfs-offloader/install.log`, overwritten on every run. On a failed run the failing step, command, exit code and the rollback messages are included.

### Manual FIFO rotation test

> [!WARNING]
> The commands below intentionally write large amounts of data into tmpfs and will trigger FIFO rotation. Do not run them while low on RAM.

The FIFO worker derives each target's soft threshold from its configured cap (~88%): for the `512M` default that is 461373 KiB, for the `256M` default 230686 KiB.

Using thumbnails as an example (three 160 MiB files on a 512M cap):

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

The oldest file (`fifo-test-oldest.bin`) should be deleted; the middle and newest files should remain. For any other target, scale the file sizes so that the third file crosses that target's threshold.

## Contributing (Help Wanted)

Pull requests and feature ideas are welcome! If you'd like to improve configurability or add support for custom directories, check out [`TODO.txt`](TODO.txt) for planned enhancements.
