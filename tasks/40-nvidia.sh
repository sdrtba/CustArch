#!/usr/bin/env bash

run_postinstall() {
    local mkinitcpio_conf=/etc/mkinitcpio.conf
    local modules='MODULES=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)'

    [[ -f "$mkinitcpio_conf" ]] || die "mkinitcpio configuration not found: $mkinitcpio_conf"

    if grep -Eq '^[[:space:]]*MODULES=' "$mkinitcpio_conf"; then
        sed -Ei "s|^[[:space:]]*MODULES=.*|$modules|" "$mkinitcpio_conf"
    else
        printf '\n%s\n' "$modules" >>"$mkinitcpio_conf"
    fi

    mkinitcpio -P
}
