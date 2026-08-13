#!/usr/bin/env bash
set -Eeuo pipefail

: "${HOSTNAME:?HOSTNAME was not passed to chroot}"
: "${TIMEZONE:?TIMEZONE was not passed to chroot}"
: "${ROOT_UUID:?ROOT_UUID was not passed to chroot}"
: "${USERNAME:?USERNAME was not passed to chroot}"

log() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
require_file() { [[ -f "$1" ]] || die "Required file does not exist: $1"; }

ensure_mkinitcpio_module() {
    local module="$1" config="/etc/mkinitcpio.conf"
    require_file "$config"
    grep -Eq "^[[:space:]]*MODULES=\\([^#]*\\b${module}\\b" "$config" && return 0
    if grep -Eq '^[[:space:]]*MODULES=\(' "$config"; then
        sed -i -E "/^[[:space:]]*MODULES=\\(/ s/\\(([^)]*)\\)/(\\1 ${module})/" "$config"
    else
        printf 'MODULES=(%s)\n' "$module" >> "$config"
    fi
}

sign_efi_file() {
    [[ -f "$1" ]] || die "EFI file was not generated: $1"
    sbctl sign -s "$1"
}

configure_user() {
    log "[5/8] Configuring accounts, locale, time and system identity"
    local root_password user_password
    IFS= read -r root_password
    IFS= read -r user_password
    [[ -n "$root_password" && -n "$user_password" ]] || die "Passwords were not passed to chroot"
    useradd -m -G wheel -s /bin/bash "$USERNAME"
    printf '%s:%s\n' root "$root_password" | chpasswd
    printf '%s:%s\n' "$USERNAME" "$user_password" | chpasswd
    unset root_password user_password
    printf '%%wheel ALL=(ALL:ALL) ALL\n' > /etc/sudoers.d/10-wheel
    chmod 0440 /etc/sudoers.d/10-wheel
}

configure_locale_and_identity() {
    ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
    hwclock --systohc
    sed -i -e 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' \
        -e 's/^#ru_RU.UTF-8 UTF-8/ru_RU.UTF-8 UTF-8/' /etc/locale.gen
    locale-gen
    printf "LANG=en_US.UTF-8\n" > /etc/locale.conf
    printf "KEYMAP=us\n" > /etc/vconsole.conf
    printf '%s\n' "$HOSTNAME" > /etc/hostname
    printf '127.0.0.1 localhost\n::1 localhost\n127.0.1.1 %s.localdomain %s\n' \
        "$HOSTNAME" "$HOSTNAME" > /etc/hosts
}

configure_system() {
    log "[6/8] Configuring pacman, mirrors, zram, firewall and services"
    cat > /etc/systemd/zram-generator.conf <<'EOF'
[zram0]
zram-size = ram / 2
compression-algorithm = zstd
swap-priority = 100
EOF
    require_file /etc/pacman.conf
    sed -i -E -e 's/^#Color$/Color/' -e 's/^#ParallelDownloads/ParallelDownloads/' \
        -e '/^#\[multilib\]/,/^$/ s/^#//' /etc/pacman.conf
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
    reflector --protocol https --latest 20 --sort rate --save /etc/pacman.d/mirrorlist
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
}

configure_boot() {
    log "[7/8] Installing systemd-boot, generating UKI and configuring Secure Boot"
    bootctl --esp-path=/boot install
    mkdir -p /boot/EFI/Linux /etc/mkinitcpio.d
    printf 'root=UUID=%s rootflags=subvol=@ rw\n' "$ROOT_UUID" > /etc/kernel/cmdline
    ensure_mkinitcpio_module amdgpu
    cat > /etc/mkinitcpio.d/linux.preset <<'EOF'
ALL_config="/etc/mkinitcpio.conf"
ALL_kver="/boot/vmlinuz-linux"
PRESETS=('default')
default_uki="/boot/EFI/Linux/arch-linux.efi"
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
    (( EUID == 0 )) || die "Run as root inside chroot"
    configure_user
    configure_locale_and_identity
    configure_system
    configure_boot
}

main "$@"
