# user-cache-tmpfs-offloader

Cross-distro installer that offloads `~/.cache/thumbnails` and `~/Pictures/Screenshots` to RAM (`tmpfs`) via systemd `.mount` units and sets up a lightweight `inotifywait` user service for real-time FIFO size rotation.

## Structure

```text
.
├── src/
│   ├── bin/
│   │   └── tmpfs-bind-mounts-fifo-rotation.sh          # Real-time FIFO rotation watcher
│   └── systemd/
│       ├── system/
│       │   ├── thumbnails.mount.template               # System tmpfs mount template (~/.cache/thumbnails)
│       │   └── screenshots.mount.template              # System tmpfs mount template (~/Pictures/Screenshots)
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
