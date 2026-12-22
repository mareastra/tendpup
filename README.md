# tendpup — keep rootless Podman Quadlets in sync with Git.

Reconcile Podman Quadlets from a Git repository. Each workload directory is a **restart group**: changing its container definition or a companion file restarts that group, while unchanged, running groups stay up. It is primarily for people running a single server who want to deploy and manage Podman Quadlets on it and do not want to deploy Kubernetes.

> **Trust the workload repository as deployment code.** Anyone who can merge into its default branch can deploy as the workload user. tendpup mirrors files into `~/.config/containers/systemd/tendpup/`; keep independently managed Quadlets outside that directory. A fixed preflight denylist rejects container options that would allow host-root escalation (privileged mode, host namespaces, dangerous capabilities/devices/security options, and bind mounts of sensitive host paths such as `/`), but it is not a sandbox and does not limit code running as the workload user.

## First sync

### 1. Install the Linux release

Run as the workload user:

```sh
curl -fsSL https://raw.githubusercontent.com/mareastra/tendpup/main/deploy/install.sh | sh
```

The installer downloads its pinned Linux release for your architecture by default, verifies the archive against the release `SHA256SUMS`, and installs the binary and user units. Fresh installs leave `tendpup.timer` untouched and print Next steps to configure the repo, run the first sync and enable the timer. Updates stop the timer and service, replace the files, reload systemd, and restart the timer only if it was active before; a paused timer stays stopped. Enablement is never changed. The installer accepts no arguments; any argument is rejected with a usage error.

Pin a specific release by passing `TENDPUP_VERSION` to the `sh` side of the pipe; replace `vYYYY.MM.DD.NN` with the release tag you want:

```sh
curl -fsSL https://raw.githubusercontent.com/mareastra/tendpup/main/deploy/install.sh | TENDPUP_VERSION=vYYYY.MM.DD.NN sh
```

To inspect the installer before running it, download it to a file first:

```sh
curl -fsSLO https://raw.githubusercontent.com/mareastra/tendpup/main/deploy/install.sh
less install.sh
sh ./install.sh
```

Piping the script, or running the downloaded `install.sh` in an empty directory, bootstraps the pinned release: it downloads and verifies the release archive, then executes the release's own `install.sh`.

### Manual install / verify before running

Download and verify the Linux release archive yourself from the [releases page](https://github.com/mareastra/tendpup/releases). Choose the `amd64` or `arm64` archive for the release tag you want. Run the following as the workload user in an empty directory, replacing `vYYYY.MM.DD.NN` with that tag. Set `arch=arm64` for ARM Linux.

```sh
(
  set -eu
  # Replace vYYYY.MM.DD.NN with the release tag you want.
  tag=vYYYY.MM.DD.NN
  arch=amd64
  dir="tendpup-$tag-linux-$arch"
  base="https://github.com/mareastra/tendpup/releases/download/$tag"
  curl -fLO "$base/$dir.tar.gz"
  curl -fLO "$base/SHA256SUMS"
  awk -v file="$dir.tar.gz" '$2 == file' SHA256SUMS | sha256sum -c -
  tar -xzf "$dir.tar.gz"
  cd "$dir"
  # Inspect before running: less ./install.sh
  ./install.sh
)
```

Get the expected digest from a trusted source, such as the project's release page. A checksum from the same untrusted mirror as the archive does not establish authenticity.

### 2. Point tendpup at your workloads

Set `~/.config/tendpup/config.json` to your repository and workload directory:

```json
{
  "repo": "git@example.org:operator/workloads.git",
  "root": "bundles"
}
```

`root` is relative to the repository; use `.` for the repository root. Git uses the workload user's SSH configuration. Provision the deploy key, known hosts, external mounts, Podman secrets and shared `.network` Quadlets separately.

### 3. Sync once, then enable the timer

```sh
tendpup sync && systemctl --user enable --now tendpup.timer
```

The manual sync prints to the terminal. If it succeeds, the timer takes over. Read scheduled sync logs with `journalctl --user -u tendpup.service`.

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

Changing `app/config/app.env` restarts both `web.service` and `worker.service`, even if their container definitions didn't change. A running `proxy.service` is unaffected.

- **Name services by filename.** Each group needs at least one `.container` directly inside it. Names must be unique across groups and must not collide with unmanaged services. Moving a container to another group does not change its service name. Templates, aliases and custom service names are unsupported.
- **Keep companion files beside the containers that use them.** Reference them relative to the Quadlet, for example `EnvironmentFile=./config/app.env`. Use ordinary files rather than symlinks or drop-in directories. Use absolute paths for external mounts.
- **Keep infrastructure and data separate.** Network, volume and other non-container Quadlets do not belong in restart groups. Keep secrets and persistent application data out of the workload repository.

## Operate and recover

A sync fetches the default branch and validates the layout before changing services. For changed groups whose `.container` files changed it starts background transient user pull units, then stops removed containers (blocking for up to 100s), mirrors group files, reloads systemd when needed and starts or restarts desired containers. Start and restart requests are submitted with `systemctl --user --no-block`: before enqueueing, minimal pending state (group tree and per-unit invocation baselines) is persisted in `groups.json`, and the sync exits 0 pending without advancing the recorded commit. Later ticks check each pending unit: busy/activating units are left alone, failed or inactive units are requeued, and a new invocation confirms completion; once all pending groups finish, the recorded commit advances. Enqueue errors still fail the sync and drop the pending group so the next tick retries the whole group. The sync also repairs local file drift. A concurrent sync fails rather than queuing.

**Background pulls and pending starts.** For each changed group whose `.container` files changed, a sync starts one transient user unit per distinct image (`tendpup-pull-<key>.service`, capped at 15 minutes by `RuntimeMaxSec`) and exits 0 without advancing the recorded commit while pulls are still running; the old files and units stay untouched. Completed pulls are recorded as markers under `~/.local/state/tendpup/pulls/<commit>/`: the pull unit's wrapper touches the marker after `podman pull` succeeds. Host-verified: successful transient units are garbage-collected immediately by the user manager, while failed units stay loaded and are retained. The ready marker is the source of truth, and later ticks check it before unit state, so a garbage-collected successful unit still counts as completed; markers for other commits are pruned on later ticks. A later tick deploys the group.

**A failed fetch or missing root is not a request to delete workloads.** To make an intentional change:

| Task | Action |
| --- | --- |
| Retire one workload | Delete its whole group from Git. |
| Retire all workloads | Remove the groups but keep a tracked file such as `bundles/README.md` so Git retains the root. |
| Pause for maintenance | Stop `tendpup.timer`, let any current sync finish, then start the timer when ready. Updating while paused leaves the timer stopped. |
| Roll back a change | Run `git revert` in the workload repository, push the revert and sync again. |

tendpup does not sandbox the workload repository beyond that fixed host-root denylist (which has no configuration knob), perform health checks, automatically roll back deployments, delete application data or prune Podman resources.

## Uninstall

Run as the workload user:

```sh
curl -fsSL https://raw.githubusercontent.com/mareastra/tendpup/main/deploy/uninstall.sh | sh
```

The uninstaller removes the `tendpup` binary, user units, mirror and staging
leftovers, but always keeps configuration and state under
`~/.config/tendpup` and `~/.local/state/tendpup`. It prints Next steps with
`rm -rf` commands for the directories that exist. It accepts no arguments and
does not prompt for confirmation.

## Development

| Command | Purpose |
| --- | --- |
| `make build` | Build the CLI locally. |
| `make test` | Run the Go tests. |
| `./check.sh` | Run the installer tests, shell checks, formatting check, vet and Go tests. |
| `make release` | Build Linux amd64 and arm64 archives and their checksums. |

Release tags use UTC calendar versions (`vYYYY.MM.DD.NN`), starting at `01` each day.

Release checklist: bump the default `VERSION` in `deploy/install.sh` (the single source of truth for the release pin), then tag and push the release. `make release VERSION=vYYYY.MM.DD.NN` refuses to build when the tag differs from the installer default.

## License

[Mozilla Public License 2.0](LICENSE)

Vibecoded with love.
