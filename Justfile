default:
    @just --list

# Check scripts and template syntax
check:
    bash -n entrypoint.sh
    bash -n scripts/backup.sh
    shellcheck entrypoint.sh scripts/backup.sh
    xmllint --noout templates/baluard-unraid.xml ca_profile.xml
    # single version source: Dockerfile ARG default must equal baluard.version
    #!/usr/bin/env bash
    test "$(sed -n 's/^ARG BALUARD_VERSION=//p' Dockerfile | head -1)" = "$(tr -d '[:space:]' < baluard.version)"
    echo version-pin-ok

# Build dev image locally (amd64, uses baluard.version as the pin).
# --format docker keeps HEALTHCHECK; podman's OCI default drops it.
build:
    podman build --format docker -t baluard-unraid:dev --build-arg BALUARD_VERSION=$(cat baluard.version) .

# Local CI verification gate
ci: check
