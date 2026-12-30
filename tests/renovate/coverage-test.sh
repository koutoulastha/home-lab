#!/usr/bin/env bash
# Runs Renovate locally (lookup-only dry run, nothing is pushed) against this
# checkout with the repo's renovate.json, and asserts:
#   1. coverage: every line of expected-deps.txt is detected and looked up
#   2. no proposed update onto a known pre-release *arr line
#   3. no proposed major for the Immich Postgres image (cloudnative-vectorchord)
#   4. nothing detected under old/ or apps/helm-webapp/
#
# Run from the repo root inside devbox (nodejs, jq):
#   devbox run -- bash tests/renovate/coverage-test.sh
# Set COVERAGE_OUT=<dir> to keep report.json and renovate.log.
set -euo pipefail

# Pinned exactly so local runs match the config validator (see docs/dependency-updates.md).
RENOVATE_VERSION=45.32.2

ROOT=$(git rev-parse --show-toplevel)
HERE="$ROOT/tests/renovate"
cd "$ROOT"
if [[ -z "${COVERAGE_OUT:-}" ]]; then
  COVERAGE_OUT=$(mktemp -d)
  trap 'rm -rf "$COVERAGE_OUT"' EXIT
fi
REPORT="$COVERAGE_OUT/report.json"
LOG="$COVERAGE_OUT/renovate.log"
FAILS=0

ok()   { echo "ok    $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS + 1)); }

# Unauthenticated github.com lookups hit the rate limit quickly.
if [[ -z "${GITHUB_COM_TOKEN:-}" ]] && command -v gh >/dev/null && gh auth token >/dev/null 2>&1; then
  GITHUB_COM_TOKEN=$(gh auth token)
  export GITHUB_COM_TOKEN
fi

# The local platform only sees files git tracks: an untracked renovate.json is
# silently ignored and the run falls back to Renovate's defaults.
if [[ -e renovate.json ]] && ! git ls-files --error-unmatch renovate.json >/dev/null 2>&1; then
  echo "FAIL  renovate.json is untracked; Renovate would ignore it (git add it first)"
  exit 1
fi

unset RENOVATE_CONFIG_FILE
# Renovate 45's local platform intermittently (~1 run in 5 here) logs "No
# renovate config file found" right after finding renovate.json, then runs with
# defaults. That can only cause a spurious FAIL, never a false pass, but retry it
# rather than report noise. Debug level is needed to see that line.
# COVERAGE_REPORT=<report.json> checks an existing report instead of running
# Renovate (fast; for testing this script itself).
if [[ -n "${COVERAGE_REPORT:-}" ]]; then
  cp "$COVERAGE_REPORT" "$REPORT"
  : >"$LOG"
fi
for attempt in 1 2 3; do
  [[ -n "${COVERAGE_REPORT:-}" ]] && break
  echo "running renovate@$RENOVATE_VERSION, attempt $attempt (log: $LOG)"
  if ! LOG_LEVEL=${LOG_LEVEL:-debug} npx --yes "renovate@$RENOVATE_VERSION" \
      --platform=local --dry-run=lookup \
      --report-type=file --report-path="$REPORT" >"$LOG" 2>&1; then
    echo "FAIL  renovate exited non-zero; last log lines:"
    tail -n 30 "$LOG"
    exit 1
  fi
  if [[ -e renovate.json ]] && grep -q 'No renovate config file found' "$LOG"; then
    echo "      renovate missed renovate.json on this run (known local-platform flake), retrying"
    continue
  fi
  break
done
if [[ -e renovate.json ]] && grep -q 'No renovate config file found' "$LOG"; then
  echo "FAIL  renovate ignored renovate.json on 3 attempts; see $LOG"
  exit 1
fi
if ! jq -e '.repositories | length > 0' "$REPORT" >/dev/null 2>&1; then
  echo "FAIL  no usable report at $REPORT; last log lines:"
  tail -n 30 "$LOG"
  exit 1
fi

# One TSV row per detected dependency:
#   file  depName  packageName  currentValue  skipReason  updates(newVersion:updateType,...)  warnings
# A failed lookup (rate limit, registry error) sets warnings, not skipReason.
# (empty fields are "-")
DEPS="$COVERAGE_OUT/deps.tsv"
jq -r '
  .repositories[].packageFiles // {} | to_entries[] | .value[]
  | .packageFile as $f | (.deps // [])[]
  | [$f, .depName, .packageName, .currentValue, .skipReason,
     ([(.updates // [])[] | "\(.newVersion // ""):\(.updateType // "")"] | join(",")),
     ((.warnings // []) | length | tostring)]
  # Empty fields become "-": bash `read` with a tab IFS merges empty columns.
  | map(if . == null or . == "" then "-" else . end)
  | @tsv' "$REPORT" >"$DEPS"
echo "renovate detected $(wc -l <"$DEPS") dependencies"

# name_matches <want> <depName> <packageName>
name_matches() {
  local want=$1 n
  shift
  for n in "$@"; do
    [[ -n "$n" && ( "$n" == "$want" || "$n" == */"$want" ) ]] && return 0
  done
  return 1
}

# --- 1. coverage -------------------------------------------------------------
while read -r want file; do
  [[ -z "$want" || "$want" == \#* ]] && continue
  found="" skipped="" failed=""
  while IFS=$'\t' read -r f dep pkg cur skip _ warn; do
    [[ "$f" == "$file" ]] || continue
    name_matches "$want" "$dep" "$pkg" || continue
    if [[ "$skip" != "-" ]]; then skipped="$skip"; continue; fi
    if [[ "$warn" != "0" ]]; then failed="$warn"; continue; fi
    found="$cur"; break
  done <"$DEPS"
  if [[ -n "$found" ]]; then
    ok "coverage: $want in $file ($found)"
  elif [[ -n "$failed" ]]; then
    fail "coverage: $want in $file is detected but its lookup failed ($failed warning(s); see renovate.log)"
  elif [[ -n "$skipped" ]]; then
    fail "coverage: $want in $file is detected but skipped ($skipped)"
  else
    fail "coverage: $want in $file not detected"
  fi
done <"$HERE/expected-deps.txt"

# --- 2. no pre-release *arr lines ---------------------------------------------
# Dated fixture (checked 2026-12-30 against GitHub releases): these lines have
# only pre-releases upstream, although the home-operations tags don't say so.
# (prowlarr 3.3 does not exist yet; it stays blocked until it has a stable.)
# When upstream promotes one to stable, move its prefix here and the cap in
# renovate.json together.
PRERELEASE_LINES=(
  "ghcr.io/home-operations/sonarr 5."
  "ghcr.io/home-operations/radarr 7.2"
  "ghcr.io/home-operations/prowlarr 3.3"
  "ghcr.io/home-operations/lidarr 3.2"
  "ghcr.io/home-operations/lidarr 4."
)
for entry in "${PRERELEASE_LINES[@]}"; do
  read -r image prefix <<<"$entry"
  bad=$(awk -F'\t' -v img="$image" -v p="$prefix" '
    ($2 == img || $3 == img) {
      n = split($6, u, ",")
      for (i = 1; i <= n; i++) { split(u[i], kv, ":"); if (index(kv[1], p) == 1) print $1 " -> " kv[1] }
    }' "$DEPS")
  if [[ -n "$bad" ]]; then fail "pre-release: $image proposes $prefix*: $bad"; else ok "pre-release: no $image $prefix* update"; fi
done

# --- 3. blocked majors ---------------------------------------------------------
VC=ghcr.io/tensorchord/cloudnative-vectorchord
bad=$(awk -F'\t' -v img="$VC" '
  ($2 == img || $3 == img) {
    n = split($6, u, ",")
    for (i = 1; i <= n; i++) { split(u[i], kv, ":"); if (kv[2] == "major") print $1 " -> " kv[1] }
  }' "$DEPS")
if [[ -n "$bad" ]]; then fail "blocked major: $VC proposes $bad"; else ok "blocked major: no $VC major update"; fi

# Traefik chart 43+ runs Proxy 3.8, which needs Gateway API v1.7.0 CRDs; the
# cluster has v1.5.1 (checked 2026-12-14). Move with the cap in renovate.json.
bad=$(awk -F'\t' '
  ($2 == "traefik" || $3 == "traefik") {
    n = split($6, u, ",")
    for (i = 1; i <= n; i++) { split(u[i], kv, ":"); split(kv[1], v, "."); if (v[1] + 0 >= 43) print $1 " -> " kv[1] }
  }' "$DEPS")
if [[ -n "$bad" ]]; then fail "blocked major: traefik proposes 43+: $bad"; else ok "blocked major: no traefik 43+ update"; fi

# --- 4. nothing from old/ or helm-webapp ----------------------------------------
bad=$(awk -F'\t' '$1 ~ /^old\// || $1 ~ /^apps\/helm-webapp\// || $2 ~ /mywebapp/ { print $1 " " $2 }' "$DEPS")
if [[ -n "$bad" ]]; then fail "excluded paths: $bad"; else ok "excluded paths: nothing from old/ or helm-webapp"; fi

if (( FAILS > 0 )); then
  echo "$FAILS assertion(s) failed"
  exit 1
fi
echo "all assertions passed"
