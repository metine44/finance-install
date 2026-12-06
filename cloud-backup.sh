#!/usr/bin/env bash
# Copies the nightly backups of Finance and Paperless, encrypted, to Google Drive with rclone.
# Google sees only encrypted files with encrypted names. Files that disappear on the VM are moved
# into a dated folder on Drive and deleted only after KEEP_DELETED_DAYS.
#
# Set up once, from an SSH session that forwards port 53682 for the Google sign-in:
#   ssh -L 53682:127.0.0.1:53682 USER@VM
#   curl -fsSL https://raw.githubusercontent.com/metine44/finance-install/main/cloud-backup.sh | sudo bash -s setup
#
# Afterwards `sudo cloud-backup help`. This file holds no secrets and is published on purpose.
set -euo pipefail

SELF_URL=https://raw.githubusercontent.com/metine44/finance-install/main/cloud-backup.sh
# shellcheck disable=SC1091
[ -r /etc/default/cloud-backup ] && . /etc/default/cloud-backup
KEEP_DELETED_DAYS="${KEEP_DELETED_DAYS:-30}"
DRIVE_FOLDER="${DRIVE_FOLDER:-homeserver-backup}"
REMOTE=gdrive-crypt
STATE=/var/lib/cloud-backup
LOG=/var/log/cloud-backup.log

say() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die() { printf '\n\033[31mFehler: %s\033[0m\n' "$*" >&2; exit 1; }
tty_read() { [ -r /dev/tty ] || die "Kein Terminal für eine Rückfrage."; read -r "$@" </dev/tty; }

[ "$(id -u)" -eq 0 ] || die "Bitte mit sudo: sudo cloud-backup ${1:-help}"

configured() { command -v rclone >/dev/null && rclone listremotes 2>/dev/null | grep -qx "$REMOTE:"; }

# What goes to Drive: name on Drive → folder on the VM. Missing ones are skipped.
sources() {
	local volume
	volume=$(docker volume ls -q --filter label=com.docker.compose.project=finance --filter label=com.docker.compose.volume=finance-data 2>/dev/null | head -1 || true)
	if [ -n "$volume" ]; then echo "finance/backups $(docker volume inspect -f '{{.Mountpoint}}' "$volume")/backups"; fi
	# The master key and settings: without the key, encrypted fields in a Finance backup stay unreadable.
	[ -d /opt/finance ] && echo "finance/setup /opt/finance"
	[ -d /opt/paperless/export ] && echo "paperless/export /opt/paperless/export"
	[ -d /opt/paperless ] && echo "paperless/setup /opt/paperless"
	return 0
}
# Only the small files of the setup folders, not documents or databases already covered above.
setup_filter=(--include '/*.yaml' --include '/*.env' --include '/secrets/**' --exclude '*')

run() {
	configured || die "Noch nicht eingerichtet: sudo cloud-backup setup"
	exec 9>/run/cloud-backup.lock
	flock -n 9 || die "Läuft schon."
	local stamp name src failed=0 filter
	stamp=$(date +%F)
	install -d -m 0700 "$STATE"
	say "$(date '+%F %T') Sicherung nach Google Drive"
	while read -r name src; do
		if [ ! -d "$src" ] || [ -z "$(ls -A "$src" 2>/dev/null)" ]; then
			# An empty source would empty the copy on Drive; better to stop and look.
			info "$name: $src fehlt oder ist leer, übersprungen"; failed=1; continue
		fi
		filter=()
		[ "${name#*/}" = setup ] && filter=("${setup_filter[@]}")
		info "$name ← $src"
		if ! rclone sync "$src" "$REMOTE:current/$name" "${filter[@]}" \
			--backup-dir "$REMOTE:deleted/$stamp/$name" \
			--transfers 4 --stats-one-line --stats 0 --log-level NOTICE; then
			info "$name: fehlgeschlagen"; failed=1
		fi
	done < <(sources)
	# What was deleted or replaced on the VM stays on Drive for KEEP_DELETED_DAYS. Judged by the
	# dated folder, since moved files keep their old modification times.
	local cutoff day
	cutoff=$(date -d "-${KEEP_DELETED_DAYS} days" +%F)
	while read -r day; do
		day=${day%/}
		[[ "$day" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ && "$day" < "$cutoff" ]] || continue
		rclone purge "$REMOTE:deleted/$day" --log-level ERROR || true
	done < <(rclone lsf "$REMOTE:deleted" --dirs-only 2>/dev/null || true)
	if [ "$failed" = 0 ]; then
		date -Is >"$STATE/last-ok"
		info "fertig"
	else
		die "Nicht alles wurde gesichert. Protokoll: $LOG"
	fi
}

status() {
	configured || die "Noch nicht eingerichtet: sudo cloud-backup setup"
	local last age
	last=$(cat "$STATE/last-ok" 2>/dev/null || echo "")
	if [ -z "$last" ]; then
		info "Noch keine erfolgreiche Sicherung."
	else
		age=$(( ($(date +%s) - $(date -d "$last" +%s)) / 86400 ))
		info "Letzte erfolgreiche Sicherung: $last (vor $age Tagen)"
		[ "$age" -le 1 ] || info "Achtung: älter als einen Tag. Protokoll: $LOG"
	fi
	info "Auf Google Drive (entschlüsselt angezeigt):"
	rclone size "$REMOTE:current" 2>/dev/null | sed 's/^/      /' || true
	info "Gelöschtes aufbewahrt: $KEEP_DELETED_DAYS Tage"
}

keys() {
	configured || die "Noch nicht eingerichtet."
	local conf
	conf=$(rclone config file | tail -1)
	info "Diese beiden Passwörter entschlüsseln die Sicherung auf Google Drive."
	info "Passwort 1: $(rclone reveal "$(sed -n "/^\[$REMOTE\]/,/^\[/s/^password = //p" "$conf")")"
	info "Passwort 2: $(rclone reveal "$(sed -n "/^\[$REMOTE\]/,/^\[/s/^password2 = //p" "$conf")")"
}

restore() {
	local name=${1:-} target=${2:-}
	[ -n "$name" ] && [ -n "$target" ] || die "Aufruf: sudo cloud-backup restore finance/backups|finance/setup|paperless/export|paperless/setup ZIELORDNER"
	configured || die "Noch nicht eingerichtet. Auf einem neuen Rechner: setup mit den gespeicherten Passwörtern."
	[ ! -e "$target" ] || [ -z "$(ls -A "$target")" ] || die "$target ist nicht leer. Nimm einen neuen Ordner."
	say "Hole $name nach $target"
	rclone copy "$REMOTE:current/$name" "$target" --transfers 4 --stats-one-line --stats 10s
	info "fertig. Wie es weitergeht: docs/paperless.md bzw. docs/install.md, Abschnitt Wiederherstellen."
}

setup() {
	local restoring=no
	say "Google-Drive-Sicherung einrichten"
	if ! command -v rclone >/dev/null; then
		info "Installiere rclone (offizielles Installationsskript) …"
		command -v unzip >/dev/null || { apt-get update -qq && apt-get install -y -qq unzip >/dev/null; }
		curl -fsSL https://rclone.org/install.sh | bash >/dev/null
	fi
	info "$(rclone version | head -1)"

	# Install or renew this command itself, also when run through a pipe.
	if [ "$(readlink -f "$0" 2>/dev/null)" != /usr/local/bin/cloud-backup ]; then
		curl -fsSL "$SELF_URL" -o /usr/local/bin/cloud-backup && chmod 0755 /usr/local/bin/cloud-backup
	fi

	if configured; then
		info "Schon eingerichtet. Eine Probe läuft gleich; die Passwörter zeigt sudo cloud-backup keys."
	else
		if ! rclone listremotes | grep -qx 'gdrive:'; then
			say "Anmeldung bei Google"
			info "Diese SSH-Verbindung muss mit  ssh -L 53682:127.0.0.1:53682 …  geöffnet sein."
			info "Gleich erscheint ein Link mit http://127.0.0.1:53682/auth… — öffne ihn im Browser des PCs,"
			info "melde dich bei Google an und erlaube den Zugriff. rclone sieht dann nur Dateien, die es"
			info "selbst angelegt hat, nichts anderes aus deinem Drive."
			tty_read -p "    Weiter mit Enter (Abbrechen: Strg+C) "
			rclone config create gdrive drive scope=drive.file use_trash=false config_is_local=true \
				--auth-no-open-browser >/dev/null </dev/tty || die "Die Anmeldung hat nicht geklappt. Tunnel prüfen und neu starten."
			rclone lsd gdrive: >/dev/null || die "Google Drive antwortet nicht wie erwartet."
			info "verbunden"
		fi

		say "Verschlüsselung"
		local p1 p2 answer
		tty_read -p "    Gibt es schon Passwörter aus einer früheren Einrichtung? (j/N) " answer
		if [ "${answer,,}" = j ]; then
			restoring=yes
			tty_read -s -p "    Passwort 1: " p1; echo
			tty_read -s -p "    Passwort 2: " p2; echo
		else
			p1=$(openssl rand -base64 30 | tr -d '/+=' | cut -c1-32)
			p2=$(openssl rand -base64 30 | tr -d '/+=' | cut -c1-32)
			echo
			info "┌──────────────────────────────────────────────────────────────────┐"
			info "  Passwort 1: $p1"
			info "  Passwort 2: $p2"
			info "└──────────────────────────────────────────────────────────────────┘"
			info "Speichere beide JETZT außerhalb dieser VM, z. B. im Passwort-Manager."
			info "Ohne sie ist die Sicherung auf Google Drive unlesbar, auch für dich."
			while :; do
				tty_read -p "    Gespeichert? Tippe: gespeichert " answer
				[ "$answer" = gespeichert ] && break
			done
		fi
		[ -n "$p1" ] && [ -n "$p2" ] || die "Leere Passwörter."
		rclone config create "$REMOTE" crypt remote="gdrive:$DRIVE_FOLDER" \
			filename_encryption=standard directory_name_encryption=true \
			password="$p1" password2="$p2" --obscure >/dev/null
		chmod 600 "$(rclone config file | tail -1)"
		info "Auf Drive im Ordner '$DRIVE_FOLDER', Inhalte und Namen verschlüsselt"
	fi

	if [ "$restoring" = yes ]; then
		# No upload and no nightly job yet: the fresh, empty apps would overwrite the good copy.
		info "Verbunden mit der vorhandenen Sicherung. Noch wird nichts hochgeladen."
		info "Jetzt zurückholen (docs/paperless.md, Abschnitt Restore), danach erneut:"
		info "  sudo cloud-backup setup"
		return 0
	fi

	cat >/etc/cron.d/cloud-backup <<'EOF'
# Written by cloud-backup setup. After Finance (02:30) and Paperless (02:45) wrote their backups.
15 4 * * * root /usr/local/bin/cloud-backup run >>/var/log/cloud-backup.log 2>&1
EOF
	[ -f /etc/default/cloud-backup ] || printf '# Days that deleted or replaced files stay on Drive.\nKEEP_DELETED_DAYS=%s\n' "$KEEP_DELETED_DAYS" >/etc/default/cloud-backup
	info "täglich 04:15, Protokoll in $LOG"

	say "Erste Sicherung"
	# Fresh backups first, so nothing is skipped as empty.
	if [ -x /usr/local/bin/finance ]; then /usr/local/bin/finance backup || true; fi
	if [ -x /usr/local/bin/paperless ]; then /usr/local/bin/paperless backup || true; fi
	run 2>&1 | tee -a "$LOG"
	info "Übersicht: sudo cloud-backup status"
}

case "${1:-help}" in
	setup) setup ;;
	run) run ;;
	status) status ;;
	keys) keys ;;
	restore) restore "${2:-}" "${3:-}" ;;
	help|*)
		cat <<'HELP'
  sudo cloud-backup status                 letzte Sicherung und Größe auf Google Drive
  sudo cloud-backup run                    jetzt sichern (läuft auch jede Nacht um 04:15)
  sudo cloud-backup keys                   die beiden Verschlüsselungs-Passwörter anzeigen
  sudo cloud-backup restore NAME ORDNER    eine Sicherung zurückholen, NAME ist einer von
                                           finance/backups finance/setup paperless/export paperless/setup
  sudo cloud-backup setup                  einrichten oder erneuern
HELP
		;;
esac
