FROM ubuntu:22.04

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential git curl wget xz-utils unzip ca-certificates \
    python3 python3-pip pkg-config meson ninja-build \
    bison flex libgmp-dev libmpfr-dev libmpc-dev texinfo \
    libncurses-dev libssl-dev bc perl \
    device-tree-compiler libglib2.0-dev libpixman-1-dev zlib1g-dev \
    libslirp-dev qemu-system-misc opensbi u-boot-qemu \
    gcc-riscv64-linux-gnu binutils-riscv64-linux-gnu \
    && rm -rf /var/lib/apt/lists/*

RUN python3 -m pip install --upgrade pip setuptools wheel distlib

ENV LANG=C.UTF-8
WORKDIR /work

COPY qemu_riscv_entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
