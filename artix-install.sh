#!/usr/bin/env bash
# Minimal Artix Linux installer (runit, limine, ly, i3, connman + iwd)
# Run from the Artix base live ISO (runit) as root, with working internet.
# Target: Intel i3-7020U, Intel graphics, Realtek RTL8723DE wifi, UEFI,
# wipes ONE whole disk.
# Layout: 512M ESP (/boot) + 4G swap + ext4 root (rest).

set -euo pipefail

# ----------------------------- CONFIG ---------------------------------------
USERNAME="lua"
PASSWORD="31234"          # used for both root and $USERNAME
HOSTNAME="artix"
TIMEZONE="Asia/Kolkata"
LOCALE="en_US.UTF-8"
KEYMAP="us"

# Optional toggles
WITH_UCODE=0              # 1 = install intel-ucode and load it in limine
RTW88_FIX=1               # 1 = RTL8723DE workaround (disable deep LPS + ASPM)
EXTRA_PKGS=()             # e.g. EXTRA_PKGS=(nano dmenu i3status)
# ----------------------------------------------------------------------------

# Required packages, nothing else.
# NOTE: do NOT add wpa_supplicant or networkmanager: connman would pick
# wpa_supplicant over iwd if it is installed.
PKGS=(
  base mkinitcpio linux                        # system + kernel
  linux-firmware-intel linux-firmware-realtek  # Intel GPU firmware + Realtek wifi (rtw88)
  runit elogind-runit dbus-runit               # init + session/seat + dbus
  sudo                                         # sudo for $USERNAME
  limine                                       # bootloader
  iwd-runit connman-runit                      # wifi backend (iwd) + network manager (connman)
  xorg-server xorg-xauth xf86-input-libinput   # X server, auth for ly, keyboard/touchpad
  mesa                                         # Intel GL (modesetting driver, no xf86-video-intel)
  i3-wm ly-runit                               # WM + login manager
  xterm ttf-dejavu                             # a terminal + one font so i3 is usable
)
[[ $WITH_UCODE -eq 1 ]] && PKGS+=(intel-ucode)
PKGS+=("${EXTRA_PKGS[@]}")

die() { echo "ERROR: $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run as root."
[[ -d /sys/firmware/efi/efivars ]] || die "Not booted in UEFI mode. This script is UEFI-only."
ping -c1 -W3 artixlinux.org >/dev/null 2>&1 || die "No internet. Connect first with the live ISO's network tools, then rerun."

# ----------------------------- DISK -----------------------------------------
mapfile -t DISKS < <(lsblk -dpno NAME,SIZE,MODEL -e 7,11)
[[ ${#DISKS[@]} -gt 0 ]] || die "No disks found."
echo "Available disks (the live USB shows up here too, don't pick it):"
PS3="Select the disk to install to (number): "
select CHOICE in "${DISKS[@]}"; do
  [[ -n ${CHOICE:-} ]] && { DISK="${CHOICE%% *}"; break; }
done
[[ -b $DISK ]] || die "$DISK is not a block device."
echo "!!! ALL DATA ON $DISK WILL BE DESTROYED !!!"
read -rp "Type the disk path again to confirm: " CONFIRM
[[ $CONFIRM == "$DISK" ]] || die "Confirmation mismatch."

if [[ $DISK =~ [0-9]$ ]]; then P="${DISK}p"; else P="${DISK}"; fi
ESP="${P}1"
SWAP="${P}2"
ROOT="${P}3"

umount -R /mnt 2>/dev/null || true
wipefs -af "$DISK"
printf 'label: gpt\n,512M,U\n,4G,S\n,,L\n' | sfdisk "$DISK"
partprobe "$DISK" 2>/dev/null || true
sleep 1

mkfs.fat -F32 "$ESP"
mkswap "$SWAP"
mkfs.ext4 -F "$ROOT"

swapon "$SWAP"
mount "$ROOT" /mnt
mkdir -p /mnt/boot
mount "$ESP" /mnt/boot          # kernel lives on the ESP so limine can read it

# ----------------------------- INSTALL --------------------------------------
basestrap /mnt "${PKGS[@]}"
fstabgen -U /mnt >> /mnt/etc/fstab

# ----------------------------- LIMINE ---------------------------------------
ROOT_UUID=$(blkid -s UUID -o value "$ROOT")
mkdir -p /mnt/boot/EFI/BOOT
cp /mnt/usr/share/limine/BOOTX64.EFI /mnt/boot/EFI/BOOT/BOOTX64.EFI

{
  echo "timeout: 3"
  echo
  echo "/Artix Linux"
  echo "    protocol: linux"
  echo "    path: boot():/vmlinuz-linux"
  echo "    cmdline: root=UUID=${ROOT_UUID} rw"
  [[ $WITH_UCODE -eq 1 ]] && echo "    module_path: boot():/intel-ucode.img"
  echo "    module_path: boot():/initramfs-linux.img"
} > /mnt/boot/limine.conf

# Keep the EFI binary in sync when the limine package updates
mkdir -p /mnt/etc/pacman.d/hooks
cat > /mnt/etc/pacman.d/hooks/limine.hook <<'EOF'
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = limine

[Action]
Description = Deploying Limine EFI binary
When = PostTransaction
Exec = /usr/bin/cp /usr/share/limine/BOOTX64.EFI /boot/EFI/BOOT/BOOTX64.EFI
EOF

# ----------------------------- WIFI (iwd + connman) -------------------------
# connman handles DHCP/DNS itself; iwd only does the wifi association.
# (Leave iwd's EnableNetworkConfiguration off to avoid two DHCP clients.)
mkdir -p /mnt/etc/iwd
cat > /mnt/etc/iwd/main.conf <<'EOF'
[General]
EnableNetworkConfiguration=false
EOF

# Tell connman to prefer wifi/ethernet and ignore nothing else special.
mkdir -p /mnt/etc/connman
cat > /mnt/etc/connman/main.conf <<'EOF'
[General]
PreferredTechnologies=ethernet,wifi
AllowHostnameUpdates=false
EOF

# RTL8723DE (rtw88) stability workaround
if [[ $RTW88_FIX -eq 1 ]]; then
  cat > /mnt/etc/modprobe.d/rtw88.conf <<'EOF'
options rtw88_core disable_lps_deep=y
options rtw88_pci disable_aspm=y
EOF
fi

# ----------------------------- CHROOT SETUP ---------------------------------
cat > /mnt/chroot-setup.sh <<'CHROOT'
set -euo pipefail

ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
hwclock --systohc

sed -i "s/^#\($LOCALE UTF-8\)/\1/" /etc/locale.gen
locale-gen
echo "LANG=$LOCALE" > /etc/locale.conf
echo "KEYMAP=$KEYMAP" > /etc/vconsole.conf

echo "$HOSTNAME" > /etc/hostname
cat > /etc/hosts <<EOF
127.0.0.1   localhost
::1         localhost
127.0.1.1   $HOSTNAME.localdomain $HOSTNAME
EOF

useradd -m -G wheel -s /bin/bash "$USERNAME"
echo "$USERNAME:$PASSWORD" | chpasswd
echo "root:$PASSWORD" | chpasswd

echo '%wheel ALL=(ALL:ALL) ALL' > /etc/sudoers.d/10-wheel
chmod 440 /etc/sudoers.d/10-wheel

# runit services (the connman service dir is named connmand or connman
# depending on the package version, so detect it)
CONNMAN_SV=connmand
[[ -d /etc/runit/sv/connmand ]] || CONNMAN_SV=connman
for s in dbus elogind iwd "$CONNMAN_SV" ly; do
  [[ -d /etc/runit/sv/$s ]] || { echo "missing service: $s" >&2; exit 1; }
  ln -sf "/etc/runit/sv/$s" /etc/runit/runsvdir/default/
done
# ly runs on tty2, so free it from agetty
rm -f /etc/runit/runsvdir/default/agetty-tty2

mkinitcpio -P
CHROOT

artix-chroot /mnt env \
  TIMEZONE="$TIMEZONE" LOCALE="$LOCALE" KEYMAP="$KEYMAP" HOSTNAME="$HOSTNAME" \
  USERNAME="$USERNAME" PASSWORD="$PASSWORD" \
  bash /chroot-setup.sh
rm -f /mnt/chroot-setup.sh

# ----------------------------- DONE -----------------------------------------
umount -R /mnt
echo
echo "Install finished. Remove the USB and run: reboot"
echo "Wifi after boot (connman + iwd):"
echo "    connmanctl"
echo "      > enable wifi"
echo "      > scan wifi"
echo "      > services"
echo "      > agent on"
echo "      > connect wifi_xxxx_managed_psk"
echo "      > quit"
echo "Or check what iwd sees: iwctl station wlan0 get-networks"
