# The address Cilium must not remember

*Met on 2026-08-05, on the first host reboot after the lab was built.*

## What you see

You reboot the host, run `vagrant up` without `--provision`, and everything looks
like it booted correctly. Then:

```
$ kubectl get nodes
NAME                     STATUS   ROLES           AGE   VERSION
todo-lab-control-plane   Ready    control-plane   24h   v1.31.4
todo-lab-worker          Ready    <none>          24h   v1.31.4
todo-lab-worker2         Ready    <none>          24h   v1.31.4
```

Nodes are fine. Pods are not:

```
kube-system   cilium-operator-77d54c9d99-tz9fq   0/1   CrashLoopBackOff   7
kube-system   cilium-bswrn                       0/1   Unknown            0
kube-system   coredns-7c65d6cfc9-csqxs           0/1   Unknown            0
argocd        argocd-server-5c768cdd96-cr68s     0/1   Unknown            0
todo          todo-todo-app-887c9fdcd-4jv9k      0/1   Unknown            0
```

Nearly every pod in the cluster is `Unknown`. The static control-plane pods
(`etcd`, `kube-apiserver`) are `Running`, because they are host-network and do not
need a CNI. And in `cilium-operator`'s log:

```
level=info msg="Establishing connection to apiserver" host="https://172.30.1.3:6443"
level=error msg="Unable to contact k8s api-server" error="Get \"https://172.30.1.3:6443/api/v1/namespaces/kube-system\": dial tcp 172.30.1.3:6443: connect: connection refused"
level=fatal msg="failed to start: ... connect: connection refused"
```

**That combination — nodes `Ready`, pods `Unknown`, CNI CrashLooping on
`connection refused` — is the fingerprint.** It is worth memorising, because it
points at one cause and reading logs component-by-component wastes an hour.

## Why

Docker hands out addresses on the `kind` network in the order containers start.
A reboot does not preserve that order:

```
$ docker inspect todo-lab-control-plane -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}'
172.30.1.4          # yesterday it was 172.30.1.3
$ docker inspect todo-lab-worker  -f '...'
172.30.1.3          # a worker took the old address
```

The control plane moved to `.4`, and a **worker** answered on `.3`. So Cilium's
`connection refused` was literal and correct: it dialled `172.30.1.3:6443` and
found a worker with no API server listening.

Where did `.3` come from? The Helm install baked it in:

```yaml
# ansible/roles/kind/tasks/main.yml, as it originally stood
--set k8sServiceHost={{ kind_apiserver_ip.stdout | trim }}   # docker inspect ... .IPAddress
```

That value lands in `KUBERNETES_SERVICE_HOST` in the Cilium DaemonSet's pod spec
and in the operator's Deployment. It is captured once, at install time, and
nothing updates it afterwards.

**Why Cilium needs the address at all.** The cluster runs
`kubeProxyMode: none`, so the in-cluster `kubernetes` Service does not resolve —
and Cilium is the component that would make it resolve. It cannot bootstrap
through the Service it is responsible for creating, so it has to be told where the
API server is. That requirement is correct; storing an *address* was the mistake.

**Why the nodes were fine.** kind does not make this mistake. Every node's
`/etc/kubernetes/kubelet.conf` reads:

```yaml
server: https://todo-lab-control-plane:6443
```

A **name**, resolved by Docker's embedded DNS on the `kind` network, which returns
whatever address the container currently has. kind also repairs the cluster on
restart — it rewrites the kubeconfigs and regenerates the API server certificate
for the new address. So the kubelets reconnected, the nodes went `Ready`, and only
the third-party addon that had memorised an address was left dialling a worker.

That is why the layers disagreed. Two subsystems, one cluster, different opinions
about whether the control plane is reachable — because they were using different
ways to find it.

## The fix

Give Cilium the name, not the address:

```yaml
--set k8sServiceHost={{ kind_cluster_name }}-control-plane
```

Applied to the running cluster with:

```bash
helm upgrade cilium cilium/cilium --version 1.17.1 --namespace kube-system \
  --reuse-values --set k8sServiceHost=todo-lab-control-plane --wait --timeout 6m
```

All 29 pods returned to `Running` on their own afterwards, including
`argocd-server`, with no further intervention.

Three things had to be true first, and each was checked rather than assumed:

1. **The certificate covers the name.** kind adds it:
   ```
   X509v3 Subject Alternative Name:
       DNS:kubernetes, ..., DNS:todo-lab-control-plane,
       IP Address:10.96.0.1, IP Address:172.30.1.4, IP Address:192.168.56.11
   ```
2. **The name resolves to IPv4 from inside a node, and the port answers.**
   ```bash
   docker exec todo-lab-worker getent ahostsv4 todo-lab-control-plane   # 172.30.1.4
   docker exec todo-lab-worker sh -c 'echo > /dev/tcp/todo-lab-control-plane/6443'   # ok
   ```
   Worth checking `ahostsv4` specifically: plain `getent hosts` returned the IPv6
   address first (`fc00:f853:ccd:e793::4`), and this cluster is IPv4 single-stack.
3. **No chicken-and-egg through CoreDNS.** The Cilium pods run
   `hostNetwork: true` with `dnsPolicy: ClusterFirst`, and Kubernetes downgrades
   `ClusterFirst` to `Default` for host-network pods. So they read the node's
   `/etc/resolv.conf` — Docker's embedded DNS at `127.0.0.11` — and never depend on
   CoreDNS, which would otherwise be unreachable at exactly the moment Cilium needs
   to resolve the name. If that `dnsPolicy` were ever set to
   `ClusterFirstWithHostNet`, this fix would deadlock instead.

## The dead end worth recording

The obvious "stable address" is the kind VM's own host-only IP, `192.168.56.11` —
kind publishes the API server there, the certificate has a SAN for it, and it is
pinned in the Vagrantfile. It does not work:

```bash
docker exec todo-lab-worker sh -c 'echo > /dev/tcp/192.168.56.11/6443'   # fails
```

Reaching it from inside a node container means hairpinning out through the Docker
bridge to the VM's own interface and back in through the published port. Testing
this took one command and saved committing a fix that would have failed on the
next reboot in a more confusing way. **Test the reachability of a "stable" address
from the place that will actually dial it**, not from your shell.

## How to not meet it again

- **Prefer names over addresses for anything captured at install time**, and
  when you must capture an address, make the capture part of every boot rather
  than of the first one.
- **Suspect address drift whenever a component that worked for days fails on
  `connection refused` after a restart** — nothing logs "your peer moved".
- **Read a layer split as a clue, not as noise.** `Ready` nodes with `Unknown`
  pods is not two problems; it is one problem, seen from two subsystems that
  locate the control plane differently.
- Both call sites are fixed —
  `ansible/roles/kind/tasks/main.yml` and `scripts/create-cluster.sh` — and both
  carry a comment explaining why the name is used, because the "obvious"
  simplification is to go back to `docker inspect`.
