#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

log() { echo "[INFO] $*" >&2; }
warn() { echo "[WARN] $*" >&2; }
err() { echo "[ERR ] $*" >&2; }

SRC_DIR=/work/src
BUILD_DIR=/work/build
OUT_DIR=/output
CACHE_DIR=/cache
QEMU_BIN=""

mkdir -p "$SRC_DIR" "$BUILD_DIR" "$OUT_DIR" "$CACHE_DIR"

QEMU_VERSION=${QEMU_VERSION:-}
ROOTFS_KIND=${ROOTFS_KIND:-}
OFFLINE=${OFFLINE:-0}
JOBS=${JOBS:-$(nproc)}
USE_UBOOT=${USE_UBOOT:-0}
EXTRA_QEMU_ARGS=${EXTRA_QEMU_ARGS:-}
NO_RUN=${NO_RUN:-0}
RUN_ONLY=${RUN_ONLY:-0}
FORCE_REBUILD=${FORCE_REBUILD:-0}
ROOTFS_DEV_OVERRIDE=${ROOTFS_DEV_OVERRIDE:-}
USE_PREBUILT_FW=${USE_PREBUILT_FW:-1}

OPENSBI_URL=${OPENSBI_URL:-https://github.com/riscv-software-src/opensbi/archive/refs/tags/v1.4.tar.gz}
UBOOT_URL=${UBOOT_URL:-https://github.com/u-boot/u-boot/archive/refs/tags/v2024.01.tar.gz}
LINUX_URL=${LINUX_URL:-https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.6.30.tar.xz}
BUILDROOT_URL=${BUILDROOT_URL:-https://buildroot.org/downloads/buildroot-2024.02.tar.gz}
UBUNTU_ROOTFS_URL=${UBUNTU_ROOTFS_URL:-https://cdimage.ubuntu.com/releases/24.04/release/ubuntu-24.04-preinstalled-server-riscv64+qemu.img.xz}
DEBIAN_ROOTFS_URL=${DEBIAN_ROOTFS_URL:-https://cdimage.debian.org/cdimage/ports/latest/riscv64/cloud/debian-12-genericcloud-riscv64.qcow2}
DEBIAN_DQIB_URL=${DEBIAN_DQIB_URL:-https://gitlab.com/api/v4/projects/giomasce%2Fdqib/jobs/artifacts/master/download?job=convert_riscv64-virt}

prompt_select_map() {
  local title=$1
  shift
  local default=$1
  shift
  local opts=("$@")

  if [ -z "${default}" ]; then
    default="${opts[0]%%|*}"
  fi

  if [ -t 0 ]; then
    echo "" >&2
    echo "$title" >&2
    local i=1
    for opt in "${opts[@]}"; do
      local key="${opt%%|*}"
      local desc="${opt#*|}"
      echo "  $i. $key - $desc" >&2
      i=$((i + 1))
    done
    read -r -p "Select [default=$default]: " ans
    if [ -z "${ans}" ]; then
      echo "$default"
      return
    fi
    if [[ "$ans" =~ ^[0-9]+$ ]]; then
      local idx=$((ans - 1))
      if [ "$idx" -ge 0 ] && [ "$idx" -lt "${#opts[@]}" ]; then
        echo "${opts[$idx]%%|*}"
        return
      fi
    fi
    echo "$ans"
    return
  fi

  echo "$default"
}

download() {
  local url=$1
  local dest=$2
  if [ -f "$dest" ]; then
    log "Using cached: $dest"
    return
  fi
  if [ "$OFFLINE" = "1" ]; then
    err "Offline mode: missing $dest"
    exit 1
  fi
  log "Downloading: $url"
  curl -L -o "$dest" "$url"
}

extract() {
  local archive=$1
  local out=$2
  mkdir -p "$out"
  tar -xf "$archive" -C "$out"
}

pick_defaults() {
  if [ -z "$QEMU_VERSION" ]; then
    QEMU_VERSION=$(prompt_select_map "Select QEMU version:" "8.2.5" \
      "system|Use OS package manager (fast, best for dev machines)" \
      "9.0.2|Latest stable, good for new kernel features" \
      "8.2.5|Stable, good compatibility with most tutorials" \
      "7.2.0|Older, for legacy guest compatibility")
  fi
  if [ -z "$ROOTFS_KIND" ]; then
    ROOTFS_KIND=$(prompt_select_map "Select rootfs:" "debian" \
      "debian|Debian qcow2 (DQIB prebuilt, most reliable)" \
      "ubuntu|Ubuntu prebuilt image (large download)" \
      "buildroot|Buildroot minimal rootfs (build from source)" \
      "none|No rootfs (U-Boot or kernel console only)")
  fi
}

find_first() {
  for candidate in "$@"; do
    if [ -f "$candidate" ]; then
      echo "$candidate"
      return
    fi
  done
  return 1
}

use_prebuilt_opensbi() {
  local fw_out="$OUT_DIR/fw_jump.elf"
  if [ "$FORCE_REBUILD" != "1" ] && [ -f "$fw_out" ]; then
    log "Using existing OpenSBI: $fw_out"
    return
  fi
  local fw=""
  fw=$(find_first \
    /usr/lib/riscv64-linux-gnu/opensbi/generic/fw_jump.elf \
    /usr/lib/riscv64-linux-gnu/opensbi/generic/fw_dynamic.elf \
    /usr/share/opensbi/firmware/fw_jump.elf \
    /usr/share/opensbi/firmware/fw_dynamic.elf) || true
  if [ -z "$fw" ]; then
    fw=$(find /usr/lib /usr/share -type f -name "fw_*.*elf" 2>/dev/null | head -n 1) || true
  fi
  if [ -z "$fw" ]; then
    err "Prebuilt OpenSBI not found."
    exit 1
  fi
  cp -f "$fw" "$fw_out"
  log "Using prebuilt OpenSBI: $fw_out"
}

use_prebuilt_uboot() {
  local uboot_out="$OUT_DIR/uboot.elf"
  if [ "$FORCE_REBUILD" != "1" ] && [ -f "$uboot_out" ]; then
    log "Using existing U-Boot: $uboot_out"
    return
  fi
  local uboot=""
  uboot=$(find_first \
    /usr/lib/u-boot/qemu-riscv64_smode/uboot.elf \
    /usr/lib/u-boot/qemu-riscv64_smode/u-boot.elf \
    /usr/lib/u-boot/qemu-riscv64_smode/u-boot.bin) || true
  if [ -z "$uboot" ]; then
    uboot=$(find /usr/lib /usr/share -type f -name "uboot*.elf" -o -name "u-boot*.elf" 2>/dev/null | head -n 1) || true
  fi
  if [ -z "$uboot" ]; then
    err "Prebuilt U-Boot not found."
    exit 1
  fi
  cp -f "$uboot" "$uboot_out"
  log "Using prebuilt U-Boot: $uboot_out"
}

build_qemu() {
  local qemu_bin=""
  if [ "$QEMU_VERSION" = "system" ]; then
    qemu_bin=$(command -v qemu-system-riscv64 || true)
    if [ -z "$qemu_bin" ]; then
      err "qemu-system-riscv64 not found in container."
      exit 1
    fi
    QEMU_BIN="$qemu_bin"
    return
  fi

  local tarball="$CACHE_DIR/qemu-${QEMU_VERSION}.tar.xz"
  local prefix="$OUT_DIR/qemu/${QEMU_VERSION}"
  local installed_bin="$prefix/bin/qemu-system-riscv64"
  if [ "$FORCE_REBUILD" != "1" ] && [ -x "$installed_bin" ]; then
    QEMU_BIN="$installed_bin"
    return
  fi
  if [ "$RUN_ONLY" = "1" ]; then
    err "QEMU not found at $installed_bin (RUN_ONLY=1). Set RUN_ONLY=0 or QEMU_VERSION=system."
    exit 1
  fi
  download "https://download.qemu.org/qemu-${QEMU_VERSION}.tar.xz" "$tarball"
  if [ ! -d "$SRC_DIR/qemu-${QEMU_VERSION}" ]; then
    extract "$tarball" "$SRC_DIR"
  fi
  local src="$SRC_DIR/qemu-${QEMU_VERSION}"
  local build="$BUILD_DIR/qemu-${QEMU_VERSION}"
  mkdir -p "$build"
  if [ ! -f "$build/Makefile" ]; then
    (cd "$build" && "$src/configure" --target-list=riscv64-softmmu \
      --prefix="$prefix" --disable-werror) >&2
  fi
  (cd "$build" && make -j"$JOBS") >&2
  (cd "$build" && make install) >&2
  QEMU_BIN="$installed_bin"
}

build_opensbi() {
  local fw_out="$OUT_DIR/fw_dynamic.bin"
  if [ "$FORCE_REBUILD" != "1" ] && [ -f "$fw_out" ]; then
    log "Using existing OpenSBI: $fw_out"
    return
  fi
  if [ "$RUN_ONLY" = "1" ]; then
    err "Missing OpenSBI firmware at $fw_out (RUN_ONLY=1)."
    exit 1
  fi
  local tarball="$CACHE_DIR/opensbi.tar.gz"
  download "$OPENSBI_URL" "$tarball"
  if [ ! -d "$SRC_DIR/opensbi" ]; then
    rm -rf "$SRC_DIR"/opensbi-*
    extract "$tarball" "$SRC_DIR"
    mv "$SRC_DIR"/opensbi-* "$SRC_DIR/opensbi"
  fi
  (cd "$SRC_DIR/opensbi" && make CROSS_COMPILE=riscv64-linux-gnu- PLATFORM=generic -j"$JOBS")
  local fw="$SRC_DIR/opensbi/build/platform/generic/firmware/fw_dynamic.bin"
  if [ ! -f "$fw" ]; then
    err "OpenSBI firmware not found."
    exit 1
  fi
  cp -f "$fw" "$fw_out"
}

build_uboot() {
  local uboot_out="$OUT_DIR/u-boot.bin"
  if [ "$FORCE_REBUILD" != "1" ] && [ -f "$uboot_out" ]; then
    log "Using existing U-Boot: $uboot_out"
    return
  fi
  if [ "$RUN_ONLY" = "1" ]; then
    err "Missing U-Boot at $uboot_out (RUN_ONLY=1)."
    exit 1
  fi
  local tarball="$CACHE_DIR/uboot.tar.gz"
  download "$UBOOT_URL" "$tarball"
  if [ ! -d "$SRC_DIR/u-boot" ]; then
    rm -rf "$SRC_DIR"/u-boot-*
    extract "$tarball" "$SRC_DIR"
    mv "$SRC_DIR"/u-boot-* "$SRC_DIR/u-boot"
  fi
  (cd "$SRC_DIR/u-boot" && make CROSS_COMPILE=riscv64-linux-gnu- qemu-riscv64_defconfig)
  (cd "$SRC_DIR/u-boot" && make CROSS_COMPILE=riscv64-linux-gnu- -j"$JOBS")
  local uboot="$SRC_DIR/u-boot/u-boot.bin"
  if [ ! -f "$uboot" ]; then
    err "U-Boot binary not found."
    exit 1
  fi
  cp -f "$uboot" "$uboot_out"
}

build_kernel() {
  local image_out="$OUT_DIR/Image"
  if [ "$FORCE_REBUILD" != "1" ] && [ -f "$image_out" ]; then
    log "Using existing kernel Image: $image_out"
    return
  fi
  if [ "$RUN_ONLY" = "1" ]; then
    err "Missing kernel Image at $image_out (RUN_ONLY=1)."
    exit 1
  fi
  local tarball="$CACHE_DIR/linux.tar.xz"
  download "$LINUX_URL" "$tarball"
  if [ ! -d "$SRC_DIR/linux" ]; then
    rm -rf "$SRC_DIR"/linux-*
    extract "$tarball" "$SRC_DIR"
    mv "$SRC_DIR"/linux-* "$SRC_DIR/linux"
  fi
  (cd "$SRC_DIR/linux" && make ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- defconfig)
  # Ensure virtio + ext4 built-in so rootfs mounts without initramfs.
  (cd "$SRC_DIR/linux" && ./scripts/config \
    --enable VIRTIO \
    --enable VIRTIO_MMIO \
    --enable VIRTIO_PCI \
    --enable VIRTIO_BLK \
    --enable EXT4_FS \
    --enable DEVTMPFS \
    --enable DEVTMPFS_MOUNT)
  (cd "$SRC_DIR/linux" && make ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- olddefconfig)
  (cd "$SRC_DIR/linux" && make ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- -j"$JOBS")
  local image="$SRC_DIR/linux/arch/riscv/boot/Image"
  if [ ! -f "$image" ]; then
    err "Kernel Image not found."
    exit 1
  fi
  cp -f "$image" "$image_out"
}

prepare_rootfs() {
  case "$ROOTFS_KIND" in
    none)
      echo "none:none:none"
      ;;
    ubuntu)
      local tarball="$CACHE_DIR/ubuntu-rootfs.img.xz"
      local img="$OUT_DIR/ubuntu-riscv64.img"
      if [ "$FORCE_REBUILD" != "1" ] && [ -f "$img" ]; then
        echo "$img:raw:/dev/vda2"
        return
      fi
      if [ "$RUN_ONLY" = "1" ]; then
        err "Missing Ubuntu rootfs at $img (RUN_ONLY=1)."
        exit 1
      fi
      download "$UBUNTU_ROOTFS_URL" "$tarball"
      if [ ! -f "$img" ]; then
        xz -dk "$tarball"
        mv "${tarball%.xz}" "$img"
      fi
      echo "$img:raw:/dev/vda2"
      ;;
    debian)
      local qcow="$OUT_DIR/debian-riscv64.qcow2"
      if [ "$FORCE_REBUILD" != "1" ] && [ -f "$qcow" ]; then
        echo "$qcow:qcow2:/dev/vda1"
        return
      fi
      if [ "$RUN_ONLY" = "1" ]; then
        err "Missing Debian rootfs at $qcow (RUN_ONLY=1)."
        exit 1
      fi
      if [ ! -f "$qcow" ]; then
        local zip="$CACHE_DIR/dqib_riscv64-virt.zip"
        local dqib_dir="$CACHE_DIR/dqib_riscv64-virt"
        download "$DEBIAN_DQIB_URL" "$zip"
        mkdir -p "$dqib_dir"
        unzip -o "$zip" -d "$dqib_dir" >/dev/null
        local found_qcow
        found_qcow=$(find "$dqib_dir" -type f -name "*.qcow2" | head -n 1 || true)
        if [ -z "$found_qcow" ]; then
          err "DQIB qcow2 not found in $dqib_dir"
          exit 1
        fi
        cp -f "$found_qcow" "$qcow"
      fi
      echo "$qcow:qcow2:/dev/vda1"
      ;;
    buildroot)
      local rootfs_out="$OUT_DIR/buildroot-rootfs.ext4"
      if [ "$FORCE_REBUILD" != "1" ] && [ -f "$rootfs_out" ]; then
        echo "$rootfs_out:raw:/dev/vda"
        return
      fi
      if [ "$RUN_ONLY" = "1" ]; then
        err "Missing Buildroot rootfs at $rootfs_out (RUN_ONLY=1)."
        exit 1
      fi
      local tarball="$CACHE_DIR/buildroot.tar.gz"
      download "$BUILDROOT_URL" "$tarball"
      if [ ! -d "$SRC_DIR/buildroot" ]; then
        rm -rf "$SRC_DIR"/buildroot-*
        extract "$tarball" "$SRC_DIR"
        mv "$SRC_DIR"/buildroot-* "$SRC_DIR/buildroot"
      fi
      (cd "$SRC_DIR/buildroot" && make qemu_riscv64_virt_defconfig)
      (cd "$SRC_DIR/buildroot" && make -j"$JOBS")
      local rootfs="$SRC_DIR/buildroot/output/images/rootfs.ext4"
      if [ ! -f "$rootfs" ]; then
        err "Buildroot rootfs.ext4 not found."
        exit 1
      fi
      cp -f "$rootfs" "$rootfs_out"
      echo "$rootfs_out:raw:/dev/vda"
      ;;
    *)
      err "Unknown ROOTFS_KIND: $ROOTFS_KIND"
      exit 1
      ;;
  esac
}

pick_defaults

build_qemu
if [ -z "$QEMU_BIN" ]; then
  err "QEMU binary not resolved."
  exit 1
fi
log "QEMU binary: $QEMU_BIN"

if [ "$USE_PREBUILT_FW" = "1" ]; then
  use_prebuilt_opensbi
  use_prebuilt_uboot
else
  build_opensbi
  build_uboot
fi
build_kernel

ROOTFS_INFO=$(prepare_rootfs)
ROOTFS_PATH=${ROOTFS_INFO%%:*}
ROOTFS_REST=${ROOTFS_INFO#*:}
ROOTFS_FMT=${ROOTFS_REST%%:*}
ROOTFS_DEV=${ROOTFS_REST#*:}
if [ -n "$ROOTFS_DEV_OVERRIDE" ]; then
  ROOTFS_DEV="$ROOTFS_DEV_OVERRIDE"
fi

log "Artifacts in $OUT_DIR"
log "Rootfs: $ROOTFS_PATH (format=$ROOTFS_FMT, root=$ROOTFS_DEV)"

HAS_ROOTFS=1
if [ "$ROOTFS_KIND" = "none" ]; then
  HAS_ROOTFS=0
fi

if [ ! -f "$ROOTFS_PATH" ]; then
  if [ "$HAS_ROOTFS" = "1" ]; then
    warn "Rootfs missing at $ROOTFS_PATH"
    warn "Listing $OUT_DIR:"
    ls -al "$OUT_DIR" >&2 || true
    if [ "$ROOTFS_KIND" = "ubuntu" ]; then
      if [ -f "$CACHE_DIR/ubuntu-rootfs.img" ]; then
        log "Recovering rootfs from cache..."
        cp -f "$CACHE_DIR/ubuntu-rootfs.img" "$ROOTFS_PATH"
      elif [ -f "$CACHE_DIR/ubuntu-rootfs.img.xz" ]; then
        log "Recovering rootfs from cached xz..."
        xz -dk "$CACHE_DIR/ubuntu-rootfs.img.xz"
        cp -f "$CACHE_DIR/ubuntu-rootfs.img" "$ROOTFS_PATH"
      fi
    elif [ "$ROOTFS_KIND" = "debian" ]; then
      if [ -f "$CACHE_DIR/$(basename "$DEBIAN_ROOTFS_URL")" ]; then
        log "Recovering rootfs from cache..."
        cp -f "$CACHE_DIR/$(basename "$DEBIAN_ROOTFS_URL")" "$ROOTFS_PATH"
      fi
    elif [ "$ROOTFS_KIND" = "buildroot" ]; then
      if [ -f "$SRC_DIR/buildroot/output/images/rootfs.ext4" ]; then
        log "Recovering rootfs from buildroot output..."
        cp -f "$SRC_DIR/buildroot/output/images/rootfs.ext4" "$ROOTFS_PATH"
      fi
    fi
  fi
fi

if [ "$HAS_ROOTFS" = "1" ] && [ ! -f "$ROOTFS_PATH" ]; then
  err "Rootfs still missing after recovery: $ROOTFS_PATH"
  exit 1
fi

if [ "$NO_RUN" = "1" ]; then
  log "NO_RUN=1, build finished."
  exit 0
fi

FW="$OUT_DIR/fw_dynamic.bin"
if [ -f "$OUT_DIR/fw_jump.elf" ]; then
  FW="$OUT_DIR/fw_jump.elf"
fi
KERNEL="$OUT_DIR/Image"
UBOOT="$OUT_DIR/u-boot.bin"
UBOOT_ELF="$OUT_DIR/uboot.elf"
BOOT_IMAGE="$KERNEL"
if [ "$USE_UBOOT" = "1" ]; then
  if [ -f "$UBOOT_ELF" ]; then
    BOOT_IMAGE="$UBOOT_ELF"
  else
    BOOT_IMAGE="$UBOOT"
  fi
fi

log "Starting QEMU..."
QEMU_ARGS=(
  -machine virt -m "${QEMU_MEMORY:-4G}" -smp "${QEMU_SMP:-4}" -nographic
  -bios "$FW"
  -kernel "$BOOT_IMAGE"
  -device virtio-net-device,netdev=net0 -netdev user,id=net0
)

if [ "$USE_UBOOT" != "1" ]; then
  if [ "$HAS_ROOTFS" = "1" ]; then
    QEMU_ARGS+=(-append "root=${ROOTFS_DEV} rw console=ttyS0 rootwait rootfstype=ext4")
  else
    QEMU_ARGS+=(-append "console=ttyS0")
  fi
fi

if [ "$HAS_ROOTFS" = "1" ]; then
  QEMU_ARGS+=(-drive "file=$ROOTFS_PATH,format=$ROOTFS_FMT,if=virtio")
else
  warn "Running without rootfs (ROOTFS_KIND=none)."
fi

exec "$QEMU_BIN" "${QEMU_ARGS[@]}" $EXTRA_QEMU_ARGS
