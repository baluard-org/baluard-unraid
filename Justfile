default:
    @just --list

# Check scripts and template syntax
check:
    bash -n entrypoint.sh
    bash -n scripts/backup.sh
    shellcheck entrypoint.sh scripts/backup.sh
    xmllint --noout template/baluard-unraid.xml templates/baluard-unraid.xml ca_profile.xml

# Build dev image locally (amd64, uses baluard.version as the pin).
# --format docker keeps HEALTHCHECK; podman's OCI default drops it.
build:
    podman build --format docker -t baluard-unraid:dev --build-arg BALUARD_VERSION=$(cat baluard.version) .

# Local CI verification gate
ci: check
