# infra-management

Infrastructure for the [todo-app](https://github.com/miraccan00/HelloWorldApp):
a four-VM Vagrant lab running a kind Kubernetes cluster, PostgreSQL and Redis
built by hand-written Ansible roles, HashiCorp Vault on its own host, and a
self-authored Helm chart that ArgoCD reconciles from Git while External Secrets
Operator supplies the credentials.

```bash
make vms     # four provisioned VMs
make addons  # external-secrets, argocd, reloader
# then initialize Vault by hand — see INSTALL.md
```

**Start with [INSTALL.md](INSTALL.md).** There is no single command that brings
everything up, because initializing Vault is deliberately manual: the unseal
keys are shown once and must end up with a person, not in a log file.

The consolidated requirements this was built against are in
[`docs/requirements.pdf`](docs/requirements.pdf).

---

## Contents

New here? **[docs/](docs/)** is the guided path: [what you need to
install](docs/prerequisites.md) → [the architecture, in six
diagrams](docs/architecture.md) → [the runbook](INSTALL.md) → [how to prove it
works](docs/verification.md). What the lab taught us the hard way is in
[.claude/lessons/](.claude/lessons/). This file is the design rationale behind all
of it.

- [Architecture](#architecture)
- [Quickstart](#quickstart)
- [What each piece does](#what-each-piece-does)
- [The config-rollout requirement](#the-config-rollout-requirement)
- [CI/CD and the promotion flow](#cicd-and-the-promotion-flow)
- [Verification](#verification)
- [Things that went wrong](#things-that-went-wrong)
- [Reference](#reference)
- [What I would change for real production](#what-i-would-change-for-real-production)

---

## Architecture

```
                              host (192.168.56.1)
                                      │
        ┌─────────────────────────────┼─────────────────────────────┐
        │                     192.168.56.0/24                       │
        │                             │                             │
┌───────▼────────┐   ┌────────────────▼─────┐   ┌──────────────┐  ┌─▼──────────────┐
│ control  .10   │   │  kind          .11   │   │  db    .12   │  │ vault    .13   │
│                │   │                      │   │              │  │                │
│ Ansible master │──▶│ Docker               │   │ PostgreSQL16 │  │ HashiCorp      │
│ kubectl, helm  │   │ ┌──────────────────┐ │   │ Redis 7      │  │ Vault          │
│                │   │ │ control-plane    │ │   │              │  │                │
│ 1 vCPU / 1.5G  │   │ │ worker A (zone-a)│ │◀──┤ scram-sha-256│  │ raft + TLS     │
└────────────────┘   │ │ worker B (zone-b)│ │   │ ufw: /24     │  │ SEALED until a │
                     │ └──────────────────┘ │   │ 2 vCPU / 2G  │  │ human unseals  │
                     │  argocd              │   └──────────────┘  │ 1 vCPU / 1G    │
                     │  external-secrets    │──────────────────────▶ ufw: /24      │
                     │  reloader            │   reads secrets      └────────────────┘
                     │ 4 vCPU / 8G          │
                     └──────────────────────┘
                              ▲
                              │ pulls desired state
                     ┌────────┴─────────┐
                     │  Git (this repo) │   contains NO credentials
                     └──────────────────┘
```

**The database lives outside the cluster on purpose.** Most teams run managed
PostgreSQL, not a StatefulSet the application team owns. Building the chart
against a database it does not control is the more realistic exercise — and it
means the chart has to solve a real problem (reaching an off-cluster endpoint
through a Service) rather than wiring two pods together.

The in-cluster alternative still exists, selected by one value, for CI runners
and anyone without VMs:

| `postgresql.mode` | Where the database runs |
|---|---|
| `external` (default) | The `db` VM, provisioned by Ansible |
| `in-cluster` | A StatefulSet in this chart, using the official `postgres` image |

Both modes expose the database under the **same in-cluster Service name**, so
the application cannot tell them apart and needs no rebuild to switch.

**Routing:** kind runs its nodes as containers on a Docker bridge inside the
`kind` VM. Pod egress is SNATed to that VM's `192.168.56.11` address, which
reaches `192.168.56.12:5432` directly. That is why `pg_hba.conf` is scoped to
the subnet rather than to a pod CIDR, and why Docker's default address pool is
pinned to `172.30.0.0/16` — so a Docker bridge can never collide with the lab
network and blackhole the database.

---

## Quickstart

### Prerequisites

| Tool | Version |
|---|---|
| Vagrant | 2.3+ |
| VirtualBox | 7.0+ |
| Free RAM | ~16 GB (the four VMs request 12.5 GB) |
| Free disk | ~25 GB |

The lab uses `192.168.56.0/24`, which is inside VirtualBox's default host-only
allowance — no `/etc/vbox/networks.conf` edit needed.

### The sequence

**[INSTALL.md](INSTALL.md) is the runbook.** Summary:

```bash
git clone https://github.com/miraccan00/infra-management
cd infra-management

make vms              # 4 VMs + Ansible                        ~20 min
make verify           # assert the infrastructure is real
make addons           # external-secrets, argocd, reloader

make vault-init       # MANUAL — 5 unseal keys, shown once
make vault-unseal     # MANUAL — 3 of the 5
make vault-configure  # secrets + Kubernetes auth

make argocd-sync      # ArgoCD deploys from Git
make smoke            # end-to-end checks
make demo-rollout     # prove a config-only change rolls the pods
```

There is no single command for all of it, and that is the design: the three
`vault-*` steps put a human between the automation and the creation of a
credential.

Then add to your hosts file:

```
192.168.56.11  todo.local
```

and open <http://todo.local/>.

`make` on its own lists every target. `make down` destroys everything.

### No Vagrant? Cluster-only path

```bash
make kind-up      # kind cluster on this machine
make kind-deploy  # in-cluster PostgreSQL and Redis
make kind-smoke
```

This is exactly what CI does.

---

## What each piece does

```
Vagrantfile                 4 VMs on a private network
kind/kind-cluster.yaml      1 control-plane + 2 workers, 2 synthetic zones
argocd/application.yaml     what ArgoCD reconciles
docs/requirements.md|pdf    the consolidated specification
INSTALL.md                  step-by-step runbook
ansible/
  site.yml                  top-level playbook
  roles/common/             packages, timezone, default-deny ufw
  roles/postgresql/         install, configure, provision, harden, back up
  roles/redis/              install, configure, harden
  roles/vault/              install + TLS + raft; NEVER init or unseal
  roles/kind/               kind, Cilium, Gateway API CRDs, metrics-server
k8s/gateway.yaml            the shared Gateway (infrastructure-owned)
  roles/docker/             Docker Engine on the kind host
  roles/kind/               kind, kubectl, cluster creation, ingress, metrics
  roles/kubetools/          kubectl + helm + kubeconfig on the control node
charts/todo-app/            the Helm chart
scripts/                    automation, all idempotent
.github/workflows/          validate.yml — the only one; see below
```

### The PostgreSQL role

Written from scratch rather than pulled from Galaxy — this also covers the
brief's alternative track ("an Ansible module for installation and configuration
of a PostgreSQL instance").

- **install** — PGDG apt repository with a pinned major version, because Ubuntu
  22.04 ships PostgreSQL 14 and the lab, CI and production should not drift
- **configure** — templated `postgresql.conf` and `pg_hba.conf`. The config
  template is `validate`d before it is installed, so a typo becomes a task
  failure naming the line rather than a server that will not start
- **provision** — database, application role, extensions. The role is
  `NOSUPERUSER,NOCREATEDB,NOCREATEROLE` and owns only the `public` schema, which
  is the least privilege that still lets Django migrate
- **harden** — ufw allows 5432 from `192.168.56.0/24` only, and the role then
  *asserts* the port is not open to the world rather than trusting the default
- **backup** — nightly `pg_dump` with rotation, run once during provisioning and
  verified to have produced a non-empty dump. A backup job nobody has executed
  is not a backup

Two tuning choices worth explaining: `random_page_cost = 1.1` because the
default of 4.0 assumes spinning disks and makes the planner avoid index scans it
should be choosing; and `log_min_duration_statement = 200`, which is the
cheapest way to find the query that will eventually cause an incident.

Secrets live in `ansible/group_vars/db/vault.yml`, encrypted with Ansible Vault
and gitignored. `scripts/bootstrap.sh` generates one with random passwords if
none exists, so the lab comes up without anyone inventing credentials.

### The Redis role

`allkeys-lru` eviction and `appendonly everysec`. Both follow from what the data
is: a rebuildable cache plus sessions. Under memory pressure, evicting is
correct and refusing writes would be an outage — `noeviction` here would take
the site down to protect data that can be regenerated from PostgreSQL. `everysec`
bounds session loss on restart to one second without paying for fsync-always.

### The Helm chart

Self-authored. Production posture is in the templates, not in the README:

- 2 replicas with pod anti-affinity and topology spread across two zones
- `maxUnavailable: 0` — capacity never drops during a rollout
- `/readyz` for readiness, `/healthz` for liveness, plus a startup probe
- `runAsNonRoot`, read-only root filesystem, all capabilities dropped,
  `seccompProfile: RuntimeDefault`
- ServiceAccount with `automountServiceAccountToken: false` — the app never
  calls the Kubernetes API, and a token that is not mounted cannot be stolen
- CiliumNetworkPolicy: ingress from the Gateway's Envoy and the kubelet only,
  egress to DNS and the database — see the networking section below
- PodDisruptionBudget keeping one replica through a node drain
- migrations as a Helm hook Job, never in the pod entrypoint
- `preStop` sleep before SIGTERM, so endpoint removal finishes before gunicorn
  stops accepting — the difference between a clean rollout and 502s on each deploy

**No CPU limit, but a memory limit.** A CPU limit throttles at the quota even on
an idle node, producing latency spikes exactly under load. The request already
guarantees a share. Memory is incompressible, so it is capped.

---

## The config-rollout requirement

A ConfigMap consumed as environment variables is read **once**, at process
start. Editing it changes nothing for running pods: Kubernetes does not restart
them and gunicorn never re-reads its environment. The usual result is a config
change that looks deployed and simply is not in effect.

The chart stamps a hash of the rendered ConfigMap onto the **pod template**:

```yaml
annotations:
  checksum/config: {{ include (print $.Template.BasePath "/configmap.yaml") . | sha256sum }}
  checksum/secret: {{ include (print $.Template.BasePath "/secret.yaml") . | sha256sum }}
```

Because the annotation is part of the pod spec, changing it changes the
pod-template-hash, so Kubernetes creates a new ReplicaSet and performs an
ordinary rolling update — with the same readiness gating and `maxUnavailable: 0`
guarantee as an image change.

The annotation must be on the **pod template**, not on the Deployment's own
metadata. An annotation up there is not part of the pod spec and rolls nothing.

### Proof

`scripts/demo-config-rollout.sh` changes only `config.pageTitle` and asserts the
image is unchanged. Real output from a live cluster:

```
===================== BEFORE =====================
image           : todo-app:e2e
PAGE_TITLE      : Todo (dev)
checksum/config : 094b673a604874174532ea6dbf92dd3918b4f651bed80b3e6373297be6ebbedd
ReplicaSet      : todo-todo-app-589756f6b8
generation      : 1

========== helm upgrade: config.pageTitle ONLY ==========
Release "todo" has been upgraded. Happy Helming!
deployment "todo-todo-app" successfully rolled out

===================== AFTER =====================
image           : todo-app:e2e
PAGE_TITLE      : Rollout proof
checksum/config : 40a83f7045bd6b3b5f6a796acf08d71382f9b8228093aa23f16cbdb8f8cf3dd3
ReplicaSet      : todo-todo-app-b84ddb5b9
generation      : 2

===================== ASSERTIONS =====================
image unchanged        : True   (todo-app:e2e)
checksum changed       : True
new ReplicaSet created : True   (todo-todo-app-589756f6b8 -> todo-todo-app-b84ddb5b9)
generation advanced    : True   (1 -> 2)
live pod has new value : True   ('Rollout proof')
```

The last assertion is the one that matters: it reads `PAGE_TITLE` out of a
running container's environment. Everything above it is machinery.

`validate.yml` asserts in CI that the annotation exists and that it changes when
configuration changes, so the behaviour cannot regress silently.

---

## Networking — Cilium and Gateway API

kindnet and ingress-nginx are gone. The cluster runs **Cilium** as its CNI with
kube-proxy replaced by eBPF, and **Gateway API** instead of Ingress.

### External access without a LoadBalancer

There is no cloud provider here, so `type: LoadBalancer` would stay `<pending>`
forever. The usual answers are MetalLB or Cilium's own LB-IPAM with L2
announcements — both of which put the load-balancer IP on the Docker bridge
*inside* the kind VM, where the host cannot reach it without a static route and
a change to the VM's forwarding policy.

Cilium 1.16+ offers a better fit: **`gatewayAPI.hostNetwork.enabled=true`**.
Envoy binds the listener directly in the node's network namespace, and that mode
disables LoadBalancer Services entirely.

```
host                     http://todo.local
  │
192.168.56.11:80         kind VM
  │                      kind extraPortMapping
control-plane node :80   Envoy, in the node's host netns
  │                      matched by gatewayAPI.hostNetwork.nodes.matchLabels
HTTPRoute                hostname + path
  │
Service → pod
```

No LoadBalancer, no MetalLB, no LB-IPAM, no static routes. The `ingress-ready`
label and the 80/443 port mappings were already in the kind config for
ingress-nginx and carried over unchanged.

### Why Gateway API rather than Ingress

Ingress mixed two ownerships into one object: the listener port and TLS
(cluster concerns) alongside path routing (application concern). Gateway API
splits them:

| Resource | Owner | Here |
|---|---|---|
| `GatewayClass` | the CNI | `cilium`, created by Cilium |
| `Gateway` | cluster operator | `k8s/gateway.yaml` |
| `HTTPRoute` | application team | `charts/todo-app` |

The Gateway's `allowedRoutes` selector decides which namespaces may attach, so
the app team changes its own routing without touching the cluster edge, and the
operator keeps control of who publishes on it.

### Two things that cost real debugging time

**The TLSRoute CRD is not in the standard channel.** Cilium's Gateway
controller watches `TLSRoute` unconditionally. Without that CRD every reconcile
fails with `no kind is registered for the type v1alpha2.TLSRouteList` and the
Gateway sits at `Programmed=Unknown / "Waiting for controller"` indefinitely.
Nothing in the Gateway's status mentions a CRD — the evidence is only in the
cilium-operator log. The Ansible role now applies the experimental TLSRoute CRD
alongside `standard-install.yaml`.

**Under Cilium, `ipBlock` does not mean "any source".** Cilium resolves every
source to an identity: cluster nodes are `host` or `remote-node`, and only
genuinely external addresses are `world`. A Kubernetes NetworkPolicy `ipBlock`
rule matches `world` alone, so `ipBlock: 0.0.0.0/0` does **not** permit traffic
from a node however permissive it looks.

That broke the Gateway path while looking perfectly healthy: Gateway
`Programmed`, HTTPRoute `Accepted` and `ResolvedRefs`, all pods `Ready`, and
every request a 503. Probes kept passing because Cilium allows host→pod on the
same node by default and kubelet is always same-node.

The datapath gave the answer directly:

```
$ cilium-dbg monitor --type drop
xx drop (Policy denied) ... identity ingress->41767:
   10.244.0.213:42751 -> 10.244.1.183:8000 tcp SYN
```

`ingress` — a reserved identity for Cilium's own Gateway/Ingress Envoy, distinct
from `host` even though that Envoy runs in the node's netns. So the chart now
ships a **CiliumNetworkPolicy** (`networkPolicy.type: cilium`, the default) that
says what is meant:

```yaml
ingress:
  - fromEntities: [ingress, host, remote-node, health]
```

which is also narrower than the `ipBlock: 0.0.0.0/0` it replaced. The standard
NetworkPolicy remains available under `networkPolicy.type: standard` for a
cluster running a different CNI.

The policy is tight enough that it denied the chart's own `helm test` pod, which
now has its own explicitly scoped rule.

---

## Secrets — Vault and External Secrets

Application credentials are not in this repository, and cannot be. That is what
makes it safe for ArgoCD to reconcile production from Git.

```
  Vault VM (.13)                 kind cluster (.11)
  ┌────────────────┐             ┌──────────────────────────────────┐
  │ secret/        │             │  external-secrets                │
  │  todo-app/     │◀────────────┤  authenticates as the pod's own  │
  │   production   │  TLS + k8s  │  ServiceAccount — no static      │
  │                │  auth       │  credential in the cluster       │
  │ DJANGO_SECRET  │             │            │                     │
  │ POSTGRES_PASS  │             │            ▼                     │
  │ REDIS_PASS     │             │  Secret todo-todo-app            │
  └────────────────┘             │            │                     │
        ▲                        │            ▼                     │
        │ manual unseal          │  Deployment reads it as env      │
     [ human ]                   └──────────────────────────────────┘
```

### What is manual, and why

Ansible installs and starts Vault, then stops. It never runs
`vault operator init` and never unseals.

`vault operator init` emits the unseal key shares and the root token exactly
once. Running it from Ansible would route those through Ansible's stdout, its
log files, and any CI system that invoked the playbook — the precise exposure
Vault exists to remove. Automating unseal is worse: the key material would have
to live somewhere the automation can read, and a Vault that unseals itself is a
Vault anyone with host access can unseal.

So the sequence is:

```bash
make vault-init        # MANUAL — prints 5 key shares and a root token, once
make vault-unseal      # MANUAL — 3 of the 5, after every restart
make vault-configure   # KV path, read-only policy, Kubernetes auth role
```

### Design choices

**Kubernetes auth, not AppRole.** AppRole needs a `role_id`/`secret_id` stored
in the cluster — a credential to fetch credentials. With Kubernetes auth, Vault
validates the pod's ServiceAccount token against the cluster's TokenReview API,
so there is no static secret in the cluster at all.

**TLS with a private CA, not `insecure: true`.** Disabling verification on the
client that holds every credential in the system is not a shortcut worth taking.
The Ansible role generates a CA and a server certificate; `install-addons.sh`
puts the CA bundle into the `ClusterSecretStore`.

**Least privilege.** The policy grants `read` on exactly one KV path. No write,
no delete, no listing of anything else.

**Failing closed.** If Vault is sealed, the `ExternalSecret` never becomes
Ready, the Secret is never created, and the pods do not start. An application
that cannot get its real credentials should fail visibly rather than start with
placeholders.

### The rollout guarantee, preserved

Once ESO owns the Secret, Helm no longer renders it, so `checksum/secret` cannot
see its contents. A password rotated in Vault would update the Kubernetes Secret
while running pods kept the old value — the same silent-staleness failure that
`checksum/config` exists to prevent, just relocated.

**Stakater Reloader** closes it. The Deployment carries
`secret.reloader.stakater.com/reload`, so a Secret rewritten by ESO restarts the
workloads that consume it.

### Where each kind of secret lives

| Secret | Store | Why there |
|---|---|---|
| PostgreSQL / Redis passwords used to *create* those accounts | Ansible Vault (`group_vars/db/vault.yml`, gitignored) | The roles that create the accounts need them before any cluster exists |
| The same values, for the application to *consume* | HashiCorp Vault | Runtime distribution to the cluster, with audit and rotation |
| Django `SECRET_KEY` | HashiCorp Vault | Only ever needed at runtime |
| Anything in `values-prod.yaml` | — | Nothing. CI asserts the production profile renders no `Secret` at all |

`vault-configure.sh` copies the first into the second, once, so the application
and the databases cannot disagree about a password.

---

## CI/CD and the promotion flow

```
feature ──PR──▶ devops-app:main
                     │
                     ├─ test  (ruff, migrations check, check --deploy, pytest)
                     ├─ build
                     ├─ scan  (Trivy — blocks on CRITICAL/HIGH with a fix)
                     ├─ push  ghcr.io/miraccan00/helloworldapp:sha-abc1234
                     │
                     └─ promote ─────▶ PR on infra-management
                                            │  values-prod.yaml: image.tag
                                            │
                                       validate.yml   (~2 min, no cluster)
                                            │  chart renders
                                            │  prod ships no Secret
                                            │  config checksum still changes
                                            │  HTTPRoute attaches to the Gateway
                                            │  the bumped tag EXISTS in GHCR
                                            │
                                          merge
                                            │
                                  ArgoCD notices the new commit
                                            │
                                  helm template + apply, prune, selfHeal
                                            │
                       ExternalSecret pulls credentials from Vault
                                            │
                                    pods start with real secrets
```

Nothing in that flow carries a cluster credential, and nothing in Git carries an
application credential.

### One workflow, and why it is the one

This repository needs **no CI at all** for delivery to work. The image is built,
scanned and pushed by `devops-app`; the bump PR is opened by `devops-app`;
ArgoCD pulls from inside the cluster. Nothing here has to reach anything.

What it does need is a guard on the merge. That PR is written by a bot and
merged by a person who is likely to just click the button, and ArgoCD deploys
the result immediately.

The check that most earns its place is the last one: **does the tag actually
exist in the registry?** A typo, a cancelled push job or a deleted package
version produces a PR that looks perfectly correct, merges cleanly, and leaves
ArgoCD deploying an image that cannot be pulled — surfacing as "the site is
down" rather than as a bad commit.

The heavyweight checks — `ansible-lint`, `shellcheck`, `yamllint`,
`kubeconform`, Trivy config — are **not** in CI. They cover code that changes
rarely and by hand, so they live in `make lint-all` and run locally:

```bash
make lint-all
```

There is deliberately no end-to-end workflow. Standing up kind plus Cilium on a
GitHub runner takes 12–15 minutes and is the flakiest thing in the repository;
the real end-to-end proof is `make smoke` and `make demo-rollout` against the
actual lab, where the topology is the one that matters.

### Why ArgoCD rather than a deploy job

The cluster is a kind cluster inside a VirtualBox VM. It has a private address
and no public endpoint, so **a GitHub-hosted runner cannot reach it**. That left
two bad options: a self-hosted runner executing workflow code on the lab host,
or exposing the cluster API so a build system could talk to it.

Reversing the direction removes the problem instead of working around it.
ArgoCD runs inside the cluster and pulls; nothing outside holds credentials to
it. CI's entire responsibility is opening a pull request that changes one line
in Git, and merging that PR is the deployment.

It also makes drift visible: a hand-edited live resource shows up as OutOfSync,
and `selfHeal` puts it back.

The push-based `cd.yml` and the self-hosted runner registration were **deleted**
rather than kept as an alternative — two deploy paths that can disagree is worse
than one.

### Required secrets

| Repository | Secret | Purpose |
|---|---|---|
| `devops-app` | `INFRA_REPO_TOKEN` | PAT with `repo` scope, to open the bump PR here. `GITHUB_TOKEN` cannot write across repositories |
| `devops-app` | `GITHUB_TOKEN` | Automatic. GHCR push |

---

## Verification

Nothing in this repository is claimed on the strength of "it should work". Every
layer has a check that runs.

### Static

| Check | Result |
|---|---|
| `shellcheck -S warning` on 11 scripts | clean |
| `ansible-playbook site.yml --syntax-check` | passes |
| `ansible-lint` (required profile `moderate`) | **passes at `production`** |
| `yamllint` | clean |
| `helm lint --strict` × 3 values files | 0 failed |
| `helm template` → `kubeconform -strict` | validates |

### Live

Against a real kind cluster with 1 control-plane and 2 workers:

```
$ kubectl get nodes
NAME                     STATUS   ROLE            ZONE
todo-lab-control-plane   Ready    control-plane
todo-lab-worker          Ready                    zone-a
todo-lab-worker2         Ready                    zone-b

$ kubectl -n todo get pods -o wide
NAME                             READY   STATUS    NODE
todo-todo-app-589756f6b8-44gff   1/1     Running   todo-lab-worker2
todo-todo-app-589756f6b8-4pvqs   1/1     Running   todo-lab-worker      <- spread
todo-todo-app-postgresql-0       1/1     Running   todo-lab-worker2
todo-todo-app-redis-0            1/1     Running   todo-lab-worker
```

```
$ helm test todo -n todo --logs
Phase: Succeeded
==> liveness
    ok
==> readiness (PostgreSQL and Redis reachable from the pods)
{"status": "ready", "checks": {"postgresql": {"ok": true, ...}, "redis": {"ok": true, ...}}}
    ok
==> todo list renders
    ok
==> cache-aside: second read is served from Redis
    ok
all checks passed
```

The migration hook completed and cleaned itself up; the config-rollout proof is
in the section above.

### Idempotency

`scripts/verify-infra.sh` re-runs the whole playbook and fails if the second run
reports any change. A configuration-management repository whose second run
differs from its first is not managing anything.

---

## Things that went wrong

Deploying to a real cluster found five bugs that rendering templates never
would. They are listed because the fixes are the interesting part of this
repository.

**1. The migration hook deadlocked in in-cluster mode.** A `pre-install` hook
runs *before* Helm creates the release's normal resources, so it waited for a
database that Helm could not create until the hook finished. The hook phase is
now conditional: `pre-install` when the database is external and already exists,
`post-install` when the chart itself creates it.

**2. The hook Job referenced a ServiceAccount that did not exist yet.** Same
cause — hooks precede normal resources. Presents as
`error looking up service account`. The Job needs no API access at all, so it now
uses the namespace default with its token unmounted.

**3. Anti-affinity made the migration Job unschedulable.** The Job's pod carried
the web pods' selector labels, so the Deployment's `required` anti-affinity
refused to place it on either worker. It sat `Pending` until the deadline and
reported a timeout that said nothing about affinity. The databases had the same
problem. All non-web pods now carry component-scoped identity labels.

**4. `required` anti-affinity deadlocked every rolling update.** With
`replicaCount == node count`, `maxUnavailable: 0` and `maxSurge: 1`, an upgrade
must create a third pod before retiring either old one — and under a required
rule that pod has nowhere to go. The rollout hung on *every* deploy. Worse, the
rule is enforced **symmetrically**: the old pods block the new one, so flipping
the value to `preferred` does not unstick an already-stuck rollout without a
manual `kubectl delete pod`. Default is now `preferred`.

**5. Bitnami withdrew their images from Docker Hub.** The chart originally used
the `bitnami/postgresql` and `bitnami/redis` subcharts. Every pinned tag they
reference now 404s:

```
$ docker manifest inspect bitnami/postgresql:17.1.0-debian-12-r0
no such manifest
```

The in-cluster databases are now StatefulSets written in this chart against the
official `postgres` and `redis` images. Less configurable, but the chart has no
external repository that has to be reachable at deploy time — and no vendor
distribution policy that can break it overnight.

Trivy also rejected the application's first build over a CRITICAL SQL injection
in Django 5.1.4 (CVE-2025-64459); that one is documented in the application
repository's README.

---

## Reference

### Hosts

| Host | IP | Specs | Role |
|---|---|---|---|
| `control` | 192.168.56.10 | 1 vCPU / 1.5 GB | Ansible, kubectl, helm, CD runner |
| `kind` | 192.168.56.11 | 4 vCPU / 6 GB | Docker + kind cluster |
| `db` | 192.168.56.12 | 2 vCPU / 2 GB | PostgreSQL 16, Redis 7 |

### Pinned versions

| Component | Version |
|---|---|
| Kubernetes | v1.31.4 |
| kind | v0.25.0 |
| Helm | v3.16.3 |
| PostgreSQL | 16 (PGDG) |
| Redis | 7 |
| Ubuntu | 22.04 |

### Scripts

| Script | Purpose |
|---|---|
| `bootstrap.sh` | Everything, from nothing |
| `verify-infra.sh` | Assert the lab matches what the playbook claims, including idempotency |
| `deploy.sh` | `helm upgrade --install` to the lab, credentials read from the vault |
| `deploy-local.sh` | Same, against whatever cluster kubectl points at (CI) |
| `smoke-test.sh` | End-to-end checks including the cache-aside behaviour |
| `demo-config-rollout.sh` | The config-rollout proof |
| `create-cluster.sh` | kind cluster without Vagrant |
| `teardown.sh` | Destroy the lab, or just the release with `--release` |

### Troubleshooting

**`vagrant up` fails on the host-only network.** VirtualBox restricts host-only
ranges. `192.168.56.0/24` is allowed by default; if it was changed, add
`* 192.168.56.0/21` to `/etc/vbox/networks.conf`.

**Pods cannot reach PostgreSQL.** Check the chain in order:
`vagrant ssh kind -c "nc -z 192.168.56.12 5432"`, then `ufw status` on `db`,
then `pg_hba.conf`. `scripts/verify-infra.sh` tests all three.

**`helm upgrade` hangs at "1 out of 2 new replicas have been updated".** Almost
always a scheduling constraint — see item 4 above.
`kubectl describe pod <pending>` names the reason.

**Migration Job failed.** It is left in place on failure precisely so its logs
survive: `kubectl -n todo logs job/todo-todo-app-migrate`.

---

## What I would change for real production

This is a lab. The honest list of what is missing:

- **Managed PostgreSQL** (RDS, Cloud SQL) instead of a VM — automated failover,
  point-in-time recovery, patching. The chart already talks to an external
  endpoint, so this is a values change.
- **Vault HA and auto-unseal.** One Vault node with manual unseal is right for
  this lab and wrong for production: a reboot means an outage until someone is
  available with three key shares. Real deployments run a raft cluster of three
  or five with auto-unseal against a managed KMS — which moves the trust to the
  KMS rather than removing it.
- **Vault as the source of truth, not a copy.** Today `vault-configure.sh`
  copies the database passwords out of the Ansible vault into Vault. Better
  would be Vault's database secrets engine issuing short-lived, per-pod
  PostgreSQL credentials, so nothing static exists to copy.
- **TLS for the application.** cert-manager plus a real certificate, then flip
  `sslRedirect`, `sessionCookieSecure`, `csrfCookieSecure` to true and set
  `hstsSeconds`. The settings already read these from config. Vault itself
  already has TLS.
- **A private Git repository, or signed commits.** ArgoCD reconciling from a
  public repository is safe because it holds no credentials, but anyone who can
  merge can deploy. Branch protection plus signed commits is the missing half.
- **Observability.** Prometheus, Grafana and Loki. The application already emits
  structured JSON to stdout and exposes health endpoints; nothing scrapes them.
- **Backups that are restored.** The `pg_dump` cron is verified to produce a
  non-empty file, which is not the same as a tested restore. WAL archiving with
  pgBackRest and a scheduled restore drill.
- **More than two workers**, so anti-affinity can be `required` and still leave
  surge capacity for rollouts.

---

Created by Mirac Yilmaz.
