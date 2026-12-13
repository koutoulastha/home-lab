# Repo-wide tests

Run from the repo root inside devbox.

## `render-app.sh`: render Applications the way ArgoCD does

Renders every Helm chart source of one or more ArgoCD Applications with the
pinned chart version, release name, destination namespace and `valueFiles`
(`$values/` resolved to the repo root), against this cluster's Kubernetes
version and the Gateway API / Prometheus Operator API groups. Run it on every
Application a version bump touches before merging.

```bash
export KUBE_VERSION=<cluster version, see below>
devbox run -- bash tests/render-app.sh --all
devbox run -- bash tests/render-app.sh infrastructure/monitoring/loki/application.yaml
```

Prints `ok`, `FAIL` (with helm's error) or `skip` (no chart source) per
Application. Exits 1 if any render fails, and 2 if `KUBE_VERSION` is unset.
Set `RENDER_OUT=<dir>` to keep the rendered manifests for diffing.

**`KUBE_VERSION`**: the cluster's server version, from
`kubectl version -o json | jq -r .serverVersion.gitVersion`.
Recorded value: `v1.37.2` (2026-11-10; update when the cluster is upgraded).

Self-test: `KUBE_VERSION=… devbox run -- bash tests/render-app.test.sh`.
It expects every current Application to render, a bogus chart version to be
reported as `FAIL`, and a missing `KUBE_VERSION` to be refused.

## `root-app.test.sh`: the app-of-apps root

```bash
devbox run -- bash tests/root-app.test.sh
```

Checks that `infrastructure/cicd/argocd/root.yaml`'s `directory.include` selects
exactly the repo's `application*.yaml` files (evaluated the way ArgoCD does,
with `*` spanning `/`), never itself or `old/`. Also checks that every selected file
holds only `Application` documents, and that the sync policy is `prune: false`,
`selfHeal: true`. Run it when you add, rename or move an Application file.

## `renovate/coverage-test.sh`: what Renovate tracks

```bash
devbox run -- bash tests/renovate/coverage-test.sh
```

Runs Renovate locally (`--platform=local --dry-run=lookup`: nothing is pushed
or opened) with the repo's `renovate.json`, then checks the report:

1. **Coverage:** every `<depName> <file>` line of `tests/renovate/expected-deps.txt`
   is detected in that file and looked up successfully (no `skipReason`, no lookup warnings).
2. **No pre-releases:** no update onto a known pre-release *arr line (sonarr 5,
   radarr 7.1, prowlarr 3.2, lidarr 3.2 and 4 as of 2026-12-13). This list is a dated
   fixture: when upstream makes a line stable, update it together with the cap
   in `renovate.json`.
3. **Blocked majors:** no major update for `cloudnative-vectorchord` (Immich's Postgres).
4. **Exclusions:** nothing detected under `old/` or `apps/helm-webapp/`.

Renovate's local mode only sees files git tracks, so `git add` a changed or
new `renovate.json` first. The test refuses an untracked one. Renovate
occasionally misses the config on a run (it logs "No renovate config file
found"). The test detects that and retries, up to 3 times.

Prints `ok`/`FAIL` per assertion and exits 1 on any failure. Needs network
access; it takes a few minutes. It uses `gh auth token` as `GITHUB_COM_TOKEN`
when available, to avoid GitHub rate limits. Set `COVERAGE_OUT=<dir>` to keep
`report.json`, `renovate.log` and the flattened `deps.tsv`.
`COVERAGE_REPORT=<report.json>` re-checks a saved report without running
Renovate, which is useful when changing the test itself. When you pin a new
chart or image, add its line to `expected-deps.txt`.
