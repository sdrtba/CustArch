#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

HOSTNAME="${INSTALL_HOSTNAME:-archlinux}"
TIMEZONE="${INSTALL_TIMEZONE:-Europe/Samara}"
LOCALE="${INSTALL_LOCALE:-en_US.UTF-8}"
KEYMAP="${INSTALL_KEYMAP:-us}"
MOUNTPOINT="${INSTALL_MOUNTPOINT:-/mnt}"

DISK="${INSTALL_DISK:-}"
ESP="${INSTALL_ESP:-}"
ROOT_PARTITION="${INSTALL_ROOT_PARTITION:-}"
ROOT_UUID="${INSTALL_ROOT_UUID:-}"
USERNAME="${INSTALL_USERNAME:-}"
USER_PASSWORD=""
ROOT_PASSWORD=""

log() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

require_file() {
    [[ -f "$1" ]] || die "Required file does not exist: $1"
}

ensure_mkinitcpio_module() {
    local module="$1"
    local config="/etc/mkinitcpio.conf"

    require_file "$config"
    if grep -Eq "^[[:space:]]*MODULES=\\([^#]*\\b${module}\\b" "$config"; then
        return 0
    fi
    if grep -Eq '^[[:space:]]*MODULES=\(' "$config"; then
        sed -i -E "/^[[:space:]]*MODULES=\\(/ s/\\(([^)]*)\\)/(\\1 ${module})/" "$config"
    else
        printf 'MODULES=(%s)\n' "$module" >> "$config"
    fi
}

sign_efi_file() {
    local file="$1"
    [[ -f "$file" ]] || die "EFI file was not generated: $file"
    sbctl sign -s "$file"
}

read_value() {
    local prompt="$1" value
    printf '%s: ' "$prompt" >/dev/tty
    read -r value </dev/tty
    printf '%s\n' "$value"
}

read_password() {
    local prompt="$1" first second

    while true; do
        printf '%s: ' "$prompt" >/dev/tty
        IFS= read -rs first </dev/tty
        printf '\n%s again: ' "$prompt" >/dev/tty
        IFS= read -rs second </dev/tty
        printf '\n' >/dev/tty

        [[ -n "$first" ]] || { printf 'Password cannot be empty.\n' >&2; continue; }
        [[ "$first" == "$second" ]] || { printf 'Passwords do not match.\n' >&2; continue; }
        printf '%s\n' "$first"
        return
    done
}

load_vars() {
    lsblk -o NAME,PATH,SIZE,TYPE,FSTYPE,PARTTYPE,MOUNTPOINTS
    if [[ -z "$DISK" && -z "$ESP" && -z "$ROOT_PARTITION" ]]; then
        DISK="$(read_value "Whole disk to erase and partition (leave empty to use existing partitions)")"
    fi
    if [[ -z "$DISK" ]]; then
        [[ -n "$ESP" ]] || ESP="$(read_value "EFI partition (for example /dev/nvme0n1p1)")"
        [[ -n "$ROOT_PARTITION" ]] || ROOT_PARTITION="$(read_value "Partition for Arch (it will be formatted)")"
    fi
    [[ -n "$USERNAME" ]] || USERNAME="$(read_value "Username")"
    USER_PASSWORD="$(read_password "Password for $USERNAME")"
    ROOT_PASSWORD="$(read_password "Password for root")"

    : "${USERNAME:?Set USERNAME}"
    : "${USER_PASSWORD:?Set USER_PASSWORD}"
    : "${ROOT_PASSWORD:?Set ROOT_PASSWORD}"
}

check_live_environment() {
    log "1/7 Checking Arch ISO, UEFI, network and configuration"
    (( EUID == 0 )) || die "Run as root"
    [[ -d /run/archiso ]] || die "Run this script from the Arch Linux ISO"
    [[ -d /sys/firmware/efi/efivars ]] || die "Boot the ISO in UEFI mode"
    [[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "Invalid USERNAME: $USERNAME"
    if [[ -n "$DISK" ]]; then
        [[ -b "$DISK" ]] || die "Disk does not exist: $DISK"
        [[ "$(lsblk -dn -o TYPE -- "$DISK")" == disk ]] || die "Not a whole disk: $DISK"
        command -v sgdisk >/dev/null || die "sgdisk is required for automatic partitioning"
        command -v partprobe >/dev/null || die "partprobe is required for automatic partitioning"
        ping -c 1 -W 5 archlinux.org >/dev/null || die "Network is unavailable"
        timedatectl set-ntp true
        return
    fi
    [[ -b "$ESP" ]] || die "EFI partition does not exist: $ESP"
    [[ -b "$ROOT_PARTITION" ]] || die "Root partition does not exist: $ROOT_PARTITION"
    [[ "$ESP" != "$ROOT_PARTITION" ]] || die "EFI and root must be different partitions"
    [[ "$(lsblk -dn -o TYPE -- "$ESP")" == part ]] || die "Not a partition: $ESP"
    [[ "$(lsblk -dn -o TYPE -- "$ROOT_PARTITION")" == part ]] || die "Not a partition: $ROOT_PARTITION"
    [[ "$(lsblk -dn -o PARTTYPE -- "$ESP")" == c12a7328-f81f-11d2-ba4b-00a0c93ec93b ]] || \
        die "Partition is not marked as EFI System: $ESP"
    ESP_FSTYPE="$(lsblk -dn -o FSTYPE -- "$ESP")"
    [[ -z "$ESP_FSTYPE" || "$ESP_FSTYPE" == vfat ]] || \
        die "EFI partition must be empty or use FAT32 (vfat): $ESP"
    ping -c 1 -W 5 archlinux.org >/dev/null || die "Network is unavailable"
    timedatectl set-ntp true
}

confirm_partitions() {
    if [[ -n "$DISK" ]]; then
        lsblk -o NAME,PATH,SIZE,TYPE,FSTYPE,MOUNTPOINTS "$DISK"
        printf '\nALL data and partition tables on %s will be erased.\n' "$DISK"
        printf 'Type exactly ERASE %s: ' "$DISK" >/dev/tty
        read -r answer </dev/tty
        [[ "$answer" == "ERASE $DISK" ]] || die "Installation cancelled"
        return
    fi
    lsblk -o NAME,PATH,SIZE,TYPE,FSTYPE,MOUNTPOINTS "$ESP" "$ROOT_PARTITION"
    printf '\n%s will be formatted as Btrfs.\n' "$ROOT_PARTITION"
    if [[ -z "$ESP_FSTYPE" ]]; then
        printf '%s is empty and will be formatted as FAT32.\n' "$ESP"
    else
        printf '%s already contains FAT32 and will NOT be formatted.\n' "$ESP"
    fi
    printf 'Type exactly FORMAT %s: ' "$ROOT_PARTITION" >/dev/tty
    read -r answer </dev/tty
    [[ "$answer" == "FORMAT $ROOT_PARTITION" ]] || die "Installation cancelled"
}

partition_disk() {
    local part
    [[ -n "$DISK" ]] || return 0

    log "2/7 Partitioning $DISK"
    swapoff -a || true
    while IFS= read -r part; do
        [[ "$part" == "$DISK" ]] || umount "$part" 2>/dev/null || true
    done < <(lsblk -lnpo NAME "$DISK")

    sgdisk --zap-all "$DISK"
    sgdisk --new=1:1MiB:+1GiB --typecode=1:ef00 --change-name=1:EFI "$DISK"
    sgdisk --new=2:0:0 --typecode=2:8300 --change-name=2:ARCH "$DISK"
    partprobe "$DISK"
    udevadm settle

    ESP="$(lsblk -nrpo NAME,PARTN "$DISK" | awk '$2 == 1 { print $1; exit }')"
    ROOT_PARTITION="$(lsblk -nrpo NAME,PARTN "$DISK" | awk '$2 == 2 { print $1; exit }')"
    [[ -b "$ESP" && -b "$ROOT_PARTITION" ]] || die "Could not locate newly created partitions"
    ESP_FSTYPE=""
}

format_and_mount() {
    log "2/7 Creating and mounting filesystems"
    swapoff -a || true
    umount -R "$MOUNTPOINT" 2>/dev/null || true
    umount "$ROOT_PARTITION" 2>/dev/null || true
    umount "$ESP" 2>/dev/null || true
    if [[ -z "$ESP_FSTYPE" ]]; then
        mkfs.fat -F 32 -n EFI "$ESP"
    fi
    mkfs.btrfs -f -L ARCH "$ROOT_PARTITION"

    mount "$ROOT_PARTITION" "$MOUNTPOINT"
    btrfs subvolume create "$MOUNTPOINT/@"
    btrfs subvolume create "$MOUNTPOINT/@home"
    btrfs subvolume create "$MOUNTPOINT/@log"
    btrfs subvolume create "$MOUNTPOINT/@pkg"
    umount "$MOUNTPOINT"

    mount -o noatime,compress=zstd,subvol=@ "$ROOT_PARTITION" "$MOUNTPOINT"
    mkdir -p "$MOUNTPOINT"/{boot,home,var/log,var/cache/pacman/pkg}
    mount -o noatime,compress=zstd,subvol=@home "$ROOT_PARTITION" "$MOUNTPOINT/home"
    mount -o noatime,compress=zstd,subvol=@log "$ROOT_PARTITION" "$MOUNTPOINT/var/log"
    mount -o noatime,compress=zstd,subvol=@pkg "$ROOT_PARTITION" "$MOUNTPOINT/var/cache/pacman/pkg"
    mount "$ESP" "$MOUNTPOINT/boot"
}

install_base_system() {
    log "3/7 Installing the base system and GNOME"
    pacstrap -K "$MOUNTPOINT" \
        base linux linux-firmware linux-headers btrfs-progs \
        networkmanager sudo vim nano git curl wget rsync openssh \
        pipewire pipewire-alsa pipewire-pulse wireplumber \
        bluez bluez-utils ufw zram-generator reflector pacman-contrib \
        power-profiles-daemon \
        gnome gdm firefox \
        mesa vulkan-radeon \
        sbctl
    genfstab -U "$MOUNTPOINT" > "$MOUNTPOINT/etc/fstab"
}

copy_installer_into_target() {
    log "4/7 Copying the fixed configuration into the installed system"
    install -m 0700 "$SCRIPT_DIR/install.sh" "$MOUNTPOINT/root/install.sh"
}

configure_target_system() {
    log "5/7 Configuring locale, users and services"
    local root_uuid
    root_uuid="$(blkid -s UUID -o value "$ROOT_PARTITION")"
    [[ -n "$root_uuid" ]] || die "Could not determine the root filesystem UUID"

    printf '%s\n%s\n' "$ROOT_PASSWORD" "$USER_PASSWORD" | \
        arch-chroot "$MOUNTPOINT" /usr/bin/env \
            "INSTALL_USERNAME=$USERNAME" \
            "INSTALL_HOSTNAME=$HOSTNAME" \
            "INSTALL_TIMEZONE=$TIMEZONE" \
            "INSTALL_LOCALE=$LOCALE" \
            "INSTALL_KEYMAP=$KEYMAP" \
            "INSTALL_ROOT_UUID=$root_uuid" \
            /root/install.sh --chroot
    unset USER_PASSWORD ROOT_PASSWORD
}

finish_installation() {
    log "7/7 Installation finished"
    rm -f "$MOUNTPOINT/root/install.sh"
    sync
    printf '\nArch Linux with GNOME is installed on %s.\n' "$ROOT_PARTITION"
    printf 'Review Secure Boot messages above, then run: umount -R %s && reboot\n' "$MOUNTPOINT"
}

configure_chroot() {
    : "${USERNAME:?USERNAME was not passed to chroot}"
    : "${ROOT_UUID:?ROOT_UUID was not passed to chroot}"
    IFS= read -r ROOT_PASSWORD
    IFS= read -r USER_PASSWORD
    [[ -n "$ROOT_PASSWORD" && -n "$USER_PASSWORD" ]] || die "Passwords were not passed to chroot"

    ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
    hwclock --systohc
    sed -i \
        -e 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' \
        -e 's/^#ru_RU.UTF-8 UTF-8/ru_RU.UTF-8 UTF-8/' \
        -e "s/^#${LOCALE} /${LOCALE} /" \
        /etc/locale.gen
    locale-gen
    printf 'LANG=%s\n' "$LOCALE" > /etc/locale.conf
    printf 'KEYMAP=%s\n' "$KEYMAP" > /etc/vconsole.conf
    printf '%s\n' "$HOSTNAME" > /etc/hostname
    printf '127.0.0.1 localhost\n::1 localhost\n127.0.1.1 %s.localdomain %s\n' "$HOSTNAME" "$HOSTNAME" > /etc/hosts

    useradd -m -G wheel -s /bin/bash "$USERNAME"
    printf '%s:%s\n' root "$ROOT_PASSWORD" | chpasswd
    printf '%s:%s\n' "$USERNAME" "$USER_PASSWORD" | chpasswd
    unset USER_PASSWORD ROOT_PASSWORD
    printf '%%wheel ALL=(ALL:ALL) ALL\n' > /etc/sudoers.d/10-wheel
    chmod 0440 /etc/sudoers.d/10-wheel

    cat > /etc/systemd/zram-generator.conf <<'EOF'
[zram0]
zram-size = ram / 2
compression-algorithm = zstd
swap-priority = 100
EOF

    require_file /etc/pacman.conf
    sed -i -E \
        -e 's/^#Color$/Color/' \
        -e 's/^#ParallelDownloads/ParallelDownloads/' \
        -e '/^#\[multilib\]/,/^$/ s/^#//' \
        /etc/pacman.conf
    grep -qxF 'ILoveCandy' /etc/pacman.conf || sed -i '/^Color$/a ILoveCandy' /etc/pacman.conf

    mkdir -p /etc/pacman.d/hooks
    cat > /etc/pacman.d/hooks/paccache.hook <<'EOF'
[Trigger]
Operation = Upgrade
Operation = Remove
Type = Package
Target = *

[Action]
Description = Removing old cached packages...
When = PostTransaction
Exec = /usr/bin/paccache -rk2
EOF

    reflector \
        --protocol https \
        --latest 20 \
        --sort rate \
        --save /etc/pacman.d/mirrorlist
    mkdir -p /etc/xdg/reflector
    cat > /etc/xdg/reflector/reflector.conf <<'EOF'
--save /etc/pacman.d/mirrorlist
--protocol https
--latest 20
--sort rate
EOF

    systemctl enable NetworkManager gdm bluetooth power-profiles-daemon \
        ufw systemd-timesyncd reflector.timer
    ufw default deny incoming
    ufw default allow outgoing
    ufw --force enable

    log "6/7 Installing systemd-boot and configuring Secure Boot"
    bootctl --esp-path=/boot install
    mkdir -p /boot/EFI/Linux /etc/mkinitcpio.d
    printf 'root=UUID=%s rootflags=subvol=@ rw\n' "$ROOT_UUID" > /etc/kernel/cmdline
    ensure_mkinitcpio_module amdgpu
    cat > /etc/mkinitcpio.d/linux.preset <<'EOF'
ALL_config="/etc/mkinitcpio.conf"
ALL_kver="/boot/vmlinuz-linux"
PRESETS=('default' 'fallback')
default_uki="/boot/EFI/Linux/arch-linux.efi"
fallback_uki="/boot/EFI/Linux/arch-linux-fallback.efi"
fallback_options="-S autodetect"
EOF
    cat > /boot/loader/loader.conf <<'EOF'
timeout 5
console-mode max
editor no
auto-entries yes
auto-firmware yes
EOF

    mkinitcpio -P

    sbctl create-keys
    sign_efi_file /boot/EFI/systemd/systemd-bootx64.efi
    sign_efi_file /boot/EFI/BOOT/BOOTX64.EFI
    sign_efi_file /boot/EFI/Linux/arch-linux.efi
    sign_efi_file /boot/EFI/Linux/arch-linux-fallback.efi
    sign_efi_file /boot/vmlinuz-linux

    cat > /etc/pacman.d/hooks/99-secureboot-sign.hook <<'EOF'
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = linux
Target = systemd
Target = mkinitcpio

[Action]
Description = Signing EFI binaries for Secure Boot...
When = PostTransaction
Depends = sbctl
Exec = /usr/bin/sbctl sign-all
EOF

    if sbctl status | grep -q 'Setup Mode.*Enabled'; then
        sbctl enroll-keys --microsoft
    else
        printf '\nWARNING: firmware is not in Setup Mode; keys were created but not enrolled.\n' >&2
        printf 'Put firmware into Setup Mode and run: sudo sbctl enroll-keys --microsoft\n' >&2
    fi
    sbctl status || true
}

main() {
    if [[ "${1:-}" == --chroot ]]; then
        configure_chroot
        exit
    fi

    load_vars
    check_live_environment
    confirm_partitions
    partition_disk
    format_and_mount
    install_base_system
    copy_installer_into_target
    configure_target_system
    finish_installation
}

main "$@"
