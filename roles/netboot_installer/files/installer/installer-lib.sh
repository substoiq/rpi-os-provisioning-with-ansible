# Installer functions for route B. POSIX sh (busybox ash compatible).
# Sourced by installer/init inside the installer initramfs, and by
# the tests. Paths and commands can be overridden for testing.

SYS_ROOT="${SYS_ROOT:-/sys}"
DEV_ROOT="${DEV_ROOT:-/dev}"
MODEL_FILE="${MODEL_FILE:-/proc/device-tree/model}"
NET_IF="${NET_IF:-eth0}"
DHCP_ENV="${DHCP_ENV:-/tmp/dhcp.env}"

say() {
    printf '%s\n' "[installer] $*"
}

banner() {
    printf '\n%s\n%s\n%s\n\n' "========================================================" \
        "  $*" "========================================================"
}

# Explicit character lists: some busybox builds do not support classes such
# as [:upper:] in tr.
UPPER_CHARS='ABCDEFGHIJKLMNOPQRSTUVWXYZ'
LOWER_CHARS='abcdefghijklmnopqrstuvwxyz'
URL_SAFE_CHARS="${UPPER_CHARS}${LOWER_CHARS}0123456789._:/-"

# Normalise a hostname from DHCP: first label, lowercase. Prints the result.
normalise_hostname() {
    printf '%s' "${1%%.*}" | tr "$UPPER_CHARS" "$LOWER_CHARS" | tr -d ' \t\r\n'
}

# RFC 1123 label, lowercase.
valid_hostname() {
    printf '%s' "$1" | grep -Eq '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'
}

# Make a message safe for a URL query value.
url_msg() {
    printf '%s' "$*" | tr -c "$URL_SAFE_CHARS" '+' | cut -c1-200
}

# find_usb_disk: prints the name (e.g. sda) of the ONE whole disk that is
# attached via USB. Returns 1 when there is none, 2 when there are several.
# SD cards (mmcblk*) and any non-USB disk are never selected.
find_usb_disk() {
    found=""
    count=0
    for blk in "$SYS_ROOT"/block/sd*; do
        [ -e "$blk" ] || continue
        name="${blk##*/}"
        devpath="$(readlink -f "$blk/device" 2>/dev/null || true)"
        case "$devpath" in
            */usb*) ;;
            *) continue ;;
        esac
        size="$(cat "$blk/size" 2>/dev/null || echo 0)"
        [ "$size" -gt 0 ] 2>/dev/null || continue
        found="$name"
        count=$((count + 1))
    done
    [ "$count" -eq 0 ] && return 1
    [ "$count" -gt 1 ] && return 2
    printf '%s\n' "$found"
}

# board_family: prints pi4, pi5 or unknown (from the device tree model).
board_family() {
    model="$(tr -d '\000' <"$MODEL_FILE" 2>/dev/null || true)"
    case "$model" in
        "Raspberry Pi 4"*) echo pi4 ;;
        "Raspberry Pi 5"*) echo pi5 ;;
        *) echo unknown ;;
    esac
}

# find_nvme_disk: prints the name (e.g. nvme0n1) of the ONE NVMe disk.
# Returns 1 when there is none, 2 when there are several. Partitions are not
# listed in /sys/block, so only whole disks are counted.
find_nvme_disk() {
    found=""
    count=0
    for blk in "$SYS_ROOT"/block/nvme*; do
        [ -e "$blk" ] || continue
        size="$(cat "$blk/size" 2>/dev/null || echo 0)"
        [ "$size" -gt 0 ] 2>/dev/null || continue
        found="${blk##*/}"
        count=$((count + 1))
    done
    [ "$count" -eq 0 ] && return 1
    [ "$count" -gt 1 ] && return 2
    printf '%s\n' "$found"
}

# find_target_disk <pi4|pi5>: Pi 4 -> the one USB disk; Pi 5 -> the one NVMe
# disk. Same return codes as find_usb_disk / find_nvme_disk; 3 = unknown model.
find_target_disk() {
    case "$1" in
        pi4) find_usb_disk ;;
        pi5) find_nvme_disk ;;
        *) return 3 ;;
    esac
}

# partition_path <disk name> <number>: /dev/sda1, /dev/nvme0n1p1, ...
partition_path() {
    case "$1" in
        nvme*|mmcblk*) echo "$DEV_ROOT/${1}p$2" ;;
        *) echo "$DEV_ROOT/$1$2" ;;
    esac
}

# ensure_pciex1 <config.txt>: make sure the installed system on a Pi 5 enables
# the external PCIe connector (needed for NVMe boards that are not HAT+).
ensure_pciex1() {
    grep -Eq '^[[:space:]]*dtparam=(pciex1|nvme)([[:space:]]|$)' "$1" && return 0
    {
        echo ""
        echo "# Added by rpi-os-provisioning: enable the external PCIe connector"
        echo "# (needed for NVMe boards that are not HAT+; harmless on HAT+ boards)."
        echo "[pi5]"
        echo "dtparam=pciex1"
        echo "[all]"
    } >>"$1"
}

# disk_size_bytes <disk name>  (sysfs size is in 512-byte sectors)
disk_size_bytes() {
    sectors="$(cat "$SYS_ROOT/block/$1/size" 2>/dev/null || echo 0)"
    echo $((sectors * 512))
}

# meta_value <file> <key>
meta_value() {
    sed -n "s/^$2=//p" "$1" | head -n 1
}

# read_dhcp_hostname: prints the hostname written by the udhcpc script.
read_dhcp_hostname() {
    [ -f "$DHCP_ENV" ] || return 0
    sed -n 's/^hostname=//p' "$DHCP_ENV" | head -n 1
}
