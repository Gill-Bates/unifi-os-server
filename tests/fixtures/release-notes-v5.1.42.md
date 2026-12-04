Community-maintained Docker image of UniFi OS Server, built from the official Ubiquiti installer. Supports linux/amd64 and linux/arm64. UniFi OS Server is a Ubiquiti product; this package is not affiliated with or supported by Ubiquiti.

## Installation

```bash
docker pull giiibates/unifi-os-server:5.1.42
```

Use the version tag for reproducible deployments. A Docker Compose setup is described in the [README](https://github.com/Gill-Bates/unifi-os-server#readme).

This release is also published as `latest`: `docker pull giiibates/unifi-os-server:latest`

## Supported Architectures

| Platform | Status |
|----------|--------|
| linux/amd64 | Available |
| linux/arm64 | Available |

Architecture-specific tags (`-amd64`, `-arm64`) are removed from Docker Hub after the multi-arch manifest is published. The cleanup can fail, so they may remain.

## Security Scan Results

| Architecture | Critical | High | Report |
|--------------|----------|------|--------|
| linux/amd64 | 7 | 20 | [trivy-findings-amd64](https://github.com/Gill-Bates/unifi-os-server/actions/runs/1#artifacts) (expires after 90 days) |
| linux/arm64 | 7 | 20 | [trivy-findings-arm64](https://github.com/Gill-Bates/unifi-os-server/actions/runs/1#artifacts) (expires after 90 days) |

Scanned with [Trivy](https://trivy.dev/) for HIGH and CRITICAL vulnerabilities; unfixed CVEs are ignored. Reports are GitHub Actions artifacts and are deleted after 90 days; the counts above stay. `Unknown` means the scan result was unusable, not that nothing was found.

## Official UniFi Release Notes

### Bugfixes

- Fixed an issue where applications could fail to install or update.

### Important Notes

**Bundled**

- UniFi Network [10.5.67](https://community.ui.com/releases/r/network/10.5.67)
- Identity Sync Service [1.8.4](https://community.ui.com/releases/r/identity-sync/1.8.4)

### Rolling Release Notes

This update is being rolled out in stages and may not be visible to all users immediately.

## References

- [Official UniFi OS Server 5.1.42 release notes](https://community.ui.com/releases/r/uosserver/5.1.42)
- [Ubiquiti Downloads](https://ui.com/download/software/unifi-os-server)
- [GitHub Actions build run](https://github.com/Gill-Bates/unifi-os-server/actions/runs/1)
