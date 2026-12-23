# obsidi-headless

Headless Obsidian Sync container powered by the official [`obsidian-headless`](https://github.com/obsidianmd/obsidian-headless) npm package. Keeps a vault continuously synced on a server without the desktop app.

## Quick Start

```bash
docker run -d \
  --name obsidian-sync \
  -v obsidian-config:/config \
  -v /path/to/vault:/vault \
  ghcr.io/cameronsjo/obsidi-headless:latest
```

## First-Run Setup

The container needs Obsidian Sync credentials configured once before continuous sync works.

### 1. Log in

```bash
docker run -it --rm \
  -v obsidian-config:/config \
  ghcr.io/cameronsjo/obsidi-headless:latest \
  su-exec 99:100 ob login
```

### 2. Set up sync

```bash
# List available remote vaults
docker run -it --rm \
  -v obsidian-config:/config \
  ghcr.io/cameronsjo/obsidi-headless:latest \
  su-exec 99:100 ob sync-list-remote

# Connect to a vault
docker run -it --rm \
  -v obsidian-config:/config \
  -v /path/to/vault:/vault \
  ghcr.io/cameronsjo/obsidi-headless:latest \
  su-exec 99:100 ob sync-setup --vault "Your Vault Name" --path /vault
```

### 3. Run

```bash
docker run -d \
  --name obsidian-sync \
  -v obsidian-config:/config \
  -v /path/to/vault:/vault \
  ghcr.io/cameronsjo/obsidi-headless:latest
```

## What's Inside

- **[obsidian-headless](https://www.npmjs.com/package/obsidian-headless)** — official Obsidian CLI for Sync and Publish
- **tini** — proper PID 1 for signal handling
- **su-exec** — privilege drop after volume permission fix

## What Changed (v2.0)

| | v1 (Electron) | v2 (obsidian-headless) |
|---|---|---|
| Base | Debian + Xvfb + AppImage | Node.js 22 Alpine |
| Image size | ~400MB | ~180MB |
| Dependencies | 20+ Electron libs | tini + su-exec |
| Startup | Boot X server, launch Electron, poll CLI | `ob sync --continuous` |
| License | Catalyst required | Sync subscription only |

## Configuration

| Variable | Default | Description |
|----------|---------|-------------|
| `TZ` | `UTC` | Container timezone |
| `OBSIDI_STALL_SECONDS` | `900` | Seconds of silence from `ob sync` before the watchdog kills it and the container exits non-zero (a restart policy such as `unless-stopped` then restarts it). Must be a positive integer; anything else falls back to `900` with a log line. A healthy sync prints at least every 30s. |
| `OBSIDI_STARTUP_GRACE` | `1800` | Seconds after container start during which the watchdog does not fire, so a quiet first full sync is not killed. The exception is silence since `Connecting...`: that is a hung connect, not a sync, so `OBSIDI_STALL_SECONDS` applies to it from the start. |
| `OBSIDI_KILL_GRACE` | `30` | Seconds the watchdog waits after SIGTERM before sending SIGKILL to a hung `ob sync`. |
| `ALLOW_FILTER_CHANGE` | unset | `1` starts in `bidirectional` mode even though the sync filter was widened, or could not be read. Those files can then be deleted from the remote vault: read [Changing Sync Filters](#changing-sync-filters) first, and unset it afterwards. |

### Volumes

| Path | Purpose |
|------|---------|
| `/config` | obsidian-headless state (credentials, sync metadata) |
| `/vault` | Your Obsidian vault |

Mount `/run/obsidi` as a `tmpfs` (it holds only ephemeral state), or as a named volume when a read-only monitor in another container needs to read `synced`. Every per-run marker is cleared at start, so a persistent run dir cannot carry an earlier run's state:

```yaml
tmpfs:
  - /run/obsidi:uid=99,gid=100,mode=755
```

### Changing Sync Filters

**Adding a value to `ob sync-config --file-types` or `--configs` on a client that has already synced can delete every file of that kind from the remote vault, and so from every device.** `ob` tracks the remote files its filter excludes. Once they are allowed, it takes "known remote, absent locally" for a local deletion. Removing a folder from `--excluded-folders` has the same effect.

`obsidian-headless` 0.0.13 and later avoid this when that same version's `sync-config` makes the change. This image installs 0.0.8 by default, which does not. A change saved by an older version still deletes after an upgrade, so use the steps below whatever the version.

The container records the file types and configs it last started with, next to `ob`'s own state in `/config`. If either has grown, a `bidirectional` start is refused with a fatal log and exit code 78. The first start with no record accepts the current filter as safe. So do not widen the filter in the same step as upgrading to an image with this check, and if you widened it in `pull-only` before that upgrade, follow all the steps below before you return to `bidirectional`. **`--excluded-folders` is not checked.**

To widen a filter safely, `--excluded-folders` included:

1. Wait for `Fully synced` in the log, then protect local files. **`mirror-remote` permanently deletes every local file that the new filter allows and the remote vault lacks, however old it is.** It also overwrites local files that differ from the remote.
   - Copy the vault somewhere outside `/vault`.
   - Move every local file of the newly allowed type, config or folder out of `/vault`. The old filter never uploaded them, so `Fully synced` does not cover them.
   - Stop editing files in `/vault` until step 4 is done.
2. Set the new filter together with `mirror-remote`, then restart:

   ```bash
   docker exec -u 99:100 obsidian-sync ob sync-config --path /vault \
     --mode mirror-remote --file-types image,audio,video,pdf,unsupported
   docker restart obsidian-sync
   ```

3. Wait for `Fully synced` again. The files are downloaded, and the new filter is recorded.
4. Switch back, then restart:

   ```bash
   docker exec -u 99:100 obsidian-sync ob sync-config --path /vault --mode bidirectional
   docker restart obsidian-sync
   ```

5. Wait for `Fully synced`, then put back the files you moved out in step 1. They upload as new files. If the vault now has a file at the same path, compare the two first.

If the container is already refusing to start, stop it, put the old filter back in a one-off container, start it, and follow the steps above. Going straight to `mirror-remote` would lose local files and changes that are not uploaded yet.

```bash
# --file-types / --configs take the full old list, not only the difference
docker run --rm --entrypoint su-exec \
  -v obsidian-config:/config -v /path/to/vault:/vault \
  ghcr.io/cameronsjo/obsidi-headless:latest \
  99:100 ob sync-config --path /vault --file-types image,audio,video,pdf
```

Two shortcuts that look safe are not:

- **`pull-only` instead of `mirror-remote`.** With 0.0.8 it does not download the files, and switching back to `bidirectional` deletes them from the remote vault.
- **`ob sync-setup` again into an empty path.** It keeps the old state in `/config`, so every file missing from the new path is deleted from the remote vault. Run `ob sync-unlink --path /vault` first, which removes that state.

### Runtime State (`/run/obsidi`)

The container writes liveness state to `/run/obsidi/`. The directory is root-owned `0755`, and only root writes in it except the sync pipe (`0600`, uid 99), so neither `ob` nor a read-only monitor sharing the directory can redirect or read what the entrypoint writes.

| File | Purpose |
|------|---------|
| `/run/obsidi/heartbeat` | Touched only on stdout lines from `ob sync`; the poller never touches it. The stall watchdog reads its age. The HEALTHCHECK requires mtime ≤ 5 min old. |
| `/run/obsidi/heartbeat.json` | JSON snapshot: `{"ts":"...", "state":"syncing", "remote_vault":"..."}`. Updated every 60s by a background `ob sync-status` call. |
| `/run/obsidi/synced` | Touched only when `ob sync` prints the exact line `Fully synced` (every 30 s when idle, and after each batch). Removed at start. Its age answers "when did this server last finish a sync"; the heartbeat cannot, because a `Connecting...` / `Disconnected` loop also prints. Mode 0644, so a monitor running as another uid can read it. |
| `/run/obsidi/connecting` | Present while the last line from `ob sync` is `Connecting...`. The stall watchdog reads it to act on a hung connect inside the startup grace. Removed at start. |
| `/run/obsidi/unconfigured` | Sentinel created when `/vault` has no sync configuration. Presence makes the HEALTHCHECK report `unhealthy` immediately. Removed at start, and re-created while the vault is still unconfigured. |

External monitors (Gatus, etc.) can check `docker inspect --format '{{.State.Health.Status}}'` or read `heartbeat.json` via a sidecar.

### User

Runs as UID `99` / GID `100` (matches Unraid's `nobody:users`). Override with `--user` if needed.

At start the entrypoint (as root) changes the owner of every entry under `/vault` and `/config` that is not already `99:100`. Entries that already are stay untouched: `chown` updates an inode's ctime even when the owner does not change, and ctime is the one change signal Obsidian Sync leaves intact (it keeps a note's original mtime).

### Fail-Loud Behavior

If `/vault` is not configured for Obsidian Sync (i.e., `ob sync-setup` was never run), the container:

1. Emits a structured JSON fatal log identifying the problem and the fix.
2. Creates `/run/obsidi/unconfigured` so the HEALTHCHECK reports `unhealthy`.
3. Sleeps 30 seconds to rate-limit the crashloop before exiting with code **78** (EX_CONFIG).

This replaces the previous silent millisecond crashloop (108,683 restarts in production before discovery).

## Building

```bash
docker build -t obsidi-headless .

# Pin obsidian-headless version
docker build --build-arg OBSIDIAN_HEADLESS_VERSION=0.0.8 -t obsidi-headless .
```

## Part of OBaaS

This image is a component of [OBaaSS (Obsidian As-a Safe-ish Service)](https://github.com/cameronsjo/obaass) — a pattern for running Obsidian on a server to unlock AI agent access, encrypted backup, and multi-device sync.

## License

[PolyForm Noncommercial 1.0.0](LICENSE). Commercial use requires a separate license — [get in touch](https://github.com/cameronsjo).

Obsidian Sync requires an active [Obsidian Sync subscription](https://obsidian.md/sync). The `obsidian-headless` npm package is maintained by [Obsidian](https://obsidian.md) — see [NOTICE.md](NOTICE.md).
