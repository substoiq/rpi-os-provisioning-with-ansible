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
- [Rebuilding the netboot server](#rebuilding-the-netboot-server)
- [Settings](#settings)
- [Troubleshooting](#troubleshooting)
- [Repository layout](#repository-layout)
- [How the Ansible code fits together](#how-the-ansible-code-fits-together)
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
   ├─ stores the new host key under the hostname and ansible_host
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
4. Optional personal extras, only when you switch them on (see
   [Personal extras](#personal-extras)): `~/.bash_aliases` and the blinking
   power LED while you are logged in.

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
Pi has the new image, your SSH key and its hostname. In `~/.ssh/known_hosts`
on the Mac the old host key is replaced by the new one, under both the
hostname and `ansible_host`, so `ssh <host>` logs in without a question. The
new key is read from the Pi over the connection Ansible already trusts (no
`ssh-keyscan`).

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
- **Rebuild the netboot server:** see
  [Rebuilding the netboot server](#rebuilding-the-netboot-server).

---

## Rebuilding the netboot server

The netboot server can be reinstalled from scratch at any time. The Pis do
not depend on anything stored on it: the link between a Pi and the server is
in the Pi's EEPROM (`TFTP_IP`) and in the static DHCP mapping in pfSense. As
long as the server keeps the same IP address, the Pis do not need to be
onboarded again.

1. **Install the OS.** Put Raspberry Pi OS on the server's SSD with
   **route A** of the bash project (flash the SSD on the Mac). The netboot
   server cannot reinstall itself over the network.
2. **Forget the old host key.** The server has a new SSH host key, so remove
   the old one on the Mac (by hostname and by IP address):
   ```bash
   ssh-keygen -R <netboot-server-hostname>
   ssh-keygen -R <netboot_server_ip>
   ```
3. **Set up the server.**
   ```bash
   ansible-playbook -i inventory/home.yml netboot-server.yml
   ```
   The image is downloaded again and the installer is rebuilt; this takes a
   while.
4. **Check.** Run `status.yml`, then reinstall one test Pi with
   `reinstall.yml`.

Run `onboard.yml` again only when the server gets a new IP address (see
*Another netboot server* above) or for a new Pi. On a Pi that is already
onboarded it does no harm: it reports "already configured".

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
| `provision_bash_aliases` | `false` | Install `~/.bash_aliases` (see below) |
| `provision_led_heartbeat_on_login` | `false` | Blink the red power LED while logged in (see below) |
| `reinstall_parallel` | `1` | Pis at the same time |
| `netboot_arm_ttl_minutes` | `30` | A release expires after this time |
| `netboot_install_timeout_minutes` | `30` | Maximum time per Pi |
| `netboot_stop_services_after` | `true` | Stop the services after a successful run |
| `netboot_proxy_dhcp` | `false` | Fallback: proxy-DHCP answer with "Raspberry Pi Boot" (see troubleshooting) |
| `netboot_root` | `/srv/rpi-netboot` | TFTP tree, HTTP content, cache and state on the server |
| `netboot_http_port` | `8090` | Port of the HTTP server and status page |

### Personal extras

Two small conveniences for `provision_user`. They are **off** by default;
switch them on in your own inventory:

```yaml
all:
  vars:
    provision_bash_aliases: true
    provision_led_heartbeat_on_login: true
```

| Setting | What cloud-init does on the first boot |
|---|---|
| `provision_bash_aliases` | Writes `roles/netboot_content/files/bash_aliases` to `/home/<provision_user>/.bash_aliases`. Raspberry Pi OS reads that file from the standard `~/.bashrc`. |
| `provision_led_heartbeat_on_login` | Adds a line to `~/.bashrc` that makes the red power LED blink (`heartbeat`) when you log in, and a line to `~/.bash_logout` that switches it off when you log out. Installs and enables `pwr-led-off.service`, which switches the LED off at every boot. |

The aliases:

| Alias | Command | Meaning |
|---|---|---|
| `la` | `ls -ahlF` | Long list, including hidden files |
| `l` | `ls -lhF` | Long list without hidden files |
| `ld` | `ls -ldhF */` | Directories only |
| `cls` | `clear` | Clear the screen |

Notes:

- The LED lines use `sudo` and therefore need
  `provision_sudo_nopasswd: true`; otherwise every login would ask for a
  password. The settings check refuses the combination.
- The files are written with `defer: true`, in the last stage of cloud-init,
  after the user and its home directory exist.
- The content and the markers (`# BEGIN/END power LED (managed by Ansible)`)
  are the same as in `rpi-k8s-deployment-with-ansible` (`node_bash_aliases`,
  `node_led_heartbeat_on_login`). When you run that project afterwards with
  the same extras switched on, it finds them and changes nothing.
- A change only reaches a Pi when it is reinstalled. Refresh the cloud-init
  files first with `content.yml --tags cloud-init`.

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

Which variable sets each path and which role writes it: see
[How the Ansible code fits together](#paths-on-the-netboot-server).

---

## How the Ansible code fits together

This section explains how the inventory, the playbooks and the roles work
together, where the settings come from and which role writes which files on
the netboot server. You do not need it to use the project; it helps when you
want to understand, change or extend it.

### Three layers

```
inventory/home.yml     WHICH machines, and YOUR settings
        │
<playbook>.yml         WHAT to do, on which group, in which order
        │
roles/<role>/          HOW to do it: tasks, templates, files, default values
```

- **Inventory** – the machines in the fixed groups `netboot_server`,
  `pi4_nodes` and `pi5_nodes` (the last two together form `nodes`), plus the
  settings you change. This is the only personal layer; it stays out of git.
- **Playbooks** – the short `.yml` files in the root of the repository. A
  playbook chooses a host group and calls roles in a fixed order. Playbooks
  contain no paths and no commands.
- **Roles** – the actual work, in `roles/`. Ansible finds them through
  `roles_path = roles` in `ansible.cfg`.

Ansible itself only runs on the Mac. It logs in to the Pis over SSH and
leaves no playbooks, roles or inventory on them.

### From playbook to role

A playbook lists its roles; Ansible runs them from top to bottom, and every
role starts with its `tasks/main.yml`. This is `netboot-server.yml`:

```yaml
- name: Set up the netboot server
  hosts: netboot_server
  roles:
    - netboot_defaults    # settings + validation
    - netboot_server      # packages, directories, dnsmasq, services
    - netboot_content     # image, cloud-init files
    - netboot_installer   # build the network installer
```

When a playbook only needs one part of a role, it uses `include_role` with
`tasks_from`; that runs one task file of the role instead of `main.yml`.
`reinstall.yml`, for example, first runs `netboot_defaults/tasks/limit.yml`
(is `--limit` given?), `reinstall/tasks/server_check.yml`, the role
`node_checks` and `netboot_defaults/tasks/confirm.yml`, and only then the
role `reinstall` itself, per Pi.

| Playbook | Hosts | Roles, in order |
|---|---|---|
| `netboot-server.yml` | `netboot_server` | `netboot_defaults` → `netboot_server` → `netboot_content` → `netboot_installer` |
| `content.yml` | `netboot_server` | `netboot_defaults` → `netboot_content` (`image.yml` and/or `cloud_init.yml`, chosen with `--tags`) |
| `onboard.yml` | `nodes` | `netboot_defaults` (limit, confirm) → `node_checks` → `onboard` |
| `reinstall.yml` | `nodes` | `netboot_defaults` (limit) → `reinstall` (server check) → `node_checks` → `netboot_defaults` (confirm) → `reinstall` (start services) → `reinstall` (per Pi, `serial`) |
| `arm.yml` | `nodes` | `netboot_defaults` (limit, confirm) → `reinstall` (`arm.yml` or `disarm.yml`, start services) |
| `server.yml` | `netboot_server` | `netboot_defaults` → `netboot_server` (`services.yml`) |
| `status.yml` | `netboot_server` | `netboot_defaults` + its own tasks |

The playbooks for nodes also need the netboot server (starting the
services, releasing a Pi). Those tasks use `delegate_to`: they run on the
netboot server on behalf of the Pi. That way `--limit` can select only Pis
without shutting out the server.

### Inside a role

Every role uses the standard Ansible layout; each subfolder has a fixed
meaning:

| Folder | Contents | Example in this repository |
|---|---|---|
| `tasks/` | The steps. `main.yml` is the starting point; other files are called with `tasks_from` | `roles/reinstall/tasks/arm.yml` |
| `defaults/main.yml` | Default values of variables (lowest priority) | Only `netboot_defaults` has one |
| `templates/` | Jinja2 files (`.j2`): variables are filled in, then the result is written to the server | `rpi-netboot-http.service.j2`, `dnsmasq.conf.j2` |
| `files/` | Files that are copied unchanged | `netboot-http.py`, `build-installer.sh`, `installer/` |
| `handlers/` | Tasks that only run when another task reports a change (`notify`) | `netboot_server`: reload systemd, restart the running services |

Two things are easy to miss:

- `netboot_content` contains `provision-hostname.sh`,
  `provision-hostname.service.j2` and `bash_aliases`. They do **not** end up on the netboot
  server as such: they are embedded in the cloud-init `user-data` and are
  only written to disk on the installed Pi.
- `filter_plugins/` contains small Jinja filters written in Python:
  `eeprom_merge` and `eeprom_missing` (`eeprom.py`), `ssh_key_lines` and
  `plain_value` (`provision.py`). Logic that is awkward in YAML lives there,
  and it is tested by `tests/run-tests.sh`.

### Where the settings come from

All default values are in **one file**:
`roles/netboot_defaults/defaults/main.yml`, with an explanation per
variable. Every playbook loads the role `netboot_defaults` first, so these
variables are known in all other roles. Its `tasks/main.yml` also validates
the settings (for example: `netboot_server_ip` is an IPv4 address,
`netboot_root` is an absolute path) before anything is changed.

You never change that file to set something; you override a value. From low
to high priority:

1. `roles/netboot_defaults/defaults/main.yml` – the defaults
2. inventory, `all: vars:` – your settings for everything
3. inventory, variables of a group (for example under `pi5_nodes`)
4. inventory, variables of one host
5. `-e name=value` on the command line – for one run only

(Ansible knows more levels; these are the ones this project uses.)

### Paths on the netboot server

Three variables are the base; the other paths are derived from
`netboot_root` in the same defaults file:

```yaml
netboot_root:      /srv/rpi-netboot
netboot_lib_dir:   /usr/local/lib/rpi-netboot
netboot_etc_dir:   /etc/rpi-netboot

netboot_tftp_dir:  "{{ netboot_root }}/tftp"
netboot_http_dir:  "{{ netboot_root }}/http"
netboot_cache_dir: "{{ netboot_root }}/cache"
netboot_state_dir: "{{ netboot_root }}/state"
```

| Variable | Default | Contents | Written by |
|---|---|---|---|
| `netboot_tftp_dir` | `/srv/rpi-netboot/tftp` | TFTP root; in `rpi-installer/` (`netboot_tftp_subdir`): kernel, initramfs, firmware, `config.txt`, `.build-stamp` | `netboot_installer` |
| `netboot_http_dir` | `/srv/rpi-netboot/http` | `image/current.img.xz` + `image.meta`; `cloud-init/` with `user-data`, `meta-data`, `network-config` | `netboot_content` |
| `netboot_cache_dir` | `/srv/rpi-netboot/cache` | Downloaded images; older ones are removed | `netboot_content` |
| `netboot_state_dir` | `/srv/rpi-netboot/state` | `armed/`, `claimed/`, `status/`: one file per Pi | `reinstall` (releases), `netboot-http.py` (progress) |
| `netboot_lib_dir` | `/usr/local/lib/rpi-netboot` | `netboot-http.py`, `build-installer.sh`, `installer/` (sources) | `netboot_server`, `netboot_installer` |
| `netboot_etc_dir` | `/etc/rpi-netboot` | `dnsmasq.conf` (TFTP only) | `netboot_server` |
| – (fixed) | `/etc/systemd/system` | `rpi-netboot-tftp.service`, `rpi-netboot-http.service` (names in `netboot_units`) | `netboot_server` |

The role `netboot_server` creates all directories. The systemd units are
the only fixed path, because systemd expects them there.

The paths reach the running services through the templates. The HTTP
service gets them on its command line:

```ini
ExecStart=/usr/bin/python3 {{ netboot_lib_dir }}/netboot-http.py --http-root {{ netboot_http_dir }} --state {{ netboot_state_dir }} --tftp-root {{ netboot_tftp_dir }} --port {{ netboot_http_port }}
```

and `dnsmasq.conf.j2` contains `tftp-root={{ netboot_tftp_dir }}`. When a
template changes, the handler reloads systemd and restarts only the services
that are running.

**Another location?** Set the variable in your inventory, for example
`netboot_root: /data/rpi-netboot`, and run `netboot-server.yml`. Roles,
templates and services all follow. Files in the old location are not moved
or removed: the image is downloaded again, and you clean up the old
directory yourself.

The default paths are the same as in the bash version on purpose, so
Ansible could take over an existing netboot server without moving anything.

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
  the bash scripts. The bash repository on the server is not used and can be
  [removed](#removing-the-bash-version-from-the-netboot-server).
- The EEPROM settings are the same: Pis that were onboarded with `onboard.sh`
  are ready (`onboard.yml` reports "already configured").
- The netboot server key (`~/.ssh/rpi-netboot_ed25519`) is no longer used:
  Ansible logs in from the Mac with your own key. Pis installed by this project
  only get the keys from your inventory. On older Pis the netboot key can stay
  in `~/.ssh/authorized_keys` or be removed by hand.
- `config/settings.env` and `config/lists/*.txt` are replaced by the inventory.

### Removing the bash version from the netboot server

Once `netboot-server.yml` has taken over the server, the clone of the bash
repository on the server is no longer needed. Ansible itself is not
installed on the server: it runs on the Mac and only puts what the server
needs in fixed places, none of which refer to the clone:

| Path on the netboot server | Contents |
|---|---|
| `/etc/systemd/system/rpi-netboot-*.service` | the two services |
| `/etc/rpi-netboot/dnsmasq.conf` | TFTP configuration |
| `/usr/local/lib/rpi-netboot/` | `netboot-http.py`, `build-installer.sh`, installer sources |
| `/srv/rpi-netboot/` | image and cache, cloud-init files, built installer (TFTP), state |

Removing the clone does not affect the Ansible installation.

1. **Check** on the netboot server that nothing refers to the clone (change
   the path if your clone is somewhere else). No output means nothing does:
   ```bash
   REPO=~/rpi-os-provisioning
   grep -rn "$REPO" /etc/systemd/system /etc/rpi-netboot \
     /usr/local/lib/rpi-netboot /srv/rpi-netboot 2>/dev/null
   ```
2. **Move it aside** first instead of deleting it:
   ```bash
   mv "$REPO" "$REPO.old"
   ```
3. **Test** from the Mac: run `status.yml` and reinstall one test Pi.
4. **Remove** the old clone and the netboot server key when everything works:
   ```bash
   rm -rf ~/rpi-os-provisioning.old
   rm -f ~/.ssh/rpi-netboot_ed25519 ~/.ssh/rpi-netboot_ed25519.pub
   ```

Want a server without any leftovers at all? Then
[rebuild the netboot server](#rebuilding-the-netboot-server) from scratch.

## License

MIT, see [LICENSE](LICENSE).
