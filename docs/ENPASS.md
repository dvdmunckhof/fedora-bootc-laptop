# Enpass Package & `/opt` Symlink Workaround in `bootc`

This document details the filesystem architecture, root cause, and workaround required for installing third-party RPM packages like **Enpass** that install files into `/opt` on `bootc` (Bootable Container) and OSTree-based systems.

---

## 1. Background & `bootc` Filesystem Architecture

In `bootc` images (such as Fedora Silverblue and Fedora bootc), the operating system layout differs from traditional Linux distributions:

* **Immutable `/usr`**: Main operating system binaries, libraries, and default configurations reside under `/usr` and are mounted read-only.
* **Symlinked `/opt`**: The top-level directory `/opt` is a symbolic link pointing to `var/opt` (`/opt -> var/opt`).
* **Volume Semantics for `/var`**: Per the [`bootc` Filesystem Documentation](https://bootc.dev/bootc/filesystem.html#var), `/var` contains persistent, machine-local state. Content in `/var` inside a container image acts like an OCI container `VOLUME`—it is unpacked **only on initial installation** and is ignored during transactional OS updates (`bootc upgrade` / `bootc switch`).

---

## 2. Problem Statement (Why Enpass Didn't Show Up / Launch)

When installing the Enpass RPM via `dnf install -y enpass` during container image assembly (`podman build`), DNF unpacks the application files into `/opt/enpass/` (which resolves via symlink to `/var/opt/enpass/`).

This creates two critical issues on `bootc` systems:

1. **Missing Binary on Host OS (`bootc switch` / `upgrade`)**:
   Because content in `/var` inside the container image is ignored during `bootc` image updates, `/var/opt/enpass` is **never deployed to the target host OS**.
   While the desktop entry `/usr/share/applications/enpass.desktop` gets installed under `/usr`, its target binary `Exec=/opt/enpass/Enpass` points to a non-existent path on the host system. Consequently, Enpass fails to launch and may be hidden by desktop application launchers.

2. **`bootc container lint` Warnings**:
   Container image linting detects non-symlink payload files residing in `/var` (`var/opt/enpass/*`), triggering warnings for unmanaged `/var` content.

---

## 3. Implemented Solution

A two-part solution ensures that application binaries reside in immutable `/usr` storage while preserving path compatibility for `/opt/enpass`.

### Part A: Relocating Payload to `/usr/lib/enpass` in `Containerfile`

During image assembly (`Containerfile`), `/var/opt` is pre-created for DNF extraction, and immediately after `dnf install`, the extracted payload is moved into immutable `/usr` storage:

```dockerfile
RUN <<EOF
set -e
mkdir -p /var/opt
...
dnf install -y enpass ...

# Move /opt payload (/var/opt/enpass) to /usr/lib/enpass so it is included in bootc image updates
mv /var/opt/enpass /usr/lib/enpass
...
EOF
```

### Part B: Runtime Symlink Provisioning via `systemd-tmpfiles`

To ensure `/opt/enpass/Enpass` resolves correctly on the target host, `systemd-tmpfiles` dynamically creates a symlink from `/var/opt/enpass` to `/usr/lib/enpass` at boot time.

A drop-in configuration file is added at [`usr/lib/tmpfiles.d/var-opt.conf`](file:///var/home/dvdm/fedora-bootc-laptop/usr/lib/tmpfiles.d/var-opt.conf):

```ini
# Ensure /var/opt exists and symlink /var/opt/enpass to /usr/lib/enpass for bootc compatibility
d /var/opt 0755 root root -
L+ /var/opt/enpass - - - - /usr/lib/enpass
```

### Why are the `tmpfiles.d` rules still needed?
* `/opt` is a symlink to `var/opt`.
* The desktop application shortcut (`enpass.desktop`) and internal Enpass components look for files at `/opt/enpass/...`.
* The `L+` rule in `tmpfiles.d` ensures `/var/opt/enpass` exists as a symlink pointing to `/usr/lib/enpass` on every boot.
* Accessing `/opt/enpass/Enpass` seamlessly resolves: `/opt/enpass/Enpass` -> `/var/opt/enpass/Enpass` -> `/usr/lib/enpass/Enpass`.

---

## 4. Verification

* **Build Time**: `podman build` succeeds and moves files into `/usr/lib/enpass`.
* **Linting**: `bootc container lint` passes cleanly without `/var` content warnings.
* **Boot Time**: `systemd-tmpfiles-setup.service` creates `/var/opt/enpass -> /usr/lib/enpass`, enabling `/opt/enpass/Enpass` to launch successfully from the desktop environment.

---

## 5. Teardown & Removal Instructions (How to Undo)

If Enpass is no longer needed in your custom image, follow these steps to completely remove it and clean up the repository:

### Step 1: Remove Repository Config
Delete the Enpass YUM repository file:
```bash
rm etc/yum.repos.d/enpass.repo
```

### Step 2: Remove Package & Move Rule from `Containerfile`
In [`Containerfile`](file:///var/home/dvdm/fedora-bootc-laptop/Containerfile):
1. Remove `enpass` from the `dnf install` package list.
2. Remove `mv /var/opt/enpass /usr/lib/enpass`.

### Step 3: Remove `tmpfiles.d` Symlink Rule
In [`usr/lib/tmpfiles.d/var-opt.conf`](file:///var/home/dvdm/fedora-bootc-laptop/usr/lib/tmpfiles.d/var-opt.conf), remove the `L+ /var/opt/enpass ...` entry.

### Step 4: Rebuild & Rebase System
Rebuild your container image and rebase/update your host OS:
```bash
sudo ./build.sh
sudo bootc switch --transport containers-storage localhost/fedora-bootc-laptop:latest
sudo systemctl reboot
```
