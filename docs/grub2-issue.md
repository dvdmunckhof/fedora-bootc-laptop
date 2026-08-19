# GRUB Boot Success & `/boot/grub2/grubenv` Handoff & Verification Guide

This document details the background, root cause, one-time fix, and post-reboot verification steps for the `grub-boot-success.service` user session failure on Fedora `bootc` / OSTree systems.

---

## 1. Background & Root Cause

* **Symptom**: `systemctl --user --failed` reports:
  ```text
  ● grub-boot-success.service loaded failed failed Mark boot as successful
  ```
  With journal error logs:
  ```text
  systemd[2954]: Failed to start grub-boot-success.service - Mark boot as successful.
  ```
* **Root Cause**: `grub-boot-success.service` runs `/usr/sbin/grub2-set-bootflag boot_success`, which attempts to update the GRUB environment block at `/boot/grub2/grubenv`. On fresh installations initialized via Anaconda / early `bootupd`, `/boot/grub2/grubenv` was omitted, causing `grub2-set-bootflag` to fail with exit status 1.
* **Upstream Resolution**:
  * Tracked in `coreos/bootupd` **Issue #746** and resolved in **PR #931** (*"grubconfig: create `boot/grub2/grubenv` if not existing"*).
  * Included in `bootupd` release **`v0.2.36`** and newer.
  * Installed version on this system: `bootupd-0.2.35` (pre-dates PR #931).

---

## 2. One-Time Mitigation Executed

Because `/boot` is mounted read-only (`ro`) by default on `bootc` / OSTree systems, running `grub2-editenv` directly results in:
```text
grub2-editenv: error: cannot open '/boot/grub2/grubenv.new': Read-only file system.
```

To seed the missing GRUB environment block on the host filesystem before upgrading to `bootupd 0.2.36+`, temporarily remount `/boot` as read-write (`rw`), create the file, and restore read-only status:

```bash
sudo mount -o remount,rw /boot
sudo grub2-editenv /boot/grub2/grubenv create
sudo mount -o remount,ro /boot
```

This creates a valid 1024-byte environment block at `/boot/grub2/grubenv`.

---

## 3. Post-Reboot Verification Checklist

After rebooting the system (`sudo systemctl reboot`), execute the following commands to confirm that `grub-boot-success.service` functions cleanly:

### Step 1: Verify User Failed Units List
Ensure `grub-boot-success.service` is no longer in a `failed` state:
```bash
systemctl --user --failed
```
**Expected Output**:
```text
0 loaded units listed.
```

### Step 2: Check Service Status
Inspect the status of the `grub-boot-success.service` user unit:
```bash
systemctl --user status grub-boot-success.service
```
**Expected Output**:
`Active: inactive (dead)` with `status=0/SUCCESS` (or `Active: active (waiting)` / `finished`), indicating the oneshot service ran and completed cleanly with exit code 0.

### Step 3: Inspect Journal Logs
Check the user journal log for `grub-boot-success.service`:
```bash
journalctl --user -u grub-boot-success.service -b --no-pager
```
**Expected Output**:
```text
systemd[...]: Starting grub-boot-success.service - Mark boot as successful...
systemd[...]: Finished grub-boot-success.service - Mark boot as successful.
```

### Step 4: Confirm `/boot/grub2/grubenv` File Properties
Verify the environment block file existence and size:
```bash
sudo ls -l /boot/grub2/grubenv
```
**Expected Output**: A file with size `1024` bytes.

---

## 4. Upstream Lifecycle Note

When the Fedora base image updates to `bootupd >= 0.2.36`, `bootupd` will automatically manage and create `/boot/grub2/grubenv` natively during initial OS deployment and bootloader updates (`bootc upgrade` / `bootc switch`). No manual `grub2-editenv` execution will be required on future fresh installations.
