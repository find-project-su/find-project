#!/usr/bin/env bash
# vps-backup.sh — create an encrypted backup of a standard SSH/SOCKS5 + WireGuard VPS.
# Run as ADMIN_USER, not root. Requires vps-migration.conf beside this script.

set -Eeuo pipefail
IFS=$'\n\t'
umask 077

SCRIPT_VERSION="1.0"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
CONFIG_FILE="${SCRIPT_DIR}/vps-migration.conf"

log() { printf '[INFO] %s\n' "$*"; }
fail() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

[[ -f "$CONFIG_FILE" && ! -L "$CONFIG_FILE" ]] || fail "Не найден ${CONFIG_FILE}. Скопируй vps-migration.conf.example в vps-migration.conf и настрой параметры."
# shellcheck source=/dev/null
source "$CONFIG_FILE"

: "${ADMIN_USER:?ADMIN_USER не задан}" "${ADMIN_GROUP:?ADMIN_GROUP не задан}" \
  "${ADMIN_UID:?ADMIN_UID не задан}" "${ADMIN_GID:?ADMIN_GID не задан}" \
  "${ADMIN_HOME:?ADMIN_HOME не задан}" "${SSH_PORT:?SSH_PORT не задан}" \
  "${WG_IF:?WG_IF не задан}" "${WG_PORT:?WG_PORT не задан}" \
  "${WG_SERVER_ADDR:?WG_SERVER_ADDR не задан}" "${VPN_NET:?VPN_NET не задан}" \
  "${WORK_DIR_NAME:?WORK_DIR_NAME не задан}"

[[ "$ADMIN_USER" =~ ^[a-z_][a-z0-9_-]*$ ]] || fail "Некорректное имя ADMIN_USER."
[[ "$ADMIN_GROUP" =~ ^[a-z_][a-z0-9_-]*$ ]] || fail "Некорректное имя ADMIN_GROUP."
[[ "$ADMIN_HOME" == /* && "$ADMIN_HOME" != "/" && "$ADMIN_HOME" != *".."* ]] || fail "ADMIN_HOME должен быть безопасным абсолютным путём."
[[ "$ADMIN_UID" =~ ^[0-9]+$ && "$ADMIN_GID" =~ ^[0-9]+$ ]] || fail "ADMIN_UID и ADMIN_GID должны быть числами."
[[ "$SSH_PORT" =~ ^[0-9]+$ ]] && (( SSH_PORT >= 1 && SSH_PORT <= 65535 )) || fail "Некорректный SSH_PORT."
[[ "$WG_PORT" =~ ^[0-9]+$ ]] && (( WG_PORT >= 1 && WG_PORT <= 65535 )) || fail "Некорректный WG_PORT."
[[ "$WG_IF" =~ ^[A-Za-z0-9_.:-]+$ ]] || fail "Некорректное имя WG_IF."
[[ "$WG_SERVER_ADDR" =~ ^[0-9.]+/[0-9]{1,2}$ && "$VPN_NET" =~ ^[0-9.]+/[0-9]{1,2}$ ]] || fail "WG_SERVER_ADDR и VPN_NET должны быть IPv4 CIDR."
[[ "$WORK_DIR_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || fail "Некорректный WORK_DIR_NAME."

CURRENT_USER="$(id -un)"
[[ "$EUID" -ne 0 ]] || fail "Запусти скрипт от ${ADMIN_USER}, не от root."
[[ "$CURRENT_USER" == "$ADMIN_USER" ]] || fail "Скрипт должен запускаться от ${ADMIN_USER}; текущий пользователь: ${CURRENT_USER}."
[[ "$(id -u)" == "$ADMIN_UID" ]] || fail "Ожидается UID ${ADMIN_UID}."
[[ "$(id -g)" == "$ADMIN_GID" ]] || fail "Ожидается основной GID ${ADMIN_GID}."
PASSWD_HOME="$(getent passwd "$ADMIN_USER" | awk -F: '{print $6}')"
[[ "$PASSWD_HOME" == "$ADMIN_HOME" ]] || fail "ADMIN_HOME в конфигурации не совпадает с домашним каталогом пользователя."
PRIMARY_GROUP="$(getent group "$ADMIN_GID" | awk -F: 'NR==1 {print $1}')"
[[ "$PRIMARY_GROUP" == "$ADMIN_GROUP" ]] || fail "Для GID ${ADMIN_GID} ожидается основная группа ${ADMIN_GROUP}."

WORK_DIR="${ADMIN_HOME}/${WORK_DIR_NAME}"
[[ -d "$WORK_DIR" && ! -L "$WORK_DIR" && -O "$WORK_DIR" && -w "$WORK_DIR" ]] || fail "Рабочий каталог ${WORK_DIR} должен существовать, принадлежать ${ADMIN_USER} и быть доступен для записи."
[[ "$(stat -c '%a' "$WORK_DIR")" == "700" ]] || fail "Для ${WORK_DIR} ожидаются права 700."

for cmd in sudo gpg gpg-connect-agent tar gzip sha256sum find sort xargs dpkg-query apt-mark \
  systemctl ip getent id date mktemp findmnt cp chmod stat du awk sshd wg wg-quick ufw tty \
  rm rmdir mv grep; do
  command -v "$cmd" >/dev/null 2>&1 || fail "Не найдена команда '${cmd}'."
done

log "Проверка sudo."
sudo -v || fail "Не удалось подтвердить sudo-доступ."
[[ -t 0 ]] || fail "Запусти скрипт из интерактивного терминала для ввода пароля GPG."
GPG_TTY="$(tty 2>/dev/null)" || fail "Не удалось определить текущий терминал."
[[ -n "$GPG_TTY" ]] || fail "Не удалось определить текущий терминал."
export GPG_TTY
gpg-connect-agent updatestartuptty /bye >/dev/null 2>&1 || fail "Не удалось настроить gpg-agent для текущего терминала."

# Ensure the effective source SSH port matches the configured migration port.
if ! sudo sshd -T 2>/dev/null | awk -v p="$SSH_PORT" '$1=="port" && $2==p {ok=1} END {exit !ok}'; then
  fail "Эффективный SSH-порт не соответствует SSH_PORT=${SSH_PORT} в конфигурации."
fi
sudo wg-quick strip "$WG_IF" >/dev/null 2>&1 || fail "Конфигурация WireGuard ${WG_IF} не прошла проверку."

TIMESTAMP="$(date '+%Y%m%d-%H%M%S')"
FINAL_ARCHIVE="${WORK_DIR}/vps-backup-${TIMESTAMP}.tar.gz.gpg"
[[ ! -e "$FINAL_ARCHIVE" ]] || fail "Архив с таким именем уже существует; перезапись запрещена."
TMP_DIR="$(mktemp -d "${WORK_DIR}/.vps-backup-${TIMESTAMP}.XXXXXX")" || fail "Не удалось создать временный каталог."
chmod 700 "$TMP_DIR"
TMP_ARCHIVE="${TMP_DIR}/archive.tar.gz.gpg"
cleanup() {
  local rc=$?
  trap - EXIT
  [[ -z "${TMP_DIR:-}" || ! -d "$TMP_DIR" ]] || rm -rf -- "$TMP_DIR" || true
  exit "$rc"
}
trap cleanup EXIT

log "Сбор конфигураций и системной инвентаризации."
log "Открытые временные данные размещаются в RAM (/run); на диск записывается только зашифрованный архив."
log "GPG запросит постоянный пароль резервной копии интерактивно."

sudo bash -s -- "$ADMIN_USER" "$ADMIN_HOME" "$SCRIPT_VERSION" "$WG_IF" "$SSH_PORT" "$WG_PORT" \
  "$WG_SERVER_ADDR" "$VPN_NET" "$ADMIN_GROUP" "$ADMIN_UID" "$ADMIN_GID" <<'ROOT_HELPER' | \
  gpg --symmetric --cipher-algo AES256 --compress-algo none --no-symkey-cache --output "$TMP_ARCHIVE"
set -Eeuo pipefail
umask 077
ADMIN_USER="$1"; ADMIN_HOME="$2"; SCRIPT_VERSION="$3"; WG_IF="$4"; SSH_PORT="$5"; WG_PORT="$6"
WG_SERVER_ADDR="$7"; VPN_NET="$8"; ADMIN_GROUP="$9"; ADMIN_UID="${10}"; ADMIN_GID="${11}"
fail_root() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
RUN_FS="$(findmnt -n -o FSTYPE --target /run 2>/dev/null || true)"
[[ "$RUN_FS" == "tmpfs" ]] || fail_root "/run не является tmpfs; создание открытой staging-копии на диске запрещено."
STAGE="$(mktemp -d /run/vps-backup.XXXXXX)" || fail_root "Не удалось создать staging-каталог в RAM."
chmod 700 "$STAGE"
trap 'rm -rf -- "$STAGE"' EXIT HUP INT TERM

[[ -d /etc/wireguard && -f "/etc/wireguard/${WG_IF}.conf" ]] || fail_root "Не найдена конфигурация /etc/wireguard/${WG_IF}.conf."
[[ -f /etc/wireguard/server_private.key && -f /etc/wireguard/server_public.key ]] || fail_root "Не найдены отдельные ключи WireGuard-сервера."
[[ -f /etc/ssh/sshd_config && -d /etc/ssh/sshd_config.d ]] || fail_root "Не найдена конфигурация SSH."
[[ -d /etc/ufw && -f /etc/default/ufw ]] || fail_root "Не найдена конфигурация UFW."
[[ -f "${ADMIN_HOME}/.ssh/authorized_keys" ]] || fail_root "Не найден authorized_keys пользователя ${ADMIN_USER}."
shopt -s nullglob
HOST_KEY_FILES=(/etc/ssh/ssh_host_*)
((${#HOST_KEY_FILES[@]} > 0)) || fail_root "Не найдены SSH host keys."
shopt -u nullglob
if find /etc/wireguard /etc/ufw /etc/ssh/sshd_config.d -mindepth 1 ! -type f ! -type d -print -quit | grep -q .; then
  fail_root "В резервируемых каталогах обнаружены ссылки или специальные файлы; сначала проверь их вручную."
fi
wg-quick strip "$WG_IF" >/dev/null 2>&1 || fail_root "Конфигурация WireGuard не прошла проверку."
sshd -t >/dev/null 2>&1 || fail_root "Конфигурация SSH не прошла проверку."

WG_CONF="/etc/wireguard/${WG_IF}.conf"
WG_ADDR_IN_CONFIG="$(awk -F= '/^[[:space:]]*Address[[:space:]]*=/ {gsub(/[[:space:]]/,"",$2); print $2; exit}' "$WG_CONF")"
WG_PORT_IN_CONFIG="$(awk -F= '/^[[:space:]]*ListenPort[[:space:]]*=/ {gsub(/[[:space:]]/,"",$2); print $2; exit}' "$WG_CONF")"
[[ "$WG_ADDR_IN_CONFIG" == "$WG_SERVER_ADDR" ]] || fail_root "Address в ${WG_CONF} не совпадает с WG_SERVER_ADDR в конфигурации комплекта."
[[ "$WG_PORT_IN_CONFIG" == "$WG_PORT" ]] || fail_root "ListenPort в ${WG_CONF} не совпадает с WG_PORT в конфигурации комплекта."

mkdir -p "$STAGE/payload/etc/ssh" "$STAGE/payload/etc/default" "$STAGE/payload/home" "$STAGE/inventory"
cp -a --parents /etc/wireguard "$STAGE/payload"
cp -a /etc/ssh/sshd_config "$STAGE/payload/etc/ssh/"
cp -a /etc/ssh/sshd_config.d "$STAGE/payload/etc/ssh/"
cp -a "${HOST_KEY_FILES[@]}" "$STAGE/payload/etc/ssh/"
cp -a /etc/ufw "$STAGE/payload/etc/"
cp -a /etc/default/ufw "$STAGE/payload/etc/default/"
cp -a --parents "${ADMIN_HOME}/.ssh/authorized_keys" "$STAGE/payload"

cat /etc/os-release > "$STAGE/inventory/os-release.txt"
uname -a > "$STAGE/inventory/kernel.txt"
dpkg-query -W -f='${binary:Package}\t${Version}\t${db:Status-Status}\n' | awk -F '\t' '$3=="installed" {print $1 "\t" $2}' | sort > "$STAGE/inventory/installed-packages.tsv"
apt-mark showmanual | sort > "$STAGE/inventory/apt-manual.txt"
systemctl list-units --type=service --all --no-legend --no-pager > "$STAGE/inventory/services-state.txt"
systemctl list-unit-files --type=service --no-legend --no-pager > "$STAGE/inventory/services-enabled.txt"
systemctl list-timers --all --no-legend --no-pager > "$STAGE/inventory/systemd-timers.txt"
{
  printf '%s\n' '=== passwd entry ==='; getent passwd "$ADMIN_USER"
  printf '\n%s\n' '=== uid, primary gid and supplementary groups ==='; id "$ADMIN_USER"
  printf '\n%s\n' '=== sudo privileges ==='; sudo -l -U "$ADMIN_USER"
} > "$STAGE/inventory/user-${ADMIN_USER}.txt" 2>&1
{
  printf 'ADMIN_USER=%s\nADMIN_GROUP=%s\nADMIN_UID=%s\nADMIN_GID=%s\nADMIN_HOME=%s\n' "$ADMIN_USER" "$ADMIN_GROUP" "$ADMIN_UID" "$ADMIN_GID" "$ADMIN_HOME"
  printf 'SSH_PORT=%s\nWG_IF=%s\nWG_PORT=%s\nWG_SERVER_ADDR=%s\nVPN_NET=%s\n' "$SSH_PORT" "$WG_IF" "$WG_PORT" "$WG_SERVER_ADDR" "$VPN_NET"
} > "$STAGE/inventory/migration-settings.txt"
{
  printf '%s\n' '=== links ==='; ip -brief link show
  printf '\n%s\n' '=== addresses ==='; ip -brief address show
  printf '\n%s\n' '=== IPv4 routes ==='; ip -4 route show table all
  printf '\n%s\n' '=== IPv6 routes ==='; ip -6 route show table all
  printf '\n%s\n' '=== DNS ==='
  if command -v resolvectl >/dev/null 2>&1; then resolvectl status; else cat /etc/resolv.conf; fi
  printf '\n%s\n' '=== UFW runtime status ==='; ufw status verbose
} > "$STAGE/inventory/network-reference.txt" 2>&1

{
  printf '# VPS backup manifest\n\n'
  printf -- '- Created on source VPS: `%s`\n' "$(date --iso-8601=seconds)"
  printf -- '- Backup script version: `%s`\n' "$SCRIPT_VERSION"
  . /etc/os-release
  printf -- '- Operating system: `%s`\n' "${PRETTY_NAME:-unknown}"
  printf -- '- Kernel: `%s`\n\n' "$(uname -r)"
  printf '## Included files\n\n'
  while IFS= read -r -d '' path; do
    rel="${path#"$STAGE/"}"
    case "$rel" in
      payload/etc/wireguard/server_private.key) purpose='Приватный ключ WireGuard-сервера; секрет.' ;;
      payload/etc/wireguard/server_public.key) purpose='Публичный ключ WireGuard-сервера.' ;;
      payload/etc/wireguard/*) purpose='Конфигурация WireGuard и дополнительные файлы; могут содержать секреты.' ;;
      payload/etc/ssh/ssh_host_*_key) purpose='Приватный SSH host key; секрет.' ;;
      payload/etc/ssh/ssh_host_*.pub) purpose='Публичный SSH host key.' ;;
      payload/etc/ssh/ssh_host_*) purpose='Дополнительный файл SSH host identity.' ;;
      payload/etc/ssh/sshd_config) purpose='Основная конфигурация SSH; справочная копия, не заменять целиком.' ;;
      payload/etc/ssh/sshd_config.d/*) purpose='SSH drop-in; справочная копия, на новый VPS автоматически не переносить.' ;;
      payload/etc/ufw/*) purpose='Конфигурация UFW; адаптировать WAN-интерфейс при восстановлении.' ;;
      payload/etc/default/ufw) purpose='Политики UFW и поддержка IPv6.' ;;
      payload${ADMIN_HOME}/.ssh/authorized_keys) purpose='Публичные ключи разрешённых SSH-клиентов.' ;;
      inventory/*) purpose='Справочная системная инвентаризация; не применять автоматически.' ;;
      *) purpose='Файл резервной копии.' ;;
    esac
    printf -- '- `%s` — %s\n' "$rel" "$purpose"
  done < <(find "$STAGE/payload" "$STAGE/inventory" \( -type f -o -type l \) -print0 | sort -z)
  printf '\n## Restore notes\n\n'
  printf '%s\n' \
    '- Old public IP, MAC, WAN interface, gateway, Netplan and provider cloud-init settings are not restored.' \
    '- WireGuard server keys, peers and client VPN addresses are preserved.' \
    '- SSH host keys and authorized_keys are preserved.' \
    '- The saved SSH drop-in directory is informational and is not copied to the target.' \
    '- UFW NAT and forwarding rules must be adapted to the target WAN interface.'
} > "$STAGE/MANIFEST.md"
(
  cd "$STAGE"
  find payload inventory -type f -print0 | sort -z | xargs -0 -r sha256sum
  sha256sum MANIFEST.md
) > "$STAGE/SHA256SUMS"

# Write only a tar stream to stdout; plaintext staging remains in /run tmpfs.
tar -C "$STAGE" --numeric-owner -czf - .
ROOT_HELPER

[[ -s "$TMP_ARCHIVE" ]] || fail "GPG не создал непустой архив."
[[ ! -e "$FINAL_ARCHIVE" ]] || fail "Целевой архив уже существует; перезапись запрещена."
mv -n -- "$TMP_ARCHIVE" "$FINAL_ARCHIVE"
[[ ! -e "$TMP_ARCHIVE" ]] || fail "Не удалось переместить временный архив без перезаписи."
rmdir -- "$TMP_DIR"
TMP_DIR=""
chmod 600 "$FINAL_ARCHIVE"
log "Резервная копия создана: ${FINAL_ARCHIVE}"
log "Размер: $(du -h -- "$FINAL_ARCHIVE" | awk '{print $1}')"
log "SHA-256 для проверки передачи:"
sha256sum -- "$FINAL_ARCHIVE"
