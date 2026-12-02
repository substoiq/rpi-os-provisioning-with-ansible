#!/usr/bin/env bash
# Build the network installer and the TFTP tree for route B.
# Installed and started by the Ansible role netboot_installer on the netboot
# server (Raspberry Pi OS 64-bit). Runs as root.
#
#   OUT_DIR=<tftp dir>/rpi-installer NETBOOT_URL=http://<ip>:<port> \
#   INSTALLER_SRC=<dir with init, installer-lib.sh, udhcpc.script> \
#   build-installer.sh
#
# Result in OUT_DIR (one directory for both models):
#   start4.elf, fixup4.dat           Pi 4 firmware (the Pi 5 has it in EEPROM)
#   bcm2711-rpi-4-b.dtb              Pi 4 device tree
#   bcm2712*.dtb                     Pi 5 device trees
#   overlays/
#   kernel8.img + installer.cpio.gz            Pi 4 kernel + initramfs
#   kernel_2712.img + installer-2712.cpio.gz   Pi 5 kernel + initramfs
#   config.txt ([pi4] / [pi5] sections), cmdline.txt
#
# Raspberry Pi OS 64-bit ships both kernels (rpi-v8 and rpi-2712) with their
# modules, also on a Pi 4. Each initramfs gets the modules of its own kernel.
# The role runs this script again after a kernel update on the netboot server.

set -euo pipefail

log_info() { printf '[INFO]  %s\n' "$*"; }
log_ok()   { printf '[OK]    %s\n' "$*"; }
log_warn() { printf '[WARN]  %s\n' "$*" >&2; }
die()      { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
require_cmd() { command -v "$1" >/dev/null 2>&1 || die "Command not found: $1"; }

: "${OUT_DIR:?OUT_DIR is not set}"
: "${NETBOOT_URL:?NETBOOT_URL is not set}"
: "${INSTALLER_SRC:?INSTALLER_SRC is not set}"

FIRMWARE_DIR="${FIRMWARE_DIR:-/boot/firmware}"
BUSYBOX="${BUSYBOX:-/bin/busybox}"
MODULES_ROOT="${MODULES_ROOT:-/lib/modules}"
# Modules the installer may need. Built-in ones are skipped automatically;
# modules that do not exist for a kernel are skipped with a warning.
MODULES_PI4="vfat nls_cp437 nls_iso8859_1 nls_ascii uas usb_storage"
MODULES_PI5="vfat nls_cp437 nls_iso8859_1 nls_ascii nvme macb broadcom"

# newest_kver <suffix>: newest kernel version in MODULES_ROOT with this suffix.
newest_kver() {
    local dir
    dir="$(find "$MODULES_ROOT" -mindepth 1 -maxdepth 1 -type d -name "*$1" -printf '%f\n' 2>/dev/null | sort -V | tail -n 1)"
    printf '%s' "$dir"
}
KVER_PI4="${KVER_PI4:-$(newest_kver -rpi-v8)}"
KVER_PI5="${KVER_PI5:-$(newest_kver -rpi-2712)}"

[[ -d "$OUT_DIR" ]] || die "$OUT_DIR does not exist. Run the playbook netboot-server.yml."
for f in init installer-lib.sh udhcpc.script; do
    [[ -f "$INSTALLER_SRC/$f" ]] || die "Installer file $INSTALLER_SRC/$f not found."
done

require_cmd cpio
require_cmd gzip
# modprobe lives in /usr/sbin (or /sbin), which is not in the PATH of a normal
# user on Raspberry Pi OS. --show-depends works without root.
MODPROBE="${MODPROBE:-}"
if [[ -z "$MODPROBE" ]]; then
    for candidate in "$(command -v modprobe 2>/dev/null || true)" /usr/sbin/modprobe /sbin/modprobe; do
        if [[ -n "$candidate" && -x "$candidate" ]]; then
            MODPROBE="$candidate"
            break
        fi
    done
fi
[[ -n "$MODPROBE" && -x "$MODPROBE" ]] || die "modprobe not found. Install it: sudo apt install kmod"
[[ -x "$BUSYBOX" ]] || die "$BUSYBOX not found. Install it: sudo apt install busybox-static"
if command -v file >/dev/null 2>&1; then
    file -L "$BUSYBOX" | grep -q 'statically linked' \
        || die "$BUSYBOX is not statically linked. Install busybox-static."
else
    log_warn "Cannot check whether $BUSYBOX is static ('file' not installed)."
fi
[[ -n "$KVER_PI4" && -d "$MODULES_ROOT/$KVER_PI4" ]] \
    || die "No rpi-v8 kernel modules in $MODULES_ROOT (Raspberry Pi 4 kernel). Install linux-image-rpi-v8."
PI5_SUPPORTED=true
if [[ -z "$KVER_PI5" || ! -d "$MODULES_ROOT/$KVER_PI5" ]]; then
    PI5_SUPPORTED=false
    log_warn "No rpi-2712 kernel modules in $MODULES_ROOT: the installer will NOT support the Raspberry Pi 5."
    log_warn "Install it with: sudo apt install linux-image-rpi-2712"
fi

# kernel_image <kver> <firmware file name>: path of the kernel image.
# /boot/vmlinuz-* can be readable for root only; then use the copy on the
# firmware partition, which the kernel package keeps in sync.
kernel_image() {
    if [[ -r "/boot/vmlinuz-$1" ]]; then
        echo "/boot/vmlinuz-$1"
    elif [[ -r "$FIRMWARE_DIR/$2" ]]; then
        log_warn "/boot/vmlinuz-$1 not readable; using $FIRMWARE_DIR/$2 (must match kernel $1)." >&2
        echo "$FIRMWARE_DIR/$2"
    else
        die "No readable kernel image for $1 (/boot/vmlinuz-$1 or $FIRMWARE_DIR/$2)."
    fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# build_initramfs <kver> <"module list"> <output file>
build_initramfs() {
    local kver="$1" modules="$2" out="$3" rootfs mod deps kind path base plain
    rootfs="$WORK/rootfs-$kver"
    mkdir -p "$rootfs"/{bin,etc,lib/modules,proc,sys,dev,tmp,mnt,run}
    log_info "Building installer initramfs for kernel $kver"
    cp "$BUSYBOX" "$rootfs/bin/busybox"
    install -m 0755 "$INSTALLER_SRC/init" "$rootfs/init"
    install -m 0644 "$INSTALLER_SRC/installer-lib.sh" "$rootfs/lib/installer-lib.sh"
    install -m 0755 "$INSTALLER_SRC/udhcpc.script" "$rootfs/lib/udhcpc.script"
    printf 'NETBOOT_URL="%s"\n' "$NETBOOT_URL" >"$rootfs/etc/installer.conf"

    # Kernel modules (with dependencies, in load order). Compressed modules are
    # decompressed because busybox insmod loads plain .ko files only.
    : >"$rootfs/lib/modules/modules.order"
    for mod in $modules; do
        deps="$("$MODPROBE" --show-depends -S "$kver" "$mod" 2>/dev/null || true)"
        [[ -n "$deps" ]] || { log_warn "Module $mod not found for $kver; skipped."; continue; }
        while read -r kind path _; do
            [[ "$kind" == "insmod" ]] || continue      # 'builtin <name>' needs nothing
            base="$(basename "$path")"
            plain="${base%.xz}"; plain="${plain%.zst}"; plain="${plain%.gz}"
            grep -qx "$plain" "$rootfs/lib/modules/modules.order" && continue
            case "$base" in
                *.ko.xz)  xz -dc "$path" >"$rootfs/lib/modules/$plain" ;;
                *.ko.zst) zstd -dcq "$path" >"$rootfs/lib/modules/$plain" ;;
                *.ko.gz)  gzip -dc "$path" >"$rootfs/lib/modules/$plain" ;;
                *.ko)     cp "$path" "$rootfs/lib/modules/$plain" ;;
                *) log_warn "Unknown module format: $path"; continue ;;
            esac
            echo "$plain" >>"$rootfs/lib/modules/modules.order"
        done <<<"$deps"
    done
    log_info "Modules ($kver): $(tr '\n' ' ' <"$rootfs/lib/modules/modules.order")"
    (cd "$rootfs" && find . -print0 | cpio --null -o -H newc --quiet) | gzip -9 >"$out"
}

build_initramfs "$KVER_PI4" "$MODULES_PI4" "$WORK/installer.cpio.gz"
KERNEL_PI4="$(kernel_image "$KVER_PI4" kernel8.img)"
if [[ "$PI5_SUPPORTED" == "true" ]]; then
    build_initramfs "$KVER_PI5" "$MODULES_PI5" "$WORK/installer-2712.cpio.gz"
    KERNEL_PI5="$(kernel_image "$KVER_PI5" kernel_2712.img)"
fi

log_info "Copying firmware and kernel to $OUT_DIR"
for f in start4.elf fixup4.dat bcm2711-rpi-4-b.dtb; do
    [[ -f "$FIRMWARE_DIR/$f" ]] || die "Firmware file $FIRMWARE_DIR/$f not found."
    cp "$FIRMWARE_DIR/$f" "$OUT_DIR/$f"
done
if [[ "$PI5_SUPPORTED" == "true" ]]; then
    compgen -G "$FIRMWARE_DIR/bcm2712*.dtb" >/dev/null \
        || die "No Raspberry Pi 5 device trees (bcm2712*.dtb) in $FIRMWARE_DIR."
    cp "$FIRMWARE_DIR"/bcm2712*.dtb "$OUT_DIR/"
fi
rm -rf "$OUT_DIR/overlays.new"
cp -r "$FIRMWARE_DIR/overlays" "$OUT_DIR/overlays.new"
rm -rf "$OUT_DIR/overlays"
mv "$OUT_DIR/overlays.new" "$OUT_DIR/overlays"
cp "$KERNEL_PI4" "$OUT_DIR/kernel8.img"
cp "$WORK/installer.cpio.gz" "$OUT_DIR/installer.cpio.gz"
if [[ "$PI5_SUPPORTED" == "true" ]]; then
    cp "$KERNEL_PI5" "$OUT_DIR/kernel_2712.img"
    cp "$WORK/installer-2712.cpio.gz" "$OUT_DIR/installer-2712.cpio.gz"
fi

{
    echo "# Generated by rpi-os-provisioning-with-ansible (build-installer.sh)."
    echo "# Network installer for Raspberry Pi 4 and Raspberry Pi 5."
    echo "[pi4]"
    echo "kernel=kernel8.img"
    echo "initramfs installer.cpio.gz followkernel"
    if [[ "$PI5_SUPPORTED" == "true" ]]; then
        echo "[pi5]"
        echo "kernel=kernel_2712.img"
        echo "initramfs installer-2712.cpio.gz followkernel"
        echo "# Enable the external PCIe connector (needed for boards that are not HAT+)."
        echo "dtparam=pciex1"
    fi
    echo "[all]"
    echo "arm_64bit=1"
    echo "disable_splash=1"
} >"$OUT_DIR/config.txt"
echo "console=tty1 rdinit=/init loglevel=3" >"$OUT_DIR/cmdline.txt"

chmod -R a+rX "$OUT_DIR"
log_ok "Installer ready in $OUT_DIR ($(du -sh "$OUT_DIR" | cut -f1)); Pi 4: $KVER_PI4; Pi 5: ${KVER_PI5:-not supported}"
