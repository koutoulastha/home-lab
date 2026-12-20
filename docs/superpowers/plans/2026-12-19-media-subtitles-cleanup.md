# Media subtitles and cleanup Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add Bazarr (subtitles) and Janitorr + janitorr-stats + qbit_manage (library and torrent cleanup) to the media stack, with both cleaners shipped in dry-run.

**Architecture:** Four new ArgoCD Applications under `apps/media/`, each a bjw-s app-template release plus plain manifests (sealed secret, Cilium policy) from the same directory — the radarr/prowlarr shape. Config files for Janitorr and qbit_manage live in app-template `configMaps`; secrets come from sealed secrets or, for *arr API keys, from the existing `sonarr-secret`/`radarr-secret`. Render tests in `apps/media/tests/render-test.sh` pin every property the spec depends on.

**Tech Stack:** ArgoCD (root app-of-apps syncs `application*.yaml` on merge), bjw-s app-template 5.4.0, Cilium `CiliumNetworkPolicy`, sealed-secrets, helm + yq-go via devbox.

**Spec:** `docs/superpowers/specs/2026-12-19-media-subtitles-cleanup-design.md`

## Global Constraints

- **Branch:** `feat/media-subtitles-cleanup`. Argo CD tracks `main`; nothing deploys until the PR merges (Task 6).
- **The user runs every command that touches the cluster or an app UI** (`kubectl`, `kubeseal`, Jellyfin/Bazarr UI). Agent steps: writing files, render test, `grep`, `git`, `docker buildx imagetools inspect`. Steps marked **(user)** are handed over as copy-paste blocks; wait for the user's output.
- **Tooling through devbox:** `devbox run -- helm …`, `devbox run -- yq …`. The bare `/usr/bin/yq` is a different tool; never use it.
- **Render test:** `devbox run -- bash apps/media/tests/render-test.sh` (no argument = all apps) must end with `all assertions passed` before every commit.
- **Chart:** `app-template` `targetRevision: 5.4.0` (same as radarr's `application.yaml`).
- **Images pinned `tag@sha256:digest`**, release tags only (never `latest`/`stable` alone). Resolve the digest with `docker buildx imagetools inspect <image>:<tag>` (index digest).
- **UID/GID 568** and `fsGroup: 568` for every new container unless a test says otherwise; `allowPrivilegeEscalation: false`, `capabilities: {drop: [ALL]}`.
- **No plaintext secrets in git.** `kubectl create secret … --dry-run=client -o yaml | kubeseal --format yaml > …/sealed-secret.yaml`.
- **Dry-run at merge:** Janitorr `application.dry-run: true`; qbit_manage `QBT_DRY_RUN=true`.
- **Janitorr:** `delete-empty-shows: false` (ongoing shows stay in Sonarr), `exclude-favorited: true`, `leaving-soon: 14d`, `leaving-soon-dir` = `media-server-leaving-soon-dir` = `/data/media/leaving-soon`, `free-space-check-dir: /data`, exclusion tag `janitorr_keep`. Expirations: movies `100: 90d, 20: 60d, 10: 30d, 5: 15d`; seasons `100: 120d, 20: 60d, 10: 30d, 5: 15d`. Tag-based and episode deletion disabled. janitorr-stats enabled, Jellystat/Streamystats disabled.
- **qbit_manage:** `root_dir: /data/torrents`; nohardlinks categories `tv`, `movies` only; noHL torrents removed after 7 days seeding (10080 min); orphan exclusions include `/data/torrents/incomplete/**`, `/data/torrents/music/**`; recycle bin on, emptied after 7 days.
- **Hostnames:** `bazarr.koutoulastha.dev` only (LAN, `traefik-gateway` in `default`). janitorr, janitorr-stats, qbit-manage get no route.
- **Commit trailer:** every commit message ends with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

1. **Janitorr unmonitors a whole ongoing series** after deleting its last season, so the next season never downloads. Pinned by the `test_janitorr` assertion on `delete-empty-shows: false` and Task 7 Step 3's Sonarr check after the first real deletion.
2. **Free-space % read from the wrong number** (NFS reports the pool, not the 2 TiB quota) makes the `20/10/5` keys fire too early or never. Pinned by Task 6 Step 4 (`df -h /data` inside janitorr must show ~2.0T size).
3. **qbit_manage removes things it must not**: music torrents, incomplete downloads, torrents still linked into the library. Pinned by `test_qbit_manage` assertions on nohardlinks categories, orphan excludes, and the share-limit group's tag filter, plus Task 6's dry-run log review.
4. **A Cilium policy silently blocks a new path**: kubelet tcp probes to janitorr-stats, qbit_manage → qBittorrent 8080. Pinned by CNP assertions in `test_janitorr_stats` and `test_qbittorrent`, and Task 6 Step 3.
5. **A viewer can't see Leaving Soon** (no access to the Leaving Soon libraries). Pinned by the README "adding a viewer" step (Task 5) and Task 6 Step 5 (log in as a non-admin test user and see the library).

---

### Task 1: Branch and spec

**Files:**
- Add: `docs/superpowers/specs/2026-12-19-media-subtitles-cleanup-design.md` (already staged on `main`)
- Add: `docs/superpowers/plans/2026-12-19-media-subtitles-cleanup.md`

- [ ] **Step 1:** `git switch -c feat/media-subtitles-cleanup` (the staged spec comes along).
- [ ] **Step 2:** `git add docs/superpowers/plans/2026-12-19-media-subtitles-cleanup.md && git commit -m "docs: media subtitles and cleanup design and plan"` (+ trailer). Expected: `git status --short` empty.

---

### Task 2: Bazarr

**Files:**
- Create: `apps/media/bazarr/application.yaml`, `apps/media/bazarr/values.yaml`, `apps/media/bazarr/networkpolicy.yaml`
- Modify: `apps/media/tests/render-test.sh` (add `test_bazarr`)

**Interfaces:**
- Produces: Service `bazarr` port 6767; pod label `app.kubernetes.io/name: bazarr`.

- [ ] **Step 1: Write the failing test** — add to `render-test.sh`:

```bash
test_bazarr() {
  local f; f=$(render bazarr)
  local dep='select(.kind == "Deployment")'
  local a='.spec.template.spec.containers[] | select(.name == "app")'
  common_checks bazarr "$f" 6767 app
  eq "bazarr: read-only root"        "$f" "$dep | $a | .securityContext.readOnlyRootFilesystem" "true"
  eq "bazarr: /data is media-data"   "$f" "$dep | .spec.template.spec.volumes[] | select(.name == \"data\") | .persistentVolumeClaim.claimName" "media-data"
  eq "bazarr: /data mounted whole"   "$f" "$dep | $a | .volumeMounts[] | select(.mountPath == \"/data\") | has(\"subPath\")" "false"
  eq "bazarr: config 1Gi"            "$f" 'select(.kind == "PersistentVolumeClaim") | .spec.resources.requests.storage' "1Gi"
  local np="$MEDIA/bazarr/networkpolicy.yaml"
  eq "bazarr CNP: selects bazarr"    "$np" '.spec.endpointSelector.matchLabels["app.kubernetes.io/name"]' "bazarr"
  eq "bazarr CNP: no world entity"   "$np" '[.spec.egress[] | select(has("toEntities"))] | length' "0"
  eq "bazarr CNP: internet excludes LAN" "$np" '.spec.egress[] | select(has("toCIDRSet")) | .toCIDRSet[0].except | sort | join(",")' "10.0.0.0/8,172.16.0.0/12,192.168.0.0/16"
  eq "bazarr CNP: internet is 443 only"  "$np" '.spec.egress[] | select(has("toCIDRSet")) | .toPorts[0].ports[0].port + "/" + .toPorts[0].ports[0].protocol' "443/TCP"
  eq "bazarr CNP: in-cluster egress" "$np" '[.spec.egress[].toEndpoints[]?.matchLabels | (.["k8s-app"] // .["app.kubernetes.io/name"])] | sort | join(",")' "kube-dns,radarr,sonarr"
}
```

- [ ] **Step 2:** `devbox run -- bash apps/media/tests/render-test.sh bazarr` → FAIL (no `apps/media/bazarr/application.yaml`).
- [ ] **Step 3: Implement.**
  - `application.yaml`: copy radarr's, `radarr` → `bazarr` everywhere.
  - `values.yaml`: radarr's shape. Image: `ghcr.io/home-operations/bazarr` if that repo exists (check with `docker buildx imagetools inspect`), else `lscr.io/linuxserver/bazarr` (then drop readOnlyRootFilesystem only if it fails to start, and change the test). No env/envFrom (Bazarr auth is set in its UI). Probes: `httpGet /api/system/ping` on 6767 if it returns 200 unauthenticated per Bazarr docs, else `tcpSocket: {port: 6767}`. Port 6767; route `bazarr.koutoulastha.dev`; config PVC 1Gi `truenas-iscsi` with the Prune=false,Delete=false annotation; `data` = `media-data` at `/data`; `tmp` emptyDir. Header comment like radarr's.
  - `networkpolicy.yaml`: navidrome's CIDR-based internet rule (0.0.0.0/0 except the three RFC1918 ranges, TCP 443) + DNS rule + sonarr 8989 + radarr 7878. Egress only; comment why direct internet (subtitle fetches reveal nothing about torrents).
- [ ] **Step 4:** `devbox run -- bash apps/media/tests/render-test.sh` → `all assertions passed`.
- [ ] **Step 5:** commit `feat(media): add Bazarr for subtitles`.

---

### Task 3: janitorr-stats and Janitorr

One task: they share the Jellyfin secret and only make sense together.

**Files:**
- Create: `apps/media/janitorr-stats/{application.yaml,values.yaml,networkpolicy.yaml}`
- Create: `apps/media/janitorr/{application.yaml,values.yaml,networkpolicy.yaml,sealed-secret.yaml}`
- Modify: `apps/media/tests/render-test.sh` (add `test_janitorr_stats`, `test_janitorr`; make the discovery loop **and** the run loop call `test_${name//-/_}`, so dir `janitorr-stats` → `test_janitorr_stats` and, in Task 4, `qbit-manage` → `test_qbit_manage`, both with and without explicit arguments)

**Interfaces:**
- Consumes: Services `sonarr:8989`, `radarr:7878`, `jellyfin:8096`; secret keys `sonarr-secret/SONARR__AUTH__APIKEY`, `radarr-secret/RADARR__AUTH__APIKEY`.
- Produces: Secret `janitorr-secret` with keys `JELLYFIN_API_KEY`, `JELLYFIN_PASSWORD`; Service `janitorr-stats:8080`; pod labels `app.kubernetes.io/name: janitorr` / `janitorr-stats`.

- [ ] **Step 1: Write the failing tests:**

```bash
test_janitorr_stats() {
  local f; f=$(render janitorr-stats)
  local dep='select(.kind == "Deployment")'
  local a='.spec.template.spec.containers[] | select(.name == "app")'
  eq "jstats: Recreate"            "$f" "$dep | .spec.strategy.type" "Recreate"
  eq "jstats: runs as 568"         "$f" "$dep | $a | .securityContext.runAsUser" "568"
  eq "jstats: no HTTPRoute"        "$f" 'select(.kind == "HTTPRoute") | .kind' ""
  eq "jstats: Service port"        "$f" 'select(.kind == "Service") | .spec.ports[0].port' "8080"
  eq "jstats: sqlite on /db"       "$f" "$dep | $a | .env[] | select(.name == \"QUARKUS_DATASOURCE_JDBC_URL\") | .value" "jdbc:sqlite:/db/janitorr-stats.db"
  eq "jstats: jellyfin url"        "$f" "$dep | $a | .env[] | select(.name == \"JELLYFIN_BASE_URL\") | .value" "http://jellyfin:8096"
  eq "jstats: api key from secret" "$f" "$dep | $a | .env[] | select(.name == \"JELLYFIN_API_KEY\") | .valueFrom.secretKeyRef.name" "janitorr-secret"
  eq "jstats: db PVC never pruned" "$f" 'select(.kind == "PersistentVolumeClaim") | .metadata.annotations["argocd.argoproj.io/sync-options"]' "Prune=false,Delete=false"
  eq "jstats: no media-data"       "$f" "$dep | .spec.template.spec.volumes[] | select(.persistentVolumeClaim.claimName == \"media-data\") | .name" ""
  local np="$MEDIA/janitorr-stats/networkpolicy.yaml"
  eq "jstats CNP: ingress only janitorr" "$np" '[.spec.ingress[].fromEndpoints[]?.matchLabels["app.kubernetes.io/name"]] | join(",")' "janitorr"
  eq "jstats CNP: kubelet probes"  "$np" '.spec.ingress[] | select(has("fromEntities")) | .fromEntities[0]' "host"
  eq "jstats CNP: egress dns+jellyfin" "$np" '[.spec.egress[].toEndpoints[0].matchLabels | (.["k8s-app"] // .["app.kubernetes.io/name"])] | sort | join(",")' "jellyfin,kube-dns"
}

test_janitorr() {
  local f; f=$(render janitorr)
  local dep='select(.kind == "Deployment")'
  local a='.spec.template.spec.containers[] | select(.name == "app")'
  local cfg='select(.kind == "ConfigMap") | .data["application.yml"] | from_yaml'
  eq "janitorr: Recreate"          "$f" "$dep | .spec.strategy.type" "Recreate"
  eq "janitorr: runs as 568"       "$f" "$dep | $a | .securityContext.runAsUser" "568"
  eq "janitorr: no Service"        "$f" 'select(.kind == "Service") | .kind' ""
  eq "janitorr: no HTTPRoute"      "$f" 'select(.kind == "HTTPRoute") | .kind' ""
  eq "janitorr: /data is media-data" "$f" "$dep | .spec.template.spec.volumes[] | select(.name == \"data\") | .persistentVolumeClaim.claimName" "media-data"
  eq "janitorr: config mounted"    "$f" "$dep | $a | .volumeMounts[] | select(.mountPath == \"/config/application.yml\") | .subPath" "application.yml"
  eq "janitorr: sonarr key reused" "$f" "$dep | $a | .env[] | select(.valueFrom.secretKeyRef.key == \"SONARR__AUTH__APIKEY\") | .valueFrom.secretKeyRef.name" "sonarr-secret"
  eq "janitorr: radarr key reused" "$f" "$dep | $a | .env[] | select(.valueFrom.secretKeyRef.key == \"RADARR__AUTH__APIKEY\") | .valueFrom.secretKeyRef.name" "radarr-secret"
  eq "cfg: dry-run"                "$f" "$cfg | .application.dry-run" "true"
  eq "cfg: keep ongoing shows"     "$f" "$cfg | .clients.sonarr.delete-empty-shows" "false"
  eq "cfg: favourites protect"     "$f" "$cfg | .clients.jellyfin.exclude-favorited" "true"   # adjust path to where v2.2.2's template puts it
  eq "cfg: leaving soon 14d"       "$f" "$cfg | .application.leaving-soon" "14d"
  eq "cfg: leaving-soon dir"       "$f" "$cfg | .file-system.leaving-soon-dir" "/data/media/leaving-soon"
  eq "cfg: free space on /data"    "$f" "$cfg | .file-system.free-space-check-dir" "/data"
  eq "cfg: movie expirations"      "$f" "$cfg | .application.media-deletion.movie-expiration | to_entries | map(.key + \"=\" + .value) | join(\",\")" "5=15d,10=30d,20=60d,100=90d"
  eq "cfg: season expirations"     "$f" "$cfg | .application.media-deletion.season-expiration | to_entries | map(.key + \"=\" + .value) | join(\",\")" "5=15d,10=30d,20=60d,100=120d"
  eq "cfg: tag deletion off"       "$f" "$cfg | .application.tag-based-deletion.enabled" "false"
  eq "cfg: episode deletion off"   "$f" "$cfg | .application.episode-deletion.enabled" "false"
  eq "cfg: janitorr-stats on"      "$f" "$cfg | .clients.janitorr-stats.enabled" "true"
  eq "cfg: jellystat off"          "$f" "$cfg | .clients.jellystat.enabled" "false"
  local np="$MEDIA/janitorr/networkpolicy.yaml"
  eq "janitorr CNP: egress set"    "$np" '[.spec.egress[].toEndpoints[0].matchLabels | (.["k8s-app"] // .["app.kubernetes.io/name"])] | sort | join(",")' "janitorr-stats,jellyfin,kube-dns,radarr,sonarr"
  eq "janitorr CNP: no internet"   "$np" '[.spec.egress[] | select(has("toEntities") or has("toCIDR") or has("toCIDRSet") or has("toFQDNs"))] | length' "0"
}
```

(The config key paths above follow the develop-branch template. In Step 3, take the **v2.2.2** `application-template.yml` as the base; if a key sits at a different path there, move the assertion to that path — the asserted *value* must not change.)

- [ ] **Step 2:** run the render test → FAIL (apps don't exist).
- [ ] **Step 3: Implement janitorr-stats.** `application.yaml` from radarr's. `values.yaml`: image `ghcr.io/schaka/janitorr-stats:<v0.2.x release tag>-sqlite` if per-release tags exist, else `stable-sqlite` pinned by digest (comment that Renovate can only follow the digest). Env per the test. Persistence: `db` 1Gi `truenas-iscsi` at `/db` with the never-prune annotation; `tmp` emptyDir. Probes `tcpSocket: {port: 8080}` (no documented health endpoint). Memory limit 256Mi. Service `app` port 8080, no route. `networkpolicy.yaml`: ingress from janitorr on 8080 + `fromEntities: [host]`; egress DNS + jellyfin 8096. Comment: the API has no auth, hence ingress-locked.
- [ ] **Step 4: Implement Janitorr.**
  - `values.yaml`: image `ghcr.io/schaka/janitorr:<v2.2.2 jvm tag>` pinned by digest; no service, no route, no probes (no documented port; comment why). Resources: requests 128Mi, limit 384Mi. `readOnlyRootFilesystem: true` with `tmp` emptyDir at `/tmp` and `logs` emptyDir at `/logs`. `data` = `media-data` at `/data`. `configMaps.config.data["application.yml"]` = v2.2.2 template with the Global Constraints values, URLs `http://sonarr:8989`, `http://radarr:7878`, `http://jellyfin:8096`, `http://janitorr-stats:8080`, Jellyfin username `janitorr`, `validate-seeding: true`, `file-system.access: true`, Radarr `only-delete-files: false`, `exclusion-tags: [janitorr_keep]`, every notification/Jellyseerr/Emby/Bazarr client disabled. Secrets **not** in the file: env with Spring relaxed binding names for `clients.sonarr.api-key`, `clients.radarr.api-key`, `clients.jellyfin.api-key`, `clients.jellyfin.password` (e.g. `CLIENTS_SONARR_APIKEY`), via `secretKeyRef`. Mount the ConfigMap at `/config/application.yml` with `subPath`.
  - `networkpolicy.yaml`: egress DNS, sonarr 8989, radarr 7878, jellyfin 8096, janitorr-stats 8080.
- [ ] **Step 5 (user): create the Jellyfin user and API key, seal the secret.** In Jellyfin: *Dashboard → Users → +*: `janitorr`, administrator, strong password. *Dashboard → API Keys → +*: `janitorr`. Then:

```bash
read -rs JF_PASS; read -rs JF_KEY
kubectl create secret generic janitorr-secret --namespace media \
  --from-literal=JELLYFIN_PASSWORD="$JF_PASS" --from-literal=JELLYFIN_API_KEY="$JF_KEY" \
  --dry-run=client -o yaml | kubeseal --format yaml > apps/media/janitorr/sealed-secret.yaml
unset JF_PASS JF_KEY
```

Agent verifies: `devbox run -- yq '.kind + " " + .metadata.name + " " + (.spec.encryptedData | keys | join(","))' apps/media/janitorr/sealed-secret.yaml` → `SealedSecret janitorr-secret JELLYFIN_API_KEY,JELLYFIN_PASSWORD`.
- [ ] **Step 6:** all render tests → `all assertions passed`.
- [ ] **Step 7:** commit `feat(media): add Janitorr and janitorr-stats (dry-run)`.

---

### Task 4: qbit_manage and the qBittorrent ingress

**Files:**
- Create: `apps/media/qbit-manage/{application.yaml,values.yaml,networkpolicy.yaml,sealed-secret.yaml}`
- Modify: `apps/media/qbittorrent/networkpolicy.yaml` (8080 ingress `values` list + header comment)
- Modify: `apps/media/tests/render-test.sh` (`test_qbit_manage`; update `test_qbittorrent`'s "web UI from the *arrs" expected value)

**Interfaces:**
- Consumes: Service `qbittorrent:8080`; the qBittorrent WebUI username/password (the user knows them).
- Produces: Secret `qbit-manage-secret` keys `QBT_USERNAME`, `QBT_PASSWORD`; pod label `app.kubernetes.io/name: qbit-manage`.

- [ ] **Step 1: Write the failing tests.** In `test_qbittorrent` change the expected value of `"CNP: web UI from the *arrs"` to `"lidarr,qbit-manage,radarr,sonarr"`. Add:

```bash
test_qbit_manage() {
  local f; f=$(render qbit-manage)
  local dep='select(.kind == "Deployment")'
  local a='.spec.template.spec.containers[] | select(.name == "app")'
  local env="$dep | $a | .env[]"
  local cfg='select(.kind == "ConfigMap") | .data["config.yml"] | from_yaml'
  eq "qbm: Recreate"               "$f" "$dep | .spec.strategy.type" "Recreate"
  eq "qbm: runs as 568"            "$f" "$dep | $a | .securityContext.runAsUser" "568"
  eq "qbm: no Service route"       "$f" 'select(.kind == "HTTPRoute") | .kind' ""
  eq "qbm: dry run"                "$f" "$env | select(.name == \"QBT_DRY_RUN\") | .value" "true"
  eq "qbm: scheduler, not one-shot" "$f" "$env | select(.name == \"QBT_RUN\") | .value" "false"
  eq "qbm: every 60 min"           "$f" "$env | select(.name == \"QBT_SCHEDULE\") | .value" "60"
  eq "qbm: /data is media-data"    "$f" "$dep | .spec.template.spec.volumes[] | select(.name == \"data\") | .persistentVolumeClaim.claimName" "media-data"
  eq "qbm: creds from secret"      "$f" "$dep | $a | .envFrom[0].secretRef.name" "qbit-manage-secret"
  eq "cfg: host"                   "$f" "$cfg | .qbt.host" "qbittorrent:8080"
  eq "cfg: root dir"               "$f" "$cfg | .directory.root_dir" "/data/torrents"
  eq "cfg: noHL categories"        "$f" "$cfg | .nohardlinks | keys | sort | join(\",\")" "movies,tv"
  contains "cfg: orphan skips incomplete" "$f" "$cfg | .orphaned.exclude_patterns" "/data/torrents/incomplete/**"
  contains "cfg: orphan skips music"      "$f" "$cfg | .orphaned.exclude_patterns" "/data/torrents/music/**"
  eq "cfg: recycle bin on"         "$f" "$cfg | .recyclebin.enabled" "true"
  eq "cfg: recycle 7 days"         "$f" "$cfg | .recyclebin.empty_after_x_days" "7"
  eq "cfg: noHL group tag"         "$f" "$cfg | .share_limits[] | select(.cleanup == true) | .include_all_tags | join(\",\")" "noHL"
  eq "cfg: noHL group seed time"   "$f" "$cfg | .share_limits[] | select(.cleanup == true) | .max_seeding_time" "10080"
  eq "cfg: only one cleanup group" "$f" "[$cfg | .share_limits[] | select(.cleanup == true)] | length" "1"
  local np="$MEDIA/qbit-manage/networkpolicy.yaml"
  eq "qbm CNP: egress dns+qbt"     "$np" '[.spec.egress[].toEndpoints[0].matchLabels | (.["k8s-app"] // .["app.kubernetes.io/name"])] | sort | join(",")' "kube-dns,qbittorrent"
  eq "qbm CNP: qbt port 8080"      "$np" '.spec.egress[] | select(.toEndpoints[0].matchLabels["app.kubernetes.io/name"] == "qbittorrent") | .toPorts[0].ports[0].port' "8080"
}
```

- [ ] **Step 2:** run → FAIL (`test_qbittorrent` expected value and missing app).
- [ ] **Step 3: Implement.**
  - Base `config.yml` on `config/config.yml.sample` **at the pinned release tag**; keep only sections needed for: `qbt` (host per test, `user: !ENV QBT_USERNAME`, `pass: !ENV QBT_PASSWORD`), `settings` (`nohardlinks_tag: noHL`), `directory` (root_dir; `recycle_bin: /data/torrents/.RecycleBin`; `orphaned_dir: /data/torrents/orphaned_data`), `cat` (`tv: /data/torrents/tv`, `movies: /data/torrents/movies`, `music: /data/torrents/music`), `nohardlinks` (tv, movies), `share_limits` (one group `noHL`: priority 1, `include_all_tags: [noHL]`, `categories: [tv, movies]`, `max_seeding_time: 10080`, `cleanup: true`; no `share_limit_action`), `recyclebin`, `orphaned` (`empty_after_x_days: 7`, `min_file_age_minutes: 1440`, exclude patterns incl. incomplete, music, `.RecycleBin/**`, `orphaned_data/**`, `**/*.!qB`). Commands: env `QBT_TAG_NOHARDLINKS=true`, `QBT_SHARE_LIMITS=true`, `QBT_REM_ORPHANED=true`, everything else off. Note in a comment that a private tracker later gets its own higher-priority group.
  - `values.yaml`: image `ghcr.io/stuffanthings/qbit_manage:<latest release tag>` pinned. qbit_manage may rewrite `config.yml` and writes logs under `/config`, so: `config` emptyDir at `/config`, an initContainer (same image or busybox 1.37 pinned) copying the ConfigMap file into it. Env per test + `QBT_CONFIG_DIR=/config`. No probes (web server off; comment). Memory limit 256Mi.
  - `networkpolicy.yaml`: egress DNS + qbittorrent 8080.
  - qBittorrent CNP: add `qbit-manage` to the 8080 `matchExpressions` values; update the header comment line for 8080.
- [ ] **Step 4 (user): seal the qBittorrent credentials.**

```bash
read -r QBT_USER; read -rs QBT_PASS
kubectl create secret generic qbit-manage-secret --namespace media \
  --from-literal=QBT_USERNAME="$QBT_USER" --from-literal=QBT_PASSWORD="$QBT_PASS" \
  --dry-run=client -o yaml | kubeseal --format yaml > apps/media/qbit-manage/sealed-secret.yaml
unset QBT_USER QBT_PASS
```

Agent verifies: yq on the file → `SealedSecret qbit-manage-secret QBT_PASSWORD,QBT_USERNAME`.
- [ ] **Step 5:** all render tests → `all assertions passed`.
- [ ] **Step 6:** commit `feat(media): add qbit_manage (dry-run) and allow it into qBittorrent`.

---

### Task 5: README

**Files:** Modify `apps/media/README.md`

- [ ] **Step 1:** Intro + app table rows: Bazarr (`bazarr.koutoulastha.dev`, `bazarr.media.svc:6767`), Janitorr (—, no service), janitorr-stats (—, `janitorr-stats.media.svc:8080`, no auth), qbit_manage (—, no service).
- [ ] **Step 2:** Replace "Registering (no app-of-apps)" with: the root app-of-apps syncs every `application*.yaml` on merge; `media-storage` must still exist first (it owns the namespace).
- [ ] **Step 3:** "Things that live outside git": Jellyfin user `janitorr` (admin) + API key `janitorr` (in `janitorr-secret`); Bazarr providers/languages/auth (its config DB).
- [ ] **Step 4:** Operations: **Keeping something** (favourite it in Jellyfin, or tag `janitorr_keep` in Sonarr/Radarr); **Adding a viewer** (grant access to all libraries, or Leaving Soon is invisible to them); **Turning off dry-run** (one PR per app: `application.dry-run` / `QBT_DRY_RUN`); **Recycle bin** `/data/torrents/.RecycleBin` (7 days) and orphans in `/data/torrents/orphaned_data`; **Private tracker** (add a higher-priority share-limit group); **Backups** add `/data/backups/bazarr`; leak test reminder after the qBittorrent CNP change; music-directories block gains `/data/backups/bazarr` and `/data/media/leaving-soon`.
- [ ] **Step 5:** render tests pass (sanity), commit `docs(media): README for Bazarr, Janitorr, qbit_manage`.

---

### Task 6: PR, deploy, verify (dry-run)

- [ ] **Step 1 (user, before merge): directories** — run the README's mkdirs pod with `mkdir -p /data/backups/bazarr /data/media/leaving-soon`. Expected `568:568` on both.
- [ ] **Step 2:** push, open PR (body ends with the Claude Code line). User merges.
- [ ] **Step 3 (user): health and paths.**

```bash
kubectl -n argocd get app bazarr janitorr janitorr-stats qbit-manage qbittorrent   # Synced Healthy
kubectl -n media get pods -l 'app.kubernetes.io/name in (bazarr,janitorr,janitorr-stats,qbit-manage)'
kubectl -n media logs deploy/qbit-manage --tail=100        # connected to qBittorrent, "DRY-RUN" lines, no auth errors
kubectl -n media logs deploy/janitorr-stats --tail=50      # polling Jellyfin, no 401
kubectl -n media logs deploy/janitorr --tail=200           # dry-run, sonarr/radarr/jellyfin connected
kubectl -n media run cnp-test --rm -i --restart=Never --image=busybox:1.37 \
  --labels=app.kubernetes.io/name=qbittorrent -- sh -c 'wget -T 5 -qO- http://1.1.1.1 >/dev/null 2>&1 && echo LEAK || echo DROPPED'   # DROPPED
```

- [ ] **Step 4 (user): free-space reading.** `kubectl -n media exec deploy/janitorr -- df -h /data` → size ≈ 2.0T. If it shows the pool size, stop: the `20/10/5` keys must be revisited before dry-run is turned off.
- [ ] **Step 5 (user): Leaving Soon visible.** Jellyfin home shows the Leaving Soon libraries (they appear even in dry-run, possibly empty). Log in as a non-admin user with all-library access and confirm they see them.
- [ ] **Step 6 (user): Bazarr setup.** UI: Forms auth; Sonarr `http://sonarr:8989` + Radarr `http://radarr:7878` with their API keys (`kubectl -n media get secret sonarr-secret -o jsonpath='{.data.SONARR__AUTH__APIKEY}' | base64 -d`); languages and providers; backups folder `/data/backups/bazarr`. Search one episode's subtitles; Jellyfin shows the subtitle track.

---

### Task 7: Turn off dry-run (after ~1 week of logs)

- [ ] **Step 1:** Review with the user a week of `janitorr` and `qbit-manage` dry-run logs: nothing in music, incomplete, or still-hardlinked torrents; Janitorr's candidates are what the ages predict.
- [ ] **Step 2:** qbit_manage's dry-run never applies `noHL`, so its share limits preview nothing (final review, 2026-12-20). PR 1a: `QBT_DRY_RUN: "false"` **and** `QBT_SHARE_LIMITS: "false"` — tag only; user checks the `noHL` torrents in qBittorrent's UI are all expected. PR 1b: `QBT_SHARE_LIMITS: "true"`. Update `test_qbit_manage` expectations each time. Next day check the recycle bin contents look right.
- [ ] **Step 3:** PR 2: Janitorr `dry-run: false` (update `test_janitorr`). After its first real season deletion, **user checks in Sonarr** that the series is still monitored; "monitor new seasons" will read **All** (Janitorr's series update resets it — fine for this goal). If Janitorr unmonitored the series, revert to dry-run and raise it.
