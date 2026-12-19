---
name: check-renovate-prs
description: Use when asked to check open Renovate / dependency-update PRs in this homelab repo for breaking changes, to review a chart or image bump before merging, or to decide which update PRs are safe to merge.
---

# Checking Renovate PRs for breaking changes

Release notes alone miss breaking changes in this repo. A chart can change an
app's defaults, drop a value it used to set, bump a subchart's major, or need
cluster APIs it doesn't install. Get the facts from three sources for every
PR: the **rendered manifests** (main vs PR), the **release notes**, and **this
repo's config** (do we override the thing that changed?).

Process rules: [`docs/dependency-updates.md`](../../../docs/dependency-updates.md)
(risk classes, caps, backup gate). Cluster facts come from the user: give
them copy-pasteable `kubectl` commands and don't run cluster commands yourself.

## 1. Collect

```bash
gh pr list --state open --json number,title,headRefName,labels --limit 100
```

Run `gh` from inside the repo. Git over SSH isn't available, so don't fetch
PR branches: the script applies `gh pr diff` to a copy of the checkout. Pass
it every PR number (image-only PRs just get their notes saved):

```bash
KUBE_VERSION=v1.37.2 bash .claude/skills/check-renovate-prs/scripts/render-prs.sh <scratch-dir> 70 71 72 ...
```

Take `KUBE_VERSION` from `tests/README.md`. For each PR, `<scratch-dir>/<pr>/`
holds `body.md` (release notes), `pr.diff`, `render.log`, `diff.txt` and
`values-keys.txt`. In `diff.txt`, `IMAGE` lines are image changes, `CRD`
lines count changed CRD lines, and `CHANGED`/`ADDED`/`REMOVED` lines are
everything else, with version labels filtered out.

`values-keys.txt` compares every key our values files set with the chart's
defaults in both versions (`scripts/values-keys.py`; subchart and library-chart
defaults are merged in):
- `GONE`: the key exists in the old chart and not the new one, so it was renamed or
  removed. Find the new name in the notes or the new `values.yaml`, and fix
  our values in the same PR. A render diff misses this when the new default
  happens to equal our value.
- `NOTES`: a key we set is named in a deprecation, removal or rename line. Read
  that line. A deprecated key still works today and breaks on a later bump.
- `UNKNOWN`: the key is in neither version's defaults. These are usually
  pass-through config (`grafana.ini`, Loki config, blackbox modules) or keys
  that are only commented out in the defaults. They don't come from this bump,
  so mention them only if one looks like a typo. Bodies run to 300 KB in total, so grep them and
don't read them whole:

```bash
grep -inE 'breaking|⚠|upgrade notes|deprecat|removed|no longer|must |requires|migrat|default' <dir>/<pr>/body.md | cut -c1-260
```

## 2. Check each PR

| Look for | How | Example from this repo |
|---|---|---|
| Render fails on the cluster's version/APIs | `render.log` shows `FAIL` | (blocker) |
| Values key renamed/removed/deprecated | `GONE`/`NOTES` in `values-keys.txt`; schema-validated charts fail the render instead | Traefik 42 moved `additionalServices.<n>.type` under `spec` (render failed) |
| Changes inside lists and free-form maps | The key check can't see inside them, so grep the notes for the list's name and read every item-field change | newt 1.8 changed `newtInstances[].extraVolumes`, `preferEndpoint` |
| Required cluster API newer than installed | Upgrade notes saying "install X CRDs vX" → ask for the installed version (commands below) | Traefik chart 43 needs Gateway API v1.7.0, cluster has v1.5.1 → cap |
| Hidden majors | `IMAGE` lines and `helm.sh/chart` of subcharts in the renders; the chart major may be just a subchart bump, and an app major can hide in a chart minor | kube-prometheus-stack 95 = grafana *chart* 15, Grafana app only 13.3→13.4 |
| Operator release notes missing from the chart PR | `gh release view <tag> -R <org>/<repo> --json body -q .body` | CNPG chart 0.30 = operator 1.31: one-time rolling restart of every cluster, **and** online snapshot backups stopped including the WAL volume (missed in review; backups were unrestorable for two days) |
| Chart stops setting a default | `CHANGED` lines removing `resources`, probes, flags → `grep` our values for that key | newt 1.8 dropped default resources and our values set none → no limits |
| App default changed | release-note "default is now" → do we set it explicitly? | Navidrome dropped lastfm from default agents; we set `ND_AGENTS` → no effect |
| New RBAC / security defaults | `CHANGED ClusterRole/Role`, `automountServiceAccountToken`, `securityContext` | usually safe; flag if the pod needs the API token |
| Restarts / downtime | DB image or operator bumps; `instances: 1` | cloudnative-vectorchord + CNPG both restart `immich-db` → merge them in one window, backup gate first |
| One-way migrations | *arr majors, Immich | Radarr 7 migrates its DB → config backup first, no rollback by tag |
| Pre-releases | `check-upstream-stable` label → `gh release list -R Radarr/Radarr -L 4`; the exact version must be `Latest`, not `Pre-release` | |
| Docs that quote the old version | `grep -rn '<old version>' --include=*.md .` | `apps/immich/db/README.md` quotes the imageName |

## 3. Overlapping PRs

Renovate opens one PR per update line, for example a minor PR (`traefik-42.x`)
and a major PR (`traefik-43.x`) for the same package. Both edit the same
line. **Merge only one**, and say which.

## Cluster facts to request

```bash
# Gateway API CRD version (Traefik, any Gateway-API-aware chart)
kubectl get crd gateways.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}{"\n"}'
# Kubernetes version (if tests/README.md may be stale)
kubectl version -o json | jq -r .serverVersion.gitVersion
# Recent Immich backups before storage/DB/Immich merges
kubectl -n immich get backup
```

## When a PR is blocked by something out of scope

Some PRs can't be merged until something Renovate doesn't manage is upgraded
first (Gateway API CRDs, Kubernetes, Talos). For those, don't leave the PR
open. In one PR, together:
1. Add an `allowedVersions` cap to `renovate.json`, with a `description` that
   says why and gives the date checked.
2. Add an assertion to `tests/renovate/coverage-test.sh`. Run the test first
   and watch it fail, then add the cap and watch it pass.
3. Add the cap to "Other caps" in `docs/dependency-updates.md`.
4. Run `renovate-config-validator --strict`. Renovate closes the blocked PR by
   itself afterwards.

## Report shape

Group PRs by verdict, most serious first. Each entry gives the PR number, the
version change, what breaks or changes, and the evidence (a render line,
release note, or repo file):

1. **Blockers**: don't merge, with what would unblock each one.
2. **Needs care**: restarts, one-way migrations, merge order and batching, backups.
   Every PR in the runbook's "Storage / database" or "Immich" risk class goes
   here, even a clean patch, because the runbook requires a backup check
   before merging it.
3. **Safe, with small behaviour changes**: one line each. Name overlapping pairs here.
4. **No breaking changes**: a single list.

## Last step: ask which safe PRs to merge

After the report, ask with `AskUserQuestion`. **Offer only the PRs from
groups 3 and 4.** Blockers and "needs care" PRs are never options, even if the
user says to merge everything; they're merged in their own planned window
after their gate (backup, maintenance window).

- `multiSelect: true`, one option per PR. The label is `#<n> <package> <old>→<new>`
  and the description is its one-line verdict from the report.
- A question holds at most 4 options and a call at most 4 questions, so split
  the PRs across questions grouped by area (Monitoring, Networking, Media,
  Storage). If there are more than 16 safe PRs, ask about the rest in a
  second call.
- For an overlapping pair (minor + major PR of one package), offer only the one
  the report recommends, and say in its description that the other gets closed.

Merge exactly the PRs picked, one at a time, with a merge commit (this repo's
style). Merging deploys, because the ArgoCD root app syncs on merge.

```bash
gh pr merge <n> --merge
# if gh fails with the "Projects (classic) is being deprecated" GraphQL error:
gh api -X PUT repos/koutoulastha/home-lab/pulls/<n>/merge -f merge_method=merge
```

After each merge, check whether the PRs still to merge now conflict.
Renovate rebases them on its next run, so don't force them through. Report
which PRs merged, which didn't and why, and the "After merge" checks from
`docs/dependency-updates.md` for each one. Give those checks as `kubectl`
commands for the user to run.

## Common mistakes

- Trusting a clean render: `ok` only means the templates compile. Read `diff.txt`
  and `values-keys.txt`.
- Treating "no `GONE`" as proof that nothing in the values changed: keys inside
  lists (`newtInstances[]`) and free-form maps (`additionalServices`,
  `grafana.ini`) aren't checked.
- Reading only the chart's notes when the chart wraps an operator or app
  whose own release notes have the breaking changes.
- Reporting a changed default without checking whether our values override it.
- Rendering with Helm's default Kubernetes version instead of `KUBE_VERSION`.
