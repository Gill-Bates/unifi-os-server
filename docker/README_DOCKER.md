![UniFi logo](https://raw.githubusercontent.com/Gill-Bates/unifi-os-server/main/.github/static/ubiquiti.png)

# UniFi OS Server in Docker

Unofficial Docker image of Ubiquiti's UniFi OS Server for Linux hosts, built for `linux/amd64` and `linux/arm64`. Run it with the Docker Compose file of the repository: the container needs the host cgroup namespace, network capabilities and persistent volumes that the file sets up.

> **Warning:** UniFi OS 5.x data does not carry over to 6.x. The container refuses to start on a 5.x database layout. Back up the 5.x installation and restore it into fresh volumes. Read the [upgrade guide](https://github.com/Gill-Bates/unifi-os-server/blob/main/docs/README.md#upgrading-from-5x-to-6x) before replacing the image.

## Get started

Follow the [Quick Start on GitHub](https://github.com/Gill-Bates/unifi-os-server#-quick-start): it clones the Compose file, creates the data directories, sets the address your UniFi devices use and starts the container.

The web interface is then available at `https://<server-ip>:11443`. The first start can take several minutes.

## Tags

| Tag | Use it for |
| --- | --- |
| `latest` | Following the newest UniFi OS Server release, major upgrades included |
| `<version>`, for example `6.0.24` | Pinning an exact UniFi OS Server version |

## Links

- [Documentation: configuration, ports, upgrades and troubleshooting](https://github.com/Gill-Bates/unifi-os-server/blob/main/docs/README.md)
- [Docker Compose file](https://github.com/Gill-Bates/unifi-os-server/blob/main/docker-compose.yaml)
- [Releases](https://github.com/Gill-Bates/unifi-os-server/releases)
- [Source repository](https://github.com/Gill-Bates/unifi-os-server)

## Disclaimer and license

This project is not affiliated with, endorsed by, or sponsored by Ubiquiti Inc. UniFi and Ubiquiti are trademarks or registered trademarks of Ubiquiti Inc. Released under the [Mozilla Public License 2.0](https://github.com/Gill-Bates/unifi-os-server/blob/main/LICENSE).

[![Buy Me A Beer](https://img.buymeacoffee.com/button-api/?text=Buy%20me%20a%20beer&emoji=%F0%9F%8D%BA&slug=tnsteinerx&button_colour=FFDD00&font_colour=000000&font_family=Cookie&outline_colour=000000&coffee_colour=ffffff)](https://www.buymeacoffee.com/tnsteinerx)
