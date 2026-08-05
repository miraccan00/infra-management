#!/usr/bin/env bash
# Configure an initialized, unsealed Vault for the application.
#
#   ./scripts/vault-configure.sh
#
# Does four things:
#   1. Enables the KV v2 secrets engine
#   2. Writes the application's credentials into it
#   3. Enables Kubernetes auth against the kind cluster
#   4. Creates a read-only policy and binds it to the app's ServiceAccount
#
# Requires the root token, prompted for and never stored.
#
# ── Where the credentials come from ─────────────────────────────────────────
# The Ansible vault file already holds the PostgreSQL and Redis passwords,
# because the roles that CREATED those accounts needed them. Those exact values
# are copied into Vault here so the application and the database cannot
# disagree.
#
# So: Ansible Vault is the bootstrap store for infrastructure credentials;
# HashiCorp Vault is the runtime store the cluster reads from. Inverting that
# (Vault first, Ansible reads from it) is cleaner in principle but needs Vault
# running and unsealed before any database exists, which makes first boot a
# chicken-and-egg problem for no practical gain at this size.
#
# ── Why Kubernetes auth rather than AppRole ─────────────────────────────────
# AppRole needs a role_id and secret_id stored in the cluster — a credential to
# fetch credentials, which has to be rotated and can be stolen. Kubernetes auth
# has Vault verify the pod's ServiceAccount token against the cluster's
# TokenReview API instead, so there is no static secret in the cluster at all.
# Vault reaches the API server at kind:6443 over the lab network.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"

cd "${REPO_ROOT}"
require vagrant

KV_MOUNT="${KV_MOUNT:-secret}"
APP_PATH="${APP_PATH:-todo-app/production}"
POLICY_NAME="${POLICY_NAME:-todo-app-read}"
K8S_ROLE="${K8S_ROLE:-todo-app}"
APP_NAMESPACE="${APP_NAMESPACE:-todo}"
APP_SA="${APP_SA:-todo-todo-app}"
KIND_HOST_IP="${KIND_HOST_IP:-192.168.56.11}"

VAULT_ENV='export VAULT_ADDR=https://127.0.0.1:8200 VAULT_CACERT=/opt/vault/tls/vault-ca.crt'

vault_on_host() { vagrant ssh vault -c "${VAULT_ENV}; $*" 2>/dev/null; }

# ---------------------------------------------------------------------------
step "Preflight"
# ---------------------------------------------------------------------------
STATUS="$(vault_on_host 'vault status -format=json || true')"
printf '%s' "${STATUS}" | grep -q '"initialized": true' || fail "Vault is not initialized. Run ./scripts/vault-init.sh"
printf '%s' "${STATUS}" | grep -q '"sealed": false'     || fail "Vault is sealed. Run ./scripts/vault-unseal.sh"
ok "Vault is initialized and unsealed"

printf '    Root token (hidden): '
read -rs ROOT_TOKEN
echo
[ -n "${ROOT_TOKEN}" ] || fail "no token supplied"

# Token exported inside the remote shell only; never written to a file here.
VAULT_AUTH="${VAULT_ENV} VAULT_TOKEN='${ROOT_TOKEN}'"
v() { vagrant ssh vault -c "${VAULT_AUTH}; $*" 2>/dev/null; }

v 'vault token lookup >/dev/null' || fail "the token was rejected"
ok "token accepted"

# ---------------------------------------------------------------------------
step "Reading credentials from the Ansible vault"
# ---------------------------------------------------------------------------
read_ansible_vault() {
    vagrant ssh control -c "python3 -c \"
import yaml
try:
    with open('/opt/infra/ansible/group_vars/db/vault.yml') as fh:
        print((yaml.safe_load(fh) or {}).get('$1', ''))
except Exception:
    print('')
\"" 2>/dev/null | tr -d '\r\n'
}

DB_PASSWORD="$(read_ansible_vault vault_postgresql_app_password)"
REDIS_PASSWORD="$(read_ansible_vault vault_redis_password)"
SECRET_KEY="$(read_ansible_vault vault_django_secret_key)"

[ -n "${DB_PASSWORD}" ]    || fail "no PostgreSQL password found — has the playbook run?"
[ -n "${REDIS_PASSWORD}" ] || fail "no Redis password found"
[ -n "${SECRET_KEY}" ]     || fail "no Django secret key found"
ok "three credentials loaded (values not shown)"

# ---------------------------------------------------------------------------
step "Enabling the KV v2 engine at ${KV_MOUNT}/"
# ---------------------------------------------------------------------------
if v "vault secrets list -format=json | grep -q '\"${KV_MOUNT}/\"'"; then
    ok "already enabled"
else
    v "vault secrets enable -path=${KV_MOUNT} -version=2 kv" >/dev/null
    ok "enabled"
fi

# ---------------------------------------------------------------------------
step "Writing application secrets to ${KV_MOUNT}/${APP_PATH}"
# ---------------------------------------------------------------------------
# KV v2 keeps versions, so re-running this creates a new version rather than
# destroying the old one — rollback stays possible.
v "vault kv put ${KV_MOUNT}/${APP_PATH} \
    DJANGO_SECRET_KEY='${SECRET_KEY}' \
    POSTGRES_PASSWORD='${DB_PASSWORD}' \
    REDIS_PASSWORD='${REDIS_PASSWORD}' >/dev/null"
ok "written"
v "vault kv metadata get -format=json ${KV_MOUNT}/${APP_PATH} | grep current_version" | sed 's/^/    /'

# ---------------------------------------------------------------------------
step "Creating the read-only policy '${POLICY_NAME}'"
# ---------------------------------------------------------------------------
# Read on the data path and the metadata path, nothing else. No write, no
# delete, no list of other applications' paths.
v "vault policy write ${POLICY_NAME} - <<'POLICY'
path \"${KV_MOUNT}/data/${APP_PATH}\" {
  capabilities = [\"read\"]
}
path \"${KV_MOUNT}/metadata/${APP_PATH}\" {
  capabilities = [\"read\"]
}
POLICY" >/dev/null
ok "policy written"

# ---------------------------------------------------------------------------
step "Enabling Kubernetes auth"
# ---------------------------------------------------------------------------
if v "vault auth list -format=json | grep -q '\"kubernetes/\"'"; then
    ok "already enabled"
else
    v "vault auth enable kubernetes" >/dev/null
    ok "enabled"
fi

info "collecting the cluster's CA and a reviewer token from the control node"

# Vault calls the cluster's TokenReview API to validate ServiceAccount tokens,
# so it needs the API address, the cluster CA, and a token permitted to review.
K8S_CA="$(vagrant ssh control -c "kubectl config view --raw --minify \
    -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d" 2>/dev/null)"
[ -n "${K8S_CA}" ] || fail "could not read the cluster CA from the control node"

# The ESO ServiceAccount's own token doubles as the reviewer JWT.
REVIEWER_JWT="$(vagrant ssh control -c "kubectl -n external-secrets create token external-secrets \
    --duration=8760h 2>/dev/null || kubectl -n kube-system create token default --duration=8760h" 2>/dev/null | tr -d '\r\n')"
[ -n "${REVIEWER_JWT}" ] || fail "could not mint a reviewer token — is External Secrets installed?"

v "vault write auth/kubernetes/config \
    kubernetes_host='https://${KIND_HOST_IP}:6443' \
    kubernetes_ca_cert='${K8S_CA}' \
    token_reviewer_jwt='${REVIEWER_JWT}' \
    disable_local_ca_jwt=true >/dev/null"
ok "Kubernetes auth configured against https://${KIND_HOST_IP}:6443"

# ---------------------------------------------------------------------------
step "Binding the role '${K8S_ROLE}'"
# ---------------------------------------------------------------------------
# Bound to one ServiceAccount in one namespace. A token from anywhere else in
# the cluster is refused.
v "vault write auth/kubernetes/role/${K8S_ROLE} \
    bound_service_account_names='external-secrets,${APP_SA}' \
    bound_service_account_namespaces='external-secrets,${APP_NAMESPACE}' \
    policies='${POLICY_NAME}' \
    ttl=1h >/dev/null"
ok "role bound to external-secrets and ${APP_NAMESPACE}/${APP_SA}"

unset ROOT_TOKEN VAULT_AUTH

# ---------------------------------------------------------------------------
step "Done"
# ---------------------------------------------------------------------------
cat <<EOF
    Vault now holds the application's secrets at:

        ${KV_MOUNT}/${APP_PATH}
          DJANGO_SECRET_KEY
          POSTGRES_PASSWORD
          REDIS_PASSWORD

    External Secrets Operator authenticates as the '${K8S_ROLE}' Kubernetes role
    and can read that path and nothing else.

    Next:
        ./scripts/install-addons.sh    (if not already run)
        ./scripts/deploy.sh            or let ArgoCD sync

    Verify the secret actually lands in the cluster:
        kubectl -n ${APP_NAMESPACE} get externalsecret
        kubectl -n ${APP_NAMESPACE} get secret todo-todo-app -o jsonpath='{.data}' | head -c 200

    Now revoke the initial root token — it has no further purpose:
        vagrant ssh vault -c 'export VAULT_ADDR=https://127.0.0.1:8200 \\
            VAULT_CACERT=/opt/vault/tls/vault-ca.crt; \\
            VAULT_TOKEN=<root> vault token revoke <root>'
EOF
