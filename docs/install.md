# Bootc OS Installation, TPM2 Disk Encryption & SATA SSD Data Migration Guide

This document provides a comprehensive, step-by-step guide for:
1. Backing up the repository workspace
2. Installing the `bootc` container image to the laptop's internal **NVMe SSD** with passwordless **TPM2 disk encryption** (LUKS2) and Btrfs.
3. Migrating 401 GB of data from the **SATA SSD** (NTFS) into a native, encrypted **LUKS2 + Btrfs** volume auto-mounted at `~/data` (`/var/home/dvdm/data`).
4. Disaster recovery procedures for unlocking and re-enrolling disks if the TPM2 chip is reset or system BIOS is updated.

---

## 1. System Architecture & Disk Roles

### Hardware Disk Layout
* **NVMe SSD (`/dev/nvme0n1`, 476.9 GB)**:
  * **Role**: Primary Host Operating System.
  * **Layout**: EFI System Partition (`vfat`), `/boot` (`ext4`), and encrypted root (`crypto_LUKS2` with TPM2 auto-unlock + Btrfs).
  * **Contents**: Immutable `/usr`, `/etc`, and persistent `/var` (Flatpaks, podman containers, OS state).
* **SATA SSD (`/dev/sda`, 465.8 GB)**:
  * **Role**: Dedicated Personal Data Storage.
  * **Layout**: Single GPT partition `sda1` encrypted with LUKS2 (TPM2 auto-unlock) formatted as Btrfs with subvolume `@data`.
  * **Mount Target**: `/var/home/dvdm/data` (seamlessly accessible at `~/data` and `/home/dvdm/data`).
* **Portable USB SSD (`/dev/sdb`, 232.9 GB)**:
  * `sdb1`: Bootable Fedora Live ISO (`Fedora-WS-Live-44`).

```mermaid
flowchart TD
    subgraph PreInstall [Phase 1: Pre-Install Preparation]
        A1[Clean dead Windows files: pagefile.sys] --> A2[Backup workspace repo to Portable SSD sdb3]
        A2 --> A3[Export bootc container image tar to sdb3]
    end

    subgraph InstallPhase [Phase 2: Live USB OS Installation]
        B1[Boot Fedora Live USB sdb1] --> B2[Mount sdb3, bind-mount storage & load image to Podman]
        B2 --> B3[Execute bootc install to-disk on nvme0n1 with TPM2-LUKS & Btrfs]
        B3 --> B4[Reboot into new Bootc Host OS on NVMe]
    end

    subgraph PostInstall [Phase 3: Post-Install SATA Migration]
        C1[Mount NTFS SATA SSD sda2 read-only] --> C2[Rsync 401 GB to NVMe /var/tmp staging]
        C2 --> C3[Wipe sda & format LUKS2 + Btrfs @data]
        C3 --> C4[Configure persistent auto-mount in /etc/crypttab & /etc/fstab]
        C4 --> C5[Enroll TPM2 passwordless auto-unlock on sda1]
        C5 --> C6[Move staged data into ~/data & restore ownership]
    end

    PreInstall --> InstallPhase --> PostInstall
```

---

## 2. Phase 1: Pre-Installation Preparation (Current System)

Execute these steps on the currently running system before rebooting into the Fedora Live installer:

### Step 1: Clean Up Dead Windows System Files
Mount the NTFS partition and delete non-portable Windows system files (freeing up ~12+ GB):
```bash
udisksctl mount -b /dev/sda2

# Remove Windows paging file, recycle bin, and crash dumps
rm -rf /run/media/dvdm/Files/pagefile.sys \
       /run/media/dvdm/Files/'$RECYCLE.BIN' \
       /run/media/dvdm/Files/'System Volume Information' \
       /run/media/dvdm/Files/DumpStack.log*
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
mkdir /run/media/dvdm/Files/bootc
cp -a /var/home/dvdm/fedora-bootc-laptop /run/media/dvdm/Files/bootc/
udisksctl unmount -b /dev/sda2
```

---

## 3. Phase 2: Live USB OS Installation (Fedora Live Session)

1. Reboot your laptop and select the **Fedora Live USB** (`sdb1`) in your UEFI boot menu (F12 on Lenovo Legion).
2. Once the Fedora Live desktop loads, open a terminal window.

### Step 1: Build the container image

```bash
udisksctl mount -b /dev/sda2
cd /run/media/dvdm/Files/bootc/fedora-bootc-laptop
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

> [!IMPORTANT]
> During installation, `bootc` will prompt you to enter a **Master Recovery Passphrase** for Keyslot 0 of the LUKS2 container. Choose a strong passphrase and record it safely. The TPM2 chip is automatically enrolled on Keyslot 1 for passwordless boot.

### Step 3: Reboot Into the Installed Host OS
Unmount storage, then reboot:
```bash
udisksctl unmount -b /dev/sda2
sudo systemctl reboot
```
*(Remove the USB drive when prompted or during reboot).*

---

## 4. Phase 3: Post-Install SATA Migration & Auto-Mount Setup

After rebooting into your new `bootc` installation on NVMe, perform initial user setup (e.g. create user `dvdm`). Then open a terminal to migrate the SATA SSD.

### Why Migrate the SATA SSD Post-Install?
1. **Zero Risk to Data**: The SATA SSD remains completely untouched during the OS install on NVMe.
2. **Fast NVMe Staging**: The freshly installed NVMe drive has ~450 GB of free space in `/var`, enabling high-speed local staging of the 401 GB of files.
3. **Pristine Btrfs Layout**: Avoids buggy in-place conversion tools (`ntfs2btrfs`), yielding clean LUKS2 sector alignment and native Btrfs subvolumes (`@data`).

---

### Step-by-Step Migration Commands

#### 1. Mount NTFS SATA SSD Read-Only
```bash
sudo mkdir -p /mnt/sata_ntfs
sudo mount -o ro /dev/sda2 /mnt/sata_ntfs
```

#### 2. Stage Data to NVMe Staging Directory
```bash
sudo mkdir -p /var/tmp/data_staging
sudo rsync -aHAX --info=progress2 /mnt/sata_ntfs/ /var/tmp/data_staging/
sudo umount /mnt/sata_ntfs
```

#### 3. Wipe and Partition SATA SSD (`/dev/sda`)
```bash
sudo wipefs -a /dev/sda
sudo parted -s /dev/sda mklabel gpt mkpart primary btrfs 1MiB 100%
```

#### 4. Create LUKS2 Container & Format Btrfs
```bash
# 1. Initialize LUKS2 container (enter your master recovery passphrase when prompted)
sudo cryptsetup luksFormat --type luks2 /dev/sda1

# 2. Open decrypted block device
sudo cryptsetup open /dev/sda1 data

# 3. Format with Btrfs
sudo mkfs.btrfs -L "Data" /dev/mapper/data
```

#### 5. Create Btrfs `@data` Subvolume
```bash
sudo mkdir -p /mnt/data_raw
sudo mount /dev/mapper/data /mnt/data_raw
sudo btrfs subvolume create /mnt/data_raw/@data
sudo umount /mnt/data_raw
```

#### 6. Mount Persistent Subvolume at `~/data`
```bash
# Create mount point inside user home
mkdir -p /var/home/dvdm/data

# Mount @data subvolume with zstd compression
sudo mount -o subvol=@data,compress=zstd:1,noatime /dev/mapper/data /var/home/dvdm/data
sudo chown -R dvdm:dvdm /var/home/dvdm/data
```

#### 7. Move Staged Data into `~/data`
```bash
# Copy files into ~/data preserving permissions and attributes
rsync -aHAX --info=progress2 /var/tmp/data_staging/ /var/home/dvdm/data/

# Clean up NVMe staging directory
sudo rm -rf /var/tmp/data_staging
```

#### 8. Enroll Passwordless TPM2 Auto-Unlock
Enroll the hardware TPM2 chip into Keyslot 1 of the SATA SSD:
```bash
sudo systemd-cryptenroll --tpm2-device=auto /dev/sda1
```

#### 9. (Recommended) Generate Printable Recovery Key
Generate a BitLocker-style recovery string (e.g. `xxxx-xxxx-xxxx-...`) as an emergency fallback:
```bash
sudo systemd-cryptenroll --recovery-key /dev/sda1
```
*(Store the output recovery key in your password manager).*

#### 10. Configure Persistent Auto-Unlock (`/etc/crypttab`) and Auto-Mount (`/etc/fstab`)
Query partition UUIDs and write systemd auto-unlock and auto-mount rules:

```bash
SATA_LUKS_UUID=$(sudo blkid -s UUID -o value /dev/sda1)
DATA_FS_UUID=$(sudo blkid -s UUID -o value /dev/mapper/data)

# Add to /etc/crypttab (unlocked via TPM2 before login)
echo "data UUID=${SATA_LUKS_UUID} none tpm2-device=auto,discard" | sudo tee -a /etc/crypttab

# Add to /etc/fstab (mounted to ~/data at boot)
echo "UUID=${DATA_FS_UUID} /var/home/dvdm/data btrfs subvol=@data,compress=zstd:1,noatime,x-systemd.device-timeout=10s 0 0" | sudo tee -a /etc/fstab
```

#### 11. Backup LUKS Headers
Save a binary backup of the LUKS header to your portable SSD:
```bash
sudo mkdir -p /mnt/portable
sudo mount /dev/sdb3 /mnt/portable
sudo cryptsetup luksHeaderBackup /dev/sda1 --header-backup-file /mnt/portable/sata-luks-header.img
sudo cryptsetup luksHeaderBackup /dev/nvme0n1p4 --header-backup-file /mnt/portable/nvme-luks-header.img
sudo umount /mnt/portable
```

---

## 5. Disaster Recovery Procedures (TPM2 Reset / BIOS Flash)

### What Happens if TPM2 Resets or Firmware Updates?
If the motherboard TPM2 chip is cleared or PCR measurements change after a UEFI/BIOS update:
1. **Fallback Prompt**: During early boot, systemd will detect that the TPM2 token failed to unseal and will display:
   ```text
   Please enter passphrase for disk /dev/nvme0n1p4 (or /dev/sda1):
   ```
2. **Enter Keyslot 0 Passphrase**: Type your Master Recovery Passphrase or Recovery Key string. The system decrypts and boots normally to the desktop.

### How to Re-Enroll TPM2 After a Reset
Once booted into your desktop session, re-bind both drives to the new TPM2 state with:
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

### 2. Verify TPM2 Enrollment on Both Disks
```bash
sudo systemd-cryptenroll /dev/nvme0n1p4
sudo systemd-cryptenroll /dev/sda1
```
* **Expected Output**: Both devices show Keyslot 0 (password) and Keyslot 1 (tpm2).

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
