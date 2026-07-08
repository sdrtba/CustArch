#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

source "$SCRIPT_DIR/lib/common.sh"
source "$SCRIPT_DIR/lib/disk.sh"
source "$SCRIPT_DIR/lib/packages.sh"
source "$SCRIPT_DIR/lib/runner.sh"

CONFIG_FILE="${CONFIG_FILE:-$SCRIPT_DIR/user_configuration.json}"
CREDS_FILE="${CREDS_FILE:-$SCRIPT_DIR/user_credentials.json}"

usage() {
    cat <<EOF
Usage:
  sudo ./run.sh --live
  sudo ./run.sh --post
EOF
}

read_username() {
    local value

    while true; do
        printf "Username: " >/dev/tty
        read -r value </dev/tty

        if is_valid_username "$value"; then
            printf '%s\n' "$value"
            return 0
        fi

        warn "Invalid username."
    done
}

read_password() {
    local label="$1"
    local first second

    while true; do
        printf '%s: ' "$label" >/dev/tty
        stty -echo </dev/tty
        read -r first </dev/tty
        stty echo </dev/tty
        printf '\n' >/dev/tty

        printf '%s again: ' "$label" >/dev/tty
        stty -echo </dev/tty
        read -r second </dev/tty
        stty echo </dev/tty
        printf '\n' >/dev/tty

        [[ -n "$first" ]] || {
            warn "Password cannot be empty."
            continue
        }

        [[ "$first" == "$second" ]] || {
            warn "Passwords do not match."
            continue
        }

        printf '%s\n' "$first"
        return 0
    done
}

write_credentials() {
    local username="$1"
    local user_hash="$2"
    local root_hash="$3"
    local tmp_file="${CREDS_FILE}.tmp"

    umask 077
    {
        printf '{\n'
        printf '    "root_enc_password": "%s",\n' "$root_hash"
        printf '    "users": [\n'
        printf '        {\n'
        printf '            "username": "%s",\n' "$username"
        printf '            "enc_password": "%s",\n' "$user_hash"
        printf '            "sudo": true,\n'
        printf '            "groups": []\n'
        printf '        }\n'
        printf '    ]\n'
        printf '}\n'
    } >"$tmp_file"
    chmod 600 "$tmp_file"
    mv -f -- "$tmp_file" "$CREDS_FILE"
}

on_exit() {
    local file

    # restore tty
    stty echo </dev/tty 2>/dev/null || true

    # cleanup credentials
    for file in "$CREDS_FILE" "${CREDS_FILE}.tmp"; do
        [[ -e "$file" ]] || continue

        if command -v shred >/dev/null 2>&1; then
            shred -u -- "$file" || rm -f -- "$file"
        else
            rm -f -- "$file"
        fi
    done
}

run_liveinstall() {
    local username user_password root_password user_hash root_hash

    require_root
    require_live_settings
    require_file "$CONFIG_FILE"

    disk_configuration

    username="$(read_username)"
    user_password="$(read_password "Password for $username")"
    root_password="$(read_password "Password for root")"

    user_hash="$(printf '%s' "$user_password" | openssl passwd -6 -stdin)"
    root_hash="$(printf '%s' "$root_password" | openssl passwd -6 -stdin)"
    unset user_password root_password

    write_credentials "$username" "$user_hash" "$root_hash"
    unset user_hash root_hash

    log "Generated archinstall credentials: $CREDS_FILE"
    log "Running archinstall with config: $CONFIG_FILE"
    archinstall --config "$CONFIG_FILE" --creds "$CREDS_FILE"
}

run_postinstall() {
    require_root
    start_logging postinstall
    USERNAME="$(read_username)"
    require_user_exists "$USERNAME"
    require_network
    run_tasks postinstall
}

main() {
    case "${1:-}" in
        --live)
            trap on_exit EXIT
            run_liveinstall
            ;;
        --post)
            run_postinstall
            ;;
        -h|--help)
            usage
            ;;
        *)
            usage >&2
            die "Unknown argument: $1"
            ;;
    esac
}

main "$@"
