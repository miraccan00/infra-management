#!/usr/bin/env bash
# Deploy to whatever cluster kubectl currently points at.
#
# Used by CI, where the kind cluster runs on the runner itself and there are no
# VMs and no Ansible vault. Defaults to the dev profile, which puts PostgreSQL
# and Redis in the cluster as Bitnami subcharts.
#
#   ./scripts/deploy-local.sh
#   IMAGE_TAG=sha-abc1234 ./scripts/deploy-local.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"

cd "${REPO_ROOT}"
require kubectl helm

PROFILE="${PROFILE:-dev}"
RELEASE="${RELEASE:-todo}"
NAMESPACE="${NAMESPACE:-todo}"
IMAGE_TAG="${IMAGE_TAG:-}"
CHART="charts/todo-app"

step "Deploying ${RELEASE} (profile: ${PROFILE}) to $(kubectl config current-context)"

# No `helm dependency` step: the chart is self-contained by design.

step "helm upgrade --install"
ARGS=(
    upgrade --install "${RELEASE}" "${CHART}"
    --namespace "${NAMESPACE}" --create-namespace
    --values "${CHART}/values-${PROFILE}.yaml"
    --atomic
    --timeout 10m
)
[ -n "${IMAGE_TAG}" ] && ARGS+=(--set-string "image.tag=${IMAGE_TAG}")

helm "${ARGS[@]}"
ok "release deployed"

step "Rollout status"
kubectl -n "${NAMESPACE}" rollout status "deployment/${RELEASE}-todo-app" --timeout=5m

step "Deployed"
kubectl -n "${NAMESPACE}" get pods,svc -o wide
