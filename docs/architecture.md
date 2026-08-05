# Architecture

Six diagrams. Read them in order and you will know what the lab is, how it comes
into existence, how a request reaches a pod, how a secret reaches a container,
how a commit reaches the cluster, and what a reboot breaks.

For *why* any of it is shaped this way — why the database is off-cluster, why
Gateway API rather than Ingress, why a human holds the unseal keys — see the
[root README](../README.md).

## The stacks

| Layer | Choice | Version | Where it runs |
|---|---|---|---|
| Hypervisor | VirtualBox | 7.0+ | your machine |
| VM lifecycle | Vagrant | 2.3+ | your machine |
| Base image | `bento/ubuntu-22.04` | 22.04 | all four VMs |
| Configuration management | Ansible | distro | `control`, pushing to the other three |
| Container runtime | Docker | distro | `kind` VM |
| Kubernetes | kind | v0.25.0 | `kind` VM, 3 node containers |
| Kubernetes | kubeadm/kubelet | v1.31.4 | the node containers |
| CNI + kube-proxy replacement | Cilium (eBPF) | 1.17.1 | every node |
| Ingress | Gateway API + Cilium's controller, Envoy in host netns | API v1.2.1 | `control-plane` node |
| Database | PostgreSQL, `scram-sha-256`, ufw scoped to the lab `/24` | 16 | `db` VM |
| Cache | Redis, password auth | 7 | `db` VM |
| Secret store | HashiCorp Vault, Raft storage, TLS, `ui = true` | 1.18.3 | `vault` VM |
| Secret delivery | External Secrets Operator | 0.12.1 | cluster |
| GitOps | Argo CD | v2.13.2 | cluster |
| Config-change rollouts | Stakater Reloader | v1.2.0 | cluster |
| Packaging | Helm | v3.16.3 | `control` VM |
| Application image | `ghcr.io/miraccan00/helloworldapp` | tag bumped by CI | pulled by the nodes |

## 1. Topology

```mermaid
flowchart TB
    host["Your machine<br/>192.168.56.1"]

    subgraph lab["VirtualBox host-only network — 192.168.56.0/24"]
        control["<b>control</b> · .10<br/>1 vCPU / 1.5 GB<br/>Ansible · kubectl · helm"]

        subgraph kindvm["<b>kind</b> · .11 — 4 vCPU / 8 GB"]
            docker["Docker · pool pinned to 172.30.0.0/16"]
            cp["node: control-plane<br/>label ingress-ready=true<br/>hostPorts 80, 443"]
            w1["node: worker · zone-a"]
            w2["node: worker2 · zone-b"]
            addons["argocd · external-secrets · reloader"]
        end

        db["<b>db</b> · .12<br/>2 vCPU / 2 GB<br/>PostgreSQL 16 · Redis 7<br/>ufw: lab /24 only"]
        vault["<b>vault</b> · .13<br/>1 vCPU / 1 GB<br/>Vault 1.18.3 · Raft · TLS<br/>SEALED until a human unseals"]
    end

    git["Git — this repository<br/>contains NO credentials"]

    host -->|"http://todo.local"| cp
    host -->|"https://:8200/ui"| vault
    control -->|"Ansible over SSH"| kindvm
    control -->|"Ansible over SSH"| db
    control -->|"Ansible over SSH"| vault
    docker --- cp
    docker --- w1
    docker --- w2
    w1 -->|"5432 / 6379"| db
    addons -->|"reads secrets, TLS"| vault
    git -->|"Argo CD pulls desired state"| addons
```

The database and Vault are outside the cluster on purpose. Most teams consume
managed PostgreSQL rather than a StatefulSet they own, so building the chart
against a database it does not control is the more realistic exercise. And a
Vault living in the cluster it protects is circular: recovering the cluster needs
the secrets, and reaching the secrets needs the cluster.

## 2. How it comes into existence

Order matters more than usual here, because two steps invert the intuitive
sequence. Cilium must be installed *before* the nodes can go Ready, and Vault
must be initialized by a human *before* any secret can flow.

```mermaid
flowchart TB
    A["<b>scripts/bootstrap.sh</b><br/>vagrant up"] --> B["4 VMs boot<br/>bento/ubuntu-22.04"]
    B --> C["Ansible runs on control<br/>ansible/site.yml"]

    C --> D["role: common<br/>apt, users, ufw<br/>apt task has retries — mirrors are slow"]
    D --> E["role: docker → kind VM"]
    D --> F["role: postgresql → db VM<br/>scram-sha-256, todoapp DB"]
    D --> G["role: redis → db VM"]
    D --> H["role: vault → vault VM<br/>TLS certs, Raft, systemd<br/>starts UNINITIALIZED"]
    D --> I["role: kubetools → control<br/>kubectl, helm"]

    E --> J["role: kind<br/>kind create cluster, NO --wait"]
    J --> K["Gateway API CRDs<br/>standard channel + experimental TLSRoute"]
    K --> L["helm install cilium<br/>k8sServiceHost=todo-lab-control-plane"]
    L --> M["NOW wait for nodes Ready<br/>and CoreDNS"]

    M --> N["<b>scripts/install-addons.sh</b><br/>external-secrets, argocd, reloader"]

    N --> O["<b>scripts/vault-init.sh</b> — MANUAL<br/>5 unseal keys + root token<br/>shown exactly once"]
    O --> P["<b>scripts/vault-unseal.sh</b> — MANUAL<br/>any 3 of the 5"]
    P --> Q["<b>scripts/vault-configure.sh</b><br/>write secrets, policy, Kubernetes auth"]

    Q --> R["<b>scripts/deploy.sh</b> or Argo CD<br/>Helm release todo in namespace todo"]
    R --> S["<b>scripts/smoke-test.sh</b>"]

    style O fill:#8b3a1a,color:#fff
    style P fill:#8b3a1a,color:#fff
```

**Why the cluster is created without `--wait`.** `disableDefaultCNI: true` means
no CNI exists at creation time, so every node stays NotReady and CoreDNS stays
Pending until Cilium is applied. `kind create cluster --wait` would sit there
until it timed out and then report a broken cluster. The role creates the cluster,
installs Cilium, and only then waits. Getting this order wrong looks exactly like
a broken cluster, which is why it is spelled out in
`ansible/roles/kind/tasks/main.yml`.

**Why `kubeProxyMode: none` complicates it further.** With no kube-proxy, the
in-cluster `kubernetes` Service does not resolve — and Cilium is the component
that would make it resolve. So Cilium has to be told how to reach the API server
directly, by name: `todo-lab-control-plane`. See
[lesson: the address Cilium must not remember](../.claude/lessons/cilium-apiserver-address.md).

## 3. The request path

No LoadBalancer anywhere. Envoy binds `:80` and `:443` directly in the
control-plane node's network namespace, and kind's `extraPortMappings` publish
those to the VM.

```mermaid
sequenceDiagram
    autonumber
    participant B as Browser
    participant H as hosts file
    participant VM as kind VM · 192.168.56.11
    participant E as Cilium Envoy<br/>control-plane node netns
    participant R as HTTPRoute<br/>hostname todo.local
    participant S as Service todo-todo-app
    participant P as Pod · worker zone-a/b
    participant D as PostgreSQL · 192.168.56.12

    B->>H: resolve todo.local
    H-->>B: 192.168.56.11
    B->>VM: GET / · Host: todo.local
    VM->>E: kind extraPortMapping<br/>hostPort 80 → container 80
    E->>R: match on Host header
    R->>S: backendRef
    S->>P: eBPF load balancing, no kube-proxy
    P->>D: SNAT to 192.168.56.11:5432
    D-->>P: rows
    P-->>B: 200
```

Two consequences worth internalising:

- **Routing is by `Host` header, not by address.** `curl -H 'Host: todo.local'
  http://192.168.56.11/healthz` works with no hosts-file entry at all. A request
  arriving with any other `Host` gets a 404 from Envoy — that 404 means "no route
  matched", not "the app is down".
- **Pod egress is SNATed to the VM's address**, which is why `pg_hba.conf` is
  scoped to the lab subnet rather than to a pod CIDR, and why Docker's address
  pool is pinned away from `192.168.56.0/24`.

The chart reaches the off-cluster database through a Service with no selector
plus a hand-written EndpointSlice, so the application connects to a normal
in-cluster Service name either way. Flipping `postgresql.mode` to `in-cluster`
swaps in a StatefulSet under the *same* Service name, and the application cannot
tell the difference.

## 4. The secret path

Nothing in Git is a credential. The chain starts with a human and ends in a
container's environment.

```mermaid
sequenceDiagram
    autonumber
    participant Op as You
    participant V as Vault · .13
    participant ESO as External Secrets Operator
    participant API as Kubernetes API
    participant K as Secret todo/todo-todo-app
    participant Pod as Application pod
    participant RL as Reloader

    Op->>V: vault-init.sh → 5 key shares, threshold 3
    Note over Op,V: shown once, never written to disk
    Op->>V: vault-unseal.sh → any 3 shares
    Op->>V: vault-configure.sh
    V-->>V: kv put secret/todo-app/production<br/>DJANGO_SECRET_KEY, POSTGRES_PASSWORD, REDIS_PASSWORD
    V-->>V: policy todo-app — read on that one path, nothing else
    V-->>V: auth/kubernetes + role todo-app<br/>bound to SA external-secrets/external-secrets

    ESO->>V: login with its ServiceAccount token
    V->>API: TokenReview — is this SA real?
    API-->>V: yes
    V-->>ESO: short-lived Vault token
    ESO->>V: read secret/data/todo-app/production
    V-->>ESO: values
    ESO->>K: create/update Secret
    K->>Pod: env
    RL->>Pod: ConfigMap or Secret changed → roll the Deployment
```

Design points that matter:

- **The policy grants `read` on exactly one path**, plus its metadata. No write,
  no delete, no listing other applications' paths.
- **Vault validates the ServiceAccount with the cluster's own TokenReview API**,
  so trust flows from Kubernetes rather than from a shared string.
- **There is no auto-unseal stanza, on purpose.** `seal "awskms"` or `transit`
  would let Vault unseal itself on boot — correct with a managed KMS, wrong here,
  because it would put the unseal material on the same host as the ciphertext. The
  cost is a manual step after every reboot, and that cost is the point.
- **Reloader closes the config-change gap.** A ConfigMap edit alone does not
  restart pods; Reloader watches and rolls the Deployment, so a config-only change
  actually reaches the running process.

### The Vault UI

Reachable from the host at **<https://192.168.56.13:8200/ui/>**, and verified to
answer `200`. Two things to expect:

- **Your browser will warn.** The certificate is signed by the lab's own CA
  (`CN=todo-lab Vault CA`), which nothing trusts by default. The certificate does
  legitimately carry `IP:192.168.56.13` and `DNS:vault.lab` in its SANs, so once
  you trust the CA — `.generated/vault-ca.crt`, fetched during provisioning — the
  name checks out. Clicking through the warning is fine for a lab.
- **HTTP does not work, by design.** `http://192.168.56.13:8200` returns 400
  with "Client sent an HTTP request to an HTTPS server". `tls_disable = false`.

On Windows, `curl --cacert .generated/vault-ca.crt` still fails even though the
CA is correct: Windows curl uses the schannel TLS backend, which ignores
`--cacert` unless the certificate is in the Windows certificate store. Use `-k`,
or import the CA, or run curl from inside a VM where curl is built against
OpenSSL. This is a host tooling artifact, not a lab misconfiguration.

## 5. From commit to cluster

Two repositories. The application is built in one and *promoted* into the other.

```mermaid
flowchart LR
    subgraph app["HelloWorldApp — the application"]
        src["source"] --> ci["GitHub Actions<br/>build · test · push"]
    end

    ghcr["ghcr.io/miraccan00/helloworldapp<br/>tag sha-&lt;short&gt;"]

    subgraph infra["infra-management — this repository"]
        promote["promote job<br/>bumps image.tag"] --> vals["charts/todo-app/values*.yaml"]
        vals --> main["commit on main"]
        val2["Validate workflow<br/>chart renders · no credentials leak ·<br/>rollout-on-config-change · tag exists in registry"]
        main --- val2
    end

    ci --> ghcr
    ci --> promote
    main --> argo["Argo CD<br/>path charts/todo-app<br/>values-prod.yaml"]
    argo --> cluster["namespace todo"]
    ghcr -.->|"nodes pull the image"| cluster
```

The registry holds the image; Git holds the desired state; neither holds a
credential. The `Validate` workflow asserts that last part explicitly — one of
its steps exists purely to fail if a credential ever reaches production values.

> **Current state, stated plainly.** The diagram above is the intended pipeline.
> Two halves of it are not yet closed, and neither is visible from the running
> lab:
>
> - **Delivery.** Argo CD reads this repository and reports `Healthy`, but the
>   running release was installed by Helm directly (`scripts/deploy.sh`), so the
>   live objects carry `meta.helm.sh/release-name: todo` and Argo CD shows them
>   `OutOfSync` — it has not adopted them. Both paths are wired and either works;
>   they are not meant to run at once. Written up in
>   [lesson: two owners for one release](../.claude/lessons/argocd-ownership-and-tracking.md).
> - **The image.** The release runs `ghcr.io/miraccan00/helloworldapp:local` — an
>   image built by hand and loaded into kind. The CI-published `:latest` exists in
>   the registry and is publicly pullable, but it is an older build. So the
>   promote job's path from a commit to a running tag has not yet been exercised
>   end to end.
>
> Both are honest gaps rather than defects, and both are one deliberate decision
> away from closed. They are recorded here so nobody infers from a green lab that
> the pipeline has run.

## 6. What a reboot does

The single most surprising part of operating this lab. A host reboot is not
neutral: two things do not come back on their own, and one of them looks like a
catastrophe.

```mermaid
flowchart TB
    A["Host reboot"] --> B["vagrant up<br/>no --provision"]
    B --> C["VMs boot · Ansible does not re-run"]

    C --> D["Docker restarts the three kind containers<br/><b>addresses may be reassigned</b>"]
    D --> E["kind fixes itself:<br/>rewrites kubeconfigs, regenerates the<br/>apiserver cert for the new address"]
    E --> F["kubelet connects by NAME<br/>todo-lab-control-plane:6443"]
    F --> G["nodes Ready"]
    G --> H["Cilium connects by NAME too<br/>→ CNI healthy"]

    C --> I["Vault starts SEALED<br/>every time, by design"]
    I --> J["./scripts/vault-unseal.sh<br/>any 3 of 5 shares"]
    J --> K["ClusterSecretStore → Valid"]
    K --> L["ExternalSecret resyncs<br/>~16 min, or force it"]

    H --> M["Application serving"]
    L --> M

    style I fill:#8b3a1a,color:#fff
    style J fill:#8b3a1a,color:#fff
```

The failure this diagram is designed to prevent: if anything holds the
control-plane container's **address** instead of its **name**, the reboot moves
that address to a worker, the holder gets `connection refused`, and — when the
holder is Cilium — no CNI comes up and every pod in the cluster goes to `Unknown`
while the nodes themselves sit there reporting `Ready`. That split is the
fingerprint. Full write-up:
[lesson: the address Cilium must not remember](../.claude/lessons/cilium-apiserver-address.md).

To force the secret resync instead of waiting out the refresh interval:

```bash
vagrant ssh kind -c 'kubectl -n todo annotate externalsecret todo-todo-app force-sync=1 --overwrite'
```

Next: **[verification.md](verification.md)** — how to prove all of this actually
works.
