#!/bin/bash
# =============================================================================
# artix-install.sh - barebones Artix: runit + Limine + ly + i3 (Intel, real HW)
#
#   * auto-detects UEFI (GPT) or BIOS (MBR), partitions + formats the disk
#   * runit init, elogind, dbus
#   * Limine bootloader
#   * connman + iwd for ethernet and Wi-Fi
#   * ly display manager, i3 window manager, xterm
#   * user 'lua' with sudo (wheel), nano as the editor
#
# Run from the Artix live ISO as root, with internet:   bash artix-install.sh
# WARNING: THIS ERASES THE ENTIRE TARGET DISK.
# =============================================================================
set -euo pipefail

# ----------------------------- CONFIGURATION ---------------------------------
DISK="${DISK:-}"                       # empty = ask interactively
TIMEZONE="${TIMEZONE:-Asia/Kolkata}"
LOCALE="${LOCALE:-en_US.UTF-8}"
KEYMAP="${KEYMAP:-us}"
HOSTNAME_NEW="${HOSTNAME_NEW:-artix}"
USERNAME="lua"
USER_PASSWORD="31234"                  # plaintext on purpose; change after first login (passwd)
SWAP_SIZE_GIB="${SWAP_SIZE_GIB:-4}"    # 0 = no swap
EFI_SIZE_MIB=1024                      # ESP is mounted at /boot (kernels live on it)
# -----------------------------------------------------------------------------

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m  %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# ------------------------------ PRE-FLIGHT -----------------------------------
[ "$(id -u)" -eq 0 ] || die "Run as root."
for c in parted mkfs.ext4 mkfs.fat basestrap fstabgen artix-chroot lsblk blkid; do
    command -v "$c" >/dev/null 2>&1 || die "Missing tool: $c (are you on the Artix live ISO?)"
done

if [ -d /sys/firmware/efi/efivars ]; then FIRMWARE=uefi; else FIRMWARE=bios; fi
info "Firmware detected: ${FIRMWARE^^}"

info "Checking network..."
ping -c1 -W3 artixlinux.org >/dev/null 2>&1 || die "No internet. Connect first."

# ------------------------------ DISK CHOICE ----------------------------------
if [ -z "$DISK" ]; then
    lsblk -dpno NAME,SIZE,MODEL,TYPE | grep -w disk || true
    printf '\nTarget disk (e.g. /dev/sda or /dev/nvme0n1): '
    read -r DISK
fi
[ -b "$DISK" ] || die "$DISK is not a block device."

part() { case "$DISK" in *[0-9]) echo "${DISK}p$1" ;; *) echo "${DISK}$1" ;; esac; }

# ------------------------------ ROOT PASSWORD --------------------------------
while :; do
    printf 'Root password: ';  read -rs ROOT_PW; echo
    printf 'Confirm: ';        read -rs ROOT_PW2; echo
    [ -n "$ROOT_PW" ] && [ "$ROOT_PW" = "$ROOT_PW2" ] && break
    warn "Empty or mismatched, try again."
done

# ------------------------------- CONFIRM -------------------------------------
echo; lsblk "$DISK"; echo
warn "ALL DATA ON $DISK WILL BE DESTROYED."
cat <<EOF
  Disk:      $DISK ($FIRMWARE)
  Hostname:  $HOSTNAME_NEW
  Timezone:  $TIMEZONE   Locale: $LOCALE
  User:      $USERNAME (sudo)
  Swap:      ${SWAP_SIZE_GIB} GiB
EOF
printf "\nType the disk path (%s) to continue: " "$DISK"
read -r answer
[ "$answer" = "$DISK" ] || die "Aborted."

# ---------------------- PARTITION + FORMAT -----------------------------------
info "Wiping $DISK..."
umount -R /mnt 2>/dev/null || true
swapoff -a 2>/dev/null || true
wipefs -af "$DISK"

info "Partitioning..."
N=1; START="1MiB"
if [ "$FIRMWARE" = uefi ]; then
    parted -s "$DISK" mklabel gpt
    END="$((EFI_SIZE_MIB + 1))MiB"
    parted -s "$DISK" mkpart ESP fat32 "$START" "$END"
    parted -s "$DISK" set "$N" esp on
    EFI_PART="$(part $N)"; N=$((N + 1)); START="$END"
else
    parted -s "$DISK" mklabel msdos
fi

SWAP_PART=""
if [ "$SWAP_SIZE_GIB" -gt 0 ]; then
    END="$(( ${START%MiB} + SWAP_SIZE_GIB * 1024 ))MiB"
    parted -s "$DISK" mkpart swap linux-swap "$START" "$END"
    SWAP_PART="$(part $N)"; N=$((N + 1)); START="$END"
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
    mkdir -p /mnt/boot
    mount "$EFI_PART" /mnt/boot
fi
[ -n "$SWAP_PART" ] && swapon "$SWAP_PART"

# ---------------------------- PACKAGES ---------------------------------------
# Full firmware set: covers Wi-Fi chips from any vendor (Intel, Realtek, Atheros, MediaTek, ...).
# Once you know your exact chip you can swap this for a smaller split package.
FW_PKG="linux-firmware"

PKGS=(
    base linux "$FW_PKG" intel-ucode          # system, kernel, firmware, microcode
    runit elogind-runit dbus-runit            # init + session/seat management
    limine                                    # bootloader
    sudo nano                                 # sudo + editor
    connman connman-runit iwd iwd-runit       # networking (ethernet + Wi-Fi)
    xorg-server mesa i3-wm i3status dmenu     # X, Intel GL, WM, status bar, launcher
    xterm ttf-dejavu                          # terminal, a font
    ly ly-runit                               # display manager
)
info "Installing ${#PKGS[@]} top-level packages (dependencies are pulled automatically)..."
basestrap /mnt "${PKGS[@]}"

info "Generating fstab..."
fstabgen -U /mnt >> /mnt/etc/fstab

# ------------------------- CHROOT CONFIGURATION ------------------------------
ROOT_UUID="$(blkid -s UUID -o value "$ROOT_PART")"
ENVFILE=/mnt/root/install.env
umask 077
{
    printf 'FIRMWARE=%q\n'  "$FIRMWARE"
    printf 'DISK=%q\n'      "$DISK"
    printf 'ROOT_UUID=%q\n' "$ROOT_UUID"
    printf 'TIMEZONE=%q\n'  "$TIMEZONE"
    printf 'LOCALE=%q\n'    "$LOCALE"
    printf 'KEYMAP=%q\n'    "$KEYMAP"
    printf 'HOST=%q\n'      "$HOSTNAME_NEW"
    printf 'USERNAME=%q\n'  "$USERNAME"
    printf 'ROOT_PW=%q\n'   "$ROOT_PW"
    printf 'USER_PW=%q\n'   "$USER_PASSWORD"
} > "$ENVFILE"
umask 022

cat > /mnt/root/chroot-setup.sh <<'CHROOT_EOF'
#!/bin/bash
set -euo pipefail
. /root/install.env

enable() { ln -sf "/etc/runit/sv/$1" /etc/runit/runsvdir/default/; }

echo "==> Timezone / locale / hostname"
ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
hwclock --systohc
sed -i "s/^#\(${LOCALE}\b.*\)/\1/" /etc/locale.gen
locale-gen
echo "LANG=$LOCALE"   > /etc/locale.conf
echo "KEYMAP=$KEYMAP" > /etc/vconsole.conf
echo "$HOST" > /etc/hostname
printf '127.0.0.1\tlocalhost\n::1\t\tlocalhost\n127.0.1.1\t%s.localdomain %s\n' "$HOST" "$HOST" > /etc/hosts

echo "==> nano as default editor"
printf 'export EDITOR=nano\nexport VISUAL=nano\n' > /etc/profile.d/editor.sh

echo "==> Users"
echo "root:$ROOT_PW" | chpasswd
useradd -m -G wheel -s /bin/bash "$USERNAME"
echo "$USERNAME:$USER_PW" | chpasswd
echo '%wheel ALL=(ALL:ALL) ALL' > /etc/sudoers.d/10-wheel
chmod 440 /etc/sudoers.d/10-wheel

echo "==> i3 config for $USERNAME (drops startup lines for dex/xss-lock/nm-applet, xterm with a real font)"
if [ -f /etc/i3/config ]; then
    install -d -o "$USERNAME" -g "$USERNAME" "/home/$USERNAME/.config/i3"
    sed -e '/dex --autostart/d' \
        -e '/xss-lock/d' \
        -e '/nm-applet/d' \
        -e 's|exec i3-sensible-terminal|exec xterm -fa "DejaVu Sans Mono" -fs 11|' \
        /etc/i3/config > "/home/$USERNAME/.config/i3/config"
    chown "$USERNAME:$USERNAME" "/home/$USERNAME/.config/i3/config"
fi

echo "==> Limine ($FIRMWARE)"
if [ "$FIRMWARE" = uefi ]; then
    # ESP is mounted at /boot: kernel, initramfs, limine.conf and the EFI binary all live on it.
    # Booted via the fallback path EFI/BOOT/BOOTX64.EFI (no efibootmgr needed).
    KPREFIX=""
    CONF=/boot/limine.conf
    mkdir -p /boot/EFI/BOOT
    cp /usr/share/limine/BOOTX64.EFI /boot/EFI/BOOT/BOOTX64.EFI
    HOOK_EXEC="/usr/bin/cp /usr/share/limine/BOOTX64.EFI /boot/EFI/BOOT/BOOTX64.EFI"
else
    KPREFIX="/boot"
    CONF=/boot/limine/limine.conf
    mkdir -p /boot/limine
    cp /usr/share/limine/limine-bios.sys /boot/limine/
    limine bios-install "$DISK"
    HOOK_EXEC="/bin/sh -c 'cp /usr/share/limine/limine-bios.sys /boot/limine/ && limine bios-install $DISK'"
fi

cat > "$CONF" <<EOF
timeout: 3

/Artix Linux
    protocol: linux
    path: boot():${KPREFIX}/vmlinuz-linux
    cmdline: root=UUID=${ROOT_UUID} rw quiet
    module_path: boot():${KPREFIX}/intel-ucode.img
    module_path: boot():${KPREFIX}/initramfs-linux.img

/Artix Linux (fallback initramfs)
    protocol: linux
    path: boot():${KPREFIX}/vmlinuz-linux
    cmdline: root=UUID=${ROOT_UUID} rw
    module_path: boot():${KPREFIX}/intel-ucode.img
    module_path: boot():${KPREFIX}/initramfs-linux-fallback.img
EOF

mkdir -p /etc/pacman.d/hooks
cat > /etc/pacman.d/hooks/limine.hook <<EOF
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = limine

[Action]
Description = Deploying Limine after upgrade...
When = PostTransaction
Exec = ${HOOK_EXEC}
EOF

echo "==> Services: dbus elogind iwd connmand ly"
enable dbus
enable elogind
enable iwd
enable connmand
enable ly
# ly runs on tty2, so the getty on tty2 must go (tty1 stays as a text-mode fallback)
rm -f /etc/runit/runsvdir/default/agetty-tty2

# connman must be told to use iwd for Wi-Fi instead of wpa_supplicant
RUNF=/etc/runit/sv/connmand/run
if [ -f "$RUNF" ] && ! grep -q -- '--wifi=iwd_agent' "$RUNF"; then
    sed -i 's/\(connmand\) -n/\1 -n --wifi=iwd_agent/' "$RUNF"
fi
if ! grep -q -- '--wifi=iwd_agent' "$RUNF" 2>/dev/null; then
    echo "!! Could not patch $RUNF automatically."
    echo "!! Add '--wifi=iwd_agent' to the connmand command in that file by hand for Wi-Fi."
fi

rm -f /root/install.env /root/chroot-setup.sh
CHROOT_EOF
chmod 700 /mnt/root/chroot-setup.sh

info "Entering chroot..."
artix-chroot /mnt /bin/bash /root/chroot-setup.sh

# ------------------------- UNMOUNT + REBOOT ----------------------------------
info "Unmounting..."
sync
umount -R /mnt
[ -n "$SWAP_PART" ] && swapoff "$SWAP_PART" || true

cat <<EOF

Installation complete.  After reboot, ly appears on tty2: log in as '$USERNAME'
and pick i3.  Wi-Fi: run 'connmanctl' then:  agent on / scan wifi / services / connect wifi_...
Mod+Enter = terminal.  Change the password with 'passwd'.
EOF
printf '\nReboot now? [Y/n] '
read -r r
case "${r:-Y}" in n|N) info "Not rebooting." ;; *) reboot ;; esac
