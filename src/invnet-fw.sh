#!/bin/sh
# invnet-fw.sh — ЕДИНЫЙ источник iptables-правил invnet (NAT / forward / MSS-clamp).
#
# Зачем отдельный файл: на Keenetic netfilter принадлежит демону NDM. NDM
# перестраивает iptables «с нуля» на множестве событий (реконнект WAN/PPPoE,
# применение конфига, смена интерфейсов, профиль доступа, расписание) и при этом
# СТИРАЕТ все сторонние правила в таблицах filter/mangle (и иногда nat). Поэтому
# раньше привязанное устройство «со временем» теряло интернет: invnet-up.sh ставил
# FORWARD/MSS, а ближайшее событие NDM их сносило.
#
# Штатный механизм вернуть свои правила на этой платформе — хук-скрипты в
# /opt/etc/ndm/netfilter.d/, которые NDM вызывает ПОСЛЕ каждой перестройки.
# Логика правил живёт ТОЛЬКО здесь и source-ится тремя потребителями:
#   • invnet-up.sh                         — мгновенно при подъёме туннеля;
#   • /opt/etc/ndm/netfilter.d/50-invnet.sh — возврат после перестроек NDM;
#   • init.d/S40invnet-pingcheck       — периодическая страховка (раз в тик).
#
# Ограничения окружения: busybox sh, mips big-endian, БЕЗ сетевых вызовов
# (хук исполняется в единой очереди NDM с таймаутом ~24с).

# Конфиг WAN-политики (устройство → физический WAN-канал). Только локальное
# чтение jq, без сети — ограничение хука соблюдено. Не перетираем, если задан.
: "${WANPOL_FW:=/opt/etc/openvpn/invnet-wan-policy.conf}"
# Конфиг маршрутов (для прямых маршрутов-исключений .direct==true → их WAN).
: "${ROUTES_FW:=/opt/etc/openvpn/invnet-routes.conf}"
# Метки сервисов и доменов: готовый список от invnetctl.
: "${DOM_FW:=/opt/var/run/invnet/domains.fw}"
# Те же домены в виде, в каком они идут в DNS-запросе (hex), — для устройств с политикой Keenetic.
: "${DOM_DNS:=/opt/var/run/invnet/domains.dns}"

# iptables с повтором при занятой блокировке xtables. Пока NDM перестраивает netfilter,
# любой наш вызов падает с кодом 4 («Another app is currently holding the xtables lock»).
# Раньше `-C` в этот момент «не находил» правило, и следом `-A` добавлял его ещё раз:
# на 88.1 за несколько дней набралось до 4 копий каждого правила прямых маршрутов.
# -w не берём: в iptables 1.4.21 он ждёт бесконечно, а хук NDM обязан уложиться в ~24с.
ipt() {
  _k=0
  while :; do
    iptables "$@" 2>/dev/null; _rc=$?
    [ "$_rc" -eq 4 ] || return "$_rc"
    _k=$((_k+1)); [ "$_k" -ge 40 ] && return "$_rc"
    sleep 0.25 2>/dev/null || sleep 1
  done
}

# Снимок цепочки в формате `iptables -S` (строка = правило). $1=таблица $2=цепочка.
ipt_snap() {
  _k=0
  while :; do
    _snap=$(iptables -t "$1" -S "$2" 2>/dev/null); _rc=$?
    [ "$_rc" -eq 4 ] || break
    _k=$((_k+1)); [ "$_k" -ge 40 ] && break
    sleep 0.25 2>/dev/null || sleep 1
  done
  [ "$_rc" -eq 0 ] && printf '%s\n' "$_snap"
  return "$_rc"
}

# Привести желаемые правила к виду из снимка: одна сверка вместо вызова iptables на КАЖДОЕ
# правило. На слабом Giga SE вызов стоит ~15мс, а на 126 прямых маршрутов их было 378 при
# каждой проверке — несколько секунд на тик сторожа и 25–30с на одну правку маршрута в панели.
#   $1 = таблица, $2 = цепочка, stdin = желаемые правила в формате `-A <цепочка> …`
# Недостающие ставит (сперва -C: если адрес записан не в том виде, в каком его печатает
# iptables, снимок правило не найдёт, а -C найдёт — дубля не будет), лишние копии снимает.
# Правила, которых нет в желаемом списке, НЕ трогает: цепочки общие с NDM.
ipt_sync() {
  _tbl=$1; _ch=$2
  _want=$(cat)
  [ -n "$_want" ] || return 0
  # снимок — во временный файл, а не в awk -v: цепочки NDM бывают в сотни строк
  _sf="/tmp/.invnet-ipt.$$"
  ipt_snap "$_tbl" "$_ch" > "$_sf" || : > "$_sf"
  # FILENAME, а не NR==FNR: при пустом снимке (цепочка пуста, снимок не удался) NR==FNR
  # остаётся истинным и для желаемого списка — он весь ушёл бы в «уже есть»
  printf '%s\n' "$_want" | awk -v snap="$_sf" '
    FILENAME == snap { if ($0 != "") cnt[$0]++; next }
    $0 == "" || seen[$0]++ { next }
    { c = cnt[$0] + 0
      if (c == 0) print "ADD " $0
      else for (k = 1; k < c; k++) print "DUP " $0 }' "$_sf" - \
  | while read -r _op _line; do
      _spec=${_line#-A }
      case "$_op" in
        ADD) ipt -t "$_tbl" -C $_spec || ipt -t "$_tbl" -A $_spec ;;
        DUP) ipt -t "$_tbl" -D $_spec ;;
      esac
    done
  rm -f "$_sf"
}

# CIDR в том виде, как его печатает `iptables -S`: адрес сети без хостовых битов и маска
# всегда явно (/32 для одиночного адреса). Вход и выход — строки «<канал> <cidr>».
invnet_fw_norm_pairs() {
  awk 'NF == 2 { split($2, p, "/"); pre = (p[2] == "" ? 32 : p[2] + 0)
         if (split(p[1], o, ".") != 4) next
         ip = ((o[1] * 256 + o[2]) * 256 + o[3]) * 256 + o[4]
         b = 2 ^ (32 - pre); ip = int(ip / b) * b
         a = int(ip / 16777216); ip -= a * 16777216
         c2 = int(ip / 65536); ip -= c2 * 65536
         c3 = int(ip / 256); c4 = ip - c3 * 256
         printf "%s %d.%d.%d.%d/%d\n", $1, a, c2, c3, c4, pre }'
}

# Активные туннели по факту в ядре (быстро, без диска/сети). Если tun_invnet* нет —
# glob остаётся буквальным, [ -e ] его отсекает.
invnet_active_devs() {
  for _p in /sys/class/net/tun_invnet*; do
    [ -e "$_p" ] && echo "${_p##*/}"
  done
}

# Идемпотентно поставить правила для одного DEV.
#   $1 = tun_invnet<slot>
#   $2 = filter|mangle|nat  (необязательно) — поставить ТОЛЬКО эту таблицу
#        (используется хуком: NDM строит таблицы по отдельности). Пусто = все три.
invnet_fw_assert_dev() {
  _dev=$1; _only=$2
  case "${_only:-filter}" in filter)
    ipt -C FORWARD -o "$_dev" -j ACCEPT || ipt -A FORWARD -o "$_dev" -j ACCEPT
    ipt -C FORWARD -i "$_dev" -m state --state RELATED,ESTABLISHED -j ACCEPT \
      || ipt -A FORWARD -i "$_dev" -m state --state RELATED,ESTABLISHED -j ACCEPT
  esac
  case "${_only:-mangle}" in mangle)
    ipt -t mangle -C FORWARD -o "$_dev" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu \
      || ipt -t mangle -A FORWARD -o "$_dev" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
  esac
  case "${_only:-nat}" in nat)
    ipt -t nat -C POSTROUTING -o "$_dev" -j MASQUERADE || ipt -t nat -A POSTROUTING -o "$_dev" -j MASQUERADE
  esac
}

# Снять все правила DEV (в цикле — на случай задвоений). Для invnet-down / stop_one.
invnet_fw_remove_dev() {
  _dev=$1
  while ipt -D FORWARD -o "$_dev" -j ACCEPT; do :; done
  while ipt -D FORWARD -i "$_dev" -m state --state RELATED,ESTABLISHED -j ACCEPT; do :; done
  while ipt -t mangle -D FORWARD -o "$_dev" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu; do :; done
  while ipt -t nat -D POSTROUTING -o "$_dev" -j MASQUERADE; do :; done
}

# ── Запреты и расписания Keenetic для трафика в туннели ──
# Первое правило _NDM_HOTSPOT_FWD отпускает всё, что уходит в неизвестный прошивке интерфейс, а наш tun
# ей неизвестен: устройство с запретом или вне расписания продолжало работать через VPN. Держим копию
# цепочки прошивки без этого правила и ставим её на вход в туннели раньше всех ACCEPT.
# Начатые соединения проверяем только по набору запрещённых MAC (он идёт первым): цепочка бывает в
# полсотни правил, гонять через неё каждый пакет слабому роутеру незачем.
HS_NDM=_NDM_HOTSPOT_FWD
HS_JUMP='-A FORWARD -o tun_invnet+ -j INVNET_HS'
HS_EST='-A INVNET_HS -m state --state RELATED,ESTABLISHED -j RETURN'

# stdin — правила INVNET_HS; цепочка меняется целиком за один раз
invnet_fw_load_hs() {
  _hs=$(cat); _k=0
  while :; do
    { echo '*filter'; echo ':INVNET_HS - [0:0]'; echo '-F INVNET_HS'; printf '%s\n' "$_hs"; echo COMMIT; } \
      | iptables-restore --noflush 2>/dev/null; _rc=$?
    [ "$_rc" -eq 4 ] || return "$_rc"
    _k=$((_k+1)); [ "$_k" -ge 10 ] && return "$_rc"
    sleep 0.25 2>/dev/null || sleep 1
  done
}

invnet_fw_assert_hs() {
  case "${1:-filter}" in filter) ;; *) return 0 ;; esac
  _snap=$(ipt_snap filter "$HS_NDM"); _rc=$?
  [ "$_rc" -eq 4 ] && return 0                          # таблица занята — оставляем как есть до следующего раза
  [ "$_rc" -eq 0 ] || { invnet_fw_remove_hs; return 0; }
  # ссылки на другие цепочки NDM не берём: с ними прошивка не смогла бы их удалить
  _want=$(printf '%s\n' "$_snap" | awk -v est="$HS_EST" '
    !/^-A / || / --slout / { next }
    !/ -j (DROP|REJECT|RETURN|ACCEPT)( |$)/ { next }
    { sub(/^-A [^ ]+/, "-A INVNET_HS"); sub(/ -j ACCEPT$/, " -j RETURN") }
    !e && !/ --match-set _NDM_HTSP_MAC_BLOCK src .*-j DROP$/ { print est; e = 1 }
    { print }')
  [ -n "$_want" ] || { invnet_fw_remove_hs; return 0; }
  _have=$(ipt_snap filter INVNET_HS); _rc=$?
  [ "$_rc" -eq 4 ] && return 0
  if [ "$_rc" -ne 0 ] || [ "$(printf '%s\n' "$_have" | grep '^-A')" != "$_want" ]; then
    # незнакомое условие в новой прошивке не должно оставить нас совсем без запретов
    printf '%s\n' "$_want" | invnet_fw_load_hs \
      || printf '%s\n' "$_want" | grep -- '--match-set _NDM_HTSP_MAC_BLOCK src' | invnet_fw_load_hs || return 0
  fi
  _pos=$(ipt_snap filter FORWARD | awk -v j="$HS_JUMP" '
    $0 == j { n++; if (!acc) top = 1; next } / -j ACCEPT$/ { acc = 1 } END { print n + 0, top + 0 }')
  # лишние копии безвредны, снимает их только apply под своим локом (как и у INVNET_DOM)
  if [ "${DOM_DEDUP:-0}" = 1 ] && [ "${_pos% *}" -gt 1 ]; then
    while ipt -D ${HS_JUMP#-A }; do :; done; _pos='0 0'
  fi
  [ "${_pos#* }" = 1 ] || ipt -I FORWARD 1 -o tun_invnet+ -j INVNET_HS
}

invnet_fw_remove_hs() {
  while ipt -D ${HS_JUMP#-A }; do :; done
  ipt -F INVNET_HS; ipt -X INVNET_HS
}

# ── WAN-политика: LAN-устройство → физический WAN-канал (минуя VPN) ──
# Без NAT/FORWARD пакет уходит в WAN с приватным src и попадает под policy DROP
# NDM. Правила точечные по паре (устройство, WAN). Идемпотентно; $1 = таблица
# (filter|nat) для хука, пусто = filter+nat. Mangle для WAN-политики не нужен.

# Пары «<wan> <ip>/32» включённых записей.
invnet_fw_wanpol_pairs() {
  [ -f "$WANPOL_FW" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  jq -r '.[] | select(.enabled != false) | .wan as $w | .devices[]? | "\($w) \(.)"' "$WANPOL_FW" 2>/dev/null \
    | invnet_fw_norm_pairs
}

invnet_fw_assert_wanpol() {
  _only=$1
  _p=$(invnet_fw_wanpol_pairs); [ -n "$_p" ] || return 0
  case "${_only:-filter}" in filter)
    printf '%s\n' "$_p" | awk '{
        print "-A FORWARD -s " $2 " -o " $1 " -j ACCEPT"
        print "-A FORWARD -d " $2 " -i " $1 " -m state --state RELATED,ESTABLISHED -j ACCEPT" }' \
      | ipt_sync filter FORWARD
  esac
  case "${_only:-nat}" in nat)
    printf '%s\n' "$_p" | awk '{ print "-A POSTROUTING -s " $2 " -o " $1 " -j MASQUERADE" }' \
      | ipt_sync nat POSTROUTING
  esac
}

# Снять все правила WAN-политики ПО ТЕКУЩЕМУ конфигу (включая disabled). Зовётся
# из save-wan-policy ДО перезаписи конфига — тогда снимаются старые пары без
# отдельного state-файла. После записи нового конфига apply переутвердит.
invnet_fw_remove_wanpol() {
  [ -f "$WANPOL_FW" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  jq -r '.[]? | .wan as $w | .devices[]? | "\($w) \(.)"' "$WANPOL_FW" 2>/dev/null \
  | while read -r _wan _ip; do
    { [ -z "$_wan" ] || [ -z "$_ip" ]; } && continue
    while ipt -D FORWARD -s "$_ip" -o "$_wan" -j ACCEPT; do :; done
    while ipt -D FORWARD -d "$_ip" -i "$_wan" -m state --state RELATED,ESTABLISHED -j ACCEPT; do :; done
    while ipt -t nat -D POSTROUTING -s "$_ip" -o "$_wan" -j MASQUERADE; do :; done
  done
}

# ── Прямые маршруты-исключения: forwarding/NAT для <cidr> через физический WAN,
# минуя VPN. Правила ТОЧЕЧНЫЕ по паре (cidr, wan) — не пересекаются с broad-правилами
# NDM на том же канале (их нельзя трогать) и безопасно снимаются. $1 = таблица для хука.

# Пары «<wan> <cidr>» прямых маршрутов. $1 = enabled (только включённые, по умолчанию)
# или all (включая выключенные — всё, для чего invnet мог когда-то поставить правила).
invnet_fw_directroute_pairs() {
  [ -f "$ROUTES_FW" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  if [ "$1" = "all" ]; then
    jq -r '.[]? | select(.direct == true) | "\(.wan // "") \(.cidr)"' "$ROUTES_FW" 2>/dev/null
  else
    jq -r '.[]? | select(.enabled != false and .direct == true) | "\(.wan // "") \(.cidr)"' "$ROUTES_FW" 2>/dev/null
  fi | invnet_fw_norm_pairs
}

invnet_fw_assert_directroutes() {
  _only=$1
  _p=$(invnet_fw_directroute_pairs enabled); [ -n "$_p" ] || return 0
  case "${_only:-filter}" in filter)
    printf '%s\n' "$_p" | awk '{
        print "-A FORWARD -d " $2 " -o " $1 " -j ACCEPT"
        print "-A FORWARD -s " $2 " -i " $1 " -m state --state RELATED,ESTABLISHED -j ACCEPT" }' \
      | ipt_sync filter FORWARD
  esac
  case "${_only:-nat}" in nat)
    printf '%s\n' "$_p" | awk '{ print "-A POSTROUTING -d " $2 " -o " $1 " -j MASQUERADE" }' \
      | ipt_sync nat POSTROUTING
  esac
}

# Снять правила перечисленных пар (stdin: «<wan> <cidr>»), вместе со всеми копиями.
invnet_fw_remove_directroute_pairs() {
  while read -r _w _c; do
    { [ -z "$_w" ] || [ -z "$_c" ]; } && continue
    while ipt -D FORWARD -d "$_c" -o "$_w" -j ACCEPT; do :; done
    while ipt -D FORWARD -s "$_c" -i "$_w" -m state --state RELATED,ESTABLISHED -j ACCEPT; do :; done
    while ipt -t nat -D POSTROUTING -d "$_c" -o "$_w" -j MASQUERADE; do :; done
  done
}

# Снять правила только тех пар, что были в конфиге ДО правки ($1 = вывод
# `invnet_fw_directroute_pairs all`, снятый до записи), но не остались включёнными после.
# Прежде cgi-bin/routes снимал ВСЕ пары до записи, а apply ставил их обратно: на 126 прямых
# маршрутах это ~750 вызовов iptables на один щелчок тумблера.
invnet_fw_prune_directroutes() {
  [ -n "$1" ] || return 0
  _kf="/tmp/.invnet-keep.$$"
  invnet_fw_directroute_pairs enabled > "$_kf"
  printf '%s\n' "$1" | awk -v keep="$_kf" 'FILENAME == keep { K[$0] = 1; next } $0 != "" && !($0 in K) && !seen[$0]++' "$_kf" - \
    | invnet_fw_remove_directroute_pairs
  rm -f "$_kf"
}

# Снять правила ВСЕХ прямых маршрутов текущего конфига (включая выключенные).
invnet_fw_remove_directroutes() {
  invnet_fw_directroute_pairs all | invnet_fw_remove_directroute_pairs
}

# Цепочка меток INVNET_DOM и переход на неё.
invnet_fw_assert_dom_marks() {
  _have=$(ipt_snap mangle INVNET_DOM | awk '{ s = m = ""
    for (i = 1; i < NF; i++) { if ($i == "--match-set") s = $(i+1); if ($i == "--set-xmark") m = $(i+1) }
    if (s != "") print s, m }')
  _want=$(ipset list -n 2>/dev/null | awk -v conf="$DOM_FW" 'FILENAME != conf { have[$1] = 1; next } ($1 in have) { print $1, $2 "/0xf0000000" }' - "$DOM_FW")
  if [ "$_have" != "$_want" ] || ! ipt -t mangle -S INVNET_DOM >/dev/null; then
    # iptables-restore меняет цепочку целиком за один раз: нет мига, когда меток нет
    _k=0
    until { echo '*mangle'; echo ':INVNET_DOM - [0:0]'; echo '-F INVNET_DOM'
            printf '%s\n' "$_want" | awk 'NF == 2 { print "-A INVNET_DOM -m set --match-set " $1 " dst -j MARK --set-xmark " $2 }'
            echo COMMIT; } | iptables-restore --noflush 2>/dev/null; do
      _k=$((_k+1)); [ "$_k" -ge 10 ] && break
      sleep 0.25 2>/dev/null || sleep 1
    done
  fi
  # переход обязан стоять ПОСЛЕ цепочек NDM: _NDM_HOTSPOT_PREROUTING_MANGL перезаписывает метку целиком
  _tail=$(ipt_snap mangle PREROUTING | awk '/ -j INVNET_DOM$/ { n++; bad = 0; next } / -j _NDM_/ { bad = 1 } END { print (n && !bad) ? n : 0 }')
  if [ "$_tail" = 0 ]; then
    ipt -t mangle -A PREROUTING -j INVNET_DOM
    _tail=$(ipt_snap mangle PREROUTING | grep -c -- '-j INVNET_DOM$')
  fi
  # лишние копии (они безвредны) снимает только apply под своим локом: хук и сторож, сняв по одной
  # одновременно, остались бы без перехода вовсе
  while [ "${DOM_DEDUP:-0}" = 1 ] && [ "${_tail:-0}" -gt 1 ]; do
    ipt -t mangle -D PREROUTING -j INVNET_DOM || break; _tail=$((_tail-1))
  done
}

# ── Сервисы и домены: метка по набору адресов → таблица направления (см. apply_domains) ──
# $DOM_FW пишет invnetctl: строки «<ipset> <метка>» в порядке применения. Наборы, которых в ядре
# нет (прошивка их ещё не создала), пропускаем: из-за одного такого правила не встала бы вся цепочка.
invnet_fw_assert_domains() {
  _only=$1
  [ -s "$DOM_FW" ] || { [ -f "$DOM_FW" ] && [ -z "$_only" ] && invnet_fw_remove_domains; return 0; }
  case "${_only:-mangle}" in mangle)
    # метка без ip rule увела бы пакет мимо VPN: хук NDM после загрузки срабатывает раньше первого apply
    ip rule show 2>/dev/null | grep -q '^38:' && invnet_fw_assert_dom_marks
    echo "$DOM_FW_MSS" | ipt_sync mangle FORWARD
  esac
  case "${_only:-filter}" in filter) echo "$DOM_FW_FWD" | ipt_sync filter FORWARD ;; esac
  case "${_only:-nat}" in nat) echo "$DOM_FW_NAT" | ipt_sync nat POSTROUTING; invnet_fw_assert_dns ;; esac
}

# Адреса в наборы передаёт только основной DNS прошивки (порт 53). Устройства с политикой Keenetic она
# уводит на отдельный DNS политики (411xx), и набор для них пуст. Поэтому перед каждым таким уводом
# ставим его копию с нашей цепочкой: запросы к доменам из правил — в основной DNS, остальные идут как шли.
# Встаём внутрь _NDM_HOTSPOT_DNSREDIR, а не раньше: DNS-фильтры прошивки стоят до неё и остаются в силе.
DNS_NDM=_NDM_HOTSPOT_DNSREDIR
invnet_fw_assert_dns() {
  _snap=$(ipt_snap nat "$DNS_NDM") || return 0           # политик нет — DNS у всех основной
  _jump=$(printf '%s\n' "$_snap" | sed -n '/ -p udp .*--dport 53 -j REDIRECT /s/ -j REDIRECT .*/ -j INVNET_DNS/p')
  if [ -z "$_jump" ] || [ ! -s "$DOM_DNS" ]; then invnet_fw_remove_dns; return 0; fi
  invnet_fw_string_ok || { invnet_fw_remove_dns; return 0; }
  _have=$(ipt_snap nat INVNET_DNS | awk '{ for (i = 1; i < NF; i++) if ($i == "--hex-string") { s = tolower($(i+1)); gsub(/[^0-9a-f]/, "", s); print s } }')
  _want=$(grep -v '^#' "$DOM_DNS")
  if [ "$_have" != "$_want" ] || ! ipt -t nat -S INVNET_DNS >/dev/null; then
    _k=0
    until { echo '*nat'; echo ':INVNET_DNS - [0:0]'; echo '-F INVNET_DNS'
            printf '%s\n' "$_want" | awk 'NF { print "-A INVNET_DNS -p udp -m string --hex-string \"|" $1 "|\" --algo kmp --icase -j REDIRECT --to-ports 53" }'
            echo COMMIT; } | iptables-restore --noflush 2>/dev/null; do
      _k=$((_k+1)); [ "$_k" -ge 10 ] && { invnet_fw_remove_dns; return 0; }
      sleep 0.25 2>/dev/null || sleep 1
    done
  fi
  # перед каждым уводом — ровно один наш переход; правила прошивки выше увода остаются главнее нашего
  printf '%s\n' "$_snap" | awk '
    / -j INVNET_DNS$/ { j++; prev = $0; next }
    / -p udp .*--dport 53 -j REDIRECT / { r++; s = $0; sub(/ -j REDIRECT .*/, " -j INVNET_DNS", s); if (s == prev) ok++ }
    { prev = "" }
    END { exit !(r == ok && j == ok) }' && return 0
  invnet_fw_unhook_dns
  printf '%s\n' "$_jump" | awk '{ print ++c[$0], $0 }' | while read -r _c _l; do   # _c — который по счёту из одинаковых
    _n=$(ipt_snap nat "$DNS_NDM" | grep '^-A' | awk -v w="${_l% -j INVNET_DNS} -j REDIRECT " -v c="$_c" 'index($0, w) == 1 && ++k == c { print NR; exit }')
    [ -n "$_n" ] && ipt -t nat -I "$DNS_NDM" "$_n" ${_l#-A "$DNS_NDM"}
  done
}

# Поиск строки в пакете — модуль xt_string. Прошивка его несёт, но сама не загружает.
invnet_fw_string_ok() {
  grep -qx string /proc/net/ip_tables_matches 2>/dev/null && return 0
  insmod "/lib/modules/$(uname -r)/xt_string.ko" 2>/dev/null
  grep -qx string /proc/net/ip_tables_matches 2>/dev/null
}

invnet_fw_unhook_dns() {
  ipt_snap nat "$DNS_NDM" | grep -- '-j INVNET_DNS$' | while IFS= read -r _l; do ipt -t nat -D ${_l#-A }; done
}

invnet_fw_remove_dns() {
  ipt_snap nat INVNET_DNS >/dev/null || return 0
  invnet_fw_unhook_dns
  ipt -t nat -F INVNET_DNS; ipt -t nat -X INVNET_DNS
}
DOM_FW_FWD='-A FORWARD -m mark ! --mark 0x0/0xf0000000 -j ACCEPT'
DOM_FW_NAT='-A POSTROUTING -m mark ! --mark 0x0/0xf0000000 -j MASQUERADE'
DOM_FW_MSS='-A FORWARD -p tcp -m mark ! --mark 0x0/0xf0000000 -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu'

invnet_fw_remove_domains() {
  while ipt -t mangle -D PREROUTING -j INVNET_DOM; do :; done
  ipt -t mangle -F INVNET_DOM; ipt -t mangle -X INVNET_DOM
  while ipt -t mangle -D ${DOM_FW_MSS#-A }; do :; done
  while ipt -D ${DOM_FW_FWD#-A }; do :; done
  while ipt -t nat -D ${DOM_FW_NAT#-A }; do :; done
  invnet_fw_remove_dns
}

# Переутвердить запреты Keenetic + все активные туннели + WAN-политику + прямые маршруты + домены.
# $1 (необязательно) = таблица (для хука).
invnet_fw_assert_all() {
  invnet_fw_assert_hs "$1"
  for _d in $(invnet_active_devs); do invnet_fw_assert_dev "$_d" "$1"; done
  invnet_fw_assert_wanpol "$1"
  invnet_fw_assert_directroutes "$1"
  invnet_fw_assert_domains "$1"
}
