#!/bin/bash
# =============================================================================
# artix-install.sh - Automated Artix Linux base installation
#
#   * partitions + formats a disk (UEFI/GPT or BIOS/MBR, auto-detected)
#   * installs runit or s6 as init
#   * timezone, locale, hostname, root password, optional sudo user
#   * GRUB bootloader (grub-efi on UEFI, grub-pc on BIOS)
#   * connman network manager
#   * unmounts and reboots
#   * leaves /root/install-i3.sh in the new system to install i3 after reboot
#
# Run from the Artix live ISO as root, with a working internet connection:
#       bash artix-install.sh
#
# WARNING: THIS ERASES THE ENTIRE TARGET DISK.  Test in a VM first.
# =============================================================================
set -euo pipefail

# ----------------------------- CONFIGURATION ---------------------------------
# Any of these can be overridden from the environment, e.g.:
#   DISK=/dev/sda INIT=s6 HOSTNAME=box bash artix-install.sh
DISK="${DISK:-}"                    # empty = ask interactively
INIT="${INIT:-runit}"               # runit | s6
TIMEZONE="${TIMEZONE:-Asia/Kolkata}"
LOCALE="${LOCALE:-en_US.UTF-8}"
KEYMAP="${KEYMAP:-us}"
HOSTNAME="${HOSTNAME_NEW:-artix}"   # (HOSTNAME is a bash builtin, so use HOSTNAME_NEW to override)
USERNAME="${USERNAME_NEW:-}"        # optional regular user (recommended for X/i3); empty = skip
SWAP_SIZE_GIB="${SWAP_SIZE_GIB:-4}" # 0 = no swap partition
KERNEL="${KERNEL:-linux}"           # linux | linux-lts | linux-zen
EFI_SIZE_MIB=512
# -----------------------------------------------------------------------------

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m  %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# ------------------------------ PRE-FLIGHT -----------------------------------
[ "$(id -u)" -eq 0 ] || die "Run as root."
case "$INIT" in runit|s6) ;; *) die "INIT must be 'runit' or 's6'." ;; esac
for c in parted mkfs.ext4 mkfs.fat basestrap fstabgen artix-chroot lsblk; do
    command -v "$c" >/dev/null 2>&1 || die "Missing required tool: $c (are you on the Artix live ISO?)"
done

if [ -d /sys/firmware/efi/efivars ]; then
    FIRMWARE=uefi
else
    FIRMWARE=bios
fi
info "Firmware detected: ${FIRMWARE^^}"

info "Checking network..."
ping -c1 -W3 artixlinux.org >/dev/null 2>&1 || die "No internet. Connect first (e.g. 'connmanctl' or plug in ethernet)."

# ------------------------------ DISK CHOICE ----------------------------------
if [ -z "$DISK" ]; then
    lsblk -dpno NAME,SIZE,MODEL,TYPE | grep -w disk || true
    printf '\nTarget disk (e.g. /dev/sda or /dev/nvme0n1): '
    read -r DISK
fi
[ -b "$DISK" ] || die "$DISK is not a block device."

part() {   # part <number> -> partition device path (handles nvme/mmcblk 'p' suffix)
    case "$DISK" in
        *[0-9]) echo "${DISK}p$1" ;;
        *)      echo "${DISK}$1" ;;
    esac
}

# ------------------------------ CREDENTIALS ----------------------------------
read_password() {  # read_password <prompt> -> sets REPLY_PW
    local p1 p2
    while :; do
        printf '%s: ' "$1"; read -rs p1; echo
        printf 'Confirm: ';  read -rs p2; echo
        [ -n "$p1" ] && [ "$p1" = "$p2" ] && { REPLY_PW="$p1"; return; }
        warn "Passwords empty or do not match, try again."
    done
}
read_password "Root password";            ROOT_PW="$REPLY_PW"
USER_PW=""
if [ -n "$USERNAME" ]; then
    read_password "Password for user '$USERNAME'"; USER_PW="$REPLY_PW"
fi

# ------------------------------- CONFIRM -------------------------------------
echo
lsblk "$DISK"
echo
warn "ALL DATA ON $DISK WILL BE DESTROYED."
cat <<EOF
  Disk:      $DISK
  Firmware:  $FIRMWARE
  Init:      $INIT
  Kernel:    $KERNEL
  Hostname:  $HOSTNAME
  Timezone:  $TIMEZONE
  Locale:    $LOCALE
  User:      ${USERNAME:-<none>}
  Swap:      ${SWAP_SIZE_GIB} GiB
EOF
printf "\nType the disk path (%s) to continue: " "$DISK"
read -r answer
[ "$answer" = "$DISK" ] || die "Aborted."

# ---------------------- PARTITION + FORMAT -----------------------------------
info "Unmounting anything left over and wiping signatures..."
umount -R /mnt 2>/dev/null || true
swapoff -a 2>/dev/null || true
wipefs -af "$DISK"

info "Partitioning $DISK..."
N=1
START="1MiB"
if [ "$FIRMWARE" = uefi ]; then
    parted -s "$DISK" mklabel gpt
    END="$((EFI_SIZE_MIB + 1))MiB"
    parted -s "$DISK" mkpart ESP fat32 "$START" "$END"
    parted -s "$DISK" set "$N" esp on
    EFI_PART="$(part $N)"
    N=$((N + 1)); START="$END"
else
    parted -s "$DISK" mklabel msdos
fi

SWAP_PART=""
if [ "$SWAP_SIZE_GIB" -gt 0 ]; then
    # START is in MiB at this point ("1MiB" or "513MiB"); strip the unit
    START_NUM="${START%MiB}"
    END="$((START_NUM + SWAP_SIZE_GIB * 1024))MiB"
    parted -s "$DISK" mkpart swap linux-swap "$START" "$END"
    SWAP_PART="$(part $N)"
    N=$((N + 1)); START="$END"
fi

parted -s "$DISK" mkpart root ext4 "$START" 100%
ROOT_PART="$(part $N)"
[ "$FIRMWARE" = bios ] && parted -s "$DISK" set "$N" boot on

partprobe "$DISK" || true
udevadm settle || true
sleep 2

info "Formatting..."
[ "$FIRMWARE" = uefi ] && mkfs.fat -F32 -n ESP "$EFI_PART"
[ -n "$SWAP_PART" ] && mkswap -L swap "$SWAP_PART"
mkfs.ext4 -F -L artixroot "$ROOT_PART"

info "Mounting..."
mount "$ROOT_PART" /mnt
if [ "$FIRMWARE" = uefi ]; then
    mkdir -p /mnt/boot/efi
    mount "$EFI_PART" /mnt/boot/efi
fi
[ -n "$SWAP_PART" ] && swapon "$SWAP_PART"

# ---------------------------- BASE INSTALL -----------------------------------
PKGS="base base-devel $KERNEL ${KERNEL}-headers linux-firmware nano grub connman"
PKGS="$PKGS dbus-$INIT elogind-$INIT connman-$INIT"
case "$INIT" in
    runit) PKGS="$PKGS runit" ;;
    s6)    PKGS="$PKGS s6-base" ;;
esac
[ "$FIRMWARE" = uefi ] && PKGS="$PKGS efibootmgr"
if grep -qi 'GenuineIntel' /proc/cpuinfo; then PKGS="$PKGS intel-ucode"; fi
if grep -qi 'AuthenticAMD' /proc/cpuinfo; then PKGS="$PKGS amd-ucode";  fi

info "Running basestrap (this takes a while)..."
# shellcheck disable=SC2086
basestrap /mnt $PKGS

info "Generating fstab..."
fstabgen -U /mnt >> /mnt/etc/fstab

# ------------------------- CHROOT CONFIGURATION ------------------------------
info "Preparing chroot script..."
ENVFILE=/mnt/root/install.env
umask 077
{
    printf 'INIT=%q\n'      "$INIT"
    printf 'FIRMWARE=%q\n'  "$FIRMWARE"
    printf 'DISK=%q\n'      "$DISK"
    printf 'TIMEZONE=%q\n'  "$TIMEZONE"
    printf 'LOCALE=%q\n'    "$LOCALE"
    printf 'KEYMAP=%q\n'    "$KEYMAP"
    printf 'HOST=%q\n'      "$HOSTNAME"
    printf 'USERNAME=%q\n'  "$USERNAME"
    printf 'ROOT_PW=%q\n'   "$ROOT_PW"
    printf 'USER_PW=%q\n'   "$USER_PW"
} > "$ENVFILE"
umask 022

cat > /mnt/root/chroot-setup.sh <<'CHROOT_EOF'
#!/bin/bash
set -euo pipefail
. /root/install.env

enable_service() {
    case "$INIT" in
        runit) ln -sf "/etc/runit/sv/$1" /etc/runit/runsvdir/default/ ;;
        s6)    touch "/etc/s6/adminsv/default/contents.d/$1" ;;
    esac
}

echo "==> Timezone"
ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
hwclock --systohc

echo "==> Locale"
sed -i "s/^#\(${LOCALE}\b.*\)/\1/" /etc/locale.gen
locale-gen
echo "LANG=$LOCALE" > /etc/locale.conf
echo "KEYMAP=$KEYMAP" > /etc/vconsole.conf

echo "==> Hostname"
echo "$HOST" > /etc/hostname
cat > /etc/hosts <<EOF
127.0.0.1   localhost
::1         localhost
127.0.1.1   $HOST.localdomain $HOST
EOF

echo "==> Root password"
echo "root:$ROOT_PW" | chpasswd

if [ -n "$USERNAME" ]; then
    echo "==> Creating user $USERNAME"
    useradd -m -G wheel,audio,video,storage -s /bin/bash "$USERNAME"
    echo "$USERNAME:$USER_PW" | chpasswd
    sed -i 's/^# \(%wheel ALL=(ALL:ALL) ALL\)/\1/' /etc/sudoers
fi

echo "==> Bootloader (GRUB, $FIRMWARE)"
if [ "$FIRMWARE" = uefi ]; then
    grub-install --target=x86_64-efi --efi-directory=/boot/efi \
                 --bootloader-id=Artix --recheck
else
    grub-install --target=i386-pc --recheck "$DISK"
fi
grub-mkconfig -o /boot/grub/grub.cfg

echo "==> Enabling services ($INIT): dbus, elogind, connmand"
enable_service dbus
enable_service elogind
enable_service connmand
if [ "$INIT" = s6 ]; then
    s6-db-reload || echo "!! s6-db-reload failed; run it manually after first boot."
fi

# Remove secrets
rm -f /root/install.env /root/chroot-setup.sh
CHROOT_EOF
chmod 700 /mnt/root/chroot-setup.sh

# --------------------- POST-REBOOT i3 INSTALL SCRIPT -------------------------
cat > /mnt/root/install-i3.sh <<I3_EOF
#!/bin/bash
# Run this as root AFTER the first reboot (needs a working network).
set -euo pipefail
USERNAME="$USERNAME"

pacman -Syu --noconfirm
pacman -S --noconfirm --needed \\
    xorg-server xorg-xinit xorg-xrandr \\
    i3-wm i3status i3lock dmenu xterm \\
    ttf-dejavu

if [ -n "\$USERNAME" ] && id "\$USERNAME" >/dev/null 2>&1; then
    HOME_DIR="\$(getent passwd "\$USERNAME" | cut -d: -f6)"
    echo "exec i3" > "\$HOME_DIR/.xinitrc"
    chown "\$USERNAME":"\$USERNAME" "\$HOME_DIR/.xinitrc"
    echo "Done. Log in as \$USERNAME and run: startx"
else
    echo "i3 installed. Create a regular user, put 'exec i3' in ~/.xinitrc, then run: startx"
fi
I3_EOF
chmod 700 /mnt/root/install-i3.sh

info "Entering chroot..."
artix-chroot /mnt /bin/bash /root/chroot-setup.sh

# ------------------------- UNMOUNT + REBOOT ----------------------------------
info "Left chroot. Unmounting..."
sync
umount -R /mnt
[ -n "$SWAP_PART" ] && swapoff "$SWAP_PART" || true

cat <<EOF

Installation complete.

After reboot:
  1. Log in (root, or '${USERNAME:-your user}').
  2. Make sure you have network:
       ethernet -> connman handles it automatically
       wifi     -> connmanctl  (enable wifi / scan wifi / agent on /
                                services / connect wifi_xxx)
  3. Install i3:   sudo /root/install-i3.sh   (or run as root)
EOF
printf '\nReboot now? [Y/n] '
read -r r
case "${r:-Y}" in
    n|N) info "Not rebooting. Run 'reboot' when ready." ;;
    *)   reboot ;;
esac
