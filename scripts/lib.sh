#!/usr/bin/env bash
# Shared helpers. Sourced by the other scripts; not executable on its own.

# shellcheck disable=SC2034
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
    C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'
else
    C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""
fi

step()  { printf '\n%s==> %s%s\n' "${C_BOLD}${C_BLUE}" "$*" "${C_RESET}"; }
info()  { printf '    %s\n' "$*"; }
ok()    { printf '    %s✓%s %s\n' "${C_GREEN}" "${C_RESET}" "$*"; }
warn()  { printf '    %s!%s %s\n' "${C_YELLOW}" "${C_RESET}" "$*"; }
fail()  { printf '\n%s✗ %s%s\n' "${C_RED}${C_BOLD}" "$*" "${C_RESET}" >&2; exit 1; }
dim()   { printf '    %s%s%s\n' "${C_DIM}" "$*" "${C_RESET}"; }

require() {
    for cmd in "$@"; do
        command -v "${cmd}" >/dev/null 2>&1 || fail "'${cmd}' is required but not on PATH."
    done
}

# Run a command on a lab VM through Vagrant.
on_vm() {
    local host="$1"; shift
    (cd "${REPO_ROOT}" && vagrant ssh "${host}" -c "$*" 2>/dev/null)
}

confirm() {
    [ "${ASSUME_YES:-0}" = "1" ] && return 0
    printf '    %s [y/N] ' "$1"
    read -r reply
    [[ "${reply}" =~ ^[Yy] ]]
}
