#!/usr/bin/env bash
set -euo pipefail

# Every ./vm.sh run is a brand-new VM:
#   1. The previous run is torn down first (old QEMU stopped, everything
#      unmounted, loop devices detached, old test disk + cached
#      kernel/initramfs completely deleted).
#   2. A fresh VM disk is created as a copy of the latest build output
#      ($SRC_IMG). The built image itself is never booted/written to, so
#      each test starts from the exact state ./build.sh produced (e.g.
#      the first-boot Wi-Fi/Bluetooth wizard runs again every time).
#   3. The fresh disk's kernel/initramfs are copied out, the disk is
#      unmounted completely BEFORE QEMU launches, and QEMU boots the
#      fresh disk. On exit (normal, Ctrl-C, or error) the trap deletes
#      the test disk + cached kernel again, ready for the next run.

SRC_IMG="ViceOS-ps5-rootfs.img"
TEST_IMG_NAME="ViceOS-test-rootfs.img"
TEST_IMG="./$TEST_IMG_NAME"
MOUNT_DIR="/mnt/viceos-arch"
BOOT_DIR="/tmp/viceos-boot"

if [ ! -f "$SRC_IMG" ]; then
    echo "ERROR: $SRC_IMG not found! Run ./build.sh first."
    exit 1
fi

stop_previous_vm() {
    set +e
    if pgrep -f "qemu-system-x86_64.*ViceOS-(ps5-rootfs|test-rootfs).img" >/dev/null 2>&1; then
        echo "Stopping previous ViceOS VM..."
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
    for sub in dev/pts dev proc sys run tmp; do
        if mountpoint -q "$MOUNT_DIR/$sub"; then
            sudo umount -lf "$MOUNT_DIR/$sub" 2>/dev/null || true
        fi
    done
    if mountpoint -q "$MOUNT_DIR"; then
        sudo umount -R "$MOUNT_DIR" 2>/dev/null || sudo umount -lf "$MOUNT_DIR" 2>/dev/null || true
    fi
    for img in "$TEST_IMG" "$SRC_IMG"; do
        if [ -f "$img" ]; then
            while IFS=: read -r dev _; do
                if [ -n "$dev" ]; then
                    sudo losetup -d "$dev" 2>/dev/null || true
                fi
            done < <(losetup -j "$img" 2>/dev/null || true)
        fi
    done
    # Delete this run's VM files completely (test disk + cached kernel).
    # The built image ($SRC_IMG) is never touched.
    sudo rm -rf "$BOOT_DIR" 2>/dev/null || true
    sudo rm -f "$TEST_IMG" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Tear down whatever the last ./vm.sh run left behind, then restore
# strict shell options (cleanup()/stop_previous_vm() set +e internally).
echo "Cleaning previous VM run (stopping old QEMU, unmounting, deleting old test disk + cached kernel)..."
stop_previous_vm
cleanup
set -euo pipefail

# Fresh VM disk: copy the newest build output. --sparse=always/--reflink=auto
# keeps the 24 GB raw image copy fast and small on disk.
echo "Creating fresh VM disk $TEST_IMG from $SRC_IMG..."
cp --sparse=always --reflink=auto "$SRC_IMG" "$TEST_IMG"

sudo mkdir -p "$MOUNT_DIR" "$BOOT_DIR"
sudo mount -o loop "$TEST_IMG" "$MOUNT_DIR"

if [ ! -f "$MOUNT_DIR/boot/vmlinuz-linux" ] || [ ! -f "$MOUNT_DIR/boot/initramfs-linux.img" ]; then
    echo "Kernel or initramfs missing in VM disk; installing linux and mkinitcpio..."
    sudo arch-chroot "$MOUNT_DIR" pacman -S --noconfirm linux mkinitcpio
    sudo arch-chroot "$MOUNT_DIR" mkinitcpio -P
fi

sudo cp "$MOUNT_DIR/boot/vmlinuz-linux" "$BOOT_DIR/"
sudo cp "$MOUNT_DIR/boot/initramfs-linux.img" "$BOOT_DIR/"
sudo chmod -R a+rX "$BOOT_DIR"

# Unmount completely BEFORE attaching the fresh disk to QEMU so ext4 is
# never mounted in two places at once. The EXIT trap stays armed and will
# delete the test disk + cached kernel when the VM exits.
echo "Unmounting $MOUNT_DIR (fresh disk is fully detached before boot)..."
sudo umount -R "$MOUNT_DIR"

echo "Booting fresh ViceOS VM from $TEST_IMG (built image $SRC_IMG is untouched)..."
qemu-system-x86_64 \
  -enable-kvm \
  -m 3G \
  -smp 2 \
  -vga virtio \
  -display sdl,gl=on \
  -drive file="$TEST_IMG",format=raw,if=virtio \
  -kernel "$BOOT_DIR/vmlinuz-linux" \
  -initrd "$BOOT_DIR/initramfs-linux.img" \
  -append "root=/dev/vda rw quiet splash loglevel=3 rd.udev.log_level=3 vt.global_cursor_default=0"

echo "VM exited; deleting fresh test disk and cached kernel..."
