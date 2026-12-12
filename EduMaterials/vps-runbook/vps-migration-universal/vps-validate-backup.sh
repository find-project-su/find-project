#!/usr/bin/env bash
# vps-validate-backup.sh — validate GPG, tar, manifest, checksums and required files.
# Run as ADMIN_USER. Requires vps-migration.conf beside this script.

set -Eeuo pipefail
IFS=$'\n\t'
umask 077
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
CONFIG_FILE="${SCRIPT_DIR}/vps-migration.conf"
log() { printf '[INFO] %s\n' "$*"; }
fail() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
[[ -f "$CONFIG_FILE" && ! -L "$CONFIG_FILE" ]] || fail "Не найден ${CONFIG_FILE}. Настрой vps-migration.conf."
# shellcheck source=/dev/null
source "$CONFIG_FILE"
: "${ADMIN_USER:?}" "${ADMIN_GROUP:?}" "${ADMIN_UID:?}" "${ADMIN_GID:?}" "${ADMIN_HOME:?}" \
  "${SSH_PORT:?}" "${WG_IF:?}" "${WG_PORT:?}" "${WG_SERVER_ADDR:?}" "${VPN_NET:?}" "${WORK_DIR_NAME:?}"
[[ "$ADMIN_USER" =~ ^[a-z_][a-z0-9_-]*$ && "$ADMIN_GROUP" =~ ^[a-z_][a-z0-9_-]*$ ]] || fail "Некорректное имя пользователя или группы."
[[ "$ADMIN_UID" =~ ^[0-9]+$ && "$ADMIN_GID" =~ ^[0-9]+$ ]] || fail "UID/GID должны быть числами."
[[ "$SSH_PORT" =~ ^[0-9]+$ ]] && ((SSH_PORT>=1 && SSH_PORT<=65535)) || fail "Некорректный SSH_PORT."
[[ "$WG_PORT" =~ ^[0-9]+$ ]] && ((WG_PORT>=1 && WG_PORT<=65535)) || fail "Некорректный WG_PORT."
[[ "$WG_IF" =~ ^[A-Za-z0-9_.:-]+$ && "$WORK_DIR_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || fail "Некорректный WG_IF или WORK_DIR_NAME."
[[ "$WG_SERVER_ADDR" =~ ^[0-9.]+/[0-9]{1,2}$ && "$VPN_NET" =~ ^[0-9.]+/[0-9]{1,2}$ ]] || fail "WG_SERVER_ADDR и VPN_NET должны быть IPv4 CIDR."
[[ "$ADMIN_HOME" == /* && "$ADMIN_HOME" != "/" && "$ADMIN_HOME" != *".."* ]] || fail "ADMIN_HOME должен быть безопасным абсолютным путём."

[[ "$EUID" -ne 0 ]] || fail "Запусти скрипт от ${ADMIN_USER}, не от root."
[[ "$(id -un)" == "$ADMIN_USER" && "$(id -u)" == "$ADMIN_UID" && "$(id -g)" == "$ADMIN_GID" ]] || fail "Текущая учётная запись не соответствует параметрам комплекта."
[[ "$(getent passwd "$ADMIN_USER" | awk -F: '{print $6}')" == "$ADMIN_HOME" ]] || fail "ADMIN_HOME не совпадает с записью passwd."
WORK_DIR="${ADMIN_HOME}/${WORK_DIR_NAME}"
[[ -d "$WORK_DIR" && ! -L "$WORK_DIR" && -O "$WORK_DIR" && -w "$WORK_DIR" ]] || fail "Некорректный рабочий каталог ${WORK_DIR}."
[[ "$(stat -c '%a' "$WORK_DIR")" == "700" ]] || fail "Для рабочего каталога ожидаются права 700."
[[ $# -eq 1 ]] || { printf 'Использование: %s <имя-архива.tar.gz.gpg>\n' "$0" >&2; exit 2; }
ARCHIVE_ARG="$1"
[[ "$ARCHIVE_ARG" == /* ]] || ARCHIVE_ARG="${WORK_DIR}/${ARCHIVE_ARG}"
[[ -f "$ARCHIVE_ARG" && ! -L "$ARCHIVE_ARG" ]] || fail "Архив не найден или не является обычным файлом."
ARCHIVE="$(realpath -e -- "$ARCHIVE_ARG")"
[[ "$ARCHIVE" == "${WORK_DIR}/"* && "${ARCHIVE##*/}" == vps-backup-*.tar.gz.gpg ]] || fail "Архив должен находиться в ${WORK_DIR} и иметь ожидаемое имя."
[[ -O "$ARCHIVE" && "$(stat -c '%a' "$ARCHIVE")" == "600" ]] || fail "Архив должен принадлежать ${ADMIN_USER} и иметь права 600."
for cmd in gpg gpg-connect-agent tty tar gzip sha256sum find sort awk cmp mktemp findmnt stat realpath grep chmod mkdir rm wg; do
  command -v "$cmd" >/dev/null 2>&1 || fail "Не найдена команда '${cmd}'. Для проверки ключей нужен wireguard-tools."
done
[[ -t 0 ]] || fail "Запусти валидатор из интерактивного терминала."
GPG_TTY="$(tty 2>/dev/null)" || fail "Не удалось определить терминал GPG."
export GPG_TTY
gpg-connect-agent updatestartuptty /bye >/dev/null 2>&1 || fail "Не удалось настроить gpg-agent."
SHM_FS="$(findmnt -n -o FSTYPE --target /dev/shm 2>/dev/null || true)"
[[ "$SHM_FS" == "tmpfs" ]] || fail "/dev/shm не является tmpfs; проверка остановлена."
TMP_DIR="$(mktemp -d /dev/shm/vps-validate.XXXXXX)" || fail "Не удалось создать временный каталог в RAM."
chmod 700 "$TMP_DIR"
cleanup() { local rc=$?; trap - EXIT; [[ -z "${TMP_DIR:-}" || ! -d "$TMP_DIR" ]] || rm -rf -- "$TMP_DIR" || true; exit "$rc"; }
trap cleanup EXIT
TMP_TAR="${TMP_DIR}/backup.tar.gz"
EXTRACT_DIR="${TMP_DIR}/extracted"
mkdir -m 700 "$EXTRACT_DIR"

log "Расшифрование GPG в RAM. Введи пароль резервной копии."
gpg --no-symkey-cache --decrypt --output "$TMP_TAR" -- "$ARCHIVE" || fail "Не удалось расшифровать архив или проверить его целостность."
[[ -s "$TMP_TAR" ]] || fail "Расшифрованный архив пуст."
tar -tzf "$TMP_TAR" > "${TMP_DIR}/tar-list.txt" || fail "Архив tar.gz повреждён."
if ! tar -tvzf "$TMP_TAR" | awk 'substr($0,1,1)!="-" && substr($0,1,1)!="d" {exit 1}'; then fail "Архив содержит ссылки или специальные файлы."; fi
if ! awk '{p=$0; sub(/^\.\//,"",p); sub(/\/$/,"",p); if(p=="") next; if(p~/^\// || p~/(^|\/)\.\.(\/|$)/) exit 1; top=p; sub(/\/.*/,"",top); if(top!="payload" && top!="inventory" && top!="MANIFEST.md" && top!="SHA256SUMS") exit 1}' "${TMP_DIR}/tar-list.txt"; then fail "В архиве обнаружены недопустимые пути."; fi
tar -xzf "$TMP_TAR" -C "$EXTRACT_DIR" --no-same-owner --no-same-permissions || fail "Не удалось распаковать архив в RAM."

AUTH_REL="payload${ADMIN_HOME}/.ssh/authorized_keys"
USER_INFO="inventory/user-${ADMIN_USER}.txt"
required=(
  "payload/etc/wireguard/server_private.key" "payload/etc/wireguard/server_public.key"
  "payload/etc/wireguard/${WG_IF}.conf" "payload/etc/ssh/sshd_config"
  "payload/etc/ufw/before.rules" "payload/etc/ufw/sysctl.conf" "payload/etc/ufw/user.rules"
  "payload/etc/default/ufw" "$AUTH_REL" "inventory/os-release.txt" "inventory/kernel.txt"
  "inventory/installed-packages.tsv" "inventory/apt-manual.txt" "inventory/services-state.txt"
  "inventory/services-enabled.txt" "inventory/systemd-timers.txt" "$USER_INFO"
  "inventory/migration-settings.txt" "inventory/network-reference.txt" "MANIFEST.md" "SHA256SUMS"
)
for rel in "${required[@]}"; do [[ -f "${EXTRACT_DIR}/${rel}" && ! -L "${EXTRACT_DIR}/${rel}" && -s "${EXTRACT_DIR}/${rel}" ]] || fail "Отсутствует обязательный файл или он пуст: ${rel}"; done
[[ -d "${EXTRACT_DIR}/payload/etc/ssh/sshd_config.d" && -d "${EXTRACT_DIR}/payload/etc/wireguard" && -d "${EXTRACT_DIR}/payload/etc/ufw" ]] || fail "Отсутствует обязательный каталог конфигурации."
[[ -s "${EXTRACT_DIR}/${AUTH_REL}" ]] || fail "authorized_keys пуст."

# Check archive parameters against this local configuration.
SETTINGS="${EXTRACT_DIR}/inventory/migration-settings.txt"
for kv in "ADMIN_USER=${ADMIN_USER}" "ADMIN_GROUP=${ADMIN_GROUP}" "ADMIN_UID=${ADMIN_UID}" "ADMIN_GID=${ADMIN_GID}" "ADMIN_HOME=${ADMIN_HOME}" "SSH_PORT=${SSH_PORT}" "WG_IF=${WG_IF}" "WG_PORT=${WG_PORT}" "WG_SERVER_ADDR=${WG_SERVER_ADDR}" "VPN_NET=${VPN_NET}"; do
  grep -Fqx -- "$kv" "$SETTINGS" || fail "Параметр архива не совпадает с vps-migration.conf: ${kv%%=*}."
done

# Verify WireGuard server key pair and embedded configuration without printing private values.
DERIVED_PUBLIC="$(wg pubkey < "${EXTRACT_DIR}/payload/etc/wireguard/server_private.key" 2>/dev/null)" || fail "Некорректный приватный ключ WireGuard."
SAVED_PUBLIC="$(cat "${EXTRACT_DIR}/payload/etc/wireguard/server_public.key")"
[[ "$DERIVED_PUBLIC" == "$SAVED_PUBLIC" ]] || fail "Публичный и приватный ключи WireGuard не соответствуют друг другу."
CONFIG_PRIVATE="$(awk -F= '/^[[:space:]]*PrivateKey[[:space:]]*=/ {gsub(/[[:space:]]/,"",$2); print $2; exit}' "${EXTRACT_DIR}/payload/etc/wireguard/${WG_IF}.conf")"
SAVED_PRIVATE="$(cat "${EXTRACT_DIR}/payload/etc/wireguard/server_private.key")"
[[ -n "$CONFIG_PRIVATE" && "$CONFIG_PRIVATE" == "$SAVED_PRIVATE" ]] || fail "PrivateKey в конфигурации WireGuard не соответствует отдельному ключу сервера."
ADDR_IN_CONFIG="$(awk -F= '/^[[:space:]]*Address[[:space:]]*=/ {gsub(/[[:space:]]/,"",$2); print $2; exit}' "${EXTRACT_DIR}/payload/etc/wireguard/${WG_IF}.conf")"
PORT_IN_CONFIG="$(awk -F= '/^[[:space:]]*ListenPort[[:space:]]*=/ {gsub(/[[:space:]]/,"",$2); print $2; exit}' "${EXTRACT_DIR}/payload/etc/wireguard/${WG_IF}.conf")"
[[ "$ADDR_IN_CONFIG" == "$WG_SERVER_ADDR" && "$PORT_IN_CONFIG" == "$WG_PORT" ]] || fail "Address или ListenPort в WireGuard config не совпадает с параметрами комплекта."

shopt -s nullglob
HOST_KEYS=("${EXTRACT_DIR}"/payload/etc/ssh/ssh_host_*_key)
shopt -u nullglob
((${#HOST_KEYS[@]} > 0)) || fail "В архиве отсутствуют приватные SSH host keys."
for key in "${HOST_KEYS[@]}"; do [[ -s "$key" && -s "${key}.pub" ]] || fail "Для одного из SSH host keys отсутствует публичная пара."; done

grep -Fq "${ADMIN_USER}:" "${EXTRACT_DIR}/${USER_INFO}" || fail "В инвентаризации не найдена учётная запись ${ADMIN_USER}."
grep -Eq "uid=${ADMIN_UID}\\(${ADMIN_USER}\\).*gid=${ADMIN_GID}\\(${ADMIN_GROUP}\\)" "${EXTRACT_DIR}/${USER_INFO}" || fail "UID/GID исходной учётной записи не соответствуют конфигурации."
grep -Fq '# VPS backup manifest' "${EXTRACT_DIR}/MANIFEST.md" || fail "Некорректный MANIFEST.md."
grep -Fq '## Included files' "${EXTRACT_DIR}/MANIFEST.md" || fail "В манифесте отсутствует список файлов."
log "Проверка SHA-256 и полноты списка файлов."
(cd "$EXTRACT_DIR" && sha256sum --check --strict SHA256SUMS) || fail "Контрольные суммы не совпадают."
{
  cd "$EXTRACT_DIR"
  find payload inventory -type f -printf '%p\n'
  printf '%s\n' MANIFEST.md
} | LC_ALL=C sort > "${TMP_DIR}/actual-files.txt"
awk '{if(length($0)<67 || substr($0,65,2)!="  ") exit 1; print substr($0,67)}' "${EXTRACT_DIR}/SHA256SUMS" | LC_ALL=C sort > "${TMP_DIR}/listed-files.txt" || fail "Некорректный формат SHA256SUMS."
cmp -s "${TMP_DIR}/actual-files.txt" "${TMP_DIR}/listed-files.txt" || fail "Перечень файлов не соответствует SHA256SUMS."
while IFS= read -r rel; do [[ "$rel" == MANIFEST.md ]] && continue; grep -Fq -- "\`${rel}\`" "${EXTRACT_DIR}/MANIFEST.md" || fail "В MANIFEST.md нет записи о файле ${rel}."; done < "${TMP_DIR}/listed-files.txt"
log "Успешно: GPG, TAR/GZIP, параметры комплекта, WireGuard keys, обязательные файлы, MANIFEST и SHA-256 проверены."
