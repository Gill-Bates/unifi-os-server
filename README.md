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
  <a href="docs/README.md"><img src="https://img.shields.io/badge/Documentation-34495E?style=for-the-badge&logo=readthedocs&logoColor=white" alt="Documentation"></a>
  <a href="https://hub.docker.com/r/giiibates/unifi-os-server"><img src="https://img.shields.io/badge/Docker%20Hub-34495E?style=for-the-badge&logo=docker&logoColor=white" alt="Docker Hub"></a>
  <a href="https://github.com/Gill-Bates/unifi-os-server/releases"><img src="https://img.shields.io/badge/Releases-34495E?style=for-the-badge&logo=github&logoColor=white" alt="Releases"></a>
</p>
<p align="center"><i>Run Ubiquiti's official UniFi OS Server as a single Docker container on any Linux host with Docker.<br>Synology hosts get optional runtime patches.</i></p>

> [!WARNING]
> **UniFi OS 5.x data does not carry over to 6.x.** The container refuses to start on a 5.x database layout. Upgrade by backup and restore into fresh volumes; see [Upgrading from 5.x to 6.x](#upgrading-from-5x-to-6x).

UniFi OS Server 5.x images are built from the branch [`legacy/v5`](https://github.com/Gill-Bates/unifi-os-server/tree/legacy/v5); `main` serves 6.x only.

## 🚀 Quick Start

Needs a Linux host with cgroup v2 and Docker Engine with the Compose plugin.

```bash
git clone https://github.com/Gill-Bates/unifi-os-server.git
cd unifi-os-server
mkdir -p data/{persistent,var-log,data,srv,var-lib-unifi,var-lib-postgresql,var-lib-mongodb,etc-rabbitmq-ssl}
```

Write the IP address or DNS name that your UniFi devices use to reach this host into `.env`. Replace the `<...>` placeholder first: the container refuses to start with an invalid `UOS_SYSTEM_IP`.

```bash
echo 'UOS_SYSTEM_IP=<ip-or-dns-name>' > .env
docker compose up -d
```

Open `https://<server-ip>:11443` and accept the self-signed certificate. The first start can take several minutes; `docker compose logs -f` follows it. The container also starts without `UOS_SYSTEM_IP`, but device adoption is less reliable.

## Updating

```bash
docker compose pull
docker compose up -d
```

Keep every volume of `docker-compose.yaml` mounted. `latest` follows the newest UniFi OS Server release, major upgrades included; pin a `<version>` tag to upgrade deliberately. [Configuration, ports, image tags and persistent data](docs/README.md#configuration) are in the documentation.

## Upgrading from 5.x to 6.x

The container exits with code `69` and instructions in `docker compose logs` when it finds MongoDB or PostgreSQL data in the 5.x layout. It never changes or migrates that data.

The supported way is to back up the Network application (`.unf`), start 6.x with fresh volumes and restore the backup. The full procedure, including an unsupported alternative, is in [Upgrading from 5.x to 6.x](docs/README.md#upgrading-from-5x-to-6x) of the documentation.

## Diagnostics

```bash
docker exec -it unifi-os-server diagnostics
docker exec unifi-os-server healthcheck
```

`healthcheck` exits `0` when the server is ready, `1` when it is not and `2` when that cannot be determined. `diagnostics` exits `0` when all checks passed; `--help` lists all exit codes. More in [Troubleshooting](docs/README.md#troubleshooting).

<p align="center">
  <img src=".github/static/diagnostics.gif" alt="diagnostics command output">
</p>

> [!WARNING]
> Trivy may report **HIGH** or **CRITICAL** vulnerabilities in this image. Findings in upstream UniFi OS Server components need fixes from Ubiquiti; they are included here once an updated upstream release is available. Each release lists the Trivy counts per architecture.

## Documentation

[Technical documentation](docs/README.md): configuration, ports, persistent data, 5.x to 6.x migration, troubleshooting, image build and development.

`PUSH=true` is rejected by `docker/build.sh`; images are published only by the release workflow `03-docker-build.yml`.

---

This project is not affiliated with, endorsed by, or sponsored by Ubiquiti Inc. UniFi and Ubiquiti are trademarks or registered trademarks of Ubiquiti Inc. Released under the [Apache License 2.0](LICENSE).
<br><br>
<p align="center">
  <a href="https://www.buymeacoffee.com/tnsteinerx">
    <img src="https://img.buymeacoffee.com/button-api/?text=Buy%20me%20a%20beer&emoji=%F0%9F%8D%BA&slug=tnsteinerx&button_colour=FFDD00&font_colour=000000&font_family=Cookie&outline_colour=000000&coffee_colour=ffffff" alt="Buy Me A Beer">
  </a>
</p>
