#!/usr/bin/env bash
# Minimal per-node bootstrap, run by Vagrant on every VM.
#
# The only job here is making the node reachable and predictable so Ansible can
# take over. Anything that is real configuration belongs in a role, not here:
# shell provisioners are not idempotent and cannot be safely re-run.
#
# No SSH key material is distributed or committed. Vagrant already generates a
# per-machine keypair under .vagrant/machines/<name>/virtualbox/private_key, and
# that directory is inside the folder synced to /opt/infra on the control node,
# so the inventory points straight at it.

set -euo pipefail

NODE_NAME="${1:?node name required}"
NETWORK_PREFIX="${2:?network prefix required}"

log() { echo "[bootstrap:${NODE_NAME}] $*"; }

# --- /etc/hosts -------------------------------------------------------------
# Name resolution across the lab without standing up DNS.

log "writing /etc/hosts entries"
for entry in "control ${NETWORK_PREFIX}.10" "kind ${NETWORK_PREFIX}.11" \
             "db ${NETWORK_PREFIX}.12" "vault ${NETWORK_PREFIX}.13"; do
    name="${entry%% *}"
    addr="${entry##* }"
    if ! grep -qE "^${addr}[[:space:]]+${name}\$" /etc/hosts; then
        echo "${addr} ${name}" >> /etc/hosts
    fi
done

# --- base packages ----------------------------------------------------------

log "installing base packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
    ca-certificates \
    curl \
    gnupg \
    netcat-openbsd \
    python3 \
    python3-apt \
    >/dev/null

# --- kind host specifics ----------------------------------------------------
# Swap off is a hard kubelet requirement. kind runs Kubernetes inside containers
# so it is less absolute, but leaving swap on produces confusing scheduling
# behaviour under memory pressure and is worth ruling out.

if [ "${NODE_NAME}" = "kind" ]; then
    log "disabling swap"
    swapoff -a || true
    sed -i.bak '/[[:space:]]swap[[:space:]]/s/^/#/' /etc/fstab || true

    # Kubernetes networking needs these; kind sets them inside its nodes but the
    # host defaults matter for inotify limits, which is the usual cause of
    # "too many open files" once a few dozen pods are running.
    cat > /etc/sysctl.d/99-kind.conf <<'EOF'
fs.inotify.max_user_watches = 524288
fs.inotify.max_user_instances = 512
net.ipv4.ip_forward = 1
EOF
    sysctl --system >/dev/null
fi

log "done"
