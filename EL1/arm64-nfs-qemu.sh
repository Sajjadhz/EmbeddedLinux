#!/usr/bin/env bash
set -euo pipefail

########################################
# USER CONFIG
########################################
ARCH=arm64
CROSS_COMPILE=${CROSS_COMPILE:-aarch64-rpi4-linux-gnu-}
CROSS_COMPILER_PATH=${CROSS_COMPILER_PATH:-/home/sajjad/x-tools/aarch64-rpi4-linux-gnu/bin}

WORKDIR=/tmp/arm-nfs-build
ROOTFS=/tmp/test

KERNEL_VERSION=6.18.8
BUSYBOX_VERSION=1_36_1

QEMU_MACHINE=virt
QEMU_CPU=cortex-a72
QEMU_MEMORY=2G

JOBS=$(($(nproc) * 2))

SKIP_BUILD=${SKIP_BUILD:-0}

export PATH="${CROSS_COMPILER_PATH}:$PATH"
VMLINUX=""

########################################
# UTILS
########################################
info() { echo -e "\033[1;32m[INFO]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
die()  { echo -e "\033[1;31m[ERR]\033[0m  $*"; exit 1; }

########################################
# CHECKS
########################################
check_env() {
    command -v ${CROSS_COMPILE}gcc >/dev/null || die "Cross compiler not found"
    command -v qemu-system-aarch64 >/dev/null || die "qemu-system-aarch64 not installed"
    command -v wget >/dev/null || die "wget not found"
    command -v make >/dev/null || die "make not found"
}

########################################
# DIRECTORIES
########################################
prepare_dirs() {
    mkdir -p "$WORKDIR" "$ROOTFS"
    rm -rf "$ROOTFS"/*
}

########################################
# DOWNLOAD SOURCES
########################################
download_sources() {
    cd "$WORKDIR"

    [ -f linux-${KERNEL_VERSION}.tar.xz ] || \
        wget https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-${KERNEL_VERSION}.tar.xz

    [ -f busybox-${BUSYBOX_VERSION}.tar.gz ] || \
        wget https://github.com/mirror/busybox/archive/refs/tags/${BUSYBOX_VERSION}.tar.gz

    [ -d linux-${KERNEL_VERSION} ] || tar xf linux-${KERNEL_VERSION}.tar.xz
    [ -d busybox-${BUSYBOX_VERSION} ] || tar xf busybox-${BUSYBOX_VERSION}.tar.gz
}

########################################
# BUILD KERNEL
########################################
build_kernel() {
    info "Building kernel..."

    cd "$WORKDIR/linux-${KERNEL_VERSION}"

    make ARCH=$ARCH CROSS_COMPILE=$CROSS_COMPILE mrproper
    make ARCH=$ARCH CROSS_COMPILE=$CROSS_COMPILE defconfig

    # --- Minimal headless + NFS ---
    ./scripts/config \
        --enable CONFIG_NET \
        --enable CONFIG_INET \
        --enable CONFIG_NFS_FS \
        --enable CONFIG_ROOT_NFS \
        --enable CONFIG_IP_PNP \
        --enable CONFIG_IP_PNP_DHCP \
        --enable CONFIG_VIRTIO \
        --enable CONFIG_VIRTIO_NET \
        --enable CONFIG_VIRTIO_CONSOLE \
        --enable CONFIG_SERIAL_AMBA_PL011 \
        --enable CONFIG_SERIAL_AMBA_PL011_CONSOLE

    # --- Disable graphics / DRM / GPU ---
    ./scripts/config \
        --disable CONFIG_DRM \
        --disable CONFIG_DRM_KMS_HELPER \
        --disable CONFIG_DRM_VIRTIO_GPU \
        --disable CONFIG_DRM_MSM \
        --disable CONFIG_DRM_AMDGPU \
        --disable CONFIG_DRM_NOUVEAU \
        --disable CONFIG_FB \
        --disable CONFIG_FRAMEBUFFER_CONSOLE \
        --disable CONFIG_LOGO \
        --disable CONFIG_VGA_CONSOLE \
        --disable CONFIG_SOUND \
        --disable CONFIG_SND \
        --disable CONFIG_USB_VIDEO_CLASS \
        --disable CONFIG_MEDIA_SUPPORT

    make ARCH=$ARCH CROSS_COMPILE=$CROSS_COMPILE olddefconfig

    make -j$JOBS ARCH=$ARCH CROSS_COMPILE=$CROSS_COMPILE

    VMLINUX="$WORKDIR/linux-${KERNEL_VERSION}/arch/arm64/boot/Image"
    [ -f "$VMLINUX" ] || die "Kernel Image not found"
}

########################################
# BUILD BUSYBOX
########################################
build_busybox() {
    info "Building BusyBox..."

    cd "$WORKDIR/busybox-${BUSYBOX_VERSION}"

    make ARCH=$ARCH CROSS_COMPILE=$CROSS_COMPILE distclean
    make ARCH=$ARCH CROSS_COMPILE=$CROSS_COMPILE defconfig

    sed -i 's/# CONFIG_STATIC is not set/CONFIG_STATIC=y/' .config
    sed -i 's/CONFIG_TC=y/# CONFIG_TC is not set/' .config

    make -j$JOBS ARCH=$ARCH CROSS_COMPILE=$CROSS_COMPILE
    make ARCH=$ARCH CROSS_COMPILE=$CROSS_COMPILE CONFIG_PREFIX=$ROOTFS install
}

########################################
# ROOTFS
########################################
setup_rootfs() {
    info "Setting up rootfs..."

    mkdir -p $ROOTFS/{proc,sys,dev,etc,root,tmp}

    cat > $ROOTFS/init <<'EOF'
#!/bin/sh
mount -t proc proc /proc
mount -t sysfs sysfs /sys
exec /bin/sh
EOF
    chmod +x $ROOTFS/init

    echo "root:x:0:0:root:/root:/bin/sh" > $ROOTFS/etc/passwd
}

########################################
# VERIFY EXISTING BUILD
########################################
find_kernel_image() {
    VMLINUX="$WORKDIR/linux-${KERNEL_VERSION}/arch/arm64/boot/Image"
    [ -f "$VMLINUX" ] || die "Kernel Image not found (SKIP_BUILD=1)"
}

verify_rootfs() {
    [ -x "$ROOTFS/init" ] || die "init not found in rootfs"
    [ -f "$ROOTFS/bin/busybox" ] || die "BusyBox not found in rootfs"
}

########################################
# NFS
########################################
setup_nfs() {
    info "Configuring NFS..."

    grep -q "$ROOTFS" /etc/exports || \
        echo "$ROOTFS *(rw,no_root_squash,no_subtree_check)" | sudo tee -a /etc/exports

    sudo exportfs -ra
}

########################################
# QEMU
########################################
start_qemu() {
    info "Starting QEMU..."

    sudo ip link del tap0 2>/dev/null || true
    sudo ip tuntap add tap0 mode tap user $(whoami)
    sudo ip addr add 192.168.200.1/24 dev tap0
    sudo ip link set tap0 up

    echo 1 | sudo tee /proc/sys/net/ipv4/ip_forward >/dev/null
    sudo iptables -t nat -A POSTROUTING -s 192.168.200.0/24 -j MASQUERADE 2>/dev/null || true

    HOST_IP=$(ip route get 8.8.8.8 | awk '{print $7}')

    sudo qemu-system-aarch64 \
        -M $QEMU_MACHINE \
        -cpu $QEMU_CPU \
        -m $QEMU_MEMORY \
        -kernel "$VMLINUX" \
        -append "console=ttyAMA0 root=/dev/nfs rw nfsroot=$HOST_IP:$ROOTFS ip=192.168.200.50::192.168.200.1:255.255.255.0::eth0:off init=/init" \
        -netdev tap,id=net0,ifname=tap0,script=no,downscript=no \
        -device virtio-net-device,netdev=net0 \
        -nographic
}

########################################
# MAIN
########################################
main() {
    echo "========================================"
    echo " ARM64 NFS QEMU (SKIP_BUILD=$SKIP_BUILD)"
    echo "========================================"

    check_env

    if [ "$SKIP_BUILD" -eq 0 ]; then
        prepare_dirs
        download_sources
        build_kernel
        build_busybox
        setup_rootfs
    else
        find_kernel_image
        verify_rootfs
    fi

    setup_nfs
    start_qemu
}

main
