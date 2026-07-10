#!/usr/bin/env bash


MIB_BYTES=1048576
ROOT_PARTITION_START_BYTES=1074790400 # 1MiB start + 1GiB ESP
END_RESERVE_BYTES=1048576             # reserve aligned space at the end

read_disk() {
    local disk

    lsblk -dn -o PATH,SIZE,TYPE,MODEL | awk '$3 == "disk" { printf "%s  %s  %s\n", $1, $2, $4 }' >/dev/tty
    printf 'Install disk: ' >/dev/tty
    read -r disk </dev/tty

    [[ -b "$disk" ]] || die "Disk does not exist: $disk"
    [[ "$(lsblk -dn -o TYPE -- "$disk")" == "disk" ]] || die "Not a disk: $disk"

    printf '%s\n' "$disk"
}

disk_configuration() {
    local disk disk_size aligned_disk_size root_size esp_id root_id

    require_file "$CONFIG_FILE"
    grep -q '"device": "/dev/DISK"' "$CONFIG_FILE" || die "Missing /dev/DISK placeholder in $CONFIG_FILE"
    grep -q '"obj_id": "ESP-UUID"' "$CONFIG_FILE" || die "Missing ESP-UUID placeholder in $CONFIG_FILE"
    grep -q '"obj_id": "ROOT-UUID"' "$CONFIG_FILE" || die "Missing ROOT-UUID placeholder in $CONFIG_FILE"
    grep -q '"value": "ROOT-SIZE"' "$CONFIG_FILE" || die "Missing ROOT-SIZE placeholder in $CONFIG_FILE"

    disk="$(read_disk)"
    disk_size="$(blockdev --getsize64 "$disk")"
    aligned_disk_size=$((disk_size / MIB_BYTES * MIB_BYTES))
    root_size=$((aligned_disk_size - ROOT_PARTITION_START_BYTES - END_RESERVE_BYTES))
    (( root_size > 0 )) || die "Calculated invalid root partition size for $disk: $root_size bytes"

    esp_id="$(cat /proc/sys/kernel/random/uuid)"
    root_id="$(cat /proc/sys/kernel/random/uuid)"

    log "Using disk: $disk"
    log "Disk size: $disk_size bytes; aligned disk size: $aligned_disk_size bytes"
    log "Root partition size: $root_size bytes"

    sed -i \
        -e "s|\"device\": \"/dev/DISK\"|\"device\": \"$disk\"|" \
        -e "s|\"obj_id\": \"ESP-UUID\"|\"obj_id\": \"$esp_id\"|" \
        -e "s|\"obj_id\": \"ROOT-UUID\"|\"obj_id\": \"$root_id\"|" \
        -e "s|\"value\": \"ROOT-SIZE\"|\"value\": $root_size|" \
        "$CONFIG_FILE"
}
