#!/bin/sh
# linuxscripts-bootstrap-api: 2
# SIZE is an integer GiB count. ROOT optionally selects a space-check directory
# on the same filesystem as SWAP_FILE; it is not a chroot or a path prefix.
set -eu
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C

die() { printf '%s\n' "ERROR: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die 'This script must be run as root.'
[ -r /proc/swaps ] || die 'Linux swap information is unavailable.'
[ -f /etc/fstab ] && [ ! -L /etc/fstab ] || die '/etc/fstab must be a regular file, not a symlink.'

SIZE=${SIZE:-2}
SWAP_FILE=${SWAP_FILE:-/swapfile}
case "$SIZE" in
  ''|*[!0-9]*) die 'SIZE must be a positive integer number of GiB.' ;;
esac
SIZE=$(printf '%s\n' "$SIZE" | sed 's/^0*//')
[ -n "$SIZE" ] || die 'SIZE must be greater than zero.'
[ "${#SIZE}" -le 7 ] && [ "$SIZE" -le 1048576 ] || die 'SIZE must be at most 1048576 GiB.'
case "$SWAP_FILE" in
  /*) ;;
  *) die 'SWAP_FILE must be an absolute path.' ;;
esac
case "$SWAP_FILE" in
  /|*/|*//*|*/./*|*/../*|*/.|*/..|*[!A-Za-z0-9_./-]*)
    die 'SWAP_FILE must contain only ASCII letters, digits, _, ., / or - and no empty, . or .. components.' ;;
esac
swap_parent=${SWAP_FILE%/*}
swap_parent=${swap_parent:-/}
[ -d "$swap_parent" ] || die "The swapfile directory does not exist: $swap_parent"
ROOT=${ROOT:-$swap_parent}
case "$ROOT" in
  /*) ;;
  *) die 'ROOT must be an absolute directory path.' ;;
esac
[ -d "$ROOT" ] || die "ROOT is not a directory: $ROOT"

# Serialize invocations of this helper, including its fstab update.
exec 9>/run/c18s-create-swap.lock
flock -n 9 || die 'Cannot acquire the swap creation lock; another invocation may be running.'

active_swap=$(swapon --show=NAME --noheadings) || die 'Cannot inspect active swap.'
if [ -n "$active_swap" ]; then
  printf '%s\n' 'Skipping swap creation: swap is already active; /etc/fstab is unchanged.' "$active_swap"
  exit 0
fi
configured_swap=$(awk 'NF >= 3 && $1 !~ /^#/ && $3 == "swap" { print $1 }' /etc/fstab) || die 'Cannot inspect /etc/fstab.'
if [ -n "$configured_swap" ]; then
  printf '%s\n' 'Skipping swap creation: swap is already configured in /etc/fstab.' "$configured_swap"
  exit 0
fi
[ ! -e "$SWAP_FILE" ] && [ ! -L "$SWAP_FILE" ] || die "Refusing to replace existing unused path $SWAP_FILE; inspect it manually."

swap_device=$(stat -c '%d' -- "$swap_parent")
check_device=$(stat -c '%d' -- "$ROOT")
[ "$swap_device" = "$check_device" ] || die 'ROOT and the swapfile directory must be on the same filesystem.'
swap_fstype=$(findmnt --noheadings --raw --output FSTYPE --target "$swap_parent")
case "$swap_fstype" in
  ext4|xfs) ;;
  btrfs) die 'Automatic Btrfs swapfile creation is unsupported; no swapfile was created.' ;;
  *) die "Automatic swapfile creation supports ext4/XFS only (found: $swap_fstype)." ;;
esac
swap_free_kib=$(df -Pk -- "$ROOT" | awk 'NR == 2 { print $4 }')
case "$swap_free_kib" in
  ''|*[!0-9]*) die 'Cannot determine available disk space.' ;;
esac
swap_required_kib=$((SIZE * 1024 * 1024 + 256 * 1024))
[ "$swap_free_kib" -ge "$swap_required_kib" ] || die "Need ${SIZE} GiB plus 256 MiB free for the swapfile."

# Keep the first pre-change fstab backup; never overwrite an existing backup.
fstab_backup=/etc/fstab.before-create-swap
if [ -e "$fstab_backup" ] || [ -L "$fstab_backup" ]; then
  [ -f "$fstab_backup" ] && [ ! -L "$fstab_backup" ] || die "Existing backup is not a regular file: $fstab_backup"
else
  cp -p -- /etc/fstab "$fstab_backup"
fi

printf '%s\n' "Creating ${SIZE} GiB swapfile: $SWAP_FILE"
# noclobber exclusively creates the file; dd writes real blocks, without holes.
if ! (umask 077; set -C; dd if=/dev/zero bs=1M count=$((SIZE * 1024)) conv=fsync status=none > "$SWAP_FILE"); then
  die "Swapfile creation failed. Any partial $SWAP_FILE was retained for manual inspection; fstab is unchanged."
fi
chown root:root "$SWAP_FILE"
chmod 0600 "$SWAP_FILE"
mkswap "$SWAP_FILE" || die "mkswap failed; $SWAP_FILE was retained and fstab is unchanged."
swapon "$SWAP_FILE" || die "swapon failed; $SWAP_FILE was retained and fstab is unchanged."

# Persist only after activation succeeds. Stage beside fstab for atomic replace.
fstab_tmp=
trap 'if [ -n "$fstab_tmp" ]; then rm -f -- "$fstab_tmp"; fi' 0
trap 'exit 130' INT
trap 'exit 143' TERM
fstab_tmp=$(mktemp /etc/.fstab.create-swap.XXXXXXXX) || die "Swap is active, but staging fstab failed; add $SWAP_FILE manually."
if ! cp -p -- /etc/fstab "$fstab_tmp"; then
  die "Swap is active, but copying fstab failed; add $SWAP_FILE manually."
fi
if ! printf '\n%s none swap defaults 0 0\n' "$SWAP_FILE" >> "$fstab_tmp"; then
  die "Swap is active, but preparing its fstab entry failed; add $SWAP_FILE manually."
fi
if ! mv -Tf -- "$fstab_tmp" /etc/fstab; then
  die "Swap is active, but saving fstab failed; add $SWAP_FILE manually."
fi
fstab_tmp=
printf '%s\n' "Enabled $SWAP_FILE and saved its fstab entry (backup: $fstab_backup)."
