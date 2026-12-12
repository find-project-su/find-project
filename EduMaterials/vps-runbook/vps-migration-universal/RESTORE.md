# VPS Migration — руководство по резервному копированию и восстановлению

**Целевая платформа:** Ubuntu Server 24.04 LTS, публичный IPv4, OpenSSH + SOCKS5, WireGuard, UFW и iptables.

**Статус:** универсальная редакция для похожих конфигураций. Перед применением обязательно настройте `vps-migration.conf` и проверьте соответствие текущего сервера описанной схеме.

> Скрипты восстановления и диагностики следует сначала внимательно проверить на отдельном тестовом VPS. Не запускайте `vps-restore.sh` на действующем сервере-источнике. При критической ошибке остановитесь; автоматического rollback нет.

---

## 1. Как устроен комплект

```text
vps-migration/
├── vps-migration.conf.example
├── vps-migration.conf
├── vps-backup.sh
├── vps-validate-backup.sh
├── vps-restore.sh
├── vps-check.sh
├── README.md
└── RESTORE.md
```

`vps-migration.conf.example` — шаблон. Скопируйте его в `vps-migration.conf` и настройте параметры. Реальный `vps-migration.conf` не включайте в публичный репозиторий, если он содержит внутренние сведения о вашей инфраструктуре.

В конфигурации задаются:

- административный пользователь, основная группа, UID/GID и домашний каталог;
- SSH TCP-порт;
- имя WireGuard-интерфейса и UDP-порт;
- адрес WireGuard-сервера и VPN-подсеть;
- имя рабочего каталога.

Одна и та же конфигурация используется всеми четырьмя скриптами. Если параметры архива не совпадают с текущим `vps-migration.conf`, валидатор и restore остановятся.

## 2. Поддерживаемая схема и что резервируется

Комплект рассчитан на один публичный IPv4 и один WAN-интерфейс.

| Компонент | Что включается в архив |
|---|---|
| WireGuard | Весь `/etc/wireguard/`, включая server private/public keys, конфигурацию интерфейса и peers |
| SSH | `sshd_config`, `sshd_config.d` для справки, `ssh_host_*`, `authorized_keys` администратора |
| UFW | Весь `/etc/ufw/` и `/etc/default/ufw` |
| Инвентаризация | ОС, ядро, пакеты и версии, вручную установленные пакеты, службы, systemd timers, параметры учётной записи, параметры миграции и сетевой снимок |
| Служебные файлы архива | `MANIFEST.md`, `SHA256SUMS` |

Архив содержит секреты: приватный ключ WireGuard-сервера, `wg0.conf` и приватные SSH host keys. Храните архив только в зашифрованном виде.

Не переносятся буквально старые публичный IP, MAC, WAN-интерфейс, шлюз, Netplan и provider-specific cloud-init. DNS нового VPS не переопределяется старым значением. Дополнительные SSH drop-in исходного сервера сохраняются в backup для справки, но автоматически не устанавливаются на целевой VPS.

Приватные ключи клиентских устройств не хранятся на сервере и не входят в архив. Если используются WireGuard PSK, они содержатся в `wg0.conf` и будут включены в зашифрованную резервную копию.

## 3. Настроить универсальную конфигурацию

На компьютере администратора создайте копию:

```text
vps-migration.conf.example → vps-migration.conf
```

Отредактируйте `vps-migration.conf`. Пример типовой конфигурации:

```bash
ADMIN_USER="vpnadmin"
ADMIN_GROUP="vpnadmin"
ADMIN_UID="1000"
ADMIN_GID="1000"
ADMIN_HOME="/home/vpnadmin"
SSH_PORT="22"
WG_IF="wg0"
WG_PORT="51820"
WG_SERVER_ADDR="10.66.66.1/24"
VPN_NET="10.66.66.0/24"
WORK_DIR_NAME="vps-migration"
```

Значения выше — примеры, не универсальные константы. Проверьте фактические значения на старом VPS. UID/GID можно узнать через `id USER`; домашний каталог — через `getent passwd USER`; SSH-порт — через эффективную конфигурацию `sshd`; сетевые значения WireGuard — из его server config.

Рабочий каталог будет `${ADMIN_HOME}/${WORK_DIR_NAME}`. Например, при `ADMIN_HOME=/home/vpnadmin` это `/home/vpnadmin/vps-migration`.

Скопируйте комплект и один и тот же файл `vps-migration.conf` на старый и будущий новый VPS. Архив создаётся с параметрами из файла и не содержит пароль GPG.

## 4. Подготовить рабочий каталог на старом VPS

На исходном сервере под `ADMIN_USER`:

```bash
WORK_DIR_NAME="vps-migration"  # должно совпадать с vps-migration.conf
mkdir -p "$HOME/$WORK_DIR_NAME"
chmod 700 "$HOME/$WORK_DIR_NAME"
```

Путь должен соответствовать `ADMIN_HOME/WORK_DIR_NAME` из настроек. Если домашний каталог отличается, используйте полный вычисленный путь.

Убедитесь, что установлены необходимые инструменты. На Ubuntu 24.04 обычно достаточно:

```bash
sudo apt update
sudo apt install -y gnupg tar gzip wireguard-tools openssh-server ufw iptables
```

В Git Bash на Windows задайте пользователя, IP и рабочий путь старого VPS, затем передайте конфигурацию и два скрипта:

```bash
source "$HOME/bin/vps-migration/vps-migration.conf"
OLD_VPS_IP="REPLACE_WITH_OLD_VPS_IP"
OLD_WORK_DIR="${ADMIN_HOME}/${WORK_DIR_NAME}"

scp -P "$SSH_PORT" "$HOME/bin/vps-migration/vps-migration.conf" \
    "$HOME/bin/vps-migration/vps-backup.sh" \
    "$HOME/bin/vps-migration/vps-validate-backup.sh" \
    "${ADMIN_USER}@${OLD_VPS_IP}:${OLD_WORK_DIR}/"
```

Не передавайте приватные ключи отдельными файлами.

## 5. Создать и проверить backup на старом VPS

Работайте под административным пользователем, не под root:

```bash
source ./vps-migration.conf
WORK_DIR="${ADMIN_HOME}/${WORK_DIR_NAME}"
cd "$WORK_DIR"
bash -n vps-backup.sh
bash -n vps-validate-backup.sh
./vps-backup.sh
```

Скрипт запросит постоянный пароль GPG интерактивно. Используется симметричное шифрование AES-256. Не сохраняйте пароль в конфигурации и не передавайте его как аргумент командной строки.

На выходе будет создан файл вида:

```text
vps-backup-YYYYMMDD-HHMMSS.tar.gz.gpg
```

Скрипт выведет размер архива и SHA-256. Затем проверьте его тем же валидатором:

```bash
./vps-validate-backup.sh vps-backup-YYYYMMDD-HHMMSS.tar.gz.gpg
```

Введите пароль GPG. Валидатор проверяет GPG, TAR/GZIP, конфигурационные файлы, пару ключей WireGuard, соответствие параметров, манифест и контрольные суммы. При любой ошибке не используйте архив.

Резервное копирование не останавливает SSH, WireGuard и UFW. Открытая staging-копия создаётся в `/run` (tmpfs); если `/run` не является tmpfs, скрипт остановится.

## 6. Передать архив на компьютер и проверить копию

Пример для Git Bash на Windows. Задайте фактический адрес старого VPS и точное имя архива:

```bash
source "$HOME/bin/vps-migration/vps-migration.conf"
OLD_VPS_IP="REPLACE_WITH_OLD_VPS_IP"
OLD_WORK_DIR="${ADMIN_HOME}/${WORK_DIR_NAME}"
ARCHIVE="vps-backup-YYYYMMDD-HHMMSS.tar.gz.gpg"
mkdir -p "$HOME/bin/vps-backups"
scp -P "$SSH_PORT" "${ADMIN_USER}@${OLD_VPS_IP}:${OLD_WORK_DIR}/${ARCHIVE}" "$HOME/bin/vps-backups/"
```

На Windows откройте PowerShell и вычислите хеш локального файла:

```powershell
$Archive = "vps-backup-YYYYMMDD-HHMMSS.tar.gz.gpg"
$BackupDir = Join-Path $HOME "bin\vps-backups"
Get-FileHash -Algorithm SHA256 (Join-Path $BackupDir $Archive)
```

Сравните его с SHA-256, выведенным `vps-backup.sh` на старом VPS. Регистр букв не имеет значения. Не удаляйте архив на VPS до успешной проверки локальной копии. Автоматического удаления старых архивов нет.

## 7. Подготовить новый VPS

Создайте новый VPS с Ubuntu Server 24.04 LTS и публичным IPv4. Получите первоначальный SSH-доступ от провайдера. Внешний cloud firewall/security group, если он есть, настраивается отдельно: как минимум он должен пропускать TCP `SSH_PORT` и UDP `WG_PORT`.

### 7.1. Создать или проверить административного пользователя

До передачи архива на новом VPS должен существовать пользователь, параметры которого совпадают с `vps-migration.conf`:

- имя `ADMIN_USER`;
- основная группа `ADMIN_GROUP`;
- UID/GID из конфигурации;
- домашний каталог `ADMIN_HOME`;
- членство в группе `sudo`;
- доступная оболочка, обычно `/bin/bash`.

Если пользователь ещё не существует, создайте его с указанными UID/GID и домашним каталогом. Не назначайте занятые UID/GID другой учётной записи. Установите новый пароль пользователя командой `passwd`; пароль и старый password hash из исходной системы не переносятся.

Добавьте в `authorized_keys` публичный ключ Windows-компьютера, с которого будет выполняться миграция. Для бесшовного перехода используйте ключ, который уже разрешён на исходном VPS: при восстановлении `authorized_keys` целевого VPS заменяется файлом из backup. Приватный ключ остаётся на компьютере.

### 7.2. Убедиться, что SSH работает

До восстановления проверьте новую независимую SSH-сессию под `ADMIN_USER`, используя `SSH_PORT` и ключ администратора. Также проверьте `sudo -v`. Новый SSH-порт должен совпадать с `SSH_PORT` в конфигурации.

До миграции на исходном VPS запишите отпечаток используемого SSH host key (например, Ed25519):

```bash
sudo ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
```

Сохраните fingerprint отдельно. Он понадобится для проверки прежней идентичности сервера после восстановления.

Установите минимум для проверки архива:

```bash
sudo apt update
sudo apt install -y gnupg wireguard-tools openssh-server ufw iptables
```

Создайте рабочий каталог:

```bash
WORK_DIR_NAME="vps-migration"  # должно совпадать с vps-migration.conf
sudo install -d -m 700 -o "$USER" -g "$(id -gn)" "$HOME/$WORK_DIR_NAME"
```

## 8. Передать комплект и архив на новый VPS

С Windows через Git Bash передайте `vps-migration.conf`, все четыре скрипта, документацию и выбранный архив в рабочий каталог нового VPS:

```bash
source "$HOME/bin/vps-migration/vps-migration.conf"
NEW_VPS_IP="REPLACE_WITH_NEW_VPS_IP"
WORK_DIR="${ADMIN_HOME}/${WORK_DIR_NAME}"
ARCHIVE="vps-backup-YYYYMMDD-HHMMSS.tar.gz.gpg"

scp -P "$SSH_PORT" "$HOME/bin/vps-migration/vps-migration.conf" \
    "$HOME/bin/vps-migration/vps-backup.sh" \
    "$HOME/bin/vps-migration/vps-validate-backup.sh" \
    "$HOME/bin/vps-migration/vps-restore.sh" \
    "$HOME/bin/vps-migration/vps-check.sh" \
    "$HOME/bin/vps-backups/$ARCHIVE" \
    "${ADMIN_USER}@${NEW_VPS_IP}:${WORK_DIR}/"
```

Замените значения заполнителей на параметры из `vps-migration.conf`. На новом VPS:

```bash
WORK_DIR_NAME="vps-migration"  # должно совпадать с vps-migration.conf
ARCHIVE="vps-backup-YYYYMMDD-HHMMSS.tar.gz.gpg"
cd "$HOME/$WORK_DIR_NAME"
chmod 755 ./*.sh
chmod 600 "$ARCHIVE"
ls -lh
```

Имя `ARCHIVE` задайте фактическое. Убедитесь, что конфигурация и все файлы находятся в одном каталоге.

## 9. Проверить архив на новом VPS

До восстановления выполните:

```bash
./vps-validate-backup.sh vps-backup-YYYYMMDD-HHMMSS.tar.gz.gpg
```

Введите пароль GPG. Продолжать можно только после успешной проверки. При несовпадении параметров архива с `vps-migration.conf` остановитесь и разберитесь, какая конфигурация выбрана неверно.

## 10. Восстановить конфигурацию

`vps-restore.sh` рассчитан на чистый целевой VPS:

- SSH должен быть доступен под административным пользователем;
- эффективный SSH-порт должен совпадать с `SSH_PORT`;
- UFW должен быть неактивен;
- интерфейс WireGuard ещё не должен существовать;
- маршрут к интернету через IPv4 должен быть определён.

Запустите:

```bash
./vps-restore.sh vps-backup-YYYYMMDD-HHMMSS.tar.gz.gpg
```

Скрипт повторно проверит архив, определит WAN-интерфейс, создаст страховочную копию конфигураций целевого VPS в `/root/vps-restore-pre-YYYYMMDD-HHMMSS.tar.gz`, покажет список изменений и попросит ввести `RESTORE`.

**Страховочная копия на целевом VPS не зашифрована**, поскольку хранится локально в `/root` с правами только root. Не скачивайте её в общедоступное место и не публикуйте.

### 10.1. Восстановление и проверка SSH

Скрипт восстанавливает прежние SSH host keys и `authorized_keys`, сохраняет штатный основной `sshd_config` нового VPS и не переносит исходные SSH drop-in. Создаётся только `AllowTcpForwarding local`.

После `sshd -t` служба SSH перечитывает настройки. Текущую SSH-сессию не закрывайте. Откройте новую независимую сессию и проверьте вход. Поскольку целевой IP ранее мог быть связан с временным host key нового образа, на Windows удалите запись именно для нового IP и порта:

```bash
source "$HOME/bin/vps-migration/vps-migration.conf"
NEW_VPS_IP="REPLACE_WITH_NEW_VPS_IP"
if [[ "$SSH_PORT" == "22" ]]; then
  ssh-keygen -R "$NEW_VPS_IP"
else
  ssh-keygen -R "[${NEW_VPS_IP}]:${SSH_PORT}"
fi

ssh -p "$SSH_PORT" -i ~/.ssh/YOUR_EXISTING_PRIVATE_KEY \
    -o IdentitiesOnly=yes "${ADMIN_USER}@${NEW_VPS_IP}"
```

При повторном подключении используйте SSH-команду с `-p SSH_PORT` (для порта 22 параметр `-p` можно опустить). Сравните предлагаемый отпечаток с записанным fingerprint исходного VPS. Не принимайте неизвестный или несовпадающий host key. После успешного входа и `sudo -v` вернитесь в исходную сессию restore и введите `SSH-OK`.

На время тестирования старый и новый VPS будут иметь одинаковые SSH host keys. Это намеренно сохраняет привычную идентичность для клиентов, но не оставляйте оба сервера с одинаковыми ключами работать постоянно: после проверки всех клиентов старый VPS нужно вывести из эксплуатации.

### 10.2. Применение UFW и повторная проверка SSH

Затем скрипт восстанавливает UFW, адаптирует WAN-интерфейс в NAT/forwarding, проверяет `before.rules`, включает UFW и проверяет NAT/forwarding. После этого откройте ещё одну независимую SSH-сессию. Если вход успешен, вернитесь в первоначальную сессию restore и введите `SSH-OK`.

Только после этого запускается `wg-quick@${WG_IF}`.

При любой критической ошибке скрипт останавливается. Он не выполняет автоматический rollback и не отключает SSH ради продолжения. Предварительная копия исходных настроек целевого VPS остаётся в `/root` для ручного восстановления. Не запускайте restore повторно поверх частично восстановленной системы без анализа состояния.

## 11. Проверить восстановленный VPS

После успешного завершения restore выполните:

```bash
./vps-check.sh
```

Проверяются пользователь, SSH, host keys, Dynamic Forwarding, WireGuard, peers, UFW, NAT, IPv4 forwarding и маршрут WAN.

- `PASS` — проверка пройдена.
- `WARN` — есть отклонение, которое нужно оценить.
- `FAIL` — проблема, которую нужно устранить до переключения клиентов.

Не переходите к переключению всех устройств при наличии необъяснённых `FAIL`.

## 12. Переключить клиентские устройства

### Мобильные WireGuard-клиенты

На каждом клиенте замените Endpoint старого сервера на новый публичный IPv4 с сохранением UDP-порта:

```text
OLD_SERVER_IP:WG_PORT
```

на:

```text
NEW_SERVER_IP:WG_PORT
```

Не меняйте приватные ключи клиентских устройств, публичный ключ WireGuard-сервера, VPN-адреса клиентов и AllowedIPs. Если схема сохранена, остальные параметры остаются прежними.

Проверьте свежий handshake, увеличение счётчиков трафика и внешний IPv4 при полном туннелировании.

### Windows-компьютеры

В SSH-командах и локальных скриптах туннелирования замените адрес VPS на новый. Приватные SSH-ключи и прежние SSH host keys не меняются. Проверьте запуск SOCKS5 через `127.0.0.1:1080` и внешний IP через прокси.

## 13. Когда можно выводить старый VPS из эксплуатации

Не отключайте и не удаляйте старый сервер до проверки:

- `vps-check.sh` не показывает необъяснённых FAIL;
- все мобильные WireGuard-устройства подключились к новому Endpoint;
- все Windows-компьютеры устанавливают SSH/SOCKS5-туннель;
- внешний IPv4 и доступ к необходимым ресурсам проверены;
- локальная зашифрованная резервная копия сохранена.

Только после этого вручную выводите старый VPS из эксплуатации. Скрипты не удаляют старый сервер автоматически.

## 14. Обновлять backup после добавления устройства

Когда новый peer или SSH-ключ добавлен в постоянную конфигурацию сервера, создайте свежий backup:

1. Убедитесь, что новый WireGuard peer записан в постоянный `${WG_IF}.conf` и применён к работающему интерфейсу.
2. Запустите `vps-backup.sh`.
3. Проверьте созданный архив через `vps-validate-backup.sh`.
4. Передайте зашифрованный архив на компьютер через SCP.
5. Сверьте SHA-256 локального файла с хешем, выведенным на VPS.

Каждая копия получает новое имя. Автоматической очистки старых архивов нет.

---

## Диагностические ограничения

Комплект намеренно не автоматизирует перенос произвольных приложений, дополнительных systemd-служб, cron jobs, нестандартных Netplan/cloud-init параметров, провайдерских скриптов и внешних firewall rules. Если такие компоненты используются, сначала расширьте и проверьте спецификацию резервирования отдельно.
