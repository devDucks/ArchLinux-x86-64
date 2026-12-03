#!/usr/bin/env bash
set -euo pipefail

# Assembles the bootable x86-64 disk image (BIOS + UEFI) from the rootfs tarball of the Docker
# build. Two partitions: /boot (FAT32, kernel + initramfs + GRUB) and / (ext4).
# Needs sudo, sfdisk, losetup, mkfs.vfat, mkfs.ext4, blkid and tar on the host; grub and
# mkinitcpio are the ones of the rootfs, used in a chroot.

# --- settings ---
BOARD=${BOARD:-pc}
IMG=${IMG:-archlinux-${BOARD}-x86_64.img}
SIZE=${SIZE:-}            # total image size; default: from the rootfs, 20 GiB at least (below)
BOOT_MB=${BOOT_MB:-1024}  # /boot (FAT32) size in MiB
ROOT_LABEL=${ROOT_LABEL:-ASTROARCH_ROOT}   # ext4 label, 16 characters at most
BOOT_LABEL=${BOOT_LABEL:-ASTROARCH_B}      # FAT label, 11 characters at most (ASTROARCH_BOOT is 14)
ROOTFS_TAR=${ROOTFS_TAR:-rootfs.tar}
# Secure Boot (shim + a Machine Owner Key): SECURE_BOOT=1 with MOK_KEY/MOK_CRT (see scripts/gen-mok.sh).
# SB_EMBED_KEY=1 keeps the private key in the image so that the updates are signed on the machine.
SECURE_BOOT=${SECURE_BOOT:-0}
MOK_KEY=${MOK_KEY:-secureboot/MOK.key}
MOK_CRT=${MOK_CRT:-secureboot/MOK.crt}
SB_EMBED_KEY=${SB_EMBED_KEY:-1}

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BOARD_CONF="${SCRIPT_DIR}/../boards/${BOARD}.conf"

# --- board profile: BOOT_START (sectors), BOOT_MB, CONSOLE ---
[ -f "$BOARD_CONF" ] || { echo "Unknown BOARD=$BOARD (no $BOARD_CONF)"; exit 1; }
# shellcheck disable=SC1090
source "$BOARD_CONF"

# sanity
[ -f "$ROOTFS_TAR" ] || { echo "Missing $ROOTFS_TAR"; exit 1; }
[ "${#BOOT_LABEL}" -le 11 ] || { echo "BOOT_LABEL '$BOOT_LABEL' is longer than 11 characters, the limit of a FAT label"; exit 1; }
[ "${#ROOT_LABEL}" -le 16 ] || { echo "ROOT_LABEL '$ROOT_LABEL' is longer than 16 characters, the limit of an ext4 label"; exit 1; }
if [ "$SECURE_BOOT" = 1 ]; then
  [ -f "$MOK_KEY" ] && [ -f "$MOK_CRT" ] || { echo "SECURE_BOOT=1 needs $MOK_KEY and $MOK_CRT (./scripts/gen-mok.sh)"; exit 1; }
  command -v openssl >/dev/null || { echo "Missing tool: openssl"; exit 1; }
fi
# Default size: the rootfs + a quarter (ext4 metadata, the first boot) + /boot + 1 GiB, 20 GiB at
# least. A fixed 20G stops at the tar extraction ("No space left on device") once the rootfs
# grows past ~17 GB (it is 10.6 GB in December 2026)
if [ -z "$SIZE" ]; then
  tar_mib=$(( $(stat -c %s "$ROOTFS_TAR") / 1048576 ))
  size_mib=$(( tar_mib * 5 / 4 + BOOT_MB + 1024 ))
  [ "$size_mib" -ge 20480 ] || size_mib=20480
  SIZE=${size_mib}M
fi
echo "Image size: $SIZE"
for tool in sfdisk losetup blkid mkfs.vfat mkfs.ext4; do
  command -v "$tool" >/dev/null || { echo "Missing tool: $tool"; exit 1; }
done

ROOT=/mnt/astro-root
LOOP=""

# --- always unmount and detach, also when something fails halfway ---
cleanup() {
  set +e
  sudo umount -R "$ROOT" 2>/dev/null
  [ -n "$LOOP" ] && sudo losetup -d "$LOOP"
}
trap cleanup EXIT

# --- create sparse disk file: a new one, truncate alone keeps the blocks of an image left by an
# earlier run (the new image is then neither sparse nor clean) ---
rm -f "$IMG"
truncate -s "$SIZE" "$IMG"

# --- partition table (MBR): /boot (FAT32, active) then the ext4 root. BOOT_PART_TYPE is the MBR
# partition type of /boot: c (FAT32 LBA) keeps it visible in file managers, ef (EFI System
# Partition) is what some strict UEFI firmwares look for ---
BOOT_SIZE=$(( BOOT_MB * 2048 ))               # sectors (MiB * 2048)
sfdisk "$IMG" <<EOF2
label: dos
unit: sectors
${IMG}1 : start=${BOOT_START}, size=${BOOT_SIZE}, type=${BOOT_PART_TYPE:-c}, bootable
${IMG}2 : start=$((BOOT_START+BOOT_SIZE)), type=83
EOF2

# --- map loop with partitions ---
LOOP=$(sudo losetup --find --show --partscan "$IMG")
BOOT_DEV=${LOOP}p1
ROOT_DEV=${LOOP}p2

# --- mkfs ---
sudo mkfs.vfat -F 32 -n "$BOOT_LABEL" "$BOOT_DEV"
sudo mkfs.ext4 -F -L "$ROOT_LABEL" "$ROOT_DEV"

BOOT_UUID=$(sudo blkid -s UUID -o value "$BOOT_DEV")
ROOT_UUID=$(sudo blkid -s UUID -o value "$ROOT_DEV")

# --- mount the root, extract the rootfs (preserve owners, ACLs and every xattr: GNU tar restores
# only user.* xattrs unless told otherwise, and file capabilities live in security.capability,
# e.g. cap_sys_nice of kwin_wayland and cap_setuid of newuidmap) ---
sudo mkdir -p "$ROOT"
sudo mount "$ROOT_DEV" "$ROOT"
sudo tar --numeric-owner --xattrs --xattrs-include='*' --acls -xpf "$ROOTFS_TAR" -C "$ROOT"

# --- /boot is its own partition: FAT32 cannot hold owners, modes or symlinks, so the content of
# the rootfs' /boot (kernel, initramfs, microcode) is copied onto it instead of extracted there ---
sudo mv "$ROOT/boot" "$ROOT/boot.stage"
sudo mkdir "$ROOT/boot"
sudo mount "$BOOT_DEV" "$ROOT/boot"
sudo cp -rL --no-preserve=all "$ROOT/boot.stage/." "$ROOT/boot/"
sudo rm -rf "$ROOT/boot.stage"

# The rootfs tarball leaves out /dev /proc /sys /run /mnt /media: they are mount points, created
# here (needed by the chroot below, and by the first boot)
sudo install -d -m 0755 "$ROOT/dev" "$ROOT/run" "$ROOT/mnt" "$ROOT/media"
sudo install -d -m 0555 "$ROOT/proc" "$ROOT/sys"
sudo install -d -m 1777 "$ROOT/tmp" "$ROOT/var/tmp"

# --- hostname & hosts (cannot be set during Docker build) ---
echo "astroarch" | sudo tee "$ROOT/etc/hostname" >/dev/null
# written, not appended: the file in the rootfs is the one BuildKit made for the build
# container ("127.0.0.1 localhost buildkitsandbox")
printf '127.0.0.1\tlocalhost\n::1\t\tlocalhost\n127.0.1.1\tastroarch\n' | sudo tee "$ROOT/etc/hosts" >/dev/null

# --- DNS of the first boot, before NetworkManager takes over (the file copied from the
# Docker build is the one of the builder) ---
sudo rm -f "$ROOT/etc/resolv.conf"
sudo install -m644 "${SCRIPT_DIR}/../configs/resolv.conf" "$ROOT/etc/resolv.conf"

# --- build "console=X" args from the board's (possibly multi-value) CONSOLE ---
CONSOLE_ARGS=""
for c in $CONSOLE; do
  CONSOLE_ARGS="${CONSOLE_ARGS}console=${c} "
done
CONSOLE_ARGS="${CONSOLE_ARGS% }"

# --- fstab: UUIDs, so device names don't matter ---
sudo tee "$ROOT/etc/fstab" <<EOF2
UUID=${ROOT_UUID}  /          ext4   defaults,noatime   0 1
UUID=${BOOT_UUID}  /boot      vfat   umask=0077         0 2
EOF2

# --- chroot: the rootfs has its own grub and mkinitcpio, the build machine needs neither ---
# slave mounts: unmounting them later must not reach the /dev of this machine
sudo mount --rbind /dev "$ROOT/dev" && sudo mount --make-rslave "$ROOT/dev"
sudo mount -t proc proc "$ROOT/proc"
sudo mount -t sysfs sys "$ROOT/sys"

# A generic initramfs. The default "autodetect" hook keeps only the drivers of the machine that
# builds it, and this image has to boot on any PC. No fallback image: this one is the fallback
sudo install -d "$ROOT/etc/mkinitcpio.conf.d"
sudo tee "$ROOT/etc/mkinitcpio.conf.d/astroarch.conf" >/dev/null <<EOF2
MODULES=(ext4 vfat)
HOOKS=(base udev modconf kms keyboard keymap block filesystems fsck)
COMPRESSION="zstd"
EOF2
sudo sed -i "s/^PRESETS=.*/PRESETS=('default')/" "$ROOT/etc/mkinitcpio.d/linux.preset"
sudo rm -f "$ROOT"/boot/initramfs-linux-fallback.img
sudo chroot "$ROOT" mkinitcpio -P

# BIOS: boot code in the gap before partition 1 + core image on the root
sudo chroot "$ROOT" grub-install --target=i386-pc --recheck "$LOOP"
if [ "$SECURE_BOOT" = 1 ]; then
  # UEFI with Secure Boot: shim (signed by Microsoft) -> GRUB and kernel signed with the MOK. The
  # certificate MOK.cer is put on /boot: MokManager enrolls it at the first boot
  for f in usr/share/shim-signed/shimx64.efi usr/share/shim-signed/mmx64.efi usr/share/grub/sbat.csv usr/lib/astroarch/secureboot.sh; do
    [ -f "$ROOT/$f" ] || { echo "Secure Boot: /$f is missing from the rootfs (needs shim-signed-bin, grub and astroarch)"; exit 1; }
  done
  SB_DIR="$ROOT/etc/astroarch/secureboot"
  sudo install -d -m 700 "$SB_DIR"
  # Sign with the keys on a tmpfs: a key written to the ext4 and deleted afterwards could still be
  # read back from the blocks of the image
  sudo mount -t tmpfs -o mode=0700,size=1m astroarch-sb "$SB_DIR"
  sudo install -m 600 "$MOK_KEY" "$SB_DIR/MOK.key"
  sudo install -m 644 "$MOK_CRT" "$SB_DIR/MOK.crt"
  openssl x509 -in "$MOK_CRT" -outform DER | sudo tee "$SB_DIR/MOK.cer" >/dev/null
  sudo chroot "$ROOT" /usr/lib/astroarch/secureboot.sh install-grub
  sudo chroot "$ROOT" /usr/lib/astroarch/secureboot.sh sign-kernel
  sudo umount "$SB_DIR"
  # What stays in the image: the certificate, and the private key only with SB_EMBED_KEY=1
  # (without it kernel upgrades will have to be signed elsewhere)
  sudo install -m 644 "$MOK_CRT" "$SB_DIR/MOK.crt"
  openssl x509 -in "$MOK_CRT" -outform DER | sudo tee "$SB_DIR/MOK.cer" >/dev/null
  if [ "$SB_EMBED_KEY" = 1 ]; then
    sudo install -m 600 "$MOK_KEY" "$SB_DIR/MOK.key"
  fi
else
  # UEFI: /boot is the ESP; removable location (EFI/BOOT/BOOTX64.EFI), no NVRAM entry to write
  sudo chroot "$ROOT" grub-install --target=x86_64-efi --efi-directory=/boot --removable --no-nvram
fi

# Static grub.cfg: the kernel and the initramfs keep their names across upgrades, so it never
# has to be regenerated (grub-mkconfig does not work well in a chroot over a loop device).
# GRUB reads it from the /boot partition, which is therefore GRUB's root: the paths below are
# relative to it (/vmlinuz-linux is /boot/vmlinuz-linux once the system runs).
# Hidden menu, 1 second: Esc shows it, for the console entry.
INITRDS=""
for ucode in amd-ucode intel-ucode; do
  [ -f "$ROOT/boot/$ucode.img" ] && INITRDS="$INITRDS /$ucode.img"
done
INITRDS="$INITRDS /initramfs-linux.img"
sudo tee "$ROOT/boot/grub/grub.cfg" >/dev/null <<EOF2
set default=0
set timeout=1
set timeout_style=hidden

menuentry "AstroArch" {
    linux  /vmlinuz-linux root=UUID=${ROOT_UUID} rw rootwait ${CONSOLE_ARGS} quiet loglevel=3 fsck.repair=yes
    initrd${INITRDS}
}

menuentry "AstroArch (console)" {
    linux  /vmlinuz-linux root=UUID=${ROOT_UUID} rw rootwait ${CONSOLE_ARGS} systemd.unit=multi-user.target
    initrd${INITRDS}
}
EOF2

sync

# --- unmount & detach (the ESP and the chroot mounts are all under the root) ---
sudo umount -R "$ROOT"
sudo losetup -d "$LOOP"
LOOP=""

echo "OK: ${IMG} is ready."
