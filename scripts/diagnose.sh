#!/usr/bin/env bash
# Диагностика "сайт не открывается" по слоям: DNS, TCP, TLS, HTTP, приложение.
# Использование: scripts/diagnose.sh https://notes.lab
# Для самоподписанного сертификата: CACERT=/etc/notes/tls/notes.crt scripts/diagnose.sh URL
# Приложение проверяется напрямую, в обход nginx: APP_URL=http://127.0.0.1:8080/healthz
# Ограничения: скрипт видит только то, что видно с машины, где он запущен (его запускают
# на самом сервере, иначе APP_URL указывает на чужую машину), берёт только первый адрес
# из getent и не умеет IPv6. Он проверяет доступность, а не смысл ответа.
# Нумерация: слой 4 скрипта (HTTP) это слои 4-5 теории (HTTP и nginx), слой 5 скрипта (APP) это слой 6 теории.
set -uo pipefail

url="${1:-}"
if [ -z "$url" ]; then
  echo "использование: $0 URL" >&2
  exit 2
fi
app_url="${APP_URL:-http://127.0.0.1:8080/healthz}"

# Разбираем URL на схему, хост и порт
scheme="${url%%://*}"
rest="${url#*://}"
hostport="${rest%%/*}"
host="${hostport%%:*}"
if [[ "$hostport" == *:* ]]; then
  port="${hostport##*:}"
else
  case "$scheme" in
    https) port=443 ;;
    *) port=80 ;;
  esac
fi

failed=""
http_warn=0
ok()   { echo "[ OK ] $1: $2"; }
warn() { echo "[WARN] $1: $2"; }
bad()  { echo "[FAIL] $1: $2"; [ -z "$failed" ] && failed="$1"; }

# Слой 1. DNS: getent проходит тем же путём, что и любая программа
addr=$(getent hosts "$host" | awk '{print $1; exit}')
if [ -z "$addr" ]; then
  bad DNS "имя $host не резолвится: проверь /etc/hosts и /etc/resolv.conf"
  echo "Вердикт: сломан слой DNS"
  exit 1
fi
ok DNS "$host -> $addr"

# Слой 2. TCP: ходим по адресу $addr, который нашёл getent (так проверка не зависит
# от повторного поиска имени). Адрес и порт передаём в bash -c отдельными аргументами
# ($1 и $2), а не вставляем в строку команды. timeout 124 значит "молчат" (DROP),
# 1 значит "не удалось подключиться" (отказ или нет маршрута), другой код разбирай руками.
timeout 3 bash -c '</dev/tcp/$1/$2' _ "$addr" "$port" 2>/dev/null
rc=$?
if [ "$rc" -eq 124 ]; then
  bad TCP "порт $port молчит (таймаут): смотри файрвол (ufw, iptables) и маршрут"
elif [ "$rc" -eq 1 ]; then
  bad TCP "не удалось подключиться к порту $port (отказ или недоступно): смотри ss -tlnp и маршрут"
elif [ "$rc" -ne 0 ]; then
  bad TCP "проверка порта $port завершилась кодом $rc: проверь вручную nc -zv $addr $port"
else
  ok TCP "порт $port открыт"
fi
if [ "$failed" = "TCP" ]; then
  echo "Вердикт: сломан слой TCP"
  exit 1
fi

# Слой 3. TLS: только для https. -verify_hostname проверяет ещё и имя в сертификате
cacert_args=()
if [ -n "${CACERT:-}" ]; then
  cacert_args=(--cacert "$CACERT")
fi
if [ "$scheme" = "https" ]; then
  openssl_args=(-connect "$host:$port" -servername "$host" -verify_hostname "$host")
  if [ -n "${CACERT:-}" ]; then
    openssl_args+=(-CAfile "$CACERT")
  fi
  verify=$(echo | timeout 5 openssl s_client "${openssl_args[@]}" 2>/dev/null \
    | awk -F': ' '/Verify return code/ {print $2}')
  if [ "${verify%% *}" = "0" ]; then
    ok TLS "сертификат принят"
  else
    bad TLS "проверка сертификата: ${verify:-нет ответа}"
    echo "Вердикт: сломан слой TLS"
    exit 1
  fi
fi

# Слой 4. HTTP: код ответа на сам URL [слой 4-5 по теории]
code=$(curl -sS "${cacert_args[@]}" -o /dev/null --max-time 5 -w '%{http_code}' "$url" 2>/dev/null)
if [ -z "$code" ] || [ "$code" = "000" ]; then
  bad HTTP "нет ответа на $url (таймаут или обрыв)"
elif [ "$code" -ge 500 ]; then
  bad HTTP "код $code: 502 значит, что nginx не достучался до приложения, 504 значит, что оно не успело ответить"
elif [ "$code" -ge 400 ]; then
  warn HTTP "код $code: сеть и nginx в порядке, смотри путь запроса и приложение"
  http_warn=1
elif [ "$code" -ge 200 ] && [ "$code" -lt 400 ]; then
  ok HTTP "код $code"
else
  bad HTTP "неожиданный код $code"
fi

# Слой 5. Приложение: /healthz напрямую, в обход nginx [слой 6 по теории]
if curl -fsS --max-time 3 "$app_url" >/dev/null 2>&1; then
  ok APP "$app_url отвечает"
  app_ok=1
else
  bad APP "$app_url не отвечает: смотри systemctl status notes и journalctl -u notes"
  app_ok=0
fi

if [ "$app_ok" -eq 0 ]; then
  echo "Вердикт: сломано приложение (слой APP)"
  exit 1
elif [ -n "$failed" ]; then
  echo "Вердикт: сломан слой $failed, а приложение живо: ищи в nginx (sudo nginx -t, error.log)"
  exit 1
fi
if [ "$http_warn" -eq 1 ]; then
  echo "Вердикт: сеть, TLS и nginx в порядке, но сайт ответил кодом 4xx: ищи в приложении или в адресе"
  exit 1
fi
echo "Вердикт: все слои в порядке"
