# Prerequisites

## What you install

Two things. That is the whole list for the standard path.

| Tool | Version | Why |
|---|---|---|
| **VirtualBox** | 7.0+ | The hypervisor. The lab uses `192.168.56.0/24`, inside VirtualBox's default host-only allowance, so no `/etc/vbox/networks.conf` edit is needed. |
| **Vagrant** | 2.3+ | Creates and boots the four machines, and is the only way the scripts talk to them (`vagrant ssh`). |

Plus a POSIX shell to run the scripts — on Windows, the Git Bash that ships with
Git for Windows. On macOS and Linux you already have one.

## What you deliberately do NOT install

`kubectl`, `helm`, `ansible`, `docker`, `kind`, and `vault` are **not** host
requirements. Ansible installs them inside the VMs, at pinned versions, and the
scripts reach them over SSH. Installing them on your host does nothing and
invites version skew between what you run and what the lab runs.

The `control` VM is where `kubectl` and `helm` live. When you need them:

```bash
vagrant ssh control
kubectl get pods -A
```

Two exceptions, both optional side paths:

| Path | Extra host tools | What it is |
|---|---|---|
| Cluster-only, no Vagrant | `docker`, `kind`, `kubectl`, `helm` | `scripts/create-cluster.sh` builds the kind cluster directly on your machine with in-cluster PostgreSQL and Redis. For CI runners and anyone without 16 GB to spare. Needs 6 GB+ of Docker memory. |
| `make` shortcuts | GNU `make` | Every `make` target wraps a script. Convenience only — **`make` is absent from a default Windows install**, and every target's underlying script is documented in [docs/README.md](README.md) and the [runbook](../INSTALL.md). |

## Host sizing

The four machines request **12.5 GB of RAM and 8 vCPUs** between them:

| VM | IP | vCPU | RAM | Role |
|---|---|---|---|---|
| `control` | 192.168.56.10 | 1 | 1.5 GB | Ansible control node; `kubectl` and `helm` live here |
| `kind` | 192.168.56.11 | 4 | 8 GB | Docker + the three-node kind cluster, Argo CD, Cilium, Envoy |
| `db` | 192.168.56.12 | 2 | 2 GB | PostgreSQL 16 and Redis 7 |
| `vault` | 192.168.56.13 | 1 | 1 GB | HashiCorp Vault, Raft storage, TLS |

So budget **~16 GB of physical RAM** and **~25 GB of free disk**. On a 16 GB
machine, close everything else first — if the host starts swapping, the kind VM
is the one that suffers, and it presents as nodes flapping between Ready and
NotReady rather than as an obvious memory problem.

The kind VM gets 8 GB rather than 6 because Cilium replaced kindnet: roughly
250 MB per agent across three nodes, plus the operator and the Envoy proxy that
serves Gateway API. Argo CD is the other large tenant.

Base image: `bento/ubuntu-22.04`. Vagrant downloads it on first `up`.

## Verify before you start

```bash
vagrant --version          # 2.3+
VBoxManage --version       # 7.0+
git --version
```

If `VBoxManage` is not found on Windows, the installer did not add VirtualBox to
`PATH`. Add `C:\Program Files\Oracle\VirtualBox` to your user `PATH` and reopen
the shell — this recurs after VirtualBox upgrades.

## Network

The lab occupies `192.168.56.0/24`. Nothing else on your machine may claim it —
another VirtualBox host-only network, a VPN route, or a Docker bridge will
collide and the failure is indirect: VMs boot, then Ansible cannot reach them, or
the cluster comes up and the database is unreachable from pods.

Docker's default address pool inside the kind VM is pinned to `172.30.0.0/16`
for the same reason, so a Docker bridge can never overlap the lab subnet and
blackhole PostgreSQL.

Outbound internet access is required during provisioning — `apt`, Docker Hub,
`helm.cilium.io`, GitHub, and `ghcr.io`. Expect the `apt` steps to be the slowest
part of the run by a wide margin; on some networks `archive.ubuntu.com` is slow
enough that the `common` role's apt task is wrapped in a retry for that reason
alone. A slow first build is not a broken one.

## Ports you will use from the host

| URL | What |
|---|---|
| <http://todo.local/> | The application, through Cilium's Gateway. Needs `192.168.56.11  todo.local` in your hosts file. |
| <https://192.168.56.13:8200/ui/> | Vault UI. Self-signed lab CA, so expect a browser warning — see [architecture.md](architecture.md#the-vault-ui). |
| <https://localhost:8080> | Argo CD UI, only while `kubectl -n argocd port-forward svc/argocd-server 8080:443` is running. |

Editing the hosts file needs administrator rights:

- **Windows** — `C:\Windows\System32\drivers\etc\hosts`, in an elevated editor.
  From a normal PowerShell, this raises the UAC prompt for you:
  ```powershell
  Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile','-Command','Add-Content -Path "$env:WINDIR\System32\drivers\etc\hosts" -Value "192.168.56.11 todo.local"'
  ```
  Then `ipconfig /flushdns`.
- **macOS / Linux** — `sudo sh -c 'echo "192.168.56.11 todo.local" >> /etc/hosts'`

Without the hosts entry you can still reach the app, because the Gateway routes
on the `Host` header rather than the address:

```bash
curl -H 'Host: todo.local' http://192.168.56.11/healthz
```
