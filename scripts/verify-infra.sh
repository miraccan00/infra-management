#!/usr/bin/env bash
# Checks the lab is actually in the state the playbook claims.
#
# Every assertion here has failed at least once during development, which is why
# it is an assertion rather than a comment in the README.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"

cd "${REPO_ROOT}"
require vagrant

FAILURES=0
check() {
    local label="$1"; shift
    if "$@" >/dev/null 2>&1; then
        ok "${label}"
    else
        warn "FAILED: ${label}"
        FAILURES=$((FAILURES + 1))
    fi
}

step "VM reachability"
for host in control kind db vault; do
    check "${host} responds over SSH" bash -c "vagrant ssh ${host} -c 'true' 2>/dev/null"
done

step "Ansible can reach every managed node"
if on_vm control "cd /opt/infra/ansible && ansible all -m ping" 2>&1 | grep -q "SUCCESS"; then
    ok "ansible all -m ping"
else
    warn "FAILED: ansible cannot reach all hosts"
    FAILURES=$((FAILURES + 1))
fi

step "PostgreSQL"
check "service is running"        bash -c "vagrant ssh db -c 'systemctl is-active postgresql' 2>/dev/null | grep -q active"
check "listening on 5432"         bash -c "vagrant ssh db -c 'sudo ss -lntp | grep -q :5432' 2>/dev/null"
check "todoapp database exists"   bash -c "vagrant ssh db -c \"sudo -u postgres psql -lqt | cut -d'|' -f1 | grep -qw todoapp\" 2>/dev/null"
check "reachable from the kind host" \
    bash -c "vagrant ssh kind -c 'nc -z -w3 192.168.56.12 5432' 2>/dev/null"
check "NOT reachable on 0.0.0.0 (firewall scoped to the lab subnet)" \
    bash -c "vagrant ssh db -c 'sudo ufw status | grep -q \"5432/tcp.*192.168.56.0/24\"' 2>/dev/null"

step "Redis"
check "service is running"        bash -c "vagrant ssh db -c 'systemctl is-active redis-server' 2>/dev/null | grep -q active"
check "reachable from the kind host" \
    bash -c "vagrant ssh kind -c 'nc -z -w3 192.168.56.12 6379' 2>/dev/null"

step "Vault"
check "service is running" \
    bash -c "vagrant ssh vault -c 'systemctl is-active vault' 2>/dev/null | grep -q active"
check "listening on 8443/8200" \
    bash -c "vagrant ssh vault -c 'sudo ss -lntp | grep -q :8200' 2>/dev/null"
check "reachable from the kind host" \
    bash -c "vagrant ssh kind -c 'nc -z -w3 192.168.56.13 8200' 2>/dev/null"
# sudo, like the ss and ufw checks above. The CA file itself is world-readable,
# but it lives in /opt/vault/tls, which is 0750 and owned by vault:vault — the
# vagrant user cannot traverse the directory to reach it. curl then exits 77
# (CA file unreadable) having never opened a connection, so this reported a TLS
# failure on a server whose TLS was fine.
check "serving TLS with the lab CA" \
    bash -c "vagrant ssh vault -c 'sudo curl -sf --cacert /opt/vault/tls/vault-ca.crt https://192.168.56.13:8200/v1/sys/health -o /dev/null -w %{http_code} | grep -qE \"200|429|472|473|501|503\"' 2>/dev/null"
check "NOT reachable outside the lab subnet (firewall)" \
    bash -c "vagrant ssh vault -c 'sudo ufw status | grep -q \"8200/tcp.*192.168.56.0/24\"' 2>/dev/null"

# Seal state is reported, not asserted: a sealed Vault right after provisioning
# is the CORRECT state. Only a human running vault-init.sh changes that.
SEAL="$(on_vm vault "export VAULT_ADDR=https://127.0.0.1:8200 VAULT_CACERT=/opt/vault/tls/vault-ca.crt; vault status -format=json 2>/dev/null || true")"
if printf '%s' "${SEAL}" | grep -q '"initialized": true'; then
    if printf '%s' "${SEAL}" | grep -q '"sealed": false'; then
        ok "initialized and unsealed"
    else
        warn "initialized but SEALED — run ./scripts/vault-unseal.sh"
    fi
else
    warn "not initialized yet — run ./scripts/vault-init.sh (this is expected on a fresh lab)"
fi

step "Kubernetes cluster"
NODES="$(on_vm control 'kubectl get nodes --no-headers' 2>/dev/null || true)"
NODE_COUNT="$(printf '%s\n' "${NODES}" | grep -c . || true)"
READY_COUNT="$(printf '%s\n' "${NODES}" | grep -c ' Ready ' || true)"

if [ "${NODE_COUNT}" -eq 3 ] && [ "${READY_COUNT}" -eq 3 ]; then
    ok "3 nodes, all Ready (1 control-plane + 2 workers)"
    printf '%s\n' "${NODES}" | while read -r line; do dim "${line}"; done
else
    warn "FAILED: expected 3 Ready nodes, got ${READY_COUNT}/${NODE_COUNT}"
    FAILURES=$((FAILURES + 1))
fi

step "Cilium"
check "all agents are Ready" \
    bash -c "vagrant ssh control -c 'kubectl -n kube-system get ds cilium -o jsonpath={.status.numberReady} | grep -q 3' 2>/dev/null"
check "cilium reports itself healthy" \
    bash -c "vagrant ssh control -c 'kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status --brief' 2>/dev/null"
check "kube-proxy is absent (replaced by eBPF)" \
    bash -c "! vagrant ssh control -c 'kubectl -n kube-system get ds kube-proxy' 2>/dev/null"
check "the Cilium GatewayClass exists" \
    bash -c "vagrant ssh control -c 'kubectl get gatewayclass cilium' 2>/dev/null"

step "Gateway"
check "Gateway todo-gateway is Programmed" \
    bash -c "vagrant ssh control -c 'kubectl -n gateway get gateway todo-gateway -o jsonpath=\"{.status.conditions[?(@.type==\\\"Programmed\\\")].status}\" | grep -q True' 2>/dev/null"
# The whole external-access path in one check: Envoy binds :80 in the node's
# host netns, kind maps it to the VM, and the VM answers on the lab address.
check "port 80 answers on the kind VM (host-network Envoy)" \
    bash -c "vagrant ssh kind -c 'curl -s -o /dev/null -m 5 -w %{http_code} http://192.168.56.11:80/ -H \"Host: todo.local\" | grep -qE \"200|404|503\"' 2>/dev/null"

step "Idempotency"
info "re-running the playbook; a correct run reports changed=0"
RECAP="$(on_vm control 'cd /opt/infra/ansible && ansible-playbook site.yml' 2>/dev/null | grep -E 'changed=[0-9]+' || true)"
if [ -z "${RECAP}" ]; then
    # An empty recap used to land in the success branch below, because "no line
    # says changed=1..9" is also true when there are no lines at all. That is
    # how a run that matched zero hosts reported itself as idempotent.
    warn "FAILED: the second run produced no play recap at all"
    dim "The playbook matched no hosts, so nothing ran. Most often ansible.cfg"
    dim "was ignored because /opt/infra is mounted world-writable, which drops"
    dim "the inventory setting. Confirm with:"
    dim "  vagrant ssh control -c 'cd /opt/infra/ansible && ansible-inventory --list'"
    FAILURES=$((FAILURES + 1))
elif printf '%s\n' "${RECAP}" | grep -qE 'failed=[1-9]|unreachable=[1-9]'; then
    # changed=0 is only evidence of idempotency if the run actually completed.
    # A play that fails on its third task also reports changed=0 for everything
    # it never reached, so checking `changed` alone turns a broken run into a
    # passing idempotency check — with a recap right there on screen showing
    # failed=1.
    warn "FAILED: the second run did not complete — it cannot show idempotency:"
    printf '%s\n' "${RECAP}" | while read -r line; do dim "${line}"; done
    dim "Re-run it directly to see which task failed:"
    dim "  vagrant ssh control -c 'cd /opt/infra/ansible && ansible-playbook site.yml'"
    FAILURES=$((FAILURES + 1))
elif printf '%s\n' "${RECAP}" | grep -qE 'changed=[1-9]'; then
    warn "the second run still reported changes — a task is not idempotent:"
    printf '%s\n' "${RECAP}" | while read -r line; do dim "${line}"; done
    FAILURES=$((FAILURES + 1))
else
    ok "second run is a no-op"
    printf '%s\n' "${RECAP}" | while read -r line; do dim "${line}"; done
fi

echo
if [ "${FAILURES}" -eq 0 ]; then
    ok "infrastructure verified"
else
    fail "${FAILURES} check(s) failed"
fi
