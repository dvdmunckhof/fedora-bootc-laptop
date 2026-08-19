# Comprehensive Troubleshooting & Prevention Guide for Post-Suspend Freezes

This document details the hardware architecture, empirical log evidence, root cause analysis, and permanent fixes implemented in this repository to resolve post-suspend hangs, multi-second screen freezes, and background I/O thrashing on Intel + Nvidia Optimus laptops (specifically Lenovo Legion Y540 / Intel 9th Gen Coffee Lake).

---

## 1. Background & System Architecture

This repository defines a custom **bootc** (Bootable Container) OS image based on `quay.io/fedora/fedora-silverblue:41`. The hardware configuration consists of:
* **Intel iGPU**: Coffee Lake-H GT2 [UHD Graphics 630] (`8086:3e9b`) — Primary display controller.
* **Nvidia dGPU**: GeForce GTX 1650 Mobile [TU117] (`10de:1f91`) & Audio Controller (`10de:10fa`) — Discrete graphics card (target: 0W power draw).

To maximize battery life and prevent thermal issues, the system operates in **Intel-only mode**, where Nvidia kernel modules (`nvidia`, `nouveau`) are blacklisted and the Nvidia dGPU is powered down and removed from the PCI bus.

---

## 2. Root Cause Analysis of System Freezes

Empirical log analysis from `journalctl` identified two distinct types of freezes occurring post-suspend:

### A. Initial 80-Second Resume Hang (Nvidia HDMI Audio Probe Conflict)
* **Sequence of Events**:
  1. When the system wakes from S3 sleep, hardware/ACPI powers back on the Nvidia dGPU (`0000:01:00.0`) and HDMI Audio interface (`0000:01:00.1`) in D0 state.
  2. The kernel audio driver `snd_hda_intel` immediately probes `01:00.1` before udev can react, registering 4 HDMI/DP sound input devices (`/dev/input/event15-18`) and an ALSA control device (`/dev/snd/controlC1`).
  3. `snd_hda_intel` prints: `snd_hda_intel 0000:01:00.1: GPU sound probed, but not operational`.
  4. Concurrently, the udev rule (`00-remove-nvidia.rules`) removes `01:00.0` and `01:00.1` from sysfs.
  5. `gnome-shell` and `libinput` attempt to access `/dev/input/event15-18` right as they are torn down, triggering D-Bus timeouts and libinput timer desynchronization (`scheduled expiry is in the past (-221ms), your system is too slow`).
  6. `at-spi2-registryd` disables GNOME Shell (pid 3173) for **~80 seconds** due to responsiveness timeouts.

### B. Recurring Multi-Second Screen Freezes During Desktop Use
* **Sequence of Events**:
  1. **Unsupported GuC Submission**: The kernel argument `i915.enable_guc=3` (GuC submission + HuC loading) was configured. On 9th Gen Coffee Lake (Gen9 GT2), GuC submission is unsupported/broken in the kernel `i915` driver (`GUC: submission disabled`). This forced the driver into fallback submission loops, causing **2–3 second display engine stalls**.
  2. **Panel Self Refresh (PSR) Power Gating Stalls**: Default Intel Panel Self Refresh (PSR) triggered display pipeline micro-freezes whenever moving the cursor or switching windows post-suspend.
  3. **Corrupted JS Overview State**: Following the initial 80-second resume hang, GNOME Shell entered an invalid internal state (`JS ERROR: Error: Invalid overview shown transition from SHOWING to SHOWING`), causing overview swipes and window switches to stall Mutter's main event loop.

### C. Background OSTree Transaction Thrashing on Wake
* Upon network reconnect post-resume, `gnome-software` initiated 4–5 back-to-back `rpm-ostree` metadata refreshes and container storage checks (`Fetching ostree-unverified-image:...`), thrashing disk I/O and CPU while GNOME Shell was recovering.

---

## 3. Implemented Solution & Configuration

Four complementary fixes were implemented across the repository to eliminate both the initial resume hang and recurring micro-freezes.

### Fix 1: Kernel Builtin `pci-stub` Binding
* **File**: [`usr/lib/bootc/kargs.d/10-nvidia-blacklist.toml`](file:///var/home/dvdm/fedora-bootc-laptop/usr/lib/bootc/kargs.d/10-nvidia-blacklist.toml)
* **Configuration**:
  ```toml
  # Blacklist dGPU drivers and bind pci-stub to Nvidia GPU/Audio to prevent snd_hda_intel post-suspend probe freezes
  kargs = ["module_blacklist=nouveau,nvidia,nvidia_drm,nvidia_modeset,nvidia_uvm", "pci-stub.ids=10de:1f91,10de:10fa"]
  match-architectures = ["x86_64"]
  ```
* **Why it works**: `pci-stub` is built into the Linux kernel core. By assigning Nvidia GPU (`10de:1f91`) and Nvidia Audio (`10de:10fa`) PCI IDs to `pci-stub` at boot/wake, `pci-stub` claims the devices immediately upon S3 resume, **blocking `snd_hda_intel` from probing `01:00.1`**.

### Fix 2: Udev PCI Bus Removal Rule (`add|change`)
* **File**: [`usr/lib/udev/rules.d/00-remove-nvidia.rules`](file:///var/home/dvdm/fedora-bootc-laptop/usr/lib/udev/rules.d/00-remove-nvidia.rules)
* **Configuration**:
  ```udev
  # Prevent drivers from binding and remove Nvidia GPU/Audio (vendor 0x10de) from PCI bus on boot and resume
  ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{driver_override}="pci-stub", ATTR{power/control}="auto", ATTR{remove}="1"
  ACTION=="change", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{driver_override}="pci-stub", ATTR{power/control}="auto", ATTR{remove}="1"
  ```
* **Why it works**: S3 resume events emit `change` PCI signals. Matching both `add` and `change` events while setting `driver_override=pci-stub` ensures no driver can attach during bus re-enumeration.

### Fix 3: Intel iGPU Parameter Tuning (`enable_guc=2` & `enable_psr=0`)
* **File**: [`usr/lib/bootc/kargs.d/20-intel-power.toml`](file:///var/home/dvdm/fedora-bootc-laptop/usr/lib/bootc/kargs.d/20-intel-power.toml)
* **Configuration**:
  ```toml
  kargs = [
      "i915.enable_fbc=1",
      # HuC firmware loading for HW video decoding offload (VA-API); guc=2 avoids broken Gen9 GuC submission
      "i915.enable_guc=2",
      # Disable Panel Self Refresh (PSR) to prevent post-suspend multi-second screen freezes
      "i915.enable_psr=0",
      "ahci.mobile_lpm_policy=3"
  ]
  ```
* **Why it works**:
  * `i915.enable_guc=2`: Loads HuC firmware for hardware VA-API video decoding while disabling broken Gen9 GuC submission.
  * `i915.enable_psr=0`: Disables Panel Self Refresh to stop multi-second screen freezes during desktop interaction.

### Fix 4: Disabling Background `rpm-ostree` Auto Updates
* **File**: [`etc/rpm-ostreed.conf`](file:///var/home/dvdm/fedora-bootc-laptop/etc/rpm-ostreed.conf)
* **Configuration**:
  ```ini
  # Disable automatic updates; OS updates on bootc are managed explicitly via bootc upgrade --apply
  [Daemon]
  AutomaticUpdatePolicy=none
  ```
* **Why it works**: On `bootc` systems, updates are applied via explicit `bootc upgrade --apply` commands. Setting `AutomaticUpdatePolicy=none` stops `gnome-software` from triggering background ostree container fetches on resume.

---

## 4. Applying Fixes: Live vs Permanent

### Live Fix (Current Session, No Reboot Required)
Run the following commands to apply runtime fixes without rebooting:
```bash
# 1. Update live udev rules for suspend/resume events
sudo cp usr/lib/udev/rules.d/00-remove-nvidia.rules /etc/udev/rules.d/00-remove-nvidia.rules
sudo udevadm control --reload-rules

# 2. Configure pci-stub modprobe option
echo "options pci-stub ids=10de:1f91,10de:10fa" | sudo tee /etc/modprobe.d/pci-stub.conf

# 3. Disable Panel Self Refresh live in i915
echo 0 | sudo tee /sys/module/i915/parameters/enable_psr

# 4. Disable background rpm-ostree updates
sudo cp etc/rpm-ostreed.conf /etc/rpm-ostreed.conf
sudo systemctl restart rpm-ostreed

# 5. Remove any Nvidia dGPU/Audio devices currently left on PCI bus
for dev in /sys/bus/pci/devices/0000:01:00.*; do
  if [ -e "$dev" ]; then
    echo 1 | sudo tee "$dev/remove"
  fi
done

# 6. Reset GNOME Shell session to clear corrupted JS overview state
gnome-session-quit --logout
```

### Permanent Fix (`bootc` Container Image Build)
To permanently embed these fixes into your host OS image:
```bash
sudo ./build.sh
sudo bootc upgrade --apply
```

---

## 5. Verification Checklist

To verify that the system is operating cleanly after suspend/resume:

1. **Verify Nvidia dGPU is Completely Removed**:
   ```bash
   lspci -nn | grep -i nvidia
   ```
   *Expected result*: Empty output (0W dGPU draw).

2. **Verify `pci-stub` and Kernel Command Line**:
   ```bash
   cat /proc/cmdline | grep -E "pci-stub|enable_guc=2|enable_psr=0"
   ```
   *Expected result*: `pci-stub.ids=10de:1f91,10de:10fa`, `i915.enable_guc=2`, and `i915.enable_psr=0` present.

3. **Verify No Audio Probe Errors in Journal**:
   ```bash
   journalctl -b 0 | grep -i "snd_hda_intel"
   ```
   *Expected result*: Only Intel HD Audio (`00:1f.3`) initialized; no Nvidia `01:00.1` probe attempts or errors.
