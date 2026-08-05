#!/usr/bin/env bash
# Proof that a configuration-only change rolls the pods.
#
#   ./scripts/demo-config-rollout.sh                against the Vagrant lab
#   MODE=local ./scripts/demo-config-rollout.sh     against the current kubectl context
#
# What this demonstrates, and why it matters:
#
# A ConfigMap consumed as environment variables is read once, when the process
# starts. Editing the ConfigMap changes nothing for pods that are already
# running — Kubernetes does not restart them, and gunicorn never re-reads its
# environment. The usual outcome is a config change that appears to have been
# deployed and simply is not in effect.
#
# The chart stamps a sha256 of the rendered ConfigMap onto the POD TEMPLATE:
#
#     checksum/config: {{ include (print $.Template.BasePath "/configmap.yaml") . | sha256sum }}
#
# Because the annotation is part of the pod spec, changing it changes the
# pod-template-hash, so Kubernetes creates a new ReplicaSet and performs an
# ordinary rolling update — with the same maxUnavailable: 0 guarantee and the
# same readiness gating as an image change.
#
# This script changes ONLY config.pageTitle. The image tag is captured before
# and after and asserted identical, so the rollout cannot be attributed to a
# new image.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"

cd "${REPO_ROOT}"

MODE="${MODE:-vagrant}"
RELEASE="${RELEASE:-todo}"
NAMESPACE="${NAMESPACE:-todo}"
DEPLOYMENT="${RELEASE}-todo-app"
NEW_TITLE="${NEW_TITLE:-Todo (config changed at $(date -u +%H:%M:%SZ))}"

if [ "${MODE}" = "vagrant" ]; then
    require vagrant
    k() { on_vm control "kubectl -n ${NAMESPACE} $*"; }
    do_upgrade() {
        on_vm control "helm upgrade ${RELEASE} /opt/infra/charts/todo-app \
            --namespace ${NAMESPACE} --reuse-values \
            --set-string 'config.pageTitle=${NEW_TITLE}' --wait --timeout 5m"
    }
else
    require kubectl helm
    # eval rather than unquoted $*: several calls below use
    # -o jsonpath='{...}', and without the shell processing that quoting,
    # kubectl receives the single quotes as part of the argument.
    k() { eval "kubectl -n ${NAMESPACE} $*"; }
    do_upgrade() {
        helm upgrade "${RELEASE}" charts/todo-app \
            --namespace "${NAMESPACE}" --reuse-values \
            --set-string "config.pageTitle=${NEW_TITLE}" --wait --timeout 5m
    }
fi

get() { k "$1" | tr -d "'\r\n"; }

# ---------------------------------------------------------------------------
step "Before"
# ---------------------------------------------------------------------------
OLD_CHECKSUM="$(get "get deploy ${DEPLOYMENT} -o jsonpath='{.spec.template.metadata.annotations.checksum/config}'")"
OLD_IMAGE="$(get "get deploy ${DEPLOYMENT} -o jsonpath='{.spec.template.spec.containers[0].image}'")"
OLD_TITLE="$(get "get configmap ${DEPLOYMENT} -o jsonpath='{.data.PAGE_TITLE}'")"
OLD_RS="$(get "get rs -l app.kubernetes.io/name=todo-app --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].metadata.name}'")"
OLD_GENERATION="$(get "get deploy ${DEPLOYMENT} -o jsonpath='{.metadata.generation}'")"

info "image           ${OLD_IMAGE}"
info "PAGE_TITLE      ${OLD_TITLE}"
info "checksum/config ${OLD_CHECKSUM}"
info "ReplicaSet      ${OLD_RS}"
info "generation      ${OLD_GENERATION}"
echo
k "get pods -l app.kubernetes.io/name=todo-app -o wide --no-headers" | while read -r line; do dim "${line}"; done

# ---------------------------------------------------------------------------
step "Changing configuration only"
# ---------------------------------------------------------------------------
info "setting config.pageTitle to: ${NEW_TITLE}"
info "the image tag is NOT touched"
echo

do_upgrade

# ---------------------------------------------------------------------------
step "Rollout"
# ---------------------------------------------------------------------------
k "rollout status deployment/${DEPLOYMENT} --timeout=5m"

# ---------------------------------------------------------------------------
step "After"
# ---------------------------------------------------------------------------
NEW_CHECKSUM="$(get "get deploy ${DEPLOYMENT} -o jsonpath='{.spec.template.metadata.annotations.checksum/config}'")"
NEW_IMAGE="$(get "get deploy ${DEPLOYMENT} -o jsonpath='{.spec.template.spec.containers[0].image}'")"
NEW_TITLE_APPLIED="$(get "get configmap ${DEPLOYMENT} -o jsonpath='{.data.PAGE_TITLE}'")"
NEW_RS="$(get "get rs -l app.kubernetes.io/name=todo-app --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].metadata.name}'")"
NEW_GENERATION="$(get "get deploy ${DEPLOYMENT} -o jsonpath='{.metadata.generation}'")"

info "image           ${NEW_IMAGE}"
info "PAGE_TITLE      ${NEW_TITLE_APPLIED}"
info "checksum/config ${NEW_CHECKSUM}"
info "ReplicaSet      ${NEW_RS}"
info "generation      ${NEW_GENERATION}"
echo
k "get pods -l app.kubernetes.io/name=todo-app -o wide --no-headers" | while read -r line; do dim "${line}"; done

# ---------------------------------------------------------------------------
step "Assertions"
# ---------------------------------------------------------------------------
FAILED=0
assert() {
    if [ "$1" = "true" ]; then ok "$2"; else warn "FAILED: $2"; FAILED=1; fi
}

assert "$([ "${OLD_IMAGE}" = "${NEW_IMAGE}" ] && echo true || echo false)" \
    "the image did not change (${NEW_IMAGE})"
assert "$([ "${OLD_CHECKSUM}" != "${NEW_CHECKSUM}" ] && echo true || echo false)" \
    "checksum/config changed"
assert "$([ "${OLD_RS}" != "${NEW_RS}" ] && echo true || echo false)" \
    "a new ReplicaSet was created (${OLD_RS} -> ${NEW_RS})"
assert "$([ "${NEW_GENERATION}" -gt "${OLD_GENERATION}" ] && echo true || echo false)" \
    "the Deployment generation advanced (${OLD_GENERATION} -> ${NEW_GENERATION})"
assert "$([ "${NEW_TITLE_APPLIED}" = "${NEW_TITLE}" ] && echo true || echo false)" \
    "the ConfigMap holds the new value"

# The value being live in a serving pod is the actual claim — everything above
# is machinery. This reads it back out of a running container's environment.
LIVE_TITLE="$(get "exec deploy/${DEPLOYMENT} -- printenv PAGE_TITLE")"
assert "$([ "${LIVE_TITLE}" = "${NEW_TITLE}" ] && echo true || echo false)" \
    "a running pod has the new value in its environment"

# ---------------------------------------------------------------------------
step "Rollout history"
# ---------------------------------------------------------------------------
k "rollout history deployment/${DEPLOYMENT}"

echo
if [ "${FAILED}" -eq 0 ]; then
    cat <<EOF
    ${C_GREEN}Config-only change produced a full rolling update.${C_RESET}

    Without the checksum annotation the ConfigMap would have been updated and
    the running pods would have carried on with the old value indefinitely.

    Undo with:
        helm rollback ${RELEASE} -n ${NAMESPACE}
EOF
else
    fail "the demonstration did not behave as expected — see the failures above"
fi
