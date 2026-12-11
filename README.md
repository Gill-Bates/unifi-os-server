<p align="center">
  <img src=".github/static/ubiquiti.png" alt="UniFi logo" width="160">
</p>

<h2 align="center">UniFi OS Server in Docker</h2>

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
<p align="center"><i>Run Ubiquiti's official UniFi OS Server as a single Docker container on any Linux host with Docker<br>Synology hosts get optional runtime patches.</i></p>

> [!WARNING]
> **UniFi OS 5.x data does not carry over to 6.x.** The container refuses to start on a 5.x database layout. Upgrade by backup and restore into fresh volumes; see [Upgrading from 5.x to 6.x](#upgrading-from-5x-to-6x).

UniFi OS Server 5.x images are built from the branch [`legacy/v5`](https://github.com/Gill-Bates/unifi-os-server/tree/legacy/v5); `main` serves 6.x only.

## 🚀 Quick Start

Needs a Linux host with cgroup v2 and Docker Engine with the Compose plugin.

```sh
git clone https://github.com/Gill-Bates/unifi-os-server.git
cd unifi-os-server
mkdir -p data/{persistent,var-log,data,srv,var-lib-unifi,var-lib-postgresql,var-lib-mongodb,etc-rabbitmq-ssl}
# Replace the placeholder with the IP address or DNS name your UniFi devices can reach
printf 'UOS_SYSTEM_IP=%s\n' 'REPLACE_WITH_YOUR_HOST_IP' > .env
docker compose up -d
```

Open `https://<server-ip>:11443` and accept the self-signed certificate. The first start can take several minutes; `docker compose logs -f` follows it.

`UOS_SYSTEM_IP` is recommended for reliable device adoption; the container also starts without it.

---

## Configuration

The Compose file passes these variables from your shell or `./.env` into the container. `docker/build.env` only configures image builds.

| Variable | Default | Usage | Description |
|---|:---:|:---:|---|
| `UOS_SYSTEM_IP` | none | Recommended | Hostname or IP that UniFi devices use to reach this server, for example `unifi.example.com` |
| `UOS_SHOW_JOURNAL` | `false` | Optional | `true` forwards the full systemd journal to `docker logs` |
| `HARDWARE_PLATFORM` | none | Optional | `synology` applies Synology patches (also applied automatically when the host reports Synology hardware). `synology-legacy` adds the RabbitMQ readiness workaround for older DSM systems where RabbitMQ fails to report readiness. Any other value logs a warning and is ignored |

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

### Ports

| Port | Protocol | Required | Purpose |
|---:|:---:|:---:|---|
| `11443` | TCP | yes | UniFi OS web interface (container port 443) |
| `8080` | TCP | yes | Device communication |
| `3478` | UDP | yes | STUN and adoption |
| `10003` | UDP | yes | Device discovery |
| `8443` | TCP | no | UniFi Network application |

`docker-compose.yaml` maps further optional ports, each commented with its purpose. Remove the mappings you do not use.

### Image tags

Image: [`giiibates/unifi-os-server`](https://hub.docker.com/r/giiibates/unifi-os-server)

| Tag | Moves | Use it for |
|---|---|---|
| `latest` | With each newest release | Following upstream (the Compose default), major upgrades included |
| `<version>` | Never | Pinning an exact UniFi OS Server version |

The release cleanup retains newly published version tags for rollback. It does not recreate image tags already removed from Docker Hub.

### Compose settings you should keep

`docker-compose.yaml` already contains these. Do not remove them unless you know which UniFi OS component no longer needs them.

| Setting | Value | Why |
|---|---|---|
| `cgroup` | `host` | systemd requires the host cgroup hierarchy |
| `cap_add` | `NET_RAW`, `NET_ADMIN` | Network configuration and device adoption |
| `tmpfs` | `/run`, `/run/lock`, `/tmp`, `/var/opt/unifi/tmp` | Writable in-memory paths for systemd and UniFi services |
| `volumes` | `/sys/fs/cgroup:/sys/fs/cgroup:rw` | cgroup mount for systemd |
| `volumes` | `./data/...` | Persistent storage |
| `stop_signal` / `stop_grace_period` | `SIGRTMIN+3` / `2m` | Clean systemd shutdown; the default 10 s would kill MongoDB and PostgreSQL mid-shutdown |

---

## Updating

```sh
docker compose pull
docker compose up -d
```

`docker compose down` stops the container without deleting data. Keep every volume from `docker-compose.yaml` mounted: UniFi OS 6.x keeps its active data in the `/data` volume (`./data/data` on the host).

| Data | Path in the container |
|---|---|
| PostgreSQL clusters `14/apps` and `14/main` | `/data/postgresql/14/<cluster>/data` |
| MongoDB | `/data/unifi/data/db` |

`./data/var-lib-postgresql` and `./data/var-lib-mongodb` hold no 6.x data. Keep these mounts so the startup guard can detect 5.x databases.

| Installation | Startup behavior |
|---|---|
| Fresh installation with empty volumes | Starts normally |
| Existing 6.x installation using the paths above | Starts normally |
| MongoDB or PostgreSQL databases in `/var/lib/mongodb` or `/var/lib/postgresql` | Stops before initialization with exit code `69` and instructions in `docker compose logs` |

The guard only reads the mounted data; it neither migrates databases nor offers a bypass. Old databases block startup even when a 6.x database exists, because that database may come from a failed upgrade.

### Upgrading from 5.x to 6.x

1. Check the preserved 5.x data directory for an existing Network backup (`.unf`), including files named `autobackup_*.unf`, and copy a usable backup outside `data/`. If the 5.x Network application is still running, you can also download a current Network backup from **Settings > Control Plane > Backups**. A Network `.unf` backup is different from a full UniFi OS backup (`.unifi`).
2. Run `docker compose down`, then copy the whole host `data/` directory offline with ownership and permissions preserved. Keep this copy until the new installation and restore are verified.
3. Move `data/` aside, for example to `data-v5-backup/`, and create the empty directories from [Quick Start](#-quick-start), including the two database mounts. Do not copy raw database files into the new paths.
4. Run `docker compose pull` and `docker compose up -d`, complete UniFi OS setup, and restore the `.unf` file in the Network application under **Settings > Control Plane > Backups**. An existing `.unf` backup can be restored without starting the 5.x image. The Network application must be at least as new as the one that created the backup.
5. Keep the server address or update the device inform settings, verify sites and devices, and keep the 5.x instance stopped.

If no usable `.unf` backup exists, exporting one may require the matching 5.x image and its original data. If that image is unavailable, keep the old data copy untouched and do not attempt to start a 5.x image with data already initialized by 6.x.

A `.unf` file restores Network settings and device configurations only, not OS accounts, OS settings or other applications. See Ubiquiti's [backup and migration guide](https://help.ui.com/hc/en-us/articles/360008976393-Backups-and-Migration-in-UniFi). To roll back, restore the preserved volumes only with the matching 5.x image; never reuse 6.x volumes with 5.x.

#### Alternative: move the database directories (unsupported, no warranty)

Instead of backup and restore, you can move the old database directories into the 6.x layout. This is unverified: the guard does not check whether 6.x accepts the 5.x files. Stop the container, back up `data/`, and move (do not copy) each directory. The target must be absent or empty.

| Data | Old container path | New container path |
|---|---|---|
| MongoDB | `/var/lib/mongodb` | `/data/unifi/data/db` |
| PostgreSQL cluster `<major>/<name>` | `/var/lib/postgresql/<major>/<name>` | `/data/postgresql/<major>/<name>/data` |

Apply the paths to the host directories that your `docker-compose.yaml` maps to these container paths. 6.x runs PostgreSQL 14. File owners and settings that 5.x kept outside these databases are not carried over. The refusal message in `docker compose logs` lists the paths that apply to your data.

---

## Troubleshooting

```sh
docker compose logs -f
docker exec -it unifi-os-server diagnostics
docker exec unifi-os-server healthcheck
```

`healthcheck` exits `0` when the server is ready (systemd `running`, UniFi Network application ready, TCP 8080 and 443 listening), `1` when it is not, and `2` when that cannot be determined. `diagnostics` exits `0` when all checks passed and `1` on warnings or failures. Both list all exit codes with `--help`; `NO_COLOR=1` disables colour in `diagnostics`.

<p align="center">
  <img src=".github/static/diagnostics.gif" alt="diagnostics command output">
</p>

> [!WARNING]
> Trivy may report **HIGH** or **CRITICAL** vulnerabilities in this image. Findings in upstream UniFi OS Server components need fixes from Ubiquiti; they are included here once an updated upstream release is available. Each release lists the Trivy counts per architecture.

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

CI release (`03-docker-build.yml`, started by hand or by the daily update check):

```mermaid
flowchart TD
    A["Dispatch with version, e.g. 6.0.24 (empty = newest)"] --> B{"Version with x64 and arm64 installers at Ubiquiti?"}
    B -->|No| X["Fail before any build"]
    B -->|Yes| S{"Major = major of main (.github/served-major)?"}
    S -->|Yes| S1["Sources: this commit of main"]
    S -->|No| S2{"Branch legacy/v&lt;major&gt; on origin?"}
    S2 -->|No| X
    S2 -->|Yes| S3["Sources: legacy/v&lt;major&gt;"]
    S1 --> C["Build, gate and push both architectures"]
    S3 --> C
    C --> D["Push version manifest; an existing tag is replaced"]
    D --> E{"Newest stable version at Ubiquiti?"}
    E -->|Yes| F["Move latest, major upgrades included"]
    E -->|No| G["Keep latest"]
    F --> H["Publish GitHub release; an existing one is replaced"]
    G --> H
    H --> I["Delete the replaced image unless another tag uses it"]
```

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

The image build (`docker/build.sh`, `03-docker-build.yml`) downloads the official installer (about 1.7 GB) and runs privileged systemd containers, so it normally runs in CI. To build one architecture and push it to your own registry (`docker/build.sh --help` lists all settings):

```sh
docker login registry.example.com   # replace with your registry
IMAGE_NAME=registry.example.com/unifi-os-server PLATFORMS=linux/amd64 PUSH=true docker/build.sh
```

`docker/build.sh` validates every image with the release gate before it publishes anything. `SKIP_VALIDATION=true` together with `PUSH=true` is refused; only the explicit override `ALLOW_UNVALIDATED_PUBLISH=true` allows that combination, and the GitHub workflow never sets it. Use `PUSH=false` for local builds without validation.

---

This project is not affiliated with, endorsed by, or sponsored by Ubiquiti Inc. UniFi and Ubiquiti are trademarks or registered trademarks of Ubiquiti Inc. Released under the [Apache License 2.0](LICENSE).

<p align="center">
  <a href="https://www.buymeacoffee.com/tnsteinerx">
    <img src="https://img.buymeacoffee.com/button-api/?text=Buy%20me%20a%20beer&emoji=%F0%9F%8D%BA&slug=tnsteinerx&button_colour=FFDD00&font_colour=000000&font_family=Cookie&outline_colour=000000&coffee_colour=ffffff" alt="Buy Me A Beer">
  </a>
</p>
