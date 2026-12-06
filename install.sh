#!/usr/bin/env bash
# Installs Finance on an Ubuntu VM: Docker, registry login, Compose file, HTTPS, backups, the
# `finance` command, and the first start. Safe to run again: it keeps an existing setup and data.
#
#   curl -fsSL https://raw.githubusercontent.com/metine44/finance-install/main/install.sh | sudo bash
#
# It asks for what it needs. To run without questions, set these before `bash`:
#   GHCR_TOKEN       read-only token (classic, scope read:packages) for the private image
#   FINANCE_HTTPS    domain | lan | proxy
#   FINANCE_DOMAIN   for domain: the name pointing to this VM, e.g. finance.example.org
#   FINANCE_PROXY    for proxy: address of the reverse proxy allowed to reach port 3000
#   FINANCE_VERSION  a version to install instead of the newest
#
# This file holds no secrets and is published on purpose. The application itself stays private.
set -euo pipefail

IMAGE_REPO="${FINANCE_IMAGE_REPO:-ghcr.io/metine44/finance}"
REGISTRY="${IMAGE_REPO%%/*}"
REGISTRY_USER="${FINANCE_REGISTRY_USER:-metine44}"
export FINANCE_IMAGE_REPO="$IMAGE_REPO" FINANCE_DIR="${FINANCE_DIR:-/opt/finance}"
DIR=$FINANCE_DIR

say() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die() { printf '\n\033[31mFehler: %s\033[0m\n' "$*" >&2; exit 1; }
ask() { # ask VAR "question" [default] — reads from the terminal even when piped
	local var=$1 question=$2 default=${3:-} answer
	if [ -n "${!var:-}" ]; then return; fi
	[ -r /dev/tty ] || die "$var fehlt und es gibt kein Terminal für eine Rückfrage."
	if [ -n "$default" ]; then question="$question [$default]"; fi
	read -r -p "    $question: " answer </dev/tty
	printf -v "$var" '%s' "${answer:-$default}"
}
ask_secret() {
	local var=$1 question=$2 answer
	if [ -n "${!var:-}" ]; then return; fi
	[ -r /dev/tty ] || die "$var fehlt und es gibt kein Terminal für eine Rückfrage."
	read -r -s -p "    $question: " answer </dev/tty; echo
	printf -v "$var" '%s' "$answer"
}

# ---------------------------------------------------------------- checks
[ "$(id -u)" -eq 0 ] || die "Bitte mit sudo starten: curl … | sudo bash"
# shellcheck disable=SC1091
. /etc/os-release
[ "${ID:-}" = ubuntu ] || [ "${ID:-}" = debian ] || die "Nur Ubuntu oder Debian werden unterstützt (gefunden: ${PRETTY_NAME:-unbekannt})."
[ "$(dpkg --print-architecture)" = amd64 ] || die "Das Image gibt es nur für amd64."
missing=()
for tool in curl:curl openssl:openssl python3:python3 cron:cron; do
	command -v "${tool%%:*}" >/dev/null || missing+=("${tool#*:}")
done
if [ ${#missing[@]} -gt 0 ]; then apt-get update -qq && apt-get install -y -qq "${missing[@]}" >/dev/null; fi

say "Finance-Installation auf $(hostname) (${PRETTY_NAME})"
mem_mb=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
[ "$mem_mb" -ge 1500 ] || info "Hinweis: nur ${mem_mb} MB Arbeitsspeicher. 2 GB sind angenehmer."
free_gb=$(df -Pk /var/lib | awk 'NR==2 {print int($4/1024/1024)}')
[ "$free_gb" -ge 5 ] || die "Nur ${free_gb} GB frei unter /var/lib. Es werden mindestens 5 GB gebraucht."

# ---------------------------------------------------------------- questions first, work after
existing=no
[ -f "$DIR/compose.yaml" ] && existing=yes
if [ "$existing" = yes ]; then
	info "Vorhandene Installation in $DIR gefunden. Sie wird übernommen, die Daten bleiben."
fi

if [ ! -f "$DIR/install.env" ]; then
	echo
	info "Wie soll die App erreichbar sein? Die Anmeldung braucht HTTPS."
	info "  domain  eigene Domain, Caddy holt das Zertifikat (Ports 80/443 an diese VM weiterleiten)"
	info "  lan     nur im Heimnetz, über https://<IP dieser VM> mit eigenem Zertifikat"
	info "  proxy   ein vorhandener Reverse Proxy auf einem anderen Rechner (z. B. Nginx Proxy Manager)"
	ask FINANCE_HTTPS "Auswahl (domain/lan/proxy)" lan
	case "$FINANCE_HTTPS" in
		domain) ask FINANCE_DOMAIN "Domain, z. B. finance.example.org" ;;
		lan) FINANCE_DOMAIN="${FINANCE_DOMAIN:-$(hostname -I | awk '{print $1}')}" ;;
		proxy) ask FINANCE_PROXY "IP-Adresse des Reverse Proxy" ;;
		*) die "Unbekannte Auswahl: $FINANCE_HTTPS" ;;
	esac
else
	# shellcheck disable=SC1091
	. "$DIR/install.env"
	info "Erreichbarkeit wie bisher: $FINANCE_HTTPS ${FINANCE_DOMAIN:-}${FINANCE_PROXY:-}"
fi

# ---------------------------------------------------------------- Docker
say "Docker"
if snap list docker >/dev/null 2>&1; then
	die "Docker ist als Snap installiert. Das macht mit Volumes Ärger. Entferne es (sudo snap remove docker), wenn nichts anderes daran hängt, und starte die Installation neu."
fi
if command -v docker >/dev/null && ! docker compose version >/dev/null 2>&1; then
	die "Docker ist da, aber ohne Compose (Ubuntus docker.io). Ersetze es: sudo apt-get remove -y docker.io docker-compose docker-compose-v2 containerd runc — Volumes bleiben erhalten. Dann neu starten."
fi
if ! command -v docker >/dev/null; then
	info "Installiere Docker aus der offiziellen Paketquelle …"
	apt-get update -qq
	apt-get install -y -qq ca-certificates curl >/dev/null
	install -m 0755 -d /etc/apt/keyrings
	curl -fsSL "https://download.docker.com/linux/$ID/gpg" -o /etc/apt/keyrings/docker.asc
	chmod a+r /etc/apt/keyrings/docker.asc
	echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$ID ${UBUNTU_CODENAME:-$VERSION_CODENAME} stable" >/etc/apt/sources.list.d/docker.list
	apt-get update -qq
	apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null
fi
systemctl enable --now docker >/dev/null 2>&1 || true
info "$(docker --version), $(docker compose version --short)"

if [ "$(systemd-detect-virt 2>/dev/null || true)" = kvm ] && ! dpkg -s qemu-guest-agent >/dev/null 2>&1; then
	info "Proxmox-VM erkannt: installiere den QEMU Guest Agent für saubere Snapshots …"
	apt-get install -y -qq qemu-guest-agent >/dev/null && systemctl enable --now qemu-guest-agent >/dev/null 2>&1 || true
fi

# ---------------------------------------------------------------- registry
say "Anmeldung an der Registry $REGISTRY"
registry_ok() { docker pull -q "$1" >/dev/null 2>&1; }
logged_in=no
grep -q "\"$REGISTRY\"" /root/.docker/config.json 2>/dev/null && logged_in=yes
if [ "$logged_in" = no ] || [ -n "${GHCR_TOKEN:-}" ]; then
	info "Gebraucht wird ein Token (classic) nur mit dem Recht read:packages."
	ask_secret GHCR_TOKEN "Token (ghp_…, wird nicht angezeigt)"
	printf '%s' "$GHCR_TOKEN" | docker login "$REGISTRY" -u "$REGISTRY_USER" --password-stdin >/dev/null || die "Anmeldung abgelehnt. Prüfe das Token und sein Recht read:packages."
fi
info "angemeldet"

# ---------------------------------------------------------------- version
say "Version"
latest_version() {
	# Asks the registry for the tags, with the login Docker stored. Prefers stable versions.
	python3 - "$IMAGE_REPO" <<'PY'
import base64, json, re, sys, urllib.error, urllib.request
image = sys.argv[1]
registry, repo = image.split('/', 1)
scheme = 'http' if registry.startswith(('localhost', '127.')) else 'https'
auth = json.load(open('/root/.docker/config.json')).get('auths', {}).get(registry, {}).get('auth')
url = f'{scheme}://{registry}/v2/{repo}/tags/list?n=1000'
def get(headers):
    return json.load(urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=20))
try:
    body = get({})
except urllib.error.HTTPError as e:
    if e.code != 401 or not auth:
        raise
    challenge = e.headers.get('WWW-Authenticate', '')
    if challenge.lower().startswith('bearer'):
        params = dict(re.findall(r'(\w+)="([^"]*)"', challenge))
        token_url = f"{params['realm']}?service={params.get('service', registry)}&scope=repository:{repo}:pull"
        token = json.load(urllib.request.urlopen(urllib.request.Request(token_url, headers={'Authorization': 'Basic ' + auth}), timeout=20))['token']
        body = get({'Authorization': 'Bearer ' + token})
    else:
        body = get({'Authorization': 'Basic ' + auth})
tags = [t for t in body.get('tags') or [] if re.fullmatch(r'\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?', t)]
def key(t):
    core, _, pre = t.partition('-')
    return (tuple(int(p) for p in core.split('.')), pre == '', pre)
stable = [t for t in tags if '-' not in t]
print(max(stable or tags, key=key) if tags else '')
PY
}
if [ "$existing" = yes ]; then
	# An installed version changes only through `finance update`, which backs up first.
	installed=$(sed -n "s#^\s*image: ${IMAGE_REPO}:##p" "$DIR/compose.yaml" | head -1)
	if [ -n "${FINANCE_VERSION:-}" ] && [ "$FINANCE_VERSION" != "$installed" ]; then
		info "Für einen Wechsel auf $FINANCE_VERSION danach: sudo finance update $FINANCE_VERSION"
	fi
	FINANCE_VERSION=$installed
	info "Behalte die installierte Version $FINANCE_VERSION. Aktualisieren mit: sudo finance update"
fi
if [ -z "${FINANCE_VERSION:-}" ]; then
	FINANCE_VERSION=$(latest_version) || die "Die Versionsliste konnte nicht geladen werden."
	[ -n "$FINANCE_VERSION" ] || die "In $IMAGE_REPO ist noch keine Version veröffentlicht."
fi
IMAGE="$IMAGE_REPO:$FINANCE_VERSION"
info "lade $IMAGE …"
registry_ok "$IMAGE" || die "$IMAGE konnte nicht geladen werden."

# ---------------------------------------------------------------- files in /opt/finance
say "Dateien in $DIR"
install -d -m 0755 "$DIR"
from_image() { docker run --rm --entrypoint cat "$IMAGE" "$1"; }
if [ "$existing" = no ]; then
	from_image /app/compose.example.yaml | sed "s#^\(\s*image: \).*#\1${IMAGE}#" >"$DIR/compose.yaml"
	info "compose.yaml angelegt"
fi

# The master key encrypts provider keys stored in the app. Created once, never replaced.
install -d -m 0750 -o 1000 -g 1000 "$DIR/secrets"
if [ ! -s "$DIR/secrets/app_master_key" ]; then
	openssl rand -base64 32 >"$DIR/secrets/app_master_key"
	info "Hauptschlüssel erzeugt: $DIR/secrets/app_master_key — bewahre eine Kopie außerhalb dieser VM auf."
fi
chown 1000:1000 "$DIR/secrets/app_master_key" && chmod 400 "$DIR/secrets/app_master_key"

# Local settings go in compose.override.yaml, which Compose reads on its own. compose.yaml stays
# identical to the example of its version, so new settings in a release are easy to compare.
{
	echo "# Written by install.sh. Local settings on top of compose.yaml."
	echo "services:"
	echo "  finance:"
	echo "    environment:"
	echo "      APP_MASTER_KEY_FILE: /run/secrets/app_master_key"
	if [ "$FINANCE_HTTPS" = domain ]; then
		echo "      BANK_CALLBACK_URL: https://${FINANCE_DOMAIN}/integrationen/bank/callback"
	fi
	echo "    secrets:"
	echo "      - app_master_key"
	if [ "$FINANCE_HTTPS" = proxy ]; then
		echo "    ports:"
		echo "      - '$(hostname -I | awk '{print $1}'):3000:3000'"
	fi
	echo "secrets:"
	echo "  app_master_key:"
	echo "    file: ./secrets/app_master_key"
} >"$DIR/compose.override.yaml"

{
	echo "FINANCE_HTTPS=$FINANCE_HTTPS"
	echo "FINANCE_DOMAIN=${FINANCE_DOMAIN:-}"
	echo "FINANCE_PROXY=${FINANCE_PROXY:-}"
} >"$DIR/install.env"

(cd "$DIR" && docker compose config -q) || die "compose.yaml ist ungültig."

printf 'FINANCE_DIR=%s\nFINANCE_IMAGE_REPO=%s\n' "$DIR" "$IMAGE_REPO" >/etc/default/finance

# The `finance` command comes from the image, so it always matches the installed version.
from_image /app/deploy/finance >/usr/local/bin/finance
chmod 0755 /usr/local/bin/finance
info "Befehl 'finance' installiert (sudo finance help)"

# ---------------------------------------------------------------- HTTPS
say "HTTPS ($FINANCE_HTTPS)"
if [ "$FINANCE_HTTPS" = proxy ]; then
	info "Der Proxy ${FINANCE_PROXY} muss auf http://$(hostname -I | awk '{print $1}'):3000 weiterleiten,"
	info "X-Forwarded-Proto/-Host/-For senden und Uploads bis 64 MB erlauben."
	info "Wichtig: Docker umgeht ufw. Erlaube Port 3000 in der Proxmox-Firewall nur für ${FINANCE_PROXY}."
else
	if ! command -v caddy >/dev/null; then
		if ss -ltnH '( sport = :80 or sport = :443 )' | grep -q .; then
			die "Port 80 oder 443 ist schon belegt. Nimm 'proxy' mit dem vorhandenen Proxy: FINANCE_HTTPS=proxy."
		fi
		info "Installiere Caddy aus seiner offiziellen Paketquelle …"
		apt-get install -y -qq debian-keyring debian-archive-keyring apt-transport-https gpg >/dev/null
		curl -1sLf https://dl.cloudsmith.io/public/caddy/stable/gpg.key | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
		curl -1sLf https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt >/etc/apt/sources.list.d/caddy-stable.list
		chmod o+r /usr/share/keyrings/caddy-stable-archive-keyring.gpg /etc/apt/sources.list.d/caddy-stable.list
		apt-get update -qq && apt-get install -y -qq caddy >/dev/null
	fi
	if [ "$FINANCE_HTTPS" = lan ]; then site="https://${FINANCE_DOMAIN}"; tls=$'\ttls internal\n'; else site="$FINANCE_DOMAIN"; tls=""; fi
	printf '%s {\n%s\trequest_body {\n\t\tmax_size 64MB\n\t}\n\treverse_proxy 127.0.0.1:3000\n}\n' "$site" "$tls" >/etc/caddy/finance.caddy
	# Keep any other sites in the Caddyfile; replace only Caddy's stock example.
	if grep -q 'The Caddyfile is an easy way to configure your Caddy web server' /etc/caddy/Caddyfile 2>/dev/null; then
		echo 'import /etc/caddy/finance.caddy' >/etc/caddy/Caddyfile
	elif ! grep -qx 'import /etc/caddy/finance.caddy' /etc/caddy/Caddyfile; then
		echo 'import /etc/caddy/finance.caddy' >>/etc/caddy/Caddyfile
	fi
	caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1 || die "Die Caddy-Konfiguration ist ungültig: caddy validate --config /etc/caddy/Caddyfile"
	systemctl enable caddy >/dev/null 2>&1; systemctl reload-or-restart caddy
	info "Caddy leitet ${site} an die App weiter"
fi

# ---------------------------------------------------------------- backups
say "Nächtliche Sicherung"
mkdir -p /etc/cron.d
cat >/etc/cron.d/finance-backup <<'EOF'
# Written by install.sh. App backup every night at 02:30; old ones are pruned by the app.
30 2 * * * root /usr/local/bin/finance backup >>/var/log/finance-backup.log 2>&1
EOF
info "täglich 02:30, Protokoll in /var/log/finance-backup.log"

# ---------------------------------------------------------------- start
say "Start"
finance start

url="https://${FINANCE_DOMAIN:-$(hostname -I | awk '{print $1}')}"
[ "$FINANCE_HTTPS" = proxy ] && url="die Adresse deines Proxys"
say "Fertig: Finance $FINANCE_VERSION läuft"
code=$(cd "$DIR" && docker compose logs finance 2>/dev/null | grep -o 'Einrichtungscode: [^ ]*' | tail -1 || true)
if [ -n "$code" ]; then
	info "Öffne $url und gib den Einrichtungscode ein: ${code#Einrichtungscode: }"
else
	info "Öffne $url und melde dich an."
fi
if [ "$FINANCE_HTTPS" = lan ]; then
	root_crt=/var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt
	for _ in $(seq 1 15); do [ -f "$root_crt" ] && break; sleep 1; done # Caddy creates it shortly after starting
	cp "$root_crt" /tmp/finance-root.crt 2>/dev/null && chmod 644 /tmp/finance-root.crt || true
	info "Damit Browser nicht warnen, braucht jedes Gerät einmal Caddys Stammzertifikat."
	info "Es liegt kopiert in /tmp/finance-root.crt. Auf dem Windows-PC holen mit:"
	info "  scp ${SUDO_USER:-<user>}@${FINANCE_DOMAIN}:/tmp/finance-root.crt \$HOME\\Downloads\\"
	info "Installieren: siehe docs/install.md, Abschnitt 'Home network only'."
fi
info "Noch in Proxmox: VM → Optionen → 'Start at boot' = Yes, und ein tägliches Backup der VM"
info "(Datacenter → Backup → Add, z. B. 03:30, Modus Snapshot)."
info "Updates: sudo finance update   ·   Übersicht: sudo finance help"
