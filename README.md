# tendpup — keep rootless Podman Quadlets in sync with Git.

Reconcile Podman Quadlets from a Git repository. Each workload directory is a **restart group**: changing its container definition or a companion file restarts that group, while unchanged, running groups stay up. It is primarily for people running a single server who want to deploy and manage Podman Quadlets on it and do not want to deploy Kubernetes.

> **Trust the workload repository as deployment code.** Anyone who can merge into its default branch can deploy as the workload user. tendpup mirrors files into `~/.config/containers/systemd/tendpup/`; keep independently managed Quadlets outside that directory. A fixed preflight denylist rejects container options that would allow host-root escalation (privileged mode, host namespaces, dangerous capabilities/devices/security options, and bind mounts of sensitive host paths such as `/`), but it is not a sandbox and does not limit code running as the workload user.

## First sync

### 1. Install the Linux release

Run as the workload user:

```sh
curl -fsSL https://raw.githubusercontent.com/mareastra/tendpup/main/deploy/install.sh | sh
```

The installer downloads its pinned Linux release for your architecture by default, verifies the archive against the release `SHA256SUMS`, and installs the binary and user units. By default it never enables the timer: fresh installs and updates leave `tendpup.timer` stopped and disabled (an active or paused timer is stopped and disabled too), and the installer prints Next steps to configure the repo, run the first sync and enable the timer. Re-running the same command updates tendpup with the same default behavior. The former `--no-start` opt-out flag has been removed: passing it now fails as an unknown argument.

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

Piping the script, or running the downloaded `install.sh` in an empty directory, bootstraps the pinned release: it downloads and verifies the release archive, then executes the release's own `install.sh`. Local payload mode is an internal mechanism used by that bootstrap re-exec and the manual extracted-release flow; it is used only when the script is invoked as `install.sh` beside the complete extracted payload. A partial payload beside `install.sh` is refused rather than bootstrapped over.

### Installer options (opt-in)

Two flags change the default behavior. Download and inspect the installer first:

```sh
curl -fsSLO https://raw.githubusercontent.com/mareastra/tendpup/main/deploy/install.sh
less install.sh
sh ./install.sh --enable
sh ./install.sh --remove-legacy
```

- `--enable` enables and starts `tendpup.timer` after a successful install. On a fresh install, configure the repo and run the first sync before relying on the timer; the installer still prints Next steps when this flag is omitted.
- `--remove-legacy` removes a legacy `quadletward` binary, user units and mirror after a successful install. Legacy `~/.config/quadletward` and `~/.local/state/quadletward` directories are preserved. Without this flag, a detected legacy install is left untouched and the installer prints commands to remove it manually.

Both flags also work with the piped form (`curl -fsSL ... | sh -s -- --enable`), but inspect the downloaded script first as shown above. These flags and the new stopped-by-default behavior take effect with the next release once the installer pin is bumped; until then, the branch bootstrap installs the currently pinned release with its behavior.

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

Get the expected digest from a trusted source, such as the project's release page. A checksum from the same untrusted mirror as the archive does not establish authenticity. By default the installer leaves the timer stopped and disabled on fresh installs and updates (an active or paused timer is stopped and disabled) and prints Next steps. To enable and start the timer during install, inspect the downloaded script and pass `--enable`.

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

A sync fetches the default branch and validates the layout before changing services. It stops removed containers, mirrors group files, reloads systemd when needed and starts desired containers that are stopped. It also repairs local file drift. Only a successful sync advances the recorded commit; a concurrent sync fails rather than queuing.

**A failed fetch or missing root is not a request to delete workloads.** To make an intentional change:

| Task | Action |
| --- | --- |
| Retire one workload | Delete its whole group from Git. |
| Retire all workloads | Remove the groups but keep a tracked file such as `bundles/README.md` so Git retains the root. |
| Pause for maintenance | Stop `tendpup.timer`, let any current sync finish, then start the timer when ready. |
| Roll back a change | Run `git revert` in the workload repository, push the revert and sync again. |

tendpup does not sandbox the workload repository beyond that fixed host-root denylist (which has no configuration knob), perform health checks, automatically roll back deployments, delete application data or prune Podman resources.

## Migration from quadletward

This project was renamed from the previous GitHub account/repository
(`quadletward`) to `mareastra/tendpup` (GitHub account and repository). For an
existing installation:

- Move `~/.config/quadletward/config.json` to `~/.config/tendpup/config.json`
  manually, or let pyinfra write the new path. The runtime state directory is
  new (`~/.local/state/tendpup`); a fresh sync rebuilds it.
- `QUADLETWARD_VERSION` is no longer recognized; use `TENDPUP_VERSION` to pin
  a release.
- Previous releases carry `quadletward-*` asset names and are not
  bootstrappable with the new installer. Use the latest release.
- The installer detects a legacy `quadletward` binary, user units and mirror
  and leaves them untouched by default, printing commands to remove them.
  Pass `--remove-legacy` (after inspecting the downloaded script) to remove
  those legacy files after a successful `tendpup` install; `~/.config/quadletward`
  and `~/.local/state/quadletward` are always preserved. By default the new
  `tendpup` timer is left stopped and disabled.

**Disable the legacy `quadletward.timer` before enabling `tendpup.timer`.** If both timers are active, both binaries sync the same repository into different mirrors with no cross-binary lock; stop and disable the legacy timer first using the printed next steps, `--remove-legacy`, or `uninstall.sh`.

## Uninstall

Run as the workload user:

```sh
curl -fsSL https://raw.githubusercontent.com/mareastra/tendpup/main/deploy/uninstall.sh | sh -s -- [--yes] [--purge]
```

By default the uninstaller removes the `tendpup` binary, user units, mirror,
staging leftovers and any legacy `quadletward` equivalents, but keeps
configuration and state under `~/.config/tendpup`, `~/.config/quadletward`,
`~/.local/state/tendpup` and `~/.local/state/quadletward`, and prints Next
steps with `rm -rf` commands for the directories that exist. Pass `--purge` to
remove those directories too (it prints a confirmation). It prompts for
confirmation; add `--yes` for a non-interactive one-shot (required when piped
or stdin is not a terminal), which is handy on legacy hosts because the script
also removes the legacy `quadletward` installation.

## Development

| Command | Purpose |
| --- | --- |
| `make build` | Build the CLI locally. |
| `make test` | Run the Go tests. |
| `./check.sh` | Run the installer tests, shell checks, formatting check, vet and Go tests. |
| `make release` | Build Linux amd64 and arm64 archives and their checksums. |

Local builds use `git describe --tags --always --dirty`, falling back to `dev` when Git cannot describe the source. Release tags use UTC calendar versions (`vYYYY.MM.DD.NN`), starting at `01` each day.

Release checklist: bump the default `VERSION` in `deploy/install.sh` and the `EXPECTED_DEFAULT_VERSION` regression lock in `deploy/install_test.sh`, then tag and push the release. This README intentionally contains no current release tag. `make release VERSION=vYYYY.MM.DD.NN` refuses to build when the tag differs from the installer default or when `README.md` contains a digit-form release tag.

## License

[Mozilla Public License 2.0](LICENSE)
