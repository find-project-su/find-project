#!/usr/bin/env bash
# vps-check.sh — read-only health check for a standard SSH/SOCKS5 + WireGuard VPS.
# Run as ADMIN_USER, not root. Requires vps-migration.conf beside this script.

set -uo pipefail
IFS=$'\n\t'
umask 077
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
CONFIG_FILE="${SCRIPT_DIR}/vps-migration.conf"
[[ -f "$CONFIG_FILE" && ! -L "$CONFIG_FILE" ]] || { echo '[ERROR] Не найден vps-migration.conf.' >&2; exit 2; }
# shellcheck source=/dev/null
source "$CONFIG_FILE"
: "${ADMIN_USER:?}" "${ADMIN_GROUP:?}" "${ADMIN_UID:?}" "${ADMIN_GID:?}" "${ADMIN_HOME:?}" \
  "${SSH_PORT:?}" "${WG_IF:?}" "${WG_PORT:?}" "${WG_SERVER_ADDR:?}" "${VPN_NET:?}" "${WORK_DIR_NAME:?}"
[[ "$ADMIN_USER" =~ ^[a-z_][a-z0-9_-]*$ && "$ADMIN_GROUP" =~ ^[a-z_][a-z0-9_-]*$ ]] || { echo '[ERROR] Некорректное имя пользователя или группы.' >&2; exit 2; }
[[ "$ADMIN_UID" =~ ^[0-9]+$ && "$ADMIN_GID" =~ ^[0-9]+$ && "$SSH_PORT" =~ ^[0-9]+$ && "$WG_PORT" =~ ^[0-9]+$ ]] || { echo '[ERROR] UID/GID и порты должны быть числами.' >&2; exit 2; }
[[ "$WG_SERVER_ADDR" =~ ^[0-9.]+/[0-9]{1,2}$ && "$VPN_NET" =~ ^[0-9.]+/[0-9]{1,2}$ && "$WG_IF" =~ ^[A-Za-z0-9_.:-]+$ && "$WORK_DIR_NAME" =~ ^[A-Za-z0-9._-]+$ && "$ADMIN_HOME" == /* && "$ADMIN_HOME" != "/" && "$ADMIN_HOME" != *".."* ]] || { echo '[ERROR] Некорректные сетевые параметры или ADMIN_HOME.' >&2; exit 2; }

PASS_COUNT=0; WARN_COUNT=0; FAIL_COUNT=0
pass() { printf '[PASS] %s\n' "$1"; PASS_COUNT=$((PASS_COUNT+1)); }
warn() { printf '[WARN] %s\n' "$1"; WARN_COUNT=$((WARN_COUNT+1)); }
fail_check() { printf '[FAIL] %s\n' "$1"; FAIL_COUNT=$((FAIL_COUNT+1)); }
check_command() { command -v "$1" >/dev/null 2>&1 && pass "Команда доступна: $1" || fail_check "Не найдена команда: $1"; }
check_file() {
  local path="$1" mode="$2" owner="$3" group="$4" actual
  if [[ ! -e "$path" ]]; then fail_check "Не найдено: ${path}"; return; fi
  actual="$(sudo stat -c '%a %U %G' -- "$path" 2>/dev/null)" || { fail_check "Не удалось проверить ${path}"; return; }
  [[ "$actual" == "$mode $owner $group" ]] && pass "Права и владелец корректны: ${path}" || fail_check "Ожидаются ${mode} ${owner}:${group}: ${path}"
}
check_ufw_rule() {
  local rule="$1" status
  status="$(sudo ufw status 2>/dev/null)" || { fail_check "Не удалось прочитать UFW rule ${rule}"; return; }
  printf '%s\n' "$status" | awk -v r="$rule" '$1==r && $2=="ALLOW" && $3=="IN" {ok=1} END{exit !ok}' && pass "UFW разрешает ${rule}" || fail_check "В UFW отсутствует разрешение ${rule}"
}

printf '\n=== VPS CHECK ===\n'
[[ "$EUID" -ne 0 ]] || { echo '[ERROR] Запусти скрипт от административного пользователя, не от root.' >&2; exit 2; }
[[ "$(id -un)" == "$ADMIN_USER" && "$(id -u)" == "$ADMIN_UID" && "$(id -g)" == "$ADMIN_GID" ]] || { echo '[ERROR] Пользователь или UID/GID не совпадают с vps-migration.conf.' >&2; exit 2; }
[[ "$(getent passwd "$ADMIN_USER" | awk -F: '{print $6}')" == "$ADMIN_HOME" ]] || { echo '[ERROR] ADMIN_HOME не совпадает с passwd.' >&2; exit 2; }
[[ "$(getent group "$ADMIN_GID" | awk -F: 'NR==1{print $1}')" == "$ADMIN_GROUP" ]] || { echo "[ERROR] Основная группа не соответствует ADMIN_GROUP=${ADMIN_GROUP}." >&2; exit 2; }
pass "Пользователь ${ADMIN_USER}, UID/GID ${ADMIN_UID}:${ADMIN_GID}, группа ${ADMIN_GROUP}"
for cmd in sudo id stat systemctl sshd ss awk grep ip sysctl iptables ufw wg wg-quick getent find wc; do check_command "$cmd"; done
for cmd in sudo sshd ss ip sysctl iptables ufw wg wg-quick systemctl stat awk grep find wc; do
  command -v "$cmd" >/dev/null 2>&1 || { printf '\n[SUMMARY] Проверки прерваны: отсутствует %s.\n' "$cmd"; exit 2; }
done
sudo -v || { fail_check 'Не удалось подтвердить sudo'; printf '\n[SUMMARY] FAIL=%s\n' "$FAIL_COUNT"; exit 1; }
pass 'Права sudo подтверждены'

printf '\n--- SSH ---\n'
sudo sshd -t >/dev/null 2>&1 && pass 'Конфигурация SSH корректна' || fail_check 'sshd -t завершился ошибкой'
systemctl is-active --quiet ssh && pass 'Служба SSH активна' || fail_check 'Служба SSH не активна'
systemctl is-enabled --quiet ssh 2>/dev/null && pass 'SSH включён в автозапуск' || warn 'Не удалось подтвердить автозапуск SSH'
sudo ss -ltnH | awk -v p="$SSH_PORT" '$4 ~ (":" p "$") {ok=1} END{exit !ok}' && pass "SSH слушает TCP ${SSH_PORT}" || fail_check "SSH не слушает TCP ${SSH_PORT}"
check_file "${ADMIN_HOME}/.ssh" 700 "$ADMIN_USER" "$ADMIN_GROUP"
check_file "${ADMIN_HOME}/.ssh/authorized_keys" 600 "$ADMIN_USER" "$ADMIN_GROUP"
[[ -s "${ADMIN_HOME}/.ssh/authorized_keys" ]] && pass 'authorized_keys не пуст' || fail_check 'authorized_keys отсутствует или пуст'
if sudo find /etc/ssh -maxdepth 1 -type f -name 'ssh_host_*_key' -print -quit | grep -q .; then pass 'Приватные SSH host keys присутствуют'; else fail_check 'SSH host keys не найдены'; fi
FORWARDING="$(sudo sshd -T | awk '$1=="allowtcpforwarding" {print $2;exit}')"
case "$FORWARDING" in local) pass 'SSH Dynamic Forwarding разрешён (local)' ;; yes) warn 'AllowTcpForwarding=yes; рекомендуется local' ;; *) fail_check "AllowTcpForwarding=${FORWARDING:-unknown}" ;; esac

printf '\n--- WIREGUARD ---\n'
check_file /etc/wireguard 700 root root
check_file /etc/wireguard/server_private.key 600 root root
check_file /etc/wireguard/server_public.key 600 root root
check_file "/etc/wireguard/${WG_IF}.conf" 600 root root
sudo wg-quick strip "$WG_IF" >/dev/null 2>&1 && pass "Конфигурация ${WG_IF} корректна" || fail_check "Ошибка конфигурации ${WG_IF}"
sudo bash -c 'wg pubkey < /etc/wireguard/server_private.key | cmp -s - /etc/wireguard/server_public.key' 2>/dev/null && pass 'Ключи WireGuard соответствуют друг другу' || fail_check 'Не удалось подтвердить соответствие ключей WireGuard'
systemctl is-active --quiet "wg-quick@${WG_IF}" && ip link show "$WG_IF" >/dev/null 2>&1 && pass "${WG_IF} активен" || fail_check "${WG_IF} или служба не активны"
systemctl is-enabled --quiet "wg-quick@${WG_IF}" 2>/dev/null && pass 'WireGuard включён в автозапуск' || fail_check 'WireGuard не включён в автозапуск'
ip -4 -o addr show dev "$WG_IF" | awk -v a="$WG_SERVER_ADDR" '{for(i=4;i<=NF;i++)if($i==a)ok=1}END{exit !ok}' && pass "Адрес ${WG_SERVER_ADDR} назначен" || fail_check "На ${WG_IF} отсутствует ${WG_SERVER_ADDR}"
[[ "$(sudo wg show "$WG_IF" listen-port 2>/dev/null || true)" == "$WG_PORT" ]] && pass "WireGuard слушает UDP ${WG_PORT}" || fail_check "WireGuard listen port не равен ${WG_PORT}"
CONFIG_PEERS="$(sudo grep -cE '^[[:space:]]*\[Peer\][[:space:]]*$' "/etc/wireguard/${WG_IF}.conf" 2>/dev/null || true)"
RUNTIME_PEERS="$(sudo wg show "$WG_IF" peers 2>/dev/null | wc -l | awk '{print $1}')"
if [[ "$CONFIG_PEERS" =~ ^[0-9]+$ && "$RUNTIME_PEERS" =~ ^[0-9]+$ ]]; then
  [[ "$CONFIG_PEERS" == "$RUNTIME_PEERS" ]] && pass "Число peers совпадает: ${RUNTIME_PEERS}" || warn "Peers в конфиге=${CONFIG_PEERS}, активных=${RUNTIME_PEERS}"
else warn 'Не удалось сравнить число peers'; fi

printf '\n--- FIREWALL / NAT / ROUTING ---\n'
UFW_STATUS="$(sudo ufw status 2>/dev/null || true)"
printf '%s\n' "$UFW_STATUS" | grep -q '^Status: active' && pass 'UFW активен' || fail_check 'UFW не активен'
check_ufw_rule "${SSH_PORT}/tcp"
check_ufw_rule "${WG_PORT}/udp"
sudo grep -qE '^[[:space:]]*IPV6=yes([[:space:]]|$)' /etc/default/ufw && pass 'В UFW включена обработка IPv6' || fail_check 'IPV6=yes не найден'
for policy in 'DEFAULT_INPUT_POLICY="DROP"' 'DEFAULT_OUTPUT_POLICY="ACCEPT"' 'DEFAULT_FORWARD_POLICY="DROP"'; do
  sudo grep -Fqx -- "$policy" /etc/default/ufw && pass "Политика UFW: ${policy}" || fail_check "Не найдена политика ${policy}"
done
[[ "$(sysctl -n net.ipv4.ip_forward 2>/dev/null || true)" == 1 ]] && pass 'IPv4 forwarding включён' || fail_check 'IPv4 forwarding выключен'
sudo grep -Eq '^[[:space:]]*net/ipv4/ip_forward[[:space:]]*=[[:space:]]*1([[:space:]]|$)' /etc/ufw/sysctl.conf && pass 'IPv4 forwarding задан постоянно' || fail_check 'Не найден постоянный IPv4 forwarding'
WAN_IF="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++)if($i=="dev"){print $(i+1);exit}}')"
if [[ -n "$WAN_IF" ]]; then
  pass "WAN-интерфейс: ${WAN_IF}"
  sudo iptables -t nat -C POSTROUTING -s "$VPN_NET" -o "$WAN_IF" -j MASQUERADE >/dev/null 2>&1 && pass 'NAT MASQUERADE найден' || fail_check 'NAT MASQUERADE для VPN-сети не найден'
  FORWARD_RULES="$(sudo iptables -S ufw-user-forward 2>/dev/null || true)"
  printf '%s\n' "$FORWARD_RULES" | grep -F -- "-i ${WG_IF}" | grep -F -- "-o ${WAN_IF}" | grep -F -- "-s ${VPN_NET}" >/dev/null && pass "Forwarding ${WG_IF} -> ${WAN_IF} найден" || fail_check 'UFW forwarding rule не найден'
else fail_check 'Не удалось определить WAN-интерфейс'; fi

printf '\n=== SUMMARY ===\nPASS: %s\nWARN: %s\nFAIL: %s\n' "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT"
if ((FAIL_COUNT>0)); then printf '[RESULT] Есть проблемы, требующие устранения.\n'; exit 1; fi
if ((WARN_COUNT>0)); then printf '[RESULT] Критических ошибок нет, но есть предупреждения.\n'; exit 0; fi
printf '[RESULT] Все проверки пройдены.\n'
