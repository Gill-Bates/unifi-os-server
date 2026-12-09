Community-maintained Docker image of UniFi OS Server, built from the official Ubiquiti installer.

## Release Status

- ✅ **Published:** `linux/amd64` · `linux/arm64`
- ✅ **Docker Hub:** `5.1.42` · `latest`

## Security Scan

| Architecture | Critical | High | Report |
|--------------|----------|------|--------|
| linux/amd64 | ❌ 7 | ⚠️ 20 | [trivy-amd64.json](https://github.com/Gill-Bates/unifi-os-server/releases/download/v5.1.42/trivy-amd64.json) |
| linux/arm64 | ❌ 7 | ⚠️ 20 | [trivy-arm64.json](https://github.com/Gill-Bates/unifi-os-server/releases/download/v5.1.42/trivy-arm64.json) |

Scanned with [Trivy](https://trivy.dev/) for HIGH and CRITICAL vulnerabilities; unfixed CVEs are ignored. The reports are attached to this release as assets. `Unknown` means the scan result was unusable, not that nothing was found.

## Upstream Changelog

### Bugfixes

- Fixed an issue where applications could fail to install or update.

### Important Notes

**Bundled**

- UniFi Network [10.5.67](https://community.ui.com/releases/r/network/10.5.67)
- Identity Sync Service [1.8.4](https://community.ui.com/releases/r/identity-sync/1.8.4)

### Rolling Release Notes

This update is being rolled out in stages and may not be visible to all users immediately.

---

[Documentation](https://github.com/Gill-Bates/unifi-os-server#readme) · [Official Release Notes](https://community.ui.com/releases/r/uosserver/5.1.42) · [Build Run](https://github.com/Gill-Bates/unifi-os-server/actions/runs/1)

*Unofficial community project. Not affiliated with or supported by Ubiquiti.*
