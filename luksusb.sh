#!/usr/bin/env bash
# luksusb - LUKS2 volume management for removable media
#
#   luksusb create  <dev> [label]   format a stick as LUKS2+ext4
#   luksusb unlock  <dev>           unlock and mount
#   luksusb lock    <dev>           unmount and re-lock
#   luksusb copy    <dev> <files>   unlock, copy, verify SHA-256, lock
#   luksusb addkey  <dev>           add a passphrase to a free keyslot
#   luksusb delkey  <dev> [slot]    remove a passphrase (by slot or by prompt)
#   luksusb status  <dev>           show header summary and open state
#   luksusb list                    list LUKS devices
#   luksusb hdr-backup <dev> <out>  back up the LUKS header
#   luksusb hdr-restore <dev> <in>  restore a LUKS header
#
# Options: -y assume yes for destructive confirmations
#
# Mountpoint and mapper name are derived from the volume label.

set -euo pipefail
shopt -s nullglob

PROG=${0##*/}
DEFAULT_LABEL=usb
MAX_SLOTS=32

ASSUME_YES=0
ARGS=()
for a in "$@"; do
  case $a in
    -y|--yes) ASSUME_YES=1 ;;
    *) ARGS+=("$a") ;;
  esac
done
set -- ${ARGS+"${ARGS[@]}"}

die()  { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
msg()  { printf '[*] %s\n' "$*"; }
ok()   { printf '[+] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }

[ "$EUID" -eq 0 ] || exec sudo -E -- "$0" ${ASSUME_YES:+-y} "$@"
OWNER=${SUDO_USER:-root}

require_dev() {
  [ -n "${1:-}" ] || die "no device given"
  [ -b "$1" ] || die "$1 is not a block device"
  DEV=$(readlink -f -- "$1")
}
is_luks()      { cryptsetup isLuks "$DEV" 2>/dev/null; }
is_open()      { [ -e "/dev/mapper/$MAPPER" ]; }
mount_target() { findmnt -no TARGET --source "$DEV" 2>/dev/null || true; }

label_of() { cryptsetup luksDump "$DEV" 2>/dev/null | awk '/^Label:/{print $2; exit}'; }
mapper_name() {
  local l=${1:-$DEFAULT_LABEL}
  l=$(printf '%s' "$l" | tr -c 'A-Za-z0-9_-' '_' | sed 's/_*$//')
  printf 'luks-%s' "${l:-$DEFAULT_LABEL}"
}
mount_base() { [ -d /media/amnesia ] && printf /media/amnesia || printf /mnt; }

slot_count() {
  if cryptsetup luksDump "$DEV" | grep -q '^Version:.*2'; then
    cryptsetup luksDump "$DEV" | grep -cE '^ +[0-9]+: luks2' || true
  else
    cryptsetup luksDump "$DEV" | grep -cE '^Key Slot [0-9]+: ENABLED' || true
  fi
}
slot_enabled() {
  cryptsetup luksDump "$DEV" | grep -qE "^ +$1: luks2|^Key Slot $1: ENABLED"
}

confirm() {
  [ "$ASSUME_YES" -eq 1 ] && return 0
  printf '\n%s\nType YES to continue: ' "$1"
  local r; read -r r
  [ "$r" = YES ]
}

setup_paths() {
  require_dev "${1:-}"
  MAPPER=$(mapper_name "$(label_of || true)")
  MP="$(mount_base)/${MAPPER#luks-}"
}

# ---------------------------------------------------------------- commands

cmd_create() {
  require_dev "${1:-}"
  local label=${2:-$DEFAULT_LABEL}
  is_luks && die "$DEV already holds a LUKS header"
  [ -z "$(mount_target)" ] || die "$DEV is mounted"
  local live
  live=$(findmnt -no SOURCE --target /lib/live/mount/medium 2>/dev/null || true)
  [ "$live" = "$DEV" ] && die "$DEV is the running Tails device -- use another stick"

  printf '\n'; lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,MODEL "$DEV"
  if lsblk -no NAME "$DEV" | tail -n +2 | grep -q .; then
    warn "this is a whole disk with partitions; they will be destroyed"
  fi
  confirm "Format $DEV as LUKS2+ext4, label '$label'?" || die "aborted"

  msg "formatting (passphrase will be requested)"
  cryptsetup luksFormat --type luks2 --pbkdf argon2id \
    --cipher aes-xts-plain64 --key-size 512 --label "$label" "$DEV"

  MAPPER=$(mapper_name "$label")
  cryptsetup luksOpen "$DEV" "$MAPPER"
  mkfs.ext4 -q -L "$label" "/dev/mapper/$MAPPER"
  cryptsetup luksClose "$MAPPER"
  ok "created $DEV (label '$label'). Add a backup passphrase: $PROG addkey $DEV"
}

cmd_unlock() {
  setup_paths "${1:-}"
  is_luks || die "$DEV has no LUKS header"
  if is_open; then ok "already open at /dev/mapper/$MAPPER"; return 0; fi
  cryptsetup luksOpen "$DEV" "$MAPPER"
  mkdir -p "$MP"
  mount "/dev/mapper/$MAPPER" "$MP"
  chown "$OWNER:$OWNER" "$MP"
  ok "unlocked at $MP"
}

cmd_lock() {
  setup_paths "${1:-}"
  if [ -n "$(findmnt -no TARGET --source "/dev/mapper/$MAPPER" 2>/dev/null || true)" ]; then
    msg "unmounting $MP"
    umount "$MP" || die "unmount failed; something is still using $MP (check: fuser -vm $MP)"
  fi
  if is_open; then cryptsetup luksClose "$MAPPER"; ok "locked"; else warn "not open"; fi
}

cmd_copy() {
  setup_paths "${1:-}"; shift
  [ $# -gt 0 ] || die "no files given"
  local f
  for f in "$@"; do [ -e "$f" ] || die "no such file: $f"; done

  is_open || cmd_unlock "$DEV" >/dev/null
  df -h "$MP" | sed -n 2p

  local manifest; manifest=$(mktemp)
  for f in "$@"; do sha256sum -- "$f" >> "$manifest"; done

  cp -v -- "$@" "$MP/"
  sync

  msg "verifying copies"
  local bad=0 want name got
  while read -r want name; do
    got=$(sha256sum -- "$MP/$(basename -- "$name")" | awk '{print $1}')
    if [ "$want" = "$got" ]; then ok "verified $(basename -- "$name")"
    else warn "MISMATCH $(basename -- "$name")"; bad=1; fi
  done < "$manifest"
  rm -f "$manifest"

  [ "$bad" -eq 0 ] || die "verification failed; volume left unlocked at $MP"
  ok "all files copied and verified"
  if confirm "Lock the volume now?"; then cmd_lock "$DEV"; fi
}

cmd_addkey() {
  setup_paths "${1:-}"
  is_luks || die "not a LUKS device"
  local n; n=$(slot_count)
  [ "$n" -lt "$MAX_SLOTS" ] || die "all $MAX_SLOTS keyslots in use"
  msg "$n of $MAX_SLOTS keyslots used; existing passphrase, then the new one"
  cryptsetup luksAddKey "$DEV"
  ok "passphrase added ($(slot_count)/$MAX_SLOTS slots now in use)"
}

cmd_delkey() {
  setup_paths "${1:-}"
  is_luks || die "not a LUKS device"
  local n; n=$(slot_count)
  [ "$n" -gt 1 ] || die "only one keyslot left -- removing it would lock you out"
  local slot=${2:-}
  if [ -n "$slot" ]; then
    slot_enabled "$slot" || die "slot $slot is not enabled"
    confirm "Remove passphrase in slot $slot?" || die "aborted"
    cryptsetup luksKillSlot "$DEV" "$slot"
  else
    cryptsetup luksRemoveKey "$DEV"
  fi
  ok "passphrase removed; $(slot_count) keyslot(s) remain"
}

cmd_status() {
  setup_paths "${1:-}"
  is_luks || die "not a LUKS device"
  cryptsetup luksDump "$DEV" | sed -n '/^Version:/p;/^Cipher:/p;/^Label:/p;/^UUID:/p;/^PBKDF:/p'
  printf 'keyslots in use: %s/%s\n' "$(slot_count)" "$MAX_SLOTS"
  if is_open; then printf 'state: OPEN at %s\n' "$MP"; else printf 'state: locked\n'; fi
}

cmd_list() { lsblk -o NAME,SIZE,FSTYPE,LABEL,TYPE,MODEL | awk 'NR==1 || /crypto_LUKS/'; }

cmd_hdr_backup() {
  require_dev "${1:-}"; local out=${2:-}
  [ -n "$out" ] || die "no output file given"
  is_luks || die "not a LUKS device"
  cryptsetup luksHeaderBackup "$DEV" --header-backup-file "$out"
  chown "$OWNER:$OWNER" "$out"
  ok "header backed up to $out -- store it apart from the stick"
}

cmd_hdr_restore() {
  require_dev "${1:-}"; local in=${2:-}
  [ -n "$in" ] && [ -f "$in" ] || die "no header file given"
  [ -z "$(mount_target)" ] || die "unmount the volume first"
  confirm "Overwrite the header of $DEV from $in?" || die "aborted"
  cryptsetup luksHeaderRestore "$DEV" --header-backup-file "$in"
  ok "header restored"
}

usage() {
  awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 && !/^#/ {exit}' "$0"
}

case ${1:-} in
  create)      shift; cmd_create "$@" ;;
  unlock)      shift; cmd_unlock "$@" ;;
  lock)        shift; cmd_lock "$@" ;;
  copy)        shift; cmd_copy "$@" ;;
  addkey)      shift; cmd_addkey "$@" ;;
  delkey)      shift; cmd_delkey "$@" ;;
  status)      shift; cmd_status "$@" ;;
  list)        shift; cmd_list "$@" ;;
  hdr-backup)  shift; cmd_hdr_backup "$@" ;;
  hdr-restore) shift; cmd_hdr_restore "$@" ;;
  ''|-h|--help|help) usage ;;
  *) die "unknown command: $1 (try $PROG --help)" ;;
esac
