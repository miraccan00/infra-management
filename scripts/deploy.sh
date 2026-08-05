#!/usr/bin/env bash
# Deploy the chart to the kind cluster.
#
#   ./scripts/deploy.sh                    values-prod.yaml, tag from the file
#   ./scripts/deploy.sh sha-abc1234        override the image tag
#   PROFILE=dev ./scripts/deploy.sh        in-cluster PostgreSQL and Redis
#
# Credentials come from the Ansible vault so the application uses exactly the
# passwords the postgresql and redis roles configured. They are passed with
# --set from a file read on the control node, never typed on a command line and
# never committed.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"

cd "${REPO_ROOT}"
require vagrant

PROFILE="${PROFILE:-prod}"
RELEASE="${RELEASE:-todo}"
NAMESPACE="${NAMESPACE:-todo}"
IMAGE_TAG="${1:-}"

VALUES="values-${PROFILE}.yaml"

step "Deploying ${RELEASE} (profile: ${PROFILE})"
info "namespace  ${NAMESPACE}"
info "values     charts/todo-app/${VALUES}"
[ -n "${IMAGE_TAG}" ] && info "image tag  ${IMAGE_TAG} (overriding the values file)"

# ---------------------------------------------------------------------------
step "Reading credentials from the Ansible vault"
# ---------------------------------------------------------------------------
# Extracted on the control node so nothing sensitive crosses back to the host.
# The heredoc is quoted, so none of this expands locally.

read_vault() {
    on_vm control "python3 -c \"
import sys, yaml
try:
    with open('/opt/infra/ansible/group_vars/db/vault.yml') as fh:
        data = yaml.safe_load(fh) or {}
    print(data.get('$1', ''))
except Exception:
    print('')
\"" | tr -d '\r\n'
}

DB_PASSWORD="$(read_vault vault_postgresql_app_password)"
REDIS_PASSWORD="$(read_vault vault_redis_password)"
SECRET_KEY="$(read_vault vault_django_secret_key)"

if [ -z "${DB_PASSWORD}" ]; then
    warn "no vault password found; the chart will generate its own"
    warn "the application will then NOT match the database the Ansible role created"
    confirm "Continue anyway?" || fail "aborted"
    SET_SECRETS=()
else
    ok "credentials loaded from the vault"
    SET_SECRETS=(
        --set-string "secrets.databasePassword=${DB_PASSWORD}"
        --set-string "secrets.redisPassword=${REDIS_PASSWORD}"
        --set-string "secrets.secretKey=${SECRET_KEY}"
    )
fi

# The chart has no dependencies — the optional in-cluster PostgreSQL and Redis
# are templates in this chart, not subcharts — so there is nothing to fetch and
# no chart repository that has to be reachable at deploy time.

# ---------------------------------------------------------------------------
step "helm upgrade --install"
# ---------------------------------------------------------------------------
HELM_ARGS=(
    upgrade --install "${RELEASE}" /opt/infra/charts/todo-app
    --namespace "${NAMESPACE}" --create-namespace
    --values "/opt/infra/charts/todo-app/${VALUES}"
    # --atomic rolls back automatically if the release does not become healthy,
    # so a bad deploy leaves the previous version serving rather than a
    # half-migrated cluster. --wait is implied by --atomic.
    --atomic
    --timeout 10m
)
[ -n "${IMAGE_TAG}" ] && HELM_ARGS+=(--set-string "image.tag=${IMAGE_TAG}")

# Built as a single command string because vagrant ssh -c takes one.
CMD="helm ${HELM_ARGS[*]}"
for arg in "${SET_SECRETS[@]}"; do
    CMD="${CMD} ${arg}"
done

if on_vm control "${CMD}"; then
    ok "release deployed"
else
    fail "helm upgrade failed — the previous release was rolled back by --atomic"
fi

# ---------------------------------------------------------------------------
step "Rollout status"
# ---------------------------------------------------------------------------
on_vm control "kubectl -n ${NAMESPACE} rollout status deployment/${RELEASE}-todo-app --timeout=5m"

step "Placement"
# Two replicas on two different workers is the anti-affinity rule doing its job.
on_vm control "kubectl -n ${NAMESPACE} get pods -o wide -l app.kubernetes.io/name=todo-app"

step "Deployed"
on_vm control "helm -n ${NAMESPACE} list"
