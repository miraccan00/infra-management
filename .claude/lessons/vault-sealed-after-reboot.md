# Vault comes back sealed, and the app keeps working

## What you see

After a reboot, two facts that seem to contradict each other:

```
$ kubectl get clustersecretstore
NAME            STATUS                  CAPABILITIES   READY
vault-backend   InvalidProviderConfig   ReadWrite      False

$ kubectl get externalsecrets -A
NAMESPACE   NAME            STATUS              READY
todo        todo-todo-app   SecretSyncedError   False
```

The secret pipeline is broken. And yet:

```
$ curl -H 'Host: todo.local' -o /dev/null -w '%{http_code}\n' http://192.168.56.11/healthz
200
```

The application is serving normally, both replicas `1/1 Running`.

## Why

`vault status` explains the first half:

```
Initialized     true
Sealed          true
Total Shares    5     Threshold  3     Unseal Progress  0/3
```

Vault starts **sealed on every boot**, by design. There is no `seal "awskms"` or
`transit` stanza, and the comment in `vault.hcl.j2` is explicit about why: auto-unseal
would put the unseal material on the same host as the ciphertext, so anyone who
reaches the host reaches the secrets. A human unsealing after every reboot is the
cost of that, and the cost is the point.

`InvalidProviderConfig` rather than "sealed" is just how ESO reports it — it cannot
complete provider setup against a sealed Vault, so it invalidates the whole store.
The two statuses together — store `InvalidProviderConfig` **and** ExternalSecret
`SecretSyncedError` — are the signature of a sealed Vault rather than of a
misconfigured one. A genuinely misconfigured store usually fails with something more
specific about auth or the path.

The second half — the app still working — is the part worth internalising. **ESO
writes a normal Kubernetes Secret, and that Secret is durable.** A sealed Vault
stops it being *refreshed*; it does not remove what already landed. Pods keep
reading the Secret written before the reboot and never notice.

That is convenient, and it is a trap: the secret path can be entirely broken while
every user-facing check is green. Only the ESO resources tell you. If you verify
"the app works" and conclude "secrets flow", you will find out at the next rotation.

## The fix

```bash
./scripts/vault-unseal.sh
```

It asks three times, and **the input is invisible** — `read -rs`, so nothing echoes
and the cursor does not move. Paste a share and press Enter; it is being read. Any 3
of the 5 shares work, in any order, because that is what a Shamir threshold means. A
wrong share is rejected immediately with no side effects; rerun the script.

The root token is not needed for unsealing. It was for `vault-configure.sh`, which is
a one-time step.

Afterwards, the store validates within seconds, but the ExternalSecret waits for its
own refresh interval — an hour on this one, so up to ~16 minutes of controller
backoff before it retries. To not wait:

```bash
kubectl -n todo annotate externalsecret todo-todo-app force-sync=$(date +%s) --overwrite
```

Then:

```
vault-backend   Valid   ReadWrite   True
todo-todo-app   SecretSynced        True
```

Restarting the `external-secrets` deployment also works, and is the usual advice, but
it was not needed — the annotation alone triggered the reconcile. Prefer the smaller
intervention: it changes one object instead of restarting a controller that other
namespaces depend on.

## How to not meet it again

- **Unseal is step one after every reboot**, before diagnosing anything else in the
  secret path. Check `vault status` first; it takes five seconds and explains most of
  what follows.
- **Never treat "the app responds" as evidence that secrets flow.** The two are
  decoupled by a durable Kubernetes Secret. Check `clustersecretstore` and
  `externalsecrets` explicitly — they are in
  [docs/verification.md](../../docs/verification.md) for that reason.
- **Read ESO's status pair as one signal.** `InvalidProviderConfig` +
  `SecretSyncedError` together means the store is unreachable, and for this lab that
  means sealed. Chasing the ExternalSecret's own message sends you down the wrong path
  — its `could not get secret data from provider` is a consequence, not a cause.
- The manual unseal is deliberate. If it ever becomes intolerable, the answer is a
  real KMS, not a copy of the key shares next to the server.
