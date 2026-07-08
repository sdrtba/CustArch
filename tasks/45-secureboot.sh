#!/usr/bin/env bash

secureboot_sign_file() {
    local file="$1"

    if [[ -f "$file" ]]; then
        sbctl sign -s "$file"
    else
        warn "File not found, skipping Secure Boot signature: $file"
    fi
}

secureboot_clear_immutable_flags() {
    local var
    local -a patterns=(
        /sys/firmware/efi/efivars/PK-*
        /sys/firmware/efi/efivars/KEK-*
        /sys/firmware/efi/efivars/db-*
        /sys/firmware/efi/efivars/dbx-*
    )

    for var in "${patterns[@]}"; do
        [[ -e "$var" ]] || continue
        chattr -i "$var" 2>/dev/null || warn "Could not clear immutable flag: $var"
    done
}

run_postinstall() {
    local sbctl_status
    local file
    local -a sign_candidates=(
        /boot/EFI/systemd/systemd-bootx64.efi
        /boot/EFI/BOOT/BOOTX64.EFI
        /boot/EFI/Linux/arch-linux.efi
        /boot/EFI/Linux/arch-linux-fallback.efi
        /boot/vmlinuz-linux
    )

    command -v sbctl >/dev/null 2>&1 || die "sbctl is required for Secure Boot setup."

    install_template 99-secureboot-sign.hook /etc/pacman.d/hooks/99-secureboot-sign.hook

    if ! grep -Eq '^Installed:[[:space:]].*(yes|✓)' <<<"$sbctl_status"; then
        sbctl create-keys
    fi

    for file in "${sign_candidates[@]}"; do
        secureboot_sign_file "$file"
    done

    log "Checking Secure Boot enrollment state..."
    if ! grep -Eq '^Setup Mode:[[:space:]].*Enabled' <<<"$sbctl_status"; then
        warn "Firmware is not in Setup Mode, skipping Secure Boot key enrollment."
        warn "To enroll later: enter firmware Setup Mode and run sbctl enroll-keys --microsoft."
        return 0
    fi

    log "Clearing immutable flags on Secure Boot EFI variables..."
    secureboot_clear_immutable_flags

    log "Enrolling Secure Boot keys with Microsoft certificates..."
    if sbctl enroll-keys --microsoft; then
        sbctl status
    else
        warn "Secure Boot key enrollment failed."
    fi
}
