# Documentation

Four documents, in the order you need them.

| Read this | When |
|---|---|
| **[prerequisites.md](prerequisites.md)** | Before you touch anything. What must exist on your machine, and what you must *not* install because Ansible installs it for you. |
| **[architecture.md](architecture.md)** | To understand what you are about to build. Every stack, and six diagrams covering topology, provisioning, the request path, the secret path, GitOps, and what a reboot does. |
| **[../INSTALL.md](../INSTALL.md)** | To actually build it. The 11-step runbook, with the three manual Vault steps called out. This is the authoritative bring-up procedure — the documents here point at it rather than repeat it. |
| **[verification.md](verification.md)** | To prove it works. Every check available, what it asserts, and what a healthy answer looks like. |

Two more, deeper:

- **[../README.md](../README.md)** — the design rationale. Why the database is off-cluster, why Gateway API rather than Ingress, why Vault is unsealed by hand, what would change for real production.
- **[../.claude/lessons/](../.claude/lessons/)** — what this lab taught us the hard way. Failures that cost real debugging time, each written up with the symptom you would actually see, the cause, and the fix.

## The shortest path that still works

You need a working lab, not a tour. On a machine with Vagrant and VirtualBox:

```bash
git clone https://github.com/miraccan00/infra-management
cd infra-management

./scripts/bootstrap.sh              # 4 VMs + Ansible                    ~20 min
./scripts/verify-infra.sh           # assert the infrastructure is real
./scripts/install-addons.sh         # external-secrets, argocd, reloader

./scripts/vault-init.sh             # MANUAL — save the 5 unseal keys NOW
./scripts/vault-unseal.sh           # MANUAL — any 3 of the 5
./scripts/vault-configure.sh        # secrets + Kubernetes auth

./scripts/deploy.sh                 # install the Helm release
./scripts/smoke-test.sh             # end-to-end checks
```

Then add `192.168.56.11  todo.local` to your hosts file and open <http://todo.local/>.

If you have GNU `make`, every line above has a shorter target — `make vms`,
`make verify`, `make addons`, and so on; `make` with no argument lists them all.
`make` is not required, and it is missing from a default Windows install, which
is why the script paths are written out above.

There is deliberately no single command for the whole sequence. The three
`vault-*` steps put a human between the automation and the creation of a
credential, and step 4 hands you five unseal keys that are shown exactly once.
