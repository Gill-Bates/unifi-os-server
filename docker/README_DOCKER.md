![UniFi Logo](https://cdn.prod.website-files.com/622b70d8906c7ab0c03f77f8/69a26cf6852702887e7150f0_63b40a92093c6b2f3767e4e6_tMCv8T-y_400x400.png)

# UniFi OS Server for Docker Compose

[![Latest Release](https://img.shields.io/github/v/release/Gill-Bates/unifi-os-server?label=version&color=blue)](https://github.com/Gill-Bates/unifi-os-server/releases) [![Docker Build](https://github.com/Gill-Bates/unifi-os-server/actions/workflows/docker-build.yml/badge.svg)](https://github.com/Gill-Bates/unifi-os-server/actions/workflows/docker-build.yml) [![Docker Pulls](https://img.shields.io/docker/pulls/giiibates/unifi-os-server)](https://hub.docker.com/r/giiibates/unifi-os-server)

Unofficial Docker image for running **UniFi OS Server** on a Linux host with Docker Compose. The internal `uosserver` image is extracted from the official Ubiquiti installer and wrapped into a systemd-based runtime image.

| Item | Value |
|---|---|
| Image | `giiibates/unifi-os-server` |
| Tags | `latest`, `<version>` (for example `5.1.42`) |
| Architectures | `amd64`, `arm64` (multi-arch manifest) |
| Host | Linux with cgroup v2, Docker Engine with the Compose plugin |
| Memory | At least 2 GB for the container; 3 GB or more recommended |

## Quick Start

The image needs the runtime settings from the project's `docker-compose.yaml` (systemd, cgroup, capabilities, tmpfs, volumes); a plain `docker run` is not enough.

```bash
git clone https://github.com/Gill-Bates/unifi-os-server.git
cd unifi-os-server
mkdir -p data/{persistent,var-log,data,srv,var-lib-unifi,var-lib-postgresql,var-lib-mongodb,etc-rabbitmq-ssl}
# Replace with the IP address or DNS name your UniFi devices can reach
printf 'UOS_SYSTEM_IP=%s\n' 'REPLACE_WITH_YOUR_HOST_IP' > .env
docker compose up -d
```

Open `https://<server-ip>:11443` and accept the self-signed certificate warning. Follow the startup with `docker compose logs -f`.

## Updating

```bash
docker compose pull
docker compose up -d
```

Keep every volume from `docker-compose.yaml` mounted. The UniFi PostgreSQL databases live in `./data/data` (`/data/postgresql` in the container); without that mount they are lost when the container is recreated.

## Troubleshooting

```bash
docker exec -it unifi-os-server diagnostics
```

The built-in tool checks services, databases, ports, disk space, volume mounts, and recent journal errors. Exit code `0` means all checks passed, `1` warnings or failures, `2` missing tools.

## Full Documentation

Environment variables, the port reference, runtime settings, and the build flow are documented in the project README: [github.com/Gill-Bates/unifi-os-server](https://github.com/Gill-Bates/unifi-os-server#readme)

## Security Notice

Trivy or other scanners may report **HIGH** or **CRITICAL** vulnerabilities. Findings in upstream UniFi OS Server components need fixes from Ubiquiti; they are included here once an updated upstream release is available.

## Disclaimer

This project is not affiliated with, endorsed by, or sponsored by Ubiquiti Inc. UniFi and Ubiquiti are trademarks or registered trademarks of Ubiquiti Inc.

[![Buy Me A Beer](https://img.buymeacoffee.com/button-api/?text=Buy%20me%20a%20beer&emoji=%F0%9F%8D%BA&slug=tnsteinerx&button_colour=FFDD00&font_colour=000000&font_family=Cookie&outline_colour=000000&coffee_colour=ffffff)](https://www.buymeacoffee.com/tnsteinerx)
