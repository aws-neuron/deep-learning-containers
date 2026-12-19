#!/bin/bash

# Source this file in an Ubuntu ARM64 build with Python 3 and APT.
#   neuron_install_aarch64_apt PACKAGE[=VERSION]...
#   neuron_download_aarch64_wheels DIR [--pre] REQUIREMENT...
#   neuron_install_aarch64_wheels DIR [PIP_INSTALL_ARGS...]
#
# Downloads default to the public Neuron repositories and the jammy APT suite.
# Download all required Neuron wheels to a new or empty DIR with an existing parent.
# Wheel installation uses PyPI for remaining dependencies by default.

_neuron_aarch64_error() {
    printf '%s\n' "$*" >&2
    return 1
}

_neuron_aarch64_require_architecture() {
    if [[ "$(uname -m)" != aarch64 || "$(dpkg --print-architecture)" != arm64 ]]; then
        _neuron_aarch64_error 'Neuron installation requires an ARM64 image.'
        return 1
    fi
}

_neuron_aarch64_repo_host() {
    local setting=$1 default_host=$2 host
    if [[ -v NEURON_REPO_AUTH_FILE && ! -v $setting ]]; then
        _neuron_aarch64_error "Set $setting explicitly for an authenticated repository."
        return 1
    fi
    host="${!setting-$default_host}"
    if [[ ! "$host" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]]; then
        _neuron_aarch64_error "$setting must be a repository hostname."
        return 1
    fi
    printf '%s\n' "$host"
}

neuron_configure_repo_auth() {
    [[ $# == 1 && -n "${1:-}" ]] ||
        _neuron_aarch64_error 'Usage: neuron_configure_repo_auth SECRET_PATH' || return

    local secret=$1
    unset NEURON_REPO_AUTH_FILE || return
    if [[ ! -e "$secret" && ! -L "$secret" ]]; then
        return 0
    fi
    [[ -f "$secret" && -r "$secret" && -s "$secret" ]] ||
        _neuron_aarch64_error 'The repository secret must be a readable, nonempty file.' || return

    NEURON_REPO_AUTH_FILE="$secret" _neuron_aarch64_repo_host NEURON_APT_REPO '' >/dev/null || return
    NEURON_REPO_AUTH_FILE="$secret" _neuron_aarch64_repo_host NEURON_PIP_REPO '' >/dev/null || return
    export NEURON_REPO_AUTH_FILE="$secret"
}

_neuron_aarch64_workdir() {
    local temp_root="${TMPDIR:-/tmp}"
    if [[ -v NEURON_REPO_AUTH_FILE && "$(stat -f -c %T -- "$temp_root")" != tmpfs ]]; then
        _neuron_aarch64_error 'Repository authentication requires TMPDIR on tmpfs.'
        return 1
    fi
    mktemp -d -- "$temp_root/neuron-aarch64.XXXXXXXX"
}

_neuron_aarch64_write_auth() (
    local host=$1 client_auth=$2 apt_auth=${3:-}
    local credential user password escaped_user escaped_password
    if [[ ! -s "$NEURON_REPO_AUTH_FILE" ]] ||
        ! credential="$(<"$NEURON_REPO_AUTH_FILE")"; then
        _neuron_aarch64_error 'Cannot read the repository credential file.'
        return 1
    fi
    user="${credential%%:*}"
    password="${credential#*:}"
    if [[ "$credential" != *:* || -z "$user" || -z "$password" ||
        "$user" == *[[:space:]]* || "$password" == *[[:space:]]* ]]; then
        _neuron_aarch64_error 'Repository credentials require user:password without whitespace.'
        return 1
    fi

    umask 077
    escaped_user="${user//\\/\\\\}"
    escaped_user="${escaped_user//\"/\\\"}"
    escaped_password="${password//\\/\\\\}"
    escaped_password="${escaped_password//\"/\\\"}"
    if [[ -n "$apt_auth" ]]; then
        printf 'user = "%s:%s"\n' "$escaped_user" "$escaped_password" >"$client_auth" || return
        printf 'machine https://%s login %s password %s\n' \
            "$host" "$user" "$password" >"$apt_auth"
    else
        printf 'machine %s login "%s" password "%s"\n' \
            "$host" "$escaped_user" "$escaped_password" >"$client_auth"
    fi
)

neuron_install_aarch64_apt() (
    set +x
    set -o pipefail
    _neuron_aarch64_require_architecture || return
    (($#)) || _neuron_aarch64_error 'Usage: neuron_install_aarch64_apt PACKAGE...' || return

    local host work_dir source suite="${NEURON_APT_SUITE:-jammy}"
    local -a curl_auth=() apt_options
    host="$(_neuron_aarch64_repo_host NEURON_APT_REPO apt.repos.neuron.amazonaws.com)" || return
    [[ "$suite" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] ||
        _neuron_aarch64_error 'NEURON_APT_SUITE must be an APT suite name.' || return
    work_dir="$(_neuron_aarch64_workdir)" || return
    trap 'rm -rf -- "$work_dir"' EXIT

    mkdir -p -- "$work_dir/sources" "$work_dir/auth" "$work_dir/lists" || return
    for source in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
        if [[ -f "$source" ]]; then
            cp -- "$source" "$work_dir/sources/" || return
        fi
    done
    if [[ -v NEURON_REPO_AUTH_FILE ]]; then
        _neuron_aarch64_write_auth "$host" "$work_dir/curl.conf" "$work_dir/auth/neuron.conf" || return
        curl_auth=(--config "$work_dir/curl.conf")
    fi

    curl --disable --fail --silent --show-error --retry 3 --location \
        --proto '=https' --proto-redir '=https' "${curl_auth[@]}" \
        "https://$host/GPG-PUB-KEY-AMAZON-AWS-NEURON.PUB" |
        gpg --no-options --batch --dearmor >"$work_dir/neuron.gpg" || return
    chmod 755 "$work_dir" "$work_dir/lists" || return
    chmod 644 "$work_dir/neuron.gpg" || return
    printf 'deb [arch=arm64 signed-by=%s/neuron.gpg] https://%s %s main\n' \
        "$work_dir" "$host" "$suite" >"$work_dir/sources/neuron-aarch64.list" || return

    apt_options=(
        -o "Dir::Etc::sourceparts=$work_dir/sources"
        -o "Dir::Etc::netrc=$work_dir/auth.conf"
        -o "Dir::Etc::netrcparts=$work_dir/auth"
        -o "Dir::State::lists=$work_dir/lists"
    )
    apt-get "${apt_options[@]}" -o APT::Update::Error-Mode=any update || return
    apt-get "${apt_options[@]}" install -y --no-install-recommends -- "$@" || return
    apt-get clean || printf '%s\n' 'Could not clear the APT package cache.' >&2
)

neuron_download_aarch64_wheels() (
    set +x
    _neuron_aarch64_require_architecture || return
    if (($# < 2)) || [[ -z "$1" ]]; then
        _neuron_aarch64_error 'Usage: neuron_download_aarch64_wheels DIR [--pre] REQUIREMENT...'
        return 1
    fi
    local wheel_dir="${1%/}" host work_dir download_dir='' netrc=/dev/null
    local PIP_REPO_URL
    local -a prereleases=() wheels
    shift
    if [[ "$1" == --pre ]]; then
        prereleases=(--pre)
        shift
    fi
    if (($# == 0)) || [[ -z "$wheel_dir" ]]; then
        _neuron_aarch64_error 'A wheel destination and at least one requirement are required.'
        return 1
    fi

    host="$(_neuron_aarch64_repo_host NEURON_PIP_REPO pip.repos.neuron.amazonaws.com)" || return
    PIP_REPO_URL="https://${host}"
    work_dir="$(_neuron_aarch64_workdir)" || return
    trap 'rm -rf -- "$work_dir" "$download_dir"' EXIT
    if [[ -v NEURON_REPO_AUTH_FILE ]]; then
        prereleases=(--pre)
        netrc="$work_dir/.netrc"
        _neuron_aarch64_write_auth "$host" "$netrc" || return
    fi

    download_dir="$(mktemp -d -- "$wheel_dir.XXXXXXXX")" || return
    PIP_CONFIG_FILE=/dev/null NETRC="$netrc" \
        python3 -m pip --isolated --disable-pip-version-check --no-input download \
        --no-cache-dir --no-deps --only-binary=:all: "${prereleases[@]}" \
        --index-url "${PIP_REPO_URL}" --dest "$download_dir" -- "$@" || return

    shopt -s nullglob
    wheels=("$download_dir/"*.whl)
    ((${#wheels[@]})) || _neuron_aarch64_error 'No Neuron wheels were downloaded.' || return
    sha256sum -- "${wheels[@]}" || return
    mv -T -- "$download_dir" "$wheel_dir"
)

neuron_install_aarch64_wheels() (
    set +x
    _neuron_aarch64_require_architecture || return
    [[ -n "${1:-}" ]] || _neuron_aarch64_error 'Usage: neuron_install_aarch64_wheels DIR [PIP_INSTALL_ARGS...]' || return

    local wheel_dir=$1
    shift
    [[ "$wheel_dir" == /* ]] || wheel_dir="$PWD/$wheel_dir"
    shopt -s nullglob
    local -a wheels=("$wheel_dir/"*.whl)
    ((${#wheels[@]})) || _neuron_aarch64_error "No wheels in $wheel_dir." || return

    PIP_CONFIG_FILE=/dev/null NETRC=/dev/null \
        python3 -m pip --isolated --disable-pip-version-check --no-input install \
        --no-cache-dir --index-url "${PYPI_SIMPLE_URL:-https://pypi.org/simple/}" "$@" "${wheels[@]}"
)
