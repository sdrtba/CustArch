#!/usr/bin/env bash

aur_install_paru() {
    local build_dir

    if command -v paru >/dev/null 2>&1; then
        return 0
    fi

    if ! runuser -u "$USERNAME" -- rustup default stable; then
        warn "Failed to initialize rustup for $USERNAME."
        return 1
    fi

    if ! build_dir="$(mktemp -d /tmp/custarch-paru.XXXXXX)"; then
        warn "Failed to create temporary paru build directory."
        return 1
    fi

    if ! chown "$USERNAME:$USERNAME" "$build_dir"; then
        warn "Failed to chown paru build directory."
        rm -rf -- "$build_dir"
        return 1
    fi

    log "Building paru from AUR..."
    if ! runuser -u "$USERNAME" -- git clone https://aur.archlinux.org/paru.git "$build_dir"; then
        rm -rf -- "$build_dir"
        return 1
    fi

    # shellcheck disable=SC2016
    if ! runuser -u "$USERNAME" -- bash -c 'cd "$1" && makepkg -si --noconfirm' _ "$build_dir"; then
        rm -rf -- "$build_dir"
        return 1
    fi

    rm -rf -- "$build_dir"
}

aur_install_packages() {
    local package
    local -a failed_packages=()

    log "Installing AUR packages..."
    for package in "${AUR_PACKAGES[@]}"; do
        [[ "$package" != "paru" ]] || continue

        log "Installing AUR package: $package"
        # shellcheck disable=SC2016
        if ! runuser -u "$USERNAME" -- bash -lc \
            'paru -S --needed --noconfirm --skipreview --removemake "$1"' _ "$package"; then
            warn "AUR package installation failed: $package"
            failed_packages+=("$package")
        fi
    done

    if ((${#failed_packages[@]} > 0)); then
        warn "Some AUR packages were not installed: ${failed_packages[*]}"
    fi
}

run_postinstall() {
    local sudoers_file="/etc/sudoers.d/custarch-aur"

    require_user_exists "$USERNAME"

    printf '%s ALL=(ALL:ALL) NOPASSWD: /usr/bin/pacman\n' "$USERNAME" > "$sudoers_file"
    chmod 0440 "$sudoers_file"

    if aur_install_paru; then
        aur_install_packages
    else
        warn "paru installation failed. Skipping AUR packages."
    fi

    rm -f "$sudoers_file"
}
