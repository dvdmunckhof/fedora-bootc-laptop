FROM quay.io/fedora/fedora-silverblue:45

# Label container as bootc compatible
LABEL containers.bootc=1

# 1. Remove default Firefox & language packs
RUN dnf remove -y firefox firefox-langpacks

# 2. Copy system configurations mirroring target system paths
COPY usr/ /usr/
COPY etc/ /etc/

# 3. Enable repositories, install packages, and clean caches in a single layer
RUN <<EOF
set -ex
mkdir -p /var/opt
dnf copr enable -y scottames/ghostty
dnf copr enable -y atim/starship
dnf install -y \
    starship \
    ghostty \
    enpass \
    thermald \
    libva-intel-media-driver \
    libva-utils \
    fwupd

# Move /opt payload (/var/opt/enpass) to /usr/lib/enpass so it is included in bootc image updates
mv /var/opt/enpass /usr/lib/enpass

dnf copr disable -y scottames/ghostty
dnf copr disable -y atim/starship
dnf clean all
rm -rf /var/cache/* /var/lib/dnf /var/log/* /tmp/* /var/tmp/* /run/dnf/
EOF

# 4. Regenerate initramfs with Nvidia driver omissions & Early Intel KMS
RUN <<EOF
set -ex
kver=$(cd /usr/lib/modules && echo *)
DRACUT_NO_XATTR=1 dracut --no-hostonly --add "ostree" --reproducible -vf "/usr/lib/modules/${kver}/initramfs.img" "${kver}"
rm -rf /var/cache/* /var/log/* /var/tmp/* /tmp/*
EOF

# 5. Validate bootc container image requirements
RUN bootc container lint
