#!/usr/bin/env bash
# Installs Ansible on the control node only.
#
# From the PPA rather than apt's Ubuntu 22.04 package, which ships Ansible 2.12 —
# too old for several modules used by the postgresql role.

set -euo pipefail

log() { echo "[install-ansible] $*"; }

if command -v ansible-playbook >/dev/null 2>&1; then
    log "already installed: $(ansible --version | head -n1)"
else
    log "installing ansible"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends software-properties-common >/dev/null
    add-apt-repository --yes --update ppa:ansible/ansible >/dev/null
    apt-get install -y -qq ansible >/dev/null
    log "installed: $(ansible --version | head -n1)"
fi

# community.postgresql and community.general provide the database, user and
# privilege modules the postgresql role relies on.
#
# community.general is capped because the PPA ships ansible-core 2.17 on 22.04
# and community.general 12.0.0 dropped support for it. An unpinned --upgrade
# installed 12.x anyway, and the only symptom was a warning here plus a hard
# ERROR! at the top of every playbook run — the collection's removed callback
# plugins are resolved before any task executes. Raise the cap together with
# ansible-core, not before it.
log "installing collections"
sudo -u vagrant ansible-galaxy collection install \
    community.postgresql \
    'community.general:<12.0.0' \
    ansible.posix \
    --upgrade --force >/dev/null 2>&1 || log "collection install reported a problem (continuing)"

log "collections: $(sudo -u vagrant ansible-galaxy collection list community.general 2>/dev/null | grep -E '^community\.general' || echo 'community.general not found')"

# psycopg2 has to exist on the machine that RUNS the postgresql modules. Ansible
# executes them on the db host via delegation, so it is installed there by the
# role — this copy is for any ad-hoc check run from the control node.
log "installing python client libraries"
apt-get install -y -qq --no-install-recommends python3-psycopg2 >/dev/null

log "done"
