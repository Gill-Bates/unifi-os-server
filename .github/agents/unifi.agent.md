# UniFi OS Server 5.x (legacy/v5)

The pipeline and the agent rules live on `main` (`.github/agents/unifi.agent.md`); this branch carries no workflow logic of its own.

`03-docker-build.yml` on `main` builds 5.x images from this branch and releases them at its commit. This branch must honor that build contract:

- `docker/build.sh` takes the environment `IMAGE_NAME`, `PUSH`, `PLATFORMS`, `VERSION`, `INPUT_VERSION`, `UNIFI_OS_URL_X64`, `UNIFI_OS_URL_ARM64`, `BUILD_DATE` and `BUILD_ARTIFACTS_DIR`.
- It leaves the local image tags `<image>:<version>-<arch>` and a passed `gate-result-<arch>.json` in `BUILD_ARTIFACTS_DIR`.
- The image ships `/usr/local/bin/diagnostics` (Python zipapp) and `/usr/local/bin/healthcheck`.
