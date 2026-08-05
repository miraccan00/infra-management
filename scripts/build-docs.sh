#!/usr/bin/env bash
# Rebuild docs/requirements.pdf from docs/requirements.md.
#
#   ./scripts/build-docs.sh
#
# Markdown is the source of truth; the PDF is a generated artefact that happens
# to be committed, because the person who asked for it wants a PDF rather than a
# repository checkout.
#
# Rendering goes through a headless Chromium rather than a LaTeX toolchain:
# every machine that can run this lab already has a browser, and none of them
# reliably have pandoc plus a TeX distribution.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"

cd "${REPO_ROOT}"

SRC="${SRC:-docs/requirements.md}"
OUT="${OUT:-docs/requirements.pdf}"
HTML="${REPO_ROOT}/.render/requirements.html"

[ -f "${SRC}" ] || fail "no such file: ${SRC}"

# Native Windows binaries (python.exe, msedge.exe) do not understand MSYS paths
# like /c/Users/... — they resolve them relative to the drive root and end up at
# C:\c\Users\..., which does not exist. Everything handed to a native binary
# goes through this first.
winpath() {
    case "$(uname -s)" in
        MINGW*|MSYS*|CYGWIN*) cygpath -m "$1" ;;
        *)                    printf '%s' "$1" ;;
    esac
}

# --- find a Chromium -------------------------------------------------------
find_browser() {
    for candidate in \
        "${CHROME:-}" \
        "$(command -v google-chrome 2>/dev/null || true)" \
        "$(command -v chromium 2>/dev/null || true)" \
        "$(command -v chromium-browser 2>/dev/null || true)" \
        "$(command -v microsoft-edge 2>/dev/null || true)" \
        "/c/Program Files/Google/Chrome/Application/chrome.exe" \
        "/c/Program Files (x86)/Microsoft/Edge/Application/msedge.exe" \
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
    do
        [ -n "${candidate}" ] && [ -x "${candidate}" ] && { printf '%s' "${candidate}"; return 0; }
    done
    return 1
}

step "Locating a browser"
BROWSER="$(find_browser)" || fail "no Chrome/Chromium/Edge found; set CHROME=/path/to/browser"
ok "$(basename "${BROWSER}")"

step "Locating Python"
# `command -v python3` is not enough on Windows: the Microsoft Store ships a
# stub at that name which exists, is executable, and does nothing except print
# "Python was not found". Each candidate is therefore actually executed.
find_python() {
    for candidate in "${PYTHON:-}" python3 python py; do
        [ -n "${candidate}" ] || continue
        command -v "${candidate}" >/dev/null 2>&1 || continue
        if "${candidate}" -c "import sys; sys.exit(0)" >/dev/null 2>&1; then
            printf '%s' "${candidate}"
            return 0
        fi
    done
    return 1
}

PY="$(find_python)" || fail "no working Python found; set PYTHON=/path/to/python"
ok "$(${PY} --version 2>&1)"

step "Rendering Markdown"
if ! "${PY}" -c "import markdown" 2>/dev/null; then
    info "installing the markdown package"
    "${PY}" -m pip install --quiet markdown || fail "could not install 'markdown'"
fi

mkdir -p "$(dirname "${HTML}")"
"${PY}" "$(winpath "${SCRIPT_DIR}/render_markdown.py")" \
        "$(winpath "${REPO_ROOT}/${SRC}")" \
        "$(winpath "${HTML}")"
ok "$(basename "${HTML}")"

step "Printing to PDF"
# An absolute file:// URL. A relative path silently resolves against the
# browser's own working directory and yields a blank document.
URL="file:///$(winpath "${HTML}")"

"${BROWSER}" --headless --disable-gpu --no-pdf-header-footer \
    --print-to-pdf="$(winpath "${REPO_ROOT}/${OUT}")" "${URL}" >/dev/null 2>&1 || true

[ -f "${OUT}" ] || fail "the browser produced no PDF"
ok "${OUT} ($(wc -c < "${OUT}" | tr -d ' ') bytes)"

rm -f "${HTML}"
