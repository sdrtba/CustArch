#!/usr/bin/env bash

run_postinstall() {
    local -a packages

    mapfile -t packages < <(target_packages | sort -u)
    pacman -Syu --needed --noconfirm "${packages[@]}"
}
