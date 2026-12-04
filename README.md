<p align="center">
  <img src="https://cdn.prod.website-files.com/622b70d8906c7ab0c03f77f8/69a26cf6852702887e7150f0_63b40a92093c6b2f3767e4e6_tMCv8T-y_400x400.png" alt="UniFi logo" width="160">
</p>

<h2 align="center">UniFi OS Server in Docker Compose</h2>

<p align="center">
  <a href="https://github.com/Gill-Bates/unifi-os-server/releases"><img src="https://img.shields.io/github/v/release/Gill-Bates/unifi-os-server?logo=github&logoColor=white" alt="GitHub Release"></a>
  <a href="https://hub.docker.com/r/giiibates/unifi-os-server"><img src="https://img.shields.io/docker/pulls/giiibates/unifi-os-server?logo=docker&logoColor=white" alt="Docker Pulls"></a>
  <a href="https://hub.docker.com/r/giiibates/unifi-os-server"><img src="https://img.shields.io/badge/Platform-linux%2Famd64%20%7C%20linux%2Farm64-lightgrey?logo=linux&logoColor=white" alt="Supported Platforms"></a>
  <a href="https://github.com/Gill-Bates/unifi-os-server/actions/workflows/docker-build.yml"><img src="https://github.com/Gill-Bates/unifi-os-server/actions/workflows/docker-build.yml/badge.svg" alt="Docker Build"></a>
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

Keep every volume from `docker-compose.yaml` mounted. The UniFi PostgreSQL databases live in `./data/data` (`/data/postgresql` in the container), not in `./data/var-lib-postgresql`; without the `/data` mount they are lost when the container is recreated.

---

## Troubleshooting

```sh
docker compose logs -f
docker exec -it unifi-os-server diagnostics
```

| `diagnostics` exit code | Meaning |
|:---:|---|
| `0` | All checks passed |
| `1` | Warnings or failures |
| `2` | Required tools are missing |

`diagnostics --help` lists the options; `NO_COLOR=1` disables colour.

| Symptom | What to check |
|---|---|
| Device adoption fails | `UOS_SYSTEM_IP` is set and reachable; `8080/tcp` and `3478/udp` are not blocked by a firewall or NAT |
| Web interface unreachable | `docker compose ps`; `ss -tulpen \| grep 11443` |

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
    D --> E["For each platform: amd64 / arm64"]

    subgraph ARCH_BUILD["Per-architecture build"]
        direction TB
        F["1 · Build extractor image"]
        G["2 · Run extractor container"]
        H["Run official Ubiquiti installer"]
        I["Installer imports internal uosserver image into Podman"]
        J["Export /output/uosserver.tar"]
        K["3 · Load extracted image into Docker"]
        L["Tag uosserver:version-arch"]
        M["4 · Build runtime image"]
        N["Final image: image:version-arch"]
        O["5 · Validate runtime image"]
        P["Write provenance metadata"]

        F --> G --> H --> I --> J --> K --> L --> M --> N --> O --> P
    end

    E --> ARCH_BUILD
    P --> Q{"PUSH = true?"}

    Q -->|No| R["Keep local images only"]
    Q -->|Yes| S["Push architecture images"]

    S --> T{"Single arch or multi arch?"}
    T -->|Single arch| U["Tag and push: version + latest"]
    T -->|Multi arch| V["Create and push Docker manifests: version + latest"]

    R --> W["Build complete"]
    U --> W
    V --> W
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
        K --> L["Runtime image: image:version-arch"]
        L --> M["Runtime validation"]
        M --> N["Push arch image"]
        N --> O["Multi-arch manifest: version + latest"]
    end
```

</details>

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
