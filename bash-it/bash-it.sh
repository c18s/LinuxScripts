#!/bin/sh
# linuxscripts-bootstrap-api: 2
# Debian 13: install Bash-it and apply prompt fixes without replacing shell settings.
set -eu

die() { printf '%s\n' "bash-it: $*" >&2; exit 1; }
target_user=${USER:?USER is required}
LC_ALL=C
export LC_ALL
case "$target_user" in
    ''|[!a-z_]*|*[!a-z0-9_-]*) die 'USER must use a-z, 0-9, underscore or hyphen, starting with a letter or underscore.' ;;
esac
[ "${#target_user}" -le 32 ] || die 'USER must be at most 32 characters.'
for command_name in getent git bash mktemp flock; do
    command -v "$command_name" >/dev/null 2>&1 || die "Missing command: $command_name"
done
account=$(getent passwd "$target_user") || die "No such account: $target_user"
IFS=: read -r account_name unused target_uid target_gid unused target_home target_shell <<EOF
$account
EOF
[ "$account_name" = "$target_user" ] || die 'Account lookup returned an unexpected user.'
case "$target_home" in /|''|*/../*|*/..|*/./*|*/.) die 'Refusing an unsafe home directory.' ;; /*) ;; *) die 'Home must be an absolute path.' ;; esac
[ -d "$target_home" ] || die "Home directory is missing: $target_home"
# Refuse symlinks in the home path before any root-to-user handoff.
path_component=$target_home
while [ "$path_component" != / ]; do
    [ ! -L "$path_component" ] || die "Home path contains a symlink: $path_component"
    path_component=${path_component%/*}
    [ -n "$path_component" ] || path_component=/
done
current_uid=$(id -u)
[ "$current_uid" -eq 0 ] || [ "$current_uid" -eq "$target_uid" ] || die 'Run as root or as the requested account.'
if [ "$current_uid" -eq 0 ]; then
    command -v runuser >/dev/null 2>&1 || die 'Missing command: runuser'
fi
theme=dulcie
[ "$target_uid" -ne 0 ] || theme=binaryanomaly

as_target() {
    if [ "$current_uid" -eq 0 ]; then
        runuser -u "$target_user" -- env -i HOME="$target_home" USER="$target_user" LOGNAME="$target_user" PATH=/usr/local/bin:/usr/bin:/bin LC_ALL=C "$@"
    else
        env -i HOME="$target_home" USER="$target_user" LOGNAME="$target_user" PATH=/usr/local/bin:/usr/bin:/bin LC_ALL=C "$@"
    fi
}

# Pass data as positional arguments; never interpolate account data into shell code.
as_target /bin/sh -s -- "$target_home" "$theme" <<'TARGET_SCRIPT'
set -eu
umask 077
target_home=$1
theme=$2
die() { printf '%s\n' "bash-it: $*" >&2; exit 1; }
checkout=$target_home/.bash_it
backup_dir=$target_home/.bash-it-bootstrap-backup
lock_file=$target_home/.bash-it-bootstrap.lock

for config_name in .bashrc .bash_profile .profile; do
    config_file=$target_home/$config_name
    [ ! -L "$config_file" ] || die "Refusing a symlink at $config_file"
    if [ -e "$config_file" ]; then
        [ -f "$config_file" ] || die "$config_file must be a regular file."
    fi
done
[ ! -L "$checkout" ] || die "Refusing a symlink at $checkout"
[ ! -L "$backup_dir" ] || die "Refusing a symlink at $backup_dir"

has_source_hook() {
    for config_name in .bashrc .bash_profile .profile; do
        config_file=$target_home/$config_name
        if [ -f "$config_file" ] && grep -Eq '^[[:space:]]*(source|\.)[[:space:]].*(BASH_IT.*bash_it\.sh|\.bash_it/bash_it\.sh)' "$config_file"; then
            return 0
        fi
    done
    return 1
}
valid_checkout() {
    [ -d "$checkout" ] && [ ! -L "$checkout/.git" ] && [ -d "$checkout/.git" ] &&
    [ -f "$checkout/install.sh" ] && [ ! -L "$checkout/install.sh" ] &&
    [ -f "$checkout/bash_it.sh" ] && [ ! -L "$checkout/bash_it.sh" ] &&
    git -C "$checkout" rev-parse --is-inside-work-tree >/dev/null 2>&1
}
[ ! -L "$lock_file" ] || die "Refusing a symlink at $lock_file"
if [ -e "$lock_file" ]; then
    [ -f "$lock_file" ] || die "Unexpected lock path: $lock_file"
fi
exec 9> "$lock_file"
flock -n 9 || die 'Another Bash-it installation is active.'
clone_stage= backup_stage= rc_stage= login_stage= theme_stage= theme_backup_stage=
cleanup() {
    status=$?
    trap - 0 HUP INT TERM
    for temporary_dir in "$clone_stage" "$backup_stage"; do
        [ -z "$temporary_dir" ] || rm -rf -- "$temporary_dir"
    done
    [ -z "$rc_stage" ] || rm -f -- "$rc_stage"
    [ -z "$login_stage" ] || rm -f -- "$login_stage"
    [ -z "$theme_stage" ] || rm -f -- "$theme_stage"
    [ -z "$theme_backup_stage" ] || rm -f -- "$theme_backup_stage"
    exit "$status"
}
trap cleanup 0
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

fix_bobby_battery_spacing() {
    bobby_dir=$checkout/themes/bobby
    bobby_file=$bobby_dir/bobby.theme.bash
    [ ! -L "$checkout/themes" ] && [ ! -L "$bobby_dir" ] && [ ! -L "$bobby_file" ] ||
        die 'Refusing a symlink in the Bobby theme path.'
    [ -e "$bobby_file" ] || return 0
    [ -f "$bobby_file" ] || die 'The Bobby theme must be a regular file.'
    theme_stage=$(mktemp "$bobby_dir/.bobby.theme.XXXXXX")
    cp -p -- "$bobby_file" "$theme_stage"
    # Match only the known upstream line; preserve custom/previously fixed code.
    if awk '
        {
            line = $0
            sub(/^[[:space:]]*/, "", line)
            sub(/[[:space:]]*$/, "", line)
            if (line == "PS1=\"\\n$(battery_char) $(__bobby_clock)\"") {
                indent = $0
                sub(/[^[:space:]].*$/, "", indent)
                print indent "local __bobby_battery"
                print indent "__bobby_battery=$(battery_char) || __bobby_battery="
                print indent "PS1=\"\\n${__bobby_battery:+${__bobby_battery} }$(__bobby_clock)\""
                changed = 1
                next
            }
            print
        }
        END { if (!changed) exit 3 }
    ' "$bobby_file" > "$theme_stage"; then
        /bin/bash -n "$theme_stage" || die 'The patched Bobby theme failed syntax validation.'
    else
        patch_status=$?
        rm -f -- "$theme_stage"
        theme_stage=
        [ "$patch_status" -eq 3 ] || die 'Could not prepare the Bobby theme spacing fix.'
        return 0
    fi
    bobby_backup=$bobby_file.before-bootstrap
    if [ -e "$bobby_backup" ] || [ -L "$bobby_backup" ]; then
        [ -f "$bobby_backup" ] && [ ! -L "$bobby_backup" ] || die 'The Bobby theme backup must be a regular file.'
    else
        theme_backup_stage=$(mktemp "$bobby_dir/.bobby.backup.XXXXXX")
        cp -p -- "$bobby_file" "$theme_backup_stage"
        ln -- "$theme_backup_stage" "$bobby_backup"
        rm -f -- "$theme_backup_stage"
        theme_backup_stage=
    fi
    mv -f -- "$theme_stage" "$bobby_file"
    theme_stage=
    printf '%s\n' 'Fixed Bobby prompt spacing when the battery display is hidden.'
}

if [ -e "$checkout" ]; then
    valid_checkout || die "An incomplete or unexpected checkout exists at $checkout; inspect it before retrying."
    has_source_hook || die 'An existing Bash-it checkout has no recognized startup source hook. Complete that setup manually or move the checkout aside; existing files have been preserved.'
    fix_bobby_battery_spacing
    printf 'Bash-it is already installed for %s; preserving configuration and theme selection.\n' "$USER"
    exit 0
fi
if has_source_hook; then
    die 'A Bash-it startup hook exists but its checkout is missing. Inspect this partial setup before retrying.'
fi

# Keep a single, complete backup before the first change to startup files.
if [ -e "$backup_dir" ]; then
    [ -d "$backup_dir" ] && [ -f "$backup_dir/complete" ] && [ ! -L "$backup_dir/complete" ] || die "An incomplete backup exists at $backup_dir; inspect it before retrying."
else
    backup_stage=$(mktemp -d "$target_home/.bash-it-backup.XXXXXX")
    for config_name in .bashrc .bash_profile .profile; do
        config_file=$target_home/$config_name
        [ ! -f "$config_file" ] || cp -p -- "$config_file" "$backup_stage/$config_name"
    done
    printf 'Original startup files saved before Bash-it installation.\n' > "$backup_stage/complete"
    mv -- "$backup_stage" "$backup_dir"
    backup_stage=
fi

clone_stage=$(mktemp -d "$target_home/.bash-it-clone.XXXXXX")
git clone --depth=1 https://github.com/Bash-it/bash-it.git "$clone_stage/repository"
# Clone into staging so interrupted downloads do not occupy the final path.
mv -- "$clone_stage/repository" "$checkout"
valid_checkout || die 'The new checkout is incomplete; inspect it before retrying.'
HOME=$target_home /bin/bash "$checkout/install.sh" --silent --no-modify-config
fix_bobby_battery_spacing

config_file=$target_home/.bashrc
rc_stage=$(mktemp "$target_home/.bashrc.bootstrap.XXXXXX")
if [ -f "$config_file" ]; then
    cp -p -- "$config_file" "$rc_stage"
else
    chmod 0644 "$rc_stage"
fi
cat >> "$rc_stage" <<'BASHRC_HEAD'

# >>> Bash-it: Debian bootstrap >>>
export BASH_IT="$HOME/.bash_it"
if [ -z "${BASH_IT_THEME+x}" ]; then
BASHRC_HEAD
printf "    export BASH_IT_THEME='%s'\n" "$theme" >> "$rc_stage"
cat >> "$rc_stage" <<'BASHRC_TAIL'
fi
if [ -f "$BASH_IT/bash_it.sh" ]; then
    . "$BASH_IT/bash_it.sh"
fi
# <<< Bash-it: Debian bootstrap <<<
BASHRC_TAIL
/bin/bash -n "$rc_stage" || die 'The resulting .bashrc has a syntax error; original startup files were preserved.'

# Debian's normal .profile already sources .bashrc. Honor an existing login file.
if [ -f "$target_home/.bash_profile" ]; then
    login_file=$target_home/.bash_profile
elif [ -f "$target_home/.profile" ]; then
    login_file=$target_home/.profile
else
    login_file=$target_home/.bash_profile
fi
if [ ! -f "$login_file" ] || ! grep -Eq '^[[:space:]]*(source|\.)[[:space:]].*\.bashrc' "$login_file"; then
    login_stage=$(mktemp "$target_home/.bash-login.bootstrap.XXXXXX")
    if [ -f "$login_file" ]; then
        cp -p -- "$login_file" "$login_stage"
    else
        chmod 0644 "$login_stage"
    fi
    cat >> "$login_stage" <<'LOGIN_HOOK'

# Load interactive Bash settings for login shells.
if [ -n "${BASH_VERSION-}" ]; then
    case $- in
        *i*) [ ! -f "$HOME/.bashrc" ] || . "$HOME/.bashrc" ;;
    esac
fi
LOGIN_HOOK
    /bin/bash -n "$login_stage" || die 'The resulting login profile has a syntax error; original startup files were preserved.'
fi
# Validate every candidate first. Commit the source hook last, so an interrupted
# earlier step remains an explicit partial setup on the next run.
if [ -n "$login_stage" ]; then
    mv -f -- "$login_stage" "$login_file"
    login_stage=
fi
mv -f -- "$rc_stage" "$target_home/.bashrc"
rc_stage=
has_source_hook || die 'Installation did not leave a recognized startup source hook.'
printf 'Bash-it installed for %s. Original startup files: %s\n' "$USER" "$backup_dir"
TARGET_SCRIPT
