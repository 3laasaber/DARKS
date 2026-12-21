#!/usr/bin/env bash
#
# A copy of everything an update could change, and the way back.
#
#   ./backup.sh                      make one
#   ./backup.sh --restore <folder>   put one back
#
# Holds the installed service, its config.yaml, its database, and - read only -
# a copy of printer.cfg and moonraker.conf. install.sh runs this by itself
# before it replaces anything.
#
# Restoring NEVER writes printer.cfg. That file is yours to put back.
#
set -Eeuo pipefail

INSTALL_DIR="${NEPTUNE_INSTALL_DIR:-/opt/neptune-remote}"
SERVICE_NAME="neptune-remote"
RUN_USER="${SUDO_USER:-$(id -un)}"
RUN_HOME="$(getent passwd "${RUN_USER}" | cut -d: -f6)"
STORAGE_ROOT="${NEPTUNE_STORAGE_ROOT:-${RUN_HOME}/printer_data/neptune_remote}"
KLIPPER_CONFIG="${NEPTUNE_KLIPPER_CONFIG:-${RUN_HOME}/printer_data/config}"
BACKUP_ROOT="${NEPTUNE_BACKUP_DIR:-${RUN_HOME}/neptune-remote-backups}"

fail() { printf ' fail %s\n' "$*" >&2; exit 1; }
ok()   { printf '  ok %s\n' "$*"; }
as_root() { if [[ "$(id -u)" -eq 0 ]]; then "$@"; else sudo "$@"; fi; }

find_database() { find "${STORAGE_ROOT}" -maxdepth 3 -name neptune.db -print -quit 2>/dev/null || true; }

# A live SQLite file cannot simply be copied: half a transaction would come too.
copy_database() {
    python3 - "$1" "$2" <<'PY'
import sqlite3, sys
with sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True) as source, sqlite3.connect(sys.argv[2]) as target:
    source.backup(target)
    if target.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
        sys.exit("the copy of the database is damaged")
PY
}

backup() {
    local folder="${BACKUP_ROOT}/$(date +%Y%m%d-%H%M%S)" database
    # config.yaml holds the Tuya secret and the notification tokens.
    umask 077
    mkdir -p "${folder}/service" "${folder}/klipper"
    [[ -d "${INSTALL_DIR}" ]] || fail "Nothing is installed in ${INSTALL_DIR}"
    for item in app profiles requirements.txt config.yaml .env; do
        [[ -e "${INSTALL_DIR}/${item}" ]] && cp -a "${INSTALL_DIR}/${item}" "${folder}/service/"
    done
    ok "Service and config.yaml"
    database="$(find_database)"
    if [[ -n "${database}" ]]; then
        copy_database "${database}" "${folder}/neptune.db"
        printf '%s\n' "${database}" > "${folder}/database-path"
        ok "Database"
    fi
    for item in printer.cfg moonraker.conf; do
        if [[ -f "${KLIPPER_CONFIG}/${item}" ]]; then
            cp "${KLIPPER_CONFIG}/${item}" "${folder}/klipper/"
            ok "${item} (read only)"
        fi
    done
    (cd "${folder}" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
    printf '\nBackup: %s\nPut it back with: %s --restore %s\n' "${folder}" "$0" "${folder}"
}

restore() {
    local folder="$1" database
    [[ -d "${folder}/service/app" ]] || fail "${folder} is not a backup"
    (cd "${folder}" && sha256sum --quiet -c SHA256SUMS) || fail "The backup is damaged; nothing was changed"
    if [[ "${SKIP_SERVICE:-0}" != 1 ]]; then as_root systemctl stop "${SERVICE_NAME}"; fi
    for item in app profiles requirements.txt config.yaml .env; do
        [[ -e "${folder}/service/${item}" ]] || continue
        as_root rm -rf "${INSTALL_DIR:?}/${item}"
        as_root cp -a "${folder}/service/${item}" "${INSTALL_DIR}/"
    done
    ok "Service and config.yaml"
    if [[ -f "${folder}/database-path" ]]; then
        database="$(cat "${folder}/database-path")"
        # The database being replaced is kept, not lost.
        [[ -f "${database}" ]] && mv "${database}" "${database}.before-restore-$(date +%s)"
        rm -f "${database}-wal" "${database}-shm"
        cp "${folder}/neptune.db" "${database}"
        ok "Database"
    fi
    if [[ "${SKIP_SERVICE:-0}" != 1 ]]; then as_root systemctl start "${SERVICE_NAME}"; ok "Service started"; fi
    printf '\nprinter.cfg was not touched. The copy from that day: %s/klipper\n' "${folder}"
}

case "${1:-}" in
    "") backup ;;
    --restore) [[ -n "${2:-}" ]] || fail "Which backup? $0 --restore <folder>"; restore "$(cd "$2" && pwd)" ;;
    *) fail "Unknown option: $1" ;;
esac
