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
- [Netboot-server opnieuw inrichten](#netboot-server-opnieuw-inrichten)
- [Instellingen](#instellingen)
- [Problemen oplossen](#problemen-oplossen)
- [Opbouw van de repository](#opbouw-van-de-repository)
- [Hoe de Ansible-code in elkaar steekt](#hoe-de-ansible-code-in-elkaar-steekt)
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
   ├─ zet de nieuwe host-key onder hostnaam en ansible_host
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
4. Optionele persoonlijke extra's, alleen als je ze aanzet (zie
   [Persoonlijke extra's](#persoonlijke-extras)): `~/.bash_aliases` en de
   knipperende power-LED zolang je bent ingelogd.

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
SSH-host-key is in `~/.ssh/known_hosts` op de Mac vervangen door de nieuwe,
onder zowel de hostnaam als `ansible_host`, zodat `ssh <host>` zonder vraag
inlogt. De nieuwe key wordt van de Pi gelezen via de verbinding die Ansible al
vertrouwt (geen `ssh-keyscan`).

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
- **Netboot-server opnieuw inrichten:** zie
  [Netboot-server opnieuw inrichten](#netboot-server-opnieuw-inrichten).

---

## Netboot-server opnieuw inrichten

De netboot-server kan altijd helemaal opnieuw worden geïnstalleerd. De Pi's
zijn niet afhankelijk van iets wat erop staat: de koppeling tussen een Pi en
de server zit in de EEPROM van de Pi (`TFTP_IP`) en in de statische
DHCP-mapping in pfSense. Zolang de server hetzelfde IP-adres houdt, hoeven de
Pi's niet opnieuw onboard te worden.

1. **OS installeren.** Zet Raspberry Pi OS op de SSD van de server met
   **route A** van het bash-project (de SSD flashen op de Mac). De
   netboot-server kan zichzelf niet via het netwerk opnieuw installeren.
2. **Oude host key vergeten.** De server heeft een nieuwe SSH-host key;
   verwijder de oude op de Mac (op hostnaam en op IP-adres):
   ```bash
   ssh-keygen -R <hostnaam-netboot-server>
   ssh-keygen -R <netboot_server_ip>
   ```
3. **Server inrichten.**
   ```bash
   ansible-playbook -i inventory/home.yml netboot-server.yml
   ```
   Het image wordt opnieuw gedownload en de installer opnieuw gebouwd; dat
   duurt even.
4. **Controleren.** Draai `status.yml` en installeer daarna één test-Pi
   opnieuw met `reinstall.yml`.

Draai `onboard.yml` alleen opnieuw als de server een nieuw IP-adres krijgt
(zie *Andere netboot-server* hierboven) of voor een nieuwe Pi. Op een Pi die
al onboard is, kan het geen kwaad: het meldt dan "already configured".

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
| `provision_bash_aliases` | `false` | `~/.bash_aliases` installeren (zie hieronder) |
| `provision_led_heartbeat_on_login` | `false` | Rode power-LED laten knipperen zolang je bent ingelogd (zie hieronder) |
| `reinstall_parallel` | `1` | Aantal Pi's tegelijk |
| `netboot_arm_ttl_minutes` | `30` | Een vrijgave vervalt na deze tijd |
| `netboot_install_timeout_minutes` | `30` | Maximale tijd per Pi |
| `netboot_stop_services_after` | `true` | Services stoppen na een geslaagde run |
| `netboot_proxy_dhcp` | `false` | Terugval: proxy-DHCP-antwoord met "Raspberry Pi Boot" (zie problemen oplossen) |
| `netboot_root` | `/srv/rpi-netboot` | TFTP-boom, HTTP-inhoud, cache en status op de server |
| `netboot_http_port` | `8090` | Poort van de HTTP-server en statuspagina |

### Persoonlijke extra's

Twee kleine gemakken voor `provision_user`. Ze staan standaard **uit**; zet
ze aan in je eigen inventory:

```yaml
all:
  vars:
    provision_bash_aliases: true
    provision_led_heartbeat_on_login: true
```

| Instelling | Wat cloud-init bij de eerste start doet |
|---|---|
| `provision_bash_aliases` | Schrijft `roles/netboot_content/files/bash_aliases` naar `/home/<provision_user>/.bash_aliases`. Raspberry Pi OS leest dat bestand vanuit de standaard `~/.bashrc`. |
| `provision_led_heartbeat_on_login` | Voegt aan `~/.bashrc` een regel toe die de rode power-LED laat knipperen (`heartbeat`) als je inlogt, en aan `~/.bash_logout` een regel die hem uitzet als je uitlogt. Installeert en activeert `pwr-led-off.service`, die de LED bij elke start uitzet. |

De aliases:

| Alias | Commando | Betekenis |
|---|---|---|
| `la` | `ls -ahlF` | Lange lijst, ook verborgen bestanden |
| `l` | `ls -lhF` | Lange lijst zonder verborgen bestanden |
| `ld` | `ls -ldhF */` | Alleen mappen |
| `cls` | `clear` | Scherm leegmaken |

Let op:

- De LED-regels gebruiken `sudo` en hebben daarom
  `provision_sudo_nopasswd: true` nodig; anders vraagt elke login om een
  wachtwoord. De controle van de instellingen weigert die combinatie.
- De bestanden worden geschreven met `defer: true`, in de laatste fase van
  cloud-init, als de gebruiker en zijn homemap al bestaan.
- De inhoud en de markeringen (`# BEGIN/END power LED (managed by Ansible)`)
  zijn gelijk aan die in `rpi-k8s-deployment-with-ansible`
  (`node_bash_aliases`, `node_led_heartbeat_on_login`). Draai je dat project
  daarna met dezelfde extra's aan, dan vindt het ze en verandert het niets.
- Een wijziging komt pas op een Pi als die opnieuw wordt geïnstalleerd.
  Ververs eerst de cloud-init-bestanden met `content.yml --tags cloud-init`.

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

Welke variabele elk pad bepaalt en welke rol het schrijft: zie
[Hoe de Ansible-code in elkaar steekt](#paden-op-de-netboot-server).

---

## Hoe de Ansible-code in elkaar steekt

Dit hoofdstuk legt uit hoe de inventory, de playbooks en de rollen
samenwerken, waar de instellingen vandaan komen en welke rol welke bestanden
op de netboot-server schrijft. Je hebt het niet nodig om het project te
gebruiken; het helpt als je het wilt begrijpen, aanpassen of uitbreiden.

### Drie lagen

```
inventory/home.yml     WELKE machines, en JOUW instellingen
        │
<playbook>.yml         WAT er gebeurt, op welke groep, in welke volgorde
        │
roles/<rol>/           HOE het gebeurt: taken, templates, bestanden, standaardwaarden
```

- **Inventory** – de machines in de vaste groepen `netboot_server`,
  `pi4_nodes` en `pi5_nodes` (de laatste twee vormen samen `nodes`), plus de
  instellingen die je aanpast. Dit is de enige persoonlijke laag; die blijft
  buiten git.
- **Playbooks** – de korte `.yml`-bestanden in de hoofdmap van de repository.
  Een playbook kiest een groep hosts en roept rollen aan in een vaste
  volgorde. Playbooks bevatten geen paden en geen commando's.
- **Rollen** – het eigenlijke werk, in `roles/`. Ansible vindt ze via
  `roles_path = roles` in `ansible.cfg`.

Ansible zelf draait alleen op de Mac. Het logt via SSH in op de Pi's en laat
daar geen playbooks, rollen of inventory achter.

### Van playbook naar rol

Een playbook noemt zijn rollen; Ansible voert ze van boven naar beneden uit,
en elke rol begint met zijn `tasks/main.yml`. Dit is `netboot-server.yml`:

```yaml
- name: Set up the netboot server
  hosts: netboot_server
  roles:
    - netboot_defaults    # instellingen + controle
    - netboot_server      # pakketten, mappen, dnsmasq, services
    - netboot_content     # image, cloud-init-bestanden
    - netboot_installer   # de netwerkinstaller bouwen
```

Heeft een playbook maar één deel van een rol nodig, dan gebruikt het
`include_role` met `tasks_from`; dan wordt één takenbestand van de rol
uitgevoerd in plaats van `main.yml`. `reinstall.yml` draait bijvoorbeeld
eerst `netboot_defaults/tasks/limit.yml` (is `--limit` opgegeven?),
`reinstall/tasks/server_check.yml`, de rol `node_checks` en
`netboot_defaults/tasks/confirm.yml`, en pas daarna de rol `reinstall` zelf,
per Pi.

| Playbook | Hosts | Rollen, in volgorde |
|---|---|---|
| `netboot-server.yml` | `netboot_server` | `netboot_defaults` → `netboot_server` → `netboot_content` → `netboot_installer` |
| `content.yml` | `netboot_server` | `netboot_defaults` → `netboot_content` (`image.yml` en/of `cloud_init.yml`, gekozen met `--tags`) |
| `onboard.yml` | `nodes` | `netboot_defaults` (limit, bevestiging) → `node_checks` → `onboard` |
| `reinstall.yml` | `nodes` | `netboot_defaults` (limit) → `reinstall` (servercontrole) → `node_checks` → `netboot_defaults` (bevestiging) → `reinstall` (services starten) → `reinstall` (per Pi, `serial`) |
| `arm.yml` | `nodes` | `netboot_defaults` (limit, bevestiging) → `reinstall` (`arm.yml` of `disarm.yml`, services starten) |
| `server.yml` | `netboot_server` | `netboot_defaults` → `netboot_server` (`services.yml`) |
| `status.yml` | `netboot_server` | `netboot_defaults` + eigen taken |

De playbooks voor nodes hebben ook de netboot-server nodig (services
starten, een Pi vrijgeven). Die taken gebruiken `delegate_to`: ze draaien
namens de Pi op de netboot-server. Zo kan `--limit` alleen Pi's kiezen zonder
de server buiten te sluiten.

### De opbouw van een rol

Elke rol volgt de standaardindeling van Ansible; elke submap heeft een vaste
betekenis:

| Map | Inhoud | Voorbeeld in deze repository |
|---|---|---|
| `tasks/` | De stappen. `main.yml` is het beginpunt; andere bestanden worden aangeroepen met `tasks_from` | `roles/reinstall/tasks/arm.yml` |
| `defaults/main.yml` | Standaardwaarden van variabelen (laagste voorrang) | Alleen `netboot_defaults` heeft er een |
| `templates/` | Jinja2-bestanden (`.j2`): variabelen worden ingevuld, daarna wordt het resultaat op de server gezet | `rpi-netboot-http.service.j2`, `dnsmasq.conf.j2` |
| `files/` | Bestanden die ongewijzigd gekopieerd worden | `netboot-http.py`, `build-installer.sh`, `installer/` |
| `handlers/` | Taken die alleen draaien als een andere taak een wijziging meldt (`notify`) | `netboot_server`: systemd herladen, draaiende services herstarten |

Twee dingen die makkelijk over het hoofd worden gezien:

- `netboot_content` bevat `provision-hostname.sh`,
  `provision-hostname.service.j2` en `bash_aliases`. Die komen **niet** als losse bestanden op
  de netboot-server: ze zitten ingepakt in de cloud-init-`user-data` en
  worden pas op de geïnstalleerde Pi naar schijf geschreven.
- `filter_plugins/` bevat kleine Jinja-filters in Python: `eeprom_merge` en
  `eeprom_missing` (`eeprom.py`), `ssh_key_lines` en `plain_value`
  (`provision.py`). Logica die lastig is in YAML staat daar, en
  `tests/run-tests.sh` test die.

### Waar de instellingen vandaan komen

Alle standaardwaarden staan in **één bestand**:
`roles/netboot_defaults/defaults/main.yml`, met uitleg per variabele. Elk
playbook laadt eerst de rol `netboot_defaults`, zodat deze variabelen in alle
andere rollen bekend zijn. Zijn `tasks/main.yml` controleert ook de
instellingen (bijvoorbeeld: `netboot_server_ip` is een IPv4-adres,
`netboot_root` is een absoluut pad) voordat er iets verandert.

Je past dat bestand nooit aan om iets in te stellen; je overschrijft een
waarde. Van lage naar hoge voorrang:

1. `roles/netboot_defaults/defaults/main.yml` – de standaardwaarden
2. inventory, `all: vars:` – jouw instellingen voor alles
3. inventory, variabelen van een groep (bijvoorbeeld onder `pi5_nodes`)
4. inventory, variabelen van één host
5. `-e naam=waarde` op de opdrachtregel – alleen voor die ene run

(Ansible kent meer niveaus; dit zijn de niveaus die dit project gebruikt.)

### Paden op de netboot-server

Drie variabelen vormen de basis; de andere paden worden in hetzelfde
defaults-bestand afgeleid van `netboot_root`:

```yaml
netboot_root:      /srv/rpi-netboot
netboot_lib_dir:   /usr/local/lib/rpi-netboot
netboot_etc_dir:   /etc/rpi-netboot

netboot_tftp_dir:  "{{ netboot_root }}/tftp"
netboot_http_dir:  "{{ netboot_root }}/http"
netboot_cache_dir: "{{ netboot_root }}/cache"
netboot_state_dir: "{{ netboot_root }}/state"
```

| Variabele | Standaard | Inhoud | Geschreven door |
|---|---|---|---|
| `netboot_tftp_dir` | `/srv/rpi-netboot/tftp` | TFTP-root; in `rpi-installer/` (`netboot_tftp_subdir`): kernel, initramfs, firmware, `config.txt`, `.build-stamp` | `netboot_installer` |
| `netboot_http_dir` | `/srv/rpi-netboot/http` | `image/current.img.xz` + `image.meta`; `cloud-init/` met `user-data`, `meta-data`, `network-config` | `netboot_content` |
| `netboot_cache_dir` | `/srv/rpi-netboot/cache` | Gedownloade images; oudere worden verwijderd | `netboot_content` |
| `netboot_state_dir` | `/srv/rpi-netboot/state` | `armed/`, `claimed/`, `status/`: één bestand per Pi | `reinstall` (vrijgaven), `netboot-http.py` (voortgang) |
| `netboot_lib_dir` | `/usr/local/lib/rpi-netboot` | `netboot-http.py`, `build-installer.sh`, `installer/` (broncode) | `netboot_server`, `netboot_installer` |
| `netboot_etc_dir` | `/etc/rpi-netboot` | `dnsmasq.conf` (alleen TFTP) | `netboot_server` |
| – (vast) | `/etc/systemd/system` | `rpi-netboot-tftp.service`, `rpi-netboot-http.service` (namen in `netboot_units`) | `netboot_server` |

De rol `netboot_server` maakt alle mappen aan. De systemd-units zijn het
enige vaste pad, omdat systemd ze daar verwacht.

De paden komen via de templates bij de draaiende services. De HTTP-service
krijgt ze op zijn opdrachtregel:

```ini
ExecStart=/usr/bin/python3 {{ netboot_lib_dir }}/netboot-http.py --http-root {{ netboot_http_dir }} --state {{ netboot_state_dir }} --tftp-root {{ netboot_tftp_dir }} --port {{ netboot_http_port }}
```

en `dnsmasq.conf.j2` bevat `tftp-root={{ netboot_tftp_dir }}`. Verandert een
template, dan herlaadt de handler systemd en herstart alleen de services die
draaien.

**Andere locatie?** Zet de variabele in je inventory, bijvoorbeeld
`netboot_root: /data/rpi-netboot`, en draai `netboot-server.yml`. Rollen,
templates en services volgen vanzelf. Bestanden op de oude plek worden niet
verplaatst of verwijderd: het image wordt opnieuw gedownload, en de oude map
ruim je zelf op.

De standaardpaden zijn bewust gelijk aan die van de bash-versie, zodat
Ansible een bestaande netboot-server kon overnemen zonder iets te verhuizen.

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
  bash-scripts is ingericht. De bash-repository op de server wordt niet
  gebruikt en kan [verwijderd](#de-bash-versie-van-de-netboot-server-verwijderen) worden.
- De EEPROM-instellingen zijn gelijk: Pi's die met `onboard.sh` zijn
  onboard, zijn klaar (`onboard.yml` meldt "already configured").
- De netboot-key (`~/.ssh/rpi-netboot_ed25519`) wordt niet meer gebruikt:
  Ansible logt vanaf de Mac in met je eigen key. Pi's die met dit project
  geïnstalleerd zijn, krijgen alleen de keys uit je inventory. Op oudere Pi's
  mag de netboot-key in `~/.ssh/authorized_keys` blijven staan of met de hand
  verwijderd worden.
- `config/settings.env` en `config/lists/*.txt` zijn vervangen door de inventory.

### De bash-versie van de netboot-server verwijderen

Zodra `netboot-server.yml` de server heeft overgenomen, is de clone van de
bash-repository op de server niet meer nodig. Ansible zelf staat niet op de
server: het draait op de Mac en zet alleen wat de server nodig heeft op vaste
plekken neer, en geen daarvan verwijst naar de clone:

| Pad op de netboot-server | Inhoud |
|---|---|
| `/etc/systemd/system/rpi-netboot-*.service` | de twee services |
| `/etc/rpi-netboot/dnsmasq.conf` | TFTP-configuratie |
| `/usr/local/lib/rpi-netboot/` | `netboot-http.py`, `build-installer.sh`, broncode van de installer |
| `/srv/rpi-netboot/` | image en cache, cloud-init-bestanden, gebouwde installer (TFTP), status |

Het verwijderen van de clone heeft geen invloed op de Ansible-installatie.

1. **Controleer** op de netboot-server dat niets naar de clone verwijst (pas
   het pad aan als je clone ergens anders staat). Geen uitvoer betekent dat
   niets ernaar verwijst:
   ```bash
   REPO=~/rpi-os-provisioning
   grep -rn "$REPO" /etc/systemd/system /etc/rpi-netboot \
     /usr/local/lib/rpi-netboot /srv/rpi-netboot 2>/dev/null
   ```
2. **Zet hem eerst opzij** in plaats van hem te verwijderen:
   ```bash
   mv "$REPO" "$REPO.old"
   ```
3. **Test** vanaf de Mac: draai `status.yml` en installeer één test-Pi opnieuw.
4. **Verwijder** de oude clone en de netboot-key als alles werkt:
   ```bash
   rm -rf ~/rpi-os-provisioning.old
   rm -f ~/.ssh/rpi-netboot_ed25519 ~/.ssh/rpi-netboot_ed25519.pub
   ```

Wil je een server zonder enige restanten? Richt de
[netboot-server dan opnieuw in](#netboot-server-opnieuw-inrichten).

## Licentie

MIT, zie [LICENSE](LICENSE).
