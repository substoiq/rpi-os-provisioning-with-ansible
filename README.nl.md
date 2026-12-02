[English](README.md) | **Nederlands**

# rpi-os-provisioning-with-ansible

Raspberry Pi OS Lite (64-bit) opnieuw installeren op draaiende Raspberry Pi's
**via het netwerk**, met Ansible vanaf je Mac. De SSD blijft in de Pi, je hoeft
de Pi niet aan te raken en je kiest geen hostnaam per Pi: elke Pi krijgt
hetzelfde image en haalt zijn hostnaam bij de DHCP-server.

- **Raspberry Pi 4** met een USB-SSD
- **Raspberry Pi 5** met één NVMe-SSD (officiële M.2 HAT+ of een bord dat geen
  HAT+ is, zoals Pineberry Pi)
- Eén, een paar of een hele groep Pi's per run, één voor één of tegelijk
- Veiligheid eerst: toegestane lijsten in plaats van verboden lijsten; bij
  twijfel weigert het

Deze repository is de Ansible-versie van **route B** (herinstallatie via het
netwerk) van het bash-project
[rpi-os-provisioning](https://github.com/substoiq/rpi-os-provisioning).
De installer die op de Pi draait en de HTTP-server op de netboot-server zijn
ongewijzigd overgenomen; de rest bestaat uit Ansible-rollen en -playbooks.
De eerste installatie van een Pi (een SSD flashen op de Mac, route A) blijft
in het bash-project.

Dit project installeert alleen het besturingssysteem. Kubernetes en andere
software regelen andere projecten (bijvoorbeeld
[rpi-k8s-deployment-with-ansible](https://github.com/substoiq/rpi-k8s-deployment-with-ansible)).

**Inhoud**
- [Overzicht](#overzicht)
- [Hoe het werkt](#hoe-het-werkt)
- [Veiligheid](#veiligheid)
- [Hardware en aansluitingen](#hardware-en-aansluitingen)
- [Vereisten](#vereisten)
- [Stap 1 – Inventory](#stap-1--inventory)
- [Stap 2 – Netboot-server inrichten](#stap-2--netboot-server-inrichten)
- [Stap 3 – Pi's onboarden (eenmalig per Pi)](#stap-3--pis-onboarden-eenmalig-per-pi)
- [Stap 4 – Pi's opnieuw installeren](#stap-4--pis-opnieuw-installeren)
- [Een Pi die niet meer opstart](#een-pi-die-niet-meer-opstart)
- [Status, services en onderhoud](#status-services-en-onderhoud)
- [Instellingen](#instellingen)
- [Problemen oplossen](#problemen-oplossen)
- [Opbouw van de repository](#opbouw-van-de-repository)
- [Tests](#tests)
- [Overstappen vanaf de bash-versie](#overstappen-vanaf-de-bash-versie)

---

## Overzicht

```
 Mac (Ansible) ──SSH──► Netboot-server (een Raspberry Pi 4)
       │                  dnsmasq (alleen TFTP) + netboot-http.py
       │                  image, cloud-init-bestanden, installer
       │
       └──────SSH──────► Nodes (Pi 4 + USB-SSD, Pi 5 + NVMe-SSD)

 pfSense (DHCP): MAC-adres → IP-adres → hostnaam, voor elke Pi
 Pi-hole (DNS):  hostnamen → IP-adressen
```

| Machine | Rol |
|---|---|
| **Mac** | Draait Ansible. Je SSH-key staat hier en is de enige key die nodig is. |
| **Netboot-server** | Een Raspberry Pi 4 met een vast IP-adres. Levert de installer (TFTP) en het image en de cloud-init-bestanden (HTTP). De services draaien alleen tijdens het installeren. |
| **Nodes** | De Pi's die opnieuw geïnstalleerd worden. |
| **DHCP-server** (pfSense, Kea DHCP) | Geeft per MAC-adres een IP-adres **en hostnaam** uit (statische mappings). Voor netwerkboot hoeft er in pfSense niets te veranderen. |

Playbooks:

| Playbook | Wat het doet | Raakt de Pi's |
|---|---|---|
| `netboot-server.yml` | Netboot-server inrichten of bijwerken: pakketten, services, image, cloud-init, installer | Nee |
| `content.yml` | Alleen het image en/of de cloud-init-bestanden vernieuwen | Nee |
| `onboard.yml` | EEPROM van draaiende Pi's instellen voor netwerkboot (eenmalig per Pi) | Ja (herstart als de EEPROM verandert) |
| `reinstall.yml` | Draaiende Pi's opnieuw installeren via het netwerk | Ja (**wist de SSD**) |
| `arm.yml` | Een Pi die niet meer opstart vrijgeven, zodat hij zichzelf installeert bij aanzetten | Nee |
| `server.yml` | De netboot-services starten, stoppen of tonen | Nee |
| `status.yml` | Services, open vrijgaven en het laatste resultaat per Pi tonen | Nee |

---

## Hoe het werkt

```
 Mac: ansible-playbook reinstall.yml -l rpi4-13
   ├─ controles (inventory, SSH, hostnaam, model, schijf, sudo, EEPROM, server)
   ├─ bevestiging (aantal Pi's typen, of -e confirm_count=N)
   ├─ netboot-services starten
   ├─ rpi4-13 vrijgeven op de netboot-server (eenmalig, vervalt)
   └─ op de Pi ───────────────────────► hostnaam en schijf opnieuw controleren,
                                        partitietabel van de SSD wissen, herstart
                                        EEPROM: SD → USB/NVMe (niet opstartbaar) → netwerk
 Netboot-server
   dnsmasq (TFTP) ◄──────────────────── laadt kernel + installer
                                        installer: DHCP van pfSense → hostnaam?
   netboot-http.py ◄─────────────────── vrijgave voor deze hostnaam? (eenmalig)
     image + cloud-init ──────────────► image naar de SSD schrijven, SHA-256
                                        controleren, cloud-init toevoegen,
                                        "done" melden, herstart → start van de SSD
 Mac
   ├─ wacht op "done" (statusbestand op de netboot-server)
   ├─ verwijdert de oude SSH-host-key uit ~/.ssh/known_hosts
   ├─ wacht op SSH en op cloud-init, controleert de hostnaam
   └─ stopt de netboot-services (als deze run ze gestart heeft)
```

**Eerste start na de installatie** (cloud-init + een kleine first-boot-service):

1. cloud-init maakt de gebruiker aan (`provision_user`, normaal je
   `ansible_user`), zet je publieke SSH-key(s) neer en stelt tijdzone, locale
   en toetsenbord in.
2. `provision-hostname.service` wacht op de DHCP-lease op `eth0` en leest de
   hostnaam die pfSense meestuurt (DHCP-optie 12).
3. Hostnaam ontvangen → die wordt blijvend ingesteld. Geen (geldige) hostnaam →
   de Pi is onbekend: er verschijnt een melding met zijn MAC-adres op het scherm
   en de Pi gaat uit.

Hoe de Pi de netboot-server vindt: de EEPROM van elke node bevat
`TFTP_IP=<netboot-server>` (ingesteld door `onboard.yml`). De velden voor
*Network Booting* in pfSense (*Next Server*, bestandsnamen) worden door de
bootloader van de Raspberry Pi genegeerd, dus pfSense hoeft niet te veranderen.

---

## Veiligheid

Een Pi wordt alleen geïnstalleerd als **alle drie** waar zijn:

1. zijn SSD is **niet opstartbaar** (een draaiende Pi start nooit via het netwerk);
2. pfSense kent de Pi en stuurt een **hostnaam** mee;
3. die hostnaam is **vrijgegeven** op de netboot-server (eenmalig, vervalt na
   `netboot_arm_ttl_minutes`).

`reinstall.yml` voegt deze controles toe voordat er iets verandert:

| Controle | Beschermt tegen |
|---|---|
| `--limit` is verplicht | Per ongeluk een run over de hele inventory |
| De node staat in `pi4_nodes` of `pi5_nodes` en is niet de netboot-server | De server die zijn eigen SSD wist; onbekende hosts |
| De Pi antwoordt met zijn inventory-naam als hostnaam | Verkeerde DNS-regel, verkeerde Pi |
| Het model past bij de inventory-groep | Een Pi 5 in de Pi 4-groep, of andersom |
| Pi 4 draait van een USB-schijf, Pi 5 van een NVMe-schijf; sudo zonder wachtwoord | Andere machines, systemen op een SD-kaart, onverwachte schijven |
| EEPROM ingesteld voor netwerkboot | Een Pi die na het wissen niet meer kan starten |
| Image en installer staan op de netboot-server | Een Pi wissen die daarna niet geïnstalleerd kan worden |
| Je bevestigt met het aantal Pi's | De verkeerde selectie starten |
| Op de Pi, vlak voor het wissen: hostnaam, model en schijf opnieuw | Vergissingen op het laatste moment |

De installer schrijft naar **één** schijf: op een Pi 4 de enige USB-schijf, op
een Pi 5 de enige NVMe-schijf. Een SD-kaart wordt nooit aangeraakt en een Pi 5
gebruikt nooit een USB-schijf. Meer dan één kandidaat → hij stopt.

Na een fout wordt geen nieuwe Pi meer gestart; installaties die al lopen,
maken hun werk af. De samenvatting toont het resultaat per Pi.

---

## Hardware en aansluitingen

| Onderdeel | Opmerkingen |
|---|---|
| **Netboot-server**: Raspberry Pi 4 met een USB-SSD | Raspberry Pi OS Lite 64-bit, bekabeld netwerk, vast IP-adres |
| **Node Pi 4**: Raspberry Pi 4 + USB 3-SSD | SSD op een **blauwe** USB 3-poort; geen SD-kaart |
| **Node Pi 5**: Raspberry Pi 5 + één NVMe-SSD op een PCIe-bord | Officiële M.2 HAT+ of een bord dat geen HAT+ is (bijvoorbeeld Pineberry Pi). Op een bord met twee M.2-sleuven gaat de **opstart-SSD in de eerste sleuf**; een AI-versneller (bijvoorbeeld Hailo) in de andere sleuf is prima. Geen SD-kaart |
| Officiële voedingen | Pi 4: 5,1 V 3 A; Pi 5: 5,1 V 5 A. Een SSD vraagt extra stroom |
| Netwerkkabel per Pi + switch | Netwerkboot werkt alleen **bekabeld** (`eth0`) |
| HDMI-scherm (optioneel) | De installer toont voortgang en fouten op het scherm |
| pfSense (of een andere DHCP-server) | Statische mapping per Pi: MAC → IP → hostnaam, hostnaam wordt meegestuurd |

Aansluiten per node: SSD (USB 3-poort of PCIe-lintkabel), netwerkkabel naar de
switch, daarna de voeding. De netboot-server moet in hetzelfde netwerk staan
(één plat netwerk zonder VLAN's).

---

## Vereisten

**Mac (Ansible-controller)**
- `ansible-core` 2.16 of nieuwer (`brew install ansible` of `pipx install ansible-core`).
  Er zijn geen extra collections nodig.
- Je SSH-key, waarmee je kunt inloggen op de netboot-server en de nodes, met
  sudo zonder wachtwoord op allemaal.

**Netboot-server**
- Raspberry Pi 4, Raspberry Pi OS Lite 64-bit (Trixie), bijvoorbeeld
  geïnstalleerd met route A van het bash-project.
- Vast IP-adres (statische mapping in pfSense) en internettoegang (om het
  image en pakketten te downloaden).
- Voor Pi 5-ondersteuning: de Pi 5-kernel `linux-image-rpi-2712` (standaard
  aanwezig op Raspberry Pi OS 64-bit).

**Nodes**
- Draaiend Raspberry Pi OS (geïnstalleerd met route A of met dit project),
  bereikbaar via SSH met je key, sudo zonder wachtwoord.
- Pi 5 op een bord dat **geen** HAT+ is en voor het eerst geïnstalleerd met
  route A: zet `dtparam=pciex1` in `config.txt` op de bootpartitie vóór de
  eerste start. Bij herinstallaties met dit project gebeurt dat automatisch.

**DHCP-server (pfSense)**
- Een statische mapping per Pi (MAC-adres → IP-adres → hostnaam) die de
  hostnaam naar de client stuurt. Controleren op een draaiende Pi:
  ```bash
  nmcli -f DHCP4 device show eth0 | grep -i host_name
  ```

---

## Stap 1 – Inventory

```bash
git clone git@github.com:substoiq/rpi-os-provisioning-with-ansible.git
cd rpi-os-provisioning-with-ansible
cp inventory/example.yml inventory/home.yml
```

Vul `inventory/home.yml` in. Alles in `inventory/` behalve het voorbeeld wordt
door git genegeerd, dus je gebruikersnaam, hostnamen, IP-adressen en
wachtwoord-hash blijven op je Mac.

- `ansible_user`: je gebruiker op alle Pi's (ook de gebruiker die op
  opnieuw geïnstalleerde Pi's wordt aangemaakt).
- `netboot_server_ip`: het vaste IP-adres van de netboot-server.
- `provision_ssh_public_key_files` / `provision_ssh_public_keys`: de publieke
  key(s) voor de geïnstalleerde Pi's.
- Groepen: `netboot_server` (precies één host), `pi4_nodes` en `pi5_nodes`
  onder `nodes`. **Elke node-naam moet de hostnaam zijn die pfSense aan die Pi geeft.**

Verbinding testen:
```bash
ansible -i inventory/home.yml all -m ping
```

Er is (met opzet) geen standaard-inventory: geef altijd `-i inventory/<naam>.yml` op.

## Stap 2 – Netboot-server inrichten

```bash
ansible-playbook -i inventory/home.yml netboot-server.yml
```

Dit installeert `dnsmasq` (alleen TFTP: geen DNS, geen DHCP), `netboot-http.py`
en twee systemd-services (`rpi-netboot-tftp.service`, `rpi-netboot-http.service`,
**niet** gestart bij het opstarten), downloadt het nieuwste image van Raspberry
Pi OS Lite 64-bit (SHA-256 gecontroleerd), maakt de cloud-init-bestanden en
bouwt de netwerk-installer. Je kunt het altijd opnieuw draaien: alleen wat
veranderd is, wordt opnieuw gedaan.

## Stap 3 – Pi's onboarden (eenmalig per Pi)

```bash
ansible-playbook -i inventory/home.yml onboard.yml -l rpi4-13
ansible-playbook -i inventory/home.yml onboard.yml -l pi5_nodes
```

Stelt de EEPROM per model in en laat alle andere bootloader-instellingen staan:

| Sleutel | Pi 4 | Pi 5 |
|---|---|---|
| `BOOT_ORDER` | `0xf241` (SD → USB → netwerk) | `0xf261` (SD → NVMe → netwerk) |
| `PCIE_PROBE` | – | `1` (ook voor borden die geen HAT+ zijn) |
| `TFTP_IP` | `netboot_server_ip` | idem |
| `TFTP_PREFIX` / `TFTP_PREFIX_STR` | `1` / `rpi-installer/` | idem |

Een Pi herstart één keer als zijn EEPROM verandert; één Pi tegelijk. Een
normaal draaiende Pi blijft van zijn SSD starten: netwerkboot wordt alleen
gebruikt als de SSD niet opstartbaar is.

## Stap 4 – Pi's opnieuw installeren

```bash
# één Pi, met een vraag
ansible-playbook -i inventory/home.yml reinstall.yml -l rpi4-13

# één Pi, zonder vraag
ansible-playbook -i inventory/home.yml reinstall.yml -l rpi4-13 -e confirm_count=1

# een groep, vier tegelijk, zonder vraag
ansible-playbook -i inventory/home.yml reinstall.yml -l pi4_nodes -e reinstall_parallel=4 -e confirm_count=4
```

`confirm_count` moet het aantal geselecteerde Pi's zijn, anders gebeurt er
niets. Het schrijven en controleren van het image duurt per Pi enkele minuten.
Daarna heeft de Pi het nieuwe image, je SSH-key en zijn hostnaam; zijn oude
SSH-host-key is verwijderd uit `~/.ssh/known_hosts` op de Mac.

## Een Pi die niet meer opstart

Voor een Pi met een lege of kapotte SSD (bijvoorbeeld na een mislukte run):

```bash
ansible-playbook -i inventory/home.yml arm.yml -l rpi4-13 -e confirm_count=1
# zet de Pi uit en weer aan: hij start via het netwerk en installeert zichzelf
ansible-playbook -i inventory/home.yml status.yml
ansible-playbook -i inventory/home.yml server.yml -e action=stop
```

De Pi zelf wordt niet benaderd. Een vrijgave intrekken doe je met `-e disarm=true`.

---

## Status, services en onderhoud

```bash
ansible-playbook -i inventory/home.yml status.yml                 # services, vrijgaven, laatste resultaat per Pi
ansible-playbook -i inventory/home.yml server.yml -e action=start  # of stop / status
```

Zolang de services draaien, toont de netboot-server een statuspagina (alleen
lezen) op `http://<netboot_server_ip>:8090/` (services, image, installer,
vrijgaven, voortgang per Pi). De inhoud van de cloud-init-bestanden staat er
nooit op.

- **Nieuw image:** `ansible-playbook -i inventory/home.yml content.yml --tags image`
  (of draai `netboot-server.yml`). Oudere images worden uit de cache verwijderd.
- **Andere keys, gebruiker of regio-instellingen:** niets te doen;
  `reinstall.yml` maakt de cloud-init-bestanden bij elke run opnieuw.
  `content.yml --tags cloud-init` doet het los.
- **Kernel-update op de netboot-server:** herstart hem en draai daarna
  `netboot-server.yml`; de installer wordt automatisch opnieuw gebouwd omdat
  de kernelversie veranderd is. Een build forceren: `-e netboot_installer_force=true`.
- **Andere netboot-server:** geef hem in pfSense hetzelfde IP-adres, pas de
  groep `netboot_server` aan en draai `netboot-server.yml`. Met een nieuw
  IP-adres: pas `netboot_server_ip` aan en draai `onboard.yml` voor alle Pi's.

---

## Instellingen

Alle instellingen met standaardwaarde en uitleg staan in
`roles/netboot_defaults/defaults/main.yml`. Zet ze in je inventory onder
`all: vars:`. De belangrijkste:

| Variabele | Standaard | Betekenis |
|---|---|---|
| `netboot_server_ip` | – (verplicht) | Vast IP van de netboot-server; komt als `TFTP_IP` in de EEPROM |
| `provision_user` | `ansible_user` | Gebruiker op de geïnstalleerde Pi's |
| `provision_ssh_public_key_files` | `[~/.ssh/id_rsa.pub]` | Bestanden met publieke keys op de Mac |
| `provision_ssh_public_keys` | `[]` | Extra regels met publieke keys |
| `provision_sudo_nopasswd` | `true` | Sudo zonder wachtwoord (nodig voor Ansible) |
| `provision_password_hash` | `""` | Optioneel wachtwoord (`openssl passwd -6`); leeg = alleen SSH-key |
| `provision_timezone` / `_locale` / `_keyboard_layout` | `Europe/Amsterdam` / `en_US.UTF-8` / `us` | Regio-instellingen |
| `reinstall_parallel` | `1` | Aantal Pi's tegelijk |
| `netboot_arm_ttl_minutes` | `30` | Een vrijgave vervalt na deze tijd |
| `netboot_install_timeout_minutes` | `30` | Maximale tijd per Pi |
| `netboot_stop_services_after` | `true` | Services stoppen na een geslaagde run |
| `netboot_proxy_dhcp` | `false` | Terugval: proxy-DHCP-antwoord met "Raspberry Pi Boot" (zie problemen oplossen) |
| `netboot_root` | `/srv/rpi-netboot` | TFTP-boom, HTTP-inhoud, cache en status op de server |
| `netboot_http_port` | `8090` | Poort van de HTTP-server en statuspagina |

---

## Problemen oplossen

| Symptoom | Oorzaak / oplossing |
|---|---|
| *Choose the Pis with --limit* | `reinstall.yml`, `onboard.yml` en `arm.yml` hebben `-l` nodig |
| *answers as '…'* | De inventory-naam is niet de hostnaam van die Pi; pas de inventory of de statische mapping aan |
| *is a 'Raspberry Pi 5 …', but it is in the group pi4_nodes* | Zet de host in de juiste groep |
| *EEPROM not configured for network boot* | Draai eerst `onboard.yml -l <host>` |
| *Missing on the netboot server* | Draai eerst `netboot-server.yml` |
| *did not start network boot* | De Pi bereikt TFTP niet. Controleer de kabel en het bootloader-scherm via HDMI. Wacht de Pi op een "Raspberry Pi Boot"-antwoord, zet dan `netboot_proxy_dhcp: true` en draai `netboot-server.yml` opnieuw. pfSense blijft de DHCP-server. Daarna `arm.yml` en de Pi uit- en aanzetten |
| Scherm: *UNKNOWN RASPBERRY PI* | Geen statische mapping met hostnaam in pfSense voor dit MAC-adres |
| Scherm: *NOT RELEASED* | Vrijgave ontbreekt of is verlopen: `arm.yml -l <host>` en de Pi uit- en aanzetten |
| Scherm: *Verification failed* | Probleem met SSD of adapter; probeer opnieuw |
| Scherm (Pi 5): *No NVMe disk found* | Controleer de PCIe-lintkabel en het bord; bij twee M.2-sleuven moet de SSD in de eerste sleuf |
| Scherm (Pi 5): *More than one NVMe disk found* | Er wordt maar één NVMe-SSD per Pi 5 ondersteund |
| Build-uitvoer: *will NOT support the Raspberry Pi 5* | `sudo apt install linux-image-rpi-2712` op de netboot-server, herstarten, `netboot-server.yml` draaien |
| Pi 5 start niet van NVMe achter een PCIe-switch | Bootloader bijwerken: `sudo apt full-upgrade` op de Pi, daarna `onboard.yml` opnieuw |
| SSH-waarschuwing over een gewijzigde host-key | `reinstall.yml` verwijdert de oude key zelf; na `arm.yml`: `ssh-keygen -R <host>` |

Handige commando's op een geïnstalleerde Pi:
```bash
cloud-init status --long
journalctl -u provision-hostname
cat /var/lib/rpi-os-provisioning/hostname-set
```

---

## Opbouw van de repository

```
ansible.cfg                       geen standaard-inventory; SSH accept-new voor nieuwe host-keys
inventory/example.yml             voorbeeld-inventory (kopieer hem; je eigen kopieën blijven buiten git)
netboot-server.yml                netboot-server inrichten / bijwerken
content.yml                       image en/of cloud-init vernieuwen (--tags image|cloud-init)
onboard.yml                       EEPROM voor netwerkboot, eenmalig per Pi
reinstall.yml                     Pi's opnieuw installeren via het netwerk
arm.yml                           een Pi die niet meer start vrijgeven (of de vrijgave intrekken)
server.yml                        netboot-services starten / stoppen / status
status.yml                        services, vrijgaven, laatste resultaat per Pi
filter_plugins/                   SSH-keys samenvoegen, EEPROM-configuratie
roles/
  netboot_defaults/               alle instellingen (defaults), validatie, --limit-controle, bevestiging
  netboot_server/                 pakketten, mappen, dnsmasq, systemd-units, netboot-http.py
  netboot_content/                image + image.meta, cloud-init-sjablonen, provision-hostname
  netboot_installer/              build-installer.sh + de installer (busybox, draait op de node)
  node_checks/                    veiligheidscontroles op een node, EEPROM-controle
  onboard/                        EEPROM-configuratie + herstart
  reinstall/                      vrijgeven, wissen, wachten, controleren (per Pi)
tests/
  run-tests.sh                    offline tests (geen Raspberry Pi nodig)
  ansible-tests.yml               Ansible-deel van de tests
```

Op de netboot-server:

```
/srv/rpi-netboot/tftp/rpi-installer/   kernel, initramfs, firmware, config.txt (TFTP)
/srv/rpi-netboot/http/image/           current.img.xz + image.meta
/srv/rpi-netboot/http/cloud-init/      user-data, meta-data, network-config
/srv/rpi-netboot/cache/                gedownload image
/srv/rpi-netboot/state/                armed/, claimed/, status/ per Pi
/usr/local/lib/rpi-netboot/            netboot-http.py, build-installer.sh, installer/
/etc/rpi-netboot/dnsmasq.conf
```

---

## Tests

```bash
./tests/run-tests.sh
```

Offline, geen Raspberry Pi nodig (Linux of macOS met bash, python3 en
ansible-core; `busybox`, `cpio`, `yamllint`, `ansible-lint` en `shellcheck`
worden gebruikt als ze geïnstalleerd zijn). Test de HTTP-server (eenmalige
vrijgave, verlopen, path traversal, invoercontrole, statuspagina), de
schijfkeuze van de installer, het bouwen van de installer met een nagebootste
server, de Ansible-filters, het maken van de cloud-init-bestanden en een
syntaxcontrole van elk playbook.

---

## Overstappen vanaf de bash-versie

- De paden op de netboot-server en de namen van de systemd-services zijn
  gelijk, dus `netboot-server.yml` neemt een server over die met de
  bash-scripts is ingericht. De bash-repository op de server mag blijven
  staan; die wordt niet gebruikt.
- De EEPROM-instellingen zijn gelijk: Pi's die met `onboard.sh` zijn
  onboard, zijn klaar (`onboard.yml` meldt "already configured").
- De netboot-key (`~/.ssh/rpi-netboot_ed25519`) wordt niet meer gebruikt:
  Ansible logt vanaf de Mac in met je eigen key. Pi's die met dit project
  geïnstalleerd zijn, krijgen alleen de keys uit je inventory. Op oudere Pi's
  mag de netboot-key in `~/.ssh/authorized_keys` blijven staan of met de hand
  verwijderd worden.
- `config/settings.env` en `config/lists/*.txt` zijn vervangen door de inventory.

## Licentie

MIT, zie [LICENSE](LICENSE).
