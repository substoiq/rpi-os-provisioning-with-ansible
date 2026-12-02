#!/usr/bin/env bash
# Snippets run with bash -c receive their input as $1 on purpose.
# shellcheck disable=SC2016
# Offline tests. No Raspberry Pi needed. Run on Linux or macOS with bash,
# python3 and ansible-core (busybox and cpio are used when installed):
#
#   ./tests/run-tests.sh
#
# Covers:
#   - netboot-http.py: release (claim) is one-shot, expiry, reports, file
#     serving, path traversal, input validation, status page (HTML escaping,
#     no cloud-init content) and status.json
#   - installer-lib.sh: disk selection (Pi 4 USB, Pi 5 NVMe, never SD or
#     other disks), hostname handling, config.txt for the Pi 5
#   - build-installer.sh with a mocked netboot server
#   - Ansible: filters (SSH keys, EEPROM), node fact parsing, cloud-init
#     rendering (tests/ansible-tests.yml) and a syntax check of every playbook
#   - yamllint, ansible-lint and shellcheck when they are installed

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
export PYTHONDONTWRITEBYTECODE=1
SERVER_PID=""
cleanup() {
    [[ -n "$SERVER_PID" ]] && kill "$SERVER_PID" 2>/dev/null
    [[ -n "${KEEP_WORK:-}" ]] || rm -rf "$WORK"
}
trap cleanup EXIT

PASS=0
FAIL=0
SKIP=0
ok()   { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$*"; }
skip() { SKIP=$((SKIP + 1)); printf '  [SKIP] %s\n' "$*"; }
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else fail "$d"; fi; }
check_not() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then fail "$d"; else ok "$d"; fi; }

# ============================================================================
echo "netboot-http.py"
STATE="$WORK/state"
HTTP_ROOT="$WORK/http"
TFTP_ROOT="$WORK/tftp"
mkdir -p "$HTTP_ROOT/image" "$HTTP_ROOT/cloud-init" "$STATE" "$TFTP_ROOT/rpi-installer" "$WORK/bin-http"
echo "image-bytes" >"$HTTP_ROOT/image/current.img.xz"
printf 'name=test.img.xz\nsize=2700000000\nsha256=abc\n' >"$HTTP_ROOT/image/image.meta"
printf '#cloud-config\nusers:\n  - ssh_authorized_keys: ["ssh-ed25519 AAAASECRETKEY"]\n' >"$HTTP_ROOT/cloud-init/user-data"
touch "$TFTP_ROOT/rpi-installer/installer.cpio.gz"
printf '#!/usr/bin/env bash\necho active\n' >"$WORK/bin-http/systemctl"; chmod +x "$WORK/bin-http/systemctl"
echo "secret" >"$WORK/outside.txt"
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
SYSTEMCTL_BIN="$WORK/bin-http/systemctl" python3 "$REPO_ROOT/roles/netboot_server/files/netboot-http.py" \
    --http-root "$HTTP_ROOT" --state "$STATE" --tftp-root "$TFTP_ROOT" \
    --bind 127.0.0.1 --port "$PORT" >"$WORK/http.log" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 50); do
    python3 - "$PORT" <<'PY' 2>/dev/null && break
import socket, sys; socket.create_connection(("127.0.0.1", int(sys.argv[1])), 0.2)
PY
    sleep 0.1
done

http_code() { # http_code <path>  -> prints the status code
    python3 - "$PORT" "$1" <<'PY'
import sys, urllib.request, urllib.error
try:
    r = urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}{sys.argv[2]}", timeout=5)
    print(r.status)
except urllib.error.HTTPError as e:
    print(e.code)
PY
}
arm() { mkdir -p "$STATE/armed"; echo "expires=$(( $(date +%s) + $2 ))" >"$STATE/armed/$1"; }

check "claim without release -> 403" test "$(http_code '/api/claim?host=rpi4-13&mac=dc:a6:32:00:00:01')" = 403
arm rpi4-13 600
check "claim with release -> 200" test "$(http_code '/api/claim?host=rpi4-13&mac=dc:a6:32:00:00:01')" = 200
check "release is consumed (armed file gone)" test ! -e "$STATE/armed/rpi4-13"
check "claimed file records the MAC" grep -q 'mac=dc:a6:32:00:00:01' "$STATE/claimed/rpi4-13"
check "second claim -> 403 (one-shot)" test "$(http_code '/api/claim?host=rpi4-13&mac=dc:a6:32:00:00:01')" = 403
check "status 'claimed' written" grep -q '^claimed ' "$STATE/status/rpi4-13"
check "report after claim -> 200" test "$(http_code '/api/report?host=rpi4-13&status=done&msg=installed+x')" = 200
check "status 'done' written" grep -q '^done .* installed x' "$STATE/status/rpi4-13"
check "report for unclaimed host -> 403" test "$(http_code '/api/report?host=rpi4-99&status=done')" = 403
check "report with unknown status -> 400" test "$(http_code '/api/report?host=rpi4-13&status=hacked')" = 400
arm rpi4-14 -10
check "expired release -> 403" test "$(http_code '/api/claim?host=rpi4-14&mac=dc:a6:32:00:00:02')" = 403
check "expired release is removed" test ! -e "$STATE/armed/rpi4-14"
check "invalid hostname -> 400" test "$(http_code '/api/claim?host=RPI_bad!&mac=dc:a6:32:00:00:02')" = 400
arm rpi4-15 600
check "invalid MAC -> 400" test "$(http_code '/api/claim?host=rpi4-15&mac=zz')" = 400
check "invalid MAC: release kept" test -e "$STATE/armed/rpi4-15"
check "serves files from the HTTP root" test "$(http_code '/files/image/current.img.xz')" = 200
check "path traversal refused -> 404" test "$(http_code '/files/../outside.txt')" = 404
check "encoded path traversal refused -> 404" test "$(http_code '/files/%2e%2e/outside.txt')" = 404
check "unknown path -> 404" test "$(http_code '/nothing')" = 404

# Status page
http_body() { # http_body <path>
    python3 - "$PORT" "$1" <<'PY'
import sys, urllib.request
print(urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}{sys.argv[2]}", timeout=5).read().decode())
PY
}
http_code '/api/report?host=rpi4-13&status=failed&msg=%3Cscript%3Ealert(1)%3C%2Fscript%3E' >/dev/null
PAGE="$(http_body /)"
check "status page -> 200" test "$(http_code /)" = 200
check "status page shows the host status" grep -q 'rpi4-13' <<<"$PAGE"
check "status page shows the open release" grep -q 'rpi4-15' <<<"$PAGE"
check "status page shows services as active" grep -q 'class="ok">active' <<<"$PAGE"
check "status page shows image and installer" bash -c 'grep -q "test.img.xz (2.7 GB" <<<"$1" && grep -q "built " <<<"$1"' _ "$PAGE"
check "installer message is HTML-escaped (no script injection)" bash -c 'grep -q "&lt;script&gt;" <<<"$1" && ! grep -q "<script>" <<<"$1"' _ "$PAGE"
check_not "status page never shows cloud-init content (keys)" grep -q 'SECRETKEY' <<<"$PAGE"
check "status.json is valid JSON with services" bash -c 'python3 -c "import json,sys; d=json.loads(sys.argv[1]); assert d[\"services\"][\"rpi-netboot-http.service\"]==\"active\"; assert d[\"installer\"][\"present\"]" "$1"' _ "$(http_body /status.json)"
kill "$SERVER_PID" 2>/dev/null; SERVER_PID=""

# ============================================================================
if command -v busybox >/dev/null 2>&1; then SH=(busybox sh); SH_NAME="busybox sh"; else SH=(sh); SH_NAME="sh"; fi
echo "installer-lib.sh (with $SH_NAME)"
SYS="$WORK/sys"
mk_disk() { # mk_disk <name> <device path> <sectors>
    mkdir -p "$SYS/block/$1" "$SYS/devices/$2"
    ln -sfn "$SYS/devices/$2" "$SYS/block/$1/device"
    echo "$3" >"$SYS/block/$1/size"
}
lib_run() { # lib_run <shell code>
    SYS_ROOT="$SYS" "${SH[@]}" -c ". '$REPO_ROOT/roles/netboot_installer/files/installer/installer-lib.sh'; $1"
}

rm -rf "$SYS"; mk_disk sda "platform/scb/pcie/usb2/2-1/host0/target0:0:0/0:0:0:0" 250069680
mkdir -p "$SYS/block/mmcblk0"
check "one USB disk -> sda" test "$(lib_run find_usb_disk)" = sda

rm -rf "$SYS"; mk_disk sda "platform/ata/host0/target0:0:0/0:0:0:0" 250069680
mkdir -p "$SYS/block/mmcblk0"
lib_run find_usb_disk >/dev/null; rc=$?
check "non-USB disk and SD card are never selected (rc 1)" test "$rc" -eq 1

rm -rf "$SYS"; mk_disk sda "platform/scb/pcie/usb2/2-1/host0/target0:0:0/0:0:0:0" 250069680
mk_disk sdb "platform/scb/pcie/usb2/2-2/host1/target1:0:0/1:0:0:0" 250069680
lib_run find_usb_disk >/dev/null; rc=$?
check "two USB disks -> refused (rc 2)" test "$rc" -eq 2

rm -rf "$SYS"; mk_disk sda "platform/scb/pcie/usb2/2-1/host0/target0:0:0/0:0:0:0" 0
lib_run find_usb_disk >/dev/null; rc=$?
check "USB device without media (size 0) is ignored" test "$rc" -eq 1

check "hostname normalised (FQDN, uppercase)" test "$(lib_run 'normalise_hostname RPI4-13.home.arpa')" = rpi4-13
check "valid hostname accepted" lib_run 'valid_hostname rpi4-13'
check_not "invalid hostname refused" lib_run 'valid_hostname "bad_name!"'
check "message made URL-safe" test "$(lib_run 'url_msg "a b&c=d"')" = "a+b+c+d"
# Raspberry Pi 5: NVMe disk selection
mk_nvme() { # mk_nvme <name> <sectors>
    mkdir -p "$SYS/block/$1"
    echo "$2" >"$SYS/block/$1/size"
}
rm -rf "$SYS"; mk_nvme nvme0n1 1953525168
mk_disk sda "platform/axi/1000120000.pcie/usb3/3-1/host0/target0:0:0/0:0:0:0" 250069680
mkdir -p "$SYS/block/mmcblk0"
check "Pi 5: the one NVMe disk is selected (USB stick and SD card ignored)" test "$(lib_run 'find_target_disk pi5')" = nvme0n1
check "Pi 4: the USB disk is selected on the same system" test "$(lib_run 'find_target_disk pi4')" = sda

rm -rf "$SYS"; mk_nvme nvme0n1 1953525168; mk_nvme nvme1n1 1953525168
lib_run 'find_target_disk pi5' >/dev/null; rc=$?
check "Pi 5: two NVMe disks -> refused (rc 2)" test "$rc" -eq 2

rm -rf "$SYS"; mk_disk sda "platform/axi/1000120000.pcie/usb3/3-1/host0/target0:0:0/0:0:0:0" 250069680
lib_run 'find_target_disk pi5' >/dev/null; rc=$?
check "Pi 5: only a USB disk -> no target (rc 1, USB never used on a Pi 5)" test "$rc" -eq 1

rm -rf "$SYS"; mk_nvme nvme0n1 0
lib_run 'find_target_disk pi5' >/dev/null; rc=$?
check "Pi 5: NVMe without size is ignored" test "$rc" -eq 1

check "unknown model -> no target (rc 3)" bash -c "SYS_ROOT='$SYS' ${SH[*]} -c \". '$REPO_ROOT/roles/netboot_installer/files/installer/installer-lib.sh'; find_target_disk unknown\"; test \$? -eq 3"
check "partition path for USB disk" test "$(lib_run 'partition_path sda 1')" = /dev/sda1
check "partition path for NVMe disk" test "$(lib_run 'partition_path nvme0n1 1')" = /dev/nvme0n1p1

printf 'Raspberry Pi 5 Model B Rev 1.0\000' >"$WORK/model5"
printf 'Raspberry Pi 4 Model B Rev 1.5\000' >"$WORK/model4"
printf 'Raspberry Pi 3 Model B Rev 1.2\000' >"$WORK/model3"
check "board family: Pi 5" test "$(MODEL_FILE="$WORK/model5" lib_run board_family)" = pi5
check "board family: Pi 4" test "$(MODEL_FILE="$WORK/model4" lib_run board_family)" = pi4
check "board family: other -> unknown" test "$(MODEL_FILE="$WORK/model3" lib_run board_family)" = unknown

printf '[all]\narm_64bit=1\nauto_initramfs=1\n' >"$WORK/config.txt"
lib_run "ensure_pciex1 '$WORK/config.txt'"
lib_run "ensure_pciex1 '$WORK/config.txt'"
check "Pi 5 config.txt gets dtparam=pciex1 once" test "$(grep -c '^dtparam=pciex1' "$WORK/config.txt")" -eq 1
check "dtparam=pciex1 is in a [pi5] section, followed by [all]" bash -c "grep -A1 '^\[pi5\]' '$WORK/config.txt' | grep -q '^dtparam=pciex1' && tail -n1 '$WORK/config.txt' | grep -qx '\[all\]'"
printf 'dtparam=nvme\n' >"$WORK/config2.txt"
lib_run "ensure_pciex1 '$WORK/config2.txt'"
check "existing dtparam=nvme is respected (nothing added)" test "$(wc -l <"$WORK/config2.txt")" -eq 1

printf 'name=x.img.xz\nsize=123\nsha256=abc\n' >"$WORK/meta"
check "image.meta values read" test "$(lib_run "meta_value '$WORK/meta' size")" = 123

# ============================================================================
echo "build-installer.sh (mocked netboot server)"
if ! command -v cpio >/dev/null 2>&1; then
    echo "  [SKIP] cpio not installed"
else
BI="$WORK/bi"
mkdir -p "$BI/fw/overlays" "$BI/modules/6.12.1+rpt-rpi-v8/kernel" "$BI/modules/6.12.1+rpt-rpi-2712/kernel" \
         "$BI/root/tftp/rpi-installer" "$BI/bin"
for f in start4.elf fixup4.dat bcm2711-rpi-4-b.dtb bcm2712-rpi-5-b.dtb bcm2712d0-rpi-5-b.dtb kernel8.img kernel_2712.img overlays/x.dtbo; do
    echo "$f" >"$BI/fw/$f"
done
echo "busybox" >"$BI/bin/busybox"; chmod +x "$BI/bin/busybox"
# 'file' reports the fake busybox as a static binary (the real check is
# covered below with a non-static busybox).
printf '#!/usr/bin/env bash\necho "$2: ELF 64-bit LSB executable, ARM aarch64, statically linked"\n' >"$BI/bin/file"
chmod +x "$BI/bin/file"
echo "fake vfat module" | xz -c >"$BI/modules/6.12.1+rpt-rpi-v8/kernel/vfat.ko.xz"
echo "fake nvme module" | xz -c >"$BI/modules/6.12.1+rpt-rpi-2712/kernel/nvme.ko.xz"
cat >"$BI/bin/modprobe" <<'EOF'
#!/usr/bin/env bash
# modprobe --show-depends -S <kver> <module>
kver="$3"; mod="$4"; ko="$BI_MODULES/$kver/kernel/$mod.ko.xz"
if [[ -f "$ko" ]]; then echo "insmod $ko"; else echo "builtin $mod"; fi
EOF
chmod +x "$BI/bin/modprobe"
run_build() { # run_build <name> [env...]
    local name="$1"; shift
    env OUT_DIR="$BI/root/tftp/rpi-installer" NETBOOT_URL="http://192.0.2.5:8090" \
        INSTALLER_SRC="$REPO_ROOT/roles/netboot_installer/files/installer" FIRMWARE_DIR="$BI/fw" BUSYBOX="$BI/bin/busybox" \
        MODULES_ROOT="$BI/modules" MODPROBE="$BI/bin/modprobe" BI_MODULES="$BI/modules" PATH="$BI/bin:$PATH" "$@" \
        "$REPO_ROOT/roles/netboot_installer/files/build-installer.sh" >"$WORK/$name.out" 2>&1
}
OUT="$BI/root/tftp/rpi-installer"
run_build build
check "build-installer: succeeds with Pi 4 and Pi 5 kernels" test $? -eq 0
check "build-installer: Pi 4 files present" bash -c "cd '$OUT' && test -f start4.elf -a -f fixup4.dat -a -f bcm2711-rpi-4-b.dtb -a -f kernel8.img -a -f installer.cpio.gz"
check "build-installer: Pi 5 files present (both bcm2712 dtbs)" bash -c "cd '$OUT' && test -f kernel_2712.img -a -f installer-2712.cpio.gz -a -f bcm2712-rpi-5-b.dtb -a -f bcm2712d0-rpi-5-b.dtb"
check "build-installer: config.txt has [pi4] and [pi5] sections" bash -c "grep -qx '\[pi4\]' '$OUT/config.txt' && grep -qx '\[pi5\]' '$OUT/config.txt' && grep -qx 'kernel=kernel_2712.img' '$OUT/config.txt'"
check "build-installer: [pi5] enables dtparam=pciex1" bash -c "sed -n '/^\[pi5\]/,/^\[all\]/p' '$OUT/config.txt' | grep -qx 'dtparam=pciex1'"
check "build-installer: Pi 4 initramfs has the v8 module, decompressed" bash -c "gzip -dc '$OUT/installer.cpio.gz' | cpio -t --quiet 2>/dev/null | grep -Eqx '(\\./)?lib/modules/vfat.ko'"
check "build-installer: Pi 5 initramfs has the 2712 module" bash -c "gzip -dc '$OUT/installer-2712.cpio.gz' | cpio -t --quiet 2>/dev/null | grep -Eqx '(\\./)?lib/modules/nvme.ko'"
check "build-installer: Pi 4 initramfs does not get the Pi 5 module" bash -c "! gzip -dc '$OUT/installer.cpio.gz' | cpio -t --quiet 2>/dev/null | grep -q 'nvme.ko'"
check "build-installer: initramfs contains the installer and its lib" bash -c "gzip -dc '$OUT/installer-2712.cpio.gz' | cpio -t --quiet 2>/dev/null | grep -Eqx '(\\./)?lib/installer-lib.sh'"

rm -rf "$BI/modules/6.12.1+rpt-rpi-2712" "${OUT:?}"/*
run_build build-no5
check "build-installer: without a 2712 kernel it still builds (Pi 4 only)" test $? -eq 0
check "build-installer: warns that the Pi 5 is not supported" grep -q 'NOT support the Raspberry Pi 5' "$WORK/build-no5.out"
check_not "build-installer: no [pi5] section without a Pi 5 kernel" grep -qx '\[pi5\]' "$OUT/config.txt"

printf '#!/usr/bin/env bash\necho "$2: ELF 64-bit LSB pie executable, dynamically linked"\n' >"$BI/bin/file"
run_build build-dyn
check "build-installer: refuses a busybox that is not static" grep -q 'not statically linked' "$WORK/build-dyn.out"
fi

# ============================================================================
echo "Ansible"
if ! command -v ansible-playbook >/dev/null 2>&1; then
    skip "ansible-playbook not installed"
else
    cd "$REPO_ROOT" || exit 1
    if ansible-playbook -i localhost, -c local tests/ansible-tests.yml \
        -e "test_work=$WORK/ansible" >"$WORK/ansible-tests.out" 2>&1; then
        ok "tests/ansible-tests.yml (filters, fact parsing, cloud-init rendering)"
    else
        fail "tests/ansible-tests.yml (see output below)"
        tail -n 40 "$WORK/ansible-tests.out"
    fi
    for pb in netboot-server.yml content.yml server.yml status.yml onboard.yml arm.yml reinstall.yml; do
        check "syntax check: $pb" ansible-playbook -i inventory/example.yml --syntax-check "$pb"
    done
    check "example inventory has the required groups" bash -c \
        'ansible-inventory -i inventory/example.yml --list | python3 -c "import json,sys; d=json.load(sys.stdin); assert len(d[\"netboot_server\"][\"hosts\"])==1; assert set(d[\"nodes\"][\"children\"])=={\"pi4_nodes\",\"pi5_nodes\"}"'
fi

echo "Linters"
cd "$REPO_ROOT" || exit 1
if command -v yamllint >/dev/null 2>&1; then
    check "yamllint" yamllint -s .
else
    skip "yamllint not installed"
fi
if command -v ansible-lint >/dev/null 2>&1; then
    if ansible-lint >"$WORK/ansible-lint.out" 2>&1; then ok "ansible-lint"; else fail "ansible-lint"; tail -n 30 "$WORK/ansible-lint.out"; fi
else
    skip "ansible-lint not installed"
fi
if command -v shellcheck >/dev/null 2>&1; then
    check "shellcheck (scripts)" shellcheck -x roles/netboot_installer/files/build-installer.sh roles/netboot_content/files/provision-hostname.sh tests/run-tests.sh
else
    skip "shellcheck not installed"
fi

echo
echo "Result: $PASS passed, $FAIL failed, $SKIP skipped"
[[ "$FAIL" -eq 0 ]]
