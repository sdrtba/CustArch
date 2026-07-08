#!/usr/bin/env bash

run_postinstall() {
    local source_dir="$SCRIPT_DIR/home"
    local destination_dir="/home/$USERNAME"

    [[ -d "$source_dir" ]] || return 0

    require_user_exists "$USERNAME"
    mkdir -p "$destination_dir"

    rsync -a --chown="$USERNAME:$USERNAME" "$source_dir"/ "$destination_dir"/

    runuser -u "$USERNAME" -- xdg-user-dirs-update || true
}
