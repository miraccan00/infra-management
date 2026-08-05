#!/usr/bin/env bash
# End-to-end checks against a deployed release.
#
#   ./scripts/smoke-test.sh                 against the Vagrant lab
#   MODE=local ./scripts/smoke-test.sh      against a cluster kubectl already
#                                           points at (used by CI on kind)
#
# Goes beyond "the pods are Running": it exercises the cache-aside behaviour,
# because every page can render correctly while the Redis layer is silently
# doing nothing.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"

cd "${REPO_ROOT}"

MODE="${MODE:-vagrant}"
RELEASE="${RELEASE:-todo}"
NAMESPACE="${NAMESPACE:-todo}"
DEPLOYMENT="${RELEASE}-todo-app"
PORT="${PORT:-18080}"

FAILURES=0
check() {
    local label="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "${label}"; else warn "FAILED: ${label}"; FAILURES=$((FAILURES + 1)); fi
}

if [ "${MODE}" = "vagrant" ]; then
    require vagrant
    k() { on_vm control "kubectl -n ${NAMESPACE} $*"; }
    helm_cmd() { on_vm control "helm -n ${NAMESPACE} $*"; }
else
    require kubectl helm
    # Callers pass one command string, matching the vagrant branch above (which
    # hands it to `vagrant ssh -c`). eval rather than unquoted $* so the shell
    # actually processes the quoting: several calls use
    # -o jsonpath='{...}', and with word splitting alone kubectl would receive
    # the single quotes as part of the argument and reject the expression.
    k() { eval "kubectl -n ${NAMESPACE} $*"; }
    helm_cmd() { eval "helm -n ${NAMESPACE} $*"; }
fi

# ---------------------------------------------------------------------------
step "Workload state"
# ---------------------------------------------------------------------------
READY="$(k "get deploy ${DEPLOYMENT} -o jsonpath='{.status.readyReplicas}'" | tr -d "'\r\n")"
DESIRED="$(k "get deploy ${DEPLOYMENT} -o jsonpath='{.spec.replicas}'" | tr -d "'\r\n")"
info "replicas ready: ${READY:-0}/${DESIRED:-?}"

if [ "${READY:-0}" = "${DESIRED:-x}" ] && [ -n "${READY:-}" ]; then
    ok "all replicas are Ready"
else
    warn "FAILED: not all replicas are Ready"
    FAILURES=$((FAILURES + 1))
fi

k "get pods -l app.kubernetes.io/name=todo-app -o wide --no-headers" | while read -r line; do dim "${line}"; done

# ---------------------------------------------------------------------------
if [ "${DESIRED:-1}" -gt 1 ] 2>/dev/null; then
step "Anti-affinity"
# ---------------------------------------------------------------------------
    NODES="$(k "get pods -l app.kubernetes.io/name=todo-app -o jsonpath='{.items[*].spec.nodeName}'" | tr -d "'" | tr ' ' '\n' | grep -c . || echo 0)"
    UNIQUE="$(k "get pods -l app.kubernetes.io/name=todo-app -o jsonpath='{.items[*].spec.nodeName}'" | tr -d "'" | tr ' ' '\n' | sort -u | grep -c . || echo 0)"
    if [ "${NODES}" = "${UNIQUE}" ]; then
        ok "the ${NODES} replicas are on ${UNIQUE} distinct nodes"
    else
        warn "FAILED: ${NODES} replicas share only ${UNIQUE} node(s)"
        FAILURES=$((FAILURES + 1))
    fi
fi

# ---------------------------------------------------------------------------
step "Migration job"
# ---------------------------------------------------------------------------
# hook-delete-policy removes the Job on success, so its absence is the pass
# condition. A Job still sitting there means it failed.
if k "get jobs -o name" 2>/dev/null | grep -q migrate; then
    warn "a migration Job is still present, which means it did not succeed:"
    k "logs job/${DEPLOYMENT}-migrate --tail=30" | while read -r line; do dim "${line}"; done
    FAILURES=$((FAILURES + 1))
else
    ok "the migration hook completed and was cleaned up"
fi

# ---------------------------------------------------------------------------
step "HTTP endpoints"
# ---------------------------------------------------------------------------
if [ "${MODE}" = "vagrant" ]; then
    # curl runs inside the cluster via a throwaway pod, which avoids depending
    # on a port-forward surviving across a vagrant ssh boundary.
    # Two things this pod cannot do without, both of which produce an empty
    # response and a check that fails without saying why:
    #
    #   --labels  the CiliumNetworkPolicy admits the Gateway's Envoy, the nodes,
    #             Cilium's health checks and the chart's test component — and
    #             nothing else. An unlabelled `kubectl run` pod is dropped, and
    #             curl reports a connection timeout rather than a policy denial.
    #
    #   -H Host   reaching the Service by name sends the Service name as the
    #             Host header, which DJANGO_ALLOWED_HOSTS deliberately does not
    #             list. Django answers 400 and `curl -sf` prints nothing.
    #
    # Confirmed from inside the cluster: Service name -> 400, Host: todo.local
    # -> 200, from the same pod on the same connection.
    SMOKE_LABELS="app.kubernetes.io/name=todo-app-test,app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=test"
    SMOKE_HOST="${SMOKE_HOST:-todo.local}"
    fetch() {
        on_vm control "kubectl -n ${NAMESPACE} run smoke-\$RANDOM --rm -i --restart=Never --quiet \
            --labels='${SMOKE_LABELS}' \
            --image=curlimages/curl:8.11.1 -- \
            curl -sfL --max-time 15 -H 'Host: ${SMOKE_HOST}' 'http://${DEPLOYMENT}:80$1'" 2>/dev/null
    }
else
    kubectl -n "${NAMESPACE}" port-forward "svc/${DEPLOYMENT}" "${PORT}:80" >/dev/null 2>&1 &
    PF_PID=$!
    trap 'kill ${PF_PID} 2>/dev/null || true' EXIT
    for _ in $(seq 1 30); do
        curl -sf "http://127.0.0.1:${PORT}/healthz" >/dev/null 2>&1 && break
        sleep 1
    done
    fetch() { curl -sfL --max-time 15 "http://127.0.0.1:${PORT}$1"; }
fi

HEALTHZ="$(fetch /healthz || true)"
if printf '%s' "${HEALTHZ}" | grep -q '"status": "ok"'; then
    ok "/healthz returns ok"
else
    warn "FAILED: /healthz — got: ${HEALTHZ}"
    FAILURES=$((FAILURES + 1))
fi

READYZ="$(fetch /readyz || true)"
if printf '%s' "${READYZ}" | grep -q '"status": "ready"'; then
    ok "/readyz reports both PostgreSQL and Redis healthy"
    dim "${READYZ}"
else
    warn "FAILED: /readyz — got: ${READYZ}"
    FAILURES=$((FAILURES + 1))
fi

# ---------------------------------------------------------------------------
step "Cache-aside behaviour"
# ---------------------------------------------------------------------------
# The reason Redis is in this stack at all. A cold read must come from
# PostgreSQL and warm the cache; the next read must be served from Redis.
info "first request (may be warm from an earlier check)"
fetch /todos/ >/dev/null || true

SECOND="$(fetch /todos/ || true)"
if printf '%s' "${SECOND}" | grep -q 'served from <strong>redis</strong>'; then
    ok "a warm read is served from Redis without touching PostgreSQL"
else
    SOURCE="$(printf '%s' "${SECOND}" | grep -o 'served from <strong>[a-z]*</strong>' | head -n1)"
    warn "FAILED: expected a Redis-served response, got: ${SOURCE:-nothing}"
    FAILURES=$((FAILURES + 1))
fi

# ---------------------------------------------------------------------------
step "Helm test"
# ---------------------------------------------------------------------------
if helm_cmd "test ${RELEASE} --timeout 3m" >/dev/null 2>&1; then
    ok "helm test passed"
else
    warn "FAILED: helm test"
    k "logs ${DEPLOYMENT}-test --tail=40" 2>/dev/null | while read -r line; do dim "${line}"; done
    FAILURES=$((FAILURES + 1))
fi

echo
if [ "${FAILURES}" -eq 0 ]; then
    ok "all smoke tests passed"
else
    fail "${FAILURES} check(s) failed"
fi
