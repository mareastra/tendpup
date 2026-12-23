# tendpup — keep rootless Podman Quadlets in sync with Git.

Reconciles Podman Quadlets from a Git repo. Each workload directory is a **restart group**: changing a `.container` or companion file restarts that group; unchanged running groups stay up.

> **Trust the workload repo as deployment code.** Merging to the default branch deploys as the workload user. A fixed preflight denylist blocks host-root escalation options (privileged mode, host namespaces, dangerous capabilities/devices/security options, sensitive host bind mounts such as `/`), but it is not a sandbox. tendpup mirrors into `~/.config/containers/systemd/tendpup/` — keep unmanaged Quadlets outside that directory.

## First sync

### 1. Install

As the workload user:

```sh
curl -fsSL https://raw.githubusercontent.com/mareastra/tendpup/main/deploy/install.sh | sh
```

- Downloads the pinned Linux (`amd64`/`arm64`) release, verifies `SHA256SUMS`, installs binary and user units. Rejects arguments.
- Fresh install leaves `tendpup.timer` untouched. Upgrades preserve enablement and only restart the timer if it was active.
- Pin a version: `| TENDPUP_VERSION=vYYYY.MM.DD.NN sh`
- Inspect first: `curl -fsSLO https://raw.githubusercontent.com/mareastra/tendpup/main/deploy/install.sh && less install.sh && sh ./install.sh`
- Manual install: download `tendpup-<tag>-linux-{amd64,arm64}.tar.gz` and `SHA256SUMS` from [releases](https://github.com/mareastra/tendpup/releases), verify with `sha256sum -c`, extract, and run `./install.sh`.

### 2. Configure

`~/.config/tendpup/config.json`:

```json
{
  "repo": "git@example.org:operator/workloads.git",
  "root": "bundles"
}
```

`root` is repo-relative (`.` for repo root). Uses the workload user's SSH config. Provision deploy keys, known hosts, external mounts, Podman secrets, and shared `.network` Quadlets separately.

### 3. Sync and enable timer

```sh
tendpup sync && systemctl --user enable --now tendpup.timer
```

Scheduled sync logs: `journalctl --user -u tendpup.service`.

## Organize restart groups

```text
bundles/
├── README.md
├── proxy/
│   ├── proxy.container
│   └── config/proxy.conf
└── app/
    ├── web.container
    ├── worker.container
    └── config/app.env
```

Changing `app/config/app.env` restarts `web.service` and `worker.service`; running `proxy.service` stays up.

- **Service names = filenames:** ≥1 `.container` directly in each group; unique across groups and unmanaged services. Moving a container between groups keeps its name. Templates, aliases, and custom service names are unsupported.
- **Companion files:** keep beside containers, reference relatively (`EnvironmentFile=./config/app.env`). Regular files only (no symlinks or drop-in dirs). Use absolute paths for external mounts.
- **No infra or data:** keep non-container Quadlets (`.network`, `.volume`, etc.), secrets, and persistent data out of groups.

## Operate and recover

- **Sync pipeline:** fetch default branch → validate layout → pull images for changed `.container` files → stop removed containers (100s timeout) → mirror files (repairs local drift) → reload systemd if needed → enqueue starts/restarts (`systemctl --user --no-block`). Concurrent syncs fail rather than queue.
- **Async pulls:** transient user units (`tendpup-pull-<key>.service`, 15m cap) write completion markers under `~/.local/state/tendpup/pulls/<commit>/` (old commits pruned later). While pulls run, existing units stay untouched and sync exits 0 without advancing the recorded commit.
- **Pending starts:** tracked in `groups.json`; sync exits 0 without advancing the commit until every pending unit starts a new invocation. Later ticks leave activating units alone and requeue failed/inactive ones; enqueue errors fail the sync and retry the whole group next tick.
- **Failed fetch / missing root:** never deletes workloads.

| Task | Action |
| --- | --- |
| Retire one workload | Delete its group from Git. |
| Retire all workloads | Delete all groups, keep a tracked file (e.g. `bundles/README.md`) so Git keeps `root`. |
| Pause for maintenance | Stop `tendpup.timer`, let active sync finish; restart when ready. Upgrades leave it stopped. |
| Roll back | `git revert`, push, sync. |

**Out of scope:** sandboxing beyond the fixed host-root denylist (no config knob), health checks, auto-rollback, deleting app data, pruning Podman resources.

## Uninstall

As the workload user:

```sh
curl -fsSL https://raw.githubusercontent.com/mareastra/tendpup/main/deploy/uninstall.sh | sh
```

Removes the binary, user units, mirror, and staging leftovers (no args, no prompt). Keeps `~/.config/tendpup` and `~/.local/state/tendpup` and prints `rm -rf` commands for them.

## Development

| Command | Purpose |
| --- | --- |
| `make build` | Build CLI locally |
| `make test` | Run Go tests |
| `./check.sh` | Run installer tests, shellcheck, gofmt, vet, Go tests |
| `make release` | Build Linux `amd64`/`arm64` archives + `SHA256SUMS` |

Releases use UTC calendar tags (`vYYYY.MM.DD.NN`, starting at `01`). Bump `VERSION` in `deploy/install.sh` before tagging (`make release VERSION=...` requires them to match).

## License

[Mozilla Public License 2.0](LICENSE)

Vibecoded with love.
