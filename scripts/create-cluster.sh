#!/usr/bin/env bash
# Create the kind cluster on the machine this runs on, with Cilium.
#
#   ./scripts/create-cluster.sh
#
# The Vagrant path uses roles/kind instead; this is the no-VM route, for a
# workstation with Docker and for anyone who wants the cluster without the
# four-machine lab. It performs the same sequence as the Ansible role, and the
# ordering constraints are identical.
#
# What this path gives you: Cilium as the CNI with kube-proxy replaced, Gateway
# API served by Envoy on the node host network, three nodes so anti-affinity
# and topology spread mean something, and the application with its databases
# in-cluster.
#
# What it does not: Vault, External Secrets and ArgoCD, which need the VMs.
# Use `make vms` for those.
#
# Requires docker, kind, kubectl and helm.
#
# ── Memory ──────────────────────────────────────────────────────────────────
# Cilium across three nodes needs real memory. On Docker Desktop the default
# allocation is far too small; raise it to at least 6 GB under
# Settings → Resources. Below that the API server starts timing out under load
# and the cluster looks broken for reasons that have nothing to do with this
# repository. This script checks and warns before wasting your time.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"

cd "${REPO_ROOT}"
require docker kind kubectl helm

CLUSTER_NAME="${CLUSTER_NAME:-todo-lab}"
CONFIG="${CONFIG:-kind/kind-cluster.yaml}"
CTX="kind-${CLUSTER_NAME}"

CILIUM_VERSION="${CILIUM_VERSION:-1.17.1}"
GATEWAY_API_VERSION="${GATEWAY_API_VERSION:-v1.2.1}"
INSTALL_GATEWAY="${INSTALL_GATEWAY:-1}"

MIN_MEMORY_GB="${MIN_MEMORY_GB:-6}"

k() { kubectl --context "${CTX}" "$@"; }

# ---------------------------------------------------------------------------
step "Checking the Docker memory allocation"
# ---------------------------------------------------------------------------
MEM_BYTES="$(docker info --format '{{.MemTotal}}' 2>/dev/null || echo 0)"
MEM_GB=$(( MEM_BYTES / 1024 / 1024 / 1024 ))

if [ "${MEM_GB}" -lt "${MIN_MEMORY_GB}" ]; then
    warn "Docker has ${MEM_GB} GB; ${MIN_MEMORY_GB} GB is the practical minimum for three Cilium nodes."
    dim "Docker Desktop: Settings → Resources → Memory, then Apply & Restart."
    dim "Measured symptom below this: ~300% CPU and an API server that"
    dim "intermittently stops answering with 'TLS handshake timeout'."
    echo
    confirm "Continue anyway?" || { info "cancelled"; exit 0; }
else
    ok "${MEM_GB} GB available to Docker"
fi

# ---------------------------------------------------------------------------
step "Creating the cluster '${CLUSTER_NAME}'"
# ---------------------------------------------------------------------------
if kind get clusters 2>/dev/null | grep -qx "${CLUSTER_NAME}"; then
    ok "cluster already exists — leaving it alone"
else
    info "1 control-plane + 2 workers, from ${CONFIG}"
    # No --wait, deliberately.
    #
    # The config sets disableDefaultCNI, so no node can reach Ready until
    # Cilium is installed several steps below. `--wait` here would simply time
    # out after five minutes and look like a failure.
    kind create cluster --name "${CLUSTER_NAME}" --config "${CONFIG}"
    ok "cluster created (nodes are NotReady until Cilium is installed — expected)"
fi

# ---------------------------------------------------------------------------
step "Installing the Gateway API CRDs"
# ---------------------------------------------------------------------------
# Before Cilium: it only starts its Gateway controller if the CRDs already
# exist.
k apply -f \
  "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"

# TLSRoute is NOT in the standard channel, and Cilium's Gateway controller
# watches it unconditionally. Without it every reconcile fails with
# "no kind is registered for the type v1alpha2.TLSRouteList" and the Gateway
# sits at "Waiting for controller" forever, with no hint in its own status.
k apply -f \
  "https://raw.githubusercontent.com/kubernetes-sigs/gateway-api/${GATEWAY_API_VERSION}/config/crd/experimental/gateway.networking.k8s.io_tlsroutes.yaml"
ok "standard channel plus the experimental TLSRoute CRD"

# ---------------------------------------------------------------------------
step "Installing Cilium ${CILIUM_VERSION}"
# ---------------------------------------------------------------------------
# With kubeProxyMode: none there is no kube-proxy, so the in-cluster
# `kubernetes` Service does not resolve — and Cilium is the very thing that
# would make it resolve. It needs the API server's real address.
#
# The container NAME, not its IP. Docker's embedded DNS on the kind network
# resolves it from inside every node, and unlike the address it survives a host
# reboot: Docker hands out addresses on that network in container start order,
# so the control plane can come back on a different one (this lab's moved from
# .3 to .4). An IP baked into the DaemonSet then points at a worker —
# cilium-operator CrashLoops on "connection refused", no CNI comes up, and every
# pod goes to Unknown while the nodes stay Ready. kind sidesteps this the same
# way: each kubelet.conf reads `server: https://<cluster>-control-plane:6443`.
# The name is in the API server certificate's SANs, and Cilium's host-network
# pods resolve it via the node's resolv.conf, not CoreDNS.
API_HOST="${CLUSTER_NAME}-control-plane"
[ "$(docker inspect "${API_HOST}" --format '{{ .State.Running }}' 2>/dev/null || true)" = "true" ] \
    || fail "the control-plane container ${API_HOST} is not running"
info "API server: ${API_HOST}:6443"

helm repo add cilium https://helm.cilium.io/ >/dev/null 2>&1 || true
helm repo update cilium >/dev/null 2>&1 || true

helm upgrade --install cilium cilium/cilium \
    --version "${CILIUM_VERSION}" \
    --namespace kube-system \
    --kube-context "${CTX}" \
    --set ipam.mode=kubernetes \
    --set kubeProxyReplacement=true \
    --set k8sServiceHost="${API_HOST}" \
    --set k8sServicePort=6443 \
    --set l7Proxy=true \
    --set gatewayAPI.enabled=true \
    --set gatewayAPI.hostNetwork.enabled=true \
    --set gatewayAPI.hostNetwork.nodes.matchLabels.ingress-ready="true" \
    --set operator.replicas=1 \
    --wait --timeout 10m
ok "cilium installed"

# ---------------------------------------------------------------------------
step "Waiting for the cluster to converge"
# ---------------------------------------------------------------------------
k wait --for=condition=Ready nodes --all --timeout=300s
k -n kube-system wait --for=condition=Ready pod -l k8s-app=kube-dns --timeout=300s
k -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status --brief
ok "nodes Ready, DNS up, cilium healthy"

k get nodes -o wide

# ---------------------------------------------------------------------------
if [ "${INSTALL_GATEWAY}" = "1" ]; then
step "Applying the shared Gateway"
# ---------------------------------------------------------------------------
    info "waiting for the Cilium GatewayClass"
    for _ in $(seq 1 30); do
        k get gatewayclass cilium >/dev/null 2>&1 && break
        sleep 4
    done
    k get gatewayclass cilium >/dev/null 2>&1 \
        || fail "the cilium GatewayClass never appeared — check 'kubectl -n kube-system logs deploy/cilium-operator'"

    k apply -f k8s/gateway.yaml

    # The Gateway only accepts routes from namespaces carrying this label.
    k create namespace todo --dry-run=client -o yaml | k apply -f -
    k label namespace todo gateway-access=true --overwrite
    ok "namespace todo labelled gateway-access=true"

    if k -n gateway wait --for=condition=Programmed gateway/todo-gateway --timeout=180s >/dev/null 2>&1; then
        ok "Gateway is Programmed — Envoy is listening on the node host network"
    else
        warn "Gateway not Programmed yet"
        dim "kubectl -n gateway describe gateway todo-gateway"
    fi
fi

# ---------------------------------------------------------------------------
step "Ready"
# ---------------------------------------------------------------------------
cat <<EOF
    context: ${CTX}

    Next:
        make kind-deploy     the application, databases in-cluster
        make kind-smoke      end-to-end checks

    Then, with the Gateway installed, reach it on the host:

        curl -H 'Host: todo.local' http://localhost/healthz

    or add "127.0.0.1 todo.local" to your hosts file and open
    http://todo.local/ — the badge alternates between postgresql and redis.

    Not available on this path: Vault, External Secrets and ArgoCD. They need
    the VMs — use \`make vms\`.
EOF
