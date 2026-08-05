#!/usr/bin/env bash
# Install this project's infrastructure subagents into .claude/agents/.
#
#   ./.claude/install-agents.sh
#
# Vendors a fixed set of agent definitions from an upstream MIT-licensed
# collection and appends a provenance footer to each, so every agent records
# where it came from.
#
# Why this is a script you run rather than files already committed: agent
# definitions are instructions that get executed, so they are treated as
# reviewable input rather than something generated on your behalf. Run this,
# read the diff, then commit.
#
# Application-side agents (Django, ORM, PostgreSQL) live in the devops-app
# repository, next to the code they reason about.
#
# Idempotent — re-running refreshes every agent from upstream.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="${REPO_ROOT}/.claude/agents"

# A repo-relative scratch directory rather than `mktemp -d`: under Git Bash on
# Windows, git is a native binary and resolves an MSYS path like /tmp/tmp.XXXX
# against the drive root, so the clone silently lands in C:\tmp and every
# subsequent lookup fails. A relative path behaves identically everywhere.
#
# Kept OUT of .claude/ deliberately — cloning ~40 agent definition files into
# the directory Claude Code scans for agents is asking for trouble, and some
# environments actively prune stray agent files from that tree.
WORK="${REPO_ROOT}/.agent-src"

# Git writes its pack files read-only. On Windows that makes `rm -rf` fail
# silently on the .git directory, so a leftover clone survives cleanup and the
# NEXT run dies with "destination path already exists and is not an empty
# directory". Clearing the write bit first makes removal actually work.
cleanup() {
    [ -d "${WORK}" ] || return 0
    chmod -R u+w "${WORK}" 2>/dev/null || true
    rm -rf "${WORK}"
}
cleanup
trap cleanup EXIT
mkdir -p "${WORK}"

VOLT_URL="https://github.com/VoltAgent/awesome-claude-code-subagents"

AGENTS=(
    "categories/03-infrastructure/kubernetes-specialist.md"
    "categories/03-infrastructure/devops-engineer.md"
    "categories/03-infrastructure/deployment-engineer.md"
    "categories/03-infrastructure/terraform-engineer.md"
    "categories/03-infrastructure/docker-expert.md"
    "categories/03-infrastructure/security-engineer.md"
    "categories/03-infrastructure/sre-engineer.md"
)

log() { printf '  %s\n' "$*"; }

# Cloned with a RELATIVE destination from inside ${WORK}, not an absolute path.
# git on Windows is a native binary and does not interpret an MSYS-style path
# the way the shell does; when the repository lives under a directory with
# non-ASCII characters (here: "Masaüstü") the two disagree about which
# directory is meant, and git reports "destination path already exists" for a
# path the shell can see does not exist. A relative destination resolves
# against git's own working directory, which the subshell has already set.
echo "==> Cloning ${VOLT_URL}"
( cd "${WORK}" && git clone --depth 1 --quiet "${VOLT_URL}" volt )
log "done"

mkdir -p "${DEST}"

echo "==> Installing agents"
failed=0
for path in "${AGENTS[@]}"; do
    src="${WORK}/volt/${path}"
    name="$(basename "${path}")"

    if [ ! -f "${src}" ]; then
        log "MISSING UPSTREAM: ${path}"
        failed=$((failed + 1))
        continue
    fi

    cp "${src}" "${DEST}/${name}"

    cat >> "${DEST}/${name}" <<EOF

---

<!--
Vendored from ${VOLT_URL}
Upstream path: ${path}
Licence: MIT. Committed into this repository rather than symlinked from
~/.claude so the project is self-contained and the agent set is reviewable
in diffs. Regenerate with .claude/install-agents.sh
-->
EOF

    log "$(printf '%-32s %6s bytes' "${name}" "$(wc -c < "${DEST}/${name}" | tr -d ' ')")"
done

echo
if [ "${failed}" -eq 0 ]; then
    echo "==> ${#AGENTS[@]} agents installed in .claude/agents/"
    echo "    Review the diff before committing — these are executable instructions."
else
    echo "==> ${failed} of ${#AGENTS[@]} could not be installed; upstream paths may have moved."
    exit 1
fi
