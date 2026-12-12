# user-cache-tmpfs-offloader

Cross-distro installer that offloads `~/.cache/thumbnails` and the XDG screenshots directory (auto-detected via `xdg-user-dir PICTURES`, e.g. `~/Pictures/Screenshots` or localized variants such as `~/Изображения/Снимки экрана`) to RAM (`tmpfs`) via systemd `.mount` units and sets up a lightweight `inotifywait` user service for real-time FIFO size rotation.

## Why Use This? (Security & Performance)

* **Privacy & OpSec (Ephemeral Storage):** Thumbnails (`~/.cache/thumbnails`) are a silent leak sink for metadata and previews of every image, video, or document you have ever opened—even after the original files are deleted or unmounted from encrypted drives. The screenshots directory often contains temporary sensitive data (tokens, passwords, chats, seed-phrases). Storing both in RAM ensures zero disk footprint and automatic, trace-free wiping on reboot. Some might say this should be the default.
* **Reduced SSD Wear & Faster I/O:** Offloads frequent small-file writes to volatile memory, extending SSD lifespan and speeding up file manager thumbnail rendering.
* **OOM Protection via FIFO Rotation:** Unlike plain `tmpfs` mounts that fail with `No space left on device` when full, a lightweight `inotifywait` watcher evicts the oldest files in real time before hitting the memory cap.

## How It Works

The installer dynamically generates systemd `.mount` unit names using `systemd-escape` and stores the resolved paths in `${XDG_STATE_HOME:-~/.local/state}/user-cache-tmpfs-offloader/paths.env`, so install, uninstall, and test operations use the same XDG-derived paths even if the locale changes.

1. **Systemd RAM Mounts:** Deploys two system `.mount` units that bind `~/.cache/thumbnails` (capped at **512 MB**) and the auto-detected XDG screenshots directory, e.g. `~/Pictures/Screenshots` or localized variants such as `~/Изображения/Снимки экрана` (capped at **256 MB**), to `tmpfs` at boot with strict user-only permissions (`0700`).
2. **Real-Time FIFO Watcher:** Installs a user systemd service running `inotifywait`. Whenever new files appear and directory usage crosses the soft threshold (**450 MB** for thumbnails, **220 MB** for screenshots), the oldest files are automatically pruned.

> [!WARNING]
All existing files in `~/.cache/thumbnails` and the screenshots directory are wiped during installation, and any new files saved there will be **permanently lost upon reboot or shutdown**. Do not use this for screenshots you intend to keep long-term without moving them elsewhere. That said, it is good practice to sort and move important captures explicitly anyway - rather than letting them accumulate in a shapeless pile.


## Structure

```text
.
├── src/
│   ├── bin/
│   │   └── tmpfs-bind-mounts-fifo-rotation.sh          # Real-time FIFO rotation watcher
│   └── systemd/
│       ├── system/
│       │   ├── thumbnails.mount.template               # System tmpfs mount template (~/.cache/thumbnails)
│       │   └── screenshots.mount.template              # System tmpfs mount template (auto-detected XDG screenshots directory)
│       └── user/
│           └── tmpfs-bind-mounts-fifo-rotation.service # User systemd service unit
├── install.sh                                          # Automated deployment for current user (USER / UID)
├── uninstall.sh                                        # Clean removal of systemd units, scripts, and mounts
├── test.sh                                             # Automated verification & FIFO rotation stress test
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

## Installation, Testing & Removal

Clone the repository and run as a regular user (the script will prompt for `sudo` only when creating system `.mount` units):

```bash
git clone https://github.com/hopsayer/user-cache-tmpfs-offloader.git
cd user-cache-tmpfs-offloader
./install.sh
```

You can also pass `--test` (`./install.sh --test`) or run the verification suite standalone at any time:

```bash
./test.sh
```

To completely revert changes and return directories back to regular disk storage:

```bash
./uninstall.sh
```

## Contributing (Help Wanted)

Pull requests and feature ideas are welcome! If you'd like to improve configurability or add support for custom directories, check out [`TODO.txt`](TODO.txt) for planned enhancements.
