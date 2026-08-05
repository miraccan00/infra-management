#!/usr/bin/env bash
# Destroy the lab.
#
#   ./scripts/teardown.sh              destroy the VMs (prompts first)
#   ./scripts/teardown.sh --release    uninstall the Helm release only
#   ASSUME_YES=1 ./scripts/teardown.sh unattended

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"

cd "${REPO_ROOT}"
require vagrant

RELEASE="${RELEASE:-todo}"
NAMESPACE="${NAMESPACE:-todo}"

if [ "${1:-}" = "--release" ]; then
    step "Uninstalling the Helm release only"
    on_vm control "helm -n ${NAMESPACE} uninstall ${RELEASE}" || warn "release not found"
    ok "done — the VMs and the cluster are untouched"
    exit 0
fi

step "This will destroy all three VMs"
warn "PostgreSQL data on the db VM will be lost, including its backups"
info "to remove only the application, use: ./scripts/teardown.sh --release"
echo

confirm "Destroy the lab?" || { info "cancelled"; exit 0; }

step "Destroying"
vagrant destroy -f

step "Cleaning up generated files"
# Vagrant's per-machine SSH keys and the fetched kubeconfig are recreated on the
# next `vagrant up`. The vault file is deliberately left in place so a rebuild
# reuses the same credentials rather than silently rotating them.
rm -rf .generated
ok "removed .generated/"

if [ -f ansible/group_vars/db/vault.yml ]; then
    info "ansible/group_vars/db/vault.yml kept — delete it manually to rotate credentials"
fi

step "Remaining state"
vagrant status

ok "teardown complete"
