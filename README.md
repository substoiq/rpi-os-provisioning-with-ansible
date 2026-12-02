**English** | [Nederlands](README.nl.md)

# rpi-os-provisioning-with-ansible

Reinstall Raspberry Pi OS Lite (64-bit) on running Raspberry Pis **over the
network**, with Ansible from your Mac. The SSD stays in the Pi, you do not
touch the Pi, and no hostname is chosen per Pi: every Pi gets the same image
and takes its hostname from the DHCP server.

- **Raspberry Pi 4** with a USB SSD
- **Raspberry Pi 5** with one NVMe SSD (official M.2 HAT+ or a board that is
  not HAT+, such as Pineberry Pi)
- One, a few or a whole group of Pis per run, one at a time or in parallel
- Safety first: allow-lists instead of deny-lists; when in doubt, it refuses

This repository is the Ansible version of **route B** (network reinstall) of
the bash project [rpi-os-provisioning](https://github.com/substoiq/rpi-os-provisioning).
The installer that runs on the Pi and the HTTP server on the netboot server
are taken over unchanged; everything else is Ansible roles and playbooks.
The first installation of a Pi (flashing an SSD on the Mac, route A) stays in
the bash project.

This project only installs the operating system. Kubernetes and other
software are handled by other projects (for example
[rpi-k8s-deployment-with-ansible](https://github.com/substoiq/rpi-k8s-deployment-with-ansible)).

**Contents**
- [Overview](#overview)
- [How it works](#how-it-works)
- [Safety model](#safety-model)
- [Hardware and connections](#hardware-and-connections)
- [Requirements](#requirements)
- [Step 1 – Inventory](#step-1--inventory)
- [Step 2 – Set up the netboot server](#step-2--set-up-the-netboot-server)
- [Step 3 – Onboard the Pis (once per Pi)](#step-3--onboard-the-pis-once-per-pi)
- [Step 4 – Reinstall Pis](#step-4--reinstall-pis)
- [A Pi that does not boot anymore](#a-pi-that-does-not-boot-anymore)
- [Status, services and maintenance](#status-services-and-maintenance)
- [Settings](#settings)
- [Troubleshooting](#troubleshooting)
- [Repository layout](#repository-layout)
- [Tests](#tests)
- [Coming from the bash version](#coming-from-the-bash-version)

---

## Overview

```
 Mac (Ansible) ──SSH──► Netboot server (a Raspberry Pi 4)
       │                  dnsmasq (TFTP only) + netboot-http.py
       │                  image, cloud-init files, installer
       │
       └──────SSH──────► Nodes (Pi 4 + USB SSD, Pi 5 + NVMe SSD)

 pfSense (DHCP): MAC address → IP address → hostname, for every Pi
 Pi-hole (DNS):  host names → IP addresses
```

| Machine | Role |
|---|---|
| **Mac** | Runs Ansible. Your SSH key lives here and is the only key needed. |
| **Netboot server** | A Raspberry Pi 4 with a fixed IP address. Serves the installer (TFTP) and the image and cloud-init files (HTTP). Its services only run while you install. |
| **Nodes** | The Pis that are reinstalled. |
| **DHCP server** (pfSense, Kea DHCP) | Hands out IP address **and hostname** per MAC address (static mappings). Nothing in pfSense has to change for network boot. |

Playbooks:

| Playbook | What it does | Touches the Pis |
|---|---|---|
| `netboot-server.yml` | Set up or update the netboot server: packages, services, image, cloud-init, installer | No |
| `content.yml` | Refresh only the image and/or the cloud-init files | No |
| `onboard.yml` | Configure the EEPROM of running Pis for network boot (once per Pi) | Yes (reboot when the EEPROM changes) |
| `reinstall.yml` | Reinstall running Pis over the network | Yes (**erases the SSD**) |
| `arm.yml` | Release a Pi that no longer boots, so it installs itself when powered on | No |
| `server.yml` | Start, stop or show the netboot services | No |
| `status.yml` | Show services, open releases and the last result per Pi | No |

---

## How it works

```
 Mac: ansible-playbook reinstall.yml -l rpi4-13
   ├─ checks (inventory, SSH, hostname, model, disk, sudo, EEPROM, server)
   ├─ confirmation (type the number of Pis, or -e confirm_count=N)
   ├─ start the netboot services
   ├─ release rpi4-13 on the netboot server (one-shot, expires)
   └─ on the Pi ──────────────────────► check hostname and disk again,
                                        erase the SSD partition table, reboot
                                        EEPROM: SD → USB/NVMe (not bootable) → network
 Netboot server
   dnsmasq (TFTP) ◄──────────────────── loads kernel + installer
                                        installer: DHCP from pfSense → hostname?
   netboot-http.py ◄─────────────────── release for this hostname? (one-shot)
     image + cloud-init ──────────────► write the image to the SSD, verify
                                        SHA-256, add cloud-init, report "done",
                                        reboot → boots from the SSD
 Mac
   ├─ waits for "done" (status file on the netboot server)
   ├─ removes the old SSH host key from ~/.ssh/known_hosts
   ├─ waits for SSH and for cloud-init, checks the hostname
   └─ stops the netboot services (when this run started them)
```

**First boot after the installation** (cloud-init + a small first-boot service):

1. cloud-init creates the user (`provision_user`, normally your
   `ansible_user`), installs your public SSH key(s) and sets timezone, locale
   and keyboard.
2. `provision-hostname.service` waits for the DHCP lease on `eth0` and reads
   the hostname that pfSense sends along (DHCP option 12).
3. Hostname received → it is set permanently. No (valid) hostname → the Pi is
   unknown: a message with its MAC address appears on the screen and the Pi
   powers off.

How the Pi finds the netboot server: the EEPROM of every node contains
`TFTP_IP=<netboot server>` (set by `onboard.yml`). The *Network Booting*
fields in pfSense (*Next Server*, file names) are ignored by the Raspberry Pi
bootloader, so pfSense needs no change.

---

## Safety model

A Pi is only installed when **all three** are true:

1. its SSD is **not bootable** (a running Pi never network-boots);
2. pfSense knows the Pi and sends a **hostname**;
3. that hostname is **released** on the netboot server (one-shot, expires after
   `netboot_arm_ttl_minutes`).

`reinstall.yml` adds these checks before anything changes:

| Check | Protects against |
|---|---|
| `--limit` is required | A run over the whole inventory by accident |
| The node is in `pi4_nodes` or `pi5_nodes` and is not the netboot server | The server erasing its own SSD; unknown hosts |
| The Pi answers with its inventory name as hostname | Wrong DNS entry, wrong Pi |
| The model matches the inventory group | A Pi 5 in the Pi 4 group, or the other way round |
| Pi 4 runs from a USB disk, Pi 5 from an NVMe disk; passwordless sudo | Other machines, SD-card systems, unexpected disks |
| EEPROM configured for network boot | A Pi that cannot boot anymore after the erase |
| Image and installer present on the netboot server | Erasing a Pi that then cannot be installed |
| You confirm with the number of Pis | Starting the wrong selection |
| On the Pi, just before the erase: hostname, model and disk again | Last-moment mistakes |

The installer writes to **one** disk only: on a Pi 4 the single USB disk, on a
Pi 5 the single NVMe disk. It never touches an SD card, and a Pi 5 never uses
a USB disk. More than one candidate → it stops.

After an error no new Pi is started; installations that are already running
finish. The summary shows the result per Pi.

---

## Hardware and connections

| Part | Notes |
|---|---|
| **Netboot server**: Raspberry Pi 4 with a USB SSD | Raspberry Pi OS Lite 64-bit, wired network, fixed IP address |
| **Node Pi 4**: Raspberry Pi 4 + USB 3 SSD | SSD on a **blue** USB 3 port; no SD card |
| **Node Pi 5**: Raspberry Pi 5 + one NVMe SSD on a PCIe board | Official M.2 HAT+ or a board that is not HAT+ (for example Pineberry Pi). On a board with two M.2 slots the **boot SSD goes in the first slot**; an AI accelerator (for example Hailo) in the other slot is fine. No SD card |
| Official power supplies | Pi 4: 5.1 V 3 A; Pi 5: 5.1 V 5 A. An SSD draws extra power |
| Ethernet cable per Pi + switch | Network boot needs **wired** network (`eth0`) |
| HDMI screen (optional) | The installer shows its progress and errors on the screen |
| pfSense (or another DHCP server) | Static mapping per Pi: MAC → IP → hostname, hostname sent to the client |

Connections per node: SSD (USB 3 port or PCIe ribbon), ethernet cable to the
switch, then power. The netboot server must be in the same network (the setup
is a single flat network without VLANs).

---

## Requirements

**Mac (Ansible controller)**
- `ansible-core` 2.16 or newer (`brew install ansible` or `pipx install ansible-core`).
  No extra collections are needed.
- Your SSH key that can log in on the netboot server and the nodes, with
  passwordless sudo on all of them.

**Netboot server**
- Raspberry Pi 4, Raspberry Pi OS Lite 64-bit (Trixie), installed for example
  with route A of the bash project.
- Fixed IP address (static mapping in pfSense) and internet access (to download
  the image and packages).
- For Pi 5 support: the Pi 5 kernel `linux-image-rpi-2712` (installed by
  default on Raspberry Pi OS 64-bit).

**Nodes**
- Running Raspberry Pi OS (installed with route A or with this project),
  reachable via SSH with your key, passwordless sudo.
- Pi 5 on a board that is **not** HAT+ and installed for the first time with
  route A: add `dtparam=pciex1` to `config.txt` on the boot partition before
  the first boot. Reinstalls with this project do that automatically.

**DHCP server (pfSense)**
- A static mapping per Pi (MAC address → IP address → hostname) that sends
  the hostname to the client. Check on a running Pi:
  ```bash
  nmcli -f DHCP4 device show eth0 | grep -i host_name
  ```

---

## Step 1 – Inventory

```bash
git clone git@github.com:substoiq/rpi-os-provisioning-with-ansible.git
cd rpi-os-provisioning-with-ansible
cp inventory/example.yml inventory/home.yml
```

Fill in `inventory/home.yml`. Everything in `inventory/` except the example is
ignored by git, so your user name, host names, IP addresses and password hash
stay on your Mac.

- `ansible_user`: your user on all Pis (also the user created on reinstalled Pis).
- `netboot_server_ip`: the fixed IP address of the netboot server.
- `provision_ssh_public_key_files` / `provision_ssh_public_keys`: the public
  key(s) for the installed Pis.
- Groups: `netboot_server` (exactly one host), `pi4_nodes` and `pi5_nodes`
  under `nodes`. **Every node name must be the hostname pfSense gives to that Pi.**

Test the connection:
```bash
ansible -i inventory/home.yml all -m ping
```

There is no default inventory (on purpose): always pass `-i inventory/<name>.yml`.

## Step 2 – Set up the netboot server

```bash
ansible-playbook -i inventory/home.yml netboot-server.yml
```

This installs `dnsmasq` (TFTP only: no DNS, no DHCP), `netboot-http.py` and
two systemd services (`rpi-netboot-tftp.service`, `rpi-netboot-http.service`,
**not** started at boot), downloads the newest Raspberry Pi OS Lite 64-bit
image (SHA-256 verified), renders the cloud-init files and builds the network
installer. Run it again at any time: only what changed is done again.

## Step 3 – Onboard the Pis (once per Pi)

```bash
ansible-playbook -i inventory/home.yml onboard.yml -l rpi4-13
ansible-playbook -i inventory/home.yml onboard.yml -l pi5_nodes
```

Sets the EEPROM per model and keeps all other bootloader settings:

| Key | Pi 4 | Pi 5 |
|---|---|---|
| `BOOT_ORDER` | `0xf241` (SD → USB → network) | `0xf261` (SD → NVMe → network) |
| `PCIE_PROBE` | – | `1` (also for boards that are not HAT+) |
| `TFTP_IP` | `netboot_server_ip` | same |
| `TFTP_PREFIX` / `TFTP_PREFIX_STR` | `1` / `rpi-installer/` | same |

A Pi reboots once when its EEPROM changes; one Pi at a time. A normally
running Pi keeps booting from its SSD: network boot is only used when the SSD
is not bootable.

## Step 4 – Reinstall Pis

```bash
# one Pi, with a question
ansible-playbook -i inventory/home.yml reinstall.yml -l rpi4-13

# one Pi, without a question
ansible-playbook -i inventory/home.yml reinstall.yml -l rpi4-13 -e confirm_count=1

# a group, four at a time, without a question
ansible-playbook -i inventory/home.yml reinstall.yml -l pi4_nodes -e reinstall_parallel=4 -e confirm_count=4
```

`confirm_count` must be the number of selected Pis, otherwise nothing is done.
Writing and verifying the image takes several minutes per Pi. Afterwards the
Pi has the new image, your SSH key and its hostname; its old SSH host key is
removed from `~/.ssh/known_hosts` on the Mac.

## A Pi that does not boot anymore

For a Pi with an empty or broken SSD (for example after a failed run):

```bash
ansible-playbook -i inventory/home.yml arm.yml -l rpi4-13 -e confirm_count=1
# power the Pi off and on: it network-boots and installs itself
ansible-playbook -i inventory/home.yml status.yml
ansible-playbook -i inventory/home.yml server.yml -e action=stop
```

The Pi itself is not contacted. Withdraw a release with `-e disarm=true`.

---

## Status, services and maintenance

```bash
ansible-playbook -i inventory/home.yml status.yml                 # services, releases, last result per Pi
ansible-playbook -i inventory/home.yml server.yml -e action=start  # or stop / status
```

While the services run, the netboot server shows a read-only status page at
`http://<netboot_server_ip>:8090/` (services, image, installer, releases,
progress per Pi). It never shows the content of the cloud-init files.

- **New image:** `ansible-playbook -i inventory/home.yml content.yml --tags image`
  (or run `netboot-server.yml`). Older images are removed from the cache.
- **Changed keys, user or regional settings:** nothing to do; `reinstall.yml`
  renders the cloud-init files on every run. `content.yml --tags cloud-init`
  does it on its own.
- **Kernel update on the netboot server:** reboot it, then run
  `netboot-server.yml`; the installer is rebuilt automatically because the
  kernel version changed. Force a build with `-e netboot_installer_force=true`.
- **Another netboot server:** give it the same IP address in pfSense, change
  the `netboot_server` group and run `netboot-server.yml`. With a new IP
  address, change `netboot_server_ip` and run `onboard.yml` for all Pis.

---

## Settings

All settings with their defaults and explanation are in
`roles/netboot_defaults/defaults/main.yml`. Set them in your inventory under
`all: vars:`. The most important:

| Variable | Default | Meaning |
|---|---|---|
| `netboot_server_ip` | – (required) | Fixed IP of the netboot server; written into the EEPROM as `TFTP_IP` |
| `provision_user` | `ansible_user` | User created on the installed Pis |
| `provision_ssh_public_key_files` | `[~/.ssh/id_rsa.pub]` | Public key files on the Mac |
| `provision_ssh_public_keys` | `[]` | Extra public key lines |
| `provision_sudo_nopasswd` | `true` | Passwordless sudo (Ansible needs it) |
| `provision_password_hash` | `""` | Optional password (`openssl passwd -6`); empty = SSH key only |
| `provision_timezone` / `_locale` / `_keyboard_layout` | `Europe/Amsterdam` / `en_US.UTF-8` / `us` | Regional settings |
| `reinstall_parallel` | `1` | Pis at the same time |
| `netboot_arm_ttl_minutes` | `30` | A release expires after this time |
| `netboot_install_timeout_minutes` | `30` | Maximum time per Pi |
| `netboot_stop_services_after` | `true` | Stop the services after a successful run |
| `netboot_proxy_dhcp` | `false` | Fallback: proxy-DHCP answer with "Raspberry Pi Boot" (see troubleshooting) |
| `netboot_root` | `/srv/rpi-netboot` | TFTP tree, HTTP content, cache and state on the server |
| `netboot_http_port` | `8090` | Port of the HTTP server and status page |

---

## Troubleshooting

| Symptom | Cause / solution |
|---|---|
| *Choose the Pis with --limit* | `reinstall.yml`, `onboard.yml` and `arm.yml` need `-l` |
| *answers as '…'* | The inventory name is not the hostname of that Pi; fix the inventory or the static mapping |
| *is a 'Raspberry Pi 5 …', but it is in the group pi4_nodes* | Move the host to the right group |
| *EEPROM not configured for network boot* | Run `onboard.yml -l <host>` first |
| *Missing on the netboot server* | Run `netboot-server.yml` first |
| *did not start network boot* | The Pi does not reach TFTP. Check the cable and the bootloader screen on HDMI. If the Pi waits for a "Raspberry Pi Boot" answer, set `netboot_proxy_dhcp: true` and run `netboot-server.yml` again. pfSense stays the DHCP server. Then `arm.yml` and power-cycle the Pi |
| Screen: *UNKNOWN RASPBERRY PI* | No static mapping with hostname in pfSense for this MAC address |
| Screen: *NOT RELEASED* | Release missing or expired: `arm.yml -l <host>` and power-cycle |
| Screen: *Verification failed* | SSD or adapter problem; try again |
| Screen (Pi 5): *No NVMe disk found* | Check the PCIe ribbon cable and the board; with two M.2 slots the SSD must be in the first slot |
| Screen (Pi 5): *More than one NVMe disk found* | Only one NVMe SSD per Pi 5 is supported |
| Build output: *will NOT support the Raspberry Pi 5* | `sudo apt install linux-image-rpi-2712` on the netboot server, reboot, run `netboot-server.yml` |
| Pi 5 does not boot from NVMe behind a PCIe switch | Update the bootloader: `sudo apt full-upgrade` on the Pi, then run `onboard.yml` again |
| SSH warning about a changed host key | `reinstall.yml` removes the old key itself; after `arm.yml` run `ssh-keygen -R <host>` |

Useful commands on an installed Pi:
```bash
cloud-init status --long
journalctl -u provision-hostname
cat /var/lib/rpi-os-provisioning/hostname-set
```

---

## Repository layout

```
ansible.cfg                       no default inventory; SSH accept-new for new host keys
inventory/example.yml             example inventory (copy it; your own copies stay out of git)
netboot-server.yml                set up / update the netboot server
content.yml                       refresh image and/or cloud-init files (--tags image|cloud-init)
onboard.yml                       EEPROM for network boot, once per Pi
reinstall.yml                     reinstall Pis over the network
arm.yml                           release (or withdraw) a Pi that no longer boots
server.yml                        start / stop / status of the netboot services
status.yml                        services, releases, last result per Pi
filter_plugins/                   SSH key merging, EEPROM configuration
roles/
  netboot_defaults/               all settings (defaults), validation, --limit check, confirmation
  netboot_server/                 packages, directories, dnsmasq, systemd units, netboot-http.py
  netboot_content/                image + image.meta, cloud-init templates, provision-hostname
  netboot_installer/              build-installer.sh + the installer (busybox, runs on the node)
  node_checks/                    safety checks on a node, EEPROM check
  onboard/                        EEPROM configuration + reboot
  reinstall/                      release, erase, wait, verify (per Pi)
tests/
  run-tests.sh                    offline tests (no Raspberry Pi needed)
  ansible-tests.yml               Ansible part of the tests
```

On the netboot server:

```
/srv/rpi-netboot/tftp/rpi-installer/   kernel, initramfs, firmware, config.txt (TFTP)
/srv/rpi-netboot/http/image/           current.img.xz + image.meta
/srv/rpi-netboot/http/cloud-init/      user-data, meta-data, network-config
/srv/rpi-netboot/cache/                downloaded image
/srv/rpi-netboot/state/                armed/, claimed/, status/ per Pi
/usr/local/lib/rpi-netboot/            netboot-http.py, build-installer.sh, installer/
/etc/rpi-netboot/dnsmasq.conf
```

---

## Tests

```bash
./tests/run-tests.sh
```

Offline, no Raspberry Pi needed (Linux or macOS with bash, python3 and
ansible-core; `busybox`, `cpio`, `yamllint`, `ansible-lint` and `shellcheck`
are used when installed). Covers the HTTP server (one-shot release, expiry,
path traversal, input validation, status page), disk selection of the
installer, the installer build with a mocked server, the Ansible filters, the
cloud-init rendering and a syntax check of every playbook.

---

## Coming from the bash version

- The paths on the netboot server and the names of the systemd services are
  the same, so `netboot-server.yml` takes over a server that was set up with
  the bash scripts. The bash repository on the server can stay; it is not used.
- The EEPROM settings are the same: Pis that were onboarded with `onboard.sh`
  are ready (`onboard.yml` reports "already configured").
- The netboot server key (`~/.ssh/rpi-netboot_ed25519`) is no longer used:
  Ansible logs in from the Mac with your own key. Pis installed by this project
  only get the keys from your inventory. On older Pis the netboot key can stay
  in `~/.ssh/authorized_keys` or be removed by hand.
- `config/settings.env` and `config/lists/*.txt` are replaced by the inventory.

## License

MIT, see [LICENSE](LICENSE).
