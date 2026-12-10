<p align="center">
  <img src=".github/static/ubiquiti.png" alt="UniFi logo" width="160">
</p>

> [!WARNING]
> **UniFi OS 5.x data does not carry over to 6.x.** The container refuses to start on a 5.x database layout. Upgrade by backup and restore into fresh volumes; see [Upgrading from 5.x to 6.x](#upgrading-from-5x-to-6x).

<h2 align="center">UniFi OS Server in Docker Compose</h2>

<p align="center">
  <a href="https://github.com/Gill-Bates/unifi-os-server/releases"><img src="https://img.shields.io/github/v/release/Gill-Bates/unifi-os-server?logo=github&logoColor=white" alt="GitHub Release"></a>
  <a href="https://hub.docker.com/r/giiibates/unifi-os-server"><img src="https://img.shields.io/docker/pulls/giiibates/unifi-os-server?logo=docker&logoColor=white" alt="Docker Pulls"></a>
  <a href="https://hub.docker.com/r/giiibates/unifi-os-server"><img src="https://img.shields.io/badge/Platform-linux%2Famd64%20%7C%20linux%2Farm64-lightgrey?logo=linux&logoColor=white" alt="Supported Platforms"></a>
  <a href="https://github.com/Gill-Bates/unifi-os-server/actions/workflows/03-docker-build.yml"><img src="https://github.com/Gill-Bates/unifi-os-server/actions/workflows/03-docker-build.yml/badge.svg" alt="Docker Build"></a>
  <a href="https://github.com/Gill-Bates/unifi-os-server/actions/workflows/02-check-updates.yml"><img src="https://github.com/Gill-Bates/unifi-os-server/actions/workflows/02-check-updates.yml/badge.svg" alt="Check Updates"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-Apache%202.0-blue.svg" alt="License"></a>
</p>
<p align="center">
  <a href="#-quick-start"><img src="https://img.shields.io/badge/Quick%20Start-168B75?style=for-the-badge&logo=docker&logoColor=white" alt="Quick Start"></a>
  <a href="https://hub.docker.com/r/giiibates/unifi-os-server"><img src="https://img.shields.io/badge/Docker%20Hub-34495E?style=for-the-badge&logo=docker&logoColor=white" alt="Docker Hub"></a>
  <a href="https://github.com/Gill-Bates/unifi-os-server/releases"><img src="https://img.shields.io/badge/Releases-34495E?style=for-the-badge&logo=github&logoColor=white" alt="Releases"></a>
</p>

---

## ✨ Features

| Category | Highlights |
|---|---|
| **Official software** | The internal `uosserver` image is extracted from the official Ubiquiti installer and wrapped in a systemd runtime image |
| **Multi-architecture** | `amd64` and `arm64` under one manifest, tagged `latest` and `<version>` |
| **Persistent data** | All UniFi state lives in bind mounts under `./data` and survives container recreation |
| **Automatic builds** | A daily workflow checks for new UniFi OS Server releases and builds the matching image |
| **Diagnostics** | Built-in `diagnostics` command checks services, databases, ports, disk space, mounts, and journal errors |
| **Security scanning** | Every release lists the Trivy CRITICAL and HIGH counts per architecture |
| **Synology** | Optional runtime patches with `HARDWARE_PLATFORM=synology` |

---

## 🚀 Quick Start

| Requirement | Value |
|---|---|
| Host | Linux with cgroup v2 |
| Container runtime | Docker Engine with the Docker Compose plugin (`docker compose version`) |
| Memory | At least 2 GB for the container; 3 GB or more recommended |
| Storage | At least 10 GB free at installation |
| Network | Free host ports for the mappings in [Ports](#ports) |

```sh
git clone https://github.com/Gill-Bates/unifi-os-server.git
cd unifi-os-server
mkdir -p data/{persistent,var-log,data,srv,var-lib-unifi,var-lib-postgresql,var-lib-mongodb,etc-rabbitmq-ssl}
# Replace the placeholder with the IP address or DNS name your UniFi devices can reach
printf 'UOS_SYSTEM_IP=%s\n' 'REPLACE_WITH_YOUR_HOST_IP' > .env
docker compose up -d
```

Open `https://<server-ip>:11443` and accept the self-signed certificate. `docker compose logs -f` follows the startup.

`UOS_SYSTEM_IP` is recommended for reliable device adoption; the container also starts without it.

---

## Updating

```sh
docker compose pull
docker compose up -d
```

`docker compose down` stops the container without deleting data.

Keep every volume from `docker-compose.yaml` mounted. UniFi OS 6.0.24 keeps its active data inside the `/data` volume (`./data/data` on the host). Without that mount the data is lost when the container is recreated.

| Data | Path in the container |
|---|---|
| PostgreSQL clusters `14/apps` and `14/main` | `/data/postgresql/14/<cluster>/data` |
| MongoDB | `/data/unifi/data/db` |

`./data/var-lib-postgresql` (`/var/lib/postgresql`) and `./data/var-lib-mongodb` (`/var/lib/mongodb`) hold no 6.x data. Keep these mounts so the startup guard can detect 5.x databases.

The entrypoint creates, drops, renames or modifies no PostgreSQL cluster, database, role or data directory.

| Installation | Startup behavior |
|---|---|
| Fresh installation with empty volumes | Starts normally |
| Existing 6.x installation using the paths above | Starts normally |
| MongoDB or PostgreSQL databases in `/var/lib/mongodb` or `/var/lib/postgresql` | Stops before initialization with exit code `69` and instructions in `docker compose logs` |

The guard only reads the mounted data; it neither migrates databases nor offers a bypass. Old databases block startup even when a 6.x database exists, because that database may come from a failed upgrade. Two paths resolving to the same database directory count as one.

### Upgrading from 5.x to 6.x

1. On the last working 5.x instance, download a Network backup (`.unf`) from **Settings > Control Plane > Backups**, store it outside `data/`, and record the exact 5.x image tag. If 6.x already stopped at the guard, export the backup with that 5.x image and your preserved 5.x volumes; never point 5.x at databases created by 6.x.
2. Run `docker compose down`, then copy the whole host `data/` directory offline with ownership and permissions preserved.
3. Move `data/` aside, for example to `data-v5-backup/`, and create the empty directories from [Quick Start](#-quick-start), including the two database mounts. Do not copy raw database files into the new paths.
4. Run `docker compose pull` and `docker compose up -d`, complete UniFi OS setup, and restore the `.unf` file under **Settings > Control Plane > Backups**. The Network application must be at least as new as the one that created the backup.
5. Keep the server address or update the device inform settings, verify sites and devices, and keep the 5.x instance stopped.

A `.unf` file restores Network settings and device configurations only, not OS accounts, OS settings or other applications. See Ubiquiti's [backup and migration guide](https://help.ui.com/hc/en-us/articles/360008976393-Backups-and-Migration-in-UniFi). To roll back, restore the preserved volumes with the previous 5.x image tag; never reuse 6.x volumes with 5.x.

#### Alternative: move the database directories (unsupported, no warranty)

Instead of backup and restore, you can move the old database directories into the 6.x layout. This path is not verified: it is unknown whether 6.x accepts 5.x database files of every version, and the guard does not check it. Stop the container, keep a full copy of `data/`, then move each directory; the target must be absent or empty, and nothing may stay behind in the old path, otherwise the guard keeps refusing.

| Data | Old container path | New container path |
|---|---|---|
| MongoDB | `/var/lib/mongodb` | `/data/unifi/data/db` |
| PostgreSQL cluster `<major>/<name>` | `/var/lib/postgresql/<major>/<name>` | `/data/postgresql/<major>/<name>/data` |

Apply the paths to the host directories that your `docker-compose.yaml` maps to these container paths; with the default file, `/data` is `./data/data`, `/var/lib/mongodb` is `./data/var-lib-mongodb` and `/var/lib/postgresql` is `./data/var-lib-postgresql`.

The 6.x image runs PostgreSQL 14. Moved files can carry a numeric owner that does not exist in the image; see [Ownership of carried-over data](#ownership-of-carried-over-data). Settings that 5.x kept outside these databases do not move with them. The refusal message in `docker compose logs` lists the paths that apply to your data.

---

## Troubleshooting

```sh
docker compose logs -f
docker exec -it unifi-os-server diagnostics
docker exec unifi-os-server healthcheck
```

`healthcheck` answers one question: is the server ready? It checks that systemd reports `running`, that the UniFi Network application reports ready, and that TCP 8080 and 443 listen. Exit code `0` means ready, `1` not ready, `2` not determinable (treated as not ready), `64` bad argument.

| `diagnostics` exit code | Meaning |
|:---:|---|
| `0` | All checks passed |
| `1` | Warnings or failures |
| `2` | Required tools are missing |
| `64` | Unknown argument |
| `70` | Internal error in the tool (a bug, not a finding) |
| `130` / `143` | Interrupted (SIGINT / SIGTERM) |

`diagnostics --help` lists the options; `NO_COLOR=1` disables colour. The tool is written in Python (standard library only) and ships as one file, `/usr/local/bin/diagnostics`, a zipapp that `docker/build.sh` builds once from `docker/uos_diagnostics/`, so amd64 and arm64 images carry the same archive. The image needs `python3` 3.9 or newer; the release gate checks this on both architectures.

<p align="center">
  <img src=".github/static/diagnostics.gif" alt="diagnostics command output">
</p>

`diagnostics` also reports the numeric owner of the active PostgreSQL and MongoDB data directories and log files ("File Ownership"), which PostgreSQL cluster a component depends on and which one it demonstrably uses ("PostgreSQL Service Mapping"), and units in `start-limit-hit` ("Start Limits"). The mapping stays `UNKNOWN` until an established connection or a readable connection setting proves it; a systemd `After=`, `Requires=` or `BindsTo=` alone does not. The tool only reads; it never changes owners, databases, units or volumes.

### Ownership of carried-over data

Data that was copied from another installation can carry a numeric owner that does not exist in this image. The following procedure repairs ownership on identified paths. For a major-version upgrade, follow [Upgrading from 5.x to 6.x](#upgrading-from-5x-to-6x).

Symptoms in `docker exec unifi-os-server journalctl -b -u 'postgresql@*' -u ulp-go`:

```text
postgresql@14-main[313]: Error: The cluster is owned by user id 10100 which does not exist
postgresql@14-main: Can't open PID file ... Failed with result 'protocol'
postgresql@14-main[313]: Error: Could not open logfile /var/log/postgresql/postgresql-14-main.log
ulp-go.service: Start request repeated too quickly.
```

1. Find the affected paths and their numeric owner. In the observed case `id postgres` printed `uid=100 gid=104`, the main cluster and its logs were `10100:104`, and `getent passwd 10100` printed nothing. The "File Ownership" section of `diagnostics` lists the same paths.

    ```sh
    docker exec unifi-os-server id postgres
    docker exec unifi-os-server getent passwd 10100
    docker exec unifi-os-server stat -c '%u:%g %n' /data/postgresql/14/main/data/PG_VERSION /data/postgresql/14/apps/data/PG_VERSION
    docker exec unifi-os-server ls -ln /var/log/postgresql
    ```

2. Back up `./data` on the host.
3. Verify the target user. The cluster that the image created itself (`apps`) shows the owner the service user must have; it must equal the `uid` of `id postgres`. Continue only when the affected paths differ from it and their uid does not resolve.
4. Stop the services that use the cluster.

    ```sh
    docker exec unifi-os-server systemctl stop ulp-go unifi-identity-update postgresql@14-main
    ```

5. Correct the owner on the identified paths only. In the observed case that was the main cluster directory, whose 4353 files all carried the old owner, and its log files. Do not run `chown -R` on `/data`, `/var/log` or other directories that hold files of other owners.

    ```sh
    docker exec unifi-os-server chown -R postgres /data/postgresql/14/main
    docker exec unifi-os-server chown postgres /var/log/postgresql/postgresql-14-main.log
    docker exec unifi-os-server find /data/postgresql/14/main ! -user postgres
    ```

6. Start the cluster, then reset the start limit of the services that reached it and start them.

    ```sh
    docker exec unifi-os-server systemctl start postgresql@14-main
    docker exec unifi-os-server systemctl reset-failed ulp-go unifi-identity-update
    docker exec unifi-os-server systemctl start ulp-go unifi-identity-update
    ```

7. Check the result.

    ```sh
    docker exec unifi-os-server pg_lsclusters
    docker exec unifi-os-server systemctl --failed
    docker exec unifi-os-server healthcheck
    docker exec unifi-os-server diagnostics
    ```

`diagnostics` lists the `networkd-dispatcher` entries `UnknownState` with operational state `-` as known, non-blocking information. All other journal errors stay listed.

---

## Configuration

The Compose file passes these variables from your shell or `./.env` into the container. `docker/build.env` only configures image builds with `docker/build.sh`.

| Variable | Default | Usage | Description |
|---|:---:|:---:|---|
| `UOS_SYSTEM_IP` | — | Recommended | Hostname or IP that UniFi devices use to reach this server, for example `unifi.example.com` |
| `UOS_SHOW_JOURNAL` | `false` | Optional | `true` forwards the full systemd journal to `docker logs` |
| `HARDWARE_PLATFORM` | — | Synology only | `synology` enables the Synology runtime patches |

<details>
<summary><strong>Fixed instance identifier (<code>UOS_UUID</code>)</strong></summary>

<br>

The instance identifier is generated on first start and persisted in `/data/uos_uuid` (`./data/data` on the host). An existing persisted identifier always takes precedence.

To set your own identifier before the first start, add this entry to `services.unifi-os-server.environment` in `docker-compose.yaml`, then set `UOS_UUID` in `./.env` or your shell. An entry in `.env` alone is not passed to the container.

```yaml
UOS_UUID: ${UOS_UUID:-}
```

The value must match `xxxxxxxx-xxxx-5xxx-[89ab]xxx-xxxxxxxxxxxx`; an invalid value aborts initialization.

</details>

---

## Ports

| Port | Protocol | Required | Purpose |
|---:|:---:|:---:|---|
| `11443` | TCP | ✔ | UniFi OS web interface |
| `8080` | TCP | ✔ | Device communication |
| `3478` | UDP | ✔ | STUN and adoption |
| `10003` | UDP | ✔ | Device discovery |
| `8443` | TCP | | UniFi Network application |

`docker-compose.yaml` maps further optional ports, each commented with its purpose. Remove the mappings you do not use.

---

## Runtime Settings

`docker-compose.yaml` already contains these settings. Do not remove them unless you know which UniFi OS component no longer needs them.

| Setting | Value | Why it is needed |
|---|---|---|
| `cgroup` | `host` | systemd requires the host cgroup hierarchy |
| `cap_add` | `NET_RAW`, `NET_ADMIN` | Network configuration and device adoption |
| `tmpfs` | `/run`, `/run/lock`, `/tmp`, `/var/opt/unifi/tmp` | systemd and UniFi services need writable in-memory paths at startup |
| `volumes` | `/sys/fs/cgroup:/sys/fs/cgroup:rw` | cgroup mount for systemd inside the container |
| `volumes` | `./data/...` | Persistent storage |
| `stop_signal` | `SIGRTMIN+3` | Lets systemd shut down cleanly instead of being killed |

---

## Security Notice

> [!WARNING]
> Trivy may report **HIGH** or **CRITICAL** vulnerabilities in this image. Findings in upstream UniFi OS Server components need fixes from Ubiquiti; they are included here once an updated upstream release is available.

---

<details>
<summary><strong>Technical build flow</strong></summary>

<br>

`docker/build.sh` loads the configuration, resolves the official UniFi OS Server installer URLs, builds one image per requested architecture, validates the runtime image, and optionally publishes the architecture images and multi-architecture manifests.

```mermaid
flowchart TD
    A["docker/build.sh"] --> B["Load configuration"]
    B --> C["Resolve installer URLs"]
    C --> D["Validate requested platforms"]
    D --> Z["Build diagnostics zipapp once from docker/uos_diagnostics/ (sha256)"]
    Z --> E["For each platform: amd64 / arm64"]

    subgraph ARCH_BUILD["Per-architecture build"]
        direction TB
        F["1 · Build extractor image"]
        G["2 · Run extractor container"]
        H["Run official Ubiquiti installer"]
        I["Installer imports internal uosserver image into Podman"]
        J["Export /output/uosserver.tar"]
        K["3 · Load extracted image into Docker"]
        L["Tag uosserver:version-arch"]
        M["4 · Build runtime image (adds the zipapp as /usr/local/bin/diagnostics)"]
        N["Final image: image:version-arch"]
        O["5 · Validate runtime image with compose mounts: 1 release gate (healthcheck: systemd running, Network app READY, TCP 8080 and 443 listening); 2 diagnostics (archive sha256, full run, technical errors block); 3 restart; 4 container recreate with state check"]
        P["Write provenance metadata"]

        F --> G --> H --> I --> J --> K --> L --> M --> N --> O --> P
    end

    E --> ARCH_BUILD
    P --> Q{"PUSH = true?"}

    Q -->|No| R["Keep local images only"]
    Q -->|Yes| S["Push architecture images"]

    S --> T{"Single arch or multi arch?"}
    T -->|Single arch| U["Tag and push: version only, never latest"]
    T -->|Multi arch| V["Create and push the version manifest from the pushed digests; latest only via the CI release workflow"]

    R --> W["Build complete"]
    U --> W
    V --> W
```

Release criteria. An image is published only when all of these hold on both `amd64` and `arm64`:
- the release gate passed: runtime healthcheck, a complete diagnostics run with findings classified (findings never block, a technical diagnostics error does), restart, and container recreate with the data preserved and no destructive change to existing data;
- the pushed digest carries exactly the image ID recorded by that passed gate, and the manifest step checks this again against the registry before it pushes anything;
- both images carry the same diagnostics archive (equal sha256).

`latest` moves only to those two digests, and only after the version manifest is pushed. On any failure it stays unchanged. The daily update check dispatches `promote_latest=auto`: minor updates are promoted automatically, while a major upgrade (higher major than the version behind `latest`) is published as its version tag only. After you reviewed that build, dispatch `03-docker-build.yml` with `promote_latest=true` (and `force_retag=true`, because the rebuild gets new digests for the existing version tag) to move `latest`.

The extractor container runs the official installer non-interactively. The installer imports the internal `uosserver` image into Podman storage, the extractor exports it as `/output/uosserver.tar`, and `docker load` turns it into the base image for `Dockerfile.runtime`.

```mermaid
flowchart TB
    subgraph HOST["Docker host / CI runner"]
        direction TB
        A["docker/build.sh"] --> B["Dockerfile.extractor"]
        B --> C["Extractor image"]

        subgraph EXTRACTOR["Extractor container"]
            direction TB
            D["Official UniFi OS Server installer"]
            E["Installer runs non-interactively"]
            F["Podman storage"]
            G["Internal uosserver image"]
            H["Exported archive: /output/uosserver.tar"]

            D --> E --> F --> G --> H
        end

        C --> EXTRACTOR
        H --> I["docker load"]
        I --> J["Extracted base image: uosserver:version-arch"]
        J --> K["Dockerfile.runtime"]
        P["diagnostics.pyz (build context diagnostics-pyz)"] --> K
        K --> L["Runtime image: image:version-arch"]
        L --> M["Release gate and runtime validation"]
        M --> N["Push arch image"]
        N --> O["Multi-arch manifest: version (latest via CI release)"]
    end
```

</details>

---

## Development

The CI workflow `.github/workflows/01-ci.yml` runs these checks; locally they need Node.js, Bash, ShellCheck and [uv](https://docs.astral.sh/uv/), which fetches Python 3.9 and the pinned dev tools from `uv.lock`.

```sh
node --test tests/*.test.js
bash tests/entrypoint-regression.sh
bash tests/release-gate-regression.sh
git ls-files -z '*.sh' | xargs -0 shellcheck -S warning
uv run --python 3.9 --locked --group dev ruff check .
uv run --python 3.9 --locked --group dev ruff format --check .
uv run --python 3.9 --locked --group dev pytest -p no:cacheprovider -q
```

The image build itself (`docker/build.sh`, `03-docker-build.yml`) downloads the official installer (about 1.7 GB) and runs privileged systemd containers, so it normally runs in CI; `docker/build.sh --help` lists its settings.

`docker/build.sh` validates every image with the release gate before it publishes anything.
`SKIP_VALIDATION=true` together with `PUSH=true` is refused, because it would publish an
unvalidated image. Only the explicit override `ALLOW_UNVALIDATED_PUBLISH=true` allows that
combination; the GitHub workflow never sets it. Use `PUSH=false` for local builds without
validation.

---

## Disclaimer

This project is not affiliated with, endorsed by, or sponsored by Ubiquiti Inc. UniFi and Ubiquiti are trademarks or registered trademarks of Ubiquiti Inc.

## License

Released under the [Apache License 2.0](LICENSE).

<p align="center">
  <a href="https://www.buymeacoffee.com/tnsteinerx">
    <img src="https://img.buymeacoffee.com/button-api/?text=Buy%20me%20a%20beer&emoji=%F0%9F%8D%BA&slug=tnsteinerx&button_colour=FFDD00&font_colour=000000&font_family=Cookie&outline_colour=000000&coffee_colour=ffffff" alt="Buy Me A Beer">
  </a>
</p>
