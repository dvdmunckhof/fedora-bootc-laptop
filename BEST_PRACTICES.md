# Best Practices for Custom `bootc` Images

**`bootc`** (Bootable Containers) allows managing host operating system images using standard OCI container workflows (`Containerfile`, `podman`, container registries). Treating the operating system as a container image shifts OS management to a declarative, reproducible, and GitOps-native paradigm.

This guide outlines architectural patterns, `Containerfile` optimizations, system configuration rules, security guidelines, and deployment workflows for building custom `bootc` images (Fedora bootc, RHEL bootc, CentOS Stream bootc, etc.).

---

## 1. Architectural Mental Model

When working with `bootc`, remember that **the OS image is a read-only template**. Understanding the filesystem breakdown is critical to designing robust images:

| Path | Behavior | Purpose & Best Practice |
| :--- | :--- | :--- |
| **`/usr`** | Immutable / Read-Only (composefs) | Contains all binaries, libraries, system default configs, and unit files. **All customizations should live here whenever possible.** |
| **`/etc`** | Statefully Merged (3-Way Merge) | Machine-local configuration. Preserved across OS updates via 3-way merge (`orig-etc`, `new-etc`, `local-etc`). Keep changes minimal to avoid merge conflicts. |
| **`/var`** | Persistent Local State | Unmanaged state (user home dirs, system logs, runtime data). Not part of the container image; persists across updates and system reinstalls. |
| **`/boot`** | Managed System Partition | Kernel, initramfs, and bootloader configuration managed automatically by `bootc` during transactional updates. |

---

## 2. `Containerfile` Structure & Build Best Practices

### A. Base Image Pinning
* **Use Official Base Images**: Start from trusted base images like `quay.io/fedora/fedora-bootc` or `registry.redhat.io/rhel9/rhel-bootc`.
* **Pin Tags or Digests**: Avoid using `latest` in production environments. Pin specific minor releases (e.g., `fedora-bootc:41` or `fedora-bootc@sha256:...`) to ensure reproducible builds.
* **Avoid `dnf update` / `dnf upgrade` inside `Containerfile`**: Updating the base OS inside your `Containerfile` causes non-reproducible builds and can introduce kernel/bootloader mismatch issues. To update OS components, bump your base image tag instead.

### B. Multi-Stage Builds for Custom Tools
Bootc images should remain lean runtime environments. Avoid leaving build dependencies (compilers, kernel headers, source code) in the host OS image.

```dockerfile
# Stage 1: Build stage
FROM quay.io/fedora/fedora:latest AS builder
RUN dnf install -y gcc make cmake git boost-devel
WORKDIR /src
COPY . .
RUN cmake -B build && cmake --build build

# Stage 2: Final bootc image
FROM quay.io/fedora/fedora-bootc:41
RUN dnf install -y boost-system && dnf clean all
COPY --from=builder /src/build/bin/my-custom-daemon /usr/bin/
COPY ./my-custom-daemon.service /usr/lib/systemd/system/
RUN systemctl enable my-custom-daemon.service
RUN bootc container lint
```

### C. Layer Ordering & Cache Cleanup
* Group `dnf install` steps logically to maximize container layer caching.
* **Always clean package caches**: Chain `dnf clean all` in the same `RUN` step to prevent unnecessary metadata bloat in the image layer:
  ```dockerfile
  RUN dnf install -y \
      htop \
      neovim \
      wireguard-tools \
      && dnf clean all
  ```

### D. Always Run `bootc container lint`
Include `RUN bootc container lint` as the final build step. This validates:
* Only one kernel package is present in the image.
* Kernel arguments in `/usr/lib/bootc/kargs.d/` are syntactically valid.
* Critical bootc configuration entries are correctly set.

---

## 3. System & Runtime Configuration

### A. Prefer `/usr/lib/` Over `/etc/`
Because `/etc` triggers 3-way merges on host systems, place default configurations in `/usr/lib/` or `/usr/share/` whenever supported:
* **Systemd Services**: Place unit files in `/usr/lib/systemd/system/` rather than `/etc/systemd/system/`.
* **Sysctl Defaults**: Drop files into `/usr/lib/sysctl.d/50-custom.conf`.
* **System Users**: Use `/usr/lib/sysusers.d/` for defining service users.

### B. Offline Configuration Tools
Many system tools (such as `firewall-cmd` or `nmcli`) rely on a running D-Bus daemon, which is unavailable during `podman build`.
* **Use Offline Tools**: Use `firewall-offline-cmd` instead of `firewall-cmd`.
* **Write Direct Files**: Place NetworkManager connections directly into `/usr/lib/NetworkManager/system-connections/`.
* **Enable Systemd Services**: Use `RUN systemctl enable <service>` inside the `Containerfile`.

### C. User Provisioning Strategy
* **Do NOT hardcode users/passwords/SSH keys** directly in the public `Containerfile`.
* **Use `systemd-sysusers`** for system/service users:
  ```ini
  # /usr/lib/sysusers.d/appuser.conf
  u appuser - "Application Daemon User" /var/lib/appuser /sbin/nologin
  ```
* **Use `bootc-image-builder` Config or Ignition/cloud-init** for human user accounts and SSH keys during target installation (see Section 5).

### D. Declarative Kernel Arguments (`/usr/lib/bootc/kargs.d/`)
To persist custom kernel arguments across updates, bake TOML drop-in files into `/usr/lib/bootc/kargs.d/`:

```toml
# /usr/lib/bootc/kargs.d/10-custom-kargs.toml
kargs = ["mitigations=auto,nosmt", "intel_iommu=on"]
match-architectures = ["x86_64"]
```

---

## 4. Workload Separation Strategy (Thin OS Base)

A core principle of bootable containers is to **keep the host OS minimal** and decouple applications:

```
┌─────────────────────────────────────────────────────────┐
│                 User Desktop / Applications            │
│  (Flatpak, Podman Rootless Containers, Distrobox/Toolbox)│
├─────────────────────────────────────────────────────────┤
│                 Immutable Host OS (bootc)               │
│  (Kernel, Systemd, Hardware Drivers, Display Server)   │
└─────────────────────────────────────────────────────────┘
```

1. **Host OS Layer (`bootc`)**: Includes core drivers, kernel, systemd, networking, container runner (`podman`), and basic desktop infrastructure.
2. **Desktop Applications**: Install via **Flatpak** (Flathub) or **Podman containers** instead of adding hundreds of GUI RPMs directly into the base OS image.
3. **CLI / Developer Workspaces**: Use **Distrobox** or **Toolbox** container environments for isolated development dependencies.

---

## 5. Deployment & Image Generation

### A. Testing as a Standard Container
Before deploying to bare metal or VMs, test your `bootc` image locally with Podman:
```bash
podman build -t localhost/my-bootc-image:latest .
podman run --rm -it localhost/my-bootc-image:latest /bin/bash
```

### B. Building Installer Media (`bootc-image-builder`)
Use `bootc-image-builder` to convert your container image into ISOs, QCOW2, AMI, or Disk RAW images.

Define deployment credentials in a `config.toml` file (not in the `Containerfile`):

```toml
# config.toml for bootc-image-builder
[customizations]
[[customizations.user]]
name = "admin"
description = "Administrator Account"
groups = ["wheel"]
sshkeys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI... admin@example.com"
]

[customizations.kernel]
append = "console=ttyS0,115200"
```

Run `bootc-image-builder`:
```bash
podman run \
  --rm \
  --privileged \
  -v ./config.toml:/config.toml:ro \
  -v ./output:/output \
  -v /var/run/docker.sock:/var/run/docker.sock \
  quay.io/centos-bootc/bootc-image-builder:latest \
  --type qcow2 \
  --config /config.toml \
  localhost/my-bootc-image:latest
```

### C. GitOps & Automatic Host Updates
1. Maintain your `Containerfile` and OS configs in Git.
2. Build and push the image to an OCI registry (e.g., Quay.io, GitHub Container Registry, internal registry) via CI/CD pipelines.
3. Enable automated updates on client machines using `bootc-update.timer`:
   ```bash
   systemctl enable --now bootc-update.timer
   ```
4. Systems will automatically poll the registry, pull new image layers, perform transactional staging, and apply the update on the next reboot seamlessly.

---

## 6. Summary Checklist

| Category | Recommended Best Practice |
| :--- | :--- |
| **Builds** | Use multi-stage builds; pin base image tags/digests; avoid `dnf update` in Containerfile. |
| **Validation** | End `Containerfile` with `RUN bootc container lint`. |
| **Configuration** | Place default configs in `/usr/lib/` or `/usr/share/` rather than `/etc/`. |
| **Services & D-Bus** | Use `firewall-offline-cmd` and `systemctl enable` during build time. |
| **Kernel Args** | Manage persistent kernel args via `/usr/lib/bootc/kargs.d/*.toml`. |
| **Users & Secrets** | Provision users/SSH keys via `bootc-image-builder` `config.toml` or Ignition; avoid hardcoding secrets in image. |
| **Applications** | Keep base image minimal; handle apps with Flatpak, Podman, or Distrobox. |
| **Storage Backend** | Ensure `composefs` is enabled in `/usr/lib/ostree/prepare-root.conf`. |
