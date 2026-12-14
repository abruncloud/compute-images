#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

if [[ $# != 6 || $(id -u) != 0 ]]; then
    echo "usage: sudo bash $0 BASE_DIR ABRUN_GUEST NEW_OUTPUT_DIR RECIPE_COMMIT GUEST_SOURCE_COMMIT GUEST_SHA256" >&2
    exit 2
fi

base=$(realpath -e -- "$1")
agent=$(realpath -e -- "$2")
output=$(realpath -m -- "$3")
recipe_commit=$4
public_key=$(dirname -- "$(realpath -e -- "${BASH_SOURCE[0]}")")/2026-11-20-systemd-public.pem
guest_source_commit=$5
agent_sha=$6
kernel_sha=58fc113e5c4d70cc7297a0c216de15d4442519722759d905e770bdd03aeb5c6b
metadata_sha=51d5385569ae2e74d12da736dcb4dbc1ae14764eb9fb975fba8c4f604ed5bf4c
base_manifest_sha=ee08ee1fd6fd6a244ecddf26184dab11caf0a0ecbca280b32226fe9129c1b4af
base_disk_sha=824ab344c34c6796bcd4fbdde80193de1f19d654dd4223df8cb96a07ceaf0435
base_gzip_sha=7236399093b1c9b0b959118a788aa2bdacfd5b8546fa6501df283ba0f4c13ee2
base_signer_sha=169203ea182058d5ac7af0e4defac2def39c0f2042e59e3959546d466e1559ce
base_tag=fleet-debian13-amd64-2026-11-20-systemd
base_url="https://github.com/abruncloud/compute-images/releases/download/$base_tag"
test "$(uname -m)" = x86_64
[[ $recipe_commit =~ ^[0-9a-f]{40}$ && $guest_source_commit =~ ^[0-9a-f]{40}$ &&
    $agent_sha =~ ^[0-9a-f]{64}$ && ! -e $output ]]

verify() {
    printf '%s  %s\n' "$1" "$2" | sha256sum --check --strict
}

verify "$base_manifest_sha" "$base/developer.manifest"
test "$(openssl pkey -pubin -in "$public_key" -outform DER | sha256sum | cut -d ' ' -f 1)" = "$base_signer_sha"
openssl pkeyutl -verify -rawin -pubin -inkey "$public_key" \
    -in "$base/developer.manifest" -sigfile "$base/developer.manifest.sig"
printf 'abrun-image-v1\nx86_64\n1\n%s\t4294967296\t%s/root.ext4.gz\n%s\t9388544\t%s/Image\n' \
    "$base_disk_sha" "$base_url" "$kernel_sha" "$base_url" | cmp - "$base/developer.manifest"
test "$(stat -c %s "$base/root.ext4.gz")" = 459416184
test "$(stat -c %s "$base/Image")" = 9388544
verify "$base_gzip_sha" "$base/root.ext4.gz"
verify "$kernel_sha" "$base/Image"
verify "$metadata_sha" "$base/kernel-builtin-metadata.tar.gz"
verify "$agent_sha" "$agent"
elf=$(readelf -h "$agent")
headers=$(readelf -lW "$agent")
dynamic=$(readelf -dW "$agent")
grep -Eq 'Class:[[:space:]]+ELF64$' <<<"$elf"
grep -Eq 'Data:.*little endian$' <<<"$elf"
test "$(awk -F ':[[:space:]]*' '/Machine:/ { print $2 }' <<<"$elf")" = 'Advanced Micro Devices X86-64'
[[ $headers == *' LOAD '* && $headers != *INTERP* && $dynamic != *'(NEEDED)'* ]]

work=$(mktemp -d --tmpdir="$(dirname -- "$output")" fleet-zsh.XXXXXXXX)
root=$work/root
disk=$work/root.ext4
stage=$work/release
mkdir -- "$root" "$stage"
cleanup() {
    if mountpoint -q "$root"; then umount "$root" || return; fi
    rm -rf -- "$work"
}
trap cleanup EXIT
trap 'printf "Image recipe failed at line %s\n" "$LINENO" >&2' ERR
set -E

gzip -dc "$base/root.ext4.gz" | dd of="$disk" bs=1M iflag=fullblock conv=sparse status=none
test "$(stat -c %s "$disk")" = 4294967296
verify "$base_disk_sha" "$disk"
e2fsck -fn "$disk"
truncate -s 5368709120 "$disk"
resize2fs "$disk"
mount -o loop "$disk" "$root"

units=$root/etc/systemd/system
preserved=(
    etc/ssh/sshd_config etc/nsswitch.conf usr/lib/systemd/system/ssh.service
    etc/systemd/system/abrun-guest.service etc/systemd/system/abrun-ssh.path
)
(
    cd "$root"
    find etc/pam.d -type f -print0 | sort -z | xargs -0 sha256sum
    sha256sum "${preserved[@]}"
) > "$work/preserved"

# Install with Debian archive authentication and suppress package service startup inside the build.
sources=/etc/apt/sources.list
test ! -e "$root/usr/sbin/policy-rc.d"
printf '#!/bin/sh\nexit 101\n' > "$root/usr/sbin/policy-rc.d"
chmod 0755 "$root/usr/sbin/policy-rc.d"
rm -f -- "$root/etc/resolv.conf"
install -m 0644 /etc/resolv.conf "$root/etc/resolv.conf"
cat > "$root$sources" <<'APT'
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] http://mirror.arvancloud.ir/debian trixie main
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] http://mirror.arvancloud.ir/debian trixie-updates main
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] http://mirror.arvancloud.ir/debian-security trixie-security main
APT
apt=(chroot "$root" /usr/bin/env DEBIAN_FRONTEND=noninteractive apt-get
    -o Dir::Etc::sourcelist="$sources" -o Dir::Etc::sourceparts=-
    -o Acquire::AllowInsecureRepositories=false -o APT::Get::AllowUnauthenticated=false
    -o Acquire::Languages=none -o Acquire::Retries=2 -o DPkg::Use-Pty=0)
"${apt[@]}" -o APT::Update::Error-Mode=any update
"${apt[@]}" --yes --no-install-recommends install nano vim zsh
"${apt[@]}" clean
find "$root/var/lib/apt/lists" -type f -delete
cp -- "$root$sources" "$work/debian.list"
rm -- "$root/usr/sbin/policy-rc.d"
: > "$root/etc/resolv.conf"

chroot "$root" usermod --shell /usr/bin/zsh abrun
IFS=: read -r guest_user _ guest_uid guest_gid _ guest_home guest_shell < <(chroot "$root" getent passwd abrun)
test "$guest_user" = abrun
test "$guest_home" = /home/abrun
test "$guest_shell" = /usr/bin/zsh
test -x "$root/usr/bin/zsh"
test -d "$root$guest_home"
oh_my_zsh_commit=8ba0ed4edeee39d4a00796279362a131056ad809
oh_my_zsh_sha256=d5df8ccd798a2acbf5e3c10fb188d813af0d47da123457f8c2ff2ad59cc7fecc
oh_my_zsh_repo=$work/oh-my-zsh.git
oh_my_zsh_archive=$work/oh-my-zsh.tar
oh_my_zsh_dir=$root/usr/local/share/oh-my-zsh
git init --quiet --bare --template= "$oh_my_zsh_repo"
git --git-dir="$oh_my_zsh_repo" -c fetch.fsckObjects=true \
    -c protocol.allow=never -c protocol.https.allow=always fetch --quiet --no-tags --depth=1 \
    https://github.com/ohmyzsh/ohmyzsh.git "$oh_my_zsh_commit"
test "$(git --git-dir="$oh_my_zsh_repo" rev-parse FETCH_HEAD)" = "$oh_my_zsh_commit"
git --git-dir="$oh_my_zsh_repo" -c tar.umask=0022 archive --format=tar --prefix=oh-my-zsh/ \
    --output="$oh_my_zsh_archive" "$oh_my_zsh_commit"
printf '%s  %s\n' "$oh_my_zsh_sha256" "$oh_my_zsh_archive" | sha256sum --check --strict
install -d -m 0755 "$oh_my_zsh_dir"
tar --extract --file "$oh_my_zsh_archive" --directory "$oh_my_zsh_dir" \
    --strip-components=1 --no-same-owner --no-same-permissions
test -r "$oh_my_zsh_dir/oh-my-zsh.sh"

cat > "$work/abrun-zsh.sh" <<'ABRUN_ZSH'
# Managed interactive defaults for Abrun machines.
[[ -o interactive ]] || return 0

if [[ -z ${ZSH:-} && -r /usr/local/share/oh-my-zsh/oh-my-zsh.sh ]]; then
    ZSH=/usr/local/share/oh-my-zsh
    ZSH_THEME=
    plugins=(git docker)
    zstyle ':omz:update' mode disabled
    source "$ZSH/oh-my-zsh.sh"
fi

if (( $+commands[abrun] && $+functions[compdef] )) && [[ -z ${_comps[abrun]-} ]]; then
    _abrun_load_completion() {
        local completion_script
        completion_script=$(command abrun completion zsh 2>/dev/null) || return 1
        eval "$completion_script" || return 1
        local handler=${_comps[abrun]-}
        [[ -n $handler && $handler != _abrun_load_completion ]] || return 1
        "$handler" "$@"
    }
    compdef _abrun_load_completion abrun abr
fi

if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
    PROMPT='%F{cyan}%m%f %F{yellow}%2~%f %F{green}%#%f '
    alias ls='ls --color=auto'
    alias grep='grep --color=auto'
else
    PROMPT='%m %2~ %# '
fi
alias ll='ls -alF'
ABRUN_ZSH
install -Dm0644 "$work/abrun-zsh.sh" "$root/usr/local/libexec/abrun-zsh.sh"
printf '. /usr/local/libexec/abrun-zsh.sh\n' > "$work/zshrc"
install -o "$guest_uid" -g "$guest_gid" -m 0600 "$work/zshrc" "$root$guest_home/.zshrc"
install -m 0644 "$work/zshrc" "$root/etc/skel/.zshrc"
test "$(stat -c '%u:%g:%a' "$root$guest_home/.zshrc")" = "$guest_uid:$guest_gid:600"

install -d -m 0755 "$root/etc/docker"
docker_config=$root/etc/docker/daemon.json
if [[ -f $docker_config ]]; then
    jq -e --arg mirror https://docker.arvancloud.ir '
        if type != "object" then error("Expected a Docker daemon config object") else . end
        | (."registry-mirrors" // []) as $existing
        | if ($existing | type) != "array" then error("Expected an array of Docker registry mirrors") else . end
        | ."registry-mirrors" = ([$mirror] + ($existing | map(select(. != $mirror))))
    ' "$docker_config" > "$work/daemon.json"
else
    printf '{\n  "registry-mirrors": ["https://docker.arvancloud.ir"]\n}\n' > "$work/daemon.json"
fi
install -m 0644 "$work/daemon.json" "$docker_config"

printf 'LANG=C.UTF-8\n' > "$work/locale.conf"
install -m 0644 "$work/locale.conf" "$root/etc/locale.conf"
install -m 0644 "$work/locale.conf" "$root/etc/default/locale"
cat > "$work/sshd-defaults" <<'SSHD'
# OpenSSH sets this for interactive logins and remote commands.
SetEnv LANG=C.UTF-8 LC_CTYPE=C.UTF-8
# Debian PAM displays /etc/motd once for an interactive login.
PrintMotd no
PrintLastLog no
SSHD
install -Dm0644 "$work/sshd-defaults" "$root/etc/ssh/sshd_config.d/01-abrun-guest-defaults.conf"
grep -Eq '^[[:space:]]*session[[:space:]].*[[:space:]]pam_motd\.so([[:space:]]|$)' "$root/etc/pam.d/sshd"
cat > "$work/abrun-welcome" <<'ABRUN_WELCOME'
#!/bin/sh

# Invoked only from an interactive SSH login profile. Every optional probe runs
# independently under the same short deadline so it cannot delay the prompt.

cpu_usage() {
    [ -r /proc/stat ] || return
    {
        head -n 1 /proc/stat
        sleep 0.1
        head -n 1 /proc/stat
    } | awk '
        $1 == "cpu" {
            total = $2 + $3 + $4 + $5 + $6 + $7 + $8 + $9
            idle = $5 + $6
            if (NR == 2 && total > previous_total)
                printf "%.0f%%", 100 * (1 - (idle - previous_idle) / (total - previous_total))
            previous_total = total
            previous_idle = idle
        }
    '
}

memory_usage() {
    [ -r /proc/meminfo ] || return
    awk '
        $1 == "MemTotal:" { total = $2 }
        $1 == "MemAvailable:" { available = $2; found = 1 }
        END { if (total && found) printf "%.0f%%", 100 * (total - available) / total }
    ' /proc/meminfo
}

container_count() {
    if ! command -v docker >/dev/null 2>&1; then
        printf 'Not installed'
    elif containers=$(docker ps --quiet 2>/dev/null); then
        if [ -n "$containers" ]; then
            printf '%s\n' "$containers" | awk 'END { print NR }'
        else
            printf 0
        fi
    fi
}

valid_origin() {
    case "$1" in
        ''|*[!0-9a-fA-F.:]*) return 1 ;;
    esac
    [ "${#1}" -le 45 ]
}

ssh_origin() (
    read -r remote remote_port local_ip local_port extra <<EOF
${SSH_CONNECTION:-}
EOF
    [ "$local_port" = 22 ] && [ -z "$extra" ] || exit
    key=${remote}_${remote_port}_${local_ip}_${local_port}
    case "$key" in *[!0-9._]*) exit ;; esac
    file=/run/abrun-ssh-origins/$key
    [ -f "$file" ] && [ -r "$file" ] || exit
    read -r pid origin extra < "$file" || exit
    case "$pid" in ''|*[!0-9]*) exit ;; esac
    [ -z "$extra" ] && valid_origin "$origin" || exit
    read -r process < "/proc/$pid/comm" && [ "$process" = abrun-guest ] || exit
    printf '%s' "$origin"
)

previous_ssh_login() (
    umask 077
    state=${XDG_STATE_HOME:-"$HOME/.local/state"}/abrun
    mkdir -p -- "$state" && [ ! -L "$state" ] || exit
    exec 9>>"$state/ssh-login.lock"
    flock -w 0.1 9 || exit

    now=$(date +%s) || exit
    record=$state/ssh-login
    previous=
    previous_origin=
    if [ -f "$record" ] && [ ! -L "$record" ]; then
        read -r previous previous_origin < "$record"
    fi
    origin=$(ssh_origin)
    pending=$(mktemp "$state/.ssh-login.XXXXXXXX") || exit
    trap 'rm -f -- "$pending"' EXIT
    printf '%s %s\n' "$now" "$origin" > "$pending" && mv -fT -- "$pending" "$record" || exit
    case "$previous" in
        ''|0*|*[!0-9]*) printf 'First tracked login'; exit ;;
    esac
    [ "${#previous}" -le "${#now}" ] && [ "$previous" -le "$now" ] || exit
    elapsed=$((now - previous))
    if [ "$elapsed" -lt 60 ]; then
        printf 'Just now'
    else
        if [ "$elapsed" -lt 3600 ]; then
            value=$((elapsed / 60)) unit=minute
        elif [ "$elapsed" -lt 86400 ]; then
            value=$((elapsed / 3600)) unit=hour
        else
            value=$((elapsed / 86400)) unit=day
        fi
        [ "$value" -eq 1 ] || unit=${unit}s
        printf '%s %s ago' "$value" "$unit"
    fi
    if valid_origin "$previous_origin"; then
        printf '\n%s' "$previous_origin"
    fi
)


if [ "${1:-}" = --metric ]; then
    case "${2:-}" in
        cpu) cpu_usage ;;
        memory) memory_usage ;;
        disk) LC_ALL=C df -P / | awk 'NR == 2 { print $5 }' ;;
        containers) container_count ;;
        login) previous_ssh_login ;;
        *) exit 1 ;;
    esac
    exit
fi

printf '\n'
color=
if [ "${TERM:-dumb}" != dumb ] && [ -z "${NO_COLOR+x}" ]; then
    color=1
    printf '\033[90m'
fi
cat <<'LOGO'
       _                          _
  __ _| |__  _ __   _ __ _   _ _ __
 / _` | '_ \| '__| | '__| | | | '_ \
| (_| | |_) | |  _ | |  | |_| | | | |
 \__,_|_.__/|_| (_)|_|   \__,_|_| |_|
LOGO
[ -z "$color" ] || printf '\033[0m'

values=
if values=$(mktemp -d "${TMPDIR:-/tmp}/abrun-welcome.XXXXXXXX" 2>/dev/null); then
    trap 'for field in cpu memory disk containers login; do rm -f -- "$values/$field"; done; rmdir -- "$values"' EXIT
    for field in cpu memory disk containers login; do
        (
            result=$(timeout -k 0.05s 0.25s /bin/sh "$0" --metric "$field" 2>/dev/null) || result=
            printf '%s\n' "$result"
        ) > "$values/$field" &
    done
    wait
fi

row() {
    value=
    if [ -n "$values" ]; then
        IFS= read -r value < "$values/$2"
    fi
    printf '%-21s %18s\n' "$1" "${value:-—}"
}

printf '\n%s\n' '----------------------------------------'
row CPU cpu
row Memory memory
row Disk disk
row 'Running containers' containers
row 'Previous SSH login' login
if [ -n "$values" ] && {
    IFS= read -r login_age && IFS= read -r login_origin
} < "$values/login" && valid_origin "$login_origin"; then
    printf '%-21s %18s\n' 'Previous login IP' "$login_origin"
fi
printf '%s\n\n' '----------------------------------------'
ABRUN_WELCOME
cat > "$work/welcome-profile" <<'ABRUN_WELCOME_PROFILE'
# The built-in greeting runs once for interactive SSH logins.
case $- in *i*) ;; *) return 0 ;; esac
[ -t 1 ] && [ -n "${SSH_TTY:-}" ] && [ ! -e "$HOME/.hushlogin" ] &&
    [ -z "${ABRUN_WELCOME_SHOWN:-}" ] || return 0
export ABRUN_WELCOME_SHOWN=1
/usr/local/libexec/abrun-welcome || :
ABRUN_WELCOME_PROFILE
install -Dm0755 "$work/abrun-welcome" "$root/usr/local/libexec/abrun-welcome"
install -Dm0644 "$work/welcome-profile" "$root/etc/profile.d/90-abrun-welcome.sh"
printf '\n. /etc/profile.d/90-abrun-welcome.sh\n' >> "$root/etc/zsh/zprofile"
: > "$work/motd"
install -m 0644 "$work/motd" "$root/etc/motd"
if [[ -f $root/etc/update-motd.d/10-uname ]]; then
    chmod a-x "$root/etc/update-motd.d/10-uname"
fi
zsh_version=$(chroot "$root" dpkg-query -W -f='${Version}' zsh)
if ! timeout 15s unshare --pid --fork --kill-child --mount --propagation private \
    --mount-proc="$root/proc" -- chroot "$root" runuser -u abrun -- \
    /usr/bin/env -u ZDOTDIR -u ZSH -u LC_ALL LANG=C.UTF-8 TERM=dumb \
    XDG_CACHE_HOME="$guest_home/.abrun-zsh-probe" ZSH_COMPDUMP="$guest_home/.abrun-zsh-probe/zcompdump" /usr/bin/zsh -lic \
    '(( $+functions[compdef] )) || exit 1; print -P -- "$PROMPT"; locale charmap' </dev/null > "$work/zsh-output" 2> "$work/zsh-errors" ||
    [[ $(tail -n1 "$work/zsh-output") != UTF-8 || $(wc -l < "$work/zsh-output") -ne 2 || -s $work/zsh-errors ]]; then
    cat "$work/zsh-output" "$work/zsh-errors" >&2
    exit 1
fi
rm -rf -- "$root$guest_home/.abrun-zsh-probe"

remove_units=(
    dbus-org.freedesktop.network1.service
    dbus-org.freedesktop.resolve1.service
    multi-user.target.wants/systemd-networkd.service
    network-online.target.wants/systemd-networkd-wait-online.service
    sockets.target.wants/systemd-networkd.socket
    sysinit.target.wants/systemd-network-generator.service
    sysinit.target.wants/systemd-resolved.service
    systemd-networkd.service.d/abrun-gate.conf
    abrun-dhcp-gate.service
)
masks=(
    systemd-networkd.service systemd-networkd.socket
    systemd-networkd-wait-online.service systemd-network-generator.service
    systemd-resolved.service dbus-org.freedesktop.network1.service
    dbus-org.freedesktop.resolve1.service
)
for path in "${remove_units[@]}"; do rm -f -- "$units/$path"; done
rm -f -- "$root/usr/local/libexec/abrun-dhcp-gate" \
    "$root/etc/systemd/network/10-abrun.network" "$root/etc/systemd/resolved.conf.d/10-abrun.conf"
for unit in "${masks[@]}"; do ln -sfn /dev/null "$units/$unit"; done
ln -sfn /dev/null "$root/etc/tmpfiles.d/systemd-resolve.conf"
install -Dm0755 "$agent" "$root/usr/local/bin/abrun-guest"
printf 'static\n' > "$root/etc/abrun/static-network"
chmod 0644 "$root/etc/abrun/static-network"
printf 'v1\n' > "$work/pico-template"
install -o root -g root -m 0444 "$work/pico-template" "$root/etc/abrun/pico-template"
install -d -m 0755 "$units/abrun-guest.service.d"
# The guest can answer Fleet as soon as its writable root is mounted.
cat > "$work/early-start.conf" <<'UNIT'
[Unit]
DefaultDependencies=no
After=systemd-remount-fs.service
Before=local-fs.target basic.target shutdown.target
Conflicts=shutdown.target
UNIT
install -m 0644 "$work/early-start.conf" "$units/abrun-guest.service.d/early-start.conf"
cat > "$work/static-network.conf" <<'UNIT'
[Service]
ExecStartPre=/usr/sbin/ip link set dev lo up
ExecStartPre=/bin/sh -c 'echo 0 2147483647 > /proc/sys/net/ipv4/ping_group_range'
UNIT
install -m 0644 "$work/static-network.conf" "$units/abrun-guest.service.d/static-network.conf"

# Grow the thin clone during boot and finish before OpenSSH accepts logins.
cat > "$work/abrun-grow-root.service" <<'UNIT'
[Unit]
Description=Grow the Abrun root filesystem
DefaultDependencies=no
Requires=systemd-remount-fs.service
After=systemd-remount-fs.service
Before=docker.service containerd.service shutdown.target
Conflicts=shutdown.target

[Service]
Type=oneshot
ExecStart=/usr/sbin/resize2fs /dev/vda
RemainAfterExit=yes
UNIT
install -m 0644 "$work/abrun-grow-root.service" "$units/abrun-grow-root.service"
ln -s /etc/systemd/system/abrun-grow-root.service "$units/multi-user.target.wants/abrun-grow-root.service"
cat > "$work/ssh-root-growth.conf" <<'UNIT'
[Unit]
Requires=abrun-grow-root.service
After=abrun-grow-root.service
UNIT
install -Dm0644 "$work/ssh-root-growth.conf" "$units/ssh.service.d/abrun-root-growth.conf"

test "$(readlink "$root/usr/sbin/init")" = ../lib/systemd/systemd
for executable in /usr/bin/mount /usr/bin/ssh-keygen /usr/sbin/ip /usr/sbin/resize2fs /sbin/init; do
    chroot "$root" /usr/bin/test -x "$executable"
done
verify "$agent_sha" "$root/usr/local/bin/abrun-guest"
test "$(stat -c '%u:%g:%a' "$root/usr/local/bin/abrun-guest")" = 0:0:755
test "$(cat "$root/etc/abrun/static-network")" = static
test "$(stat -c '%u:%g:%a' "$root/etc/abrun/static-network")" = 0:0:644
test "$(stat -c '%u:%g:%a' "$root/etc/abrun/pico-template")" = 0:0:444
test -f "$root/etc/resolv.conf" && test ! -s "$root/etc/resolv.conf"
test "$(stat -c '%u:%g:%a' "$units/abrun-guest.service.d/static-network.conf")" = 0:0:644
test "$(readlink "$root/etc/tmpfiles.d/systemd-resolve.conf")" = /dev/null
for unit in "${masks[@]}"; do test "$(readlink "$units/$unit")" = /dev/null; done
for path in "${remove_units[@]:2}"; do test ! -e "$units/$path" && test ! -L "$units/$path"; done
for unit in abrun-guest.service abrun-ssh.path abrun-grow-root.service; do
    test "$(readlink "$units/multi-user.target.wants/$unit")" = "/etc/systemd/system/$unit"
done
(
    cd "$root"
    sha256sum --check --strict "$work/preserved"
)
test ! -e "$root/var/lib/abrun/static-network.json"
test -d "$root/var/lib/abrun/provision"
test -z "$(find "$root/var/lib/abrun/provision" -mindepth 1 -print -quit)"

chroot "$root" dpkg-query -W -f='${Package}\t${Version}\t${Status}\n' |
    awk -F '\t' '$3 == "install ok installed" { print $1 "\t" $2 }' | sort > "$stage/packages.tsv"
printf 'zsh\t%s\n' "$zsh_version" | grep -Fxf - "$stage/packages.tsv"
for package in nano vim; do
    grep -q "^$package"$'\t' "$stage/packages.tsv"
done
keyring_sha=$(sha256sum "$root/usr/share/keyrings/debian-archive-keyring.gpg" | cut -d ' ' -f 1)
keyring_version=$(chroot "$root" dpkg-query -W -f='${Version}' debian-archive-keyring)

# With an empty /etc/machine-id, systemd can reuse a standalone D-Bus machine ID.
rm -f -- "$root/etc/machine-id" "$root/var/lib/dbus/machine-id"
install -m 0444 /dev/null "$root/etc/machine-id"
ln -s /etc/machine-id "$root/var/lib/dbus/machine-id"

umount "$root"
e2fsck -fn "$disk"
test "$(stat -c %s "$disk")" = 5368709120
test "$(dumpe2fs -h "$disk" 2>/dev/null | awk '/^Block count:/ { print $3 }')" = 1310720
debugfs -R 'cat /etc/passwd' "$disk" 2>/dev/null |
    awk -F : -v user="$guest_user" -v shell="$guest_shell" '$1 == user && $7 == shell { found=1 } END { exit !found }'
for guest_file in \
    "abrun-zsh.sh:/usr/local/libexec/abrun-zsh.sh" "zshrc:/etc/skel/.zshrc" \
    "daemon.json:/etc/docker/daemon.json" \
    "zshrc:/home/abrun/.zshrc" "locale.conf:/etc/locale.conf" "locale.conf:/etc/default/locale" \
    "sshd-defaults:/etc/ssh/sshd_config.d/01-abrun-guest-defaults.conf" "motd:/etc/motd" \
    "welcome-profile:/etc/profile.d/90-abrun-welcome.sh" "abrun-welcome:/usr/local/libexec/abrun-welcome" \
    "debian.list:/etc/apt/sources.list" \
    "early-start.conf:/etc/systemd/system/abrun-guest.service.d/early-start.conf" \
    "static-network.conf:/etc/systemd/system/abrun-guest.service.d/static-network.conf" \
    "abrun-grow-root.service:/etc/systemd/system/abrun-grow-root.service" \
    "ssh-root-growth.conf:/etc/systemd/system/ssh.service.d/abrun-root-growth.conf"; do
    debugfs -R "cat ${guest_file#*:}" "$disk" 2>/dev/null | cmp - "$work/${guest_file%%:*}"
done
machine_id=$(debugfs -R 'stat /etc/machine-id' "$disk" 2>/dev/null)
dbus_machine_id=$(debugfs -R 'stat /var/lib/dbus/machine-id' "$disk" 2>/dev/null)
debugfs -R 'cat /etc/abrun/pico-template' "$disk" 2>/dev/null | cmp - "$work/pico-template"
if ! grep -Eq 'Type: regular[[:space:]]' <<< "$machine_id" ||
    ! grep -Eq 'Size:[[:space:]]+0$' <<< "$machine_id" ||
    ! grep -Fxq 'Fast link dest: "/etc/machine-id"' <<< "$dbus_machine_id"; then
    echo 'Expected an empty /etc/machine-id and a D-Bus symlink to it in the root image.' >&2
    exit 1
fi

cp -- "$base/Image" "$base/kernel-builtin-metadata.tar.gz" "$stage/"
gzip -1n -c -- "$disk" > "$stage/root.ext4.gz"
gzip -t -- "$stage/root.ext4.gz"
{
    printf 'source_commit\t%s\n' "$recipe_commit"
    printf 'guest_source_commit\t%s\n' "$guest_source_commit"
    printf 'architecture\tx86_64\nguest_agent_sha256\t%s\n' "$agent_sha"
    printf 'guest_network\tstatic\nguest_init\tsystemd\nguest_pico_template\tv1\n'
    printf 'kernel_release\t%s\n' "$base_tag"
    printf 'base_manifest_sha256\t%s\nbase_disk_sha256\t%s\n' "$base_manifest_sha" "$base_disk_sha"
    printf 'base_disk_gzip_sha256\t%s\nbase_signer_spki_sha256\t%s\n' "$base_gzip_sha" "$base_signer_sha"
    printf 'debian_archive_keyring\t%s\ndebian_archive_keyring_sha256\t%s\n' "$keyring_version" "$keyring_sha"
    printf 'oh_my_zsh_commit\t%s\noh_my_zsh_sha256\t%s\n' "$oh_my_zsh_commit" "$oh_my_zsh_sha256"
    printf 'e2fsprogs\t%s\nzsh\t%s\n' "$(dpkg-query -W -f='${Version}' e2fsprogs)" "$zsh_version"
} > "$stage/build-inputs.tsv"
{
    printf 'systemd init and static protocol-2 guest verified\n'
    printf 'Debian zsh %s, shell %s, ANSI prompt, UTF-8 login probe, abr.run interactive welcome\n' "$zsh_version" "$guest_shell"
    printf 'Nano, Vim, Oh My Zsh completion, and the ArvanCloud Docker mirror verified\n'
    printf 'Debian stable, updates and security use the signed ArvanCloud mirrors\n'
    printf 'Preserved SSH/PAM and startup checksums:\n'
    cat "$work/preserved"
    printf 'Early guest-agent startup and SSH gated on online ext4 growth verified in ext4\n'
    printf 'Empty provisioning directory verified\n'
    printf 'Empty machine ID, D-Bus symlink and Pico template opt-in verified in ext4\n'
} > "$stage/filesystem-evidence.txt"
(
    cd "$stage"
    printf '%s  root.ext4\n' "$(sha256sum "$disk" | cut -d ' ' -f 1)"
    sha256sum Image packages.tsv kernel-builtin-metadata.tar.gz
    printf '%s  abrun-guest\n' "$agent_sha"
) > "$stage/SHA256SUMS"
(
    cd "$stage"
    sha256sum root.ext4.gz Image kernel-builtin-metadata.tar.gz packages.tsv \
        build-inputs.tsv filesystem-evidence.txt SHA256SUMS > RELEASE-SHA256SUMS
)
chmod 0755 "$stage"
mv -T -- "$stage" "$output"
