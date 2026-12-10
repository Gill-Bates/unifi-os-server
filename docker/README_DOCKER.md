<p align="center">
  <img src="https://github.com/Gill-Bates/unifi-os-server/raw/main/.github/static/ubiquiti.png" alt="UniFi logo" width="160">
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

# UniFi OS Server

Unofficial Docker image for UniFi OS Server on Linux, supporting `amd64` and `arm64`. Use the Docker Compose configuration from the repository.

**WARNING: UniFi OS 5.x data does not carry over to 6.x.** The container refuses to start on a 5.x database layout; read the upgrade instructions before replacing the image.

[Installation, upgrades and documentation on GitHub](https://github.com/Gill-Bates/unifi-os-server#readme)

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
