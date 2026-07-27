#!/usr/bin/env bash

run_postinstall() {
    install_template zram-generator.conf /etc/systemd/zram-generator.conf
    install_template reflector.conf /etc/xdg/reflector/reflector.conf
    install_template paccache.hook /etc/pacman.d/hooks/paccache.hook

    systemctl enable NetworkManager.service || warn "NetworkManager failed"
    systemctl enable bluetooth.service || warn "bluetooth failed"
    systemctl enable ufw.service || warn "ufw failed"
    systemctl enable systemd-timesyncd.service || warn "systemd-timesyncd failed"
    systemctl enable systemd-zram-setup@zram0.service || warn "systemd-zram-setup@zram0 failed"
    systemctl enable reflector.timer || warn "reflector failed"

    if [[ "${DESKTOP:-gnome}" == gnome ]]; then
        systemctl enable gdm.service || warn "gdm failed"
    fi

    ufw default deny incoming
    ufw default allow outgoing

    if [[ -f /etc/ufw/ufw.conf ]]; then
        sed -i 's/^ENABLED=.*/ENABLED=yes/' /etc/ufw/ufw.conf
    fi
}
