# Bootc OS Installation, TPM2 Disk Encryption & SATA SSD Data Migration Guide

This document provides a comprehensive, step-by-step guide for:
1. Backing up the repository workspace.
2. Installing the `bootc` container image to the laptop's internal **NVMe SSD** with passwordless **TPM2 disk encryption** (LUKS2) and Btrfs.
3. Enrolling password & recovery keys on the NVMe drive post-installation.
4. Migrating ~401 GB of data from the **SATA SSD** (NTFS) into a native, encrypted **LUKS2 + Btrfs** volume auto-mounted at `~/data` (`/var/home/dvdm/data`) using a temporary encrypted LUKS image file on an external HDD.
5. Disaster recovery procedures for unlocking and re-enrolling disks if the TPM2 chip is reset or system BIOS is updated.

---

## 1. System Architecture & Disk Roles

### Hardware Disk Layout
* **NVMe SSD (`/dev/nvme0n1`, 476.9 GB)**:
  * **Role**: Primary Host Operating System.
  * **Layout**: EFI System Partition (`vfat`), `/boot` (`btrfs`), and encrypted root (`crypto_LUKS2` with TPM2 auto-unlock + Passphrase + Recovery Key + Btrfs).
  * **Contents**: Immutable `/usr`, `/etc`, and persistent `/var` (Flatpaks, podman containers, OS state).
* **SATA SSD (`/dev/sda`, 465.8 GB)**:
  * **Role**: Dedicated Personal Data Storage.
  * **Layout**: Single GPT partition `sda1` encrypted with LUKS2 (TPM2 auto-unlock + Passphrase + Recovery Key) formatted as Btrfs with subvolume `@data`.
  * **Mount Target**: `/var/home/dvdm/data` (seamlessly accessible at `~/data` and `/home/dvdm/data`).
* **External Storage (HDD / Portable SSD)**:
  * Used for temporary encrypted backup container (`temp_backup.img`) to hold files during SATA SSD repartitioning.

```mermaid
flowchart TD
    subgraph PreInstall [Phase 1: Pre-Install Preparation]
        A1[Clean dead Windows files: pagefile.sys] --> A2[Backup workspace repo to Portable SSD / SATA]
        A2 --> A3[Export / build bootc container image]
    end

    subgraph InstallPhase [Phase 2: Live USB OS Installation]
        B1[Boot Fedora Live USB] --> B2[Build / load bootc image to Podman]
        B2 --> B3[Execute bootc install to-disk on nvme0n1 with tpm2-luks & Btrfs]
        B3 --> B4[Reboot into new Bootc Host OS on NVMe]
    end

    subgraph PostInstall [Phase 3: NVMe Keys & SATA Migration via Encrypted HDD File]
        C1[Enroll Passphrase & Recovery Key on NVMe nvme0n1p4] --> C2[Create 600GB LUKS image file on external HDD]
        C2 --> C3[Rsync NTFS data to encrypted HDD image with proper permissions]
        C3 --> C4[Wipe SATA sda & format LUKS2 + Btrfs @data]
        C4 --> C5[Rsync data from temporary encrypted image to ~/data]
        C5 --> C6[Close & delete temporary encrypted image on HDD]
        C6 --> C7[Enroll TPM2 & Recovery Key on SATA sda1]
        C7 --> C8[Configure /etc/crypttab & /etc/fstab auto-unlock/mount]
    end

    PreInstall --> InstallPhase --> PostInstall
```

---

## 2. Phase 1: Pre-Installation Preparation (Current System)

Execute these steps before rebooting into the Fedora Live installer:

### Step 1: Clean Up Dead Windows System Files
Mount the NTFS partition and delete non-portable Windows system files (freeing up ~12+ GB):
```bash
udisksctl mount -b /dev/sda2

# Remove Windows paging file, recycle bin, and crash dumps
rm -rf /mnt/sata_ntfs/pagefile.sys \
       /mnt/sata_ntfs/'$RECYCLE.BIN' \
       /mnt/sata_ntfs/'System Volume Information' \
       /mnt/sata_ntfs/DumpStack.log*
```

**If the filesystem is read-only, clear the NTFS Dirty Bit & Remount**

The filesystem was mounted as read-only because Windows left the NTFS
volume in an unclean/hibernated state (caused by Windows Fast Startup /
Fast Boot caching filesystem metadata). When Linux detects this dirty
flag, udisks2 and ntfs-3g safely fall back to read-only mode to prevent
data corruption.

You can clear the Windows cache/dirty flag using ntfsfix:

1. Unmount the partition: `udisksctl unmount -b /dev/sda2`
2. Clear the NTFS dirty flag and reset the journal: `sudo ntfsfix -d /dev/sda2`
3. Remount the partition read-write: `udisksctl mount -b /dev/sda2`

### Step 2: Backup Workspace Repository
```bash
mkdir -p /mnt/sata_ntfs/bootc
cp -a /var/home/dvdm/Projects/fedora-bootc-laptop /mnt/sata_ntfs/bootc/
udisksctl unmount -b /dev/sda2
```

---

## 3. Phase 2: Live USB OS Installation (Fedora Live Session)

1. Reboot your laptop and select the **Fedora Live USB** (`sdb1`) in your UEFI boot menu (F12 on Lenovo Legion).
2. Once the Fedora Live desktop loads, open a terminal window.

### Step 1: Build the container image

```bash
udisksctl mount -b /dev/sda2
cd /mnt/sata_ntfs/bootc/fedora-bootc-laptop
sudo ./build.sh
```

### Step 2: Run `bootc install to-disk`
Install the container image directly to the internal NVMe drive with **TPM2 disk encryption** and **Btrfs**:

```bash
sudo podman run --rm --privileged --pid=host --ipc=host \
  -v /dev:/dev \
  -v /var/lib/containers:/var/lib/containers \
  --security-opt label=type:unconfined_t \
  localhost/fedora-bootc-laptop:latest \
  bootc install to-disk \
    --wipe \
    --block-setup tpm2-luks \
    --filesystem btrfs \
    /dev/nvme0n1
```

> [!NOTE]
> `bootc install to-disk --block-setup tpm2-luks` generates a random LUKS2 key and seals it automatically to the motherboard's TPM2 chip. It does **not** prompt for an interactive passphrase during installation. You will add a fallback passphrase and recovery key immediately after booting into the installed OS (see Phase 3, Step 1).

### Step 3: Reboot Into the Installed Host OS
Unmount storage, then reboot:
```bash
udisksctl unmount -b /dev/sda2
sudo systemctl reboot
```
*(Remove the USB drive when prompted or during reboot).*

---

## 4. Phase 3: Post-Install NVMe Keys & SATA Migration via Encrypted HDD Container

After rebooting into your new `bootc` installation on NVMe, create your user account (`dvdm`). Then open a terminal.

### Step 1: Add Passphrase & Recovery Key to NVMe OS Root

Because `bootc install` provisioned TPM2-only encryption, the drive does not yet have an interactive passphrase. Pass `--unlock-tpm2-device=auto` so `systemd-cryptenroll` unlocks the LUKS2 header with the TPM2 token before enrolling the new keys:

```bash
# 1. Add a master passphrase to the NVMe LUKS2 container
sudo systemd-cryptenroll --unlock-tpm2-device=auto --password /dev/nvme0n1p4

# 2. (Recommended) Generate a BitLocker-style emergency recovery key
sudo systemd-cryptenroll --recovery-key /dev/nvme0n1p4
```
*(Record the recovery key and passphrase safely in your password manager).*

---

### Step 2: Temporary Encrypted LUKS Staging on External HDD

To ensure zero unencrypted file remnants on the temporary external HDD, allocate a 600 GB non-sparse file, format it as a temporary LUKS2 volume, and copy the NTFS files into it.

#### 1. Mount External HDD
```bash
# Identify your external HDD mount point (e.g. /run/media/dvdm/ExternalHDD or /mnt/hdd)
HDD_DIR="/run/media/dvdm/Elements"
```

#### 2. Allocate 600 GB Sparse Image File
Use `truncate` to allocate a 600 GB container file (external HDDs formatted as NTFS/exFAT do not support `fallocate`):
```bash
truncate -s 600G "${HDD_DIR}/temp_backup.img"
```

#### 3. Initialize & Open Temporary LUKS Container
```bash
# Initialize LUKS container (enter any temporary password)
sudo cryptsetup luksFormat --type luks2 "${HDD_DIR}/temp_backup.img"

# Open LUKS container with crypto workqueue bypass flags for maximum I/O throughput
sudo cryptsetup open --perf-no_read_workqueue --perf-no_write_workqueue "${HDD_DIR}/temp_backup.img" temp_backup

# (Note: If already open, you can apply performance flags live with:)
# sudo cryptsetup --perf-no_read_workqueue --perf-no_write_workqueue refresh temp_backup

# Format inner container with ext4
sudo mkfs.ext4 -L "temp_backup" /dev/mapper/temp_backup

# Mount with deferred commit intervals and noatime for high-speed ingestion
sudo mkdir -p /mnt/temp_backup
sudo mount -o noatime,nodiratime,commit=60 /dev/mapper/temp_backup /mnt/temp_backup
```

---

### Step 3: Rsync Data from NTFS to Temporary Encrypted Container

Mount the NTFS partition read-only and rsync all files into `/mnt/temp_backup`.

#### Rsync Options Explained:
* `-r`: Recursive directory traversal.
* `-t`: Preserves file modification times.
* `-U`: Preserves original file access times (`atime`).
* `-h`: Human-readable file sizes.
* `--inplace`: Writes data directly to destination files without creating intermediate temporary files and renames, reducing external HDD metadata I/O by 50%.
* `--info=progress2`: Displays a consolidated, real-time progress bar without per-file stdout rendering slowdowns.
* `--chmod=D755,F644`: Standardizes directory permissions to `0755` (`rwxr-xr-x`) and file permissions to `0644` (`rw-r--r--`), stripping Windows ACL artifacts.
* `--chown=dvdm:dvdm`: Assigns ownership to user `dvdm`.
* `--exclude=...`: Skips leftover Windows metadata directories and desktop/thumbnail artifacts.

> [!TIP]
> **Performance Note**: `-S` (`--sparse`), `--preallocate`, and `-v` are intentionally omitted here. Checking every byte for zeros (`-S`) and invoking continuous fallocate calls (`--preallocate`) on a loopback container backed by a sparse image file causes heavy I/O stalls and mechanical HDD head thrashing.

```bash
# Mount SATA NTFS (prefer fast in-kernel ntfs3 driver, fall back if unavailable)
sudo mkdir -p /mnt/sata_ntfs
sudo mount -t ntfs3 -o ro,noatime /dev/sda2 /mnt/sata_ntfs 2>/dev/null || sudo mount -o ro,noatime /dev/sda2 /mnt/sata_ntfs

# Copy all files with high throughput while preserving modification and access times
sudo rsync -rtUhv --inplace --info=progress2 \
  --chmod=D755,F644 --chown=dvdm:dvdm \
  --exclude='$RECYCLE.BIN' \
  --exclude='System Volume Information' \
  --exclude='Thumbs.db' \
  --exclude='ehthumbs.db' \
  --exclude='desktop.ini' \
  /mnt/sata_ntfs/ /mnt/temp_backup/

# (Optional) Verify checksum integrity by adding `-v`

# Unmount NTFS once transfer completes
sudo umount /mnt/sata_ntfs
```

---

### Step 4: Wipe and Reformat SATA SSD (`/dev/sda`)

```bash
# 1. Wipe old partition table and signatures
sudo wipefs -a /dev/sda

# 2. Create GPT partition spanning entire disk
sudo fdisk /dev/sda
g        # create a new GPT partition table
n        # create a partition
<enter>  # default partition number
<enter>  # default/aligned value
<enter>  # full sizes
w        # write changes

# 3. Initialize LUKS2 container with Master Passphrase
sudo cryptsetup luksFormat --type luks2 /dev/sda1

# 4. Open decrypted container with workqueue bypass
sudo cryptsetup open --perf-no_read_workqueue --perf-no_write_workqueue /dev/sda1 data

# 5. Format with Btrfs
sudo mkfs.btrfs -L "Data" /dev/mapper/data

# 6. Create @data subvolume
sudo mkdir -p /mnt/data_raw
sudo mount /dev/mapper/data /mnt/data_raw
sudo btrfs subvolume create /mnt/data_raw/@data
sudo umount /mnt/data_raw
```

---

### Step 5: Mount Persistent Subvolume at `~/data` & Restore Files

```bash
# 1. Create mount directory
mkdir -p /var/home/dvdm/data

# 2. Mount @data subvolume with zstd compression
sudo mount -o subvol=@data,compress=zstd:1,noatime /dev/mapper/data /var/home/dvdm/data
sudo chown -R dvdm:dvdm /var/home/dvdm/data

# 3. Rsync data from temporary encrypted backup into ~/data preserving attributes and access times
sudo rsync -aHUv --inplace --info=progress2 /mnt/temp_backup/ /var/home/dvdm/data/

# 4. Ensure final ownership is clean
sudo chown -R dvdm:dvdm /var/home/dvdm/data
```

---

### Step 6: Close and Destroy Temporary Encrypted File on HDD

Once all data is verified on `~/data`:
```bash
# Unmount and close LUKS container
sudo umount /mnt/temp_backup
sudo cryptsetup close temp_backup

# Delete the temporary container file
# (Because the contents were LUKS-encrypted, standard deletion leaves only unrecoverable ciphertext)
rm -f "${HDD_DIR}/temp_backup.img"
```

---

### Step 7: Configure Keys, TPM2 Auto-Unlock & Auto-Mount on SATA SSD

Configure the SATA SSD with the exact same 3-tier key setup as the NVMe SSD (Passphrase + TPM2 + Recovery Key):

```bash
# 1. Enroll TPM2 auto-unlock on SATA SSD
sudo systemd-cryptenroll --tpm2-device=auto /dev/sda1

# 2. Generate BitLocker-style recovery key for SATA SSD
sudo systemd-cryptenroll --recovery-key /dev/sda1

# 3. Configure /etc/crypttab (TPM2 unlock during boot)
SATA_LUKS_UUID=$(sudo blkid -s UUID -o value /dev/sda1)
echo "data UUID=${SATA_LUKS_UUID} none tpm2-device=auto,discard,nofail" | sudo tee -a /etc/crypttab

# 4. Add SATA LUKS UUID to Kernel Arguments (CRITICAL)
# Because 'bootc install to-disk' configures root's 'luks.uuid' on the kernel command line,
# systemd-cryptsetup-generator enters whitelist mode and skips any /etc/crypttab entry whose
# UUID is not explicitly listed in luks.uuid=.
# Add it to the host immediately:
sudo rpm-ostree kargs --append="luks.uuid=${SATA_LUKS_UUID}"
# And persist in the container image via usr/lib/bootc/kargs.d/40-luks-data.toml:
cat <<EOF | sudo tee /usr/lib/bootc/kargs.d/40-luks-data.toml
# Allow secondary SATA Data SSD (sda1) to be auto-unlocked via systemd-cryptsetup-generator
kargs = ["luks.uuid=${SATA_LUKS_UUID}"]
match-architectures = ["x86_64"]
EOF

# 5. Configure /etc/fstab (auto-mount @data to ~/data)
# Use /dev/mapper/data so systemd-fstab-generator automatically links dependency to systemd-cryptsetup@data.service
# Add 'nofail' to prevent emergency mode if unlocking is delayed or disk is missing
echo "/dev/mapper/data /var/home/dvdm/data btrfs subvol=@data,compress=zstd:1,noatime,nofail,x-systemd.device-timeout=30s 0 0" | sudo tee -a /etc/fstab
```


---

### Step 8: Backup LUKS Headers
Save encrypted binary header backups to safe offline storage:
```bash
sudo mkdir -p /mnt/backup_storage
sudo mount /dev/sdb3 /mnt/backup_storage # or your external storage
sudo cryptsetup luksHeaderBackup /dev/sda1 --header-backup-file /mnt/backup_storage/sata-luks-header.img
sudo cryptsetup luksHeaderBackup /dev/nvme0n1p4 --header-backup-file /mnt/backup_storage/nvme-luks-header.img
sudo umount /mnt/backup_storage
```

---

## 5. Disaster Recovery Procedures (TPM2 Reset / BIOS Flash)

### What Happens if TPM2 Resets or Firmware Updates?
If the motherboard TPM2 chip is cleared or PCR measurements change after a UEFI/BIOS update:
1. **Fallback Prompt**: During early boot, systemd detects that the TPM2 token failed to unseal and displays:
   ```text
   Please enter passphrase for disk /dev/nvme0n1p4 (or /dev/sda1):
   ```
2. **Enter Passphrase or Recovery Key**: Type your Master Passphrase or Recovery Key string. The system decrypts and boots normally.

### How to Re-Enroll TPM2 After a Reset
Once booted into your desktop session, re-bind both drives to the new TPM2 state:
```bash
# Re-enroll NVMe OS root
sudo systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto /dev/nvme0n1p4

# Re-enroll SATA Data SSD
sudo systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto /dev/sda1
```

---

## 6. Post-Install Verification Checklist

Execute these checks to confirm all storage layers are functioning properly:

### 1. Verify Active Mounts & Filesystem Tree
```bash
lsblk -o NAME,FSTYPE,LABEL,UUID,MOUNTPOINTS
```
* **Expected Output**:
  * `nvme0n1p4` -> `crypto_LUKS` -> decrypted root mounted at `/sysroot`, `/var`, `/etc`.
  * `sda1` -> `crypto_LUKS` -> `data` mounted at `/var/home/dvdm/data` (and `~/data`).

### 2. Verify Key Slots on Both Disks
```bash
sudo systemd-cryptenroll /dev/nvme0n1p4
sudo systemd-cryptenroll /dev/sda1
```
* **Expected Output**: Both devices show:
  * `password` slot (interactive passphrase)
  * `recovery-key` slot (printable BitLocker-style recovery key)
  * `tpm2` slot (hardware token auto-unlock)

### 3. Verify Btrfs Compression & Health
```bash
sudo btrfs filesystem df /var/home/dvdm/data
```
* **Expected Output**: Shows clean allocation of Data, System, and Metadata chunks with zstd compression active.

### 4. Full Reboot Test
```bash
sudo systemctl reboot
```
* **Expected Result**: System boots cleanly straight to the GNOME login screen without password prompts, and `~/data` is automatically mounted with all your files accessible.
