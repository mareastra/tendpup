# quadletward — keep rootless Podman Quadlets in sync with Git.

Reconcile Podman Quadlets from a Git repository. Each workload directory is a **restart group**: changing its container definition or a companion file restarts that group, while unchanged, running groups stay up.

> **Trust the workload repository as deployment code.** Anyone who can merge into its default branch can deploy as the workload user. quadletward mirrors files into `~/.config/containers/systemd/quadletward/`; keep independently managed Quadlets outside that directory. A fixed preflight denylist rejects container options that would allow host-root escalation (privileged mode, host namespaces, dangerous capabilities/devices/security options, and bind mounts of sensitive host paths such as `/`), but it is not a sandbox and does not limit code running as the workload user.

## First sync

### 1. Install the Linux release

Run as the workload user:

```sh
curl -fsSL https://raw.githubusercontent.com/zero-drift-ops/quadletward/main/deploy/install.sh | sh
```

The installer downloads the pinned Linux release for your architecture (`v2026.12.20.01` by default; bumped per release), verifies the archive against the release `SHA256SUMS`, and installs the binary and user units. On a fresh installation, the timer is stopped and disabled, and the installer prints the enable sequence while you configure the first sync. Re-running the same command updates quadletward and preserves the timer's prior active or paused state. Fresh installs no longer enable the timer automatically, and the former `--no-start` opt-out flag has been removed: passing it now fails as an unknown argument.

Pin a specific release by passing `QUADLETWARD_VERSION` to the `sh` side of the pipe:

```sh
curl -fsSL https://raw.githubusercontent.com/zero-drift-ops/quadletward/main/deploy/install.sh | QUADLETWARD_VERSION=v2026.12.20.01 sh
```

To inspect the installer before running it, download it to a file first:

```sh
curl -fsSLO https://raw.githubusercontent.com/zero-drift-ops/quadletward/main/deploy/install.sh
less install.sh
sh ./install.sh
```

Piping the script, or running the downloaded `install.sh` in an empty directory, bootstraps the pinned release: it downloads and verifies the release archive, then executes the release's own `install.sh`. Local payload mode is an internal mechanism used by that bootstrap re-exec and the manual extracted-release flow; it is used only when the script is invoked as `install.sh` beside the complete extracted payload. A partial payload beside `install.sh` is refused rather than bootstrapped over.

### Manual install / verify before running

Download and verify the Linux release archive yourself. Choose the [amd64](https://github.com/zero-drift-ops/quadletward/releases/download/v2026.12.20.01/quadletward-v2026.12.20.01-linux-amd64.tar.gz) or [arm64](https://github.com/zero-drift-ops/quadletward/releases/download/v2026.12.20.01/quadletward-v2026.12.20.01-linux-arm64.tar.gz) archive. Run the following as the workload user in an empty directory. Set `arch=arm64` for ARM Linux.

```sh
(
  set -eu
  tag=v2026.12.20.01
  arch=amd64
  dir="quadletward-$tag-linux-$arch"
  base="https://github.com/zero-drift-ops/quadletward/releases/download/$tag"
  curl -fLO "$base/$dir.tar.gz"
  curl -fLO "$base/SHA256SUMS"
  awk -v file="$dir.tar.gz" '$2 == file' SHA256SUMS | sha256sum -c -
  tar -xzf "$dir.tar.gz"
  cd "$dir"
  ./install.sh
)
```

Get the expected digest from a trusted source, such as the project's release page. A checksum from the same untrusted mirror as the archive does not establish authenticity. On a fresh installation, the timer is left stopped and disabled while you configure the first sync; the installer prints the enable sequence.

### 2. Point quadletward at your workloads

Set `~/.config/quadletward/config.json` to your repository and workload directory:

```json
{
  "repo": "git@example.org:operator/workloads.git",
  "root": "bundles"
}
```

`root` is relative to the repository; use `.` for the repository root. Git uses the workload user's SSH configuration. Provision the deploy key, known hosts, external mounts, Podman secrets and shared `.network` Quadlets separately.

### 3. Sync once, then enable the timer

```sh
quadletward sync && systemctl --user enable --now quadletward.timer
```

The manual sync prints to the terminal. If it succeeds, the timer takes over. Read scheduled sync logs with `journalctl --user -u quadletward.service`.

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

A sync fetches the default branch and validates the layout before changing services. It stops removed containers, mirrors group files, reloads systemd when needed and starts desired containers that are stopped. It also repairs local file drift. Only a successful sync advances the recorded commit; a concurrent sync fails rather than queuing.

**A failed fetch or missing root is not a request to delete workloads.** To make an intentional change:

| Task | Action |
| --- | --- |
| Retire one workload | Delete its whole group from Git. |
| Retire all workloads | Remove the groups but keep a tracked file such as `bundles/README.md` so Git retains the root. |
| Pause for maintenance | Stop `quadletward.timer`, let any current sync finish, then start the timer when ready. |
| Roll back a change | Run `git revert` in the workload repository, push the revert and sync again. |

quadletward does not sandbox the workload repository beyond that fixed host-root denylist (which has no configuration knob), perform health checks, automatically roll back deployments, delete application data or prune Podman resources.

## Development

| Command | Purpose |
| --- | --- |
| `make build` | Build the CLI locally. |
| `make test` | Run the Go tests. |
| `./check.sh` | Run the installer tests, shell checks, formatting check, vet and Go tests. |
| `make release` | Build Linux amd64 and arm64 archives and their checksums. |

Local builds use `git describe --tags --always --dirty`, falling back to `dev` when Git cannot describe the source. Release tags use UTC calendar versions (`vYYYY.MM.DD.NN`), starting at `01` each day.

Release checklist: bump the default `VERSION` in `deploy/install.sh`, the `EXPECTED_DEFAULT_VERSION` literal in `deploy/install_test.sh`, and the tag mentions in this README, then tag and push the release. `make release VERSION=vYYYY.MM.DD.NN` refuses to build when the tag differs from the installer default or the README release tags.

## License

[Mozilla Public License 2.0](LICENSE)
