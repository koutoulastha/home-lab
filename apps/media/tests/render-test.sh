#!/usr/bin/env bash
# Renders every media app through the exact app-template version its
# Application pins, and asserts the properties the design depends on.
# yq on values.yaml alone proves nothing — app-template decides what those
# keys turn into, so the assertions run against its output.
#
# Run from the repo root inside devbox (helm + yq-go):
#   devbox run -- bash apps/media/tests/render-test.sh [app...]
# With no arguments, tests every apps/media/<dir> that has a test_<dir>.
set -euo pipefail

ROOT=$(git rev-parse --show-toplevel)
MEDIA="$ROOT/apps/media"
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
FAILS=0

pass() { printf '  ok   %s\n' "$1"; }
fail() { printf '  FAIL %s\n       expected: %s\n       got:      %s\n' "$1" "$2" "$3"; FAILS=$((FAILS + 1)); }

# eq <description> <file> <yq expression> <expected>
eq() {
  local got
  got=$(yq "$3" "$2" 2>&1 | grep -v '^---$' | sed '/^$/d' || true)
  if [[ "$got" == "$4" ]]; then pass "$1"; else fail "$1" "$4" "$got"; fi
}

# contains <description> <file> <yq expression> <substring>
contains() {
  local got
  got=$(yq "$3" "$2" 2>&1 || true)
  if [[ "$got" == *"$4"* ]]; then pass "$1"; else fail "$1" "…$4…" "$got"; fi
}

# render <app> -> path of rendered manifest stream
render() {
  local app=$1 version
  version=$(yq '.spec.sources[] | select(.chart == "app-template") | .targetRevision' "$MEDIA/$app/application.yaml")
  helm template "$app" oci://ghcr.io/bjw-s-labs/helm/app-template \
    --version "$version" --namespace media \
    --values "$MEDIA/$app/values.yaml" \
    --api-versions gateway.networking.k8s.io/v1/HTTPRoute \
    > "$OUT/$app.yaml" 2> "$OUT/$app.err" || { cat "$OUT/$app.err" >&2; return 1; }
  echo "$OUT/$app.yaml"
}

# Shared by every app: the invariants from the spec's Decisions table.
# common_checks <app> <file> <port> <container> [hostname]
common_checks() {
  local app=$1 f=$2 port=$3 container=$4 host=${5:-$1.koutoulastha.dev}
  local dep='select(.kind == "Deployment")'
  local c=".spec.template.spec.containers[] | select(.name == \"$container\")"
  eq "$app: Recreate strategy"            "$f" "$dep | .spec.strategy.type" "Recreate"
  eq "$app: runs as 568"                  "$f" "$dep | $c | .securityContext.runAsUser" "568"
  eq "$app: fsGroup 568"                  "$f" "$dep | .spec.template.spec.securityContext.fsGroup" "568"
  eq "$app: config PVC on truenas-iscsi"  "$f" 'select(.kind == "PersistentVolumeClaim") | .spec.storageClassName' "truenas-iscsi"
  eq "$app: config PVC never pruned"      "$f" 'select(.kind == "PersistentVolumeClaim") | .metadata.annotations["argocd.argoproj.io/sync-options"]' "Prune=false,Delete=false"
  eq "$app: HTTPRoute is gateway v1"      "$f" 'select(.kind == "HTTPRoute") | .apiVersion' "gateway.networking.k8s.io/v1"
  eq "$app: HTTPRoute hostname"           "$f" 'select(.kind == "HTTPRoute") | .spec.hostnames[0]' "$host"
  eq "$app: HTTPRoute -> traefik-gateway" "$f" 'select(.kind == "HTTPRoute") | .spec.parentRefs[0].name' "traefik-gateway"
  eq "$app: HTTPRoute backend port"       "$f" 'select(.kind == "HTTPRoute") | .spec.rules[0].backendRefs[0].port' "$port"
  eq "$app: Service name"                 "$f" 'select(.kind == "Service") | .metadata.name' "$app"
}

test_qbittorrent() {
  local f; f=$(render qbittorrent)
  local dep='select(.kind == "Deployment")'
  local g='.spec.template.spec.initContainers[] | select(.name == "gluetun")'
  local a='.spec.template.spec.containers[] | select(.name == "app")'
  common_checks qbittorrent "$f" 8080 app
  eq "gluetun is a native sidecar"          "$f" "$dep | $g | .restartPolicy" "Always"
  eq "gluetun has NET_ADMIN"                "$f" "$dep | $g | .securityContext.capabilities.add[0]" "NET_ADMIN"
  eq "pod DNS is gluetun only"              "$f" "$dep | .spec.template.spec.dnsPolicy" "None"
  eq "pod nameserver 127.0.0.1"             "$f" "$dep | .spec.template.spec.dnsConfig.nameservers[0]" "127.0.0.1"
  eq "gluetun: proton"                      "$f" "$dep | $g | .env[] | select(.name == \"VPN_SERVICE_PROVIDER\") | .value" "protonvpn"
  eq "gluetun: wireguard"                   "$f" "$dep | $g | .env[] | select(.name == \"VPN_TYPE\") | .value" "wireguard"
  eq "gluetun: P2P port-forward servers"    "$f" "$dep | $g | .env[] | select(.name == \"PORT_FORWARD_ONLY\") | .value" "on"
  eq "gluetun: firewall input ports"        "$f" "$dep | $g | .env[] | select(.name == \"FIREWALL_INPUT_PORTS\") | .value" "8080,8888,8000,9999"
  eq "gluetun: health server off localhost" "$f" "$dep | $g | .env[] | select(.name == \"HEALTH_SERVER_ADDRESS\") | .value" ":9999"
  # qBittorrent is bound to tun0 (seeded conf) and the leak tests delete tun0;
  # gluetun names the WireGuard interface wg0 unless told otherwise.
  eq "gluetun: interface is tun0"           "$f" "$dep | $g | .env[] | select(.name == \"VPN_INTERFACE\") | .value" "tun0"
  eq "gluetun: key from secret"             "$f" "$dep | $g | .envFrom[0].secretRef.name" "gluetun-proton"
  # Survived Helm's tpl pass as literal gluetun placeholders:
  contains "up-command keeps {{PORT}}"      "$f" "$dep | $g | .env[] | select(.name == \"VPN_PORT_FORWARDING_UP_COMMAND\") | .value" '"listen_port\":{{PORT}}'
  contains "up-command keeps {{VPN_INTERFACE}}" "$f" "$dep | $g | .env[] | select(.name == \"VPN_PORT_FORWARDING_UP_COMMAND\") | .value" '{{VPN_INTERFACE}}'
  eq "gluetun readiness on :9999"           "$f" "$dep | $g | .readinessProbe.httpGet.port" "9999"
  eq "qbittorrent: read-only root"          "$f" "$dep | $a | .securityContext.readOnlyRootFilesystem" "true"
  eq "qbittorrent: /data is media-data"     "$f" "$dep | .spec.template.spec.volumes[] | select(.name == \"data\") | .persistentVolumeClaim.claimName" "media-data"
  eq "qbittorrent: /data mounted whole"     "$f" "$dep | $a | .volumeMounts[] | select(.mountPath == \"/data\") | has(\"subPath\")" "false"
  eq "qbittorrent: defaults mounted"        "$f" "$dep | $a | .volumeMounts[] | select(.mountPath == \"/defaults/qBittorrent.conf\") | .subPath" "qBittorrent.conf"
  local conf='select(.kind == "ConfigMap" and .metadata.name == "qbittorrent-qbittorrent-defaults") | .data["qBittorrent.conf"]'
  contains "conf: no RFC1918 auth bypass"   "$f" "$conf" 'WebUI\AuthSubnetWhitelistEnabled=false'
  contains "conf: localhost bypass (gluetun)" "$f" "$conf" 'WebUI\LocalHostAuth=false'
  contains "conf: bound to tun0"            "$f" "$conf" 'Session\Interface=tun0'
  contains "conf: incomplete dir"           "$f" "$conf" 'Session\TempPath=/data/torrents/incomplete'
  contains "gluetun auth: portforward only" "$f" 'select(.kind == "ConfigMap" and .metadata.name == "qbittorrent-gluetun-auth") | .data["config.toml"]' 'routes = ["GET /v1/portforward"]'
  eq "gluetun auth mounted"                 "$f" "$dep | $g | .volumeMounts[] | select(.mountPath == \"/gluetun/auth/config.toml\") | .subPath" "config.toml"
  eq "Service exposes proxy 8888"           "$f" 'select(.kind == "Service") | .spec.ports[] | select(.name == "proxy") | .port' "8888"
  eq "Service exposes control 8000"         "$f" 'select(.kind == "Service") | .spec.ports[] | select(.name == "control") | .port' "8000"
  local np="$MEDIA/qbittorrent/networkpolicy.yaml"
  eq "CNP: selects qbittorrent"             "$np" '.spec.endpointSelector.matchLabels["app.kubernetes.io/name"]' "qbittorrent"
  eq "CNP: exactly one egress rule"         "$np" '.spec.egress | length' "1"
  eq "CNP: egress only to world"            "$np" '.spec.egress[0].toEntities[0]' "world"
  eq "CNP: egress only UDP 51820"           "$np" '.spec.egress[0].toPorts[0].ports[0].port + "/" + .spec.egress[0].toPorts[0].ports[0].protocol' "51820/UDP"
  eq "CNP: proxy only from prowlarr+flaresolverr" "$np" '.spec.ingress[] | select(.toPorts[0].ports[0].port == "8888") | [.fromEndpoints[].matchLabels["app.kubernetes.io/name"]] | sort | join(",")' "flaresolverr,prowlarr"
  eq "CNP: web UI from the *arrs"           "$np" '.spec.ingress[] | select(.toPorts[0].ports[0].port == "8080") | .fromEndpoints[] | select(has("matchExpressions")) | .matchExpressions[0].values | sort | join(",")' "lidarr,qbit-manage,radarr,sonarr"
}

arr_checks() {
  local app=$1 port=$2 f; f=$(render "$app")
  local dep='select(.kind == "Deployment")'
  local a='.spec.template.spec.containers[] | select(.name == "app")'
  local upper; upper=$(tr '[:lower:]' '[:upper:]' <<< "$app")
  common_checks "$app" "$f" "$port" app
  eq "$app: read-only root"               "$f" "$dep | $a | .securityContext.readOnlyRootFilesystem" "true"
  eq "$app: probes /ping"                 "$f" "$dep | $a | .readinessProbe.httpGet.path" "/ping"
  eq "$app: probe port"                   "$f" "$dep | $a | .readinessProbe.httpGet.port" "$port"
  eq "$app: forms auth"                   "$f" "$dep | $a | .env[] | select(.name == \"${upper}__AUTH__METHOD\") | .value" "Forms"
  eq "$app: auth required"                "$f" "$dep | $a | .env[] | select(.name == \"${upper}__AUTH__REQUIRED\") | .value" "Enabled"
  eq "$app: API key from secret"          "$f" "$dep | $a | .envFrom[0].secretRef.name" "$app-secret"
}

test_sonarr() {
  arr_checks sonarr 8989
  local f="$OUT/sonarr.yaml" a='select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "app")'
  eq "sonarr: /data mounted whole" "$f" "$a | .volumeMounts[] | select(.mountPath == \"/data\") | has(\"subPath\")" "false"
}

test_radarr() {
  arr_checks radarr 7878
  local f="$OUT/radarr.yaml" a='select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "app")'
  eq "radarr: /data mounted whole" "$f" "$a | .volumeMounts[] | select(.mountPath == \"/data\") | has(\"subPath\")" "false"
}

test_lidarr() {
  arr_checks lidarr 8686
  local f="$OUT/lidarr.yaml" a='select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "app")'
  eq "lidarr: /data mounted whole" "$f" "$a | .volumeMounts[] | select(.mountPath == \"/data\") | has(\"subPath\")" "false"
  eq "lidarr: /data is media-data" "$f" 'select(.kind == "Deployment") | .spec.template.spec.volumes[] | select(.name == "data") | .persistentVolumeClaim.claimName' "media-data"
}

test_prowlarr() {
  arr_checks prowlarr 9696
  local f="$OUT/prowlarr.yaml" a='select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "app")'
  # Empty output = no container mounts anything at exactly /data.
  eq "prowlarr: no whole /data"          "$f" "$a | .volumeMounts[] | select(.mountPath == \"/data\") | .mountPath" ""
  local np="$MEDIA/prowlarr/networkpolicy.yaml"
  eq "prowlarr CNP: no world egress"     "$np" '[.spec.egress[] | select(has("toEntities") or has("toCIDR") or has("toCIDRSet") or has("toFQDNs"))] | length' "0"
  eq "prowlarr CNP: may reach the proxy" "$np" '.spec.egress[] | select(.toEndpoints[0].matchLabels["app.kubernetes.io/name"] == "qbittorrent") | .toPorts[0].ports[0].port' "8888"
  eq "prowlarr: backups subPath only"    "$f" "$a | .volumeMounts[] | select(.mountPath == \"/data/backups/prowlarr\") | .subPath" "backups/prowlarr"
  eq "prowlarr CNP: may reach flaresolverr" "$np" '.spec.egress[] | select(.toEndpoints[0].matchLabels["app.kubernetes.io/name"] == "flaresolverr") | .toPorts[0].ports[0].port' "8191"
  eq "prowlarr CNP: may reach lidarr"    "$np" '.spec.egress[] | select(.toEndpoints[0].matchLabels["app.kubernetes.io/name"] == "lidarr") | .toPorts[0].ports[0].port' "8686"
}

test_flaresolverr() {
  local f; f=$(render flaresolverr)
  local dep='select(.kind == "Deployment")'
  local a='.spec.template.spec.containers[] | select(.name == "app")'
  eq "flaresolverr: Recreate strategy"    "$f" "$dep | .spec.strategy.type" "Recreate"
  eq "flaresolverr: Service name"         "$f" 'select(.kind == "Service") | .metadata.name' "flaresolverr"
  eq "flaresolverr: Service port"         "$f" 'select(.kind == "Service") | .spec.ports[0].port' "8191"
  # Empty output = no document of that kind rendered.
  eq "flaresolverr: no HTTPRoute"         "$f" 'select(.kind == "HTTPRoute") | .kind' ""
  eq "flaresolverr: no PVC"               "$f" 'select(.kind == "PersistentVolumeClaim") | .kind' ""
  # The image's user is named, not numeric; runAsNonRoot needs the UID.
  eq "flaresolverr: runs as image UID"    "$f" "$dep | $a | .securityContext.runAsUser" "1000"
  eq "flaresolverr: non-root"             "$f" "$dep | $a | .securityContext.runAsNonRoot" "true"
  eq "flaresolverr: drops all caps"       "$f" "$dep | $a | .securityContext.capabilities.drop[0]" "ALL"
  eq "flaresolverr: probes /health"       "$f" "$dep | $a | .readinessProbe.httpGet.path" "/health"
  eq "flaresolverr: fallback proxy"       "$f" "$dep | $a | .env[] | select(.name == \"PROXY_URL\") | .value" "http://qbittorrent:8888"
  eq "flaresolverr: memory limit"         "$f" "$dep | $a | .resources.limits.memory" "2Gi"
  local np="$MEDIA/flaresolverr/networkpolicy.yaml"
  eq "flaresolverr CNP: selects flaresolverr" "$np" '.spec.endpointSelector.matchLabels["app.kubernetes.io/name"]' "flaresolverr"
  eq "flaresolverr CNP: no world egress"  "$np" '[.spec.egress[] | select(has("toEntities") or has("toCIDR") or has("toCIDRSet") or has("toFQDNs"))] | length' "0"
  eq "flaresolverr CNP: egress = dns + proxy" "$np" '[.spec.egress[].toEndpoints[0].matchLabels | (.["k8s-app"] // .["app.kubernetes.io/name"])] | sort | join(",")' "kube-dns,qbittorrent"
  eq "flaresolverr CNP: proxy port"       "$np" '.spec.egress[] | select(.toEndpoints[0].matchLabels["app.kubernetes.io/name"] == "qbittorrent") | .toPorts[0].ports[0].port' "8888"
  eq "flaresolverr CNP: ingress only prowlarr" "$np" '[.spec.ingress[].fromEndpoints[].matchLabels["app.kubernetes.io/name"]] | join(",")' "prowlarr"
  eq "flaresolverr CNP: ingress port"     "$np" '.spec.ingress[0].toPorts[0].ports[0].port' "8191"
}

test_jellyfin() {
  local f; f=$(render jellyfin)
  local dep='select(.kind == "Deployment")'
  local a='.spec.template.spec.containers[] | select(.name == "app")'
  common_checks jellyfin "$f" 8096 app
  eq "jellyfin: probes /health"          "$f" "$dep | $a | .readinessProbe.httpGet.path" "/health"
  eq "jellyfin: library read-only"       "$f" "$dep | $a | .volumeMounts[] | select(.mountPath == \"/data/media\") | .readOnly" "true"
  eq "jellyfin: library is media/ only"  "$f" "$dep | $a | .volumeMounts[] | select(.mountPath == \"/data/media\") | .subPath" "media"
  eq "jellyfin: backups over /config/data/backups" "$f" "$dep | $a | .volumeMounts[] | select(.mountPath == \"/config/data/backups\") | .subPath" "backups/jellyfin"
  eq "jellyfin: cache capped"            "$f" "$dep | .spec.template.spec.volumes[] | select(.name == \"cache\") | .emptyDir.sizeLimit" "20Gi"
}

test_navidrome() {
  local f; f=$(render navidrome)
  local dep='select(.kind == "Deployment")'
  local a='.spec.template.spec.containers[] | select(.name == "app")'
  local env="$dep | $a | .env[]"
  common_checks navidrome "$f" 4533 app music.koutoulastha.dev
  eq "navidrome: read-only root"          "$f" "$dep | $a | .securityContext.readOnlyRootFilesystem" "true"
  eq "navidrome: drops all caps"          "$f" "$dep | $a | .securityContext.capabilities.drop[0]" "ALL"
  eq "navidrome: no SA token"             "$f" "$dep | .spec.template.spec.automountServiceAccountToken" "false"
  eq "navidrome: probes /ping"            "$f" "$dep | $a | .readinessProbe.httpGet.path" "/ping"
  eq "navidrome: library read-only"       "$f" "$dep | $a | .volumeMounts[] | select(.mountPath == \"/music\") | .readOnly" "true"
  eq "navidrome: library is media/music"  "$f" "$dep | $a | .volumeMounts[] | select(.mountPath == \"/music\") | .subPath" "media/music"
  eq "navidrome: nothing else of media-data" "$f" "$dep | $a | .volumeMounts[] | select(.mountPath == \"/data\") | .mountPath" ""
  eq "navidrome: data folder"             "$f" "$env | select(.name == \"ND_DATAFOLDER\") | .value" "/config"
  eq "navidrome: music folder"            "$f" "$env | select(.name == \"ND_MUSICFOLDER\") | .value" "/music"
  eq "navidrome: scheduled scan"          "$f" "$env | select(.name == \"ND_SCANNER_SCHEDULE\") | .value" "@every 1h"
  eq "navidrome: agents"                  "$f" "$env | select(.name == \"ND_AGENTS\") | .value" "deezer,lastfm"
  eq "navidrome: no insights"             "$f" "$env | select(.name == \"ND_ENABLEINSIGHTSCOLLECTOR\") | .value" "false"
  eq "navidrome: no sharing"              "$f" "$env | select(.name == \"ND_ENABLESHARING\") | .value" "false"
  # Header-auth bypass: these would let any internet client send Remote-User.
  eq "navidrome: no ExtAuth trust"        "$f" "$env | select(.name == \"ND_EXTAUTH_TRUSTEDSOURCES\" or .name == \"ND_REVERSEPROXYWHITELIST\") | .name" ""
  eq "navidrome: Last.fm key from secret" "$f" "$dep | $a | .envFrom[0].secretRef.name" "navidrome-secret"
  local np="$MEDIA/navidrome/networkpolicy.yaml"
  eq "navidrome CNP: selects navidrome"   "$np" '.spec.endpointSelector.matchLabels["app.kubernetes.io/name"]' "navidrome"
  eq "navidrome CNP: ingress traefik+newt" "$np" '[.spec.ingress[].fromEndpoints[]? | .matchLabels | (.["app.kubernetes.io/name"] // .["app.kubernetes.io/component"])] | sort | join(",")' "newt,traefik"
  eq "navidrome CNP: kubelet probes"      "$np" '.spec.ingress[] | select(has("fromEntities")) | .fromEntities[0]' "host"
  eq "navidrome CNP: ingress only 4533"   "$np" '[.spec.ingress[].toPorts[].ports[].port] | unique | join(",")' "4533"
  eq "navidrome CNP: no world entity"     "$np" '[.spec.egress[] | select(has("toEntities"))] | length' "0"
  eq "navidrome CNP: internet excludes LAN" "$np" '.spec.egress[] | select(has("toCIDRSet")) | .toCIDRSet[0].except | sort | join(",")' "10.0.0.0/8,172.16.0.0/12,192.168.0.0/16"
  eq "navidrome CNP: internet is 443 only" "$np" '.spec.egress[] | select(has("toCIDRSet")) | .toPorts[0].ports[0].port + "/" + .toPorts[0].ports[0].protocol' "443/TCP"
  eq "navidrome CNP: egress rule count"   "$np" '.spec.egress | length' "2"
  local pr="$MEDIA/navidrome/probe.yaml"
  local bb="$ROOT/infrastructure/monitoring/blackbox-exporter/values.yaml"
  local mod='.config.modules.http_navidrome_pangolin.http'
  eq "probe: module"                     "$pr" '.spec.module' "http_navidrome_pangolin"
  eq "probe: edge /ping"                 "$pr" '.spec.targets.staticConfig.static[0]' "https://130.110.2.46/ping"
  eq "probe: path label"                 "$pr" '.spec.targets.staticConfig.labels.path' "navidrome-public"
  eq "module: 200 only"                  "$bb" "$mod.valid_status_codes | join(\",\")" "200"
  eq "module: no redirects (SSO = fail)" "$bb" "$mod.follow_redirects" "false"
  eq "module: Host"                      "$bb" "$mod.headers.Host" "music.koutoulastha.dev"
  eq "module: SNI"                       "$bb" "$mod.tls_config.server_name" "music.koutoulastha.dev"
  eq "module: body is Navidrome's ping"  "$bb" "$mod.fail_if_body_not_matches_regexp[0]" '^\.$'
}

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
  eq "bazarr CNP: in-cluster egress" "$np" '[.spec.egress[].toEndpoints[]?.matchLabels | (.["k8s-app"] // .["app.kubernetes.io/name"])] | sort | join(",")' "jellyfin,kube-dns,radarr,sonarr"
}

test_janitorr_stats() {
  local f; f=$(render janitorr-stats)
  local dep='select(.kind == "Deployment")'
  local a='.spec.template.spec.containers[] | select(.name == "app")'
  eq "jstats: Recreate"            "$f" "$dep | .spec.strategy.type" "Recreate"
  eq "jstats: runs as 568"         "$f" "$dep | $a | .securityContext.runAsUser" "568"
  eq "jstats: no HTTPRoute"        "$f" 'select(.kind == "HTTPRoute") | .kind' ""
  eq "jstats: Service port"        "$f" 'select(.kind == "Service") | .spec.ports[0].port' "8080"
  eq "jstats: sqlite on /db"       "$f" "$dep | $a | .env[] | select(.name == \"QUARKUS_DATASOURCE_JDBC_URL\") | .value" "jdbc:sqlite:/db/janitorr-stats.db"
  eq "jstats: no file log (ro root)" "$f" "$dep | $a | .env[] | select(.name == \"QUARKUS_LOG_FILE_ENABLED\") | .value" "false"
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
  eq "janitorr: jellyfin password" "$f" "$dep | $a | .env[] | select(.name == \"CLIENTS_JELLYFIN_PASSWORD\") | .valueFrom.secretKeyRef.name" "janitorr-secret"
  eq "cfg: dry-run"                "$f" "$cfg | .application.dry-run" "true"
  eq "cfg: keep ongoing shows"     "$f" "$cfg | .clients.sonarr.delete-empty-shows" "false"
  eq "cfg: favourites protect"     "$f" "$cfg | .clients.jellyfin.exclude-favorited" "true"
  eq "cfg: jellyfin user"          "$f" "$cfg | .clients.jellyfin.username" "janitorr"
  eq "cfg: no secrets in file"     "$f" "$cfg | .clients | map(select(has(\"api-key\") or has(\"password\"))) | length" "0"
  eq "cfg: leaving soon 14d"       "$f" "$cfg | .application.leaving-soon" "14d"
  eq "cfg: leaving-soon dir"       "$f" "$cfg | .file-system.leaving-soon-dir" "/data/media/leaving-soon"
  eq "cfg: jellyfin sees same dir" "$f" "$cfg | .file-system.media-server-leaving-soon-dir" "/data/media/leaving-soon"
  eq "cfg: free space on /data"    "$f" "$cfg | .file-system.free-space-check-dir" "/data"
  # qbit_manage removes the torrent only after the library file is gone;
  # Janitorr's seeding check would wait on that torrent forever.
  eq "cfg: no seeding deadlock"    "$f" "$cfg | .file-system.validate-seeding" "false"
  eq "cfg: keep tag"               "$f" "$cfg | .application.exclusion-tags | join(\",\")" "janitorr_keep"
  eq "cfg: no file log (ro root)"  "$f" "$cfg | .logging | has(\"file\")" "false"
  eq "cfg: movie expirations"      "$f" "$cfg | .application.media-deletion.movie-expiration | to_entries | map((.key | tostring) + \"=\" + .value) | join(\",\")" "5=15d,10=30d,20=60d,100=90d"
  eq "cfg: season expirations"     "$f" "$cfg | .application.media-deletion.season-expiration | to_entries | map((.key | tostring) + \"=\" + .value) | join(\",\")" "5=15d,10=30d,20=60d,100=120d"
  eq "cfg: tag deletion off"       "$f" "$cfg | .application.tag-based-deletion.enabled" "false"
  eq "cfg: episode deletion off"   "$f" "$cfg | .application.episode-deletion.enabled" "false"
  eq "cfg: janitorr-stats on"      "$f" "$cfg | .clients.janitorr-stats.enabled" "true"
  eq "cfg: jellystat off"          "$f" "$cfg | .clients.jellystat.enabled" "false"
  eq "cfg: jellyseerr off"         "$f" "$cfg | .clients.jellyseerr.enabled" "false"
  local np="$MEDIA/janitorr/networkpolicy.yaml"
  eq "janitorr CNP: egress set"    "$np" '[.spec.egress[].toEndpoints[0].matchLabels | (.["k8s-app"] // .["app.kubernetes.io/name"])] | sort | join(",")' "janitorr-stats,jellyfin,kube-dns,radarr,sonarr"
  eq "janitorr CNP: no internet"   "$np" '[.spec.egress[] | select(has("toEntities") or has("toCIDR") or has("toCIDRSet") or has("toFQDNs"))] | length' "0"
}

test_qbit_manage() {
  local f; f=$(render qbit-manage)
  local dep='select(.kind == "Deployment")'
  local a='.spec.template.spec.containers[] | select(.name == "app")'
  local env="$dep | $a | .env[]"
  local cfg='select(.kind == "ConfigMap") | .data["config.yml"] | from_yaml'
  local cleanup='.share_limits | to_entries | map(select(.value.cleanup == true))'
  eq "qbm: Recreate"               "$f" "$dep | .spec.strategy.type" "Recreate"
  eq "qbm: runs as 568"            "$f" "$dep | $a | .securityContext.runAsUser" "568"
  eq "qbm: no HTTPRoute"           "$f" 'select(.kind == "HTTPRoute") | .kind' ""
  eq "qbm: dry run"                "$f" "$env | select(.name == \"QBT_DRY_RUN\") | .value" "true"
  eq "qbm: scheduler, not one-shot" "$f" "$env | select(.name == \"QBT_RUN\") | .value" "false"
  eq "qbm: every 60 min"           "$f" "$env | select(.name == \"QBT_SCHEDULE\") | .value" "60"
  eq "qbm: commands on"            "$f" "[$env | select(.name == \"QBT_TAG_NOHARDLINKS\" or .name == \"QBT_SHARE_LIMITS\" or .name == \"QBT_REM_ORPHANED\") | .value] | join(\",\")" "true,true,true"
  eq "qbm: /data is media-data"    "$f" "$dep | .spec.template.spec.volumes[] | select(.name == \"data\") | .persistentVolumeClaim.claimName" "media-data"
  eq "qbm: creds from secret"      "$f" "$dep | $a | .envFrom[0].secretRef.name" "qbit-manage-secret"
  eq "cfg: no commands block (env rules)" "$f" "$cfg | has(\"commands\")" "false"
  eq "cfg: host"                   "$f" "$cfg | .qbt.host" "qbittorrent:8080"
  eq "cfg: root dir"               "$f" "$cfg | .directory.root_dir" "/data/torrents"
  eq "cfg: qBittorrent limits kept" "$f" "$cfg | .settings.disable_qbt_default_share_limits" "false"
  eq "cfg: noHL categories"        "$f" "$cfg | .nohardlinks | keys | sort | join(\",\")" "movies,tv"
  contains "cfg: orphan skips incomplete" "$f" "$cfg | .orphaned.exclude_patterns" "/data/torrents/incomplete/**"
  contains "cfg: orphan skips music"      "$f" "$cfg | .orphaned.exclude_patterns" "/data/torrents/music/**"
  eq "cfg: recycle bin on"         "$f" "$cfg | .recyclebin.enabled" "true"
  eq "cfg: recycle 7 days"         "$f" "$cfg | .recyclebin.empty_after_x_days" "7"
  eq "cfg: only one cleanup group" "$f" "$cfg | $cleanup | length" "1"
  eq "cfg: cleanup group is noHL"  "$f" "$cfg | $cleanup | .[0].value.include_all_tags | join(\",\")" "noHL"
  eq "cfg: cleanup group tv+movies" "$f" "$cfg | $cleanup | .[0].value.categories | sort | join(\",\")" "movies,tv"
  eq "cfg: cleanup after 7 days"   "$f" "$cfg | $cleanup | .[0].value.max_seeding_time" "7d"
  eq "cfg: no catch-all group"     "$f" "$cfg | .share_limits | to_entries | map(select(.value | has(\"include_all_tags\") | not)) | length" "0"
  local np="$MEDIA/qbit-manage/networkpolicy.yaml"
  eq "qbm CNP: egress dns+qbt"     "$np" '[.spec.egress[].toEndpoints[0].matchLabels | (.["k8s-app"] // .["app.kubernetes.io/name"])] | sort | join(",")' "kube-dns,qbittorrent"
  eq "qbm CNP: qbt port 8080"      "$np" '.spec.egress[] | select(.toEndpoints[0].matchLabels["app.kubernetes.io/name"] == "qbittorrent") | .toPorts[0].ports[0].port' "8080"
}

test_storage() {
  local d="$MEDIA/storage"
  eq "PV: Retain"                     "$d/pv.yaml" '.spec.persistentVolumeReclaimPolicy' "Retain"
  eq "PV: pinned to media/media-data" "$d/pv.yaml" '.spec.claimRef.namespace + "/" + .spec.claimRef.name' "media/media-data"
  eq "PV: TrueNAS NFS server"         "$d/pv.yaml" '.spec.nfs.server' "192.168.20.2"
  eq "PV: IOPSicle/media export"      "$d/pv.yaml" '.spec.nfs.path' "/mnt/IOPSicle/media"
  eq "PV: no StorageClass"            "$d/pv.yaml" '.spec.storageClassName' ""
  eq "PV: never pruned or deleted"    "$d/pv.yaml" '.metadata.annotations["argocd.argoproj.io/sync-options"]' "Prune=false,Delete=false"
  eq "PV: RWX"                        "$d/pv.yaml" '.spec.accessModes[0]' "ReadWriteMany"
  eq "PVC: binds the PV by name"      "$d/pvc.yaml" '.spec.volumeName' "media-data"
  eq "PVC: never pruned or deleted"   "$d/pvc.yaml" '.metadata.annotations["argocd.argoproj.io/sync-options"]' "Prune=false,Delete=false"
  eq "App: prune disabled"            "$d/application.yaml" '.spec.syncPolicy.automated.prune' "false"
  eq "App: namespace is privileged"   "$d/application.yaml" '.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/enforce"]' "privileged"
  eq "App: no restricted warnings"    "$d/application.yaml" '.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/warn"]' "privileged"
  eq "App: no restricted audit"       "$d/application.yaml" '.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/audit"]' "privileged"
  eq "App: creates the namespace"     "$d/application.yaml" '.spec.syncPolicy.syncOptions[0]' "CreateNamespace=true"
  contains "Alert: watches IOPSicle/media" "$d/alertrules.yaml" '.spec.groups[0].rules[0].expr' 'dataset="IOPSicle/media"'
}

apps=("$@")
if [[ ${#apps[@]} -eq 0 ]]; then
  # Every app directory that exists so far and has a test_ function here.
  for d in "$MEDIA"/*/; do
    name=$(basename "$d")
    declare -F "test_${name//-/_}" > /dev/null && apps+=("$name")
  done
fi

for app in "${apps[@]}"; do
  echo "== $app"
  "test_${app//-/_}"
done

if (( FAILS > 0 )); then
  echo "$FAILS assertion(s) failed"
  exit 1
fi
echo "all assertions passed"
