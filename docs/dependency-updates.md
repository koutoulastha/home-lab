# Dependency updates (Renovate)

Every chart and image this repo pins is tracked by the hosted **Mend Renovate**
GitHub app, configured in [`renovate.json`](../renovate.json). Renovate opens PRs and
you merge them. Nothing auto-merges.

## How updates flow

1. **Weekends only** (Saturday and Sunday, Europe/Athens), Renovate opens or
   rebases PRs. Outside that window it only updates the **Dependency Dashboard**
   issue, which lists every detected dependency, pending update and error. Tick an
   item's checkbox there to get its PR right away.
2. **One PR per dependency**, covering every file that uses it. `app-template`
   (8 media apps) and `alloy` (4 Applications) are grouped. Immich server and
   machine-learning share one tag, so they always move together.
3. Major updates carry the **`major`** label. *arr image PRs carry
   **`check-upstream-stable`**.
4. **Merging deploys.** `main` is live, and the root Application syncs
   `application.yaml` changes (chart bumps included) on merge. Review a PR as if
   you were deploying it, because you are.
5. Images that were digest-pinned (`tag: x@sha256:…`) stay digest-pinned.
   Renovate updates the tag and the digest together, and also opens digest-only
   PRs when a tag is rebuilt. Images without a digest stay without one.

## Before merging: checklist by risk class

Render every chart bump first:
`KUBE_VERSION=v1.37.2 devbox run -- bash tests/render-app.sh <application.yaml>` → `ok`
(see [`tests/README.md`](../tests/README.md); update the version when the cluster is upgraded).

| Class | What | Before merge | After merge |
|---|---|---|---|
| Low risk | alloy, loki, blackbox-exporter, sealed-secrets, cert-manager, newt, app-template, media images, pve/truenas exporters, openspeedtest, kubectl, busybox | Render `ok`. For app-template: `devbox run -- bash apps/media/tests/render-test.sh`. Skim release notes for breaking changes. | Application Synced/Healthy, pods Running. |
| Storage / database | snapshot-controller, cloudnative-pg, democratic-csi | Read the release notes for CRD changes (served/stored versions) **and for any change to what a backup contains** (CNPG 1.31 silently stopped snapshotting the WAL volume in online backups), and check `kubectl -n immich get backup` shows recent `completed` backups. | The checks from PR #60: Applications healthy, `immich-db` "Cluster in healthy state", a test VolumeSnapshot becomes `readyToUse`, next nightly backup completes **with two VolumeSnapshots** (`<backup>` and `<backup>-wal`). CNPG restarts `immich-db` once. |
| Immich | `ghcr.io/immich-app/immich-server`, the `immich` chart | **Backup gate** in [`apps/immich/db/README.md`](../apps/immich/db/README.md): an on-demand snapshot `Backup` (both snapshots `readyToUse`) and a verified off-array dump. Check the release's accepted VectorChord range (`server/src/constants.ts`). | Server logs (`kubectl -n immich logs deploy/immich-server --since=15m`) show migrations finishing without errors. Log in, run a smart search, open People. Rollback = restore data **and** revert the tag (README). |
| Immich Postgres | `ghcr.io/tensorchord/cloudnative-vectorchord` | Only Postgres 17 minors and VectorChord <2 are proposed (caps in `renovate.json`). Take the backup gate first: the pod restarts. A Postgres major is a planned migration, not a Renovate PR. | `immich-db` healthy. Then `kubectl -n immich rollout restart deploy/immich-server`: only Immich's startup runs `ALTER EXTENSION vchord UPDATE` and reindexes `clip_index`/`face_index` (its `vchord::…` log lines are `INFO`). Check `pg_extension` shows the new vchord version and both indexes are valid (`indisvalid`), then run a smart search. |
| Edge / monitoring | traefik, kube-prometheus-stack | Read the upgrade notes for every major crossed (traefik chart; kps `UPGRADE.md`). Diff the render against the current version. | The checks from PR #58 (Gateway `PROGRAMMED`, HTTPRoutes `Accepted`) or #62 (Prometheus/Alertmanager reconciled, Targets page: no new `down`, Grafana loads). |
| *arr | sonarr, radarr, prowlarr, lidarr (home-operations) | **Confirm the version is a non-pre-release upstream** (link in the PR body). For a `major` PR, also take a config backup first: the new version migrates its database at startup and a revert of the tag does not undo it. *System → Backup → Backup Now* in the app, then check it landed: `kubectl -n media exec deploy/<app> -- ls -lt /data/backups/<app>/manual \| head -3`. | App loads, its queue and indexers work. `kubectl -n media logs deploy/<app> --since=30m \| grep -E 'Migrating data source\|^\[(Error\|Fatal)\]'` shows the main `<app>.db` migrated and no errors ("Rolling back transaction" around `DatabaseEngineVersionCheck` is normal). |

## The *arr images and pre-releases

home-operations publishes tags for upstream pre-releases without marking them,
so Renovate can't tell them apart. Two things guard against that:

1. **Caps** in `renovate.json` (`allowedVersions`) hold each image below the
   newest line that has only pre-releases upstream. As checked on 2026-12-30:
   sonarr <5, radarr ≤7.1, prowlarr ≤3.2, lidarr <3.2 (3.2 and 4.0 are both
   pre-release).
2. **Your review.** Upstream also ships pre-release builds *inside* stable lines
   (Radarr 7.0.3.10912 was a pre-release, 7.0.3.10918 stable), and those still
   get proposed. The PR body links the upstream releases page: check the exact
   version there before merging.

**Caps hide versions completely:** a capped version never shows up on the
Dependency Dashboard. So once a month, compare upstream's latest stable with the caps:

```bash
for r in Sonarr/Sonarr Radarr/Radarr Prowlarr/Prowlarr Lidarr/Lidarr; do
  printf '%-18s latest stable: %s\n' "$r" "$(gh api "repos/$r/releases/latest" -q .tag_name)"
done
grep '"allowedVersions"' renovate.json
```

If a latest stable is above its cap, move the cap in `renovate.json` **and** the
matching line in `tests/renovate/coverage-test.sh` (`PRERELEASE_LINES`) in the
same PR, then run the coverage test. Check that home-operations actually
published that build: Lidarr 3.1.6.5079 was stable upstream but never published there.

## Other caps

- `alpine/kubectl` stays on the cluster's Kubernetes minor (1.37). Move it when the cluster is upgraded.
- `cloudnative-vectorchord` stays on Postgres 17 and VectorChord <2 (Immich v4.0.1 accepts `>=0.4 <2`).
- The `traefik` chart stays below 43: chart 43 ships Proxy 3.8, which needs Gateway API
  v1.7.0 CRDs, and the cluster has v1.5.1 (checked 2026-12-14). Check with
  `kubectl get crd gateways.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}{"\n"}'`.
  After upgrading the CRDs, remove the cap and the traefik assertion in
  `tests/renovate/coverage-test.sh` together.
- If a chart's new major needs newer Gateway API CRDs or a newer Kubernetes,
  add an `allowedVersions` cap for it with a `description` saying why, instead of
  leaving the PR open.

## Changing `renovate.json`

```bash
devbox run -- npx --yes --package renovate@45.32.2 renovate-config-validator --strict
git add renovate.json                      # Renovate's local mode only reads tracked files
devbox run -- bash tests/renovate/coverage-test.sh
```

The coverage test runs Renovate locally (lookup only; it pushes nothing) and
checks that every line of `tests/renovate/expected-deps.txt` is tracked, no
pre-release *arr line or Postgres major is proposed, and `old/` is ignored. When you
pin a new chart or image, add its line to `expected-deps.txt`. Keep
`RENOVATE_VERSION` in the test and the validator version above in step with
each other.

Renovate's `devbox` manager is disabled. The devbox tools float on `@latest` on purpose, so refresh `devbox.lock` by hand
(`devbox update`).

## Turning on patch auto-merge (later, if wanted)

`renovate.json` has a rule described `FUTURE: patch auto-merge`. Change its
`automerge` to `true` and nothing else. The rule after it keeps
democratic-csi, snapshot-controller, cloudnative-pg, the Immich chart and
images, and the *arr images manual even then. Auto-merge needs a passing
status check to wait for. This repo has no CI, so turn on branch protection or
`ignoreTests` deliberately, knowing that a merge deploys.

## Deferred: Cilium and ArgoCD

Out of scope for Renovate and the 2026-11 catch-up. Facts recorded on 2026-11-08:

- **Cilium:** Helm release `cilium` in `kube-system`, chart 1.19.4, but the agent
  DaemonSet runs image `quay.io/cilium/cilium:v1.19.1`. The DaemonSet is at generation
  7 and Helm at revision 4, which suggests a hand edit or a values pin. How it was
  installed isn't recorded. Latest stable then: 1.19.10 / 1.20.4.
- **ArgoCD:** v3.3.3, installed from plain manifests (no Helm/Kustomize labels),
  probably `kubectl apply` of `install.yaml`. Latest stable then: 3.6.1.

First commands next time:

```bash
helm -n kube-system get values cilium
helm -n kube-system history cilium
kubectl -n kube-system get ds cilium -o jsonpath='{.metadata.generation} {..image}{"\n"}'
kubectl -n kube-system get deploy cilium-operator -o jsonpath='{..image}{"\n"}'
kubectl -n argocd get deploy argocd-server -o jsonpath='{..image}{"\n"}'
```
