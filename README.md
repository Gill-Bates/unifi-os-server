<p align="center">
  <img
    src="https://cdn.prod.website-files.com/622b70d8906c7ab0c03f77f8/69a26cf6852702887e7150f0_63b40a92093c6b2f3767e4e6_tMCv8T-y_400x400.png"
    alt="UniFi Logo"
    width="180"
    style="border-radius: 24px;"
  >
</p>

<h1 align="center">UniFi OS Server for Docker Compose</h1>

<p align="center">
  Run UniFi OS Server in a Docker container with persistent storage, systemd support, and multi-architecture images.
</p>

<p align="center">
  <a href="https://github.com/Gill-Bates/unifi-os-server/releases">
    <img src="https://img.shields.io/github/v/release/Gill-Bates/unifi-os-server?label=version&color=blue" alt="Latest Release">
  </a>
  <a href="https://github.com/Gill-Bates/unifi-os-server/actions/workflows/docker-build.yml">
    <img src="https://github.com/Gill-Bates/unifi-os-server/actions/workflows/docker-build.yml/badge.svg" alt="Docker Build">
  </a>
  <a href="https://github.com/Gill-Bates/unifi-os-server/actions/workflows/check-updates.yml">
    <img src="https://github.com/Gill-Bates/unifi-os-server/actions/workflows/check-updates.yml/badge.svg" alt="Check Updates">
  </a>
  <a href="https://hub.docker.com/r/giiibates/unifi-os-server">
    <img src="https://img.shields.io/docker/pulls/giiibates/unifi-os-server" alt="Docker Pulls">
  </a>
</p>

---

## Overview

This repository provides a Docker Compose setup for running **UniFi OS Server** on a Linux host.

The image is built from the official UniFi OS Server software distributed by Ubiquiti. The included Compose file contains the required runtime settings for systemd, persistent storage, capabilities, temporary filesystems, and exposed ports.

---

## Requirements

| Resource | Requirement |
|---|---|
| Host | Linux with cgroup v2 |
| Container runtime | Docker Engine with the Docker Compose plugin |
| Architecture | `amd64` or `arm64` |
| Memory | At least 2 GB available to the container; 3 GB or more recommended |
| Storage | At least 10 GB free at installation, with persistent storage for UniFi data |
| Network | Free host ports for the mappings in [Ports](#ports) |
| Download tool | Git to clone this repository |

Check Docker Compose availability:

```bash
docker compose version
```

---

## Quick Start

### 1. Clone the repository

```bash
git clone https://github.com/Gill-Bates/unifi-os-server.git
cd unifi-os-server
```

### 2. Create persistent data directories

```bash
mkdir -p data/{persistent,var-log,data,srv,var-lib-unifi,var-lib-postgresql,var-lib-mongodb,etc-rabbitmq-ssl}
```

### 3. Configure `UOS_SYSTEM_IP`

Replace `REPLACE_WITH_YOUR_HOST_IP` below with the actual IP address or DNS name that your UniFi devices can reach. Run this in the new checkout to create `.env` next to `docker-compose.yaml`:

```bash
printf 'UOS_SYSTEM_IP=%s\n' 'REPLACE_WITH_YOUR_HOST_IP' > .env
```

This setting is recommended for reliable device adoption; the container can start without it.

### 4. Start UniFi OS Server

```bash
docker compose up -d
docker compose ps
```

### 5. Open the web interface

Open `https://<server-ip>:11443`, replacing `<server-ip>` with your reachable server address.

---

## Updating

Pull the latest image and recreate the container:

```bash
docker compose pull
docker compose up -d
```

Persistent data under `./data/...` remains intact as long as every volume from `docker-compose.yaml` stays mounted. The UniFi PostgreSQL databases live in `./data/data` (`/data/postgresql` in the container), not in `./data/var-lib-postgresql`; without the `/data` mount they are lost on recreation.

---

## Stopping

Stop the container:

```bash
docker compose down
```

This does not delete persistent data.

---

## Troubleshooting

Follow the container logs first (press Ctrl-C to stop following):

```bash
docker compose logs -f
```

Then run the built-in diagnostic tool:

```bash
docker exec -it unifi-os-server diagnostics
```

It checks services, databases, ports, disk space, volume mounts, and recent journal errors. Exit code `0` means all checks passed, `1` means warnings or failures, `2` means required tools are missing. `diagnostics --help` lists the options; colour can be disabled with `NO_COLOR=1`.

For issues the tool doesn't resolve:

| Symptom | What to check |
|---|---|
| Device adoption fails | `UOS_SYSTEM_IP` set and reachable; `8080/tcp`, `3478/udp` not blocked by firewall or NAT |
| Web interface unreachable | `docker compose ps`; `ss -tulpen \| grep 11443` |

---

## Runtime Settings

The provided `docker-compose.yaml` already includes the required runtime settings.

| Setting | Value | Why it's needed |
|---|---|---|
| `cgroup` | `host` | systemd requires access to the host cgroup hierarchy |
| `cap_add` | `NET_RAW`, `NET_ADMIN` | Required for network configuration and device adoption |
| `tmpfs` | `/run`, `/run/lock`, `/tmp`, `/var/opt/unifi/tmp` | systemd and UniFi services need writable in-memory paths at startup |
| `volumes` | `/sys/fs/cgroup:/sys/fs/cgroup:rw` | Direct cgroup mount required by systemd inside the container |
| `volumes` | `./data/...` | Persistent storage — data survives container recreation |
| `stop_signal` | `SIGRTMIN+3` | Tells systemd to shut down cleanly instead of being force-killed |

> Do not remove these settings unless you know exactly which UniFi OS component no longer needs them.

---

## Important Environment Variables

The supplied Compose file passes the following variables from your shell or the root `./.env` file into the container. `docker/build.env` configures `docker/build.sh` when building images; it is separate from the Compose runtime configuration.

| Variable | Default | Usage | Description |
|---|:---:|:---:|---|
| `UOS_SYSTEM_IP` | — | Recommended for reliable adoption | Address (hostname or IP) that UniFi devices use to reach this server. Example: `unifi.example.com` |
| `UOS_SHOW_JOURNAL` | `false` | Optional | Forward the full systemd journal to `docker logs`. Set to `true` for verbose service logs. |
| `HARDWARE_PLATFORM` | — | Synology only | Set to `synology` to enable Synology-specific runtime patches. |

### Advanced Configuration

The instance identifier is generated on first start and persisted in `/data/uos_uuid`. The supplied Compose setup keeps it across container recreation through `./data/data`.

| Variable | Default | Description |
|---|---|---|
| `UOS_UUID` | Generated | Optional fixed identifier used only when `/data/uos_uuid` does not yet exist. Must match `xxxxxxxx-xxxx-5xxx-[89ab]xxx-xxxxxxxxxxxx`; an invalid value aborts initialization. |

To supply `UOS_UUID`, add this entry to the existing `services.unifi-os-server.environment` mapping in `docker-compose.yaml`, then set `UOS_UUID` in `./.env` or your shell before the first start:

```yaml
UOS_UUID: ${UOS_UUID:-}
```

An entry in `.env` alone is not passed to the container for this variable. An existing persisted identifier takes precedence.

---

## Ports

The Compose file already defines the required port mappings.

Commonly used ports:

| Port | Protocol | Required | Purpose |
|---:|:---:|:---:|---|
| `11443` | TCP | ✔ | UniFi OS web interface |
| `8080` | TCP | ✔ | Device communication |
| `8443` | TCP | | UniFi Network application |
| `3478` | UDP | ✔ | STUN and adoption |
| `10003` | UDP | ✔ | Device discovery |

Optional services may expose additional ports depending on your UniFi setup. Unused optional mappings can be removed from `docker-compose.yaml`.

---

## Security Notice

> [!WARNING]
> Trivy scans may report **HIGH** or **CRITICAL** vulnerabilities in this image.
>
> Findings in upstream vendor components require fixes from Ubiquiti; those fixes can be included here once an updated upstream release is available.

---

## Disclaimer

UniFi and Ubiquiti are trademarks or registered trademarks of Ubiquiti Inc.

---

## Technical Build Flow

<details>
<summary><strong>Build flow from <code>docker/build.sh</code></strong></summary>

<br>

The build script loads configuration, resolves the official UniFi OS Server installer URLs, builds one image per requested architecture, validates the runtime image, and optionally publishes architecture images and multi-architecture manifests.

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

</details>

<details>
<summary><strong>Extraction architecture</strong></summary>

<br>

This view shows how the official Ubiquiti installer is executed inside the extractor container and how the internal <code>uosserver</code> image becomes the final runtime image.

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

---

## License

See [LICENSE](LICENSE).

<p align="center">
  <a href="https://www.buymeacoffee.com/tnsteinerx">
    <img src="https://img.buymeacoffee.com/button-api/?text=Buy%20me%20a%20beer&emoji=%F0%9F%8D%BA&slug=tnsteinerx&button_colour=FFDD00&font_colour=000000&font_family=Cookie&outline_colour=000000&coffee_colour=ffffff" alt="Buy Me A Coffee">
  </a>
</p>