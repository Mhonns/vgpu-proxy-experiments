#!/usr/bin/env bash
# Build the container image: ROCm userspace, and llama.cpp with the model, from the
# pins in 00-shared-resouces/utility/llama/load_llamacpp.sh. Takes about 10 min.
#   ./build_image.sh            build if the image does not exist yet
#   ./build_image.sh --force    build again (after a pin change)
#   ./build_image.sh digest     print the image's id, for the results
set -euo pipefail
source "$(dirname "$0")/container.conf"
[[ $EUID -ne 0 ]] || die "run without sudo: the containers are rootless"
command -v "$PODMAN" >/dev/null || die "podman is not installed; see README.md"

exists() { "$PODMAN" image exists "$IMAGE"; }

build() {
    local ctx
    ctx="$(mktemp -d)"
    trap 'rm -rf "$ctx"' EXIT
    # A small build context: only the two files the image needs.
    cp "$HERE/Containerfile" "$ROOT/00-shared-resouces/utility/llama/load_llamacpp.sh" "$ctx/"
    "$PODMAN" build -t "$IMAGE" --build-arg APT_MIRROR="$APT_MIRROR" --build-arg GPU_ARCH="$GPU_ARCH" \
        -f "$ctx/Containerfile" "$ctx"
    echo "built $IMAGE ($("$PODMAN" image inspect -f '{{.Id}}' "$IMAGE" | cut -c1-12))"
}

case "${1:-}" in
    "") if exists; then echo "$IMAGE already exists; --force to build it again"; else build; fi ;;
    --force) build ;;
    digest) exists || die "no image $IMAGE; run ./build_image.sh"; "$PODMAN" image inspect -f '{{.Id}}' "$IMAGE" ;;
    *) sed -n '2,7p' "$0" | sed 's/^# //'; exit 1 ;;
esac
