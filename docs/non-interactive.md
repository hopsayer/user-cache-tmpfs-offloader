# Non-interactive installation

By default `install.sh` is interactive: it shows a menu of candidate targets, asks for a RAM cap per target and asks what to do with the current contents.

Passing at least one `--target` disables every prompt. This is meant for scripted installs, repeatable setups and for driving the installer from an agent — not for bulk machine provisioning, since the result is still a per-user, per-home-directory setup.

```text
Usage: install.sh [OPTIONS]

  --target PATH[:SIZE]   Mount PATH in tmpfs. SIZE defaults to 512M for
                         cache-like names, 256M otherwise. Repeatable.
  --keep-content         Keep current contents: whatever fits is restored
                         into tmpfs, the rest stays in <path>-backup.
  --wipe-content         Wipe current contents without asking (default).
  -h, --help             Show this help.
```

## Examples

```bash
# Default set: thumbnails cache only
./install.sh --target ~/.cache/thumbnails

# Cache with an explicit cap, plus a screenshots directory
./install.sh \
    --target ~/.cache/thumbnails:1G \
    --target ~/Pictures/Screenshots:512M

# Keep the current screenshots (what fits is restored, the rest stays
# in ~/Pictures/Screenshots-backup)
./install.sh --target ~/Pictures/Screenshots:256M --keep-content

# Any other directory, including ones that do not exist yet
./install.sh --target ~/build/tmp:2G
```

## Details

* **Targets.** `--target` takes `PATH` or `PATH:SIZE`. The suffix is treated as a size only when it matches `512M` / `1G` / `1024K` / a bare number (MiB), so a path containing a colon is still usable. `~` is expanded, relative paths are resolved against the current directory, and the directory is created if missing. `/`, `$HOME`, non-directories and duplicate targets are rejected with an error.
* **Cache detection.** A target whose basename contains `thumbnails` or `cache` counts as a cache: its default cap is `512M`, and it is wiped silently in interactive mode. Every other target defaults to `256M` and is asked about interactively. In non-interactive mode nothing is asked — use `--keep-content` to preserve contents of any target, caches included.
* **Content policy.** Without `--keep-content` the current contents of every target are deleted. With it, each directory is renamed to `<path>-backup`, mounted, and the newest files that fit under 88% of the cap are moved back (a rename, so mtimes survive and FIFO ordering is preserved). Whatever does not fit stays in `<path>-backup`; if everything fits, the backup directory is removed. Nothing is deleted from `<path>-backup` in non-interactive runs.
* **No terminal.** Without a TTY and without `--target` the installer exits with an error instead of guessing.
* **Output.** The whole run is logged to `${XDG_STATE_HOME:-~/.local/state}/user-cache-tmpfs-offloader/install.log` (overwritten on each run). On failure the failing step, command, exit code and rollback messages are printed and logged, and the process exits non-zero.
* **State.** Targets, caps and unit names are written to `${XDG_STATE_HOME:-~/.local/state}/user-cache-tmpfs-offloader/paths.env`, the same file the interactive installer and `uninstall.sh` use. Re-running with different `--target` values replaces the previous configuration.
* **File manager visibility.** For targets outside hidden directories (paths without a `/.` component), the installer maintains a marker-delimited block in `/etc/fstab` with `noauto,x-gvfs-hide`, so gvfs/Nautilus does not show the tmpfs as a removable drive. The actual mount is still performed by the systemd `.mount` unit. Re-running rewrites the block; `uninstall.sh` removes it.
