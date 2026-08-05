# Lessons

Failures from building this lab that cost real debugging time, written up so the
next person recognises the symptom instead of re-deriving the cause.

Each note follows the same shape: **what you see**, **why**, **the fix**, and
**how to not meet it again**. They are written around the symptom rather than the
component, because the symptom is what you have when you arrive.

| Lesson | The symptom that leads you here |
|---|---|
| [The address Cilium must not remember](cilium-apiserver-address.md) | Nodes are `Ready`, every pod is `Unknown`, `cilium-operator` CrashLoops on `connection refused`. After a host reboot. |
| [Two owners for one release](argocd-ownership-and-tracking.md) | Argo CD says `OutOfSync` but `Healthy`; or `authentication required`; or `SharedResourceWarning` naming an application that does not exist. |
| [Vault comes back sealed, and the app keeps working](vault-sealed-after-reboot.md) | `ClusterSecretStore` is `InvalidProviderConfig` and the application is serving fine. Both at once. |
| [A cluster with no CNI and no kube-proxy](kind-without-cni-or-kubeproxy.md) | `kind create cluster` times out, or the Gateway sits at `Waiting for controller` forever with nothing wrong in its status. |
| [Running this lab from Windows](windows-host-gotchas.md) | `make: command not found`, `VBoxManage` not on PATH, a failing script that exits 0, `--cacert` being ignored. |

## The one that generalises

If you read only one: **[the address Cilium must not
remember](cilium-apiserver-address.md)**. Not because Cilium is special, but
because the shape of the bug is everywhere. A component learns a peer's address at
install time, the address is stable for weeks, and then something restarts in a
different order. Nothing logs "the address changed" — you get `connection refused`
from a component that has no idea it is now talking to the wrong machine.

The tell that saves the most time is a **split between layers**: the nodes were
`Ready` and the pods were `Unknown`. Two subsystems, same cluster, disagreeing
about whether the control plane is reachable. Whenever two layers disagree like
that, ask what each of them is using to find the thing they cannot reach. Here,
kubelet used a name and Cilium used an address — and that was the entire bug.
