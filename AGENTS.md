# AGENTS.md: Developer & Agent Guidelines

This repository defines a custom **bootc** (Bootable Container) OS image based on `quay.io/fedora/fedora-silverblue:41` designed for laptops with Intel + Nvidia Optimus hardware.

---

## 1. File & Directory Layout Rules

* **Path Mirroring**: Every configuration file intended for the target host operating system MUST mirror its destination path relative to the root directory.
  * Files for `/usr/lib/...` MUST be stored under `./usr/lib/...`
  * Files for `/etc/...` MUST be stored under `./etc/...`
* **Containerfile Copy Convention**: The [`Containerfile`](file:///var/home/dvdm/fedora-bootc-laptop/Containerfile) relies on top-level directory copies:
  ```dockerfile
  COPY usr/ /usr/
  COPY etc/ /etc/
  ```

---

## 2. `bootc` Architectural Best Practices

* **Immutable `/usr` Placement**: Prefer placing default system configurations in `/usr/lib/` or `/usr/share/` rather than `/etc/` to avoid 3-way merge conflicts across OS updates.
* **Single-Layer DNF Cleanup**: Combine `dnf install`, repository operations, and `dnf clean all` / cache removal within the same `RUN` layer to keep image size small.
* **Container Linting**: Always place `RUN bootc container lint` as the final build instruction inside `Containerfile`. Do not add redundant post-build container lints in outer wrapper scripts.

---

## 3. Build & Testing Workflows

* **Build Image**:
  `build.sh` must be run with `sudo` so that the resulting container image is saved directly into root's system container storage (`/var/lib/containers/storage`), making it available to `bootc`:
  ```bash
  sudo ./build.sh
  # or
  sudo podman build -t localhost/fedora-bootc-laptop:latest -f Containerfile .
  ```
* **Apply Host OS Image Updates**:
  * **Subsequent Local Rebuilds** (updating an already-tracked image):
    ```bash
    sudo bootc upgrade --apply
    ```
  * **First-Time Setup / Target Switch** (pointing to local container storage for the first time):
    ```bash
    sudo bootc switch --apply --transport containers-storage localhost/fedora-bootc-laptop:latest
    ```
    *Note: `bootc switch` only changes the tracked target pointer. If the target string is unchanged, it will report "Image specification is unchanged". Use `bootc upgrade --apply` to stage and reboot into updated builds.*
* **Verify Package Status**:
  ```bash
  podman run --rm -it localhost/fedora-bootc-laptop:latest rpm -q firefox starship ghostty enpass
  ```

---

## 4. System Customizations & Tweaks

> **Requirement**: All future system changes, tweaks, and additions MUST be documented in this section along with a short reason.

* **Nvidia Optimus Power Savings (0W dGPU Draw & Freeze Prevention)**:
  * Initramfs Exclusion: [`usr/lib/dracut/dracut.conf.d/omit-nvidia.conf`](file:///var/home/dvdm/fedora-bootc-laptop/usr/lib/dracut/dracut.conf.d/omit-nvidia.conf) — Prevents Nvidia/nouveau drivers from loading in early boot.
  * Bootloader Kernel Arguments & PCI Stub: [`usr/lib/bootc/kargs.d/10-nvidia-blacklist.toml`](file:///var/home/dvdm/fedora-bootc-laptop/usr/lib/bootc/kargs.d/10-nvidia-blacklist.toml) — Blacklists dGPU modules and binds `pci-stub` to Nvidia GPU/Audio IDs to block `snd_hda_intel` from probing dGPU audio on wake.
  * PCI Bus Removal: [`usr/lib/udev/rules.d/00-remove-nvidia.rules`](file:///var/home/dvdm/fedora-bootc-laptop/usr/lib/udev/rules.d/00-remove-nvidia.rules) — Enforces `driver_override=pci-stub` and removes Nvidia PCI devices on boot and post-suspend resume events (`add` and `change`).
  * Audio Interface Blacklist: [`usr/lib/modprobe.d/blacklist-nvidia-audio.conf`](file:///var/home/dvdm/fedora-bootc-laptop/usr/lib/modprobe.d/blacklist-nvidia-audio.conf) — Disables dGPU HDMI audio to prevent post-suspend probe loops and GNOME Shell freezes.
  * Ostree Auto-Update Control: [`etc/rpm-ostreed.conf`](file:///var/home/dvdm/fedora-bootc-laptop/etc/rpm-ostreed.conf) — Sets `AutomaticUpdatePolicy=none` to prevent `rpm-ostree`/`gnome-software` background transaction thrashing on wake.
* **Intel iGPU & Power Optimizations**:
  * Early KMS: [`usr/lib/dracut/dracut.conf.d/intel-kms.conf`](file:///var/home/dvdm/fedora-bootc-laptop/usr/lib/dracut/dracut.conf.d/intel-kms.conf) — Ensures smooth display transition during early boot.
  * Power & GuC Kernel Arguments: [`usr/lib/bootc/kargs.d/20-intel-power.toml`](file:///var/home/dvdm/fedora-bootc-laptop/usr/lib/bootc/kargs.d/20-intel-power.toml) — Enables framebuffer compression, GuC/HuC offload, and SATA link power management.
  * Modern VA-API Driver: [`usr/lib/environment.d/10-vaapi.conf`](file:///var/home/dvdm/fedora-bootc-laptop/usr/lib/environment.d/10-vaapi.conf) — Forces iHD driver for hardware video decoding on Intel Coffee Lake.
  * Hardware Video Decoding: `libva-intel-media-driver` & `libva-utils` — Provides iGPU VA-API acceleration to reduce CPU usage and power consumption.
  * Thermal Management: `thermald` — Monitors thermal zones and prevents CPU overheating/throttling.
* **Quiet & Graphical Booting**:
  * Splash & Quiet Arguments: [`usr/lib/bootc/kargs.d/30-quiet-boot.toml`](file:///var/home/dvdm/fedora-bootc-laptop/usr/lib/bootc/kargs.d/30-quiet-boot.toml) — Enables Plymouth graphical splash and suppresses verbose kernel boot logs.
* **Enpass `/opt` Workaround**:
  * Repository: [`etc/yum.repos.d/enpass.repo`](file:///var/home/dvdm/fedora-bootc-laptop/usr/share/yum.repos.d/enpass.repo) — Enables official Enpass RPM repo.
  * Build Relocation & Symlink: [`Containerfile`](file:///var/home/dvdm/fedora-bootc-laptop/Containerfile) & [`usr/lib/tmpfiles.d/var-opt.conf`](file:///var/home/dvdm/fedora-bootc-laptop/usr/lib/tmpfiles.d/var-opt.conf) — Relocates payload to immutable `/usr/lib/enpass` and symlinks it at boot so binaries persist across OS updates (details in [`docs/ENPASS.md`](file:///var/home/dvdm/fedora-bootc-laptop/docs/ENPASS.md)).
* **Packages**:
  * Firefox removed — Will be installed as flatpak to workaround missing Fedora codecs
  * Starship, Ghostty installed — Terminal
  * Firmware Updates: `fwupd` — Manages system BIOS and hardware firmware updates.
  * Starship Shell Init: [`etc/profile.d/starship.sh`](file:///var/home/dvdm/fedora-bootc-laptop/etc/profile.d/starship.sh) — Auto-starts Starship prompt in Bash sessions.
* **Volatile Journald Storage**:
  * Volatile Logging: [`usr/lib/systemd/journald.conf.d/00-volatile.conf`](file:///var/home/dvdm/fedora-bootc-laptop/usr/lib/systemd/journald.conf.d/00-volatile.conf) — Configures systemd-journald to use `Storage=volatile`, storing logs strictly in memory (`/run/log/journal`) to reduce disk writes and storage wear.
* **Encrypted DNS (AdGuard DNS-over-TLS)**:
  * Global DoT Resolver: [`usr/lib/systemd/resolved.conf.d/dns-over-tls.conf`](file:///var/home/dvdm/Projects/fedora-bootc-laptop/usr/lib/systemd/resolved.conf.d/dns-over-tls.conf) — Configures `systemd-resolved` to use AdGuard Personal DNS servers with strict `DNSOverTLS=yes` and SNI authentication.
  * Disable Per-Link DHCP/RA DNS: [`usr/lib/NetworkManager/conf.d/90-dns-none.conf`](file:///var/home/dvdm/Projects/fedora-bootc-laptop/usr/lib/NetworkManager/conf.d/90-dns-none.conf) — Sets `dns=none` and `systemd-resolved=false` so NetworkManager does not push raw DHCP/RA DNS IPs (without SNI) to `systemd-resolved`, preventing strict DoT handshake failures and `NXDOMAIN` lookup timeouts.
* **OS Installation, TPM2 Disk Encryption & Storage Migration**:
  * Installation & Migration Guide: [`docs/install.md`](file:///var/home/dvdm/fedora-bootc-laptop/docs/install.md) — Detailed guide for Live USB `bootc install to-disk` onto NVMe SSD with passwordless TPM2 disk encryption (LUKS2), post-install SATA SSD migration to encrypted Btrfs (`~/data`), and disaster recovery procedures.
  * Secondary SATA SSD Auto-Unlock: [`usr/lib/bootc/kargs.d/40-luks-data.toml`](file:///var/home/dvdm/fedora-bootc-laptop/usr/lib/bootc/kargs.d/40-luks-data.toml) & [`etc/crypttab`](file:///var/home/dvdm/fedora-bootc-laptop/etc/crypttab) — Appends SATA LUKS UUID to bootloader arguments so `systemd-cryptsetup-generator` does not skip `/etc/crypttab` processing when root `luks.uuid` is present on `/proc/cmdline`.


