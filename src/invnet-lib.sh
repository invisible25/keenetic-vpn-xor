#!/bin/sh
# Общие вспомогательные функции для CGI-скриптов invnet.

urldecode() {
  # printf '%s' вместо echo: значение, начинающееся с -n/-e, busybox-echo съел бы как опцию.
  printf '%b' "$(printf '%s' "$1" | sed 's/+/ /g; s/%\([0-9A-Fa-f][0-9A-Fa-f]\)/\\x\1/g')"
}

# Режим маскировки профиля: scramble_of <файл .ovpn> → «v2.1» | «xor» | «mixed» | пусто (обычный OpenVPN).
# scramble бывает общим и своим в каждом <connection> (своё важнее, общее действует на блоки ниже себя).
# mixed — у серверов профиля он разный, и какой сработает, заранее не известно. Ключ наружу не отдаём.
scramble_of() {
  awk '
    { sub(/\r$/, "") }
    $1 == "<connection>"  { c = 1; m = g; next }
    $1 == "</connection>" { if (!seen[m]++) k++; last = m; c = 0; next }
    /^[ \t]*<\//          { skip = 0; next }
    /^[ \t]*</            { skip = 1; next }
    skip                  { next }
    $1 == "scramble"      { v = $2; gsub(/["\047]/, "", v); v = (v == "v2.1") ? "v2.1" : "xor"; if (c) m = v; else g = v }
    END { if (k > 1) print "mixed"; else if (k) print last; else print g }' "$1" 2>/dev/null
}

# CSRF-заслон для эндпоинтов, меняющих состояние. Панель без аутентификации (известный пункт
# бэклога), поэтому единственная защита от чужой страницы в LAN, дёргающей наши CGI, —
# доказательство того, что запрос пришёл из самой панели.
#
# Требуем ХОТЯ БЫ ОДИН положительный признак. Прежняя версия работала наоборот — «заголовка
# нет, значит свои», — и это обходилось тривиально: Origin браузер для GET-подресурсов не шлёт
# вообще, а Referer чужая страница убирает одной строкой:
#     <meta name="referrer" content="no-referrer">
# В итоге обычный <img src="http://192.168.7.1:8888/cgi-bin/stop"> с любого сайта в сети гасил
# все туннели, а <img ...connect?name=X&on=0> выключал профиль. Ответ атакующий не прочитает
# (CORS), но слепая запись проходила.
#
#   X-Invnet — ставит только наш fetch. Ни <img>, ни <form>, ни навигация заголовки задавать
#              не умеют, а кросс-origin fetch с кастомным заголовком уходит в preflight,
#              на который мы не отвечаем разрешением. Это основной признак.
#   Origin   — шлётся любым кросс-origin запросом; несовпадение = отказ немедленно.
#   Referer  — same-origin fetch шлёт его по умолчанию. Оставлен, чтобы панель, поднятая из
#              браузерного кэша до обновления, продолжала работать.
#
# Сравнение через [ = ], а не через case: $HTTP_HOST внутри шаблона case является ГЛОБОМ,
# и заголовок вида `Host: *` дал бы шаблон, матчащий любой Origin.
csrf_guard() {
  _h="$HTTP_HOST"
  _ok=0
  [ -n "$HTTP_X_INVNET" ] && _ok=1

  if [ -n "$HTTP_ORIGIN" ]; then
    if [ "$HTTP_ORIGIN" = "http://$_h" ] || [ "$HTTP_ORIGIN" = "https://$_h" ]; then
      _ok=1
    else
      printf '{"error":"origin"}\n'; exit 0
    fi
  fi

  if [ -n "$HTTP_REFERER" ]; then
    _rok=0
    for _p in "http://$_h" "https://$_h"; do
      _rest=${HTTP_REFERER#"$_p"}                     # кавычки внутри ${#} гасят глоббинг
      if [ "$_rest" != "$HTTP_REFERER" ]; then
        case "$_rest" in ''|/*) _rok=1 ;; esac        # ровно хост либо хост со слешем далее
      fi
    done
    if [ "$_rok" = 1 ]; then _ok=1
    else printf '{"error":"origin"}\n'; exit 0; fi
  fi

  [ "$_ok" = 1 ] || { printf '{"error":"origin"}\n'; exit 0; }
}

# mkdir-лок на запись конфига с PID владельца: cgi_lock <каталог>
# Не дождались живого владельца — возвращаем 1, правку НЕ пишем: иначе два быстрых щелчка правили бы
# конфиг одновременно. Лок умершего процесса (ребут посреди записи, CGI убит сигналом) снимаем:
# /opt/var/run переживает перезагрузку, и правка отвечала бы «занято» вечно.
# Локов можно взять несколько; порядок у всех один, иначе два запроса ждали бы друг друга:
# domains → routes → wanpol → meta. Временные файлы запроса — в CGI_TMP, их снимет тот же trap.
CGI_LOCKS=""; CGI_TMP=""
META_LOCK=/opt/var/run/invnet-meta.lock       # любая правка profile-meta/*.json: чтение и запись под ним
WANPOL_LOCK=/opt/var/run/invnet-wanpol.lock
BUSY_MSG='Настройки сейчас меняются, повторите через пару секунд'
cgi_lock() {
  _i=0
  while ! mkdir "$1" 2>/dev/null; do
    _i=$((_i+1)); [ "$_i" -ge 50 ] && return 1
    _h=$(cat "$1/pid" 2>/dev/null)
    if [ -n "$_h" ] && ! grep -qaE "cgi-bin/|invnetctl" "/proc/$_h/cmdline" 2>/dev/null; then rm -rf "$1"; continue; fi
    if [ -z "$_h" ] && [ "$_i" -eq 20 ]; then rm -rf "$1"; continue; fi
    sleep 0.1 2>/dev/null || sleep 1
  done
  CGI_LOCKS="$CGI_LOCKS $1"
  echo $$ > "$1/pid"
  trap 'rm -rf $CGI_LOCKS $CGI_TMP' EXIT
  trap 'exit 1' TERM HUP INT
}
# снимает все локи запроса; CGI_TMP остаётся за trap EXIT
cgi_unlock() { rm -rf $CGI_LOCKS; CGI_LOCKS=""; trap - TERM HUP INT; }

# Жив ли туннель профиля. Одного kill -0 мало: pid-файл переживает перезагрузку, и номер мог достаться
# чужой программе или соседнему туннелю. Сверяем интерфейс из командной строки со слотом профиля:
# имя профиля не годится, при переименовании процесс продолжает работать со старым.
vpn_alive() {
  _vp=$(cat "/opt/var/run/invnet/$1.pid" 2>/dev/null); [ -n "$_vp" ] || return 1
  _vs=$(cat "/opt/var/run/invnet/$1.slot" 2>/dev/null); [ -n "$_vs" ] || return 1
  tr '\0' '\n' 2>/dev/null < "/proc/$_vp/cmdline" | grep -qx "tun_invnet$_vs"
}

# Записать конфиг из $CONTENT в файл $1. Через временный: при нехватке места прежний должен уцелеть.
save_ovpn() {
  CONTENT=$(printf '%s\n' "$CONTENT" | sed '/^block-outside-dns/d')
  ( umask 077; printf '%s\n' "$CONTENT" > "$1.tmp" ) 2>/dev/null \
    && [ "$(wc -c < "$1.tmp")" -eq "$(printf '%s\n' "$CONTENT" | wc -c)" ] && mv "$1.tmp" "$1" && return 0
  rm -f "$1.tmp"; return 1
}

# Проверка правил «Сервисы и домены» (jq-функции). Значения попадают в команды прошивки и в ip rule,
# а файл правил может прийти из чужой резервной копии, поэтому проверяют все: CGI domains до записи,
# backup при импорте, invnetctl перед применением. Регулярок в jq на роутере нет — посимвольно.
#   why — что не так с правилом (пустая строка, если всё верно); stored — правило из файла годится.
DOM_JQ='
def chars($extra): ($extra | explode) as $e | explode
  | all(.[]; . as $c | ($c >= 97 and $c <= 122) or ($c >= 48 and $c <= 57) or any($e[]; . == $c));
def domain: type == "string" and length <= 125 and (split(".") | length >= 2
  and all(.[]; length >= 1 and length <= 63 and chars("-") and (startswith("-") | not) and (endswith("-") | not))
  and (.[-1] | explode | any(.[]; . >= 97)));
def target: type == "string" and length > 2 and length <= 66 and (startswith("p:") or startswith("w:"))
  and (.[2:] | ascii_downcase | chars("._-"));
def why:
  if type != "object" or (.name | type) != "string" then "правило не разобрано"
  elif (.target | target | not) then "такое подключение выбрать нельзя"
  elif (.domains | type) != "array" or .domains == [] then "укажите хотя бы один домен"
  elif (.domains | length) > 100 then "в одном правиле может быть не больше 100 доменов"
  else (first(.domains[] | select(domain | not)) | "не похоже на домен: \(tostring | .[:60])") // "" end;
def stored: why == "" and (.id | type == "string" and length <= 4 and startswith("d")
  and (.[1:] | length > 0 and all(explode[]; . >= 48 and . <= 57)));
'
