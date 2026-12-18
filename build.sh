#!/usr/bin/env bash
set -euo pipefail

IMG_NAME="ViceOS-ps5-rootfs.img"
IMG_SIZE="24G"
SWAP_SIZE="16G"
MOUNT_DIR="/mnt/viceos-arch"
BOOTSTRAP_DIR="/tmp/arch-bootstrap"
BOOTSTRAP_ROOT="$BOOTSTRAP_DIR/root.x86_64"
BOOTSTRAP_TAR="archlinux-bootstrap-x86_64.tar.zst"
BOOTSTRAP_URL="https://geo.mirror.pkgbuild.com/iso/latest/${BOOTSTRAP_TAR}"
TEST_IMG_NAME="ViceOS-test-rootfs.img"
VM_BOOT_DIR="/tmp/viceos-boot"
USERNAME="vice"
PASSWORD="vice"
LOOP_DEV=""

if [ ! -f "./logo.png" ]; then
    echo "ERROR: ./logo.png not found in project root!"
    exit 1
fi

if [ ! -f "./scripts/99-Varp.sh" ]; then
    echo "ERROR: ./scripts/99-Varp.sh not found!"
    exit 1
fi

stop_previous_vm() {
    set +e
    if pgrep -f "qemu-system-x86_64.*ViceOS-(ps5-rootfs|test-rootfs).img" >/dev/null 2>&1; then
        echo "Stopping previous ViceOS VM (it is holding the old image)..."
        pkill -f "qemu-system-x86_64.*ViceOS-(ps5-rootfs|test-rootfs).img" 2>/dev/null || true
        for _ in 1 2 3 4 5; do
            pgrep -f "qemu-system-x86_64.*ViceOS-(ps5-rootfs|test-rootfs).img" >/dev/null 2>&1 || break
            sleep 1
        done
        pkill -9 -f "qemu-system-x86_64.*ViceOS-(ps5-rootfs|test-rootfs).img" 2>/dev/null || true
    fi
}

cleanup() {
    set +e
    if mountpoint -q "$BOOTSTRAP_ROOT/etc/resolv.conf"; then
        sudo umount -lf "$BOOTSTRAP_ROOT/etc/resolv.conf" 2>/dev/null || true
    fi
    if mountpoint -q "$BOOTSTRAP_ROOT/mnt/target"; then
        sudo umount -lf "$BOOTSTRAP_ROOT/mnt/target" 2>/dev/null || true
    fi
    for sub in dev/pts dev proc sys run tmp; do
        if mountpoint -q "$BOOTSTRAP_ROOT/$sub"; then
            sudo umount -lf "$BOOTSTRAP_ROOT/$sub" 2>/dev/null || true
        fi
        if mountpoint -q "$MOUNT_DIR/$sub"; then
            sudo umount -lf "$MOUNT_DIR/$sub" 2>/dev/null || true
        fi
    done
    if mountpoint -q "$MOUNT_DIR"; then
        sudo umount -lf "$MOUNT_DIR" 2>/dev/null || true
    fi
    if [ -n "$LOOP_DEV" ] && losetup "$LOOP_DEV" >/dev/null 2>&1; then
        sudo losetup -d "$LOOP_DEV" 2>/dev/null || true
    fi
    # Full clean: completely delete every file left behind by the last
    # build/run so the next build starts pristine. This re-downloads the
    # bootstrap tarball and re-extracts it every time (slower, but every
    # change in this repo is guaranteed to land in the new image).
    # NOTE: $IMG_NAME itself is NOT deleted here (this also runs on EXIT
    # after a successful build); the previous image is deleted in step 1.
    if ! mountpoint -q "$MOUNT_DIR"; then
        sudo rm -rf "$MOUNT_DIR" 2>/dev/null || true
        sudo mkdir -p "$MOUNT_DIR" 2>/dev/null || true
    fi
    sudo rm -rf "$BOOTSTRAP_DIR" 2>/dev/null || true
    sudo rm -f "/tmp/$BOOTSTRAP_TAR" 2>/dev/null || true
    sudo rm -rf "$VM_BOOT_DIR" /tmp/viceos-vm 2>/dev/null || true
    sudo rm -f "./$TEST_IMG_NAME" "./ViceOS-vm.img" 2>/dev/null || true
}
trap cleanup EXIT

# Full clean before building: stop any VM holding the old image, unmount
# everything, detach loops, and completely delete the last build's files
# (previous image handled in step 1, bootstrap root + tarball, VM test
# disk and cached kernel). cleanup() sets +e internally, so restore
# strict shell options afterwards.
echo "Full clean: deleting previous build files (old VM, mounts, bootstrap, cached kernel/test disk)..."
stop_previous_vm
cleanup || true
set -euo pipefail

# 1. Create and mount a 24 GB ext4 rootfs image (8 GB OS + 16 GB Swapfile)
#    The previous build's image is completely deleted first.
echo "[1/7] Creating fresh $IMG_SIZE ViceOS ext4 image (previous image deleted)..."
if mountpoint -q "$MOUNT_DIR"; then
    sudo umount -lf "$MOUNT_DIR" || true
fi
while IFS=: read -r dev _; do
    sudo losetup -d "$dev" 2>/dev/null || true
done < <(losetup -j "$IMG_NAME" 2>/dev/null || true)

rm -f "$IMG_NAME"
truncate -s "$IMG_SIZE" "$IMG_NAME"
mkfs.ext4 -F -L viceos_root "$IMG_NAME"
sudo mkdir -p "$MOUNT_DIR"
LOOP_DEV="$(sudo losetup --find --show "$IMG_NAME")"
sudo mount "$LOOP_DEV" "$MOUNT_DIR"

# 2. Prepare Arch bootstrap rootfs (always fresh: cleanup already deleted
#    the previous bootstrap root + tarball; the tarball is re-downloaded
#    and re-extracted on every build -- slower, but pristine)
echo "[2/7] Preparing fresh Arch bootstrap rootfs (re-downloading)..."
sudo rm -rf "$BOOTSTRAP_DIR"
sudo mkdir -p "$BOOTSTRAP_DIR"
curl -fL --progress-bar "$BOOTSTRAP_URL" -o "/tmp/$BOOTSTRAP_TAR"
sudo tar --zstd -xf "/tmp/$BOOTSTRAP_TAR" -C "$BOOTSTRAP_DIR"

echo 'Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch' | sudo tee "$BOOTSTRAP_ROOT/etc/pacman.d/mirrorlist" >/dev/null
sudo sed -i '/\[multilib\]/,/Include/s/^#//' "$BOOTSTRAP_ROOT/etc/pacman.conf"
if ! grep -q '^\[multilib\]' "$BOOTSTRAP_ROOT/etc/pacman.conf"; then
    cat <<'ML' | sudo tee -a "$BOOTSTRAP_ROOT/etc/pacman.conf" >/dev/null

[multilib]
Include = /etc/pacman.d/mirrorlist
ML
fi

sudo mkdir -p "$BOOTSTRAP_ROOT/mnt/target"
sudo mount --bind "$MOUNT_DIR" "$BOOTSTRAP_ROOT/mnt/target"

# DNS inside the bootstrap chroot (bind-mounted; unmounted by cleanup trap)
sudo touch "$BOOTSTRAP_ROOT/etc/resolv.conf"
sudo mount --bind /etc/resolv.conf "$BOOTSTRAP_ROOT/etc/resolv.conf" 2>/dev/null \
    || sudo cp /etc/resolv.conf "$BOOTSTRAP_ROOT/etc/resolv.conf"

sudo arch-chroot "$BOOTSTRAP_ROOT" /bin/bash -c '
    set -e
    pacman-key --init
    pacman-key --populate archlinux
    rm -rf /var/lib/pacman/sync/*
    pacman -Syy --noconfirm
'

# 3. Install minimal Arch + PS5 hardware drivers + i3 + GUI setup tools + base-devel
echo "[3/7] Installing ViceOS base packages..."
sudo mkdir -p \
    "$MOUNT_DIR/var/lib/pacman/local" \
    "$MOUNT_DIR/var/lib/pacman/sync" \
    "$MOUNT_DIR/var/cache/pacman/pkg" \
    "$MOUNT_DIR/etc/pacman.d" \
    "$MOUNT_DIR/usr/share/libalpm/hooks"

sudo cp "$BOOTSTRAP_ROOT/etc/pacman.conf" "$MOUNT_DIR/etc/pacman.conf"
sudo cp "$BOOTSTRAP_ROOT/etc/pacman.d/mirrorlist" "$MOUNT_DIR/etc/pacman.d/mirrorlist"
sudo cp -r "$BOOTSTRAP_ROOT/etc/pacman.d/gnupg" "$MOUNT_DIR/etc/pacman.d/"
sudo cp "$BOOTSTRAP_ROOT/var/lib/pacman/sync/"*.db "$MOUNT_DIR/var/lib/pacman/sync/"

# pacstrap-style: give the target root API filesystems before installing
# with --root, so alpm hooks work inside the new root. Without /dev+/proc
# in the target, hooks fail (mkinitcpio cannot stat /dev/stdin when
# generating presets, systemd-tmpfiles sees no /proc, ...). Unmounted
# again right after the install; the EXIT trap also cleans these up.
sudo mkdir -p "$MOUNT_DIR/dev/pts" "$MOUNT_DIR/proc" "$MOUNT_DIR/sys"
sudo mount --bind /dev "$MOUNT_DIR/dev"
sudo mount -t devpts devpts "$MOUNT_DIR/dev/pts" -o nosuid,noexec,gid=5,mode=620 || true
sudo mount -t proc proc "$MOUNT_DIR/proc"
sudo mount -t sysfs sys "$MOUNT_DIR/sys" || true

# NOTE: Arch's ttf-font-awesome now only installs WOFF2 (web) fonts, which
# fontconfig/i3 cannot render; otf-font-awesome (in the list below) provides
# the OTF Font Awesome 7 Free/Brands fonts the desktop actually uses.
sudo arch-chroot "$BOOTSTRAP_ROOT" pacman -Syu --noconfirm \
    --root /mnt/target \
    --dbpath /mnt/target/var/lib/pacman \
    --cachedir /mnt/target/var/cache/pacman/pkg \
    --gpgdir /etc/pacman.d/gnupg \
    --hookdir /usr/share/libalpm/hooks \
    base base-devel systemd systemd-sysvcompat dbus sudo nano git curl wget unzip aria2 iputils \
    linux mkinitcpio plymouth \
    linux-firmware \
    networkmanager wpa_supplicant dhclient network-manager-applet nm-connection-editor \
    bluez bluez-utils blueman \
    mesa vulkan-radeon vulkan-icd-loader libva-mesa-driver mesa-utils gamescope \
    pipewire pipewire-alsa pipewire-pulse wireplumber \
    xorg-server xorg-xinit xf86-video-amdgpu \
    i3-wm i3status i3blocks rofi alacritty pcmanfm gvfs zenity feh \
    ttf-liberation ttf-font-awesome otf-font-awesome zram-generator \
    maim slop brightnessctl i3lock

# Unmount the target API filesystems bound for the install hooks above
for sub in dev/pts dev proc sys; do
    if mountpoint -q "$MOUNT_DIR/$sub"; then
        sudo umount -lf "$MOUNT_DIR/$sub" || true
    fi
done

# 4. Copy PS5-specific kernel modules (for Wi-Fi, Ethernet & Southbridge)
echo "[4/7] Copying PS5 kernel modules (if present)..."
if [ -d "./kernel-modules" ] && [ "$(ls -A ./kernel-modules)" ]; then
    sudo mkdir -p "$MOUNT_DIR/lib/modules"
    sudo cp -r ./kernel-modules/* "$MOUNT_DIR/lib/modules/"
fi

# 5. Create and activate the 16 GB swapfile inside the image
echo "[5/7] Creating $SWAP_SIZE swapfile..."
sudo fallocate -l "$SWAP_SIZE" "$MOUNT_DIR/swapfile"
sudo chmod 600 "$MOUNT_DIR/swapfile"
sudo mkswap "$MOUNT_DIR/swapfile"
echo "/swapfile none swap defaults,pri=10 0 0" | sudo tee -a "$MOUNT_DIR/etc/fstab" >/dev/null

# 6. Configure ViceOS branding, multilib (Steam + 32-bit Vulkan), user, yay, and auto-login
echo "[6/7] Configuring ViceOS, Steam, and yay inside chroot..."
sudo arch-chroot "$MOUNT_DIR" /bin/bash <<EOF
set -e

echo "ViceOS" > /etc/hostname
cat <<OSREL > /etc/os-release
NAME="ViceOS"
PRETTY_NAME="ViceOS (PS5 Edition)"
ID=viceos
ID_LIKE=arch
ANSI_COLOR="38;2;255;105;180"
OSREL

sed -i '/\[multilib\]/,/Include/s/^#//' /etc/pacman.conf
pacman -Sy --noconfirm \
    steam \
    lib32-mesa lib32-vulkan-radeon lib32-vulkan-icd-loader \
    lib32-pipewire lib32-libpulse lib32-gnutls

useradd -m -G wheel,video,audio,input,storage -s /bin/bash "$USERNAME"
echo "$USERNAME:$PASSWORD" | chpasswd
echo "%wheel ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/wheel

runuser -u "$USERNAME" -- bash -c '
    cd /tmp
    rm -rf yay-bin
    git clone https://aur.archlinux.org/yay-bin.git
    cd yay-bin
    makepkg -si --noconfirm
    cd /tmp
    rm -rf yay-bin
'

systemctl enable NetworkManager
systemctl enable bluetooth

mkdir -p /etc/systemd/system/getty@tty1.service.d
cat <<AUTO > /etc/systemd/system/getty@tty1.service.d/autologin.conf
[Service]
ExecStart=
ExecStart=-/sbin/agetty -o '-p -f -- \\u' --noclear --autologin $USERNAME %I \$TERM
AUTO
EOF

# 7. Install ViceOS logo wallpaper + Plymouth splash, Font Awesome fontconfig,
#    ZRAM, VM swappiness tuning, i3 configs, and custom scripts
echo "[7/7] Installing ViceOS logo/Plymouth splash, fontconfig icons, ZRAM, sysctl VM tuning, i3 configs, and custom scripts..."
sudo mkdir -p "$MOUNT_DIR/usr/share/backgrounds" "$MOUNT_DIR/usr/local/bin" "$MOUNT_DIR/opt/viceos" "$MOUNT_DIR/etc/sysctl.d" \
    "$MOUNT_DIR/usr/share/plymouth/themes/viceos" "$MOUNT_DIR/etc/fonts/conf.d"

sudo cp ./logo.png "$MOUNT_DIR/usr/share/backgrounds/viceos-logo.png"

# Custom Plymouth graphical boot splash (hides verbose kernel/systemd logs)
sudo cp ./logo.png "$MOUNT_DIR/usr/share/plymouth/themes/viceos/logo.png"
sudo tee "$MOUNT_DIR/usr/share/plymouth/themes/viceos/viceos.plymouth" >/dev/null <<'VPLYMOUTH'
[Plymouth Theme]
Name=ViceOS
Description=ViceOS boot splash
ModuleName=script

[script]
ImageDir=/usr/share/plymouth/themes/viceos
ScriptFile=/usr/share/plymouth/themes/viceos/viceos.script
VPLYMOUTH
sudo tee "$MOUNT_DIR/usr/share/plymouth/themes/viceos/viceos.script" >/dev/null <<'VSCRIPT'
# ViceOS Plymouth splash: dark background (#111118) with the ViceOS logo
# centered on screen, scaled down proportionally if larger than the screen
# so it never clips at 720p/1080p.
Window.SetBackgroundTopColor(0.067, 0.067, 0.094);
Window.SetBackgroundBottomColor(0.067, 0.067, 0.094);

fun CenterLogo() {
    screen_width = Window.GetWidth();
    screen_height = Window.GetHeight();
    logo_image = Image("logo.png");
    logo_width = logo_image.GetWidth();
    logo_height = logo_image.GetHeight();

    max_width = screen_width * 0.9;
    max_height = screen_height * 0.9;
    scale = 1;
    if (logo_width > max_width) {
        scale = max_width / logo_width;
    }
    if (logo_height > max_height) {
        height_scale = max_height / logo_height;
        if (height_scale < scale) {
            scale = height_scale;
        }
    }
    if (scale < 1) {
        logo_image = logo_image.Scale(logo_width * scale, logo_height * scale);
        logo_width = logo_image.GetWidth();
        logo_height = logo_image.GetHeight();
    }

    logo_sprite = Sprite(logo_image);
    logo_sprite.SetPosition(Window.GetX() + (screen_width - logo_width) / 2, Window.GetY() + (screen_height - logo_height) / 2, 10000);
}

CenterLogo();
VSCRIPT

# Font Awesome icons in i3bar/i3blocks: Arch's ttf-font-awesome provides
# Font Awesome 7 Free (Solid/Regular) and Font Awesome 7 Brands (Steam,
# Bluetooth, ...), so prefer all variants after Liberation Sans for
# sans-serif; the fc-cache -f inside the chroot below rebuilds the cache.
sudo tee "$MOUNT_DIR/etc/fonts/conf.d/99-viceos-icons.conf" >/dev/null <<'VFONTCONF'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<fontconfig>
  <alias>
    <family>sans-serif</family>
    <prefer>
      <family>Liberation Sans</family>
      <family>Font Awesome 7 Free</family>
      <family>Font Awesome 7 Brands</family>
      <family>Font Awesome 6 Free</family>
      <family>Font Awesome 6 Brands</family>
    </prefer>
  </alias>
</fontconfig>
VFONTCONF
if [ -f "./GTA_LOGO.jpeg" ]; then
    sudo cp ./GTA_LOGO.jpeg "$MOUNT_DIR/opt/viceos/GTA_LOGO.jpeg"
elif [ -f "./scripts/GTA_LOGO.jpeg" ]; then
    sudo cp ./scripts/GTA_LOGO.jpeg "$MOUNT_DIR/opt/viceos/GTA_LOGO.jpeg"
fi

if [ -f "config/zram-generator.conf" ]; then
    sudo cp config/zram-generator.conf "$MOUNT_DIR/etc/systemd/zram-generator.conf"
fi
if [ -f "config/99-viceos-vm.conf" ]; then
    sudo cp config/99-viceos-vm.conf "$MOUNT_DIR/etc/sysctl.d/99-viceos-vm.conf"
fi
if [ -f "config/i3blocks.conf" ]; then
    sudo cp config/i3blocks.conf "$MOUNT_DIR/etc/i3blocks.conf"
fi

# Desktop MUST exist and remain completely empty
sudo rm -rf "$MOUNT_DIR/home/$USERNAME/Desktop"
sudo mkdir -p "$MOUNT_DIR/home/$USERNAME/Desktop" "$MOUNT_DIR/home/$USERNAME/.config/i3"
if [ -f "config/i3-config" ]; then
    sudo cp config/i3-config "$MOUNT_DIR/home/$USERNAME/.config/i3/config"
fi
if [ -f "config/bash_profile" ]; then
    sudo cp config/bash_profile "$MOUNT_DIR/home/$USERNAME/.bash_profile"
fi
if [ -f "config/bashrc" ]; then
    sudo cp config/bashrc "$MOUNT_DIR/home/$USERNAME/.bashrc"
fi
echo "exec i3" | sudo tee "$MOUNT_DIR/home/$USERNAME/.xinitrc" >/dev/null

for bin in 99-Varp.sh viceos-boot-flow viceos-shutdown viceos-help viceos-volume ps5-sysinfo ps5-wifi; do
    if [ -f "./scripts/$bin" ]; then
        sudo cp "./scripts/$bin" "$MOUNT_DIR/usr/local/bin/$bin"
        sudo chmod 0755 "$MOUNT_DIR/usr/local/bin/$bin"
    fi
done

if [ -f "./scripts/varp-helper.sh" ]; then
    sudo cp "./scripts/varp-helper.sh" "$MOUNT_DIR/home/$USERNAME/varp-helper.sh"
    sudo chmod 0755 "$MOUNT_DIR/home/$USERNAME/varp-helper.sh"
fi

# Activate the Plymouth splash in the initramfs and rebuild the font cache
# inside the image. Modern Arch defaults to HOOKS=(base systemd ...) (not
# udev) and generates /etc/mkinitcpio.d/linux.preset (plus the /boot kernel
# copy) from an alpm hook that needs /dev/stdin in the target root, so do
# all of it explicitly here in a proper chroot: generate the preset if the
# step-3 hook missed it, insert plymouth after udev/systemd/append, copy
# the kernel to /boot if needed, then plymouth-set-default-theme -R
# rebuilds initramfs-linux.img with the theme. Every step fails loudly.
sudo arch-chroot "$MOUNT_DIR" /bin/bash -c '
    set -e
    if [ ! -e /etc/mkinitcpio.d/linux.preset ]; then
        mkdir -p /etc/mkinitcpio.d
        sed "s|%PKGBASE%|linux|g" /usr/share/mkinitcpio/hook.preset > /etc/mkinitcpio.d/linux.preset
    fi
    if ! grep -Eq "^HOOKS=\([^)]*\bplymouth\b" /etc/mkinitcpio.conf; then
        if grep -Eq "^HOOKS=\([^)]*\budev\b" /etc/mkinitcpio.conf; then
            sed -i -E "s/^HOOKS=\(([^)]*\budev)\b/HOOKS=(\1 plymouth/" /etc/mkinitcpio.conf
        elif grep -Eq "^HOOKS=\([^)]*\bsystemd\b" /etc/mkinitcpio.conf; then
            sed -i -E "s/^HOOKS=\(([^)]*\bsystemd)\b/HOOKS=(\1 plymouth/" /etc/mkinitcpio.conf
        else
            sed -i -E "s/^HOOKS=\(([^)]*)\)/HOOKS=(\1 plymouth)/" /etc/mkinitcpio.conf
        fi
    fi
    if ! grep -Eq "^HOOKS=\([^)]*\bplymouth\b" /etc/mkinitcpio.conf; then
        echo "ERROR: failed to add plymouth to HOOKS in /etc/mkinitcpio.conf" >&2
        exit 1
    fi
    grep "^HOOKS=" /etc/mkinitcpio.conf
    if [ ! -f /boot/vmlinuz-linux ]; then
        for k in /usr/lib/modules/*/vmlinuz; do install -Dm644 "$k" /boot/vmlinuz-linux; break; done
    fi
    plymouth-set-default-theme -R viceos
    if [ ! -f /boot/initramfs-linux.img ]; then
        mkinitcpio -P
    fi
    if [ ! -f /boot/vmlinuz-linux ] || [ ! -f /boot/initramfs-linux.img ]; then
        echo "ERROR: /boot/vmlinuz-linux or /boot/initramfs-linux.img missing after mkinitcpio" >&2
        exit 1
    fi
    fc-cache -f
'

sudo arch-chroot "$MOUNT_DIR" chown -R "$USERNAME:$USERNAME" "/home/$USERNAME"

echo "Done! Built $IMG_NAME for ViceOS with Steam, yay, ram/2 ZRAM, 16 GB Swapfile, Plymouth splash, Font Awesome icons, and swappiness tuning."
echo "Deleting intermediate build files (bootstrap root + tarball, VM test disk/cache) so the next build is a full clean rebuild..."
