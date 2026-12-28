#!/bin/sh
# linuxscripts-bootstrap-api: 2
set -eu
umask 077

die() { printf '%s\n' "ERROR: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die 'This script must be run as root.'

SSHD_CONFIG_FILE=/etc/ssh/sshd_config
SSHD_CONFIG_BACKUP_FILE=/etc/ssh/sshd_config.backup
MANAGED_CONFIG=/etc/ssh/securing-ssh.conf
MANAGED_BACKUP=/etc/ssh/securing-ssh.conf.backup
MANAGED_ABSENT=/etc/ssh/securing-ssh.conf.backup.absent
AUTHORIZED_KEYS_FILE=/etc/ssh/authorized_keys
LOCK_DIR=/run/linuxscripts
LOCK_FILE=$LOCK_DIR/securing-ssh.lock

RESET=${RESET:-no}
ROOT_LOGIN=${ROOT_LOGIN:-}
PASSWORD_LOGIN=${PASSWORD_LOGIN:-}
X11_FORWARDING=${X11_FORWARDING:-}
case "$RESET" in yes|no) ;; *) die 'RESET must be yes or no.' ;; esac
for value in "$ROOT_LOGIN" "$PASSWORD_LOGIN" "$X11_FORWARDING"; do
  case "$value" in ''|yes|no) ;; *) die 'SSH login/forwarding options must be yes or no when supplied.' ;; esac
done

[ -f "$SSHD_CONFIG_FILE" ] && [ ! -L "$SSHD_CONFIG_FILE" ] || die 'A regular /etc/ssh/sshd_config is required.'
for file in "$MANAGED_CONFIG" "$SSHD_CONFIG_BACKUP_FILE" "$MANAGED_BACKUP" "$MANAGED_ABSENT"; do
  [ ! -L "$file" ] || die "Refusing a symbolic link: $file"
  if [ -e "$file" ] && [ ! -f "$file" ]; then die "A regular file is required: $file"; fi
done
if [ -e "$AUTHORIZED_KEYS_FILE" ] || [ -L "$AUTHORIZED_KEYS_FILE" ]; then
  [ -f "$AUTHORIZED_KEYS_FILE" ] && [ ! -L "$AUTHORIZED_KEYS_FILE" ] || die 'The shared authorized_keys path must be a regular file, not a symlink.'
fi
[ ! -e "$MANAGED_BACKUP" ] || [ ! -e "$MANAGED_ABSENT" ] || die 'Conflicting managed-config backup files.'
command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ] || die 'A running systemd service manager is required.'
SSHD=$(command -v sshd || true)
if [ -z "$SSHD" ] && [ -x /usr/sbin/sshd ]; then SSHD=/usr/sbin/sshd; fi
[ -n "$SSHD" ] || die 'sshd is not installed.'
command -v flock >/dev/null 2>&1 || die 'flock is required (provided by util-linux on Debian).'

if systemctl cat ssh.service >/dev/null 2>&1; then
  SSH_SERVICE=ssh.service
elif systemctl cat sshd.service >/dev/null 2>&1; then
  SSH_SERVICE=sshd.service
else
  die 'No ssh.service or sshd.service is available.'
fi
was_active=no
if systemctl is-active --quiet "$SSH_SERVICE"; then was_active=yes; fi

[ ! -L "$LOCK_DIR" ] || die "Refusing a symbolic link: $LOCK_DIR"
install -d -o root -g root -m 0700 "$LOCK_DIR"
[ ! -L "$LOCK_FILE" ] || die "Refusing a symbolic link: $LOCK_FILE"
if [ -e "$LOCK_FILE" ] && [ ! -f "$LOCK_FILE" ]; then die "A regular lock file is required: $LOCK_FILE"; fi
exec 9>"$LOCK_FILE"
flock -n 9 || die 'Another securing-ssh process is running.'
workdir=
main_installed=no
managed_installed=no
shared_created=no
shared_permissions_changed=no
service_attempted=no
committed=no
had_managed=no

rollback() {
  rollback_ok=yes
  printf '%s\n' 'Restoring the SSH configuration after failure.' >&2
  if [ "$main_installed" = yes ]; then
    mv -f -- "$workdir/old-main" "$SSHD_CONFIG_FILE" || rollback_ok=no
  fi
  if [ "$managed_installed" = yes ]; then
    if [ "$had_managed" = yes ]; then
      mv -f -- "$workdir/old-managed" "$MANAGED_CONFIG" || rollback_ok=no
    else
      rm -f -- "$MANAGED_CONFIG" || rollback_ok=no
    fi
  fi
  # Do not remove keys another process added after our empty file was created.
  if [ "$shared_created" = yes ] && [ ! -s "$AUTHORIZED_KEYS_FILE" ] && [ ! -L "$AUTHORIZED_KEYS_FILE" ]; then
    rm -f -- "$AUTHORIZED_KEYS_FILE" || rollback_ok=no
  fi
  if [ "$shared_permissions_changed" = yes ]; then
    chown "$shared_uid:$shared_gid" "$AUTHORIZED_KEYS_FILE" || rollback_ok=no
    chmod "$shared_mode" "$AUTHORIZED_KEYS_FILE" || rollback_ok=no
  fi
  if [ "$service_attempted" = yes ]; then
    if [ "$was_active" = yes ]; then
      if "$SSHD" -t; then
        systemctl reload "$SSH_SERVICE" || rollback_ok=no
      else
        rollback_ok=no
      fi
    else
      systemctl stop "$SSH_SERVICE" || rollback_ok=no
    fi
  fi
  [ "$rollback_ok" = yes ]
}

cleanup() {
  exit_status=$1
  trap - 0 INT TERM
  rollback_failed=no
  if [ "$committed" != yes ] && { [ "$main_installed" = yes ] || [ "$managed_installed" = yes ] || [ "$shared_created" = yes ] || [ "$shared_permissions_changed" = yes ] || [ "$service_attempted" = yes ]; }; then
    if ! rollback; then
      printf '%s\n' 'ERROR: Rollback was incomplete; inspect the SSH configuration and service from this session.' >&2
      printf '%s\n' "Recovery snapshots are retained in $workdir" >&2
      rollback_failed=yes
      exit_status=1
    fi
  fi
  if [ -n "$workdir" ] && [ "$rollback_failed" != yes ]; then rm -rf -- "$workdir" || exit_status=1; fi
  exit "$exit_status"
}
trap 'cleanup "$?"' 0
trap 'exit 130' INT
trap 'exit 143' TERM
workdir=$(mktemp -d /etc/ssh/.securing-ssh.XXXXXXXX)
cp -p -- "$SSHD_CONFIG_FILE" "$workdir/old-main"
if [ -f "$MANAGED_CONFIG" ]; then
  had_managed=yes
  cp -p -- "$MANAGED_CONFIG" "$workdir/old-managed"
fi

# Remove only our Include argument, preserving other Include paths and Match blocks.
without_managed_include() {
  awk -v managed="$MANAGED_CONFIG" '
    tolower($1) == "include" {
      output = $1; kept = 0; removed = 0; comment = ""
      for (i = 2; i <= NF; i++) {
        if ($i ~ /^#/) {
          for (j = i; j <= NF; j++) comment = comment (comment == "" ? "" : " ") $j
          break
        }
        item = $i; gsub(/^"|"$/, "", item)
        if (item == managed) { removed = 1; continue }
        output = output " " $i; kept++
      }
      if (removed) {
        if (kept) print output (comment == "" ? "" : " " comment)
        else if (comment != "") print comment
        next
      }
    }
    { print }
  ' "$1"
}

# Omitted optional variables leave a setting already managed by this helper intact.
write_optional() {
  option=$1
  value=$2
  if [ -n "$value" ]; then
    printf '%s %s\n' "$option" "$value"
  elif [ "$had_managed" = yes ]; then
    awk -v option="$option" 'tolower($1) == tolower(option) { print; exit }' "$workdir/old-managed"
  fi
}

managed_action=install
if [ "$RESET" = yes ]; then
  [ -f "$SSHD_CONFIG_BACKUP_FILE" ] || die 'RESET requires /etc/ssh/sshd_config.backup.'
  cp -p -- "$SSHD_CONFIG_BACKUP_FILE" "$workdir/new-main"
  if [ -f "$MANAGED_BACKUP" ]; then
    cp -p -- "$MANAGED_BACKUP" "$workdir/new-managed"
  elif [ -f "$MANAGED_ABSENT" ]; then
    managed_action=remove
  else
    # Legacy backups cover only sshd_config; leave any separate config file alone.
    managed_action=keep
    if [ "$had_managed" = yes ]; then cp -p -- "$MANAGED_CONFIG" "$workdir/new-managed"; fi
  fi
else
  cp -p -- "$SSHD_CONFIG_FILE" "$workdir/new-main"
  {
    printf 'Include %s\n' "$MANAGED_CONFIG"
    without_managed_include "$SSHD_CONFIG_FILE"
  } > "$workdir/new-main"
  {
    printf '%s\n' '# Managed by LinuxScripts/securing-ssh; use its environment options to change these settings.'
    printf '%s\n' 'PermitEmptyPasswords no' 'TCPKeepAlive yes' 'ClientAliveInterval 300' 'ClientAliveCountMax 0'
    printf '%s\n' 'AuthorizedKeysFile .ssh/authorized_keys /etc/ssh/authorized_keys'
    write_optional PermitRootLogin "$ROOT_LOGIN"
    write_optional PasswordAuthentication "$PASSWORD_LOGIN"
    write_optional X11Forwarding "$X11_FORWARDING"
  } > "$workdir/new-managed"
  chmod 0644 "$workdir/new-managed"
fi

# Validate using the staged managed file, without replacing either active config.
awk -v managed="$MANAGED_CONFIG" -v staged="$workdir/new-managed" '
  tolower($1) == "include" {
    output = $1; replaced = 0
    for (i = 2; i <= NF; i++) {
      item = $i; gsub(/^"|"$/, "", item)
      if (item == managed) { output = output " \"" staged "\""; replaced = 1 }
      else output = output " " $i
    }
    if (replaced) { print output; next }
  }
  { print }
' "$workdir/new-main" > "$workdir/validate-main"
install -d -o root -g root -m 0755 /run/sshd
"$SSHD" -t -f "$workdir/validate-main"

backup_once() {
  source_file=$1
  backup_file=$2
  if [ ! -e "$backup_file" ]; then
    cp -p -- "$source_file" "$workdir/backup-candidate"
    ln -- "$workdir/backup-candidate" "$backup_file"
    rm -f -- "$workdir/backup-candidate"
  fi
}
if [ "$RESET" != yes ]; then
  backup_once "$SSHD_CONFIG_FILE" "$SSHD_CONFIG_BACKUP_FILE"
  if [ ! -e "$MANAGED_BACKUP" ] && [ ! -e "$MANAGED_ABSENT" ]; then
    if [ "$had_managed" = yes ]; then
      backup_once "$MANAGED_CONFIG" "$MANAGED_BACKUP"
    else
      : > "$workdir/managed-was-absent"
      ln -- "$workdir/managed-was-absent" "$MANAGED_ABSENT"
    fi
  fi
fi

if [ ! -e "$AUTHORIZED_KEYS_FILE" ] && [ ! -L "$AUTHORIZED_KEYS_FILE" ]; then
  : > "$workdir/empty-keys"
  chown root:root "$workdir/empty-keys"
  chmod 0644 "$workdir/empty-keys"
  ln -- "$workdir/empty-keys" "$AUTHORIZED_KEYS_FILE"
  shared_created=yes
else
  shared_metadata=$(stat -c '%u:%g:%a' -- "$AUTHORIZED_KEYS_FILE")
  if [ "$shared_metadata" != '0:0:644' ]; then
    shared_uid=${shared_metadata%%:*}
    shared_remaining=${shared_metadata#*:}
    shared_gid=${shared_remaining%%:*}
    shared_mode=${shared_remaining#*:}
    shared_permissions_changed=yes
    chown root:root "$AUTHORIZED_KEYS_FILE"
    chmod 0644 "$AUTHORIZED_KEYS_FILE"
  fi
fi

changed=no
case "$managed_action" in
  install)
    if [ "$had_managed" != yes ] || ! cmp -s "$workdir/new-managed" "$MANAGED_CONFIG"; then
      mv -f -- "$workdir/new-managed" "$MANAGED_CONFIG"
      managed_installed=yes
      changed=yes
    fi
    ;;
  remove)
    if [ "$had_managed" = yes ]; then
      rm -f -- "$MANAGED_CONFIG"
      managed_installed=yes
      changed=yes
    fi
    ;;
  keep) ;;
esac
if ! cmp -s "$workdir/new-main" "$SSHD_CONFIG_FILE"; then
  mv -f -- "$workdir/new-main" "$SSHD_CONFIG_FILE"
  main_installed=yes
  changed=yes
fi
"$SSHD" -t
if [ "$was_active" != yes ]; then
  service_attempted=yes
  systemctl start "$SSH_SERVICE"
elif [ "$changed" = yes ]; then
  service_attempted=yes
  systemctl reload "$SSH_SERVICE"
fi
committed=yes
if [ "$changed" = yes ]; then
  printf '%s\n' 'SSH configuration updated and validated.'
else
  printf '%s\n' 'SSH configuration is already up to date.'
fi
