# UniFi OS Server in Docker: Technical Documentation

For operators and developers of the image. The [project README](../README.md) holds the [Quick Start](../README.md#-quick-start).

> [!WARNING]
> **UniFi OS 5.x data does not carry over to 6.x.** The container refuses to start on a 5.x database layout. Upgrade by backup and restore into fresh volumes; see [Upgrading from 5.x to 6.x](#upgrading-from-5x-to-6x).

## Configuration

Compose passes these variables from your shell or from `./.env` into the container. `docker/build.env` only configures image builds.

| Variable | Default | Description |
| --- | --- | --- |
| `UOS_SYSTEM_IP` | none | Recommended. IP address or DNS name that UniFi devices use to reach this server, for example `unifi.example.com`. |
| `UOS_SHOW_JOURNAL` | `false` | `true` forwards the full systemd journal to `docker logs`. |
| `HARDWARE_PLATFORM` | none | `synology` applies Synology patches; they are also applied when the host reports Synology hardware. `synology-legacy` adds the RabbitMQ readiness workaround for older DSM systems. Any other value logs a warning and is ignored. |

### Fixed instance identifier (`UOS_UUID`)

The instance identifier is generated on first start and persisted in `/data/uos_uuid` (`./data/data/uos_uuid` on the host). A persisted identifier always takes precedence.

To set your own identifier before the first start, add this entry to `services.unifi-os-server.environment` in [`docker-compose.yaml`](../docker-compose.yaml), then set `UOS_UUID` in `./.env` or your shell. An entry in `.env` alone is not passed to the container.

```yaml
UOS_UUID: ${UOS_UUID:-}
```

The value must match `xxxxxxxx-xxxx-5xxx-[89ab]xxx-xxxxxxxxxxxx` (hexadecimal digits); an invalid value aborts initialization.

### Ports

| Port | Protocol | Required | Purpose |
| ---: | :---: | :---: | --- |
| `11443` | TCP | yes | UniFi OS web interface (container port 443) |
| `8080` | TCP | yes | Device communication |
| `3478` | UDP | yes | STUN and adoption |
| `10003` | UDP | yes | Device discovery |
| `8443` | TCP | no | UniFi Network application |

[`docker-compose.yaml`](../docker-compose.yaml) maps further optional ports, each commented with its purpose. Remove the mappings you do not use.

### Compose settings to keep

`docker-compose.yaml` already contains these. Keep them unless you know which UniFi OS component no longer needs them.

| Setting | Purpose |
| --- | --- |
| `cgroup: host` | systemd requires the host cgroup hierarchy |
| `/sys/fs/cgroup:/sys/fs/cgroup:rw` | cgroup mount for systemd |
| `cap_add: NET_RAW, NET_ADMIN` | Network configuration and device adoption |
| `tmpfs` for `/run`, `/run/lock`, `/tmp`, `/var/opt/unifi/tmp` | Writable in-memory paths for systemd and UniFi services |
| `./data/...` volumes | Persistent storage, including the 5.x detection mounts |
| `stop_signal: SIGRTMIN+3`, `stop_grace_period: 2m` | Clean systemd shutdown; Docker's default of 10 s kills MongoDB and PostgreSQL mid-shutdown |

`no-new-privileges` is intentionally absent: the UniFi service `ulp-go` elevates through setuid sudo, which that option blocks.

### Image tags

Image: [`giiibates/unifi-os-server`](https://hub.docker.com/r/giiibates/unifi-os-server)

| Tag | Moves | Use it for |
| --- | --- | --- |
| `latest` | With each newest stable release | Following upstream (the Compose default), major upgrades included |
| `<version>`, for example `6.0.24` | Only when that version is rebuilt | Pinning an exact UniFi OS Server version |

## Persistent data and updating

```bash
docker compose pull
docker compose up -d
```

`docker compose down` stops the container without deleting data. Keep every volume from `docker-compose.yaml` mounted: UniFi OS 6.x keeps its active data in the `/data` volume (`./data/data` on the host).

| Data | Path in the container |
| --- | --- |
| PostgreSQL clusters `14/apps` and `14/main` | `/data/postgresql/14/<cluster>/data` |
| MongoDB | `/data/unifi/data/db` |

`./data/var-lib-postgresql` and `./data/var-lib-mongodb` hold no 6.x data. Keep these mounts so the startup guard can detect 5.x databases.

| Installation | Startup behavior |
| --- | --- |
| Fresh installation with empty volumes | Starts normally |
| Existing 6.x installation using the paths above | Starts normally |
| MongoDB or PostgreSQL databases in `/var/lib/mongodb` or `/var/lib/postgresql` | Stops before initialization with exit code `69` and instructions in `docker compose logs` |

The guard only reads the mounted data; it neither migrates databases nor offers a bypass. Old databases block startup even when a 6.x database exists, because that database may come from a failed upgrade.

## Upgrading from 5.x to 6.x

Backup and restore is the supported procedure. 5.x images are built from [`legacy/v5`](https://github.com/Gill-Bates/unifi-os-server/tree/legacy/v5).

1. Check the preserved 5.x data directory for an existing Network backup (`.unf`), including files named `autobackup_*.unf`, and copy a usable backup outside `data/`. If the 5.x Network application is still running, you can also download a current Network backup from **Settings > Control Plane > Backups**. A Network `.unf` backup is different from a full UniFi OS backup (`.unifi`).
2. Run `docker compose down`, then copy the whole host `data/` directory offline with ownership and permissions preserved. Keep this copy until the new installation and restore are verified.
3. Move `data/` aside, for example to `data-v5-backup/`, and create the empty directories from the [Quick Start](../README.md#-quick-start), including the two database mounts. Do not copy raw database files into the new paths.
4. Run `docker compose pull` and `docker compose up -d`, complete UniFi OS setup, and restore the `.unf` file in the Network application under **Settings > Control Plane > Backups**. An existing `.unf` backup can be restored without starting the 5.x image. The Network application must be at least as new as the one that created the backup.
5. Keep the server address or update the device inform settings, verify sites and devices, and keep the 5.x instance stopped.

If no usable `.unf` backup exists, exporting one may require the matching 5.x image and its original data. If that image is unavailable, keep the old data copy untouched and do not start a 5.x image with data already initialized by 6.x.

A `.unf` file restores Network settings and device configurations only, not OS accounts, OS settings or other applications. See Ubiquiti's [backup and migration guide](https://help.ui.com/hc/en-us/articles/360008976393-Backups-and-Migration-in-UniFi). To roll back, restore the preserved volumes only with the matching 5.x image; never reuse 6.x volumes with 5.x.

### Alternative: move the database directories (unsupported, no warranty)

Instead of backup and restore, you can move the old database directories into the 6.x layout. This is unverified: the guard does not check whether 6.x accepts the 5.x files. Stop the container, back up `data/`, and move (do not copy) each directory. The target must be absent or empty.

| Data | Old container path | New container path |
| --- | --- | --- |
| MongoDB | `/var/lib/mongodb` | `/data/unifi/data/db` |
| PostgreSQL cluster `<major>/<name>` | `/var/lib/postgresql/<major>/<name>` | `/data/postgresql/<major>/<name>/data` |

Apply the paths to the host directories that your `docker-compose.yaml` maps to these container paths. 6.x runs PostgreSQL 14. File owners and settings that 5.x kept outside these databases are not carried over. The refusal message in `docker compose logs` lists the paths that apply to your data.

## Troubleshooting

```bash
docker compose logs -f
docker exec -it unifi-os-server diagnostics
docker exec unifi-os-server healthcheck
```

| Command | Exit codes |
| --- | --- |
| `healthcheck` | `0` ready, `1` not ready, `2` not determinable, `64` unknown argument |
| `diagnostics` | `0` all checks passed, `1` failures, warnings or unknown results, `2` required tools missing, `64` unknown argument, `70` internal error |

`healthcheck` is ready when systemd reports `running`, the UniFi Network application reports `READY` and TCP 8080 and 443 listen. `diagnostics` checks resources, services, databases, listeners, volumes and configuration; `--help` lists the thresholds and variables it reads, and `NO_COLOR=1` disables colour.

A recording of the `diagnostics` output is in the [README](../README.md#diagnostics).

### Full backup export fails

If the Control Plane cannot export all applications and settings, download individual application backups where available. In UniFi Network, use **Settings > Control Plane > Backups** to download a `.unf` file and store it outside the container's data directories. A `.unf` covers Network settings and device configurations only.

After a failed full export, check the most recent entries in the export log. Replace `unifi-os-server` with your container name if it differs.

```bash
docker exec unifi-os-server tail -n 25 /data/unifi-core/logs/backup.export.log
```

### Network update fails in the Control Plane

If the Control Plane cannot install a UniFi Network update, try the `uos` installer inside the container. [Download a Network backup](#full-backup-export-fails) first and plan for a Network service restart.

```bash
docker exec unifi-os-server uos runnable current-version unifi
docker exec unifi-os-server uos runnable latest-versions unifi
```

Use the full `release.version` from the second command if it is newer than the installed version. Replace `unifi-os-server` with your container name if it differs.

```bash
docker exec unifi-os-server uos runnable install --version '<release-version>' unifi
docker exec unifi-os-server uos runnable current-version unifi
```

Check that the final command reports the requested version and that the Network application opens. If installation fails, check the command output and `/data/unifi-core/logs/uos.log` in the container.

### Network update missing after recreating the container

A UniFi Network update is installed into the container file system. The package hook also copies the `.deb` to `/persistent/dpkg/<codename>/packages`, and the restore service installs it from there when the container is recreated. If that copy is missing, the recreated container starts with the bundled Network version, which can refuse a database that the newer version already migrated.

`diagnostics` reports this in the Configuration section:

| Row | Result | Meaning |
| --- | --- | --- |
| `Network package` | `FAIL`, state other than `ii` | dpkg did not finish the update, for example after an interrupted configure step. |
| `Network restore cache` | `WARN` | The installed version was installed by an update, but the cache holds no `.deb` for it. |

To repair either state, reinstall the downloaded packages inside the running container and check the result. The downloads are in `/data/uos/downloads/`; install every package of the interrupted update in one call.

```bash
docker exec -it unifi-os-server sh -c 'apt-get install -y --reinstall /data/uos/downloads/<unifi-package>.deb [<other-package>.deb ...]'
docker exec unifi-os-server dpkg -l unifi
docker exec unifi-os-server sh -c "ls /persistent/dpkg/*/packages | grep '^unifi_'"
```

Replace the placeholders with the file names listed in `/data/uos/downloads/`. `dpkg -l unifi` must show `ii`, and the `.deb` of the installed version must appear in the cache.

## Building and releases

`docker/build.sh` reads defaults from [`docker/build.env`](../docker/build.env), needs Bash 4.4 or newer and a Docker host, and downloads the official installer (about 1.7 GB). It runs privileged systemd containers, so it normally runs in CI.

```mermaid
flowchart LR
    A["Official installer<br>(Ubiquiti download API)"] --> B["Extractor container<br>(Podman)"]
    B -->|"uosserver.tar"| C["docker load<br>uosserver:version-arch"]
    C --> D["Dockerfile.runtime<br>+ diagnostics zipapp"]
    D --> E["Validation"]
    E --> F["Release workflow<br>publishes"]
```

Figure: build flow per architecture. The extractor runs the official installer non-interactively, exports the inner `uosserver` image from Podman storage, and `Dockerfile.runtime` turns it into the runtime image with the `diagnostics` zipapp built once from `docker/uos_diagnostics/`.

To build one architecture locally (`docker/build.sh --help` lists all settings):

```bash
PLATFORMS=linux/amd64 PUSH=false docker/build.sh
```

`docker/build.sh` produces local images. `PUSH=true` is rejected by it; the release workflow publishes. Use `SKIP_VALIDATION=true` only for local investigation.

The workflows in `.github/workflows/`:

| Workflow | Purpose |
| --- | --- |
| `01-ci.yml` | Regression tests and static checks |
| `02-check-updates.yml` | Daily at 06:07 UTC; dispatches `03-docker-build.yml` for a new upstream version |
| `03-docker-build.yml` | Builds, scans with Trivy and publishes both architectures; inputs `version` (empty means newest), `push` and `enforce_trivy_gate` |
| `04-close-stale-issues.yml` | Daily at 02:07 UTC; closes inactive issues |

Release behavior of `03-docker-build.yml`:

- A version of the major in `.github/served-major` builds from the dispatched commit; an older major builds from the branch `legacy/v<major>`, which must exist.
- A version tag that already exists is replaced, and so is its GitHub release.
- `latest` moves only to the newest stable version at Ubiquiti and never backwards.
- `docker/build.sh` validates each architecture image (readiness, diagnostics, restart, recreate with persisted data) before it is published. The criteria are in `docker/build.sh` and `docker/lib/release-gate.sh`. Failed diagnostics checks block; warnings and `UNKNOWN` results do not.
- Trivy scans each architecture image. A valid scan result is required before an image is published: a scan that did not run or whose result cannot be read blocks the push. Vulnerability findings do not block, unless `enforce_trivy_gate` is `true`.

### Vulnerability scanning

Trivy may report HIGH or CRITICAL vulnerabilities in upstream UniFi OS Server components. Fixes depend on Ubiquiti and arrive here with an updated upstream release. Each release lists the Trivy counts per architecture.

## Development

Needs Node.js, Bash, ShellCheck and [uv](https://docs.astral.sh/uv/), which fetches Python 3.9 and the pinned dev tools from `uv.lock`. `.github/workflows/01-ci.yml` runs the same checks:

```bash
node --test tests/*.test.js
bash tests/entrypoint-regression.sh
bash tests/release-gate-regression.sh
git ls-files -z '*.sh' | xargs -0 shellcheck -S warning
uv run --python 3.9 --locked --group dev ruff check .
uv run --python 3.9 --locked --group dev ruff format --check .
uv run --python 3.9 --locked --group dev pytest -p no:cacheprovider -q
```
