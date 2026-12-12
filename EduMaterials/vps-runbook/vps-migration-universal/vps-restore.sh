#!/usr/bin/env bash
# vps-restore.sh — restore a standard SSH/SOCKS5 + WireGuard VPS from an encrypted backup.
# Run as ADMIN_USER over SSH, not as root. This script is intended for a clean Ubuntu 24.04 target.

set -Eeuo pipefail
IFS=$'\n\t'
umask 077
SCRIPT_VERSION="1.0"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
CONFIG_FILE="${SCRIPT_DIR}/vps-migration.conf"
TMP_DIR=""; STAGE_DIR=""; PRE_BACKUP=""
log() { printf '[INFO] %s\n' "$*"; }
fail() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
[[ -f "$CONFIG_FILE" && ! -L "$CONFIG_FILE" ]] || fail "Не найден vps-migration.conf."
# shellcheck source=/dev/null
source "$CONFIG_FILE"
: "${ADMIN_USER:?}" "${ADMIN_GROUP:?}" "${ADMIN_UID:?}" "${ADMIN_GID:?}" "${ADMIN_HOME:?}" \
  "${SSH_PORT:?}" "${WG_IF:?}" "${WG_PORT:?}" "${WG_SERVER_ADDR:?}" "${VPN_NET:?}" "${WORK_DIR_NAME:?}"
[[ "$ADMIN_USER" =~ ^[a-z_][a-z0-9_-]*$ && "$ADMIN_GROUP" =~ ^[a-z_][a-z0-9_-]*$ ]] || fail "Некорректное имя пользователя или группы."
[[ "$ADMIN_UID" =~ ^[0-9]+$ && "$ADMIN_GID" =~ ^[0-9]+$ ]] || fail "UID/GID должны быть числами."
[[ "$SSH_PORT" =~ ^[0-9]+$ ]] && ((SSH_PORT>=1 && SSH_PORT<=65535)) || fail "Некорректный SSH_PORT."
[[ "$WG_PORT" =~ ^[0-9]+$ ]] && ((WG_PORT>=1 && WG_PORT<=65535)) || fail "Некорректный WG_PORT."
[[ "$WG_IF" =~ ^[A-Za-z0-9_.:-]+$ && "$WORK_DIR_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || fail "Некорректное имя интерфейса или рабочего каталога."
[[ "$WG_SERVER_ADDR" =~ ^[0-9.]+/[0-9]{1,2}$ && "$VPN_NET" =~ ^[0-9.]+/[0-9]{1,2}$ ]] || fail "WG_SERVER_ADDR и VPN_NET должны быть IPv4 CIDR."
[[ "$ADMIN_HOME" == /* && "$ADMIN_HOME" != "/" && "$ADMIN_HOME" != *".."* ]] || fail "ADMIN_HOME должен быть безопасным абсолютным путём."

[[ "$EUID" -ne 0 ]] || fail "Запусти скрипт от ${ADMIN_USER}, не от root."
[[ "$(id -un)" == "$ADMIN_USER" && "$(id -u)" == "$ADMIN_UID" && "$(id -g)" == "$ADMIN_GID" ]] || fail "Текущий пользователь или UID/GID не совпадает с конфигурацией."
[[ -n "${SSH_CONNECTION:-}" ]] || fail "Запускай восстановление по SSH; консоль провайдера оставь аварийным способом доступа."
[[ "$(getent passwd "$ADMIN_USER" | awk -F: '{print $6}')" == "$ADMIN_HOME" ]] || fail "Домашний каталог пользователя не совпадает с конфигурацией."
WORK_DIR="${ADMIN_HOME}/${WORK_DIR_NAME}"
[[ -d "$WORK_DIR" && ! -L "$WORK_DIR" && -O "$WORK_DIR" && -w "$WORK_DIR" ]] || fail "Некорректный рабочий каталог ${WORK_DIR}."
[[ "$(stat -c '%a' "$WORK_DIR")" == "700" ]] || fail "Для рабочего каталога ожидаются права 700."
[[ $# -eq 1 ]] || { printf 'Использование: %s <имя-архива.tar.gz.gpg>\n' "$0" >&2; exit 2; }
ARCHIVE_ARG="$1"; [[ "$ARCHIVE_ARG" == /* ]] || ARCHIVE_ARG="${WORK_DIR}/${ARCHIVE_ARG}"
[[ -f "$ARCHIVE_ARG" && ! -L "$ARCHIVE_ARG" ]] || fail "Архив не найден или не является обычным файлом."
ARCHIVE="$(realpath -e -- "$ARCHIVE_ARG")"
[[ "$ARCHIVE" == "${WORK_DIR}/"* && "${ARCHIVE##*/}" == vps-backup-*.tar.gz.gpg ]] || fail "Архив должен находиться в рабочем каталоге и иметь ожидаемое имя."
[[ -O "$ARCHIVE" && "$(stat -c '%a' "$ARCHIVE")" == "600" ]] || fail "Архив должен принадлежать ${ADMIN_USER} и иметь права 600."
for cmd in sudo gpg gpg-connect-agent tty tar gzip sha256sum find sort awk cmp mktemp findmnt stat realpath grep chmod mkdir rm date ip systemctl sshd head tr getent usermod apt-get wg wg-quick ufw sysctl iptables ss; do
  command -v "$cmd" >/dev/null 2>&1 || fail "Не найдена команда '${cmd}'."
done

log "Проверка sudo и исходного SSH-доступа."
sudo -v || fail "Не удалось подтвердить sudo."
sudo systemctl is-active --quiet ssh || fail "Служба SSH не активна."
sudo sshd -t || fail "Текущая конфигурация SSH на целевом VPS некорректна."
OS_ID="$(. /etc/os-release; printf '%s' "${ID:-}")"; OS_VERSION="$(. /etc/os-release; printf '%s' "${VERSION_ID:-}")"
[[ "$OS_ID" == ubuntu && "$OS_VERSION" == 24.04 ]] || fail "Ожидается Ubuntu Server 24.04; найдено ${OS_ID} ${OS_VERSION}."
id -nG "$ADMIN_USER" | tr ' ' '\n' | grep -qx sudo || fail "Пользователь ${ADMIN_USER} не входит в группу sudo."
TARGET_GROUP="$(getent group "$ADMIN_GID" | awk -F: 'NR==1{print $1}')"
[[ "$TARGET_GROUP" == "$ADMIN_GROUP" ]] || fail "Для GID ${ADMIN_GID} ожидается группа ${ADMIN_GROUP}."
TARGET_SSH_PORT="$(sudo sshd -T | awk '$1=="port" {print $2; exit}')"
[[ "$TARGET_SSH_PORT" == "$SSH_PORT" ]] || fail "Текущий SSH-порт нового VPS (${TARGET_SSH_PORT}) не совпадает с SSH_PORT=${SSH_PORT}. Сначала настрой SSH-порт вручную."
if command -v ufw >/dev/null 2>&1; then
  UFW_STATUS="$(sudo ufw status 2>/dev/null | head -n 1 || true)"
  [[ "$UFW_STATUS" == 'Status: inactive' ]] || fail "Скрипт рассчитан на чистый целевой VPS с неактивным UFW."
fi
if sudo systemctl is-active --quiet "wg-quick@${WG_IF}" 2>/dev/null || ip link show "$WG_IF" >/dev/null 2>&1; then
  fail "На целевом VPS уже запущен или создан интерфейс ${WG_IF}."
fi
ROUTE_INFO="$(ip -4 route get 1.1.1.1 2>/dev/null | head -n 1)" || fail "Не удалось определить IPv4-маршрут."
WAN_IF="$(awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1);exit}}' <<< "$ROUTE_INFO")"
[[ "$WAN_IF" =~ ^[A-Za-z0-9_.:-]+$ ]] || fail "Не удалось определить корректный WAN-интерфейс."

[[ -t 0 ]] || fail "Запусти скрипт из интерактивной SSH-сессии."
GPG_TTY="$(tty 2>/dev/null)" || fail "Не удалось определить терминал GPG."
export GPG_TTY
gpg-connect-agent updatestartuptty /bye >/dev/null 2>&1 || fail "Не удалось настроить gpg-agent."
SHM_FS="$(findmnt -n -o FSTYPE --target /dev/shm 2>/dev/null || true)"; RUN_FS="$(findmnt -n -o FSTYPE --target /run 2>/dev/null || true)"
[[ "$SHM_FS" == tmpfs && "$RUN_FS" == tmpfs ]] || fail "/dev/shm и /run должны быть tmpfs; расшифрованные данные на диск не записываются."
TMP_DIR="$(mktemp -d /dev/shm/vps-restore.XXXXXX)" || fail "Не удалось создать временный каталог в RAM."
chmod 700 "$TMP_DIR"
cleanup() {
  local rc=$?; trap - EXIT
  if [[ -n "$STAGE_DIR" ]]; then sudo rm -rf -- "$STAGE_DIR" >/dev/null 2>&1 || true; fi
  if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then rm -rf -- "$TMP_DIR" || true; fi
  exit "$rc"
}
trap cleanup EXIT
TMP_TAR="${TMP_DIR}/backup.tar.gz"
log "Расшифрование и проверка архива в RAM."
gpg --no-symkey-cache --decrypt --output "$TMP_TAR" -- "$ARCHIVE" || fail "Не удалось расшифровать архив."
tar -tzf "$TMP_TAR" > "${TMP_DIR}/tar-list.txt" || fail "Архив tar.gz повреждён."
if ! tar -tvzf "$TMP_TAR" | awk 'substr($0,1,1)!="-" && substr($0,1,1)!="d" {exit 1}'; then fail "Архив содержит ссылки или специальные файлы."; fi
if ! awk '{p=$0;sub(/^\.\//,"",p);sub(/\/$/,"",p);if(p=="")next;if(p~/^\//||p~/(^|\/)\.\.(\/|$)/)exit 1;top=p;sub(/\/.*/,"",top);if(top!="payload"&&top!="inventory"&&top!="MANIFEST.md"&&top!="SHA256SUMS")exit 1}' "${TMP_DIR}/tar-list.txt"; then fail "Недопустимые пути в архиве."; fi
STAGE_DIR="$(sudo mktemp -d /run/vps-restore.XXXXXX)" || fail "Не удалось создать staging-каталог."
sudo chmod 700 "$STAGE_DIR"
sudo tar --numeric-owner --same-owner --same-permissions -xzf "$TMP_TAR" -C "$STAGE_DIR" || fail "Не удалось распаковать архив в RAM."

AUTH_REL="payload${ADMIN_HOME}/.ssh/authorized_keys"
USER_INFO="inventory/user-${ADMIN_USER}.txt"
required=("payload/etc/wireguard/server_private.key" "payload/etc/wireguard/server_public.key" "payload/etc/wireguard/${WG_IF}.conf" \
  payload/etc/ssh/sshd_config payload/etc/ufw/before.rules payload/etc/ufw/sysctl.conf payload/etc/ufw/user.rules \
  payload/etc/default/ufw "$AUTH_REL" inventory/os-release.txt inventory/kernel.txt inventory/installed-packages.tsv \
  inventory/apt-manual.txt inventory/services-state.txt inventory/services-enabled.txt inventory/systemd-timers.txt \
  "$USER_INFO" inventory/migration-settings.txt inventory/network-reference.txt MANIFEST.md SHA256SUMS)
for rel in "${required[@]}"; do sudo test -s "${STAGE_DIR}/${rel}" || fail "В архиве отсутствует обязательный файл: ${rel}"; done
sudo grep -Fq '# VPS backup manifest' "${STAGE_DIR}/MANIFEST.md" || fail "Некорректный манифест."

# Repeat checksum and configuration checks here; restore never trusts that the validator was run earlier.
sudo bash -s -- "$STAGE_DIR" <<'ROOT_VALIDATE' || fail "Проверка содержимого архива не пройдена."
set -Eeuo pipefail
S="$1"; cd "$S"
sha256sum --check --strict SHA256SUMS >/dev/null
find payload inventory -type f -printf '%p\n' | LC_ALL=C sort > .actual-files
printf '%s\n' MANIFEST.md >> .actual-files; LC_ALL=C sort -o .actual-files .actual-files
awk '{if(length($0)<67||substr($0,65,2)!="  ")exit 1;print substr($0,67)}' SHA256SUMS | LC_ALL=C sort > .listed-files
cmp -s .actual-files .listed-files
ROOT_VALIDATE

SETTINGS="${STAGE_DIR}/inventory/migration-settings.txt"
for kv in "ADMIN_USER=${ADMIN_USER}" "ADMIN_GROUP=${ADMIN_GROUP}" "ADMIN_UID=${ADMIN_UID}" "ADMIN_GID=${ADMIN_GID}" "ADMIN_HOME=${ADMIN_HOME}" "SSH_PORT=${SSH_PORT}" "WG_IF=${WG_IF}" "WG_PORT=${WG_PORT}" "WG_SERVER_ADDR=${WG_SERVER_ADDR}" "VPN_NET=${VPN_NET}"; do
  sudo grep -Fqx -- "$kv" "$SETTINGS" || fail "Конфигурация архива не совпадает с текущей: ${kv%%=*}."
done
SOURCE_PRIVATE="$(sudo cat "${STAGE_DIR}/payload/etc/wireguard/server_private.key")"
SOURCE_PUBLIC="$(sudo cat "${STAGE_DIR}/payload/etc/wireguard/server_public.key")"
DERIVED_PUBLIC="$(printf '%s\n' "$SOURCE_PRIVATE" | sudo wg pubkey)"
[[ "$DERIVED_PUBLIC" == "$SOURCE_PUBLIC" ]] || fail "Пара ключей WireGuard в архиве не соответствует."
CONFIG_PRIVATE="$(sudo awk -F= '/^[[:space:]]*PrivateKey[[:space:]]*=/ {gsub(/[[:space:]]/,"",$2);print $2;exit}' "${STAGE_DIR}/payload/etc/wireguard/${WG_IF}.conf")"
[[ "$CONFIG_PRIVATE" == "$SOURCE_PRIVATE" ]] || fail "PrivateKey в wg config не соответствует ключу сервера."
ADDR_IN_CONFIG="$(sudo awk -F= '/^[[:space:]]*Address[[:space:]]*=/ {gsub(/[[:space:]]/,"",$2);print $2;exit}' "${STAGE_DIR}/payload/etc/wireguard/${WG_IF}.conf")"
PORT_IN_CONFIG="$(sudo awk -F= '/^[[:space:]]*ListenPort[[:space:]]*=/ {gsub(/[[:space:]]/,"",$2);print $2;exit}' "${STAGE_DIR}/payload/etc/wireguard/${WG_IF}.conf")"
[[ "$ADDR_IN_CONFIG" == "$WG_SERVER_ADDR" && "$PORT_IN_CONFIG" == "$WG_PORT" ]] || fail "WireGuard Address/ListenPort не совпадают с конфигурацией комплекта."

# Validate source admin account and supplemental groups before changing the target.
SOURCE_PASSWD_LINE="$(sudo grep -E "^${ADMIN_USER}:" "${STAGE_DIR}/${USER_INFO}" | head -n 1)" || fail "В инвентаризации нет passwd entry для администратора."
SOURCE_UID="$(awk -F: '{print $3}' <<< "$SOURCE_PASSWD_LINE")"; SOURCE_GID="$(awk -F: '{print $4}' <<< "$SOURCE_PASSWD_LINE")"
SOURCE_HOME="$(awk -F: '{print $6}' <<< "$SOURCE_PASSWD_LINE")"; SOURCE_SHELL="$(awk -F: '{print $7}' <<< "$SOURCE_PASSWD_LINE")"
[[ "$SOURCE_UID" == "$ADMIN_UID" && "$SOURCE_GID" == "$ADMIN_GID" && "$SOURCE_HOME" == "$ADMIN_HOME" ]] || fail "UID/GID/home исходной учётной записи не совпадают с конфигурацией."
[[ -n "$SOURCE_SHELL" && -x "$SOURCE_SHELL" ]] || fail "Исходная оболочка ${SOURCE_SHELL:-unknown} отсутствует на целевом VPS."
SOURCE_ID_LINE="$(sudo grep -E "^uid=${ADMIN_UID}\\(${ADMIN_USER}\\).*groups=" "${STAGE_DIR}/${USER_INFO}" | head -n 1)" || fail "Не удалось прочитать группы исходного пользователя."
SOURCE_GROUPS="${SOURCE_ID_LINE#*groups=}"
IFS=',' read -r -a SOURCE_GROUP_ITEMS <<< "$SOURCE_GROUPS"
for item in "${SOURCE_GROUP_ITEMS[@]}"; do
  group_name="${item#*(}"; group_name="${group_name%)}"
  [[ "$group_name" == "$ADMIN_GROUP" || -z "$group_name" ]] && continue
  getent group "$group_name" >/dev/null 2>&1 || fail "Группа исходного пользователя '${group_name}' отсутствует на целевом VPS. Автоматически не создаём."
done

TIMESTAMP="$(date '+%Y%m%d-%H%M%S')"
PRE_BACKUP="/root/vps-restore-pre-${TIMESTAMP}.tar.gz"
[[ ! -e "$PRE_BACKUP" ]] || fail "Предварительная копия уже существует: ${PRE_BACKUP}."
log "Создание предварительной копии конфигураций нового VPS."
sudo bash -s -- "$PRE_BACKUP" "$ADMIN_HOME" <<'ROOT_BACKUP'
set -Eeuo pipefail
OUT="$1"; HOME_DIR="$2"; items=()
for p in etc/ssh etc/wireguard etc/ufw etc/default/ufw "${HOME_DIR#/}/.ssh/authorized_keys"; do [[ -e "/$p" || -L "/$p" ]] && items+=("$p"); done
((${#items[@]}>0)) || { echo '[ERROR] Не найдены исходные конфигурации для резервирования.' >&2; exit 1; }
tar -C / --numeric-owner -czpf "$OUT" "${items[@]}"
chmod 600 "$OUT"
ROOT_BACKUP

printf '\nБудут выполнены изменения на новом VPS:\n'
printf '  1. Установка OpenSSH, WireGuard, UFW и iptables.\n'
printf '  2. Восстановление SSH host keys и authorized_keys для %s.\n' "$ADMIN_USER"
printf '  3. Создание SSH forwarding setting AllowTcpForwarding local.\n'
printf '  4. Восстановление WireGuard %s (%s, UDP %s).\n' "$WG_IF" "$WG_SERVER_ADDR" "$WG_PORT"
printf '  5. Восстановление UFW/NAT с WAN-интерфейсом %s.\n' "$WAN_IF"
printf '  6. Применение UFW после проверки SSH; запуск WireGuard после firewall.\n'
printf 'Предварительная копия: %s\n' "$PRE_BACKUP"
printf '\nДля продолжения введи RESTORE: '
read -r CONFIRM
[[ "$CONFIRM" == RESTORE ]] || fail "Подтверждение не получено. Конфигурации не изменялись; предварительная копия сохранена."

log "Установка необходимых пакетов."
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y openssh-server wireguard wireguard-tools ufw iptables
for item in "${SOURCE_GROUP_ITEMS[@]}"; do
  group_name="${item#*(}"; group_name="${group_name%)}"
  [[ "$group_name" == "$ADMIN_GROUP" || -z "$group_name" ]] && continue
  sudo usermod -aG "$group_name" "$ADMIN_USER"
done
sudo usermod -s "$SOURCE_SHELL" "$ADMIN_USER"

log "Восстановление WireGuard без запуска интерфейса."
sudo install -d -m 700 -o root -g root /etc/wireguard
sudo cp -a "${STAGE_DIR}/payload/etc/wireguard/." /etc/wireguard/
sudo chown -R root:root /etc/wireguard
sudo chmod 700 /etc/wireguard
sudo chmod 600 /etc/wireguard/server_private.key /etc/wireguard/server_public.key "/etc/wireguard/${WG_IF}.conf"
DERIVED_PUBLIC="$(sudo wg pubkey < /etc/wireguard/server_private.key)"
SAVED_PUBLIC="$(sudo cat /etc/wireguard/server_public.key)"
[[ "$DERIVED_PUBLIC" == "$SAVED_PUBLIC" ]] || fail "После копирования не совпали ключи WireGuard."
sudo wg-quick strip "$WG_IF" >/dev/null || fail "Восстановленная конфигурация WireGuard не прошла проверку."

log "Восстановление SSH host keys и authorized_keys."
sudo install -d -m 755 -o root -g root /etc/ssh/sshd_config.d
shopt -s nullglob
SSH_HOST_FILES=("${STAGE_DIR}"/payload/etc/ssh/ssh_host_*)
shopt -u nullglob
((${#SSH_HOST_FILES[@]}>0)) || fail "В архиве отсутствуют SSH host keys."
for existing_key in /etc/ssh/ssh_host_*; do
  [[ -e "$existing_key" ]] || continue
  existing_name="${existing_key##*/}"
  if [[ ! -e "${STAGE_DIR}/payload/etc/ssh/${existing_name}" ]]; then
    sudo rm -f -- "$existing_key"
  fi
done
sudo cp -a "${SSH_HOST_FILES[@]}" /etc/ssh/
sudo chown root:root /etc/ssh/ssh_host_*_key /etc/ssh/ssh_host_*.pub
sudo chmod 600 /etc/ssh/ssh_host_*_key
sudo chmod 644 /etc/ssh/ssh_host_*.pub
sudo install -d -m 700 -o "$ADMIN_USER" -g "$ADMIN_GROUP" "${ADMIN_HOME}/.ssh"
sudo cp -a "${STAGE_DIR}/payload${ADMIN_HOME}/.ssh/authorized_keys" "${ADMIN_HOME}/.ssh/authorized_keys"
sudo chown "$ADMIN_USER:$ADMIN_GROUP" "${ADMIN_HOME}/.ssh/authorized_keys"
sudo chmod 600 "${ADMIN_HOME}/.ssh/authorized_keys"
sudo tee /etc/ssh/sshd_config.d/00-vps-migration-forwarding.conf >/dev/null <<'SSH_DROPIN'
# Required for SSH Dynamic Forwarding (SOCKS5).
AllowTcpForwarding local
SSH_DROPIN
sudo chown root:root /etc/ssh/sshd_config.d/00-vps-migration-forwarding.conf
sudo chmod 644 /etc/ssh/sshd_config.d/00-vps-migration-forwarding.conf
sudo sshd -t || fail "Восстановленная SSH-конфигурация некорректна; SSH не перезагружался."
EFFECTIVE_FORWARDING="$(sudo sshd -T | awk '$1=="allowtcpforwarding" {print $2;exit}')"
[[ "$EFFECTIVE_FORWARDING" == local ]] || fail "Эффективный AllowTcpForwarding не равен local; SSH не перезагружался."
EFFECTIVE_PORT="$(sudo sshd -T | awk '$1=="port" {print $2;exit}')"
[[ "$EFFECTIVE_PORT" == "$SSH_PORT" ]] || fail "Эффективный SSH-порт не совпадает с ${SSH_PORT}; SSH не перезагружался."
sudo systemctl enable ssh
sudo systemctl reload ssh
printf '\nОткрой НОВУЮ SSH-сессию к новому VPS, проверь host fingerprint и вход ключом.\n'
printf 'Если подключение успешно, введи SSH-OK: '
read -r SSH_CONFIRM
[[ "$SSH_CONFIRM" == SSH-OK ]] || fail "SSH не подтверждён; UFW не применялся, WireGuard не запускался."

log "Восстановление UFW и адаптация WAN-интерфейса ${WAN_IF}."
sudo cp -a "${STAGE_DIR}/payload/etc/ufw/." /etc/ufw/
sudo cp -a "${STAGE_DIR}/payload/etc/default/ufw" /etc/default/ufw
sudo sed -E -i "\#^-A POSTROUTING# { \#${VPN_NET//./\\.}# s#(-o[[:space:]]+)[^[:space:]]+#\\1${WAN_IF}#; }" /etc/ufw/before.rules
if [[ -f /etc/ufw/user.rules ]]; then sudo sed -E -i "\#${WG_IF}# { \#${VPN_NET//./\\.}# s#(-o[[:space:]]+)[^[:space:]]+#\\1${WAN_IF}#; }" /etc/ufw/user.rules; fi
sudo grep -q '^IPV6=yes$' /etc/default/ufw || fail "В /etc/default/ufw отсутствует IPV6=yes."
for policy in 'DEFAULT_INPUT_POLICY="DROP"' 'DEFAULT_OUTPUT_POLICY="ACCEPT"' 'DEFAULT_FORWARD_POLICY="DROP"'; do
  sudo grep -Fqx -- "$policy" /etc/default/ufw || fail "В восстановленном UFW отсутствует политика ${policy}."
done
sudo grep -q 'MASQUERADE' /etc/ufw/before.rules || fail "В before.rules отсутствует MASQUERADE."
sudo grep -Fq -- "-o ${WAN_IF}" /etc/ufw/before.rules || fail "В NAT не найден новый WAN-интерфейс ${WAN_IF}."
sudo grep -Fq -- "$VPN_NET" /etc/ufw/before.rules || fail "В NAT не найдена VPN-подсеть ${VPN_NET}."
sudo grep -Eq '^[[:space:]]*net/ipv4/ip_forward[[:space:]]*=[[:space:]]*1[[:space:]]*$' /etc/ufw/sysctl.conf || fail "В UFW sysctl.conf не включён IPv4 forwarding."
sudo bash -c 'iptables-restore --test < /etc/ufw/before.rules' || fail "Проверка before.rules не пройдена; UFW не включён."
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw default deny routed
# UFW status hides configured rules while the firewall is inactive; inspect the saved IPv4 rule file.
if ! sudo grep -F -- "--dport ${SSH_PORT}" /etc/ufw/user.rules | grep -F -- "-p tcp" | grep -F -- "-j ACCEPT" >/dev/null; then
  sudo ufw allow "${SSH_PORT}/tcp"
fi
if ! sudo grep -F -- "--dport ${WG_PORT}" /etc/ufw/user.rules | grep -F -- "-p udp" | grep -F -- "-j ACCEPT" >/dev/null; then
  sudo ufw allow "${WG_PORT}/udp"
fi
sudo ufw route allow in on "$WG_IF" out on "$WAN_IF" from "$VPN_NET" to any
sudo ufw --force enable
sudo ufw status verbose | grep -q '^Status: active$' || fail "UFW не активен; WireGuard не запускается."
[[ "$(sysctl -n net.ipv4.ip_forward)" == 1 ]] || fail "IPv4 forwarding не включён; WireGuard не запускается."
sudo iptables -t nat -S POSTROUTING | grep -F -- "-s ${VPN_NET}" | grep -F -- "-o ${WAN_IF}" | grep -q MASQUERADE || fail "Фактическое NAT-правило не найдено."
sudo iptables -S ufw-user-forward | grep -F -- "-i ${WG_IF}" | grep -F -- "-o ${WAN_IF}" | grep -F -- "-s ${VPN_NET}" >/dev/null || fail "UFW forwarding ${WG_IF} -> ${WAN_IF} не найден."
printf '\nОткрой ЕЩЁ ОДНУ новую SSH-сессию и проверь вход после включения UFW.\n'
printf 'Если подключение успешно, введи SSH-OK: '
read -r UFW_CONFIRM
[[ "$UFW_CONFIRM" == SSH-OK ]] || fail "SSH после UFW не подтверждён; WireGuard не запускался."

log "Запуск WireGuard после успешной проверки SSH и UFW."
sudo systemctl enable --now "wg-quick@${WG_IF}"
sudo ip -o -4 addr show dev "$WG_IF" | awk '{print $4}' | grep -Fxq "$WG_SERVER_ADDR" || fail "На ${WG_IF} отсутствует адрес ${WG_SERVER_ADDR}."
[[ "$(sudo wg show "$WG_IF" listen-port)" == "$WG_PORT" ]] || fail "WireGuard слушает неожиданный порт."
sudo systemctl is-enabled --quiet "wg-quick@${WG_IF}" || fail "Автозапуск WireGuard не включён."
PEER_COUNT="$(sudo wg show "$WG_IF" peers | wc -l | tr -d ' ')"
log "Восстановление завершено. WireGuard peers: ${PEER_COUNT}."
log "Предварительная копия нового VPS: ${PRE_BACKUP}"
log "Обнови Endpoint на мобильных клиентах и IP в Windows SSH-командах; старый VPS не выключай до проверки всех клиентов."
