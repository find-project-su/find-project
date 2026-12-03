# Универсальная инструкция: настройка VPS для SSH/SOCKS5 и WireGuard

**Назначение:** создать собственную VPN-инфраструктуру на новом VPS с Ubuntu Server, подключить Windows-компьютеры через SSH/SOCKS5 и мобильные устройства через WireGuard.

**Основная платформа документа:** Ubuntu Server 24.04 LTS, публичный IPv4, UFW, WireGuard, OpenSSH.

**Пример провайдера:** JustHost. Все серверные команды и сетевая схема ниже применимы и к другим VPS-провайдерам, если они предоставляют публичный IPv4, root-доступ или sudo-пользователя и позволяют принимать нужные входящие соединения.

> Это runbook для нового сервера. Не выполняйте его целиком на уже работающем VPS: некоторые действия (генерация ключей, изменение firewall, переустановка ОС) могут нарушить существующие подключения. Для действующего сервера используйте только нужные разделы после проверки текущей конфигурации.

---

## 1. Что получится в результате

Один VPS выполняет две независимые функции:

```text
Windows PC / Laptop
  └── SSH over TCP ──> VPS ──> Internet
       └── Dynamic SOCKS5 на самом компьютере: 127.0.0.1:1080

Android / iPhone / другие WireGuard-клиенты
  └── WireGuard over UDP ──> VPS ──> Internet
```

- **OpenSSH + SOCKS5:** компьютер создаёт локальный SOCKS5-прокси через SSH-туннель. Браузер, настроенный на `127.0.0.1:1080`, выходит в интернет через VPS. Это не системный VPN для всего Windows.
- **WireGuard:** телефон подключается к интерфейсу `wg0`; сервер маршрутизирует его IPv4-трафик в интернет через публичный IPv4 VPS.
- **UFW:** фильтрует входящие соединения и пересылаемый трафик. По умолчанию входящие и маршрутизируемые соединения запрещены; разрешаются только SSH, UDP-порт WireGuard и маршрут из VPN-подсети наружу.
- **NAT (MASQUERADE):** подменяет адреса WireGuard-клиентов публичным IPv4 сервера при выходе в интернет.

### 1.1. Ограничения выбранной IPv4-only схемы

Эта инструкция рассчитана на VPS с публичным IPv4 и без обязательного публичного IPv6.

Клиентские WireGuard-профили могут направлять и IPv4, и IPv6 в туннель (`0.0.0.0/0, ::/0`). Но если у VPS нет глобального IPv6-адреса и IPv6-маршрута в интернет, IPv6-only ресурсы через такой сервер не откроются. Это осознанное ограничение, а не неисправность IPv4 VPN.

Не включайте IPv6 forwarding/NAT на сервере без реального глобального IPv6 и корректной маршрутизации от провайдера.

---

## 2. Параметры, которые нужно определить до настройки

Замените примеры ниже своими значениями. `203.0.113.10` — зарезервированный документационный адрес, он не является реальным адресом сервера.

| Параметр | Пример | Где узнать / как выбрать |
|---|---|---|
| `SERVER_IPV4` | `203.0.113.10` | Личный кабинет / письмо провайдера |
| `ADMIN_USER` | `vpnadmin` | Linux-пользователь с правами sudo |
| `SSH_PORT` | `22` | Фактический порт SSH; обычно 22 |
| `WAN_IF` | `eth0` | Определить командой `ip -4 route get 1.1.1.1` |
| `WG_IF` | `wg0` | Имя WireGuard-интерфейса |
| `WG_PORT` | `51820` | UDP-порт WireGuard |
| `VPN_NET` | `10.66.66.0/24` | Частная VPN-подсеть, не пересекающаяся с LAN клиентов |
| `WG_SERVER_IP` | `10.66.66.1/24` | Адрес WireGuard-интерфейса сервера |
| `WG_DNS` | `1.1.1.1` | DNS для клиентских профилей; можно выбрать другой доверенный DNS |

Пример адресного плана:

| Узел | VPN-адрес |
|---|---|
| VPS / `wg0` | `10.66.66.1/24` |
| Первый клиент | `10.66.66.2/32` |
| Второй клиент | `10.66.66.3/32` |
| Следующие клиенты | `10.66.66.4/32`, `10.66.66.5/32` и т. д. |

**Важно:** не выбирайте VPN-подсеть вслепую. Проверьте локальные сети компьютеров и телефонов. Если, например, домашняя сеть или корпоративная сеть уже использует `10.66.66.0/24`, выберите другую частную подсеть и замените её последовательно во всех правилах.

---

## 3. Создание VPS: пример JustHost

Этот раздел описывает только оформление сервера и доступ к консоли в JustHost. Для другого провайдера используйте аналогичные пункты его панели.

### 3.1. Заказ VPS в JustHost

1. Откройте [каталог VPS JustHost](https://justhost.ru/services/vps/ubuntu) или [общий каталог тарифов](https://justhost.ru/services/vps/tariffs-all).
2. Выберите конфигурацию ресурсов по предполагаемой нагрузке.
3. Выберите локацию сервера с учётом задержки, требований используемых сервисов и условий провайдера.
4. В качестве ОС выберите **Ubuntu Server 24.04 64bit**.
5. Убедитесь, что заказ включает публичный **IPv4**. Эта инструкция построена для IPv4-only схемы; IPv6-only VPS без дополнительной адаптации не подходит.
6. Завершите заказ. После создания VPS провайдер сообщает IP-адрес и начальные данные SSH-доступа.

На момент проверки публичная страница JustHost указывает Ubuntu Server 24.04 64bit среди доступных образов. Провайдер также предупреждает, что смена ОС через переустановку очищает диск. Поэтому проверьте выбранный образ до запуска сервера. [Страница Ubuntu VPS JustHost](https://justhost.ru/services/vps/ubuntu).

### 3.2. Доступ к консоли JustHost

В базе знаний JustHost описан такой сценарий:

1. В личном кабинете откройте **«Активные услуги»**.
2. Нажмите **«Управление»** под нужным VPS.
3. Откройте ссылку **«Доступ к консоли сервера»**.
4. В панели Proxmox при входе проверьте, что Realm установлен в **Proxmox VE authentication server**.
5. Выберите виртуальную машину и нажмите **«Консоль»**.

Адрес панели и учётные данные индивидуальны для заказа; используйте значения из письма провайдера, а не адреса из чужих инструкций. Консоль особенно важна как резервный способ доступа, если SSH перестанет работать. Подробности: [«Начинаем работу с VPS»](https://kb.justhost.ru/article/303) и [«Управление VPS в Proxmox»](https://kb.justhost.ru/article/1978).

### 3.3. Firewall на стороне провайдера

У некоторых провайдеров есть отдельный сетевой firewall / security group в панели. Если он предусмотрен для вашего VPS, разрешите входящие:

| Протокол | Порт | Назначение |
|---|---:|---|
| TCP | фактический `SSH_PORT`, обычно `22` | SSH-администрирование и SOCKS-туннель |
| UDP | фактический `WG_PORT`, обычно `51820` | WireGuard |

Для SSH по возможности ограничьте источник доверенными IP-адресами. UDP-порт WireGuard обычно должен принимать подключения с изменяющихся внешних адресов клиентов.

Не предполагайте, что в панели обязательно есть отдельный firewall: проверьте документацию именно вашего тарифа или уточните у поддержки. В открытых инструкциях JustHost описан доступ к VPS через Proxmox-консоль; наличие отдельного сетевого firewall зависит от конкретной услуги/настроек.

---

## 4. Первичный вход, обновление Ubuntu и проверка сети

Первоначально подключитесь через консоль провайдера или предоставленный SSH-доступ. В JustHost в письме с данными VPS может быть указан `root`; у другого провайдера может быть предоставлен готовый sudo-пользователь.

### 4.1. Обновить систему и установить необходимые пакеты

Выполните на Ubuntu:

```bash
sudo apt update
sudo apt upgrade -y
sudo apt install -y sudo openssh-server wireguard wireguard-tools ufw iptables
```

Если вы вошли непосредственно как `root`, слово `sudo` можно опускать во всех последующих командах этой инструкции. Если вы вошли обычным пользователем с sudo, оставляйте его.

Проверить:

```bash
sudo systemctl status ssh --no-pager
wg --version
sudo modprobe wireguard
```

### 4.2. Проверить публичный IPv4 и внешний интерфейс

```bash
ip -4 addr
ip -4 route get 1.1.1.1
ip -4 route
```

Пример:

```text
1.1.1.1 via 203.0.113.1 dev eth0 src 203.0.113.10
```

В этом примере внешний интерфейс — `eth0`. На другом VPS он может называться `ens3`, `enp1s0` или иначе. Значение `src` в выводе — IPv4, назначенный исходящему интерфейсу; при схеме провайдерского NAT он не обязательно совпадает с публичным адресом. Публичный `SERVER_IPV4` берите из панели провайдера и сверяйте с внешней проверкой.

Можно определить интерфейс автоматически:

```bash
WAN_IF=$(ip -4 route get 1.1.1.1 | awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}')
echo "WAN_IF=$WAN_IF"
```

Сохраните фактическое имя: оно понадобится в NAT и правилах UFW.

### 4.3. Проверить, что VPN-подсеть не конфликтует с маршрутами VPS

```bash
ip route
```

Выберите частную VPN-подсеть, которая не совпадает с подсетями, уже используемыми сервером и клиентами. В дальнейшем в примерах используется `10.66.66.0/24`.

---

## 5. Создать административного пользователя

Если провайдер уже создал обычного пользователя с `sudo`, используйте его и пропустите создание нового пользователя.

Если первичный вход выполнен как `root`, создайте отдельную административную учётную запись:

```bash
adduser vpnadmin
usermod -aG sudo vpnadmin
```

Замените `vpnadmin` на выбранное имя. Не используйте root как повседневную учётную запись для администрирования.

Дальше в примерах используется переменная:

```bash
ADMIN_USER="vpnadmin"
```

Если вы используете уже существующего пользователя, укажите его имя.

Проверить наличие sudo:

```bash
id "$ADMIN_USER"
sudo -l -U "$ADMIN_USER"
```

---

## 6. Создать SSH-ключ на каждом Windows-компьютере

Каждому компьютеру нужна **собственная уникальная пара SSH-ключей**. Приватные ключи нельзя копировать с одного ПК на другой. Публичные ключи всех разрешённых компьютеров можно зарегистрировать в `authorized_keys` одного Linux-пользователя.

На Windows удобно использовать Git Bash. Откройте Git Bash на первом компьютере:

```bash
mkdir -p ~/.ssh
ssh-keygen -t ed25519 -a 64 -f ~/.ssh/vps_<DEVICE>_ed25519 -C "<DEVICE>"
```

Замените `<DEVICE>` на понятное имя без пробелов, например `laptop` или `desktop`. Укажите passphrase, если хотите защитить ключ дополнительным паролем. Если нужен автоматический запуск фонового SSH-туннеля без интерактивного ввода, заранее продумайте работу с `ssh-agent`; пустая passphrase упрощает автоматизацию, но повышает требования к защите учётной записи Windows и шифрованию диска.

Публичный ключ:

```bash
cat ~/.ssh/vps_<DEVICE>_ed25519.pub
```

Передавайте на сервер только содержимое файла `.pub`. Приватный файл `vps_<DEVICE>_ed25519` остаётся на компьютере.

Повторите создание отдельной пары на каждом компьютере.

> На Windows права приватного ключа могут отображаться в Git Bash иначе, чем на Linux. Если OpenSSH выдаёт `UNPROTECTED PRIVATE KEY FILE` или отказывается использовать ключ, проверьте Windows ACL (`icacls`) и ограничьте доступ своей учётной записью. Не исправляйте проблему копированием приватного ключа с другого ПК.

---

## 7. Добавить SSH-публичный ключ на VPS и проверить вход

Добавляйте публичный ключ через первоначальную консоль провайдера или уже работающий административный доступ. Не закрывайте единственный рабочий способ входа, пока не проверена новая SSH-сессия.

На VPS подставьте имя пользователя и полную строку публичного ключа:

```bash
ADMIN_USER="vpnadmin"
PUBKEY='ssh-ed25519 AAAA...REPLACE_WITH_CLIENT_PUBLIC_KEY... device-name'
ADMIN_HOME=$(getent passwd "$ADMIN_USER" | cut -d: -f6)
ADMIN_GROUP=$(id -gn "$ADMIN_USER")
AUTH_KEYS="$ADMIN_HOME/.ssh/authorized_keys"

sudo install -d -m 700 -o "$ADMIN_USER" -g "$ADMIN_GROUP" "$ADMIN_HOME/.ssh"
sudo touch "$AUTH_KEYS"
sudo chown "$ADMIN_USER:$ADMIN_GROUP" "$AUTH_KEYS"
sudo chmod 600 "$AUTH_KEYS"

if ! sudo grep -qxF "$PUBKEY" "$AUTH_KEYS"; then
    printf '%s\n' "$PUBKEY" | sudo tee -a "$AUTH_KEYS" >/dev/null
fi

sudo chown "$ADMIN_USER:$ADMIN_GROUP" "$AUTH_KEYS"
sudo chmod 600 "$AUTH_KEYS"
```

Проверьте, что ключ добавился:

```bash
sudo tail -n 5 "$AUTH_KEYS"
```

На компьютере откройте **новую вторую** Git Bash/PowerShell-сессию и проверьте вход по новому ключу:

```bash
ssh -i ~/.ssh/vps_<DEVICE>_ed25519 -o IdentitiesOnly=yes <ADMIN_USER>@<SERVER_IPV4>
```

Замените значения заполнителями, соответствующими вашему серверу. После входа выполните:

```bash
whoami
sudo -v
```

Оставьте эту вторую сессию открытой на время настройки UFW. Это страховка от потери SSH-доступа.

---

## 8. Настроить SSH для SOCKS5 и усилить доступ

### 8.1. Проверить разрешение TCP forwarding

Динамический SOCKS5 (`ssh -D`) требует разрешённого TCP forwarding.

```bash
sudo sshd -T | grep -i '^allowtcpforwarding'
```

Для этой задачи достаточно `allowtcpforwarding local`: он разрешает local/dynamic forwarding, но не remote forwarding.

Если эффективная настройка отличается, создайте drop-in файл:

```bash
sudo nano /etc/ssh/sshd_config.d/90-vpn-forwarding.conf
```

Добавьте:

```text
AllowTcpForwarding local
```

Проверьте конфигурацию и перечитайте SSH:

```bash
sudo sshd -t
sudo systemctl reload ssh
sudo sshd -T | grep -i '^allowtcpforwarding'
```

Ожидается `allowtcpforwarding local`.

### 8.2. Отключать парольный SSH-вход только после теста ключей

Дополнительное усиление: после того как вход по ключу проверен в отдельной SSH-сессии, можно запретить SSH-вход по паролю и прямой root login.

Создайте:

```bash
sudo nano /etc/ssh/sshd_config.d/90-vpn-hardening.conf
```

Содержимое:

```text
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
```

Проверьте и перечитайте настройки:

```bash
sudo sshd -t
sudo systemctl reload ssh
sudo sshd -T | grep -E '^(pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|permitrootlogin) '
```

Затем откройте **ещё одну** новую SSH-сессию по ключу. Если вход не работает — не закрывайте старые сессии и вернитесь через консоль провайдера, исправьте конфигурацию. Не отключайте парольную авторизацию до подтверждённого входа ключом и наличия резервной консоли.

---

## 9. Подготовить UFW, IPv4 forwarding и NAT

В этой схеме используются:

- IPv4 forwarding;
- маскарадинг только VPN-подсети;
- маршрут от `wg0` через внешний интерфейс;
- строгая политика `DROP` для пересылаемых по умолчанию пакетов.

### 9.1. Установить базовые политики UFW

```bash
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw default deny routed
```

Откройте:

```bash
sudo nano /etc/default/ufw
```

Убедитесь, что значения соответствуют:

```text
IPV6=yes
DEFAULT_INPUT_POLICY="DROP"
DEFAULT_OUTPUT_POLICY="ACCEPT"
DEFAULT_FORWARD_POLICY="DROP"
```

Не заменяйте весь файл: измените только перечисленные параметры, сохранив остальные настройки Ubuntu.

`IPV6=yes` позволяет UFW учитывать IPv6-правила. Это не означает, что VPS получил публичный IPv6.

### 9.2. Включить IPv4 forwarding постоянно

В этой схеме UFW использует `/etc/ufw/sysctl.conf` при загрузке правил.

```bash
sudo nano /etc/ufw/sysctl.conf
```

Найдите строку:

```text
#net/ipv4/ip_forward=1
```

Уберите `#`:

```text
net/ipv4/ip_forward=1
```

Если строки нет, добавьте её. Сохраните файл и включите параметр немедленно:

```bash
sudo sysctl -w net.ipv4.ip_forward=1
sysctl net.ipv4.ip_forward
```

Ожидается:

```text
net.ipv4.ip_forward = 1
```

### 9.3. Создать резервную копию и добавить NAT

```bash
sudo cp -a /etc/ufw/before.rules "/etc/ufw/before.rules.bak-$(date +%Y%m%d-%H%M%S)"
sudo nano /etc/ufw/before.rules
```

В стандартном файле Ubuntu найдите первую строку `*filter`. Непосредственно **перед ней** добавьте отдельную секцию:

```text
# WireGuard IPv4 NAT
*nat
:POSTROUTING ACCEPT [0:0]
-A POSTROUTING -s 10.66.66.0/24 -o eth0 -j MASQUERADE
COMMIT

```

Замените:

- `10.66.66.0/24` на свою VPN-подсеть, если она отличается;
- `eth0` на фактический WAN-интерфейс, определённый в разделе 4.2.

Не удаляйте и не перемещайте штатные цепочки таблицы `*filter` и её `COMMIT`.

Проверить синтаксис всего файла:

```bash
sudo bash -c 'iptables-restore --test < /etc/ufw/before.rules'
```

При успехе команда завершается без ошибок и обычно ничего не выводит. Если появилась ошибка, не включайте UFW: вернитесь к резервной копии, найдите ошибку и проверьте файл повторно.

### 9.4. Добавить правила UFW

Подставьте фактические значения. В примере SSH работает на TCP 22, WireGuard — на UDP 51820, WAN-интерфейс — `eth0`:

```bash
SSH_PORT="22"
WG_PORT="51820"
WAN_IF="eth0"
VPN_NET="10.66.66.0/24"

sudo ufw allow "${SSH_PORT}/tcp"
sudo ufw allow "${WG_PORT}/udp"
sudo ufw route allow in on wg0 out on "$WAN_IF" from "$VPN_NET" to any
```

Проверить добавленные правила до включения UFW:

```bash
sudo ufw show added
```

Ожидаются разрешения для SSH и WireGuard, а также forwarding из выбранной VPN-подсети через внешний интерфейс.

### 9.5. Безопасно включить UFW

**Перед включением обязательно: **

1. Убедитесь, что SSH-ключевой вход работает.
2. Откройте вторую независимую SSH-сессию.
3. Не закрывайте первую сессию.
4. Убедитесь, что можете открыть консоль VPS в панели провайдера.
5. Проверьте, что внешний firewall провайдера (если он существует) разрешает SSH и UDP WireGuard.

Затем:

```bash
sudo ufw enable
```

Подтвердите `y`, если появится предупреждение. Проверьте:

```bash
sudo ufw status verbose
sudo ufw status numbered
```

Ожидается `Status: active`, SSH и UDP WireGuard с `ALLOW IN`, а маршрут VPN-подсети с `ALLOW FWD`.

Проверьте фактические правила:

```bash
sudo iptables -t nat -S POSTROUTING
sudo iptables -S ufw-user-forward
sysctl net.ipv4.ip_forward
```

В NAT должен присутствовать `MASQUERADE` для выбранной VPN-подсети через WAN-интерфейс. В forwarding-цепочке должно быть разрешение от `wg0` к WAN для той же подсети.

---

## 10. Создать серверные ключи WireGuard

### 10.1. Создать закрытый каталог

```bash
sudo install -d -m 700 -o root -g root /etc/wireguard
```

### 10.2. Сгенерировать ключевую пару сервера

Выполняйте только при первичной настройке, если серверные ключи ещё не созданы.

```bash
sudo bash -c 'umask 077; wg genkey | tee /etc/wireguard/server_private.key | wg pubkey > /etc/wireguard/server_public.key'
sudo chown root:root /etc/wireguard/server_private.key /etc/wireguard/server_public.key
sudo chmod 600 /etc/wireguard/server_private.key /etc/wireguard/server_public.key
```

Проверить права:

```bash
sudo stat -c '%a %U:%G %n' /etc/wireguard /etc/wireguard/server_private.key /etc/wireguard/server_public.key
```

Ожидается:

```text
700 root:root /etc/wireguard
600 root:root /etc/wireguard/server_private.key
600 root:root /etc/wireguard/server_public.key
```

Получить **только публичный** ключ:

```bash
sudo cat /etc/wireguard/server_public.key
```

Приватный ключ не выводите, не отправляйте и не копируйте на клиентские устройства.

> Если вы восстанавливаете VPS из backup, не генерируйте новую пару автоматически. Если сохранена старая приватная пара сервера, восстановите её — тогда существующие клиентские профили смогут продолжить доверять тому же публичному ключу.

---

## 11. Создать и запустить интерфейс WireGuard

### 11.1. Создать `/etc/wireguard/wg0.conf`

Следующий блок использует адреса из примера. Если ваша VPN-подсеть и адрес сервера другие, замените значения.

```bash
SERVER_PRIVATE_KEY="$(sudo cat /etc/wireguard/server_private.key)"

sudo tee /etc/wireguard/wg0.conf >/dev/null <<EOF
[Interface]
Address = 10.66.66.1/24
ListenPort = 51820
PrivateKey = ${SERVER_PRIVATE_KEY}
EOF

unset SERVER_PRIVATE_KEY
sudo chown root:root /etc/wireguard/wg0.conf
sudo chmod 600 /etc/wireguard/wg0.conf
```

Файл содержит приватный ключ сервера. Доступ к нему должен оставаться только у root.

### 11.2. Проверить конфигурацию до запуска

```bash
sudo stat -c '%a %U:%G %n' /etc/wireguard/wg0.conf
sudo wg-quick strip wg0 >/dev/null && echo "WireGuard config: OK"
```

Ожидается `600 root:root` и `WireGuard config: OK`.

### 11.3. Включить интерфейс и автозапуск

```bash
sudo systemctl enable --now wg-quick@wg0
```

Проверить:

```bash
sudo wg show
ip -brief addr show wg0
sudo systemctl status wg-quick@wg0 --no-pager
```

Ожидается `wg0` с адресом `10.66.66.1/24` и прослушивание UDP-порта 51820. Состояние `active (exited)` у `wg-quick@wg0` — нормальное: systemd выполнил одноразовую команду настройки интерфейса.

---

## 12. Добавить мобильное устройство WireGuard

Каждый телефон или планшет имеет отдельную ключевую пару и отдельный VPN-IP. Приватный ключ создаётся на самом устройстве и не передаётся администратору.

### 12.1. Создать профиль и ключи на устройстве

- **Android:** установить официальное приложение WireGuard, создать туннель с нуля, задать понятное имя, сгенерировать ключевую пару.
- **iPhone:** установить официальное WireGuard из App Store, создать туннель с нуля, задать имя, сгенерировать ключевую пару.

Передайте администратору только `Public key`. Не отправляйте `Private key` и полный QR-код клиентской конфигурации.

### 12.2. Выбрать свободный IP и зарегистрировать клиента на VPS

Посмотреть текущие назначения:

```bash
sudo wg show wg0 allowed-ips
sudo grep -E '^(# |PublicKey|AllowedIPs)' /etc/wireguard/wg0.conf
```

Выберите свободный адрес из VPN-подсети. Для примера ниже используется `10.66.66.2/32`, имя `Phone-01`, ключ замените публичным ключом нового клиента:

```bash
DEVICE_NAME="Phone-01"
CLIENT_PUBLIC_KEY="REPLACE_WITH_DEVICE_PUBLIC_KEY"
CLIENT_IP="10.66.66.2/32"
```

Сначала сохраните конфигурацию и добавьте peer:

```bash
BACKUP="/etc/wireguard/wg0.conf.bak-$(date +%Y%m%d-%H%M%S)"
sudo cp -a /etc/wireguard/wg0.conf "$BACKUP"

sudo tee -a /etc/wireguard/wg0.conf >/dev/null <<EOF

[Peer]
# ${DEVICE_NAME}
PublicKey = ${CLIENT_PUBLIC_KEY}
AllowedIPs = ${CLIENT_IP}
EOF

sudo chown root:root /etc/wireguard/wg0.conf
sudo chmod 600 /etc/wireguard/wg0.conf
```

Проверьте синтаксис:

```bash
sudo wg-quick strip wg0 >/dev/null && echo "WireGuard config: OK"
```

Если проверка не прошла, не применяйте peer. Восстановите резервную копию:

```bash
sudo cp -a "$BACKUP" /etc/wireguard/wg0.conf
sudo chmod 600 /etc/wireguard/wg0.conf
```

Если синтаксис корректен, примените клиента к работающему интерфейсу без перезапуска существующих подключений:

```bash
sudo wg set wg0 peer "$CLIENT_PUBLIC_KEY" allowed-ips "$CLIENT_IP"
```

Если команда завершилась ошибкой, удалите peer из активного интерфейса (если он успел добавиться) и восстановите backup:

```bash
sudo wg set wg0 peer "$CLIENT_PUBLIC_KEY" remove 2>/dev/null || true
sudo cp -a "$BACKUP" /etc/wireguard/wg0.conf
sudo chmod 600 /etc/wireguard/wg0.conf
```

Проверить:

```bash
sudo wg show
sudo wg-quick strip wg0 >/dev/null && echo "Config OK"
sudo stat -c '%a %U:%G %n' /etc/wireguard/wg0.conf
```

**Не перезапускайте `wg-quick@wg0` для обычного добавления нового клиента.** `wg set` добавляет peer в текущий интерфейс без кратковременного отключения других устройств. Запись в `wg0.conf` обеспечивает сохранение после перезагрузки.

### 12.3. Заполнить клиентский профиль

**Interface:**

| Поле | Значение |
|---|---|
| Name | Имя устройства |
| Private key | Ключ, созданный на устройстве; не менять |
| Addresses | Выделенный клиенту адрес, например `10.66.66.2/32` |
| DNS servers | Например `1.1.1.1` |
| Listen port | Пусто |
| MTU | Сначала оставить пустым |

**Peer:**

| Поле | Значение |
|---|---|
| Public key | Публичный ключ сервера из `/etc/wireguard/server_public.key` |
| Pre-shared key | Пусто, если отдельно не настраивали |
| Endpoint | `SERVER_IPV4:51820` |
| Allowed IPs | `0.0.0.0/0, ::/0` |
| Persistent keepalive | `25` секунд |

Публичный ключ сервера получить так:

```bash
sudo cat /etc/wireguard/server_public.key
```

### 12.4. Различия Android и iPhone

- **Android:** официальное приложение WireGuard поддерживает выбор приложений для туннеля (режим `Include only` — только отмеченные приложения; `Exclude` — все, кроме отмеченных). Для полного туннелирования выберите все приложения / не ограничивайте список.
- **iPhone/iOS:** стандартный WireGuard-профиль обычно маршрутизирует весь трафик устройства. Настоящий Per-App VPN на iOS требует MDM и управляемой конфигурации; он не входит в базовую схему.

### 12.5. IPv6 для клиентов при IPv4-only сервере

`Allowed IPs = 0.0.0.0/0, ::/0` направляет IPv4 и IPv6 трафик клиента в туннель. Поскольку эта инструкция не настраивает глобальный IPv6 на VPS, IPv6-only ресурсы могут быть недоступны. Не удаляйте `::/0`, если ваша цель — не выпускать IPv6 выбранных приложений напрямую в обход туннеля. Если вы хотите использовать реальную IPv6-связность, сначала получите у провайдера глобальный IPv6 и отдельный корректный план IPv6 firewall/forwarding.

---

## 13. Проверить WireGuard и выход клиента в интернет

### 13.1. Проверка handshake

После включения профиля на телефоне:

```bash
sudo wg show
```

У подключённого клиента должны появиться:

- `endpoint` — внешний IP и порт клиента;
- `latest handshake` — время последнего успешного handshake;
- `transfer` — счётчики принятого и отправленного трафика.

До первого подключения отсутствие handshake нормально.

### 13.2. Проверить адрес интерфейса и службу

```bash
ip -brief addr show wg0
sudo systemctl status wg-quick@wg0 --no-pager
```

### 13.3. Проверить UFW, forwarding и NAT

```bash
sudo ufw status verbose
sudo ufw status numbered
sysctl net.ipv4.ip_forward
sudo iptables -t nat -S POSTROUTING
sudo iptables -S ufw-user-forward
```

### 13.4. Проверить внешний IP телефона

На устройстве с активным VPN откройте:

`https://api.ipify.org`

При полном IPv4-туннелировании должен отображаться публичный IPv4 VPS.

### 13.5. Проверить SSH/SOCKS5 с компьютера

На Windows-компьютере запустите динамический SSH-туннель, подставив свой ключ и администратора:

```bash
ssh -N -D 127.0.0.1:1080 \
  -i ~/.ssh/vps_<DEVICE>_ed25519 \
  -o IdentitiesOnly=yes \
  -o ExitOnForwardFailure=yes \
  -o ServerAliveInterval=30 \
  -o ServerAliveCountMax=3 \
  <ADMIN_USER>@<SERVER_IPV4>
```

В другом окне Git Bash:

```bash
curl --max-time 10 --proxy socks5h://127.0.0.1:1080 https://api.ipify.org
```

Ожидается публичный IPv4 VPS.

В настройках Firefox можно указать SOCKS5 `127.0.0.1`, порт `1080`, версию SOCKS v5 и включить DNS through SOCKS5. Для Edge можно использовать ярлык с параметром:

```text
--proxy-server="socks5://127.0.0.1:1080" --disable-quic
```

Не меняйте системный прокси Windows, если требуется направлять через VPS только выбранные браузеры.

---

## 14. Добавить компьютер или отозвать доступ

### 14.1. Добавить ещё один Windows-компьютер

1. На новом ПК создать отдельную SSH-пару Ed25519.
2. Добавить только публичный ключ `.pub` в `~/.ssh/authorized_keys` пользователя `ADMIN_USER`.
3. Проверить новый вход по ключу во второй SSH-сессии.
4. Запустить `ssh -N -D 127.0.0.1:1080 ...` и проверить внешний IP через curl.
5. Настроить Firefox/Edge на локальный SOCKS5.

Не копируйте приватный SSH-ключ с уже настроенного компьютера.

### 14.2. Удалить потерянное или больше не используемое WireGuard-устройство

Сначала сохраните конфигурацию:

```bash
BACKUP="/etc/wireguard/wg0.conf.bak-revoke-$(date +%Y%m%d-%H%M%S)"
sudo cp -a /etc/wireguard/wg0.conf "$BACKUP"
```

Найдите публичный ключ устройства в `sudo wg show` и удалите peer из работающего интерфейса:

```bash
sudo wg set wg0 peer CLIENT_PUBLIC_KEY remove
```

Затем откройте постоянный конфигурационный файл:

```bash
sudo nano /etc/wireguard/wg0.conf
```

Удалите соответствующий блок `[Peer]` полностью (от заголовка `[Peer]` до строки `AllowedIPs` данного устройства), не затрагивая другие peer. После сохранения:

```bash
sudo wg-quick strip wg0 >/dev/null && echo "Config OK"
sudo chmod 600 /etc/wireguard/wg0.conf
sudo wg show
```

Если проверка конфигурации не проходит, восстановите backup и разберите ошибку. После отзыва peer его старый клиентский профиль больше не должен подключаться.

### 14.3. Отозвать SSH-доступ компьютера

Удалите только соответствующую публичную строку из `~/.ssh/authorized_keys` пользователя сервера. Не удаляйте весь файл: в нём могут быть ключи других компьютеров. После изменения проверьте вход оставшихся компьютеров.

---

## 15. Комплексная диагностика VPS

Выполните блок на сервере:

```bash
printf '\n=== OS ===\n'
. /etc/os-release && echo "$PRETTY_NAME"

printf '\n=== NETWORK ===\n'
ip -4 route get 1.1.1.1
ip -4 addr

printf '\n=== SSH ===\n'
sudo systemctl status ssh --no-pager
sudo sshd -t
sudo sshd -T | grep -E '^(allowtcpforwarding|pubkeyauthentication|passwordauthentication|permitrootlogin) '

printf '\n=== WIREGUARD CONFIG ===\n'
sudo wg-quick strip wg0 >/dev/null && echo 'Config OK'
sudo stat -c '%a %U:%G %n' /etc/wireguard /etc/wireguard/wg0.conf

printf '\n=== WIREGUARD RUNTIME ===\n'
sudo wg show
ip -brief addr show wg0
sudo systemctl status wg-quick@wg0 --no-pager

printf '\n=== FIREWALL ===\n'
sudo ufw status verbose
sudo ufw status numbered

printf '\n=== FORWARDING / NAT ===\n'
sysctl net.ipv4.ip_forward
sudo iptables -t nat -S POSTROUTING
sudo iptables -S ufw-user-forward

printf '\n=== UDP LISTENER ===\n'
sudo ss -lunp | grep -E ':51820\b' || true
```

Если используются нестандартные имена интерфейсов или порты, замените `wg0` и `51820` на свои значения.

---

## 16. Частые проблемы и порядок диагностики

### 16.1. Нет SSH-доступа

1. Откройте консоль VPS через панель провайдера.
2. Проверьте `sudo systemctl status ssh --no-pager`.
3. Проверьте конфигурацию `sudo sshd -t`.
4. Проверьте, что фактический SSH-порт разрешён в UFW и внешнем firewall провайдера.
5. Проверьте домашний каталог пользователя, права `.ssh` и `authorized_keys`.
6. Убедитесь, что клиент использует правильный приватный ключ и `IdentitiesOnly=yes`.

### 16.2. Нет WireGuard handshake

Проверьте:

1. Активирован ли профиль на телефоне.
2. Правильный ли Endpoint (`SERVER_IPV4:WG_PORT`).
3. Совпадает ли публичный ключ клиента с peer в `wg0.conf`.
4. Разрешён ли UDP-порт в UFW и у провайдера.
5. Совпадает ли порт в `ListenPort`, UFW и панели.
6. Нет ли блокировки UDP в сети, из которой подключается телефон.

### 16.3. Handshake есть, но интернета нет

Проверьте:

```bash
sysctl net.ipv4.ip_forward
sudo iptables -t nat -S POSTROUTING
sudo iptables -S ufw-user-forward
sudo ufw status verbose
ip -4 route get 1.1.1.1
```

Частые причины:

- IPv4 forwarding выключен;
- NAT указывает не на тот внешний интерфейс;
- отсутствует UFW route rule;
- VPN-подсеть отличается в `wg0.conf`, NAT и UFW;
- внешний firewall провайдера не пропускает UDP;
- DNS указан неверно.

Если IP-адреса открываются, а доменные имена нет, отдельно проверьте DNS в клиентском профиле.

### 16.4. Не поднимается `wg0`

```bash
sudo wg-quick strip wg0 >/dev/null
sudo systemctl status wg-quick@wg0 --no-pager -l
sudo journalctl -u wg-quick@wg0 -b --no-pager -n 100
sudo stat -c '%a %U:%G %n' /etc/wireguard /etc/wireguard/wg0.conf
```

Проверьте синтаксис, формат ключей, права, уникальность адресов и то, что UDP-порт/интерфейс не занят другим сервисом.

### 16.5. UFW заблокировал SSH

Используйте консоль провайдера. Проверьте:

```bash
sudo ufw status numbered
sudo systemctl status ssh --no-pager
sudo ss -ltnp | grep ssh
```

Разрешите фактический SSH-порт, проверьте внешний firewall. Не отключайте UFW вслепую и не закрывайте последнюю рабочую сессию до восстановления доступа.

---

## 17. Резервное копирование и восстановление

### 17.1. Что резервировать

| Путь | Что содержит |
|---|---|
| `/etc/wireguard/server_private.key` | Приватный ключ WireGuard-сервера |
| `/etc/wireguard/server_public.key` | Публичный ключ WireGuard-сервера |
| `/etc/wireguard/wg0.conf` | Конфигурацию интерфейса, приватный ключ сервера и публичные ключи клиентов |
| `/etc/ufw/before.rules` | NAT и базовые правила UFW |
| `/etc/default/ufw` | Политики UFW и IPv6 |
| `/etc/ufw/sysctl.conf` | IPv4 forwarding, загружаемый UFW |
| `/etc/ssh/sshd_config.d/` | Дополнительные настройки SSH |
| `/home/ADMIN_USER/.ssh/authorized_keys` | Публичные SSH-ключи компьютеров |

`wg0.conf` содержит приватный ключ сервера. Архив с этой конфигурацией — секретный материал. Храните его только в зашифрованном виде и не отправляйте через обычные чаты/почту.

### 17.2. Создать архив на сервере

Подставьте реальное имя пользователя:

```bash
ADMIN_USER="vpnadmin"
BACKUP="/root/vpn-backup-$(date +%Y%m%d-%H%M%S).tar.gz"

sudo tar -czf "$BACKUP" \
  /etc/wireguard \
  /etc/ufw/before.rules \
  /etc/default/ufw \
  /etc/ufw/sysctl.conf \
  /etc/ssh/sshd_config.d \
  "/home/$ADMIN_USER/.ssh/authorized_keys"

sudo chmod 600 "$BACKUP"
sudo ls -lh "$BACKUP"
```

Скопируйте архив на отдельное устройство/хранилище и зашифруйте его. Не храните единственную резервную копию на том же VPS.

### 17.3. Восстановление после потери VPS

1. Закажите новый VPS и установите совместимую Ubuntu LTS с публичным IPv4.
2. Подключитесь через консоль провайдера.
3. Создайте sudo-пользователя и восстановите SSH-доступ.
4. Установите пакеты и определите новый WAN-интерфейс.
5. Восстановите защищённые конфигурации из резервной копии либо повторите настройку firewall и WireGuard по этой инструкции.
6. Если восстановлен прежний `server_private.key` и прежний `wg0.conf`, публичный ключ сервера останется прежним; клиентские WireGuard-профили не потребуется обновлять только из-за замены VPS.
7. Если приватный ключ сервера утрачен и создан новый, обновите **Server Public Key** в профилях всех WireGuard-клиентов.
8. Если сменился публичный IPv4, обновите `Endpoint` во всех мобильных профилях и адрес VPS в SSH-командах/скриптах всех компьютеров.
9. Повторно проверьте UFW, NAT, forwarding, handshake и внешний IP на каждом клиенте.

### 17.4. Особенность JustHost

В актуальной публичной информации JustHost указано, что для VPS автоматические резервные копии на стороне провайдера не хранятся. Поэтому собственные регулярные копии и хранение вне VPS особенно важны. При переустановке ОС данные на диске удаляются. См. [описание VPS Ubuntu и backup JustHost](https://justhost.ru/services/vps/ubuntu).

---

## 18. Финальный чек-лист готовности

- [ ] Заказан VPS с публичным IPv4 и совместимой Ubuntu LTS.
- [ ] Есть доступ к консоли провайдера как резервный способ управления.
- [ ] Система обновлена, установлены OpenSSH, WireGuard, UFW и iptables.
- [ ] Определён реальный WAN-интерфейс.
- [ ] Выбранная VPN-подсеть не пересекается с другими сетями.
- [ ] Создан обычный sudo-пользователь; root не используется для повседневной работы.
- [ ] На каждом Windows-компьютере создан свой SSH-ключ; приватные ключи не копируются между ПК.
- [ ] Публичные SSH-ключи зарегистрированы в `authorized_keys`; вход проверен в отдельной SSH-сессии.
- [ ] SSH TCP forwarding разрешён для dynamic SOCKS5; прочие возможности forwarding по возможности ограничены.
- [ ] SSH парольная авторизация отключена только после подтверждённого входа ключом (если выбрана такая политика).
- [ ] Во внешнем firewall провайдера разрешены нужные TCP/UDP-порты, если такой firewall есть.
- [ ] Политики UFW заданы: deny incoming, allow outgoing, deny routed.
- [ ] IPv4 forwarding включён постоянно и в текущей системе.
- [ ] NAT добавлен в `before.rules` перед `*filter`, `iptables-restore --test` прошёл.
- [ ] UFW разрешает SSH, UDP WireGuard и конкретный маршрут VPN-подсети наружу.
- [ ] Перед включением UFW была открыта вторая SSH-сессия; после включения SSH доступ проверен.
- [ ] Ключи WireGuard созданы и защищены правами root.
- [ ] `wg0.conf` имеет права `600 root:root`; `wg-quick strip wg0` проходит без ошибок.
- [ ] `wg-quick@wg0` запущен и включён в автозапуск.
- [ ] Каждое клиентское устройство имеет уникальные ключи и уникальный VPN-IP.
- [ ] Для каждого нового peer запись добавлена в постоянный конфиг и активный интерфейс.
- [ ] Handshake и счётчики трафика проверены.
- [ ] Внешний IPv4 проверен на каждом мобильном устройстве и компьютере.
- [ ] Резервная копия конфигураций сохранена вне VPS и защищена шифрованием.

---

## 19. Справочник основных команд

### SSH

```bash
sudo sshd -t
sudo sshd -T | grep -E '^(allowtcpforwarding|pubkeyauthentication|passwordauthentication|permitrootlogin) '
sudo systemctl status ssh --no-pager
sudo systemctl reload ssh
sudo journalctl -u ssh -b --no-pager -n 100
```

### WireGuard

```bash
sudo wg show
sudo wg show wg0 allowed-ips
sudo wg-quick strip wg0 >/dev/null && echo "Config OK"
sudo systemctl status wg-quick@wg0 --no-pager
sudo systemctl restart wg-quick@wg0
sudo systemctl enable wg-quick@wg0
sudo systemctl disable --now wg-quick@wg0
sudo journalctl -u wg-quick@wg0 -b --no-pager -n 100
```

`restart` кратковременно прерывает все активные WireGuard-подключения. Для добавления обычного клиента используйте `wg set`, не перезапуская интерфейс.

### UFW / NAT / маршрутизация

```bash
sudo ufw status verbose
sudo ufw status numbered
sudo ufw show added
sudo iptables -t nat -S POSTROUTING
sudo iptables -S ufw-user-forward
sysctl net.ipv4.ip_forward
ip -4 route get 1.1.1.1
```

---

## 20. Официальные материалы

### JustHost — пример провайдера

- [VPS на Ubuntu: выбор тарифа, ОС и локации](https://justhost.ru/services/vps/ubuntu)
- [База знаний JustHost: начало работы с VPS](https://kb.justhost.ru/article/303)
- [База знаний JustHost: управление VPS в Proxmox](https://kb.justhost.ru/article/1978)

### Ubuntu и WireGuard

- [Ubuntu Server — Firewall / UFW](https://ubuntu.com/server/docs/firewalls/)
- [Ubuntu Server — OpenSSH Server](https://ubuntu.com/server/docs/openssh-server/)
- [WireGuard — Quick Start](https://www.wireguard.com/quickstart/)
- [WireGuard — wg-quick manual](https://manpages.ubuntu.com/manpages/noble/en/man8/wg-quick.8.html)

---

**Документ:** универсальный VPS setup runbook для SSH/SOCKS5 + WireGuard  
**Базовая платформа:** Ubuntu Server 24.04 LTS, IPv4-only  
**Пример хостинга:** JustHost  
**Принцип:** сначала обеспечить резервный административный доступ, затем настраивать firewall и VPN; каждое изменение проверять до перехода к следующему этапу.
