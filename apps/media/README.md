# Media stack

qBittorrent downloads over Proton VPN; Prowlarr, Sonarr, Radarr and Lidarr
drive it; Jellyfin serves the library and Navidrome the music. Bazarr adds
subtitles; Janitorr (with janitorr-stats for watch history) and qbit_manage
clean up watched/old media and the torrents left behind. Design:
`docs/superpowers/specs/2026-09-30-media-stack-design.md`, music:
`docs/superpowers/specs/2026-10-11-music-stack-design.md`, subtitles and
cleanup: `docs/superpowers/specs/2026-12-19-media-subtitles-cleanup-design.md`.

| App | Application | LAN URL | In-cluster |
|---|---|---|---|
| (storage) | `media-storage` | — | PVC `media/media-data` |
| qBittorrent + gluetun | `qbittorrent` | https://qbittorrent.koutoulastha.dev | `qbittorrent.media.svc` :8080 web, :8888 proxy, :8000 gluetun control |
| Prowlarr | `prowlarr` | https://prowlarr.koutoulastha.dev | `prowlarr.media.svc:9696` |
| FlareSolverr | `flaresolverr` | — (Prowlarr only) | `flaresolverr.media.svc:8191` |
| Sonarr | `sonarr` | https://sonarr.koutoulastha.dev | `sonarr.media.svc:8989` |
| Radarr | `radarr` | https://radarr.koutoulastha.dev | `radarr.media.svc:7878` |
| Lidarr | `lidarr` | https://lidarr.koutoulastha.dev | `lidarr.media.svc:8686` |
| Jellyfin | `jellyfin` | https://jellyfin.koutoulastha.dev (also public via Pangolin) | `jellyfin.media.svc:8096` |
| Navidrome | `navidrome` | https://music.koutoulastha.dev (also public via Pangolin, **no SSO**) | `navidrome.media.svc:4533` |
| Bazarr | `bazarr` | https://bazarr.koutoulastha.dev | `bazarr.media.svc:6767` |
| Janitorr | `janitorr` | — (scheduler, no service) | — |
| janitorr-stats | `janitorr-stats` | — (**no auth**; Janitorr only) | `janitorr-stats.media.svc:8080` |
| qbit_manage | `qbit-manage` | — (scheduler, no service) | — |

## Registering

The root app-of-apps syncs every `application*.yaml` from `main`, so a new
app deploys when its PR merges. `media-storage` must exist first — it owns
the `media` namespace and its `privileged` Pod Security label; the apps do
not create the namespace. After a change to the qbittorrent pod or its
network policy, run the leak tests below.

## Things that live outside git

- **TrueNAS:** dataset `IOPSicle/media` (owner `apps:apps` 568:568, mode 775,
  recordsize 1M, **quota 2 TiB**), NFS share of `/mnt/IOPSicle/media` to the
  Talos node IPs, no maproot/mapall. The quota protects the pool, which every
  iSCSI volume in the cluster shares.
- **Proton:** a WireGuard configuration (platform Router, **NAT-PMP on**);
  only its `PrivateKey` is used, sealed in `qbittorrent/sealed-secret.yaml`.
- **Pangolin Cloud:** HTTP resource `jellyfin.koutoulastha.dev`, site
  `main-tunnel`, target `http://jellyfin.media.svc.cluster.local:8096`,
  **Pangolin SSO on** (decided 2026-10-01). Remote access is browser-only;
  the Jellyfin TV/phone apps cannot pass SSO and work on the LAN only.
- **Pangolin Cloud:** HTTP resource `music.koutoulastha.dev`, site
  `main-tunnel`, target `http://navidrome.media.svc.cluster.local:4533`,
  **Pangolin SSO off** (decided 2026-10-07: Subsonic phone apps cannot pass
  it). Create it only **after** Navidrome has an admin — Navidrome makes the
  first visitor its admin (`/auth/createAdmin` is open until then).
- **Last.fm:** an API account (https://www.last.fm/api/account/create) for
  Navidrome's biographies; key and secret sealed in
  `navidrome/sealed-secret.yaml`. Re-seal with the command in the music plan
  (`docs/superpowers/plans/2026-10-11-music-stack.md`, Task 3 Step 8) to rotate.
- **Jellyfin user `janitorr`** (administrator — creating the Leaving Soon
  libraries needs it) and **API key `janitorr`**: both sealed in
  `janitorr/sealed-secret.yaml` (`JELLYFIN_PASSWORD`, `JELLYFIN_API_KEY`);
  janitorr-stats reads the same key. Re-seal with the command in the plan
  (`docs/superpowers/plans/2026-12-19-media-subtitles-cleanup.md`, Task 3
  Step 5) to rotate.
- **qBittorrent WebUI login for qbit_manage:** sealed in
  `qbit-manage/sealed-secret.yaml` (same plan, Task 4 Step 4).
- **Bazarr:** auth, Sonarr/Radarr connections, languages and providers live
  in its config DB on `/config`.
- **App UIs:** logins, download clients, root folders, Prowlarr proxy and app
  sync, backups folders, Jellyfin networking. Stored in each app's SQLite on
  its `/config` volume.

## How torrent traffic is kept off the home IP

1. gluetun's firewall (iptables in the shared pod network namespace) allows
   nothing out except the WireGuard tunnel.
2. qBittorrent binds to `tun0` (`Session\Interface` in the seeded config).
3. `qbittorrent/networkpolicy.yaml`: Cilium lets the pod reach the internet on
   UDP 51820 only. Prowlarr and FlareSolverr have no internet egress at all;
   both use gluetun's HTTP proxy.

DNS for the pod goes to gluetun's resolver on 127.0.0.1 (DNS over TLS inside
the tunnel).

## Leak tests (re-run after any change to the qbittorrent pod)

```bash
kubectl -n media exec deploy/qbittorrent -c app -- wget -qO- https://ipinfo.io/json      # Proton org, not home IP
kubectl -n media exec deploy/qbittorrent -c app -- cat /etc/resolv.conf                 # nameserver 127.0.0.1 only
kubectl -n media exec deploy/qbittorrent -c gluetun -- wget -qO- http://127.0.0.1:8000/v1/portforward   # {"port":N>0}
kubectl -n media exec deploy/qbittorrent -c gluetun -- ip link del tun0 && \
  kubectl -n media exec deploy/qbittorrent -c app -- sh -c 'wget -T 5 -qO- https://ipinfo.io/ip || echo BLOCKED'
kubectl -n media run cnp-test --rm -i --restart=Never --image=busybox:1.37 \
  --labels=app.kubernetes.io/name=qbittorrent -- sh -c 'wget -T 5 -qO- http://1.1.1.1 >/dev/null 2>&1 && echo LEAK || echo DROPPED'
```

Plus ipleak.net's torrent address detection magnet: only the Proton IP may appear.

## Operations

- **Rotate/replace the Proton key:** generate a new WireGuard config (NAT-PMP
  on), re-seal `qbittorrent/sealed-secret.yaml` with the command in the
  implementation plan (Task 3 Step 7), merge, then
  `kubectl -n media rollout restart deploy/qbittorrent`.
- **Port forwarding lost** (`QbittorrentPortForwardLost`): restart the pod —
  gluetun picks a new P2P server.
- **Dataset filling** (`MediaDatasetFilling`): delete watched media, or raise
  the quota on TrueNAS *and* the PV/PVC `storage` (a label only; NFS does not
  enforce it) — check the pool has room first.
- **Backups:** Prowlarr/Sonarr/Radarr/Lidarr/Bazarr write scheduled backups to
  `/data/backups/<app>`; Jellyfin backups are manual (*Dashboard → Backups*)
  and land in `/data/backups/jellyfin` (mounted over `/config/data/backups`). The
  media library itself is deliberately not backed up.
- **Prowlarr → Sonarr/Radarr/Lidarr** (*Settings → Apps*) must use
  `http://sonarr:8989`, `http://radarr:7878` and `http://lidarr:8686`. Prowlarr's global proxy bypasses only dotless
  hostnames, so `sonarr.media.svc` would be sent into gluetun's proxy and fail.
- **Cloudflare-protected indexers** (e.g. 1337x): in Prowlarr, *Settings →
  Indexers → + → FlareSolverr*, host `http://flaresolverr:8191/` (dotless, so
  it bypasses the proxy), tag `flaresolverr`; give that tag to the indexer.
  Prowlarr passes its proxy on to FlareSolverr, so the solve exits via Proton.
  Expect some challenges to stay unsolved — Cloudflare often wins.
  Check: `kubectl -n media logs deploy/flaresolverr` shows the solve, and
  `kubectl -n media exec deploy/flaresolverr -- python -c "import urllib.request as u;print(u.urlopen('http://1.1.1.1',timeout=5))"`
  must fail (no direct egress).
- **Music directories** (once, before Lidarr's root folder and before
  Navidrome's first start — a missing `media/music` subPath would be created
  by the kubelet as root, which the NFS share squashes):
  ```bash
  kubectl -n media run mkdirs --rm -i --restart=Never --image=busybox:1.37 \
    --overrides='{"spec":{"securityContext":{"runAsUser":568,"runAsGroup":568},"containers":[{"name":"t","image":"busybox:1.37","stdin":true,"command":["sh","-c","mkdir -p /data/torrents/music /data/media/music /data/backups/lidarr && stat -c \"%u:%g %n\" /data/torrents/music /data/media/music /data/backups/lidarr"],"volumeMounts":[{"name":"d","mountPath":"/data"}]}],"volumes":[{"name":"d","persistentVolumeClaim":{"claimName":"media-data"}}]}}'
  # expect: 568:568 for all three
  ```
- **Subtitle/cleanup directories** (once, before Bazarr's backups folder is
  set and before Janitorr's first run — same reason as above):
  ```bash
  kubectl -n media run mkdirs --rm -i --restart=Never --image=busybox:1.37 \
    --overrides='{"spec":{"securityContext":{"runAsUser":568,"runAsGroup":568},"containers":[{"name":"t","image":"busybox:1.37","stdin":true,"command":["sh","-c","mkdir -p /data/backups/bazarr /data/media/leaving-soon && stat -c \"%u:%g %n\" /data/backups/bazarr /data/media/leaving-soon"],"volumeMounts":[{"name":"d","mountPath":"/data"}]}],"volumes":[{"name":"d","persistentVolumeClaim":{"claimName":"media-data"}}]}}'
  # expect: 568:568 for both
  ```
- **Lidarr:** download client qBittorrent `http://qbittorrent:8080`,
  category `music` (saves to `/data/torrents/music`); root folder
  `/data/media/music`; backups folder `/data/backups/lidarr`.
- **Music in Jellyfin:** *Dashboard → Libraries → Add* → type Music, folder
  `/data/media/music` (already mounted read-only — no manifest change).
- **Navidrome scans hourly** (`ND_SCANNER_SCHEDULE`); inotify does not work
  over NFS. For a new album now: *Settings → Library → Scan* (admin).
- **Navidrome locked out remotely:** every remote request reaches Navidrome
  from the Newt pod, so its login limiters see one client for everyone
  outside the LAN. Web UI (`/auth/login`): 5 requests per 20 s per peer, any
  username — anyone can block all remote web logins, and it answers 429
  with no log line. Subsonic apps: 5 failures per 20 s per peer+username
  (`Too many failed login attempts` in the log). Both clear after 20 s of
  quiet; LAN logins through Traefik are a separate bucket and still work.
  Do **not** "fix" it with `ND_EXTAUTH_TRUSTEDSOURCES` — see Known, accepted
  risk.
- **Cleanup — how it decides:** Janitorr deletes seasons/movies whose last
  watch by anyone (janitorr-stats; never watched = grab date) is older than
  90 days (movies) / 120 days (seasons), sooner as free space drops below
  20/10/5 %. They sit in Jellyfin's *Movies/Shows (Leaving Soon)* libraries
  for 14 days first. Deletes go through Sonarr/Radarr; series stay in Sonarr
  (`delete-empty-shows: false`) so ongoing shows still grab new seasons.
  Config: `janitorr/values.yaml`.
- **Keeping something:** favourite it in Jellyfin (any user's favourite
  protects it), or tag the series/movie `janitorr_keep` in Sonarr/Radarr to
  keep it forever.
- **Adding a viewer:** give them access to all libraries (at least the two
  Leaving Soon ones), or they never see what is about to go.
- **Freed space comes from qbit_manage:** a library file and its torrent are
  hardlinks to the same blocks. qbit_manage tags `tv`/`movies` torrents with
  no library link `noHL` and removes them (with data) once they have seeded
  7 days **in total** — counted from completion, not from when the link was
  lost, so an old torrent goes within the hour after its library file is
  deleted; it also moves orphaned files under `/data/torrents` to
  `/data/torrents/orphaned_data`. Music, `incomplete/` and anything with a
  library link are never touched. Removed data waits 7 days in
  `/data/torrents/.RecycleBin` (orphans 7 days in `orphaned_data`).
  Config: `qbit-manage/values.yaml`.
- **Dry-run:** both cleaners shipped in dry-run (2026-12-19). qbit_manage's
  dry-run never applies the `noHL` tag, so its share-limit step previews
  nothing; the `Not Adding Tag (Dry-Run)` lines are the real removal list.
  Turn dry-run off in steps, one PR each: (1) `QBT_DRY_RUN: "false"` with
  `QBT_SHARE_LIMITS: "false"` — torrents only get tagged; check the `noHL`
  torrents in qBittorrent's UI; (2) `QBT_SHARE_LIMITS: "true"`; (3)
  `application.dry-run: false` in `janitorr/values.yaml`. After Janitorr's
  first real season deletion, check in Sonarr that the series is still
  monitored ("monitor new seasons" will read **All** — Janitorr's update
  resets it). Leaving Soon libraries are built even in dry-run.
- **Private tracker added:** give it a higher-priority `share_limits` group
  in `qbit-manage/values.yaml` with that tracker's required seed time,
  matched by a tracker tag; the 7-day `noHL` group is for public trackers.
- **Janitorr's free-space check** reads `/data` (the NFS dataset). It must
  show the 2 TiB quota, not the pool:
  `kubectl -n media exec deploy/janitorr -- df -h /data`.
- **Render test** before any values change:
  `devbox run -- bash apps/media/tests/render-test.sh`.

## First-start gotchas (found during the 2026-10-01 rollout)

- **\*arr logins:** the values force forms auth via env, so the apps skip
  their "create user" screen and start locked. Set the user through the API
  with the pre-seeded key:
  ```bash
  set_login() {  # app, api-version (sonarr/radarr v3, prowlarr/lidarr v1)
    local app=$1 v=$2 key user pass
    key=$(kubectl -n media exec deploy/$app -- printenv "${app^^}__AUTH__APIKEY")
    read -rp "$app username: " user; read -rsp "$app password: " pass; echo
    curl -sk -H "X-Api-Key: $key" "https://$app.koutoulastha.dev/api/$v/config/host" \
      | jq --arg u "$user" --arg p "$pass" '.username=$u | .password=$p | .passwordConfirmation=$p' \
      | curl -sk -o /dev/null -w "$app %{http_code}\n" -X PUT -H "X-Api-Key: $key" \
          -H 'Content-Type: application/json' -d @- "https://$app.koutoulastha.dev/api/$v/config/host"
  }
  ```
- **\*arr backup folder** is under *Settings → General → Backups*, visible
  only with **Show Advanced** on (or set `backupFolder` through the same
  `config/host` API).
- **Jellyfin transcode path** must be a subdirectory such as
  `/cache/transcodes` (the default). Setting it to `/cache` itself makes
  Jellyfin 12 refuse to start (`found marker for /cache/.jellyfin-cache`); fix
  by editing `TranscodingTempPath` in `/config/config/encoding.xml`.
- **Jellyfin networking:** Known proxies `10.244.0.0/16` (pod network — Traefik
  and Newt connect from it); LAN networks = home subnets only
  (`192.168.20.0/24`, `192.168.88.0/24`), never the pod network.
- **Pangolin resource for Jellyfin:** SSO stays **on**. The `jellyfin-public`
  probe expects the edge's 302 to `app.pangolin.net/auth/...`; it failing with
  a 200 means SSO was switched off and Jellyfin is exposed without it. To
  support native apps remotely instead, turn SSO off *and* change the
  `http_jellyfin_pangolin` module back to expecting `200` + `Healthy`.
- **Containers ship BusyBox `wget`:** no `-e`, and it cannot tunnel `https://`
  through a proxy — test the proxy with `http_proxy=… wget http://…`.
- **Editing an `application.yaml`** used to need a re-`kubectl apply`; since
  the root app-of-apps (2026-11-15) Application changes deploy on merge.
- **Namespace labels** (`managedNamespaceMetadata` in
  `storage/application.yaml`): re-applying is not enough. Argo CD does not
  track the namespace, so nothing goes OutOfSync and auto-sync never runs;
  a manual sync touches the namespace only if it carries `CreateNamespace=true`:
  ```bash
  kubectl -n argocd patch application media-storage --type merge \
    -p '{"operation":{"sync":{"revision":"main","syncOptions":["CreateNamespace=true"]}}}'
  ```
- **Prowlarr's proxy must have no username/password** (*Settings → General →
  Proxy*). gluetun's proxy has no auth, and Prowlarr forwards the credentials
  to FlareSolverr, which logs every request body (including them) at INFO —
  into Loki.

## Known, accepted risk

gluetun's HTTP proxy and qBittorrent share a pod, and qBittorrent skips auth
for localhost (gluetun needs that to set the forwarded port). A client of the
proxy could therefore reach qBittorrent's API unauthenticated. Only Prowlarr
can reach the proxy (Cilium), and Prowlarr is LAN-only behind a login.

FlareSolverr can reach the proxy too (decided 2026-10-05), and it runs
JavaScript from indexer sites in Chrome (with certificate errors ignored, as
upstream configures it). A malicious page could send requests through the
proxy to `127.0.0.1:8080` and drive qBittorrent's API. gluetun's proxy does
not filter private destinations. Accepted as low likelihood; the fix, if
needed, is a qBittorrent API key (5.2+) for gluetun's port-update command and
`WebUI\LocalHostAuth=true`.

Navidrome is public without Pangolin SSO (decided 2026-10-07), so its own
login faces the internet. Mitigations: a long random password per user;
rate limits on web and Subsonic logins; the library mounted read-only; no
service-account token; Cilium allows it only DNS and HTTPS to public
addresses, so a compromise cannot reach qBittorrent, the *arr APIs, TrueNAS
or the LAN. Because every remote request arrives from the Newt pod, anyone
can keep all remote web logins blocked (5 requests per 20 s, no username
needed), and an attacker who knows a username can do the same to that
user's Subsonic apps — a nuisance, not a breach. `ND_EXTAUTH_TRUSTEDSOURCES` would restore
per-client limits but also enable `Remote-User` header login through Traefik
and Newt — it must stay unset (the render test enforces this).
