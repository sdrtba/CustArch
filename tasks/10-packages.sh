#!/usr/bin/env bash

run_postinstall() {
    local -a packages

    case "${DESKTOP:-gnome}" in
        gnome|hyprland) ;;
        *) die "Unsupported DESKTOP: $DESKTOP" ;;
    esac

    mapfile -t packages < <(target_packages | sort -u)
    pacman -Syu --needed --noconfirm "${packages[@]}"
}
