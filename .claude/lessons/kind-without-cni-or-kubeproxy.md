# A cluster with no CNI and no kube-proxy

This lab's kind cluster removes two things every default cluster has:

```yaml
disableDefaultCNI: true      # kindnet out, Cilium in
kubeProxyMode: "none"        # kube-proxy out, Cilium's eBPF in
```

Both are required — Cilium's Gateway API support needs
`kubeProxyReplacement=true` — and both change the bring-up in ways that look like
breakage the first time.

## Trap 1 — `kind create cluster --wait` can never succeed

With no CNI installed, every node stays `NotReady` and CoreDNS stays `Pending`.
There is nothing wrong; the cluster is simply incomplete until Cilium is applied.
`--wait` will sit there until it times out and then report a broken cluster, so:

**Create without `--wait`, install Cilium, and only then wait for Ready.**

```bash
kind create cluster --config kind/kind-cluster.yaml      # no --wait
helm upgrade --install cilium cilium/cilium ...
kubectl wait --for=condition=Ready nodes --all --timeout=300s
kubectl -n kube-system wait --for=condition=Ready pod -l k8s-app=kube-dns --timeout=300s
```

Getting the order wrong looks exactly like a broken cluster, which is why
`ansible/roles/kind/tasks/main.yml` spells it out in a comment. If you ever see
"nodes stay NotReady after the VMs come up", check whether Cilium got installed at
all before assuming the cluster is bad.

## Trap 2 — Cilium cannot bootstrap through the Service it creates

With no kube-proxy, the in-cluster `kubernetes` Service does not resolve, and
Cilium is the component that would make it resolve. So it must be told where the
API server is, directly, via `k8sServiceHost` / `k8sServicePort`.

**Tell it the control-plane container's name, never its address.** That distinction
has its own note, because getting it wrong survives for days and then takes the
whole cluster down after a reboot:
[the address Cilium must not remember](cilium-apiserver-address.md).

## Trap 3 — a missing experimental CRD, reported nowhere useful

Symptom:

```
$ kubectl get gateway -A
NAME           CLASS    ADDRESS   PROGRAMMED   AGE
todo-gateway   cilium             Unknown      5m
```

`Programmed: Unknown`, message "Waiting for controller", forever. The Gateway's own
status says nothing else. The Service, the HTTPRoute and the chart are all fine.

The cause is only visible in the `cilium-operator` log:

```
no kind is registered for the type v1alpha2.TLSRouteList
```

**`TLSRoute` is not in the Gateway API standard channel, and Cilium's Gateway
controller watches it unconditionally.** Without the CRD, every reconcile fails
before it reaches your Gateway — so the controller never programs anything, and
never says why in the place you are looking.

Fix: install the standard channel *plus* the experimental TLSRoute CRD.

```bash
kubectl apply -f "https://raw.githubusercontent.com/kubernetes-sigs/gateway-api/${GATEWAY_API_VERSION}/config/crd/experimental/gateway.networking.k8s.io_tlsroutes.yaml"
```

**The generalisable habit:** when a controller-managed resource sits in a
"waiting for controller" state with a clean status, stop reading the resource and
read the controller's log. A status field can only report failures the controller
got far enough to attribute.

## Trap 4 — certificate SANs are decided once, at creation

`apiServerAddress: "0.0.0.0"` makes the API server bind every interface, and kind
derives the certificate SANs from that value. What you get is a certificate valid
for `10.96.0.1`, the control-plane container's Docker address, and the literal
`0.0.0.0` — none of which is what the `control` VM dials. The failure is a
connection that succeeds and *then* fails verification:

```
certificate is valid for 10.96.0.1, 172.30.1.4, 0.0.0.0, not 192.168.56.11
```

Fix is an explicit `certSANs` entry in `kubeadmConfigPatches`:

```yaml
kind: ClusterConfiguration
apiServer:
  certSANs:
    - "192.168.56.11"
    - "127.0.0.1"
    - "localhost"
```

**SANs are baked in at cluster creation.** Editing this on an existing cluster does
nothing — it has to be deleted and recreated. The address is spelled out literally
rather than templated because `kind-cluster.yaml` is copied verbatim to the VM, and
it must agree with `NETWORK_PREFIX` in the `Vagrantfile` and with
`ansible/inventory/hosts.ini`. Three files, one address, and no mechanism enforcing
that they match — so change all three or none.

## Trap 5 — the label and the port mapping must name the same node

Cilium's Gateway runs Envoy in **host network** mode, binding `:80` and `:443` in a
node's namespace rather than behind a LoadBalancer. That is what removes the need
for MetalLB entirely. It also means two settings have to agree:

```yaml
# gatewayAPI.hostNetwork.nodes.matchLabels
ingress-ready: "true"          # which node opens the listener

# kind extraPortMappings, on the SAME node
- containerPort: 80
  hostPort: 80
```

If the label selects one node and the port mappings live on another, nothing reaches
the cluster from outside and every in-cluster check still passes.

## How to not meet these again

- **Removing a default component moves its work somewhere else, and the new owner
  has bootstrap needs the old one did not.** kindnet needed no address; Cilium does.
  kube-proxy needed no CRDs; Cilium's Gateway needs an experimental one.
- **A clean status on a waiting resource means "the controller never got to me".**
  Read the controller.
- **Anything baked in at creation time deserves a comment saying so.** SANs here;
  `k8sServiceHost` was the same class of mistake, and cost more.
