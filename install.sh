#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

: "${HOSTNAME:=Arch}"
: "${USERNAME:=clown}"
: "${TIMEZONE:=Europe/Samara}"
: "${MOUNTPOINT:=/mnt}"

DISK=""
ESP=""
ROOT_PARTITION=""
USER_PASSWORD=""
ROOT_PASSWORD=""

log() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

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
    log "[1/8] Validating the live environment and installation settings"
    (( EUID == 0 )) || die "Run as root"
    [[ -d /run/archiso ]] || die "Run this script from the Arch Linux ISO"
    [[ -d /sys/firmware/efi/efivars ]] || die "Boot the ISO in UEFI mode"
    [[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "Invalid USERNAME: $USERNAME"
    if [[ -n "$DISK" ]]; then
        [[ -b "$DISK" ]] || die "Disk does not exist: $DISK"
        [[ "$(lsblk -dn -o TYPE -- "$DISK")" == disk ]] || die "Not a whole disk: $DISK"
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
    printf "Type exactly FORMAT: " >/dev/tty
    read -r answer </dev/tty
    [[ "$answer" == "FORMAT" ]] || die "Installation cancelled"
}

partition_disk() {
    local part
    [[ -n "$DISK" ]] || return 0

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
    log "[3/8] Installing Arch Linux, GNOME and required packages"
    pacstrap -K "$MOUNTPOINT" \
        base linux linux-firmware linux-headers btrfs-progs \
        networkmanager sudo vim nano git curl wget rsync openssh \
        pipewire pipewire-alsa pipewire-pulse wireplumber \
        bluez bluez-utils ufw zram-generator reflector pacman-contrib \
        power-profiles-daemon \
        gnome gdm firefox \
        mesa vulkan-radeon \
        sbctl
}

prepare_target_system() {
    log "[4/8] Generating fstab and copying installer files"
    genfstab -U "$MOUNTPOINT" > "$MOUNTPOINT/etc/fstab"
    cp -a "$SCRIPT_DIR" "$MOUNTPOINT/root/"
}

configure_target_system() {
    local root_uuid
    root_uuid="$(blkid -s UUID -o value "$ROOT_PARTITION")"
    [[ -n "$root_uuid" ]] || die "Could not determine the root filesystem UUID"

    printf '%s\n%s\n' "$ROOT_PASSWORD" "$USER_PASSWORD" | \
        arch-chroot "$MOUNTPOINT" /usr/bin/env \
            "USERNAME=$USERNAME" \
            "HOSTNAME=$HOSTNAME" \
            "TIMEZONE=$TIMEZONE" \
            "ROOT_UUID=$root_uuid" \
            "/root/${SCRIPT_DIR##*/}/chroot.sh"
    unset USER_PASSWORD ROOT_PASSWORD
}

finish_installation() {
    log "[8/8] Finalizing the installation"
    sync
    printf '\nArch Linux with GNOME is installed on %s.\n' "$ROOT_PARTITION"
    printf 'Review Secure Boot messages above, then run: umount -R %s && reboot\n' "$MOUNTPOINT"
}

main() {
    load_vars
    check_live_environment
    confirm_partitions

    log "[2/8] Preparing partitions and Btrfs filesystems"
    partition_disk
    format_and_mount

    install_base_system
    prepare_target_system
    configure_target_system
    finish_installation
}

main "$@"
