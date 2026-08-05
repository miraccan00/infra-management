# Verification

How to prove the lab works, from "did Ansible tell the truth" up to "does a
config-only change actually restart the process". Every command here runs from
the repository root on your host.

## The four levels

| Level | Command | Asserts |
|---|---|---|
| Static | `helm lint` · `helm template` · `yamllint` · `shellcheck` (see below) | The chart renders, the YAML is valid, the manifests match Kubernetes schemas, the shell is clean |
| Infrastructure | `./scripts/verify-infra.sh` | The VMs, services, firewalls, CNI and Gateway are genuinely in the state claimed |
| Application | `./scripts/smoke-test.sh` | The release is scheduled correctly, migrated, serving, and using its cache |
| Behaviour | `./scripts/demo-config-rollout.sh` | A ConfigMap-only change reaches the running pods |

## 1. Static — before anything is running

These need no VMs.

```bash
helm lint charts/todo-app --values charts/todo-app/values.yaml
helm lint charts/todo-app --values charts/todo-app/values-prod.yaml
helm template todo charts/todo-app --values charts/todo-app/values-prod.yaml > /dev/null
yamllint .
shellcheck scripts/*.sh
```

With `make`: `make lint-all` runs all of it, including `kubectl-validate` against
real Kubernetes schemas.

CI runs the same checks plus four the linters cannot express, in
`.github/workflows/validate.yml`:

- the chart renders under every values file
- **no credential reaches production values** — a step that exists to fail loudly
  if one ever does
- rollout-on-config-change still works
- routing is consistent across the Gateway, the HTTPRoute and the chart
- the bumped image tag actually exists in the registry

## 2. Infrastructure

```bash
./scripts/verify-infra.sh
```

Every line is an assertion with a pass/fail marker. What it covers:

| Group | Checks |
|---|---|
| Reachability | all four VMs answer over SSH |
| PostgreSQL | service active · listening on 5432 · `todoapp` database exists · reachable from the kind host · **not** reachable on `0.0.0.0` — the firewall is scoped to the lab `/24` |
| Redis | service active · reachable from the kind host |
| Vault | service active · listening on 8200/8443 · reachable from the kind host · serving TLS signed by the lab CA · **not** reachable outside the lab subnet |
| Cluster | every Cilium agent Ready · Cilium reports itself healthy · **kube-proxy is absent**, replaced by eBPF · the Cilium GatewayClass exists · `Gateway todo-gateway` is `Programmed` · port 80 answers on the kind VM, proving host-network Envoy |
| Idempotency | re-runs the Ansible playbook and requires `changed=0` |

The negative checks matter as much as the positive ones. "PostgreSQL is
reachable" is easy; "PostgreSQL is reachable from the cluster *and from nowhere
else*" is the actual requirement.

## 3. Application

```bash
./scripts/smoke-test.sh
```

| Step | What it proves |
|---|---|
| Workload state | the expected replicas are Ready |
| Anti-affinity | replicas are actually spread across `zone-a` and `zone-b`, so the `topologySpreadConstraints` in the chart mean something — with one node they would be satisfied trivially and prove nothing |
| Migration job | the schema migration ran to completion |
| HTTP endpoints | the app answers through the Gateway |
| Cache-aside behaviour | reads come from Redis on the second request, not from PostgreSQL again |
| Helm test | `helm test` hooks pass |

## 4. Behaviour — the config-rollout requirement

```bash
./scripts/demo-config-rollout.sh
```

Changes a value in the ConfigMap and nothing else — no image change, no chart
version bump — then shows the pods rolling and the new value being served. This is
Reloader doing its job. Without it, a ConfigMap edit updates the object and leaves
the old value in the running process, which is one of the quieter ways a
deployment can lie to you.

## Checking by hand

The commands below are the ones worth knowing when a script says something is
wrong. All of them are run from the host.

**Is the app actually serving?** No hosts-file entry needed — the Gateway routes
on the `Host` header:

```bash
curl -H 'Host: todo.local' -o /dev/null -w '%{http_code}\n' http://192.168.56.11/healthz   # 200
curl -H 'Host: todo.local' -o /dev/null -w '%{http_code}\n' http://192.168.56.11/readyz    # 200
curl -H 'Host: todo.local' -o /dev/null -w '%{http_code}\n' http://192.168.56.11/          # 302 → login
curl -H 'Host: todo.local' -L http://192.168.56.11/todos/ | grep -o 'served from <strong>[a-z]*</strong>'
```

A `404` here almost always means the `Host` header did not match the HTTPRoute —
not that the app is down.

**Is the cluster healthy?**

```bash
vagrant ssh kind -c 'kubectl get nodes'
vagrant ssh kind -c 'kubectl get pods -A | grep -vE "Running|Completed"'   # ideally empty
vagrant ssh kind -c 'kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status --brief'
```

If nodes are `Ready` but pods are `Unknown`, read
[lesson: the address Cilium must not remember](../.claude/lessons/cilium-apiserver-address.md)
before anything else. That specific combination has one common cause.

**Is Vault unsealed, and is the secret flowing?**

```bash
vagrant ssh vault -c 'export VAULT_ADDR=https://127.0.0.1:8200 \
  VAULT_CACERT=/opt/vault/tls/vault-ca.crt; vault status'      # Sealed  false

vagrant ssh kind -c 'kubectl get clustersecretstore'           # vault-backend  Valid  True
vagrant ssh kind -c 'kubectl get externalsecrets -A'           # SecretSynced  True
```

`InvalidProviderConfig` on the store and `SecretSyncedError` on the
ExternalSecret, together, mean Vault is sealed. Unseal, then either wait out the
refresh interval or force it:

```bash
vagrant ssh kind -c 'kubectl -n todo annotate externalsecret todo-todo-app force-sync=1 --overwrite'
```

Note that the application keeps serving while this is broken — the Kubernetes
Secret from the last successful sync is still there. A sealed Vault stops secrets
being *refreshed*; it does not delete what already landed. Convenient, and easy to
mistake for "the secret path works".

**Is the Vault UI up?**

```bash
curl -sk -o /dev/null -w '%{http_code}\n' https://192.168.56.13:8200/ui/       # 200
```

Then open <https://192.168.56.13:8200/ui/> and accept the lab CA warning. On
Windows, `--cacert` will not help — see
[architecture.md](architecture.md#the-vault-ui).

**Is Argo CD reading the repository?**

```bash
vagrant ssh kind -c 'kubectl -n argocd get app todo-app'
vagrant ssh kind -c 'kubectl -n argocd get app todo-app -o jsonpath="{.status.sync.revision}"; echo'
```

A commit SHA in `sync.revision` means Argo CD can read Git. `authentication
required` in the `repo-server` logs means it cannot — and if the repository does
not exist at all, GitHub returns exactly that, rather than a 404, because it will
not confirm the existence of a repository you cannot see. See
[lesson: authentication required means five different things](../.claude/lessons/argocd-ownership-and-tracking.md).

## A clean-room test

The strongest verification, and the one to run before handing this to anyone:

```bash
vagrant destroy -f
./scripts/bootstrap.sh
./scripts/verify-infra.sh
./scripts/install-addons.sh
./scripts/vault-init.sh          # new keys — save them
./scripts/vault-unseal.sh
./scripts/vault-configure.sh
./scripts/deploy.sh
./scripts/smoke-test.sh
./scripts/demo-config-rollout.sh
```

Budget about 30 minutes, most of it `apt`. If this sequence is green on a machine
that has never seen the lab, the documentation is true.
