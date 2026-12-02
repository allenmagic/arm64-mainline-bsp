FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential bc bison flex \
    libssl-dev libelf-dev libncurses-dev \
    python3 python3-dev python3-setuptools \
    python3-pyelftools python3-pycryptodome swig perl pkg-config \
    device-tree-compiler \
    gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu \
    zstd xz-utils cpio rsync kmod dwarves file ca-certificates git ccache jq curl \
    uuid-dev libgnutls28-dev \
 && rm -rf /var/lib/apt/lists/*

# 用法（在仓库根目录）:
#   docker build -t arm64-bsp-builder docker/
#   docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
#     -v "$PWD:/work" -w /work arm64-bsp-builder bash
