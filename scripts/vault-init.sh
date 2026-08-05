#!/usr/bin/env bash
# Initialize Vault — the one step that is deliberately manual.
#
#   ./scripts/vault-init.sh
#
# ────────────────────────────────────────────────────────────────────────────
# WHY THIS IS NOT PART OF THE PLAYBOOK
#
# `vault operator init` emits the unseal key shares and the initial root token
# exactly once, and they cannot be recovered afterwards. If Ansible ran it,
# those values would flow through Ansible's stdout, its log files, and whatever
# CI system invoked the playbook — which is exactly the exposure Vault exists
# to eliminate.
#
# So this script runs init, prints the material to YOUR terminal, and stops.
# It does not write the keys to disk, does not commit them, and does not
# unseal. What you do with them from there is your decision, which is the
# point.
# ────────────────────────────────────────────────────────────────────────────
#
# Key shares: 5, threshold 3. Shamir splitting means no single person can
# unseal alone; in a real environment the five shares go to five people.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"

cd "${REPO_ROOT}"
require vagrant

KEY_SHARES="${KEY_SHARES:-5}"
KEY_THRESHOLD="${KEY_THRESHOLD:-3}"

vault_on_host() {
    vagrant ssh vault -c "export VAULT_ADDR=https://127.0.0.1:8200 \
        VAULT_CACERT=/opt/vault/tls/vault-ca.crt; $*" 2>/dev/null
}

step "Checking Vault status"
STATUS="$(vault_on_host 'vault status -format=json || true')"

# `vault status` exits non-zero when Vault is sealed, hence the `|| true` above
# — but that also swallows the case where the command never spoke to Vault at
# all. Without this guard an empty STATUS simply failed the "initialized: true"
# test below and the script announced "Vault is running and not yet
# initialized", which is a conclusion drawn from an error rather than from data.
# It then went on to run `vault operator init` against a Vault it had not
# managed to read.
if ! printf '%s' "${STATUS}" | grep -q '"initialized"'; then
    warn "could not read Vault's status — the command returned nothing usable"
    dim "Run this to see the real error:"
    dim "  vagrant ssh vault -c 'export VAULT_ADDR=https://127.0.0.1:8200 \\"
    dim "    VAULT_CACERT=/opt/vault/tls/vault-ca.crt; vault status'"
    fail "refusing to initialize a Vault whose state is unknown"
fi

if printf '%s' "${STATUS}" | grep -q '"initialized": true'; then
    ok "Vault is already initialized"
    if printf '%s' "${STATUS}" | grep -q '"sealed": true'; then
        warn "It is SEALED. Run ./scripts/vault-unseal.sh with three of your key shares."
    else
        ok "and unsealed. Nothing to do here."
        info "Next: ./scripts/vault-configure.sh"
    fi
    exit 0
fi

info "Vault is running and not yet initialized."
echo
cat <<EOF
    About to run:  vault operator init -key-shares=${KEY_SHARES} -key-threshold=${KEY_THRESHOLD}

    This prints ${KEY_SHARES} unseal key shares and an initial root token, ONCE.
    They are not written to disk by this script and cannot be recovered later.

    Have somewhere ready to put them before continuing — a password manager,
    not a text file next to this repository.
EOF
echo

confirm "Initialize Vault now?" || { info "cancelled — nothing was changed"; exit 0; }

step "Initializing"
echo
echo "════════════════════════════════════════════════════════════════════════"
echo "  COPY EVERYTHING BELOW. IT IS SHOWN ONLY ONCE."
echo "════════════════════════════════════════════════════════════════════════"
echo

vagrant ssh vault -c "export VAULT_ADDR=https://127.0.0.1:8200 \
    VAULT_CACERT=/opt/vault/tls/vault-ca.crt; \
    vault operator init -key-shares=${KEY_SHARES} -key-threshold=${KEY_THRESHOLD}"

echo
echo "════════════════════════════════════════════════════════════════════════"
echo

cat <<EOF
    Stored them? Then:

      1. Unseal — needs ${KEY_THRESHOLD} of the ${KEY_SHARES} shares:

             ./scripts/vault-unseal.sh

      2. Configure — KV engine, application secrets, Kubernetes auth.
         Needs the root token:

             ./scripts/vault-configure.sh

    Vault re-seals on every restart, including a reboot of the VM. Step 1 is
    something you will do again. That is Vault working as intended.

    Once configuration is done, revoke the initial root token and issue
    scoped tokens instead:

             vault token revoke <root-token>
EOF
