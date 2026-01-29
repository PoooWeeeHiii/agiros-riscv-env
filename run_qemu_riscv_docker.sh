#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE_NAME="${IMAGE_NAME:-qemu-riscv-env:latest}"
DOCKERFILE="${DOCKERFILE:-$ROOT_DIR/qemu_riscv.Dockerfile}"
ENTRYPOINT_FILE="$ROOT_DIR/qemu_riscv_entrypoint.sh"

OUTPUT_DIR="${OUTPUT_DIR:-$ROOT_DIR/qemu-riscv-env/output}"
CACHE_DIR="${CACHE_DIR:-$ROOT_DIR/qemu-riscv-env/cache}"

mkdir -p "$OUTPUT_DIR" "$CACHE_DIR"

if [ ! -f "$DOCKERFILE" ]; then
  echo "[ERR ] Missing Dockerfile: $DOCKERFILE" >&2
  exit 1
fi
if [ ! -f "$ENTRYPOINT_FILE" ]; then
  echo "[ERR ] Missing entrypoint: $ENTRYPOINT_FILE" >&2
  exit 1
fi

echo "[INFO] Building Docker image: $IMAGE_NAME"
docker build -t "$IMAGE_NAME" -f "$DOCKERFILE" "$ROOT_DIR"

RUN_ARGS=(
  --rm -it
  -v "$OUTPUT_DIR:/output"
  -v "$CACHE_DIR:/cache"
)

if [ -e /dev/kvm ]; then
  RUN_ARGS+=(--device /dev/kvm)
  echo "[INFO] /dev/kvm detected: enabling KVM acceleration"
fi

# Pass-through environment options
ENV_VARS=(
  QEMU_VERSION ROOTFS_KIND OFFLINE JOBS USE_UBOOT EXTRA_QEMU_ARGS NO_RUN RUN_ONLY FORCE_REBUILD
  ROOTFS_DEV_OVERRIDE USE_PREBUILT_FW
  OPENSBI_URL UBOOT_URL LINUX_URL BUILDROOT_URL UBUNTU_ROOTFS_URL DEBIAN_ROOTFS_URL DEBIAN_DQIB_URL
)
for var in "${ENV_VARS[@]}"; do
  if [ -n "${!var:-}" ]; then
    RUN_ARGS+=(-e "$var=${!var}")
  fi
done

echo "[INFO] Running container..."
docker run "${RUN_ARGS[@]}" "$IMAGE_NAME"
