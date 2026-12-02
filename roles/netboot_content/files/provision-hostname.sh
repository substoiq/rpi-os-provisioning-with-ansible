#!/usr/bin/env bash
# First-boot hostname provisioning for Raspberry Pi OS.
#
# Runs on the Pi (installed by cloud-init). It waits for the DHCP lease on the
# wired interface, reads the hostname that the DHCP server sends along
# (DHCP option 12) and sets it permanently.
#
# - Hostname received  -> set hostname, mark as done, disable this service.
# - No hostname        -> unknown Pi: show a message and power off.
#                         The service stays enabled, so the check runs again
#                         on the next boot.
#
# All external commands can be overridden through environment variables so the
# script can be tested without a real Pi.

set -euo pipefail

NET_INTERFACE="${NET_INTERFACE:-eth0}"
HOSTNAME_WAIT_SECONDS="${HOSTNAME_WAIT_SECONDS:-120}"
POLL_INTERVAL_SECONDS="${POLL_INTERVAL_SECONDS:-5}"
STATE_DIR="${STATE_DIR:-/var/lib/rpi-os-provisioning}"
HOSTS_FILE="${HOSTS_FILE:-/etc/hosts}"
CONSOLE="${CONSOLE:-/dev/console}"

NMCLI="${NMCLI:-nmcli}"
HOSTNAMECTL="${HOSTNAMECTL:-hostnamectl}"
SYSTEMCTL="${SYSTEMCTL:-systemctl}"
LOGGER="${LOGGER:-logger}"

SERVICE_NAME="provision-hostname.service"
DONE_MARKER="$STATE_DIR/hostname-set"
LOG_TAG="provision-hostname"

log() {
    local msg="$*"
    "$LOGGER" -t "$LOG_TAG" -- "$msg" 2>/dev/null || true
    printf '%s: %s\n' "$LOG_TAG" "$msg"
}

console_message() {
    # Best effort: the console may not be writable in every environment.
    { printf '\n%s\n' "$*" >"$CONSOLE"; } 2>/dev/null || true
}

# Print the hostname from the current DHCP lease, or nothing.
read_dhcp_hostname() {
    "$NMCLI" -t -f DHCP4 device show "$NET_INTERFACE" 2>/dev/null \
        | sed -n 's/^DHCP4\.OPTION\[[0-9]*\]:host_name = //p' \
        | head -n 1 \
        | tr -d '[:space:]'
}

# RFC 1123 label, lowercase only.
is_valid_hostname() {
    [[ "$1" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]
}

update_hosts_file() {
    local name="$1"
    # Rewrite without 'sed -i' so the script also runs in tests on macOS.
    local tmp
    tmp="$(mktemp)"
    grep -vE '^127\.0\.1\.1[[:space:]]' "$HOSTS_FILE" >"$tmp" || true
    printf '127.0.1.1\t%s\n' "$name" >>"$tmp"
    cat "$tmp" >"$HOSTS_FILE"
    rm -f "$tmp"
}

main() {
    if [[ -f "$DONE_MARKER" ]]; then
        log "Hostname already provisioned ($(cat "$DONE_MARKER")); nothing to do."
        "$SYSTEMCTL" disable "$SERVICE_NAME" >/dev/null 2>&1 || true
        exit 0
    fi

    log "Waiting up to ${HOSTNAME_WAIT_SECONDS}s for a hostname from DHCP on $NET_INTERFACE."

    local name="" waited=0
    while (( waited < HOSTNAME_WAIT_SECONDS )); do
        name="$(read_dhcp_hostname || true)"
        if [[ -n "$name" ]]; then
            break
        fi
        sleep "$POLL_INTERVAL_SECONDS"
        waited=$(( waited + POLL_INTERVAL_SECONDS ))
    done

    # DHCP servers may send a fully qualified name; keep the first label.
    name="${name%%.*}"
    name="$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')"

    if [[ -z "$name" ]] || ! is_valid_hostname "$name"; then
        local mac
        mac="$(cat "/sys/class/net/$NET_INTERFACE/address" 2>/dev/null || echo unknown)"
        log "No valid hostname received from DHCP (got: '${name}'). MAC address: $mac."
        log "This Raspberry Pi is unknown to the DHCP server. Powering off."
        console_message "*** UNKNOWN RASPBERRY PI ***
No hostname received from the DHCP server for MAC address $mac.
Add a static DHCP mapping with a hostname for this MAC address,
then power the Pi on again. The system will now power off."
        sleep "${POWEROFF_DELAY_SECONDS:-10}"
        "$SYSTEMCTL" poweroff
        exit 1
    fi

    log "Received hostname '$name' from DHCP. Applying it."
    "$HOSTNAMECTL" set-hostname "$name"
    update_hosts_file "$name"

    mkdir -p "$STATE_DIR"
    printf '%s\n' "$name" >"$DONE_MARKER"
    "$SYSTEMCTL" disable "$SERVICE_NAME" >/dev/null 2>&1 || true

    log "Hostname set to '$name'. Provisioning finished."
    console_message "Hostname set to '$name' (received from DHCP)."
}

main "$@"
