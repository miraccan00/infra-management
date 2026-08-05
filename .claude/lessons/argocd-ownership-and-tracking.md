# Two owners for one release

*Three separate Argo CD confusions, met in sequence on 2026-08-05. They are in one
note because untangling them requires the same habit: check what the words actually
mean before believing them.*

## Confusion 1 — `authentication required` does not mean "wrong password"

The symptom:

```
$ kubectl -n argocd get app todo-app
NAME       SYNC STATUS   HEALTH STATUS
todo-app   Unknown       Healthy

# repo-server log
level=error msg="finished unary call with code Unknown" \
  error="authentication required" grpc.method=GenerateManifest
```

The reasonable reading is "the repository is private and Argo CD has no
credentials". That reading was wrong, and it cost a detour into planning a Vault
path for a GitHub token.

What was actually true:

```bash
$ gh repo view miraccan00/infra-management
GraphQL: Could not resolve to a Repository with the name 'miraccan00/infra-management'
```

**The repository did not exist.** The local directory was not even a git
repository — no `.git` at all, despite having a `.gitignore`, CI workflows and lint
config, all written for a repo that had never been initialised.

GitHub will not confirm the existence of a repository you cannot see, because doing
so leaks whether a private repository exists. So for *nonexistent* and *private but
inaccessible* it returns the same thing: `401` / `authentication required` on the
git protocol, `404` on the web. Those two cases are indistinguishable from the
error alone.

**The check that separates them:** ask an authenticated client that *would* have
access. `gh` was logged in as the repository's own owner with `repo` scope — a
private repo would have resolved. It did not, so it did not exist.

The fix was to create it and push, after which Argo CD read it with no credentials
at all:

```bash
$ kubectl -n argocd get app todo-app -o jsonpath='{.status.sync.revision}'
46af3acad9873c76c42a44229b15d3ef772e689f
```

**The lesson:** an auth error is a claim about *your permissions*, made by a
service that may be hiding a different fact. Before building a credential
pipeline, prove the thing you are authenticating to is there.

## Confusion 2 — `SharedResourceWarning` naming an application that does not exist

After Argo CD could read the repository:

```
SharedResourceWarning: Deployment/todo-todo-app is part of applications argocd/todo-app and todo
SharedResourceWarning: Service/todo-todo-app is part of applications argocd/todo-app and todo
... thirteen of them
```

There is no Application called `todo`:

```bash
$ kubectl -n argocd get app -o name
application.argoproj.io/todo-app
```

The cause is Argo CD's default resource tracking method, `label`, which decides
ownership from `app.kubernetes.io/instance`. Helm sets that label to the **release
name**, and the release is named `todo`:

```json
{"app.kubernetes.io/instance":"todo","app.kubernetes.io/managed-by":"Helm", ...}
```

So Argo CD read `instance=todo`, concluded an Application named `todo` owned the
object, and warned about a conflict with a phantom. Any chart whose release name
differs from its Application name hits this.

The fix is to track by annotation instead, which Argo CD writes and controls
itself rather than inferring from a label Helm also uses:

```bash
kubectl -n argocd patch cm argocd-cm --type merge \
  -p '{"data":{"application.resourceTrackingMethod":"annotation"}}'
kubectl -n argocd rollout restart statefulset/argocd-application-controller
```

All thirteen warnings disappeared. The controller restart is required — the
setting is read at startup.

## Confusion 3 — `OutOfSync` + `Healthy` is a sentence about ownership

With tracking fixed, every resource went `OutOfSync` while the application stayed
`Healthy` and served traffic normally. That is not a contradiction, and it is not
drift in the usual sense.

`Healthy` describes the live objects: the Deployment has its replicas, the pods
pass their probes. `OutOfSync` compares live objects to Git. The live objects were
created by Helm directly:

```json
{"meta.helm.sh/release-name":"todo","meta.helm.sh/release-namespace":"todo"}
```

They carry no Argo CD tracking annotation, so from Argo CD's point of view they are
unmanaged objects that happen to match its manifests. Syncing would adopt them —
apply the chart from Git and stamp the annotations — and then both Helm and Argo CD
would consider themselves the owner of the same release.

**This is a design decision, not a bug to clear.** The repository wires both paths:
`scripts/deploy.sh` runs `helm upgrade --install`, and `argocd/application.yaml`
points Argo CD at the same chart. Each works. Running both means two controllers
reconciling one release, and the loser is whoever ran last.

Deliberately left as-is rather than syncing, because a sync during hand-off would
adopt the release and reshuffle ownership at the worst possible moment. The honest
resolution is to pick one owner:

- **Argo CD owns it** — drop `deploy.sh` from the documented path, let Argo CD
  install the release from scratch, and keep Helm for local development only.
- **Helm owns it** — remove the Application, and accept that the GitOps story is
  illustrative.

## How to not meet these again

- **Read status pairs as sentences, not as flags.** `OutOfSync` + `Healthy` means
  "running fine, not managed by me". `Unknown` + `Healthy` means "cannot see Git,
  and the objects that exist look alright". Neither is "broken", and neither is
  "fine".
- **`Healthy` is the most over-trusted word in Argo CD.** It described a release
  Argo CD had never once synced — `status.sync.revision` and
  `status.operationState` were both empty. Health says nothing about whether
  anything you wrote in Git is in effect.
- **Set `resourceTrackingMethod: annotation` on any install where a Helm release
  name will differ from an Application name.** It is now applied by
  `scripts/install-addons.sh` at install time, so a rebuild keeps it — it was
  originally a manual `kubectl patch`, which a rebuild would silently have lost.
  A fix applied only to the running cluster is not a fix.
- **Decide who owns a release before you have two things that can deploy it.**
  Both paths existing is convenient right up to the first time they disagree.
