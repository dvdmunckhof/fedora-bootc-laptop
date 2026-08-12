#!/usr/bin/env bash
set -euo pipefail

IMAGE_NAME="localhost/fedora-bootc-laptop:latest"

if [ "$EUID" -ne 0 ]; then
  echo "Error: build.sh must be run with sudo so the image is saved in root container storage (/var/lib/containers/storage)." >&2
  echo "Usage: sudo ./build.sh" >&2
  exit 1
fi

echo "==> Building bootc container image in root container storage: ${IMAGE_NAME}..."
podman build -t "${IMAGE_NAME}" -f Containerfile .

echo "==> Build and container linting completed successfully!"
echo ""
echo "To apply this updated image to your host system:"
echo "  - If updating an already-tracked local image:"
echo "      sudo bootc upgrade --apply"
echo "  - If setting/switching to this local image for the first time:"
echo "      sudo bootc switch --apply --transport containers-storage ${IMAGE_NAME}"
