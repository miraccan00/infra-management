#!/usr/bin/env bash
# Unseal Vault.
#
#   ./scripts/vault-unseal.sh
#
# Prompts for key shares one at a time, with the input hidden. Nothing is
# written to disk, echoed, or kept in shell history — the shares are passed
# straight to `vault operator unseal` over the SSH session and discarded.
#
# You will run this after every restart of the Vault VM. That is not friction
# to be engineered away: a Vault that comes back unsealed on its own is a Vault
# whose unseal material is sitting on the same machine as the ciphertext.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"

cd "${REPO_ROOT}"
require vagrant

VAULT_ENV='export VAULT_ADDR=https://127.0.0.1:8200 VAULT_CACERT=/opt/vault/tls/vault-ca.crt'

vault_on_host() { vagrant ssh vault -c "${VAULT_ENV}; $*" 2>/dev/null; }

step "Current status"
STATUS="$(vault_on_host 'vault status -format=json || true')"

if ! printf '%s' "${STATUS}" | grep -q '"initialized": true'; then
    fail "Vault is not initialized yet. Run ./scripts/vault-init.sh first."
fi

if printf '%s' "${STATUS}" | grep -q '"sealed": false'; then
    ok "Vault is already unsealed. Nothing to do."
    exit 0
fi

THRESHOLD="$(printf '%s' "${STATUS}" | sed -n 's/.*"t": \([0-9]*\).*/\1/p' | head -n1)"
THRESHOLD="${THRESHOLD:-3}"

warn "Vault is SEALED"
info "${THRESHOLD} key shares required"
echo

for i in $(seq 1 "${THRESHOLD}"); do
    # -s hides the input; the value never reaches the terminal or the history.
    printf '    Unseal key %d of %d: ' "${i}" "${THRESHOLD}"
    read -rs KEY
    echo

    if [ -z "${KEY}" ]; then
        fail "empty key — aborted"
    fi

    # Passed as an argument to the remote vault binary. It appears in that
    # host's process list for the lifetime of the command, which is the
    # accepted trade for not writing it to a file.
    if ! vagrant ssh vault -c "${VAULT_ENV}; vault operator unseal '${KEY}' >/dev/null" 2>/dev/null; then
        fail "that key was rejected — check it and start again"
    fi
    unset KEY
    ok "accepted (${i}/${THRESHOLD})"
done

echo
step "Verifying"
STATUS="$(vault_on_host 'vault status -format=json || true')"

if printf '%s' "${STATUS}" | grep -q '"sealed": false'; then
    ok "Vault is UNSEALED"
    info "External Secrets Operator can now read from it."
    info "If the app pods were stuck waiting on secrets: kubectl -n todo rollout restart deploy/todo-todo-app"
else
    fail "still sealed — the shares may not belong to this Vault"
fi
