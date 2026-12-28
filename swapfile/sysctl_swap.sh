#!/bin/sh
# linuxscripts-bootstrap-api: 2
set -eu
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C

die() { printf '%s\n' "ERROR: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die 'This script must be run as root.'
[ -e /proc/sys/vm/swappiness ] || die 'Linux virtual-memory sysctls are unavailable.'

exec 9>/run/c18s-sysctl-swap.lock
flock -n 9 || die 'Cannot acquire the sysctl tuning lock; another invocation may be running.'
SWAP_SYSCTL_FILE=/etc/sysctl.d/swap.conf
mkdir -p /etc/sysctl.d
if [ -L "$SWAP_SYSCTL_FILE" ] || { [ -e "$SWAP_SYSCTL_FILE" ] && [ ! -f "$SWAP_SYSCTL_FILE" ]; }; then
  die "$SWAP_SYSCTL_FILE must be a regular file, not a symlink."
fi
sysctl_tmp=$(mktemp /etc/sysctl.d/.swap.conf.XXXXXXXX)
trap 'if [ -n "$sysctl_tmp" ]; then rm -f -- "$sysctl_tmp"; fi' 0
trap 'exit 130' INT
trap 'exit 143' TERM
cat > "$sysctl_tmp" <<'EOF'
vm.swappiness = 1
vm.overcommit_memory = 1
vm.vfs_cache_pressure = 50
vm.dirty_ratio = 15
vm.dirty_background_ratio = 5
vm.panic_on_oom = 0

net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 65535
EOF
chmod 0644 "$sysctl_tmp"
if [ -f "$SWAP_SYSCTL_FILE" ] && cmp -s -- "$sysctl_tmp" "$SWAP_SYSCTL_FILE"; then
  printf '%s\n' "$SWAP_SYSCTL_FILE is unchanged."
else
  if [ -f "$SWAP_SYSCTL_FILE" ]; then
    sysctl_backup=$SWAP_SYSCTL_FILE.before-sysctl-swap
    if [ -e "$sysctl_backup" ] || [ -L "$sysctl_backup" ]; then
      [ -f "$sysctl_backup" ] && [ ! -L "$sysctl_backup" ] || die "Existing backup is not a regular file: $sysctl_backup"
    else
      cp -p -- "$SWAP_SYSCTL_FILE" "$sysctl_backup"
    fi
  fi
  mv -Tf -- "$sysctl_tmp" "$SWAP_SYSCTL_FILE"
  sysctl_tmp=
  printf '%s\n' "Updated $SWAP_SYSCTL_FILE."
fi

# Reapply this file on reruns without loading unrelated system configuration.
sysctl -p "$SWAP_SYSCTL_FILE"
