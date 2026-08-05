#!/usr/bin/env bash
# Install the cluster-level components the application depends on.
#
#   ./scripts/install-addons.sh                    against the Vagrant lab
#   MODE=local ./scripts/install-addons.sh         against the current kubectl context
#
# These are cluster infrastructure, not part of the application chart:
#
#   external-secrets   pulls secrets from Vault into Kubernetes Secrets
#   argocd             reconciles the cluster toward the Git repository
#   reloader           restarts pods when a Secret they consume changes
#
# Each is idempotent and safe to re-run.
#
# Order matters: External Secrets must exist before scripts/vault-configure.sh
# runs, because that script mints a reviewer token from the external-secrets
# ServiceAccount for Vault's Kubernetes auth backend.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"

cd "${REPO_ROOT}"

MODE="${MODE:-vagrant}"
ESO_VERSION="${ESO_VERSION:-0.12.1}"
ARGOCD_VERSION="${ARGOCD_VERSION:-v2.13.2}"
RELOADER_VERSION="${RELOADER_VERSION:-v1.2.0}"
VAULT_HOST_IP="${VAULT_HOST_IP:-192.168.56.13}"

INSTALL_ESO="${INSTALL_ESO:-1}"
INSTALL_ARGOCD="${INSTALL_ARGOCD:-1}"
INSTALL_RELOADER="${INSTALL_RELOADER:-1}"

if [ "${MODE}" = "vagrant" ]; then
    require vagrant
    k()    { on_vm control "kubectl $*"; }
    helm_() { on_vm control "helm $*"; }
    put_file() {
        # base64 across the SSH boundary: avoids every quoting problem that
        # piping YAML through `vagrant ssh -c` otherwise creates.
        #
        # Command substitution rather than `... | { read -r b64; ... }`. base64
        # -w0 emits no trailing newline, so `read` reaches EOF and returns 1 even
        # though it assigned the value correctly — and under `set -e` that ended
        # the script right there, before on_vm ever ran. on_vm sends stderr to
        # /dev/null, so the whole thing failed silently: the last thing printed
        # was the preceding success line.
        local content="$1" dest="$2" b64
        b64="$(printf '%s' "${content}" | base64 -w0)"
        on_vm control "echo '${b64}' | base64 -d > ${dest}"
    }
else
    require kubectl helm
    k()    { eval "kubectl $*"; }
    helm_() { eval "helm $*"; }
    put_file() { printf '%s' "$1" > "$2"; }
fi

# ---------------------------------------------------------------------------
if [ "${INSTALL_ESO}" = "1" ]; then
step "Installing External Secrets Operator ${ESO_VERSION}"
# ---------------------------------------------------------------------------
    helm_ "repo add external-secrets https://charts.external-secrets.io" || true
    helm_ "repo update external-secrets" >/dev/null

    helm_ "upgrade --install external-secrets external-secrets/external-secrets \
        --namespace external-secrets --create-namespace \
        --version ${ESO_VERSION} \
        --set installCRDs=true \
        --set webhook.port=9443 \
        --wait --timeout 5m"
    ok "external-secrets installed"

    k "-n external-secrets rollout status deployment/external-secrets --timeout=3m"
    k "-n external-secrets rollout status deployment/external-secrets-webhook --timeout=3m"
    ok "controller and webhook ready"

    # scripts/vault-configure.sh mints Vault's token_reviewer_jwt from this
    # ServiceAccount. Vault uses that token to call the TokenReview API when
    # anything logs in, and TokenReview requires system:auth-delegator — which
    # the External Secrets chart does not grant, because nothing in ESO's own
    # job needs it.
    #
    # Without this binding Vault's reviewer call is refused, and every login
    # comes back as a bare "Code: 403 permission denied" that names neither
    # TokenReview nor RBAC. The ClusterSecretStore then sits at
    # InvalidProviderConfig with "unable to create client".
    k "create clusterrolebinding external-secrets-token-reviewer \
        --clusterrole=system:auth-delegator \
        --serviceaccount=external-secrets:external-secrets \
        --dry-run=client -o yaml | kubectl apply -f -"
    ok "external-secrets may call TokenReview (Vault's reviewer JWT)"
fi

# ---------------------------------------------------------------------------
if [ "${INSTALL_RELOADER}" = "1" ]; then
step "Installing Stakater Reloader ${RELOADER_VERSION}"
# ---------------------------------------------------------------------------
# Why this is here at all:
#
# When External Secrets owns the application's Secret, Helm no longer renders
# it, so the chart's checksum/secret annotation cannot see its contents. If a
# password is rotated in Vault, ESO updates the Kubernetes Secret — and the
# running pods carry on with the old value, because a Secret consumed as
# environment variables is read once at process start.
#
# Reloader watches Secrets and ConfigMaps and restarts the workloads that
# reference them. It is what keeps the "config change causes a rollout"
# guarantee true once secrets stop being a Helm-managed resource.
    helm_ "repo add stakater https://stakater.github.io/stakater-charts" || true
    helm_ "repo update stakater" >/dev/null

    helm_ "upgrade --install reloader stakater/reloader \
        --namespace reloader --create-namespace \
        --set reloader.watchGlobally=true \
        --wait --timeout 5m"
    ok "reloader installed"
fi

# ---------------------------------------------------------------------------
step "Creating the ClusterSecretStore for Vault"
# ---------------------------------------------------------------------------
if [ "${MODE}" = "vagrant" ]; then
    CA_B64="$(on_vm control "base64 -w0 /opt/infra/.generated/vault-ca.crt" | tr -d '\r\n')"
else
    CA_FILE="${VAULT_CA_FILE:-.generated/vault-ca.crt}"
    [ -f "${CA_FILE}" ] || fail "no Vault CA at ${CA_FILE}; set VAULT_CA_FILE"
    CA_B64="$(base64 -w0 < "${CA_FILE}")"
fi
[ -n "${CA_B64}" ] || fail "could not read the Vault CA certificate"
ok "Vault CA loaded ($(printf '%s' "${CA_B64}" | wc -c | tr -d ' ') b64 chars)"

# caBundle rather than `insecure: true`. Disabling verification on the client
# that holds every credential in the system is not a shortcut worth taking:
# anything that can intercept the connection could then serve its own secrets.
STORE_YAML="$(cat <<EOF
apiVersion: external-secrets.io/v1beta1
kind: ClusterSecretStore
metadata:
  name: vault-backend
spec:
  provider:
    vault:
      server: "https://${VAULT_HOST_IP}:8200"
      path: "secret"
      version: v2
      caBundle: "${CA_B64}"
      auth:
        kubernetes:
          mountPath: "kubernetes"
          role: "todo-app"
          serviceAccountRef:
            name: external-secrets
            namespace: external-secrets
EOF
)"

put_file "${STORE_YAML}" "/tmp/clustersecretstore.yaml"
k "apply -f /tmp/clustersecretstore.yaml"
ok "ClusterSecretStore 'vault-backend' applied"

info "checking whether it can reach Vault"
sleep 5
STORE_STATUS="$(k "get clustersecretstore vault-backend -o jsonpath='{.status.conditions[0].reason}'" | tr -d "'\r\n" || true)"
if [ "${STORE_STATUS}" = "Valid" ]; then
    ok "store is Valid — Vault is reachable and authentication works"
else
    warn "store status: ${STORE_STATUS:-unknown}"
    dim "Expected until Vault is initialized, unsealed and configured."
    dim "Run scripts/vault-init.sh, vault-unseal.sh and vault-configure.sh, then:"
    dim "  kubectl get clustersecretstore vault-backend -o yaml"
fi

# ---------------------------------------------------------------------------
step "Applying the shared Gateway"
# ---------------------------------------------------------------------------
# Cluster infrastructure, deliberately not part of the application chart: the
# listener and its port belong to whoever runs the cluster, the HTTPRoute
# belongs to the application. See k8s/gateway.yaml.
#
# The GatewayClass itself comes from Cilium and is created by the kind role.
if [ "${MODE}" = "vagrant" ]; then
    k "apply -f /opt/infra/k8s/gateway.yaml"
else
    k "apply -f k8s/gateway.yaml"
fi
ok "namespace 'gateway' and Gateway 'todo-gateway' applied"

# The Gateway only accepts routes from namespaces carrying this label. ArgoCD
# sets it via managedNamespaceMetadata, but a manual `helm install` would
# create a bare namespace and the HTTPRoute would be rejected with
# NotAllowedByListeners — which presents as a 404 from the edge rather than as
# an obvious permission error.
k "create namespace ${APP_NAMESPACE:-todo} --dry-run=client -o yaml | kubectl apply -f -"
k "label namespace ${APP_NAMESPACE:-todo} gateway-access=true --overwrite"
ok "namespace ${APP_NAMESPACE:-todo} labelled gateway-access=true"

info "waiting for the Gateway to be programmed"
if k "-n gateway wait --for=condition=Programmed gateway/todo-gateway --timeout=120s" >/dev/null 2>&1; then
    ok "Gateway is Programmed — Envoy is listening on the node host network"
else
    warn "Gateway not Programmed yet"
    dim "kubectl -n gateway describe gateway todo-gateway"
    dim "Usually means Cilium's Gateway controller is not running: check that"
    dim "gatewayAPI.enabled=true and that the CRDs were installed BEFORE Cilium."
fi

# ---------------------------------------------------------------------------
if [ "${INSTALL_ARGOCD}" = "1" ]; then
step "Installing ArgoCD ${ARGOCD_VERSION}"
# ---------------------------------------------------------------------------
    k "create namespace argocd --dry-run=client -o yaml | kubectl apply -f -"
    k "-n argocd apply -f https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"

    # Track resources by annotation rather than by the app.kubernetes.io/instance
    # label, which is ArgoCD's default.
    #
    # Helm sets that label to the RELEASE name. This release is called `todo` and
    # the Application is called `todo-app`, so with label tracking ArgoCD reads
    # instance=todo, concludes an Application named `todo` owns the objects, and
    # emits a SharedResourceWarning for every resource in the chart — naming an
    # Application that does not exist. Annotation tracking uses a key ArgoCD
    # writes and owns, so Helm's label cannot be mistaken for ownership.
    #
    # Patched before the controller starts serving so it is read at startup; on an
    # existing install this needs a restart of the application controller.
    k "-n argocd patch cm argocd-cm --type merge -p '{\"data\":{\"application.resourceTrackingMethod\":\"annotation\"}}'"

    info "waiting for the server (this pulls several images)"
    k "-n argocd rollout status deployment/argocd-server --timeout=8m"
    k "-n argocd rollout status deployment/argocd-repo-server --timeout=5m"
    ok "argocd ready"

    step "Registering the Application"
    if [ "${MODE}" = "vagrant" ]; then
        k "apply -f /opt/infra/argocd/application.yaml"
    else
        k "apply -f argocd/application.yaml"
    fi
    ok "Application 'todo-app' registered"

    ADMIN_PW="$(k "-n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}'" | tr -d "'\r\n" | base64 -d 2>/dev/null || echo "")"
    echo
    info "ArgoCD UI:  kubectl -n argocd port-forward svc/argocd-server 8080:443"
    info "            https://localhost:8080   user: admin"
    [ -n "${ADMIN_PW}" ] && info "            initial password: ${ADMIN_PW}"
    dim  "            change it, then delete the argocd-initial-admin-secret"
fi

# ---------------------------------------------------------------------------
step "Installed"
# ---------------------------------------------------------------------------
k "get pods -n external-secrets --no-headers" 2>/dev/null | while read -r l; do dim "eso      ${l}"; done
k "get pods -n argocd --no-headers" 2>/dev/null | head -5 | while read -r l; do dim "argocd   ${l}"; done
k "get pods -n reloader --no-headers" 2>/dev/null | while read -r l; do dim "reloader ${l}"; done
