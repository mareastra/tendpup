# quadletward — keep rootless Podman Quadlets in sync with Git.

quadletward reconciles one user's Podman containers from Git. It owns only `~/.config/containers/systemd/quadletward/`. The upstream repository is trusted deployment code: permission to merge into its default branch is permission to deploy as that user.

## Download and install

Releases are Linux archives for amd64 and arm64, tagged with UTC calendar versions (`vYYYY.MM.DD.NN`, for example `v2026.12.15.01`). Download the archive and checksums for your architecture:

```sh
VERSION=2026.12.15.01
curl -LO "https://github.com/zero-drift-ops/quadletward/releases/download/v${VERSION}/quadletward-v${VERSION}-linux-amd64.tar.gz"
curl -LO "https://github.com/zero-drift-ops/quadletward/releases/download/v${VERSION}/quadletward-v${VERSION}-linux-arm64.tar.gz"
curl -LO "https://github.com/zero-drift-ops/quadletward/releases/download/v${VERSION}/SHA256SUMS"
# Verify the archive for your architecture before extracting it.
grep " quadletward-v${VERSION}-linux-amd64.tar.gz$" SHA256SUMS | sha256sum -c -
tar -xzf "quadletward-v${VERSION}-linux-amd64.tar.gz"
cd "quadletward-v${VERSION}-linux-amd64"
./install.sh --no-start
```

Verify the archive digest before extracting it. The expected digest must come from a trusted source, such as the `SHA256SUMS` file downloaded from the release page over HTTPS or a digest published separately by the maintainers; a checksum served only by the same untrusted host as the archive does not establish authenticity. On ARM Linux, verify and extract the `arm64` archive instead. The archive contains the executable, systemd units, installer, example configuration and `LICENSE`.

## Configuration

Install the Linux release as the workload user with `./install.sh --no-start`. Set `~/.config/quadletward/config.json`:

```json
{
  "repo": "git@example.org:operator/workloads.git",
  "root": "bundles"
}
```

`root` is relative to the Git repository (`.` means the whole repository). Git uses the user's SSH configuration. Provision the deploy key, known hosts, mounted data disk, Podman secrets and shared `.network` Quadlets separately. Keep provisioned Quadlets outside `quadletward/`, for example in `~/.config/containers/systemd/infra/`.

## Workloads

Each directory directly under `root` is one restart group. It must have at least one `.container`. Container service names must be unique across groups and must not collide with unmanaged services. Keep ordinary companion files in the group, for example:

```
bundles/
  README.md
  proxy/
    proxy.container
    config/proxy.conf
  app/
    app.container
    config/app.env
```

Reference Git-managed files relative to the Quadlet (`Volume=./config/proxy.conf:/etc/proxy/proxy.conf:ro,Z` or `EnvironmentFile=./config/app.env`). Use absolute paths for external mounts. Never put secret values or persistent application data in the workload repo. Network, volume and other non-container Quadlets do not belong here.

Use ordinary files, not symlinks or drop-in directories. Use direct `.container` filenames for service names rather than templates, aliases or custom service names. Moving a group does not give its containers a new namespace.

## Operation

Run `quadletward sync` once, then `systemctl --user enable --now quadletward.timer`. Scheduled syncs log to `journalctl --user -u quadletward.service`; manual syncs print to the terminal.

Sync fetches the default branch, checks the desired layout, mirrors group files, stops removed containers, reloads systemd and restarts containers in changed groups. It repairs local drift and starts desired containers that were stopped manually. An unchanged, running container is not restarted. Only a successful sync advances the recorded commit. A concurrent sync fails rather than queuing. No health checks, automatic rollback, data deletion or Podman resource pruning.

A missing root or failed fetch does **not** mean “delete everything.” To retire an app, delete its whole group. To retire all apps, leave `bundles/README.md` so Git retains the empty-of-workloads root. For maintenance, stop the timer and let any current sync finish; start the timer again when done. Roll back workload changes with `git revert`.

## Development

`make build` builds the CLI; `make test` runs the Go tests. `./check.sh` also checks formatting, vet and the release installer. `make release` builds Linux amd64 and arm64 archives. `VERSION` defaults to `git describe --tags --always --dirty`, or `dev` outside a Git repository.

## License

quadletward is licensed under the Mozilla Public License 2.0. See [LICENSE](LICENSE).
