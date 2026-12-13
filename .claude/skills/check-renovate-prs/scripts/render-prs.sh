#!/usr/bin/env bash
# Render every Helm chart a PR touches, once from main and once with the PR
# applied, then diff the two renders with manifest-diff.py.
#
# usage (from the repo root):
#   KUBE_VERSION=v1.37.2 bash .claude/skills/check-renovate-prs/scripts/render-prs.sh <out-dir> <pr>...
#
# KUBE_VERSION: the version recorded in tests/README.md.
# For each PR, <out-dir>/<pr>/ holds body.md (release notes), pr.diff, the
# old/ and new/ renders, render.log, diff.txt and values-keys.txt.
#
# The PR is applied to a copy of the checkout (git apply of `gh pr diff`)
# instead of fetching its branch, because git over SSH is not available here.
# gh itself must run inside the repo.
set -euo pipefail

[[ -n "${KUBE_VERSION:-}" ]] || { echo "KUBE_VERSION is not set (see tests/README.md)" >&2; exit 2; }
[[ $# -ge 2 ]] || { echo "usage: render-prs.sh <out-dir> <pr>..." >&2; exit 2; }

ROOT=$(git rev-parse --show-toplevel)
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=$(mkdir -p "$1" && cd "$1" && pwd); shift
cd "$ROOT"

for pr in "$@"; do
  d="$OUT/$pr"; rm -rf "$d"; mkdir -p "$d/old" "$d/new"
  gh pr view "$pr" --json body -q .body > "$d/body.md"
  gh pr diff "$pr" > "$d/pr.diff"
  # Only Application files carry chart versions; anything else is image-only.
  mapfile -t apps < <(grep '^+++ b/' "$d/pr.diff" | sed 's#^+++ b/##' | grep -E 'application[^/]*\.ya?ml$' || true)
  if [[ ${#apps[@]} -eq 0 ]]; then
    echo "== #$pr: no Application file changed (image-only PR); read body.md"
    continue
  fi
  copy="$d/checkout"
  mkdir -p "$copy"
  tar -C "$ROOT" --exclude=./.git -cf - . | tar -C "$copy" -xf -
  # render-app.sh needs `git rev-parse --show-toplevel` to work in the copy.
  (cd "$copy" && git init -q && git apply "$d/pr.diff")

  {
    RENDER_OUT="$d/old" devbox run -q -- bash tests/render-app.sh "${apps[@]}" | sed 's/^/main: /'
    (cd "$copy" && RENDER_OUT="$d/new" devbox run -q -- bash tests/render-app.sh "${apps[@]}") | sed 's/^/PR:   /'
  } > "$d/render.log" 2>&1 || true
  for app in "${apps[@]}"; do
    devbox run -q -- python3 "$HERE/values-keys.py" "$ROOT/$app" "$copy/$app" "$ROOT" "$d/body.md"
  done > "$d/values-keys.txt" 2>&1 || echo "   values-keys.py failed; see $d/values-keys.txt"
  rm -rf "$copy"

  echo "== #$pr"
  grep -E '^(main|PR): +(ok|FAIL)' "$d/render.log" || true
  if grep -q 'FAIL' "$d/render.log"; then
    echo "   render FAILED; see $d/render.log"
    continue
  fi
  python3 "$HERE/manifest-diff.py" "$d/old" "$d/new" > "$d/diff.txt"
  echo "   $(wc -l < "$d/diff.txt") diff lines -> $d/diff.txt"
  grep -E '^(GONE|NOTES)' "$d/values-keys.txt" | sed 's/^/   /' || echo "   values keys: none removed or deprecated"
  u=$(grep -c '^UNKNOWN' "$d/values-keys.txt" || true)
  [[ "$u" == 0 ]] || echo "   $u key(s) in neither version's defaults (not from this bump): see values-keys.txt"
done
