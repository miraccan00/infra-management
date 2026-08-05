# Installation runbook

Bringing the whole system up from nothing, step by step.

There is a one-command path (`make up`) but it stops short of Vault, because
initializing Vault is a manual step by design — the unseal keys are shown once
and must end up with a human, not in a log file. This document walks the full
sequence including that part.

Budget **35–45 minutes** on a first run, most of it downloading base boxes and
container images.

---

## Contents

- [0. Prerequisites](#0-prerequisites)
- [1. Get the repositories](#1-get-the-repositories)
- [2. Bring up the virtual machines](#2-bring-up-the-virtual-machines)
- [3. Verify the infrastructure](#3-verify-the-infrastructure)
- [4. Install the cluster addons](#4-install-the-cluster-addons)
- [5. Initialize Vault — MANUAL](#5-initialize-vault--manual)
- [6. Unseal Vault — MANUAL](#6-unseal-vault--manual)
- [7. Configure Vault](#7-configure-vault)
- [8. Confirm secrets flow into the cluster](#8-confirm-secrets-flow-into-the-cluster)
- [9. Deploy the application](#9-deploy-the-application)
- [10. Verify end to end](#10-verify-end-to-end)
- [11. Prove the config-rollout behaviour](#11-prove-the-config-rollout-behaviour)
- [After a reboot](#after-a-reboot)
- [Troubleshooting](#troubleshooting)
- [Teardown](#teardown)

---

## 0. Prerequisites

### Resource requirements

Four VMs:

| VM | vCPU | RAM |
|---|---:|---:|
| `control` | 1 | 1.5 GB |
| `kind` | 4 | 8 GB |
| `db` | 2 | 2 GB |
| `vault` | 1 | 1 GB |
| **Total** | **8** | **12.5 GB** |

You need roughly **16 GB free RAM** and **25 GB free disk**.

The kind VM is 8 GB rather than 6 because Cilium replaced kindnet: roughly
250 MB per agent across three nodes, plus the operator and the Envoy that
serves Gateway API. ArgoCD is the other large tenant.

> **This was measured, not guessed.** Testing the same stack against a Docker
> daemon limited to 2 GB produced a cluster where the three kind nodes consumed
> ~1.5 GB, CPU sat above 300%, and the API server intermittently stopped
> answering with `TLS handshake timeout`. If the cluster behaves erratically,
> check memory before anything else.
>
> If you use the Vagrant path this is handled for you. If you use the
> **`make kind-up` path instead** (kind directly on your workstation, no VMs),
> raise Docker Desktop's memory limit to at least 6 GB in
> Settings → Resources — the default is far too small for Cilium.

Tight on RAM? Drop `replicaCount` to 1 in `charts/todo-app/values-prod.yaml`
and reduce the kind VM to 6 GB in the `Vagrantfile`.

### Software

| Tool | Needed for | Check |
|---|---|---|
| VirtualBox 7.0+ | the VMs | `VBoxManage --version` |
| Vagrant 2.3+ | VM lifecycle | `vagrant --version` |
| Git | cloning | `git --version` |

> **On this machine, VirtualBox is not installed yet.** Vagrant and Git are.
> Install VirtualBox first from <https://www.virtualbox.org/wiki/Downloads>,
> then reopen your terminal so `VBoxManage` lands on `PATH`.

`kubectl` and `helm` are **not** needed on your workstation — they are installed
on the `control` VM by Ansible, and every command below either runs there or is
wrapped by a script that does.

### Network

The lab uses `192.168.56.0/24`, which is inside VirtualBox's default host-only
allowance, so no extra configuration is normally required. If `vagrant up` fails
with a host-only network error, add this to `/etc/vbox/networks.conf`
(Linux/macOS) or `C:\ProgramData\VirtualBox\networks.conf` (Windows):

```
* 192.168.56.0/21
```

### Verify before starting

```bash
VBoxManage --version    # must print a version
vagrant --version
git --version
```

---

## 1. Get the repositories

```bash
git clone https://github.com/miraccan00/infra-management.git
cd infra-management
```

The application repository is only needed if you intend to change the app; the
cluster pulls its image from GHCR.

---

## 2. Bring up the virtual machines

```bash
make vms
```

Equivalent to `SKIP_DEPLOY=1 ./scripts/bootstrap.sh`. It will:

1. generate `ansible/group_vars/db/vault.yml` with random passwords (gitignored)
2. `vagrant up db kind vault` then `vagrant up control`
3. run `ansible-playbook site.yml` from the control node, which provisions
   PostgreSQL, Redis, Docker, the kind cluster and the Vault server

**~20 minutes on a cold run.** Base box downloads dominate.

At the end you should see:

```
control  192.168.56.10  ansible, kubectl, helm
kind     192.168.56.11  docker + kind cluster 'todo-lab'
db       192.168.56.12  postgresql 16 + redis
vault    192.168.56.13  hashicorp vault (SEALED — manual init required)
```

`vault (SEALED)` is expected and correct. Vault is running but holds nothing yet.

**This step also installs Cilium.** The kind config disables the default CNI and
kube-proxy, so the nodes stay `NotReady` from cluster creation until Cilium is
applied a few tasks later. Seeing `NotReady` in the middle of the playbook is
normal; seeing it at the end is not.

Check it landed:

```bash
vagrant ssh control -c "kubectl get nodes"                 # 3x Ready
vagrant ssh control -c "kubectl -n kube-system get ds"     # cilium, cilium-envoy
vagrant ssh control -c "kubectl get gatewayclass"          # cilium, ACCEPTED=True
```

<details>
<summary>Doing it by hand instead</summary>

```bash
cp ansible/group_vars/db/vault.yml.example ansible/group_vars/db/vault.yml
# edit it and put real passwords in, then:
vagrant up db kind vault
vagrant up control
vagrant ssh control -c "cd /opt/infra/ansible && ansible-playbook site.yml"
```
</details>

---

## 3. Verify the infrastructure

```bash
make verify
```

Checks SSH to every node, Ansible reachability, PostgreSQL and Redis listening
and reachable from the kind host, the firewall scoped to the lab subnet, three
Ready Kubernetes nodes, the ingress controller, and **re-runs the whole playbook
to confirm it reports `changed=0`**.

Everything must be green before continuing. If it is not, fix it here — later
steps assume this layer works.

---

## 4. Install the cluster addons

```bash
make addons
```

Installs, into the kind cluster:

| Component | Why |
|---|---|
| **External Secrets Operator** | Reads secrets from Vault into Kubernetes Secrets |
| **ArgoCD** | Reconciles the cluster toward this Git repository |
| **Stakater Reloader** | Restarts pods when a Secret they consume changes |

It also creates the `ClusterSecretStore` named `vault-backend`, pointing at
`https://192.168.56.13:8200` with Vault's CA bundle.

> **This step must come before step 7.** `vault-configure.sh` mints a token from
> the `external-secrets` ServiceAccount for Vault's Kubernetes auth backend, so
> External Secrets has to exist first.

At the end the store will report **not** Valid. That is expected — Vault is
still sealed and has no auth configured. Steps 5–7 fix that.

---

## 5. Initialize Vault — MANUAL

```bash
make vault-init
```

### Read this before you run it

`vault operator init` prints **five unseal key shares** and an **initial root
token**, once. They cannot be recovered afterwards. If you lose three of the five
shares, the data in Vault is gone permanently — there is no reset.

This is not automated on purpose. If Ansible ran it, those values would pass
through Ansible's stdout, its logs, and any CI system that invoked the playbook,
which is exactly the exposure Vault exists to remove.

### Do this

1. Have a password manager open **before** you run the command.
2. Run `make vault-init` and confirm the prompt.
3. Copy all five `Unseal Key` lines and the `Initial Root Token`.
4. Store them. Not in a file beside this repository.

Output looks like:

```
Unseal Key 1: k8Yr...
Unseal Key 2: 9jQm...
Unseal Key 3: pL2v...
Unseal Key 4: xN7c...
Unseal Key 5: aB4t...

Initial Root Token: hvs.CAESIJ...
```

**Five shares, any three unseal.** In a real environment the five go to five
different people so no individual can unseal alone.

---

## 6. Unseal Vault — MANUAL

```bash
make vault-unseal
```

Prompts for three shares, one at a time, with input hidden. Nothing is written
to disk or to your shell history.

```
    Unseal key 1 of 3:
    ✓ accepted (1/3)
    Unseal key 2 of 3:
    ✓ accepted (2/3)
    Unseal key 3 of 3:
    ✓ accepted (3/3)

==> Verifying
    ✓ Vault is UNSEALED
```

Confirm:

```bash
make vault-status
# Sealed  false
```

> **You will do this again after every restart of the Vault VM.** That is Vault
> working as intended, not a gap in the automation.

---

## 7. Configure Vault

```bash
make vault-configure
```

Asks for the **root token** from step 5, then:

1. enables the KV v2 engine at `secret/`
2. copies `DJANGO_SECRET_KEY`, `POSTGRES_PASSWORD` and `REDIS_PASSWORD` out of
   the Ansible vault file into `secret/todo-app/production` — the same values
   the PostgreSQL and Redis roles configured, so the app and the databases agree
3. writes a read-only policy scoped to that single path
4. enables Kubernetes auth against `https://192.168.56.11:6443`
5. binds the role `todo-app` to the `external-secrets` and `todo/todo-todo-app`
   ServiceAccounts

Verify:

```bash
vagrant ssh vault -c 'export VAULT_ADDR=https://127.0.0.1:8200 \
  VAULT_CACERT=/opt/vault/tls/vault-ca.crt; \
  VAULT_TOKEN=<root-token> vault kv get secret/todo-app/production'
```

Then **revoke the root token** — it has no further purpose:

```bash
vagrant ssh vault -c 'export VAULT_ADDR=https://127.0.0.1:8200 \
  VAULT_CACERT=/opt/vault/tls/vault-ca.crt; \
  VAULT_TOKEN=<root-token> vault token revoke <root-token>'
```

---

## 8. Confirm secrets flow into the cluster

```bash
vagrant ssh control -c "kubectl get clustersecretstore vault-backend \
  -o jsonpath='{.status.conditions[0]}{\"\n\"}'"
```

You want `"reason":"Valid"`. If not, see
[Troubleshooting](#troubleshooting) — this is the single most likely place to
get stuck, and it is always one of: Vault sealed, auth not configured, or the
CA bundle not matching.

---

## 9. Deploy the application

### With ArgoCD (the intended path)

The Application was registered in step 4 and auto-syncs. Force a sync rather
than waiting for the poll:

```bash
make argocd-sync
```

Watch it:

```bash
vagrant ssh control -c "kubectl -n argocd get application todo-app"
# SYNC STATUS   HEALTH STATUS
# Synced        Healthy
```

ArgoCD UI:

```bash
make argocd-ui
# then https://192.168.56.10:8080  (user: admin)
```

### Or directly with Helm

```bash
make deploy
```

Same chart, same values, no ArgoCD involved. Useful when debugging, but note
ArgoCD will revert manual changes because `selfHeal` is on.

### What should happen

1. ArgoCD applies the chart
2. The `ExternalSecret` becomes Ready and creates the Secret `todo-todo-app`
3. The migration hook Job runs and completes
4. Two application replicas start, one per worker

```bash
vagrant ssh control -c "kubectl -n todo get externalsecret,secret,pods -o wide"
```

---

## 10. Verify end to end

```bash
make smoke
```

Checks replica count, anti-affinity placement, the migration hook, `/healthz`,
`/readyz` reporting both PostgreSQL and Redis healthy, and — the point of the
Redis layer — that a warm read is served from the cache.

Then open it. Add to your hosts file:

```
192.168.56.11  todo.local
```

- Linux/macOS: `/etc/hosts`
- Windows: `C:\Windows\System32\drivers\etc\hosts` (as Administrator)

Open <http://todo.local/> and watch the badge:

| Action | Badge |
|---|---|
| first load | `served from postgresql` |
| refresh | `served from redis` |
| add or edit a todo | back to `postgresql` |
| refresh again | `redis` |

---

## 11. Prove the config-rollout behaviour

```bash
make demo-rollout
```

Changes **only** `config.pageTitle`, holds the image constant, and asserts that
a new ReplicaSet was created and a running pod has the new value. Expected
output is in the README.

---

## After a reboot

Restarting your workstation, or `vagrant halt` / `vagrant up`, leaves Vault
**sealed**. The application pods will not get their secrets until you unseal.

```bash
vagrant up
make vault-unseal          # three key shares
make vault-status          # Sealed  false

# nudge the app if it was stuck waiting
vagrant ssh control -c "kubectl -n todo rollout restart deployment/todo-todo-app"
make smoke
```

Nothing else needs redoing — Vault's data, the cluster and the databases all
survive a reboot.

---

## Troubleshooting

### `vagrant up` fails on the host-only network

VirtualBox restricts host-only ranges. See [Network](#network) above.

### A VM has no memory / the host swaps badly

Reduce the kind VM in the `Vagrantfile` (`memory: 6144` → `4096`) and drop
`replicaCount` to 1 in `charts/todo-app/values-prod.yaml`.

### Nodes stay NotReady after `make vms`

Cilium did not install. The nodes have no CNI until it does.

```bash
vagrant ssh kind -c "kubectl --kubeconfig ~/.kube/config -n kube-system get pods -l k8s-app=cilium"
vagrant ssh kind -c "kubectl --kubeconfig ~/.kube/config -n kube-system logs ds/cilium -c cilium-agent --tail=50"
```

Agents CrashLooping usually means Cilium cannot reach the API server. With
kube-proxy disabled it needs the address directly, which the role reads from
the control-plane container — re-run `make provision` and check the
"Read the control-plane container address" task produced something.

### The Gateway stays at "Waiting for controller"

Almost always the missing **TLSRoute** CRD. It is not part of
`standard-install.yaml`, and Cilium's Gateway controller watches it
unconditionally:

```bash
vagrant ssh control -c "kubectl -n kube-system logs deploy/cilium-operator --tail=50 | grep -i tlsroute"
# no kind is registered for the type v1alpha2.TLSRouteList
```

Fix:

```bash
vagrant ssh control -c "kubectl apply -f https://raw.githubusercontent.com/kubernetes-sigs/gateway-api/v1.2.1/config/crd/experimental/gateway.networking.k8s.io_tlsroutes.yaml"
vagrant ssh control -c "kubectl -n kube-system rollout restart deploy/cilium-operator"
```

The playbook applies this already; you should only hit it after editing the
CRD steps in `roles/kind`.

### 503 through the Gateway while everything reports healthy

Gateway `Programmed`, HTTPRoute `Accepted`, pods `Ready`, and still 503. This
is a network-policy denial, and the datapath will name it:

```bash
vagrant ssh control -c "kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg monitor --type drop"
# xx drop (Policy denied) ... identity ingress->NNNNN
```

`identity ingress` is Cilium's Gateway Envoy. The chart's CiliumNetworkPolicy
allows it via `fromEntities: [ingress, ...]`; if you switched
`networkPolicy.type` to `standard`, that is the cause — an `ipBlock` rule
cannot match a cluster identity under Cilium.

### HTTPRoute is `NotAllowedByListeners`

The application namespace is missing the label the Gateway requires:

```bash
vagrant ssh control -c "kubectl label namespace todo gateway-access=true --overwrite"
```

### `ClusterSecretStore` is not `Valid`

Work through it in order:

```bash
# 1. Is Vault unsealed?
make vault-status

# 2. Can the cluster reach Vault at all?
vagrant ssh kind -c "nc -zv 192.168.56.13 8200"

# 3. What does ESO actually say?
vagrant ssh control -c "kubectl -n external-secrets logs -l app.kubernetes.io/name=external-secrets --tail=50"

# 4. Is the Kubernetes auth role bound?
vagrant ssh vault -c 'export VAULT_ADDR=https://127.0.0.1:8200 \
  VAULT_CACERT=/opt/vault/tls/vault-ca.crt; \
  VAULT_TOKEN=<root> vault read auth/kubernetes/role/todo-app'
```

`permission denied` → step 7 did not complete. `connection refused` → Vault
sealed or the firewall. `certificate signed by unknown authority` → the CA
bundle in the store does not match Vault's certificate; re-run `make addons`.

### `ExternalSecret` is not Ready

```bash
vagrant ssh control -c "kubectl -n todo describe externalsecret todo-todo-app"
```

`SecretSyncedError` names the cause. Usually the KV path is wrong — it must be
`todo-app/production` **without** a `/data/` segment; ESO inserts that itself
for KV v2.

### Pods are Pending

```bash
vagrant ssh control -c "kubectl -n todo describe pod <name> | tail -20"
```

`didn't match pod anti-affinity rules` means a scheduling constraint. See the
long note in `charts/todo-app/values.yaml`.

### Migration Job failed

It is deliberately left in place on failure so the logs survive:

```bash
vagrant ssh control -c "kubectl -n todo logs job/todo-todo-app-migrate"
```

### ArgoCD shows OutOfSync forever

Usually the Secret: ArgoCD and External Secrets both wanting to own it. The
`ignoreDifferences` block in `argocd/application.yaml` covers that; check it
survived any edits.

```bash
vagrant ssh control -c "kubectl -n argocd get application todo-app -o jsonpath='{.status.conditions}'"
```

### Pods cannot reach PostgreSQL

```bash
vagrant ssh kind -c "nc -z 192.168.56.12 5432"      # network
vagrant ssh db -c "sudo ufw status | grep 5432"      # firewall
vagrant ssh db -c "sudo cat /etc/postgresql/16/main/pg_hba.conf | tail -20"
```

---

## Teardown

```bash
make uninstall     # remove the Helm release, keep everything else
make down          # destroy all four VMs
```

`make down` keeps `ansible/group_vars/db/vault.yml` so a rebuild reuses the same
infrastructure credentials. Delete it manually to rotate them.

**Vault's data is destroyed with the VM.** The unseal keys from step 5 are then
worthless — a rebuilt Vault is a new Vault and needs initializing again.

---

## What to expect at each stage

| After | State |
|---|---|
| step 2 | 4 VMs, PostgreSQL + Redis serving, 3-node cluster, Vault running but sealed |
| step 4 | ESO, ArgoCD, Reloader installed; ClusterSecretStore present but not Valid |
| step 5 | Vault initialized, still sealed, you hold five key shares |
| step 6 | Vault unsealed |
| step 7 | Secrets in Vault, Kubernetes auth bound; store goes Valid |
| step 9 | ExternalSecret Ready, Secret created, migrations run, 2 replicas serving |
| step 10 | Smoke tests green, app reachable at `http://todo.local/` |
