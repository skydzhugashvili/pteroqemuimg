# Proxmox VE on Pterodactyl — QEMU/KVM egg

Run Proxmox VE (or any x86_64 ISO) inside a real QEMU/KVM virtual machine, managed as a normal Pterodactyl server.

**What it does**

- **Real VM:** QEMU with KVM acceleration (`-cpu host`), UEFI (OVMF) with saved NVRAM, optional Secure Boot.
- **Resources come from Pterodactyl:**
  - **CPU:** the server's CPU limit, where 100% = 1 vCPU (6400% → 64 vCPUs).
  - **RAM:** the memory limit minus a small overhead.
  - **Disk:** the *Disk Size (GB)* startup variable (1024 → 1 TB), thin-provisioned.
- **Proxmox web UI** (port 8006 in the VM) → the server's **primary allocation**.
- **Web VNC console** (Apache Guacamole, not noVNC) → an allocation you choose with *Web VNC Port*.
- **VNC is live before the VM powers on.** The VM starts paused and waits *Boot Delay* seconds, or until a viewer connects, so you see the boot from the very first frame.
- **No SSH forward.** Optional extra forwards and an optional raw VNC port for desktop clients are available.

```
Browser ──http──▶ [Web VNC Port] ─▶ Guacamole client ─▶ guacd ─▶ QEMU VNC (127.0.0.1 only)
Browser ──https─▶ [Primary port] ─▶ QEMU user-net forward ─▶ VM :8006 (Proxmox UI)
```

## Package contents

| Path | What it is |
|---|---|
| `egg-proxmox-ve-qemu.json` | The egg to import into the panel |
| `image/Dockerfile` | Container image: Ubuntu 24.04 + QEMU + OVMF + guacd 1.6.0 (compiled) + web client |
| `image/vm/start.sh` | VM runner: resource mapping, disk, UEFI, VNC, port forwards, console commands |
| `image/webvnc/` | Web VNC console (Node + guacamole-lite + guacamole-common-js) |
| `image/entrypoint.sh` | Standard Pterodactyl entrypoint |
| `.github/workflows/build-image.yml` | Optional: builds and pushes the image to your GHCR |

---

## 1. Prepare the node (once)

### 1.1 Check for KVM

Hardware virtualization must be enabled in the BIOS: Intel VT-x or AMD-V/SVM.

```bash
ls -l /dev/kvm                                  # must exist
egrep -c '(vmx|svm)' /proc/cpuinfo              # > 0
```

### 1.2 Turn on nested virtualization

Without nested virtualization, VMs you create *inside* Proxmox won't get KVM.

```bash
cat /sys/module/kvm_intel/parameters/nested 2>/dev/null || cat /sys/module/kvm_amd/parameters/nested
# Y or 1 = already on. If not:

# Intel
echo "options kvm_intel nested=1" | sudo tee /etc/modprobe.d/kvm-nested.conf
sudo modprobe -r kvm_intel && sudo modprobe kvm_intel
# AMD
echo "options kvm_amd nested=1" | sudo tee /etc/modprobe.d/kvm-nested.conf
sudo modprobe -r kvm_amd && sudo modprobe kvm_amd
```

Stop every running VM/container that uses KVM before reloading the module, or just reboot the node.

### 1.3 Let the container user open /dev/kvm

Pterodactyl containers run as an unprivileged user, so make the device world read/write:

```bash
echo 'KERNEL=="kvm", GROUP="kvm", MODE="0666"' | sudo tee /etc/udev/rules.d/99-kvm.rules
sudo udevadm control --reload-rules && sudo udevadm trigger --name-match=kvm
ls -l /dev/kvm      # crw-rw-rw-
```

### 1.4 Allow the /dev/kvm mount in Wings

Edit `/etc/pterodactyl/config.yml` and add `/dev/kvm` to `allowed_mounts`:

```yaml
allowed_mounts:
  - /dev/kvm
```

Then restart Wings:

```bash
sudo systemctl restart wings
```

### 1.5 About Wings and KVM

Stock Wings has no option to pass a device through. A bind mount of `/dev/kvm` shows up inside the container, but Docker's device cgroup still blocks opening it. Your **LumenVM-modified Wings** exists to allow that, so keep it installed.

This egg doesn't depend on LumenVM in any other way. It only needs `/dev/kvm` to exist and be openable inside the container, and it tells you on startup which of those is missing.

I can't see LumenVM's closed source. If its Wings only grants KVM access under some condition of its own (a specific egg, image or variable), you'll see the *"exists but can't be opened"* error described in §7. In that case, check LumenVM's notes for how it decides which servers get the device.

---

## 2. Build the container image

Pick one option.

### Option A — GitHub (recommended)

1. Put this folder in a GitHub repo and push to `main`. The workflow builds `ghcr.io/<your-user>/pterodactyl-pve-qemu:latest`.
2. Make the package public: GitHub → your profile → Packages → `pterodactyl-pve-qemu` → Package settings → Change visibility. If you keep it private, add GHCR credentials to Wings under `docker.registries` in `config.yml`.

### Option B — Build on the node

```bash
cd image
docker build -t ghcr.io/<your-user>/pterodactyl-pve-qemu:latest .
```

If Wings can't pull the image but finds it locally, it uses the local copy (it logs a pull warning). Rebuild on every node that will run the egg.

The first build compiles guacamole-server and takes about 3–6 minutes.

---

## 3. Import and configure the egg

1. Open `egg-proxmox-ve-qemu.json` and replace `ghcr.io/CHANGE-ME/...` with your image name. You can also edit the image later under the egg's *Configuration* tab.
2. **Admin → Nests → Import Egg**, then pick a nest (or create one called "Virtual Machines").
3. **Admin → Mounts → Create Mount:**
   - Name: `kvm`
   - Source: `/dev/kvm`
   - Target: `/dev/kvm`
   - Read Only: **No**
   - User Mountable: **No**
4. Open the mount and link it to the **Proxmox VE (QEMU/KVM)** egg and your node(s).

---

## 4. Create a Proxmox server

### 4.1 Limits

| Setting | What to set |
|---|---|
| **CPU limit** | 100% per core: `6400` = 64 vCPUs. `0` (unlimited) = every host thread. If the limit asks for more cores than the host has, it's capped at the host's thread count. If you pin *Threads* (CPU pinning), the cap is the pinned set. |
| **Memory** | Guest RAM = this − *RAM Overhead* (default 384 MB). Proxmox needs ≥ 2 GB; 8 GB+ is sensible. Wings also adds its own small memory headroom on top. |
| **Swap** | `0` is fine. |
| **Disk** | **Larger than *Disk Size (GB)* + ~5 GB** (ISO + firmware + headroom). If the VM ever outgrows the panel limit, Wings kills the server. That's an unclean power-cut, so keep a margin. |
| **Block IO** | Default (500) is fine. |

### 4.2 Allocations (ports)

| Allocation | Used for |
|---|---|
| **Primary** | Proxmox web UI → `https://<node-ip>:<primary>` |
| **Second** | Web VNC console → put this port in **Web VNC Port** |
| Optional third | Raw VNC for desktop VNC clients (**Raw VNC Port**) |
| Optional more | Anything in **Extra Port Forwards** |

Set *Allocation Limit* if users should be able to add their own ports.

### 4.3 Startup variables (fill in when creating)

- **Disk Size (GB)** — e.g. `1024` for a 1 TB virtual disk.
- **Web VNC Port** — the second allocation's port.
- **Web VNC Password** — at least 8 characters.

### 4.4 Attach the KVM mount

After creating the server: **Admin → Servers → (server) → Mounts → add `kvm`**.

Then click **Reinstall** once (or just start the server). The install script downloads the Proxmox VE 9.2-1 ISO (about 1.7 GB, SHA-256 checked) into `iso/`.

---

## 5. Install Proxmox

1. **Start** the server. The console shows a summary like this:

   ```
   [pve-vm]   vCPUs     : 64 (pterodactyl limit)
   [pve-vm]   RAM       : 65152 MB (limit 65536 MB - 384 MB overhead)
   [pve-vm]   Disk      : 1024 GB  (vm/disk.qcow2, cache=writeback)
   [pve-vm]   Firmware  : UEFI (OVMF)
   [pve-vm]   Accel     : KVM   nested virt on host: enabled
   [pve-vm]   Web VNC   : http://<node-ip>:<port>  (user: admin)
   [pve-vm] VNC is up, VM is paused at power-on.
   [pve-vm] Powering on in 5s - open the web VNC now to watch the boot.
   ```

   To be sure you catch the first frame, set **Wait For VNC Viewer = true**. The VM then stays at power-on until you open the console, or until you type `boot` in the panel console.

2. Open `http://<node-ip>:<Web VNC Port>` and log in with the Web VNC username and password. The OVMF logo appears, then the Proxmox installer.

3. Run the installer:
   - **Target disk:** the QEMU HARDDISK at your *Disk Size*. ext4/LVM or ZFS (single disk) are both fine.
   - **Network:** the VM sits behind QEMU's built-in NAT, so use exactly:
     - Management interface: the only NIC (virtio)
     - IP (CIDR): `10.0.2.15/24`
     - Gateway: `10.0.2.2`
     - DNS: `10.0.2.3`
   - Use a strong root password: the web UI is exposed on the primary port.

4. Click **Reboot** when it finishes. The disk boots first (the ISO is only boot option #2), so you don't need to remove the ISO.

5. Open **`https://<node-ip>:<primary port>`**, accept the self-signed certificate, and log in as `root` (realm *Linux PAM*). The Proxmox console (noVNC/xterm.js) for VMs inside Proxmox also works, because it runs over the same 8006 port.

**Free the space afterwards (optional):** set **Attach ISO = false** and delete the file in `iso/`. The ISO only downloads automatically once; delete `vm/.iso_downloaded` to allow it again.

**Custom ISO:** upload any `.iso` into `iso/` over SFTP and set **ISO File** to its name, or put a direct link in **ISO Download URL**. Clear **ISO SHA256** if you change the URL. You can also hot-swap from the console: `eject`, then `insert other.iso`.

---

## 6. Day-to-day

### Panel console commands

| Command | Effect |
|---|---|
| `shutdown` | ACPI shutdown (this is what the panel **Stop** button sends). If Proxmox hasn't stopped after *Shutdown Timeout* seconds (default 120), it's forced off. |
| `poweroff` | Immediate hard power off |
| `reset` | Hard reset |
| `pause` / `resume` | Freeze / unfreeze the VM |
| `status` | QEMU run state |
| `eject` / `insert <file.iso>` | Swap the virtual CD |
| `vncpass` | Show the internal VNC password for this boot |
| `boot` | Skip the wait when *Wait For VNC Viewer* is on |

If Proxmox shuts itself down, the server goes offline in the panel. Rebooting inside Proxmox keeps the server running.

### Growing the disk

1. Raise **Disk Size (GB)**. Raise the server's panel disk limit first.
2. Restart the server. The console prints `Growing disk from X GB to Y GB`.
3. In the Proxmox shell, expand the partition and storage.

   **ext4/LVM install (default):**

   ```bash
   apt install -y cloud-guest-utils
   growpart /dev/sda 3
   pvresize /dev/sda3
   lvextend -l +100%FREE pve/data      # thin pool used for VM disks
   ```

   **ZFS install:**

   ```bash
   apt install -y cloud-guest-utils
   growpart /dev/sda 3
   zpool online -e rpool /dev/sda3
   ```

Shrinking is refused on purpose: it would destroy data.

### Networking for VMs inside Proxmox

The Proxmox VM gets one NAT'd address (`10.0.2.15`). Nested VMs can't get public IPs. Give them a private NAT bridge instead by adding this to `/etc/network/interfaces` in Proxmox:

```
auto vmbr1
iface vmbr1 inet static
    address 10.10.10.1/24
    bridge-ports none
    bridge-stp off
    bridge-fd 0
    post-up   echo 1 > /proc/sys/net/ipv4/ip_forward
    post-up   iptables -t nat -A POSTROUTING -s 10.10.10.0/24 -o vmbr0 -j MASQUERADE
    post-down iptables -t nat -D POSTROUTING -s 10.10.10.0/24 -o vmbr0 -j MASQUERADE
```

Run `ifreload -a`, then attach VMs to `vmbr1` with addresses like `10.10.10.100/24` and gateway `10.10.10.1`.

**To expose a nested VM's port** (example: a game server on 25565):

1. Add an allocation `25565` to the Pterodactyl server.
2. Set **Extra Port Forwards** = `25565:25565` (add `/udp` for UDP), then restart.
3. In Proxmox, forward it on to the VM by adding these to the `vmbr1` block:

   ```
   post-up   iptables -t nat -A PREROUTING -i vmbr0 -p tcp --dport 25565 -j DNAT --to 10.10.10.100:25565
   post-down iptables -t nat -D PREROUTING -i vmbr0 -p tcp --dport 25565 -j DNAT --to 10.10.10.100:25565
   ```

`ping` to the internet doesn't work under QEMU user networking (no ICMP). That's normal; TCP and UDP work.

---

## 7. Troubleshooting

| Message / symptom | Fix |
|---|---|
| `/dev/kvm is not inside the container` | The `kvm` mount isn't attached to this server, or `/dev/kvm` isn't in Wings `allowed_mounts` (§1.4, §3, §4.4). |
| `/dev/kvm exists but can't be opened` | Host permissions (§1.3), or Wings isn't granting device access (§1.5). |
| `nested virt on host: DISABLED` | §1.2. Proxmox runs, but its own VMs will be slow. |
| `WEB_VNC_PORT must be a port number` / can't connect to the console | Add a second allocation and put *that* port in Web VNC Port. It must not be the primary port. |
| Console shows "Guest has not initialized the display (yet)" | The VM is still paused at power-on (boot delay / waiting for a viewer), or firmware is starting. |
| Server killed with "out of memory" | Raise **RAM Overhead (MB)** (admin) to 768–1024, or give the server more memory. |
| Server killed, "disk space exceeded" | Panel disk limit < *Disk Size* + ISO. Raise the panel limit (§4.1). |
| Proxmox UI doesn't load | Use **https://**, the *primary* port, and install with IP `10.0.2.15/24`, gateway `10.0.2.2`. |
| ISO download fails | Upload the ISO into `iso/` with SFTP instead. Partial downloads resume on the next start. |
| Raw VNC client asks for a password | Set **Raw VNC Password** (max 8 chars, VNC limit), or type `vncpass` in the console. |

## 8. Security notes

- The **web VNC console is plain HTTP with Basic auth**. It locks out an IP for 60 s after 10 failed logins. For use over the internet, put it behind a TLS reverse proxy (nginx/Caddy) or limit the port with a firewall. The web client works behind a reverse proxy; WebSockets must be enabled on `/tunnel`.
- QEMU's own VNC server listens on **127.0.0.1 only**, with a random password every boot. It's reachable only through the web console, or the raw VNC port if you enable it.
- The **Proxmox UI is on a public port**. Use a strong root password and consider enabling 2FA in Proxmox.

## 9. Variable reference

| Variable | Default | Who | Meaning |
|---|---|---|---|
| `DISK_SIZE_GB` | 64 | user | VM disk size in GB (1024 = 1 TB). Grows on restart, never shrinks |
| `WEB_VNC_PORT` | — | user | Allocation for the web VNC console |
| `WEB_VNC_USER` / `WEB_VNC_PASSWORD` | admin / — | user | Web console login |
| `WAIT_FOR_VNC_CLIENT` | false | user | Stay at power-on until a viewer connects |
| `BOOT_DELAY` | 5 | user | Seconds paused at power-on (VNC already live) |
| `RAW_VNC_PORT` / `VNC_PASSWORD` | — | user | Optional desktop VNC port + password (≤ 8 chars) |
| `PVE_GUEST_PORT` | 8006 | user | VM port the primary allocation forwards to |
| `EXTRA_PORT_FORWARDS` | — | user | `host:guest[/udp],…` |
| `ISO_URL` / `ISO_SHA256` | PVE 9.2-1 | user | Auto-download (once) |
| `ISO_FILE` | — | user | Which file in `iso/` to boot |
| `ATTACH_ISO` | auto | user | `false` = no CD, no download |
| `SECURE_BOOT` | false | user | UEFI Secure Boot (MS keys) |
| `RAM_OVERHEAD_MB` | 384 | admin | Memory kept back for QEMU/guacd |
| `CPU_CORES_OVERRIDE` | — | admin | Force a vCPU count |
| `DISK_CACHE` | writeback | admin (hidden) | QEMU disk cache mode |
| `SHUTDOWN_TIMEOUT` | 120 | admin | Seconds before Stop forces power off |
| `ALLOW_NO_KVM` | false | admin (hidden) | Allow slow software emulation |

### VM hardware

- q35 machine, `-cpu host`, 1 socket × N cores
- virtio-scsi disk (qcow2, discard/TRIM on)
- virtio-net with a fixed MAC (saved in `vm/mac`)
- standard VGA, USB tablet + keyboard, virtio-rng
- UEFI NVRAM saved in `vm/OVMF_VARS*.fd`
