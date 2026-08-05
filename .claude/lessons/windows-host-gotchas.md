# Running this lab from Windows

The lab itself is Linux all the way down — four Ubuntu VMs. Everything below is
about the *host* half: the shell you drive it from. None of it is a defect in the
repository, and all of it costs time if you meet it cold.

Use **Git Bash** for the scripts. They are POSIX shell and assume a POSIX shell.

## `make` does not exist

Every documented shortcut is a `make` target, and GNU `make` is absent from a
default Windows install. Do not install it just for this — every target wraps a
script, and the script is the real interface:

| Instead of | Run |
|---|---|
| `make vms` | `SKIP_DEPLOY=1 ./scripts/bootstrap.sh` |
| `make up` | `./scripts/bootstrap.sh` |
| `make verify` | `./scripts/verify-infra.sh` |
| `make addons` | `./scripts/install-addons.sh` |
| `make vault-init` / `-unseal` / `-configure` | `./scripts/vault-init.sh` etc. |
| `make deploy` | `./scripts/deploy.sh` |
| `make smoke` | `./scripts/smoke-test.sh` |
| `make demo-rollout` | `./scripts/demo-config-rollout.sh` |
| `make down` | `vagrant destroy -f` |

`Makefile` is the reference for any target not listed — each one is a couple of
lines and the underlying command is visible.

## `VBoxManage` is not on PATH

The VirtualBox installer does not add itself. Add `C:\Program Files\Oracle\VirtualBox`
to your user `PATH` and reopen the shell. **This recurs after VirtualBox upgrades**,
so if a `vagrant` command suddenly cannot find the provider on a lab that worked
yesterday, check `PATH` before anything else.

## The hosts file needs elevation, and Git Bash lies about it

`[ -w /c/Windows/System32/drivers/etc/hosts ]` returns **true** in Git Bash and the
write then fails:

```
Add-Content : Access to the path '...\drivers\etc\hosts' is denied.
```

Git Bash reports POSIX permission bits; UAC is not one. **Test writability by
writing, not by asking.** From a normal PowerShell, this raises the UAC prompt:

```powershell
Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile','-Command','Add-Content -Path "$env:WINDIR\System32\drivers\etc\hosts" -Value "192.168.56.11 todo.local"'
```

Then `ipconfig /flushdns`.

You can skip the hosts entry entirely — the Gateway routes on the `Host` header:

```bash
curl -H 'Host: todo.local' http://192.168.56.11/healthz
```

`.local` also goes through mDNS on Windows. A hosts entry normally wins, but if the
name will not resolve while the `Host`-header curl works, that is the reason.

## `curl --cacert` is silently ignored

```bash
$ curl --cacert .generated/vault-ca.crt https://192.168.56.13:8200/v1/sys/health
# fails, exit 60 — and the CA is correct
$ curl -sk https://192.168.56.13:8200/v1/sys/health
# 200
```

The CA file is byte-identical to the one on the Vault host (`sha256sum` matches on
both sides), and Vault's certificate genuinely carries `IP:192.168.56.13`. The
problem is that Windows curl is built against **schannel**, the native TLS stack,
which does not honour `--cacert` for a CA outside the Windows certificate store. The
verbose log admits it and carries on:

```
* schannel: added 1 certificate(s) from CA file '.generated/vault-ca.crt'
```

Three ways out: use `-k`, import the CA into the Windows store, or run curl inside a
VM where it is built against OpenSSL. **Verify TLS from a VM before concluding the
lab's certificates are wrong** — they were not, twice.

## `tee` swallows the exit code

Long provisioning runs are worth logging, and the obvious form is broken:

```bash
vagrant provision | tee run.log      # exit code is tee's — always 0
```

A failed playbook looks like a clean run. Always:

```bash
set -o pipefail
vagrant up 2>&1 | tee run.log
```

This is generic shell knowledge, and it bites hardest exactly here, where the
command takes twenty minutes and nobody wants to rerun it to find out whether it
worked.

## `archive.ubuntu.com` may be very slow

On some networks the TCP handshake alone takes ~5 seconds while general internet is
instant — GitHub and DNS respond normally. `apt` steps then take minutes and the run
looks hung. **This is not a repository defect**; the `common` role's apt task carries
a retry for exactly this reason. A slow first build is not a failed one. Check
progress with `vagrant ssh <host>` rather than killing it.

## How to not meet these again

- **Prove a permission by attempting the operation.** Git Bash's view of a Windows
  ACL is a guess.
- **When TLS fails on the host but the certificate looks right, suspect the TLS
  backend** before the certificate. schannel, LibreSSL and OpenSSL disagree about
  flags that look universal.
- **`pipefail` before any `| tee` on a command whose failure matters.**
- Reach for the script rather than the convenience wrapper; the wrapper is the thing
  most likely to be missing.
