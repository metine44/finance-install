#!/usr/bin/env bash
# Installs Paperless-ngx, the document archive, next to Finance on the same Ubuntu VM: Compose file,
# HTTPS through the same Caddy, nightly export, the `paperless` command, and an admin login.
# Safe to run again: it keeps an existing setup, its version and all documents.
#
#   curl -fsSL https://raw.githubusercontent.com/metine44/finance-install/main/paperless.sh | sudo bash
#
# It asks for what it needs and takes Finance's choice (lan, domain, proxy) as the default.
# To run without questions, set these before `bash`:
#   PAPERLESS_HTTPS    lan | domain | proxy
#   PAPERLESS_DOMAIN   for domain: the name pointing to this VM, e.g. docs.example.org
#   PAPERLESS_PROXY    for proxy: address of the reverse proxy allowed to reach port 8000
#   PAPERLESS_URL      for proxy: the address people open, e.g. https://docs.example.org
#   PAPERLESS_VERSION  a version to install instead of the newest
#
# This file holds no secrets and is published on purpose.
set -euo pipefail

DIR="${PAPERLESS_DIR:-/opt/paperless}"
IMAGE=ghcr.io/paperless-ngx/paperless-ngx
LAN_PORT=8443 # Finance has 443 in the home network; Paperless gets its own port on the same address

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
lan_ip() { hostname -I | awk '{print $1}'; }

# ---------------------------------------------------------------- checks
[ "$(id -u)" -eq 0 ] || die "Bitte mit sudo starten: curl … | sudo bash"
# shellcheck disable=SC1091
. /etc/os-release
[ "${ID:-}" = ubuntu ] || [ "${ID:-}" = debian ] || die "Nur Ubuntu oder Debian werden unterstützt (gefunden: ${PRETTY_NAME:-unbekannt})."
missing=()
for tool in curl:curl openssl:openssl python3:python3 cron:cron; do
	command -v "${tool%%:*}" >/dev/null || missing+=("${tool#*:}")
done
if [ ${#missing[@]} -gt 0 ]; then apt-get update -qq && apt-get install -y -qq "${missing[@]}" >/dev/null; fi

say "Paperless-Installation auf $(hostname) (${PRETTY_NAME})"
mem_mb=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
if [ "$mem_mb" -lt 3500 ]; then
	info "Hinweis: nur ${mem_mb} MB Arbeitsspeicher. Mit Finance zusammen sind 4 GB angenehm;"
	info "die Texterkennung großer Scans braucht kurzzeitig bis zu 1,5 GB."
fi
free_gb=$(df -Pk /opt | awk 'NR==2 {print int($4/1024/1024)}')
[ "$free_gb" -ge 10 ] || die "Nur ${free_gb} GB frei unter /opt. Gebraucht werden mindestens 10 GB (Dokumente + nächtlicher Export)."

# ---------------------------------------------------------------- questions first, work after
existing=no
[ -f "$DIR/compose.yaml" ] && existing=yes
[ "$existing" = yes ] && info "Vorhandene Installation in $DIR gefunden. Sie wird übernommen, die Dokumente bleiben."

if [ -f "$DIR/install.env" ]; then
	# shellcheck disable=SC1091
	. "$DIR/install.env"
	info "Erreichbarkeit wie bisher: $PAPERLESS_HTTPS ${PAPERLESS_URL:-}"
else
	finance_https="" finance_domain=""
	if [ -f /opt/finance/install.env ]; then
		finance_https=$(sed -n 's/^FINANCE_HTTPS=//p' /opt/finance/install.env)
		finance_domain=$(sed -n 's/^FINANCE_DOMAIN=//p' /opt/finance/install.env)
	fi
	echo
	info "Wie soll Paperless erreichbar sein?"
	info "  lan     nur im Heimnetz: https://$(lan_ip):${LAN_PORT}, Zertifikat von Caddy (wie Finance)"
	info "  domain  eigene Domain, Caddy holt das Zertifikat"
	info "  proxy   hinter einem vorhandenen Reverse-Proxy"
	ask PAPERLESS_HTTPS "lan, domain oder proxy" "${finance_https:-lan}"
	case "$PAPERLESS_HTTPS" in
		lan)
			# Same address as Finance, so devices that trust Caddy's certificate already trust this one.
			host="${finance_domain:-$(lan_ip)}"
			[ "$finance_https" = lan ] || host=$(lan_ip)
			PAPERLESS_URL="https://${host}:${LAN_PORT}" ;;
		domain)
			ask PAPERLESS_DOMAIN "Domain für Paperless, z. B. docs.example.org"
			PAPERLESS_URL="https://${PAPERLESS_DOMAIN}" ;;
		proxy)
			ask PAPERLESS_PROXY "Adresse des Proxys, z. B. 192.168.1.5"
			ask PAPERLESS_URL "Adresse, die man im Browser öffnet, z. B. https://docs.example.org" ;;
		*) die "Unbekannte Wahl: $PAPERLESS_HTTPS (lan, domain oder proxy)" ;;
	esac
fi
PAPERLESS_URL="${PAPERLESS_URL%/}"

# ---------------------------------------------------------------- Docker
say "Docker"
if snap list docker >/dev/null 2>&1; then
	die "Docker ist als Snap installiert. Das macht mit Volumes Ärger. Entferne es (sudo snap remove docker) und starte neu."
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
	echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$ID ${UBUNTU_CODENAME:-$VERSION_CODENAME} stable" >/etc/apt/sources.list.d/docker.list
	apt-get update -qq
	apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null
fi
systemctl enable --now docker >/dev/null 2>&1 || true
info "$(docker --version), $(docker compose version --short)"

# ---------------------------------------------------------------- version
say "Version"
latest_version() {
	curl -fsSL https://api.github.com/repos/paperless-ngx/paperless-ngx/releases/latest |
		python3 -c 'import json, sys; print(json.load(sys.stdin)["tag_name"].lstrip("v"))'
}
if [ "$existing" = yes ]; then
	installed=$(sed -n "s#^\s*image: ${IMAGE}:##p" "$DIR/compose.yaml" | head -1)
	if [ -n "${PAPERLESS_VERSION:-}" ] && [ "$PAPERLESS_VERSION" != "$installed" ]; then
		info "Installiert ist $installed. Ein Wechsel geht mit Sicherung über: sudo paperless update $PAPERLESS_VERSION"
	fi
	PAPERLESS_VERSION=$installed
else
	PAPERLESS_VERSION="${PAPERLESS_VERSION:-$(latest_version)}" || die "Die neueste Version ließ sich nicht abfragen. Setze PAPERLESS_VERSION, z. B. PAPERLESS_VERSION=3.5.1."
fi
[ -n "$PAPERLESS_VERSION" ] || die "Keine Version gefunden."
info "Paperless-ngx $PAPERLESS_VERSION"
docker pull -q "$IMAGE:$PAPERLESS_VERSION" >/dev/null || die "Das Image $IMAGE:$PAPERLESS_VERSION gibt es nicht."

# ---------------------------------------------------------------- files
say "Dateien in $DIR"
install -d -m 0755 "$DIR"
# The container runs as uid 1000, which is also the first user on Ubuntu: that user can copy
# files straight into consume/ with scp.
for sub in data media export consume; do install -d -o 1000 -g 1000 -m 0750 "$DIR/$sub"; done
chmod 0770 "$DIR/consume"
install -d -m 0700 "$DIR/backups"

if [ "$existing" = no ]; then
	cat >"$DIR/compose.yaml" <<EOF
# Written by paperless.sh. \`paperless update\` changes the version below; settings are in
# paperless.env (rewritten by the installer) and custom.env (yours, kept).
name: paperless
services:
  broker:
    image: docker.io/valkey/valkey:9-alpine
    restart: unless-stopped
    volumes:
      - redisdata:/data
    mem_limit: 128m
  webserver:
    image: ${IMAGE}:${PAPERLESS_VERSION}
    restart: unless-stopped
    depends_on:
      - broker
    volumes:
      - ./data:/usr/src/paperless/data
      - ./media:/usr/src/paperless/media
      - ./export:/usr/src/paperless/export
      - ./consume:/usr/src/paperless/consume
    env_file:
      - paperless.env
      - custom.env
    environment:
      PAPERLESS_REDIS: redis://broker:6379
      PAPERLESS_DBENGINE: sqlite
    # Keeps Finance alive while a large scan is read. Raise it if big documents fail.
    mem_limit: 1536m
    logging:
      driver: json-file
      options:
        max-size: 10m
        max-file: '3'
volumes:
  redisdata:
EOF
fi

secret=$(sed -n 's/^PAPERLESS_SECRET_KEY=//p' "$DIR/paperless.env" 2>/dev/null || true)
[ -n "$secret" ] || secret=$(openssl rand -hex 48)
threads=1
[ "$(nproc)" -ge 4 ] && threads=2
umask 077
cat >"$DIR/paperless.env" <<EOF
# Written by paperless.sh on every run. Put your own settings into custom.env.
PAPERLESS_SECRET_KEY=${secret}
PAPERLESS_URL=${PAPERLESS_URL}
PAPERLESS_TIME_ZONE=Europe/Berlin
PAPERLESS_OCR_LANGUAGE=deu+eng
PAPERLESS_TASK_WORKERS=1
PAPERLESS_THREADS_PER_WORKER=${threads}
PAPERLESS_WEBSERVER_WORKERS=1
# Stored files get readable paths: 2026/Finanzamt/Steuerbescheid 2025.pdf
PAPERLESS_FILENAME_FORMAT={{ created_year }}/{{ correspondent }}/{{ title }}
PAPERLESS_FILENAME_FORMAT_REMOVE_NONE=true
# Folders copied into consume/ become tags: consume/Haus/Rechnung.pdf gets the tag "Haus".
PAPERLESS_CONSUMER_RECURSIVE=true
PAPERLESS_CONSUMER_SUBDIRS_AS_TAGS=true
EOF
[ -f "$DIR/custom.env" ] || printf '# Your own Paperless settings, kept by the installer. See https://docs.paperless-ngx.com/configuration/\n' >"$DIR/custom.env"
umask 022

{
	if [ "$PAPERLESS_HTTPS" = proxy ]; then
		echo "# The proxy ${PAPERLESS_PROXY} reaches Paperless on the home network."
		echo "services:"
		echo "  webserver:"
		echo "    ports:"
		echo "      - '$(lan_ip):8000:8000'"
	else
		echo "# Only Caddy on this VM reaches Paperless."
		echo "services:"
		echo "  webserver:"
		echo "    ports:"
		echo "      - '127.0.0.1:8000:8000'"
	fi
} >"$DIR/compose.override.yaml"

{
	echo "PAPERLESS_HTTPS=$PAPERLESS_HTTPS"
	echo "PAPERLESS_URL=$PAPERLESS_URL"
	echo "PAPERLESS_DOMAIN=${PAPERLESS_DOMAIN:-}"
	echo "PAPERLESS_PROXY=${PAPERLESS_PROXY:-}"
} >"$DIR/install.env"
(cd "$DIR" && docker compose config -q) || die "compose.yaml ist ungültig."
printf 'PAPERLESS_DIR=%s\n' "$DIR" >/etc/default/paperless

# ---------------------------------------------------------------- the paperless command
cat >/usr/local/bin/paperless <<'CLI'
#!/usr/bin/env bash
# The `paperless` command on the VM. Written by paperless.sh; running the installer again renews it.
set -euo pipefail
# shellcheck disable=SC1091
[ -r /etc/default/paperless ] && . /etc/default/paperless
DIR="${PAPERLESS_DIR:-/opt/paperless}"
IMAGE=ghcr.io/paperless-ngx/paperless-ngx

say() { printf '\033[1m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die() { printf '\033[31mFehler: %s\033[0m\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Bitte mit sudo: sudo paperless ${1:-help}"
[ -f "$DIR/compose.yaml" ] || die "Keine Installation in $DIR. Zuerst paperless.sh ausführen."
cd "$DIR"

compose() { docker compose "$@"; }
current_version() { sed -n "s#^\s*image: ${IMAGE}:##p" compose.yaml | head -1; }
set_version() { sed -i "s#^\(\s*image: \)${IMAGE}:.*#\1${IMAGE}:$1#" compose.yaml; }
major() { echo "${1%%.*}"; }
latest_version() {
	curl -fsSL https://api.github.com/repos/paperless-ngx/paperless-ngx/releases/latest |
		python3 -c 'import json, sys; print(json.load(sys.stdin)["tag_name"].lstrip("v"))'
}

health() {
	local id
	id=$(compose ps -q webserver 2>/dev/null || true)
	[ -n "$id" ] || { echo missing; return; }
	docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$id" 2>/dev/null || echo missing
}

wait_healthy() { # up to 10 minutes: the first start and updates migrate the database
	local status i
	for i in $(seq 1 120); do
		status=$(health)
		case "$status" in
			healthy) return 0 ;;
			unhealthy|exited|dead|missing) [ "$i" -gt 6 ] && return 1 ;;
		esac
		sleep 5
	done
	return 1
}

start() {
	compose up -d --remove-orphans
	say "Warte, bis Paperless bereit ist (beim ersten Start einige Minuten) …"
	wait_healthy || die "Paperless wurde nicht bereit. Protokoll: sudo paperless logs"
	info "läuft"
}

backup() {
	# A complete export with documents, tags, correspondents and users that document_importer can
	# read back. Only changed files are written; files of deleted documents are removed.
	[ "$(health)" = healthy ] || die "Paperless läuft nicht; der Export braucht es. sudo paperless start"
	say "Export nach $DIR/export"
	compose exec -T webserver document_exporter ../export --delete --no-progress-bar
	date -Is >"$DIR/backups/last-export"
	info "fertig ($(du -sh "$DIR/export" | cut -f1))"
}

update() {
	local current target snapshot
	current=$(current_version)
	if [ -n "${1:-}" ]; then
		target=$1
	else
		target=$(latest_version) || die "Die neueste Version ließ sich nicht abfragen."
		if [ "$(major "$target")" != "$(major "$current")" ]; then
			info "Neue Hauptversion $target verfügbar (installiert: $current)."
			info "Erst die Hinweise lesen: https://github.com/paperless-ngx/paperless-ngx/releases"
			info "Dann gezielt: sudo paperless update $target"
			return 0
		fi
	fi
	[ "$target" != "$current" ] || { info "Paperless $current ist aktuell."; return 0; }

	say "Update $current → $target"
	docker pull -q "$IMAGE:$target" >/dev/null || die "Das Image $IMAGE:$target gibt es nicht."
	backup
	# The new version migrates the database on start, and the old one cannot read it afterwards.
	# A copy of data/ taken while Paperless is stopped makes the way back possible.
	compose stop webserver
	snapshot="$DIR/backups/data-before-$target.tar.gz"
	tar -C "$DIR" -czf "$snapshot" data
	ls -1t "$DIR"/backups/data-before-*.tar.gz | tail -n +4 | xargs -r rm -f
	cp compose.yaml "compose.yaml.before-$target"
	set_version "$target"
	compose up -d
	if wait_healthy; then
		info "Paperless $target läuft. Vorher: $current (Daten in $snapshot)"
		return 0
	fi
	say "Paperless $target wurde nicht bereit. Zurück zu $current …"
	compose stop webserver
	rm -rf "$DIR/data" && tar -C "$DIR" -xzf "$snapshot"
	cp "compose.yaml.before-$target" compose.yaml
	compose up -d
	wait_healthy || die "Auch $current startet nicht mehr. Protokoll: sudo paperless logs"
	die "Update abgebrochen, $current läuft wieder. Protokoll des Versuchs: sudo paperless logs"
}

create_admin() { # NAME PASSWORD. Straight through manage.py: the image's createsuperuser helper drops -e variables.
	compose exec -T --user paperless -e DJANGO_SUPERUSER_PASSWORD="$2" webserver \
		python3 manage.py createsuperuser --noinput --username "$1" --email "$1@localhost"
}

admin() { # creates a further admin, e.g. after a lost password
	local name=${1:-} password
	[ -n "$name" ] || die "Name fehlt: sudo paperless admin NAME"
	password=$(openssl rand -base64 18 | tr -d '/+=')
	create_admin "$name" "$password" >/dev/null
	info "Admin '$name' angelegt. Passwort: $password  (nach der Anmeldung ändern)"
}

case "${1:-help}" in
	start) start ;;
	stop) compose stop ;;
	restart) compose restart; wait_healthy && info "läuft" || die "Paperless wurde nicht bereit." ;;
	update) update "${2:-}" ;;
	backup) date '+%F %T'; backup ;;
	status)
		info "Version: $(current_version)   Zustand: $(health)"
		info "Dokumente: $(du -sh media | cut -f1)   Export: $(du -sh export | cut -f1)   letzter Export: $(cat backups/last-export 2>/dev/null || echo nie)"
		info "Adresse: $(sed -n 's/^PAPERLESS_URL=//p' paperless.env)" ;;
	versions)
		info "Installiert: $(current_version)"
		curl -fsSL 'https://api.github.com/repos/paperless-ngx/paperless-ngx/releases?per_page=8' |
			python3 -c 'import json, sys; [print("    " + r["tag_name"].lstrip("v")) for r in json.load(sys.stdin) if not r["prerelease"]]' ;;
	logs) compose logs --tail "${2:-200}" webserver ;;
	admin) admin "${2:-}" ;;
	help|*)
		cat <<'HELP'
  sudo paperless status            Version, Zustand, Größe, letzter Export
  sudo paperless update [VERSION]  Export, Update, bei Fehler zurück zur alten Version
  sudo paperless backup            Export nach /opt/paperless/export (läuft auch jede Nacht um 02:45)
  sudo paperless versions          verfügbare Versionen
  sudo paperless logs [N]          die letzten N Zeilen des Protokolls
  sudo paperless admin NAME        einen weiteren Admin mit neuem Passwort anlegen
  sudo paperless start|stop|restart
HELP
		;;
esac
CLI
chmod 0755 /usr/local/bin/paperless
info "Befehl 'paperless' installiert (sudo paperless help)"

# ---------------------------------------------------------------- HTTPS
say "HTTPS ($PAPERLESS_HTTPS)"
if [ "$PAPERLESS_HTTPS" = proxy ]; then
	info "Der Proxy ${PAPERLESS_PROXY} muss auf http://$(lan_ip):8000 weiterleiten und Uploads bis 256 MB erlauben."
	info "Wichtig: Docker umgeht ufw. Erlaube Port 8000 in der Proxmox-Firewall nur für ${PAPERLESS_PROXY}."
else
	if ! command -v caddy >/dev/null; then
		info "Installiere Caddy aus seiner offiziellen Paketquelle …"
		apt-get install -y -qq debian-keyring debian-archive-keyring apt-transport-https gnupg >/dev/null
		curl -1sLf https://dl.cloudsmith.io/public/caddy/stable/gpg.key | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
		curl -1sLf https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt >/etc/apt/sources.list.d/caddy-stable.list
		chmod o+r /usr/share/keyrings/caddy-stable-archive-keyring.gpg /etc/apt/sources.list.d/caddy-stable.list
		apt-get update -qq && apt-get install -y -qq caddy >/dev/null
	fi
	if [ "$PAPERLESS_HTTPS" = lan ]; then site="$PAPERLESS_URL"; tls=$'\ttls internal\n'; else site="${PAPERLESS_URL#https://}"; tls=""; fi
	printf '%s {\n%s\trequest_body {\n\t\tmax_size 256MB\n\t}\n\treverse_proxy 127.0.0.1:8000\n}\n' "$site" "$tls" >/etc/caddy/paperless.caddy
	# Keep any other sites in the Caddyfile; replace only Caddy's stock example.
	if grep -q 'The Caddyfile is an easy way to configure your Caddy web server' /etc/caddy/Caddyfile 2>/dev/null; then
		echo 'import /etc/caddy/paperless.caddy' >/etc/caddy/Caddyfile
	elif ! grep -qx 'import /etc/caddy/paperless.caddy' /etc/caddy/Caddyfile; then
		echo 'import /etc/caddy/paperless.caddy' >>/etc/caddy/Caddyfile
	fi
	caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1 || die "Die Caddy-Konfiguration ist ungültig: caddy validate --config /etc/caddy/Caddyfile"
	systemctl enable caddy >/dev/null 2>&1; systemctl reload-or-restart caddy
	info "Caddy leitet ${site} an Paperless weiter"
fi

# ---------------------------------------------------------------- nightly export
say "Nächtlicher Export"
cat >/etc/cron.d/paperless-backup <<'EOF'
# Written by paperless.sh. Export every night at 02:45, after Finance's backup at 02:30.
45 2 * * * root /usr/local/bin/paperless backup >>/var/log/paperless-backup.log 2>&1
EOF
info "täglich 02:45 nach $DIR/export, Protokoll in /var/log/paperless-backup.log"

# ---------------------------------------------------------------- start
say "Start"
paperless start

say "Fertig: Paperless-ngx $PAPERLESS_VERSION läuft"
if [ "$existing" = no ] || [ ! -f "$DIR/backups/admin-created" ]; then
	admin_password=$(openssl rand -base64 18 | tr -d '/+=')
	if (cd "$DIR" && docker compose exec -T --user paperless -e DJANGO_SUPERUSER_PASSWORD="$admin_password" webserver \
		python3 manage.py createsuperuser --noinput --username admin --email admin@localhost >/dev/null 2>&1); then
		date -Is >"$DIR/backups/admin-created"
		info "Öffne $PAPERLESS_URL und melde dich an:"
		info "  Benutzer: admin   Passwort: $admin_password"
		info "Ändere das Passwort danach (oben rechts → Profil) und lege unter Einstellungen →"
		info "Benutzer & Gruppen ein Konto für jede Person an. Dieses Passwort wird nicht gespeichert."
	else
		info "Den Admin konnte ich nicht anlegen. Nachholen mit: sudo paperless admin admin"
	fi
else
	info "Öffne $PAPERLESS_URL"
fi
info "Vorhandene PDFs übernehmen, vom Windows-PC aus (Ordnernamen werden zu Tags):"
info "  scp -r C:\\Pfad\\zu\\Haus ${SUDO_USER:-<user>}@$(lan_ip):$DIR/consume/"
if [ "$PAPERLESS_HTTPS" = lan ] && [ ! -f /opt/finance/install.env ]; then
	root_crt=/var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt
	for _ in $(seq 1 15); do [ -f "$root_crt" ] && break; sleep 1; done
	cp "$root_crt" /tmp/caddy-root.crt 2>/dev/null && chmod 644 /tmp/caddy-root.crt || true
	info "Damit Browser nicht warnen, braucht jedes Gerät einmal Caddys Stammzertifikat:"
	info "  scp ${SUDO_USER:-<user>}@$(lan_ip):/tmp/caddy-root.crt \$HOME\\Downloads\\"
elif [ "$PAPERLESS_HTTPS" = lan ]; then
	info "Das Zertifikat stammt von derselben Caddy-Stelle wie bei Finance; Geräte, die Finance"
	info "ohne Warnung öffnen, öffnen auch Paperless ohne Warnung."
fi
info "Sicherung außer Haus (verschlüsselt nach Google Drive): siehe cloud-backup.sh"
info "Updates: sudo paperless update   ·   Übersicht: sudo paperless help"
