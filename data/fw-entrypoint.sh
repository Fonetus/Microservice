#!/bin/sh
# Применяет правила iptables из переменных окружения и запускает штатный entrypoint.
#
#   FW_DROP_OUT  - список адресов/подсетей через пробел, куда ЗАПРЕЩЕНЫ новые исходящие соединения
#   FW_ALLOW_IN  - список правил "протокол:порт:источник" через пробел
#                  (порт можно не указывать: "icmp::10.10.3.5"; источник "any" = откуда угодно)
#
# Правила действуют, пока контейнер жив. Если применить их не удалось, контейнер
# завершается с ошибкой и сервис не запускается без защиты.
set -eu

est() {
    # ответы на уже установленные соединения; conntrack, а если его нет - state
    iptables -A "$1" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null \
        || iptables -A "$1" -m state --state ESTABLISHED,RELATED -j ACCEPT
}

iptables -F INPUT
iptables -F OUTPUT

# Исходящие: разрешаем loopback и ответы, затем закрываем указанные адреса
iptables -A OUTPUT -o lo -j ACCEPT
est OUTPUT
for dst in ${FW_DROP_OUT:-}; do
    iptables -A OUTPUT -d "$dst" -j DROP
done

# Входящие: loopback, ответы, явные разрешения, остальное запрещено
iptables -A INPUT -i lo -j ACCEPT
est INPUT
# Правило собирается в функции: `set --` внутри неё не затрагивает аргументы скрипта,
# которые в конце передаются штатному entrypoint.
allow_in() {
    local_rule=$1
    proto=${local_rule%%:*}; rest=${local_rule#*:}
    port=${rest%%:*};        src=${rest#*:}
    set -- -A INPUT -p "$proto"
    if [ -n "$port" ]; then set -- "$@" --dport "$port"; fi
    if [ "$src" != "any" ]; then set -- "$@" -s "$src"; fi
    iptables "$@" -j ACCEPT
}
for rule in ${FW_ALLOW_IN:-}; do
    allow_in "$rule"
done
iptables -A INPUT -j DROP

echo "[fw] iptables applied:"
iptables -S

exec docker-entrypoint.sh "$@"
