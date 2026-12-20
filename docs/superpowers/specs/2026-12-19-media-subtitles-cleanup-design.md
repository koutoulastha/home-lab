# Media stack: subtitles and library cleanup — design

Date: 2026-12-19. Extends `2026-09-30-media-stack-design.md`.

## Intent

Two gaps in the media stack (`apps/media`):

1. **Subtitles.** Episodes and movies arrive without subtitles; they should be
   fetched automatically and show up in Jellyfin.
2. **Cleanup.** Watched and old series/movies should leave the library on
   their own, and the disk space they used must actually come back.

Viewers: today only the owner; 1–2 more Jellyfin users soon. Cleanup must
give them a visible warning before something disappears and a way to keep it.

### Why "cleanup" needs three pieces

Imports are hardlinks (`/data/torrents/...` and `/data/media/...` are the
same blocks on one NFS filesystem). Consequences, verified against the
existing design:

- The library cannot hold two copies of an episode through normal operation:
  Jellyfin sees only `/data/media`, and Sonarr keeps one file per episode,
  deleting the old one on upgrade.
- The real "duplicates" are **torrents whose library link is gone** — left
  behind by Sonarr/Radarr upgrades, and by any deletion from the library.
  They keep seeding, use space, and are invisible in Jellyfin.
- So deleting from the library frees **nothing** until the torrent is removed
  too. Library cleanup (Janitorr) and torrent cleanup (qbit_manage) are one
  feature; shipping one without the other is a failure.

## Goals

- Bazarr fetches subtitles for everything Sonarr and Radarr manage.
- Janitorr deletes seasons/movies by age, where age counts from the **last
  watch by any user** (via janitorr-stats) or, if never watched, from the
  download; with a 14-day "Leaving Soon" collection on the Jellyfin home
  screen first.
- A Jellyfin favourite (by any user) protects an item.
- **Ongoing shows stay in Sonarr**: only the expired seasons' files go; the
  series stays monitored and new episodes/seasons keep arriving (owner,
  2026-12-19).
- qbit_manage removes torrents with no library hardlink after a minimum
  seeding period, and orphaned files in `/data/torrents`.
- Same conventions as the existing apps: ArgoCD Application per app,
  bjw-s app-template, uid/gid 568, sealed secrets, Cilium policies, render
  tests.

## Non-goals

- Lidarr/music cleanup (Janitorr covers Sonarr/Radarr only; music stays manual).
- Per-episode "delete right after watching" (Janitorr works on seasons and
  movies; the Jellyfin Media Cleaner plugin does per-episode but bypasses
  Sonarr — rejected, see Approaches).
- A request app (Jellyseerr), Jellystat dashboards, Bazarr for Lidarr.
- Remote (Pangolin) access to any of the new apps. LAN only.

## Anti-goals (failure even if it "works")

- Deleting something the owner or a viewer was about to watch without it
  first appearing in Leaving Soon.
- Sonarr/Radarr re-downloading what was just cleaned up (deletion must go
  through the *arr APIs, which unmonitor).
- Any new path for traffic of the torrent pod to leave outside the VPN, or a
  loosened qBittorrent network policy beyond the one new ingress source.
- Cleanup that hides files without freeing space.

## Constraints

- Shared NFS PVC `media/media-data` (TrueNAS dataset quota 2 TiB) mounted at
  `/data` in every app; same paths everywhere (no remote path mappings).
- Jellyfin mounts `/data/media` **read-only** at the same path — fine:
  Janitorr's Leaving Soon symlinks point at `/data/media/...`, which resolves
  identically inside Jellyfin.
- qBittorrent's `CiliumNetworkPolicy` restricts ingress on 8080 to Traefik +
  Sonarr/Radarr/Lidarr; qbit_manage must be added. Re-run the README's
  CNP leak test after that change.
- Prowlarr's proxy quirk (dotless hostnames) does not apply: none of the new
  apps uses gluetun.
- New apps deploy on merge (root app-of-apps). `apps/media/README.md`'s
  "Registering (no app-of-apps)" section is stale and gets rewritten.
- Renovate pins images by digest; new images follow the same pattern.

## Approaches considered

| | Approach | Trade-off | Verdict |
|---|---|---|---|
| A | **Janitorr** + janitorr-stats, with qbit_manage and Bazarr | Jellyfin-native, Leaving Soon collection, deletes via *arrs; needs a Jellyfin user with delete rights; age-based, not "on watch" | **Chosen** |
| B | Jellyfin Media Cleaner plugin, with qbit_manage and Bazarr | No new app; deletes behind Sonarr's back → re-downloads; no warning to other users | Rejected |
| C | Maintainerr | Plex-first; Jellyfin support could not be confirmed | Rejected |

Watch history for Janitorr:

| | Option | Trade-off | Verdict |
|---|---|---|---|
| 1 | **janitorr-stats** (SQLite) | Small, no database server; no backfill (history starts at deploy); pre-1.0 (v0.2.x, 6 stars) | **Chosen** |
| 2 | Jellystat | Mature, nice dashboard; needs Postgres (another CNPG cluster) | Rejected |

Losing watch history is non-fatal: items fall back to their grab date.

## Design

Four new directories under `apps/media/`, each with `application.yaml`
(copy of radarr's: app-template 5.4.0 + this repo for plain manifests),
`values.yaml`, and the manifests listed.

### Bazarr — `apps/media/bazarr/`

- Image: home-operations Bazarr image if it exists, else linuxserver; pinned
  by digest. Port 6767. Runs as 568, read-only root fs, like radarr.
- Volumes: `/config` 1Gi `truenas-iscsi` (Prune=false,Delete=false);
  `/data` = `media-data` (writes `.srt` next to the video); `/tmp` emptyDir.
- Route: `bazarr.koutoulastha.dev` via `traefik-gateway`.
- Wiring (in its UI, stored in its config DB): Sonarr `http://sonarr:8989`,
  Radarr `http://radarr:7878`, API keys from the existing sealed secrets.
  Providers and languages set in the UI. Auth: Forms.
- `networkpolicy.yaml` (egress only, like prowlarr's): DNS; sonarr 8989;
  radarr 7878; `world` TCP 443 (subtitle providers). Direct internet, not
  via gluetun — subtitle fetches reveal nothing about torrents.
- Backups: Bazarr's scheduled backups to `/data/backups/bazarr` (directory
  created first with the README's mkdirs pod pattern).

### janitorr-stats — `apps/media/janitorr-stats/`

- Image `ghcr.io/schaka/janitorr-stats:stable-sqlite` pinned by digest.
  Port 8080, **no auth** → no route.
- Config via env (Quarkus naming): `JELLYFIN_BASE_URL=http://jellyfin:8096`,
  `JELLYFIN_API_KEY` from `sealed-secret.yaml`, JDBC URL
  `jdbc:sqlite:/db/janitorr-stats.db` on a 1Gi `truenas-iscsi` PVC at `/db`
  (not `/data`, which is the media mount elsewhere — avoid confusion).
- Polls Jellyfin every 60s.
- `networkpolicy.yaml`: egress DNS + jellyfin 8096; **ingress** 8080 from
  janitorr only.

### Janitorr — `apps/media/janitorr/`

- Image `ghcr.io/schaka/janitorr:jvm-stable` pinned by digest. No port, no
  service, no route. Memory limit ~256–384Mi.
- Config `application.yml` from a ConfigMap at `/config/application.yml`;
  secrets via env (Spring relaxed binding) — Sonarr/Radarr API keys read with
  `secretKeyRef` from the existing `sonarr-secret` / `radarr-secret` (no
  copies), Jellyfin user password from its own `sealed-secret.yaml`.
- Volumes: `/data` = `media-data` (read-write; creates
  `/data/media/leaving-soon`); `/logs` emptyDir.
- Key settings:
  - `dry-run: true` for the first deploy (see Rollout).
  - `file-system.access: true`, `validate-seeding: false` (corrected
    2026-12-20 in final review: `true` skips deletion while the torrent copy
    exists, and qbit_manage removes the torrent only after the library file
    is gone — a deadlock; qbit_manage is the seeding guard),
    `free-space-check-dir: /data`, `leaving-soon-dir: /data/media/leaving-soon`
    (same path for Jellyfin, so `media-server-leaving-soon-dir` is equal).
  - `leaving-soon: 14d`, `leaving-soon-type: MOVIES_AND_TV`.
  - `clients.janitorr-stats.enabled: true`, url `http://janitorr-stats:8080`;
    Jellystat/Streamystats disabled.
  - `exclude-favorited: true` (any user's favourite protects).
  - Expirations (keys = free-disk %; a key of 100 makes an age always apply):
    - movies: `100: 90d`, `20: 60d`, `10: 30d`, `5: 15d`
    - seasons: `100: 120d`, `20: 60d`, `10: 30d`, `5: 15d`
  - `exclusion-tags: [janitorr_keep]` — tag a series/movie in Sonarr/Radarr
    to protect it permanently.
  - Tag-based and episode deletion: disabled.
  - Sonarr `delete-empty-shows: false` — a series whose every season expired
    stays in Sonarr, so an ongoing show still grabs its next season (owner's
    decision). Ended shows also remain as empty entries; accepted clutter.
    Builder must verify in dry-run/first run that Janitorr unmonitors only
    the deleted season and leaves the series monitored with new seasons
    monitored; if it unmonitors the series, that is a blocker.
  - Radarr `only-delete-files: false` (removes the movie). Safe: there are
    no import lists in Sonarr or Radarr (owner, 2026-12-19), so nothing
    re-adds a removed movie. If import lists are ever added, switch to
    files-only + unmonitor.
- Jellyfin: a dedicated user `janitorr`, **administrator** (Leaving Soon is a
  set of Jellyfin libraries Janitorr creates over the API, which needs admin;
  delete rights alone are not enough). Password in `sealed-secret.yaml`.
  Every viewer must have access to all libraries (or at least the Leaving
  Soon ones) or they will not see the warning — README step when adding a
  user. Created by hand; documented in README "Things that live outside git".
- `networkpolicy.yaml`: egress DNS, sonarr 8989, radarr 7878, jellyfin 8096,
  janitorr-stats 8080. No internet.

### qbit_manage — `apps/media/qbit-manage/`

- Image `ghcr.io/stuffanthings/qbit_manage` (release tag, not `latest`),
  pinned by digest. Long-running scheduler: `QBT_SCHEDULE=60` (minutes),
  `QBT_RUN=false`. Web UI off.
- Config `config.yml` from a ConfigMap; qBittorrent credentials via
  `!ENV` from `sealed-secret.yaml`. qbit_manage expects a writable
  `/config` (logs) → ConfigMap mounted as a file into an emptyDir or small
  PVC (builder's call).
- `/data` = `media-data` (needs `/data/torrents` at the same path as
  qBittorrent and sight of `/data/media` to count hardlinks).
- Commands: `tag_nohardlinks`, `share_limits`, `rem_orphaned`,
  `skip_cleanup: false`; **`dry_run: true`** for the first deploy.
- `root_dir: /data/torrents`; nohardlinks for categories `tv` and `movies`
  (not `music` — Lidarr is out of scope; its torrents stay untouched).
- Share limit group for tag `noHL`: remove torrent + data once it has
  seeded **7 days in total** (qbit_manage counts seeding time since
  completion, not since the link was lost — a long-seeding torrent goes
  within the hour after its library file is deleted; the 7-day recycle bin
  is the safety net) (`max_seeding_time`; ratio limit as
  the docs require for `min_seeding_time`, builder to verify the valid
  combination by dry run). Torrents that still have a hardlink are never
  touched by this group.
- Orphans: `min_file_age_minutes` ≥ 1440, keep `max_orphaned_files_to_delete`
  safeguard at its default; exclude `/data/torrents/incomplete/**` **and
  `/data/torrents/music/**`** (orphan scan covers all of `root_dir`, not just
  the nohardlinks categories; music is out of scope).
- All library and torrent content came through Sonarr/Radarr/Lidarr (owner,
  2026-12-19): no hand-copied media, so no pre-cleanup tagging pass needed.
- Private trackers: none today, possibly later. Then add a higher-priority
  share-limit group for that tracker's tag with its required seed time; the
  7-day group stays for public trackers.
- Recycle bin on, emptied after 7 days — a safety net for the first weeks.
- `networkpolicy.yaml`: egress DNS + qbittorrent 8080. **Plus** add
  `qbit-manage` to the 8080 ingress list in
  `apps/media/qbittorrent/networkpolicy.yaml`.

### Shared changes

- `apps/media/tests/render-test.sh`: a `test_<app>` per new app (common
  checks where they apply — janitorr and janitorr-stats have no route/PVC
  pattern identical to the others, so use the subset that fits).
- `apps/media/README.md`: table rows for the new apps; rewrite the
  registering section (app-of-apps); new "Things outside git" entries
  (Jellyfin `janitorr` user + API key, Bazarr providers/languages);
  operations entries: how to keep something (favourite / `janitorr_keep`
  tag), how to turn off dry-run, where the recycle bin is.
- Renovate: add the new images to the media grouping if one applies.

## Rollout

1. Merge with both Janitorr and qbit_manage in **dry-run**. Bazarr live.
2. Check the free-space number Janitorr sees for `/data` matches the 2 TiB
   quota (`kubectl -n media exec deploy/janitorr -- df -h /data`). If NFS
   reports the pool size instead, the free-% keys are wrong and must be
   reconsidered (only the `100:` keys would then be meaningful).
3. Read a week of logs: what Janitorr would delete, what qbit_manage would
   remove. Confirm Leaving Soon appears in Jellyfin (it does even in dry-run).
4. Turn dry-run off, one app at a time, via PR.

## Left to the builder

- Exact image repos/tags/digests; Spring/Quarkus env var names for the
  secret-backed keys; whether Janitorr exposes a health endpoint for probes
  (else no probes, or an exec probe).
- The valid share_limits key combination for "noHL for 7 days → remove",
  verified by dry run.
- How janitorr-stats aggregates multiple users is undocumented; assume
  "latest watch by anyone" and verify in dry-run output.

## Settled by the owner (2026-12-19)

- Ongoing shows stay in Sonarr, files only deleted (above).
- Only Sonarr/Radarr(/Lidarr) content; no import lists; public trackers only
  for now.

## Calls made in this doc (owner to check)

- Expiration ages: movies 90d / seasons 120d when space is fine, tightening
  as free space drops. Tunable in the ConfigMap later.
- 7 days of seeding before a torrent with no library link is removed.
- Bazarr subtitle languages/providers: set in Bazarr's UI at setup (stored in
  its config DB, not git), so they don't affect the build.
- Bazarr gets direct internet (HTTPS), not via the VPN.
- Both cleaners start in dry-run; turned off one at a time by PR.
