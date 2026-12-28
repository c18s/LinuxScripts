#!/bin/sh
# linuxscripts-bootstrap-api: 2
# Debian 13: create a missing account and manage only its own sudoers fragment.
set -eu
umask 077
LC_ALL=C
export LC_ALL

die() { printf '%s\n' "sudo-privileges: $*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die 'Run this script as root.'
target_user=${USER:?USER is required}
case "$target_user" in
    ''|[!a-z_]*|*[!a-z0-9_-]*) die 'USER must use a-z, 0-9, underscore or hyphen, starting with a letter or underscore.' ;;
esac
[ "${#target_user}" -le 32 ] || die 'USER must be at most 32 characters.'
sudo_nopass=${SUDO_NOPASS:-yes}
case "$sudo_nopass" in yes|no) ;; *) die 'SUDO_NOPASS must be yes or no.' ;; esac
for command_name in getent visudo adduser chpasswd mktemp cmp stat flock; do
    command -v "$command_name" >/dev/null 2>&1 || die "Missing command: $command_name"
done

sudoers=/etc/sudoers
sudoers_dir=/etc/sudoers.d
user_file=$sudoers_dir/$target_user
[ -f "$sudoers" ] && [ ! -L "$sudoers" ] || die '/etc/sudoers must be a regular file, not a symlink.'
[ ! -L "$sudoers_dir" ] || die '/etc/sudoers.d must not be a symlink.'
if [ -e "$sudoers_dir" ]; then
    [ -d "$sudoers_dir" ] || die '/etc/sudoers.d is not a directory.'
else
    install -d -o root -g root -m 0755 "$sudoers_dir"
fi
[ ! -L "$user_file" ] || die "Refusing a symlink at $user_file"
if [ -e "$user_file" ]; then
    [ -f "$user_file" ] || die "$user_file must be a regular file."
fi

# Keep the lock under a root-owned directory. flock releases it even on SIGKILL.
lock_dir=/run/linuxscripts-sudo-privileges
[ ! -L "$lock_dir" ] || die "Refusing a symlink at $lock_dir"
if [ -e "$lock_dir" ]; then
    [ -d "$lock_dir" ] && [ "$(stat -c '%u:%g:%a' "$lock_dir")" = 0:0:700 ] || die "Unsafe lock directory: $lock_dir"
else
    install -d -o root -g root -m 0700 "$lock_dir"
fi
lock_file=$lock_dir/lock
[ ! -L "$lock_file" ] || die "Refusing a symlink at $lock_file"
if [ -e "$lock_file" ]; then
    [ -f "$lock_file" ] || die "Unexpected lock path: $lock_file"
fi
exec 9> "$lock_file"
flock -n 9 || die 'Another sudo-privileges run is active.'
staged_user= staged_main= check_main= saved_user= saved_main=
user_changed=no main_changed=no success=no had_user=no
cleanup() {
    status=$?
    trap - 0 HUP INT TERM
    if [ "$success" != yes ]; then
        if [ "$main_changed" = yes ]; then
            if mv -f -- "$saved_main" "$sudoers"; then
                saved_main=
            else
                printf 'ERROR: restore /etc/sudoers from %s\n' "$saved_main" >&2
                saved_main=
            fi
        fi
        if [ "$user_changed" = yes ]; then
            if [ "$had_user" = yes ]; then
                if mv -f -- "$saved_user" "$user_file"; then
                    saved_user=
                else
                    printf 'ERROR: restore the sudoers user fragment from %s\n' "$saved_user" >&2
                    saved_user=
                fi
            else
                rm -f -- "$user_file"
            fi
        fi
    fi
    for temporary_file in "$staged_user" "$staged_main" "$check_main" "$saved_user" "$saved_main"; do
        [ -z "$temporary_file" ] || rm -f -- "$temporary_file"
    done
    exit "$status"
}
trap cleanup 0
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Refuse to make a pre-existing broken sudo configuration harder to diagnose.
visudo -c >/dev/null || die 'Existing sudoers configuration is invalid; repair it before running this helper.'

if ! getent passwd "$target_user" >/dev/null; then
    password=${PASSWORD-}
    case "$password" in
        *:*) die 'PASSWORD must not contain a colon.' ;;
        *'
'*) die 'PASSWORD must not contain a newline.' ;;
    esac
    adduser --disabled-password --comment '' "$target_user"
    if [ -n "$password" ]; then
        printf '%s:%s\n' "$target_user" "$password" | chpasswd
    fi
fi
# PASSWORD is deliberately ignored for an existing account.
account=$(getent passwd "$target_user") || die 'Cannot look up the account after creation.'
IFS=: read -r account_name unused account_uid account_gid unused account_home account_shell <<EOF
$account
EOF
[ "$account_name" = "$target_user" ] || die 'Account lookup returned an unexpected user.'
case "$account_home" in /*) ;; *) die 'The account has no absolute home directory.' ;; esac

staged_user=$(mktemp "$sudoers_dir/.${target_user}.new.XXXXXX")
if [ "$sudo_nopass" = yes ]; then
    printf '%s ALL=(ALL:ALL) NOPASSWD:ALL\n' "$target_user" > "$staged_user"
else
    printf '%s ALL=(ALL:ALL) ALL\n' "$target_user" > "$staged_user"
fi
chown root:root "$staged_user"
chmod 0440 "$staged_user"
visudo -cf "$staged_user" >/dev/null || die 'The staged sudoers fragment is invalid.'

staged_main=$(mktemp /etc/.sudoers.new.XXXXXX)
cp -p -- "$sudoers" "$staged_main"
if ! grep -Eq '^[[:space:]]*[#@]includedir[[:space:]]+"?/etc/sudoers\.d/?"?([[:space:]]*(#.*)?)?$' "$sudoers"; then
    printf '\n@includedir /etc/sudoers.d\n' >> "$staged_main"
fi
chown root:root "$staged_main"
chmod 0440 "$staged_main"

# Check the entire configuration with the candidate rule included explicitly.
# The hidden staged fragment is ignored by an ordinary includedir scan.
check_main=$(mktemp /etc/.sudoers.check.XXXXXX)
cp -p -- "$staged_main" "$check_main"
printf '\n@include "%s"\n' "$staged_user" >> "$check_main"
visudo -cf "$check_main" >/dev/null || die 'The complete staged sudoers configuration is invalid.'

if [ -f "$user_file" ]; then
    had_user=yes
    saved_user=$(mktemp "$sudoers_dir/.${target_user}.previous.XXXXXX")
    cp -p -- "$user_file" "$saved_user"
fi
saved_main=$(mktemp /etc/.sudoers.previous.XXXXXX)
cp -p -- "$sudoers" "$saved_main"

if ! cmp -s -- "$staged_user" "$user_file" || [ "$(stat -c '%a:%u:%g' "$user_file" 2>/dev/null || :)" != 440:0:0 ]; then
    user_changed=yes
    mv -f -- "$staged_user" "$user_file"
    staged_user=
fi
if ! cmp -s -- "$staged_main" "$sudoers" || [ "$(stat -c '%a:%u:%g' "$sudoers")" != 440:0:0 ]; then
    main_changed=yes
    mv -f -- "$staged_main" "$sudoers"
    staged_main=
fi
visudo -c >/dev/null || die 'Final sudoers validation failed; reverting the configuration.'
success=yes
printf 'Sudo privileges ready for %s (home: %s, passwordless: %s).\n' "$target_user" "$account_home" "$sudo_nopass"
