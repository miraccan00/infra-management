# Vendored subagents

Infrastructure-focused agents, committed into the repository rather than
symlinked from `~/.claude/agents` so a fresh clone behaves identically and
upstream changes arrive through a reviewable pull request.

Application-side agents (Django, ORM, PostgreSQL tuning) live in the
`devops-app` repository instead, next to the code they reason about.

| Agent | Used for |
|---|---|
| `kubernetes-specialist` | Manifests, probes, scheduling, the anti-affinity and PDB choices |
| `devops-engineer` | Pipeline design, the promotion flow between the two repos |
| `deployment-engineer` | Rollout strategy, the ConfigMap checksum rollout behaviour |
| `terraform-engineer` | Kept for the point where this lab moves off Vagrant onto real infrastructure |
| `docker-expert` | Image layering, the kind node runtime |
| `security-engineer` | `pg_hba` scoping, NetworkPolicy, pod security context |
| `sre-engineer` | Probe semantics, failure modes, what the runbook should say |

## Installing or refreshing

```bash
./.claude/install-agents.sh
```

Idempotent — re-run it to pull upstream changes. To add or remove an agent,
edit the `AGENTS` array in that script rather than copying files by hand, so
the set stays reproducible.

Then **read the diff before committing**. These files are instructions that get
executed.

## Sources and licence

All from <https://github.com/VoltAgent/awesome-claude-code-subagents>
(MIT — © 2025 VoltAgent).

Each file keeps its upstream frontmatter and carries a provenance comment
recording the exact upstream path.
