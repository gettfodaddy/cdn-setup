#  MANUAL · Yandex Cloud CDN — нода Remnawave за CDN Яндекса
#
#  Делает на ноде всё: проверяет DNS, ставит nginx-origin с сертификатом
#  Let's Encrypt и keepalive-пулом к ядру, тюнит сеть под packet-up,
#  печатает готовый профиль Xray, поднимает remnanode и проверяет цепочку.
#  В кабинете Яндекса и в панели остаётся вписать то, что он покажет в конце.
#
#  Варианты на стороне ноды:
#    :443      nginx (по умолчанию) или nginx за Reality self-steal (--front=reality)
#    пути      всё в туннель / «ok» на корне / сайт + свой путь / сайт + пути сессий (--mask)
#    хоп       TCP 127.0.0.1:порт через keepalive-пул или unix-сокет (--socket)
#    ядро      remnanode (ставит сам по ключу) или 3x-ui (находит и подсказывает)
#    серт      Let's Encrypt webroot с хуком перезагрузки или свои файлы (--cert=own)
#
#  Запуск:
#  Без вопросов:
#    bash manual-yandex-cdn.sh --origin=node.example.ru --cdn=cdn.example.ru --email=me@example.ru --yes
#  Проверка связки:
#    bash manual-yandex-cdn.sh --check
# ─────────────────────────────────────────────────────────────────────
MANUAL_BUILD=26b8991
set -uo pipefail
umask 022

for _l in C.UTF-8 C.utf8 en_US.UTF-8; do
  if locale -a 2>/dev/null | grep -qix "${_l}"; then export LC_ALL="${_l}"; break; fi
done
unset _l

MANUAL_VER="${MANUAL_VER:-2.0}"
MANUAL_HOME=/etc/manual
MANUAL_BK_ROOT=/root/manual-backups
MANUAL_LOG_DIR=/var/log/manual
LOG=/dev/null
ANIM=1; YES=0; DRY=0; QUIET_SPLASH=0; NO_CLEAR=0
TXN=0; BK_DIR=""; SPIN_PID=""
TTY_IN=""
if [ -r /dev/tty ] && { : </dev/tty; } 2>/dev/null; then TTY_IN=/dev/tty; fi

manual_colors(){
  local lvl=off nc
  if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != dumb ]; then
    nc=$(tput colors 2>/dev/null || echo 8)
    case "${COLORTERM:-}" in
      truecolor|24bit) lvl=rgb ;;
      *) if [ "${nc:-0}" -ge 256 ]; then lvl=256; elif [ "${nc:-0}" -ge 8 ]; then lvl=8; fi ;;
    esac
  fi
  MANUAL_LVL=$lvl
  case "$lvl" in
    rgb)
      A=$'\e[38;2;93;196;255m'   # яркий голубой — действия и успех
      A2=$'\e[38;2;190;164;255m' # лаванда — значения и текущий шаг
      W=$'\e[38;2;255;194;120m'  # тёплый янтарь — предупреждения
      E=$'\e[38;2;255;120;145m'   # коралловый — ошибки
      M=$'\e[38;2;159;174;198m'  # приглушённый сине-серый — пояснения
      K=$'\e[38;2;13;17;28m'     # тёмный графит — текст на плашке
      BGA=$'\e[48;2;93;196;255m'; BGW=$'\e[48;2;255;194;120m'; BGE=$'\e[48;2;206;75;105m'
      BGK=$'\e[48;2;28;35;52m'
      ;;
    256)
      A=$'\e[38;5;117m'; A2=$'\e[38;5;183m'; W=$'\e[38;5;221m'; E=$'\e[38;5;204m'
      M=$'\e[38;5;110m'; K=$'\e[38;5;234m'
      BGA=$'\e[48;5;117m'; BGW=$'\e[48;5;221m'; BGE=$'\e[48;5;168m'; BGK=$'\e[48;5;236m'
      ;;
    8)
      A=$'\e[36m'; A2=$'\e[35m'; W=$'\e[33m'; E=$'\e[91m'; M=$'\e[37m'; K=$'\e[30m'
      BGA=$'\e[46m'; BGW=$'\e[43m'; BGE=$'\e[101m'; BGK=$'\e[40m'
      ;;
    *) A=; A2=; W=; E=; M=; K=; BGA=; BGW=; BGE=; BGK= ;;
  esac
  if [ "$lvl" = off ]; then B=; D=; I=; U=; Z=; ANIM=0
  else B=$'\e[1m'; D=$'\e[2m'; I=$'\e[3m'; U=$'\e[4m'; Z=$'\e[0m'; fi
}
manual_colors

rgb(){
  case "$MANUAL_LVL" in
    rgb) printf '\e[38;2;%s;%s;%sm' "$1" "$2" "$3" ;;
    256) printf '\e[38;5;%sm' "$(( 16 + 36*($1*5/255) + 6*($2*5/255) + ($3*5/255) ))" ;;
    8)   printf '\e[36m' ;;
  esac
}
bgrgb(){
  case "$MANUAL_LVL" in
    rgb) printf '\e[48;2;%s;%s;%sm' "$1" "$2" "$3" ;;
    256) printf '\e[48;5;%sm' "$(( 16 + 36*($1*5/255) + 6*($2*5/255) + ($3*5/255) ))" ;;
    8)   printf '\e[46m' ;;
  esac
}

cols(){ local c; c=$(tput cols 2>/dev/null || echo 80); [ "${c:-0}" -gt 20 ] 2>/dev/null || c=80; [ "$c" -gt 78 ] && c=78; printf '%s' "$c"; }
vlen(){ local s="$1"; s=$(printf '%s' "$s" | sed $'s/\e\\[[0-9;]*m//g'); printf '%s' "${#s}"; }
rep(){ local n="$2" out=""; while [ "$n" -gt 0 ]; do out="${out}$1"; n=$((n-1)); done; printf '%s' "$out"; }
padr(){ local n; n=$(vlen "$1"); printf '%s%s' "$1" "$(rep ' ' $(( ${2:-16} - n > 0 ? ${2:-16} - n : 1 )))"; }

log_init(){
  mkdir -p "$MANUAL_LOG_DIR" 2>/dev/null && LOG="$MANUAL_LOG_DIR/${CDN_SLUG}.log" || LOG="/tmp/manual-${CDN_SLUG}.log"
  { printf '\n══ %s · %s v%s · %s\n' "$(date '+%F %T')" "$CDN_SLUG" "$MANUAL_VER" "${MANUAL_ARGS:-}"; } >>"$LOG" 2>/dev/null || LOG=/dev/null
}
logf(){ printf '%s %s\n' "$(date '+%T')" "$*" >>"$LOG" 2>/dev/null || true; }

say(){  printf '  %s\n' "$*"; }
twidth(){ local c; c=$(tput cols 2>/dev/null || echo 80); [ "${c:-0}" -ge 40 ] 2>/dev/null || c=80; [ "$c" -gt 88 ] && c=88; printf '%s' "$c"; }
_vl(){ local s="$1"; while [[ $s =~ $'\e'\[[0-9\;]*m ]]; do s="${s/"${BASH_REMATCH[0]}"/}"; done; printf '%s' "${#s}"; }
_wrap(){
  local pre="$1" ind="$2" txt="$3" w plen line="" ll=0 wd wl words
  w=$(twidth); plen=$(_vl "$pre")
  if [ $(( plen + $(_vl "$txt") )) -le "$w" ] || ! [ -t 1 ]; then printf '%s%s\n' "$pre" "$txt"; return; fi
  read -ra words <<<"$txt"
  printf '%s' "$pre"
  for wd in "${words[@]}"; do
    wl=$(_vl "$wd")
    if [ "$ll" -gt 0 ] && [ $(( plen + ll + 1 + wl )) -gt "$w" ]; then
      printf '\n%*s' "$ind" ''; plen="$ind"; ll=0
    fi
    if [ "$ll" -gt 0 ]; then printf ' '; ll=$((ll+1)); fi
    printf '%s' "$wd"; ll=$((ll+wl))
  done
  printf '\n'
}
ok(){   _wrap "  ${A}✓${Z} " 4 "$*"; logf "[ok] $*"; }
warn(){ _wrap "  ${W}!${Z} " 4 "$*"; logf "[!] $*"; }
bad(){  _wrap "  ${E}✗${Z} " 4 "$*"; logf "[x] $*"; }
info(){ _wrap "  ${A}›${Z} " 4 "$*"; logf "[i] $*"; }
sub(){  _wrap "    ${M}" 4 "$*${Z}"; }
cmdl(){ printf '    %s$%s %s%s%s\n' "$M" "$Z" "$A2" "$*" "$Z"; }
kv(){   printf '    %s%s%s %s\n' "$M" "$(padr "$1" "${3:-14}")" "$Z" "$2"; }
val(){  printf '%s%s%s' "$A2$B" "$*" "$Z"; }
nl(){   printf '\n'; }
hr(){   local w; w=$(( $(cols) - 4 )); printf '  %s%s%s\n' "$A" "$(rep '─' "$w")" "$Z"; }
hr2(){  local w; w=$(( $(cols) - 4 )); printf '  %s%s%s\n' "$M" "$(rep '┄' "$w")" "$Z"; }

badge(){
  local bg="$BGA" fg="$K"
  case "${2:-a}" in w) bg="$BGW" ;; e) bg="$BGE" ;; k) bg="$BGK"; fg="$A2" ;; esac
  if [ -n "$bg" ]; then printf '%s%s%s %s %s' "$bg" "$fg" "$B" "$1" "$Z"; else printf '[%s]' "$1"; fi
}

card(){  # card "Заголовок" [цвет]
  local c="${2:-$A}" w t; w=$(( $(cols) - 6 )); t="$1"
  printf '\n  %s╭─%s %s%s%s %s%s%s\n' "$c" "$Z" "$B" "$t" "$Z" "$c" "$(rep '─' $(( w - $(vlen "$t") - 2 )))" "$Z"
  CARD_C="$c"
}
crow(){  # crow "ключ" "значение" [ширина ключа]
  printf '  %s│%s %s%s%s %s\n' "${CARD_C:-$A}" "$Z" "$M" "$(padr "$1" "${3:-18}")" "$Z" "$2"
}
cline(){ printf '  %s│%s %s\n' "${CARD_C:-$A}" "$Z" "$*"; }
cnote(){ printf '  %s│%s %s%s%s\n' "${CARD_C:-$A}" "$Z" "$M" "$*" "$Z"; }
cgap(){  printf '  %s│%s\n' "${CARD_C:-$A}" "$Z"; }
cend(){  local w; w=$(( $(cols) - 6 )); printf '  %s╰%s%s\n' "${CARD_C:-$A}" "$(rep '─' $((w+1)))" "$Z"; }

STEP_N=0; STEP_T=0
steps(){ STEP_T="$1"; STEP_N=0; }
step(){
  STEP_N=$((STEP_N+1))
  local bar="" i
  for ((i=1; i<=STEP_T; i++)); do
    if [ "$i" -lt "$STEP_N" ]; then bar="${bar}${A}▰"
    elif [ "$i" -eq "$STEP_N" ]; then bar="${bar}${A2}▰"
    else bar="${bar}${M}▱"; fi
  done
  local head="${bar}${Z}  ${M}${STEP_N}/${STEP_T}${Z}  ${B}${A2}$*${Z}" fill
  fill=$(( $( [ "$(twidth)" -gt 82 ] && echo 82 || twidth ) - 3 - $(_vl "$head") ))
  printf '\n  %s %s%s%s\n' "$head" "$M" "$( [ "$fill" -gt 2 ] && rep '─' "$fill")" "$Z"
  STEP_NAME="$*"
  logf "=== шаг ${STEP_N}/${STEP_T}: $*"
}
section(){ printf '\n  %s%s%s %s%s%s\n' "$A" "▌" "$Z" "$B" "$*" "$Z"; logf "=== $*"; }

SPIN_FR=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
spin_stop(){
  if [ -n "$SPIN_PID" ]; then kill "$SPIN_PID" 2>/dev/null; wait "$SPIN_PID" 2>/dev/null; SPIN_PID=""; fi
  [ "$ANIM" = 1 ] && { printf '\r\e[K'; tput cnorm 2>/dev/null; }
  return 0
}
run(){
  local msg="$1"; shift
  local t0=$SECONDS rc=0 i=0 pid
  logf "run: $msg :: $*"
  if [ "$DRY" = 1 ] && [ "${RUN_ALWAYS:-0}" = 0 ]; then printf '  %s○%s %s %s(холостой ход)%s\n' "$M" "$Z" "$msg" "$M" "$Z"; return 0; fi
  if [ "$ANIM" = 1 ]; then
    tput civis 2>/dev/null
    ( "$@" ) >>"$LOG" 2>&1 </dev/null &
    pid=$!; SPIN_PID=$pid
    while kill -0 "$pid" 2>/dev/null; do
      printf '\r  %s%s%s %s %s%ss%s\e[K' "$A2" "${SPIN_FR[i % 10]}" "$Z" "$msg" "$M" "$((SECONDS - t0))" "$Z"
      i=$((i+1)); sleep 0.09
    done
    wait "$pid"; rc=$?; SPIN_PID=""
    printf '\r\e[K'; tput cnorm 2>/dev/null
  else
    ( "$@" ) >>"$LOG" 2>&1 </dev/null; rc=$?
  fi
  local dt=$((SECONDS - t0)) tm=""
  [ "$dt" -ge 2 ] && tm=" ${M}· ${dt}с${Z}"
  if [ "$rc" = 0 ]; then printf '  %s✓%s %s%s\n' "$A" "$Z" "$msg" "$tm"; logf "[ok] $msg"
  else
    printf '  %s✗%s %s %s(код %s)%s\n' "$E" "$Z" "$msg" "$M" "$rc" "$Z"; logf "[x] $msg rc=$rc"
    if [ -f "$LOG" ]; then tail -n 8 "$LOG" | sed "s/^/      ${M}│${Z} /"; fi
  fi
  return "$rc"
}
dry(){ [ "$DRY" = 1 ] || return 1; printf '  %s○%s %s %s(холостой ход)%s\n' "$M" "$Z" "$*" "$M" "$Z"; logf "[dry] $*"; return 0; }
probe(){ RUN_ALWAYS=1 run "$@"; }
spin_eval(){
  local msg="$1" fn="$2"; shift 2
  local tf; tf=$(mktemp /tmp/manual.XXXXXX) || return 1
  _spin_eval_body(){ local __f="$1" __t="$2"; shift 2; "$__f"; declare -p "$@" 2>/dev/null >"$__t"; return 0; }
  RUN_ALWAYS=1 run "$msg" _spin_eval_body "$fn" "$tf" "$@"
  . <(sed -e 's/^declare -- /declare -g /' -e 's/^declare -\([a-zA-Z]*\) /declare -g\1 /' "$tf")
  rm -f "$tf"
}
wait_for(){
  local msg="$1" lim="$2"; shift 2
  local t0=$SECONDS i=0
  [ "$ANIM" = 1 ] && tput civis 2>/dev/null
  while :; do
    if "$@" >/dev/null 2>&1; then
      [ "$ANIM" = 1 ] && { printf '\r\e[K'; tput cnorm 2>/dev/null; }
      return 0
    fi
    [ $((SECONDS - t0)) -ge "$lim" ] && break
    if [ "$ANIM" = 1 ]; then
      printf '\r  %s%s%s %s %s%s/%sс%s\e[K' "$A2" "${SPIN_FR[i % 10]}" "$Z" "$msg" "$M" "$((SECONDS - t0))" "$lim" "$Z"
      i=$((i+1)); sleep 0.2
    else sleep 1; fi
  done
  [ "$ANIM" = 1 ] && { printf '\r\e[K'; tput cnorm 2>/dev/null; }
  return 1
}

_read(){  # _read ИМЯ_ПЕРЕМЕННОЙ "подсказка" [-s]
  local __rd_val="" __rd_prompt="$2"
  if [ -z "$TTY_IN" ]; then printf -v "$1" '%s' ""; return 1; fi
  if [ "${3:-}" = -s ]; then IFS= read -rs -p "$__rd_prompt" __rd_val <"$TTY_IN"; printf '\n'
  else IFS= read -r -p "$__rd_prompt" __rd_val <"$TTY_IN"; fi
  printf -v "$1" '%s' "$__rd_val"
}
ask(){
  local __n="$1" __q="$2" __d="${3:-}" __f="${4:-}" __v __cur
  __cur="${!__n:-}"
  if [ -n "$__cur" ]; then
    if [ -z "$__f" ] || "$__f" "$__cur"; then return 0; fi
    bad "${__q}: «${__cur}» не подходит"; __cur=""
  fi
  if [ "$YES" = 1 ] || [ -z "$TTY_IN" ]; then
    if [ -n "$__d" ] && { [ -z "$__f" ] || "$__f" "$__d"; }; then printf -v "$__n" '%s' "$__d"; return 0; fi
    die "не хватает значения: ${__q}" "задай его флагом (список: bash $(basename "$0") --help)"
  fi
  while :; do
    if [ -n "$__d" ]; then _read __v "  ${A}?${Z} ${__q} ${M}[${__d}]${Z}: "; __v="${__v:-$__d}"
    else _read __v "  ${A}?${Z} ${__q}: "; fi
    __v="$(printf '%s' "$__v" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    if [ -z "$__v" ] && [ -z "$__d" ]; then warn "пустой ответ, повтори"; continue; fi
    if [ -n "$__f" ] && ! "$__f" "$__v"; then continue; fi
    printf -v "$__n" '%s' "$__v"; return 0
  done
}
ask_opt(){
  local __n="$1" __q="$2" __f="${3:-}" __v
  [ -n "${!__n:-}" ] && return 0
  { [ "$YES" = 1 ] || [ -z "$TTY_IN" ]; } && return 0
  while :; do
    _read __v "  ${A}?${Z} ${__q} ${M}[Enter — пропустить]${Z}: "
    __v="$(printf '%s' "$__v" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    [ -z "$__v" ] && return 0
    if [ -n "$__f" ] && ! "$__f" "$__v"; then continue; fi
    printf -v "$__n" '%s' "$__v"; return 0
  done
}
yesno(){  # yesno "вопрос" [Y|N]
  local d="${2:-N}" v
  if [ "$YES" = 1 ] || [ -z "$TTY_IN" ]; then [ "$d" = Y ]; return; fi
  _read v "  ${A}?${Z} $1 ${M}[$([ "$d" = Y ] && echo 'Д/н' || echo 'д/Н')]${Z} "
  v="${v:-$d}"
  case "$v" in [YyДд]*|yes|да) return 0 ;; *) return 1 ;; esac
}
choose(){
  local __n="$1" __q="$2" __d="$3"; shift 3
  local __i=0 __o __k __l __h __v __di=1
  [ -n "${!__n:-}" ] && return 0
  if [ "$YES" = 1 ] || [ -z "$TTY_IN" ]; then printf -v "$__n" '%s' "$__d"; return 0; fi
  printf '\n  %s?%s %s%s%s\n' "$A" "$Z" "$B" "$__q" "$Z"
  for __o in "$@"; do
    __i=$((__i+1)); IFS='|' read -r __k __l __h <<<"$__o"
    [ "$__k" = "$__d" ] && __di=$__i
    printf '    %s%s%s  %s' "$A2$B" "$__i" "$Z" "$__l"
    [ "$__k" = "$__d" ] && printf ' %s(по умолчанию)%s' "$M" "$Z"
    printf '\n'
    [ -n "${__h:-}" ] && printf '       %s%s%s\n' "$M" "$__h" "$Z"
  done
  while :; do
    _read __v "  ${A}›${Z} номер ${M}[${__di}]${Z}: "; __v="${__v:-$__di}"
    if [[ "$__v" =~ ^[0-9]+$ ]] && [ "$__v" -ge 1 ] && [ "$__v" -le "$#" ]; then
      __o="${!__v}"; printf -v "$__n" '%s' "${__o%%|*}"; return 0
    fi
    warn "введи номер от 1 до $#"
  done
}

MANUAL_ON_ROLLBACK=""   # функция CDN-скрипта, которую звать после отката файлов (перезапуск служб)
die(){
  spin_stop
  printf '\n  %s %s\n' "$(badge 'СТОП' e)" "$1" >&2
  [ -n "${2:-}" ] && printf '    %s%s%s\n' "$M" "$2" "$Z" >&2
  logf "[DIE] $1 ${2:-}"
  if [ "$TXN" = 1 ]; then
    printf '\n' >&2; warn "откатываю то, что успел поменять" >&2
    bk_restore "$BK_DIR" >&2 && mv -f "$BK_DIR" "${BK_DIR}.undone" 2>/dev/null
    [ -n "$MANUAL_ON_ROLLBACK" ] && "$MANUAL_ON_ROLLBACK" >&2
    TXN=0
  fi
  [ "$LOG" != /dev/null ] && printf '    %sжурнал: %s%s\n' "$M" "$LOG" "$Z" >&2
  printf '\n' >&2
  MANUAL_ERR="$1"; MANUAL_FIX="${2:-}"
  declare -F manual_result >/dev/null && manual_result 1
  exit 1
}
on_int(){
  spin_stop; printf '\n'
  bad "прервано"
  if [ "$TXN" = 1 ]; then
    warn "откатываю незавершённую установку"
    bk_restore "$BK_DIR" && mv -f "$BK_DIR" "${BK_DIR}.undone" 2>/dev/null
    [ -n "$MANUAL_ON_ROLLBACK" ] && "$MANUAL_ON_ROLLBACK"; TXN=0
  fi
  MANUAL_ERR="прервано"; declare -F manual_result >/dev/null && manual_result 130
  exit 130
}
trap on_int INT TERM HUP
trap 'declare -F _stty_restore >/dev/null && _stty_restore; tput cnorm 2>/dev/null; printf "%s" "$Z"' EXIT

txn_begin(){
  [ "$DRY" = 1 ] && return 0
  BK_DIR="$MANUAL_BK_ROOT/$CDN_SLUG/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$BK_DIR" && : >"$BK_DIR/MANIFEST"
  TXN=1; logf "txn: $BK_DIR"
}
txn_commit(){ TXN=0; }
bk(){  # bk /путь …  — запомнить состояние файла до правки (один раз за запуск)
  local f
  [ -n "$BK_DIR" ] || return 0
  for f in "$@"; do
    grep -qxF "F $f" "$BK_DIR/MANIFEST" 2>/dev/null && continue
    grep -qxF "N $f" "$BK_DIR/MANIFEST" 2>/dev/null && continue
    if [ -e "$f" ] || [ -L "$f" ]; then
      mkdir -p "$BK_DIR/files$(dirname "$f")"
      cp -a "$f" "$BK_DIR/files$f" 2>/dev/null && printf 'F %s\n' "$f" >>"$BK_DIR/MANIFEST"
    else
      printf 'N %s\n' "$f" >>"$BK_DIR/MANIFEST"
    fi
  done
}
bk_restore(){
  local d="${1:-}" t f n=0
  [ -n "$d" ] && [ -f "$d/MANIFEST" ] || { warn "копии нет — откатывать нечего"; return 1; }
  while read -r t f; do
    [ -n "$f" ] || continue
    case "$t" in
      F) mkdir -p "$(dirname "$f")"; rm -rf "$f" 2>/dev/null; cp -a "$d/files$f" "$f" && n=$((n+1)) ;;
      N) rm -rf "$f" 2>/dev/null && n=$((n+1)) ;;
    esac
  done < <(tac "$d/MANIFEST" 2>/dev/null || cat "$d/MANIFEST")
  ok "вернул файлов: $n ${M}(копия: $d)${Z}"
}
bk_all(){
  local d
  for d in "$MANUAL_BK_ROOT/$CDN_SLUG"/*/; do
    [ -d "$d" ] || continue
    d="${d%/}"
    case "$d" in *.undone) continue ;; esac
    printf '%s\n' "$d"
  done | sort -r
}
bk_last(){ bk_all | head -1; }
undo_all(){
  local list d n=0 f=0
  list="$(bk_all)"
  [ -n "$list" ] || { warn "копий нет — этот установщик здесь ничего не менял"; return 1; }
  n=$(printf '%s\n' "$list" | wc -l | tr -d ' ')
  for d in $list; do f=$(( f + $(wc -l <"$d/MANIFEST" 2>/dev/null || echo 0) )); done
  card "Откат"
  crow "запусков" "${n}  ${M}(самый ранний: $(basename "$(printf '%s\n' "$list" | tail -1)"))${Z}"
  crow "файлов" "${f}"
  cnote "вернётся всё, как было до первого запуска установщика"
  cnote "сертификаты в /etc/letsencrypt остаются: у Let's Encrypt лимит на повторный выпуск"
  cend
  dry "вернул бы ${f} файлов из ${n} копий" && return 1
  yesno "откатить?" "$([ "$YES" = 1 ] && echo Y || echo N)" || return 1
  for d in $list; do
    bk_restore "$d" >/dev/null && mv -f "$d" "${d}.undone"
  done
  ok "вернул ${f} файлов из ${n} копий"
  return 0
}

state_file(){ printf '%s/%s.env' "$MANUAL_HOME" "$CDN_SLUG"; }
state_save(){  # state_save КЛЮЧ …  — сохраняет значения переменных
  local k f; f="$(state_file)"
  [ "$DRY" = 1 ] && return 0
  mkdir -p "$MANUAL_HOME"; chmod 700 "$MANUAL_HOME" 2>/dev/null
  { printf '# Manual · %s · %s\n' "$CDN_NAME" "$(date '+%F %T')"
    for k in "$@"; do printf '%s=%q\n' "$k" "${!k:-}"; done; } >"$f.tmp" && mv -f "$f.tmp" "$f"
  chmod 600 "$f" 2>/dev/null
}
STATE_LOADED=" "; STATE_DOMAIN=""; STATE_OLD_DOMAIN=""
state_load(){  # подтягивает сохранённое, не перебивая заданное флагами
  local f k v; f="$(state_file)"
  [ -f "$f" ] || return 1
  while IFS='=' read -r k v; do
    case "$k" in ''|\#*) continue ;; esac
    [[ "$k" =~ ^[A-Z_][A-Z0-9_]*$ ]] || continue
    if [ "$k" = DOMAIN ]; then eval "STATE_DOMAIN=$v" 2>/dev/null || true; fi
    [ -n "${!k:-}" ] && continue
    eval "v=$v" 2>/dev/null || continue
    printf -v "$k" '%s' "$v"; STATE_LOADED="${STATE_LOADED}${k} "
  done <"$f"
  return 0
}
state_domain_check(){
  [ -n "$STATE_DOMAIN" ] && [ -n "$DOMAIN" ] && [ "$STATE_DOMAIN" != "$DOMAIN" ] || return 0
  local k dropped=""
  for k in CDN_DOMAIN CUSTOM_DOMAIN CERT_FILE KEY_FILE; do
    case "$STATE_LOADED" in *" $k "*) [ -n "${!k:-}" ] && dropped=1; printf -v "$k" '%s' "" ;; esac
  done
  [ -n "$dropped" ] && info "домен origin сменился (${STATE_DOMAIN} → ${DOMAIN}) — домены раздачи из прошлой установки не беру"
  STATE_OLD_DOMAIN="$STATE_DOMAIN"; STATE_DOMAIN="$DOMAIN"
  return 0
}

LOGO_BIG=(
'                                                                                           '
'    ______  _______          ____  _____   ______    ____   ____        ____    ____       '
'   |      \/       \    ____|\   \|\    \ |\     \  |    | |    |  ____|\   \  |    |      '
'  /          /\     \  /    /\    \\\    \\| \     \ |    | |    | /    /\    \ |    |      '
' /     /\   / /\     ||    |  |    |\\|    \  \     ||    | |    ||    |  |    ||    |      '
'/     /\ \\\_/ / /    /||    |\__|    | |     \  |    ||    | |    ||    |\__|    ||    |  ____'
'|     |  \\|_|/ /    / ||    .--.    | |      \ |    ||    | |    ||    .--.    ||    | |    |'
'|     |       |    |  ||    |  |    | |    |\ \\|    ||    | |    ||    |  |    ||    | |    |'
'|\\____       |\___|  /|\___|  |\___| |____||\\____/||\\___\_|____||_____|  |____||____|/____/'
'\| |    |      |    | / |    |  |    | |    |/ \\|   ||| |    |    ||    |  |    ||    |     ||'
' \|____|      |____|/  |____|  |____|  |____| |____|   |____|/ \\|____|____||____|  |____||____|/'
'   \(          )/       \(      )/     \(       )/      \(   )/    \(      )/    \(    )/  '
'    '\''          '\''         '\''      '\''       '\''        '\''   '\''      '\''      '\''      '\''    '\''   '
)

_grad_line(){
  local s="$1" n i ch r g b t out=""
  n=${#s}
  if [ "$MANUAL_LVL" != rgb ]; then printf '%s%s%s' "$A" "$s" "$Z"; return; fi
  for ((i=0; i<n; i++)); do
    ch="${s:i:1}"
    if [ "$ch" = " " ]; then out="${out} "; continue; fi
    t=$(( i * 1000 / (n>1 ? n-1 : 1) ))
    if [ "$t" -le 500 ]; then  # голубой → лаванда
      r=$(( 88 + (167-88)*t/500 )); g=$(( 196 + (139-196)*t/500 )); b=$(( 255 + (250-255)*t/500 ))
    else                       # лаванда → розовый
      t=$(( t - 500 )); r=$(( 167 + (244-167)*t/500 )); g=$(( 139 + (114-139)*t/500 )); b=$(( 250 + (182-250)*t/500 ))
    fi
    out="${out}"$'\e[38;2;'"${r};${g};${b}m${ch}"
  done
  printf '%s%s' "$out" "$Z"
}

_pause(){ [ "$ANIM" = 1 ] && sleep "${1:-0.04}"; return 0; }

logo(){
  LOGO_TILE=1
  printf '\n'
  local i
  for i in "${!LOGO_BIG[@]}"; do
    printf '  %s\n' "$(_grad_line "${LOGO_BIG[i]}")"
    _pause 0.03
  done
}

cdn_tag(){
  if [ -n "$BGA" ] && [ -n "${CDN_RGB:-}" ]; then
    local r g b fr=11 fg=13 fb=18
    read -r r g b <<<"$CDN_RGB"
    [ -n "${CDN_FG:-}" ] && read -r fr fg fb <<<"$CDN_FG"
    printf '%s%s%s %s %s' "$(bgrgb "$r" "$g" "$b")" "$(rgb "$fr" "$fg" "$fb")" "$B" "$CDN_NAME" "$Z"
  else
    badge "$CDN_NAME"
  fi
}

chain_draw(){
  local i n=${#CHAIN[@]} top="" bot="" node lbl w wn wl
  [ "$n" -gt 0 ] || return 0
  for ((i=0; i<n; i++)); do
    node="${CHAIN[i]%%|*}"; lbl="${CHAIN[i]#*|}"
    [ "$lbl" = "${CHAIN[i]}" ] && lbl=""
    wn=$(vlen "$node"); wl=${#lbl}; w=$(( wn > wl ? wn : wl ))
    if [ "$i" -gt 0 ]; then top="${top}${M} ──▶ ${Z}"; bot="${bot}     "; fi
    top="${top}${A2}${B}${node}${Z}$(rep ' ' $((w - wn)))"
    bot="${bot}${M}${lbl}${Z}$(rep ' ' $((w - wl)))"
  done
  printf '  %s\n' "$top"
  printf '  %s\n' "$bot"
}

srv_probe(){
  SRV_HOST=$(hostname 2>/dev/null || echo '?')
  SRV_OS=$( (. /etc/os-release 2>/dev/null; printf '%s' "${PRETTY_NAME:-Linux}") )
  SRV_OS_ID=$( (. /etc/os-release 2>/dev/null; printf '%s' "${ID:-}") )
  SRV_OS_VER=$( (. /etc/os-release 2>/dev/null; printf '%s' "${VERSION_ID:-}") )
  SRV_KERNEL=$(uname -r 2>/dev/null)
  SRV_VIRT=$(systemd-detect-virt 2>/dev/null || echo '?')
  SRV_CPU=$(nproc 2>/dev/null || echo '?')
  SRV_RAM=$(awk '/MemTotal/{printf "%.1f", $2/1048576}' /proc/meminfo 2>/dev/null)
  SRV_RAM_FREE=$(awk '/MemAvailable/{printf "%.1f", $2/1048576}' /proc/meminfo 2>/dev/null)
  SRV_DISK=$(df -BG / 2>/dev/null | awk 'NR==2{gsub("G","",$4); print $4}')
  SRV_LOAD=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null)
  SRV_STEAL=$(awk '/^cpu /{t=$2+$3+$4+$5+$6+$7+$8+$9; if(t>0) printf "%.1f", $9*100/t}' /proc/stat 2>/dev/null)
  SRV_IP=$(pub_ip4)
  SRV_IP6=$(pub_ip6)
  local tr; tr=$(curl -s --max-time 6 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)
  SRV_CC=$(printf '%s' "$tr" | sed -n 's/^loc=//p'); SRV_COLO=$(printf '%s' "$tr" | sed -n 's/^colo=//p')
  SRV_ORG=$(curl -s --max-time 5 "https://ipinfo.io/${SRV_IP}/org" 2>/dev/null | tr -d '\r' | head -1 | head -c 60)
  case "$SRV_ORG" in *'{'*|*'}'*|*'"'*|*'<'*) SRV_ORG="" ;; esac
  SRV_NGINX=$(nginx -v 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
  SRV_DOCKER=$(docker --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
  SRV_NODE=""; SRV_NODE_NET=""
  if [ -n "$SRV_DOCKER" ] && docker inspect remnanode >/dev/null 2>&1; then
    SRV_NODE=$(docker inspect -f '{{.State.Status}}' remnanode 2>/dev/null)
    SRV_NODE_NET=$(docker inspect -f '{{.HostConfig.NetworkMode}}' remnanode 2>/dev/null)
  fi
  SRV_XUI=""; systemctl is-active --quiet x-ui 2>/dev/null && SRV_XUI=active
  SRV_CORE_PORTS=$(core_ports | tr '\n' ' ' | sed 's/ $//')
  SRV_P80=$(port_owner 80); SRV_P443=$(port_owner 443)
  SRV_NTP=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo '?')
  return 0
}
_flag(){ [ -n "$1" ] && printf '%s%s%s' "$A2" "$2" "$Z" || printf '%s%s%s' "$M" "${3:-нет}" "$Z"; }
passport(){
  card "Сервер"
  crow "имя" "${SRV_HOST}  ${M}·${Z} ${SRV_OS}"
  crow "Linux" "${SRV_KERNEL}  ${M}·${Z} виртуализация ${SRV_VIRT}"
  local ipline="${SRV_IP:-не определился}"
  [ -n "${SRV_CC:-}" ] && ipline="${ipline}  ${M}·${Z} ${SRV_CC}${SRV_COLO:+ (Cloudflare ${SRV_COLO})}"
  crow "адрес" "$ipline"
  [ -n "${SRV_ORG:-}" ] && crow "сеть" "${SRV_ORG}"
  [ -n "${SRV_IP6:-}" ] && crow "IPv6" "${SRV_IP6}"
  crow "ресурсы" "${SRV_CPU} ядер  ${M}·${Z} RAM ${SRV_RAM:-?} ГБ (свободно ${SRV_RAM_FREE:-?})  ${M}·${Z} диск ${SRV_DISK:-?} ГБ своб."
  local st="${SRV_STEAL:-0}"
  if awk -v s="$st" 'BEGIN{exit !(s>=5)}'; then crow "нагрузка" "${SRV_LOAD}  ${W}steal ${st}% — сосед по хосту ест процессор${Z}"
  else crow "нагрузка" "${SRV_LOAD}${st:+  ${M}·${Z} steal ${st}%}"; fi
  crow "nginx" "$(_flag "$SRV_NGINX" "$SRV_NGINX" 'не стоит')"
  crow "docker" "$(_flag "$SRV_DOCKER" "$SRV_DOCKER" 'не стоит')"
  if [ -n "$SRV_NODE" ]; then
    local nn="remnanode ${SRV_NODE}"
    [ "$SRV_NODE_NET" != host ] && nn="${nn}  ${W}сеть ${SRV_NODE_NET}, нужна host${Z}"
    crow "нода" "$nn"
  else crow "нода" "${M}remnanode не найден${Z}"; fi
  [ -n "$SRV_XUI" ] && crow "3x-ui" "${A2}работает${Z}"
  crow "ядро Xray" "$(_flag "$SRV_CORE_PORTS" "слушает ${SRV_CORE_PORTS}" 'не слушает ни одного порта')"
  crow ":80 / :443" "${SRV_P80:-свободен} ${M}/${Z} ${SRV_P443:-свободен}"
  [ "$SRV_NTP" = no ] && [ "$SRV_VIRT" != docker ] && crow "время" "${W}часы не синхронизированы — TLS и сертификаты могут сбоить${Z}"
  cend
}

splash(){
  [ "$QUIET_SPLASH" = 1 ] && return 0
  if [ "$ANIM" = 1 ] && [ "$NO_CLEAR" = 0 ] && [ -t 1 ]; then printf '\e[H\e[2J'; fi
  logo
  printf '\n  %s%s  %s%s%s\n' "$([ "${LOGO_TILE:-1}" = 0 ] && printf '%s ' "$(badge '›_')")" "$(cdn_tag)" "$B" "$CDN_TITLE" "$Z"
  printf '  %s%s%s\n' "$M" "$CDN_SUB" "$Z"; _pause
  printf '\n'; chain_draw; _pause
  printf "\n  %sустановщик v%s\n" "$M" "$MANUAL_VER" "$Z"
}

norm_domain(){
  local d="${1:-}"
  d="$(printf '%s' "$d" | tr 'A-Z' 'a-z' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  d="${d#http://}"; d="${d#https://}"; d="${d%%/*}"; d="${d%%:*}"; d="${d%.}"
  printf '%s' "$d"
}
v_domain(){
  local d; d="$(norm_domain "$1")"
  if [[ "$d" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,62}$ ]] || [[ "$d" =~ ^xn-- ]]; then return 0; fi
  if [[ "$d" =~ [а-яё] ]]; then warn "кириллический домен впиши в punycode (xn--…): так его понимают nginx и certbot"; return 1; fi
  warn "«$1» не похоже на домен (пример: node.example.ru)"; return 1
}
v_email(){ [[ "$1" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] && return 0; warn "это не email"; return 1; }
v_email_le(){
  v_email "$1" || return 1
  case "${1##*@}" in
    example.com|example.org|example.net|*.example|*.test|*.invalid|*.localhost|*.local|localhost)
      warn "Let's Encrypt не примет почту на ${1##*@} — нужна настоящая"; return 1 ;;
  esac
  return 0
}
v_port(){ [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ] && return 0; warn "порт — число от 1 до 65535"; return 1; }
v_path(){ [[ "$1" =~ ^/[A-Za-z0-9._~/-]*$ ]] && return 0; warn "путь начинается с / и состоит из латиницы, цифр, - _ . ~"; return 1; }
v_ip(){ [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && return 0; warn "это не IPv4-адрес"; return 1; }
ver_ge(){ [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ]; }
has(){ command -v "$1" >/dev/null 2>&1; }

need_root(){ [ "$(id -u)" = 0 ] || die "нужен root" "повтори так: sudo bash $(basename "$0") ${MANUAL_ARGS:-}"; }
need_os(){
  [ -d /run/systemd/system ] || die "на сервере нет systemd" "скрипт рассчитан на обычный VPS с Ubuntu или Debian"
  has apt-get || die "нет apt-get: скрипт рассчитан на Ubuntu или Debian" "на других системах ставь по ручному пути мануала"
  local id ver
  id=$( (. /etc/os-release 2>/dev/null; printf '%s' "${ID:-}") ); ver=$( (. /etc/os-release 2>/dev/null; printf '%s' "${VERSION_ID:-}") )
  case "$id" in
    ubuntu) ver_ge "${ver:-0}" 20.04 || warn "Ubuntu ${ver} старая: nginx и certbot там древние, лучше 22.04 или 24.04" ;;
    debian) ver_ge "${ver:-0}" 11 || warn "Debian ${ver} старый: лучше 12" ;;
    *) warn "система ${id:-неизвестна}: проверено на Ubuntu и Debian, остальное на твой риск" ;;
  esac
}
need_space(){
  local free; free=$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}')
  [ -n "$free" ] && [ "$free" -lt 400 ] && die "на диске свободно ${free} МБ" "освободи хотя бы 500 МБ: journalctl --vacuum-size=100M, docker system prune"
  return 0
}

APT_UPDATED=0
_apt(){
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1 \
    timeout 900 apt-get -o DPkg::Lock::Timeout=300 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold -y -q "$@"
}
_apt_install(){
  local miss=() p
  for p in "$@"; do dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || miss+=("$p"); done
  [ "${#miss[@]}" = 0 ] && return 0
  if [ "$APT_UPDATED" = 0 ]; then _apt update || true; APT_UPDATED=1; fi
  _apt install --no-install-recommends "${miss[@]}" && return 0
  if [ ! -e "${MANUAL_IF_INET6:-/proc/net/if_inet6}" ] && [ -f /etc/nginx/sites-available/default ]; then
    sed -i '/listen[[:space:]]*\[::\]/d' /etc/nginx/sites-available/default
  fi
  dpkg --configure -a || true
  _apt -f install || true
  _apt install --no-install-recommends "${miss[@]}"
}
pkgs(){  # pkgs "зачем" пакет…
  local msg="$1"; shift
  local miss=() p
  for p in "$@"; do dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || miss+=("$p"); done
  if [ "${#miss[@]}" = 0 ]; then ok "пакеты на месте: $*"; return 0; fi
  run "ставлю ${msg}: ${miss[*]}" _apt_install "${miss[@]}"
}

pub_ip4(){
  local ip u
  for u in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip https://ip.sb; do
    ip=$(curl -4 -s --max-time 5 "$u" 2>/dev/null | tr -d '[:space:]')
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && { printf '%s' "$ip"; return 0; }
  done
  ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}'
}
pub_ip6(){
  ip -6 addr show scope global 2>/dev/null | awk '/inet6/{print $2}' | cut -d/ -f1 | grep -v '^f[cd]' | head -1
}
my_addrs(){ { ip -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1; printf '%s\n' "${SRV_IP:-}"; } | sort -u | grep -v '^$'; }

need_dig(){ has dig && return 0; [ "$DRY" = 1 ] && return 1; RUN_ALWAYS=1 run "ставлю dig для проверок DNS" _apt_install dnsutils >/dev/null 2>&1 || true; has dig; }
dns_q(){
  local t="$1" n="$2" r="${3:-}"
  if has dig; then
    if [ -n "$r" ]; then dig +short +time=3 +tries=1 "@$r" "$n" "$t" 2>/dev/null
    else dig +short +time=3 +tries=1 "$n" "$t" 2>/dev/null; fi
    return 0
  fi
  case "$t" in
    A) getent ahostsv4 "$n" 2>/dev/null | awk '{print $1}' | sort -u ;;
    AAAA) getent ahostsv6 "$n" 2>/dev/null | awk '{print $1}' | grep ':' | sort -u ;;
    *) return 1 ;;
  esac
}
dns_a(){
  { dns_q A "$1" "${2:-}"; [ -z "${2:-}" ] && getent ahostsv4 "$1" 2>/dev/null | awk '{print $1}'; } | grep -E '^[0-9.]+$' | sort -u
}
dns_aaaa(){ dns_q AAAA "$1" "${2:-}" | grep ':'; }
dns_cname_chain(){ dns_q CNAME "$1" "${2:-}" 2>/dev/null; has dig && dig +short "$1" 2>/dev/null | grep -E '\.$' ; }

dns_points_here(){
  local d="$1" a6 a4 x mine wrong=0 pub4="" pub1=""
  mine="$(my_addrs)"
  a4="$(dns_a "$d")"
  pub1="$(dns_a "$d" 1.1.1.1 2>/dev/null)"; pub4="$(dns_a "$d" 77.88.8.8 2>/dev/null)"
  a6="$(dns_aaaa "$d")"
  if [ -z "$a4" ] && [ -z "$pub1" ]; then
    bad "${d} не резолвится"; sub "создай A-запись ${d} → ${SRV_IP:-IP этого сервера} и подожди пару минут"; return 1
  fi
  for x in $a4 $pub1; do
    grep -qxF "$x" <<<"$mine" || { bad "${d} → ${x}, а этот сервер — ${SRV_IP:-?}"; wrong=1; }
  done
  [ "$wrong" = 1 ] && { sub "исправь A-запись на ${SRV_IP:-этот IP}; если домен за Cloudflare — выключи оранжевое облако (DNS only)"; return 1; }
  if [ -n "$pub1" ] && [ -n "$pub4" ] && [ "$(printf '%s\n' $pub1 | sort | head -1)" != "$(printf '%s\n' $pub4 | sort | head -1)" ]; then
    warn "Cloudflare DNS и Яндекс DNS отвечают по-разному: запись ещё расходится, подожди"
  fi
  for x in $a6; do
    if ! grep -qxF "$x" <<<"$mine"; then
      bad "у ${d} есть AAAA ${x}, а на сервере такого IPv6 нет"
      sub "Let's Encrypt проверяет по IPv6 первым и упадёт. Удали AAAA-запись или поставь правильный адрес"
      return 1
    fi
  done
  return 0
}

port_owner(){
  ss -H -ltnp "sport = :$1" 2>/dev/null | grep -v '127\.0\.0\.\|\[::1\]' | grep -oE 'users:\(\("[^"]+' | head -1 | sed 's/users:(("//'
}
port_any_owner(){ ss -H -ltnp "sport = :$1" 2>/dev/null | grep -oE 'users:\(\("[^"]+' | head -1 | sed 's/users:(("//'; }
port_free(){ [ -z "$(port_any_owner "$1")" ] && ! ss -H -ltn "sport = :$1" 2>/dev/null | grep -q .; }
core_ports(){
  ss -H -ltnp 2>/dev/null | grep -E '"(rw-core|xray|xray-linux[^"]*)"' | awk '{print $4}' | sed 's/.*://' | sort -un
}
core_ports_lo(){
  ss -H -ltnp 2>/dev/null | grep -E '"(rw-core|xray|xray-linux[^"]*)"' | awk '{print $4}' | grep -E '^(127\.0\.0\.1|\[::1\]):' | sed 's/.*://' | sort -un
}

xhttp_ports_lo(){
  live_xhttp 2>/dev/null | awk -F'|' '$2=="127.0.0.1" || $2=="localhost" || $2=="::1" {print $3}' | sort -un
}
tunnel_port_guess(){
  local p; p="$(xhttp_ports_lo | head -1)"
  [ -n "$p" ] && { printf '%s' "$p"; return 0; }
  p="$(core_ports_lo | grep -vxE '2222|53|6100[0-9]|10085|62789' )"
  [ "$(printf '%s\n' "$p" | grep -c .)" = 1 ] && printf '%s' "$p"
  return 0
}

core_bind_fail(){
  has docker || return 1
  local p
  p="$( { docker logs --since 30m remnanode 2>&1
          docker exec remnanode sh -c 'tail -n 40 /var/log/supervisor/xray.out.log /var/log/supervisor/xray.err.log 2>/dev/null' 2>/dev/null
        } | tr -d '\000' | grep -aoE 'failed to listen TCP on [0-9]+' | tail -1 | grep -oE '[0-9]+$')"
  case "$p" in 80|443|"${NODE_PORT:-2222}") printf '%s' "$p" ;; *) return 1 ;; esac
}
node_stopped_by_panel(){
  has docker || return 1
  local last
  last="$(docker logs --since 72h remnanode 2>&1 | grep -aE 'requested to stop Xray|is up and running' | tail -1)"
  grep -q 'requested to stop Xray' <<<"$last"
}
live_config(){
  local pid args a sock path
  pid="$(pgrep -x rw-core 2>/dev/null | head -1)"
  [ -n "$pid" ] || pid="$(pgrep -x xray 2>/dev/null | head -1)"
  [ -n "$pid" ] || return 1
  args="$(tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null)"
  a="$(grep -m1 '^@rwint' <<<"$args")"
  if [ -n "$a" ]; then
    sock="${a%%:*}"; sock="${sock#@}"; path="${a#*:}"
    curl -s --max-time 10 --abstract-unix-socket "$sock" "http://localhost$path" 2>/dev/null; return
  fi
  a="$(grep -m1 '^http+unix://' <<<"$args")"
  [ -n "$a" ] || return 1
  a="${a#http+unix://}"; sock="${a%%.sock*}.sock"; path="${a#"$sock"}"
  curl -s --max-time 10 --unix-socket "/proc/$pid/root$sock" "http://localhost$path" 2>/dev/null
}
live_xhttp(){
  has python3 || return 2
  live_config | python3 -c '
import json,sys
try: c=json.load(sys.stdin)
except Exception: sys.exit(2)
for i in c.get("inbounds",[]):
    ss=i.get("streamSettings") or {}
    if (ss.get("network") or "") not in ("xhttp","splithttp"): continue
    x=ss.get("xhttpSettings") or ss.get("splithttpSettings") or {}
    ex=x.get("extra") or {}
    g=lambda k,d="": x.get(k, ex.get(k, d))
    print("|".join(str(v) for v in [i.get("tag",""), i.get("listen","0.0.0.0"), i.get("port",""),
        g("path","/"), g("mode","auto"), ss.get("security","none"), g("uplinkHTTPMethod","POST"),
        g("xPaddingBytes",""), g("xPaddingHeader","")]))
' 2>/dev/null
}

fw_open(){  # fw_open 80 443 …
  local p opened=""
  dry "открыл бы в файрволе: $*" && return 0
  if has ufw && ufw status 2>/dev/null | grep -qi 'status: active'; then
    for p in "$@"; do ufw allow "${p}/tcp" >/dev/null 2>&1 && opened="${opened} ${p}"; done
    [ -n "$opened" ] && ok "ufw: открыл${opened}"
  fi
  if has firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
    for p in "$@"; do firewall-cmd --permanent --add-port="${p}/tcp" >/dev/null 2>&1; done
    firewall-cmd --reload >/dev/null 2>&1 && ok "firewalld: открыл $*"
  fi
  if has iptables && iptables -S INPUT 2>/dev/null | grep -q '^-P INPUT DROP'; then
    for p in "$@"; do iptables -C INPUT -p tcp --dport "$p" -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp --dport "$p" -j ACCEPT 2>/dev/null; done
    warn "iptables с политикой DROP: открыл $* до перезагрузки — сохрани правила своим способом (netfilter-persistent save)"
  fi
  return 0
}

_docker_install(){
  curl -fsSL --max-time 60 https://get.docker.com -o /tmp/get-docker.sh && timeout 900 sh /tmp/get-docker.sh && return 0
  _apt_install docker.io docker-compose-v2 || _apt_install docker.io docker-compose-plugin
}
docker_ready(){
  dry "поставил бы Docker, если его нет" && return 0
  if ! has docker; then run "ставлю Docker" _docker_install || die "Docker не поставился" "попробуй вручную: curl -fsSL https://get.docker.com | sh"; fi
  systemctl enable --now docker >/dev/null 2>&1 || true
  docker compose version >/dev/null 2>&1 || run "ставлю docker compose" _apt_install docker-compose-plugin || true
  docker compose version >/dev/null 2>&1 || die "нет docker compose" "поставь пакет docker-compose-plugin"
}
parse_secret(){
  local k="$1"
  k="$(printf '%s' "$k" | tr -d '\r' | grep -oE 'eyJ[A-Za-z0-9_=+/.-]{40,}' | head -1)"
  printf '%s' "$k"
}
v_secret(){ [ -n "$(parse_secret "$1")" ] && return 0; warn "не вижу ключа: он длинный и начинается с eyJ (панель → Ноды → Создать → docker-compose.yml)"; return 1; }
node_write(){  # node_write SECRET NODE_PORT
  dry "записал бы /opt/remnanode/.env и docker-compose.yml" && return 0
  mkdir -p /opt/remnanode
  bk /opt/remnanode/.env /opt/remnanode/docker-compose.yml
  ( umask 077; printf 'NODE_PORT=%s\nSECRET_KEY=%s\n' "$2" "$1" >/opt/remnanode/.env )
  cat >/opt/remnanode/docker-compose.yml <<YML
services:
  remnanode:
    container_name: remnanode
    hostname: remnanode
    image: $(node_image)
    restart: always
    network_mode: host
    env_file:
      - .env
    ulimits:
      nofile:
        soft: 1048576
        hard: 1048576
    logging:
      driver: json-file
      options:
        max-size: "20m"
        max-file: "3"
YML
}
node_up(){
  cd /opt/remnanode || return 1
  local i
  for i in 1 2 3; do timeout 600 docker compose pull -q && break; sleep 3; done
  if ! docker image inspect "$(node_image)" >/dev/null 2>&1; then echo "образа $(node_image) нет и скачать не вышло"; return 1; fi
  docker compose up -d --force-recreate
}
node_listening(){ ss -H -ltn "sport = :${1:-2222}" 2>/dev/null | grep -q .; }
node_listening_or_bad(){ node_listening "$1" && return 0; case "$(node_log_state "")" in invalid_json|invalid|missing|port) return 0 ;; esac; return 1; }
node_install(){  # node_install SECRET NODE_PORT
  local key; key="$(parse_secret "$1")"; local np="${2:-2222}"
  [ -n "$key" ] || die "SECRET_KEY пустой" "скопируй его в панели: Ноды → Создать ноду → docker-compose.yml"
  docker_ready
  if docker inspect remnanode >/dev/null 2>&1; then
    local net; net=$(docker inspect -f '{{.HostConfig.NetworkMode}}' remnanode 2>/dev/null)
    [ "$net" = host ] || warn "старый remnanode был в сети ${net}: пересоздаю с network_mode: host"
  fi
  node_write "$key" "$np"
  dry "поднял бы remnanode на :${np}" && return 0
  run "поднимаю remnanode (скачиваю образ)" node_up || die "remnanode не поднялся" "смотри: cd /opt/remnanode && docker compose logs --tail 50"
  if wait_for "жду, пока нода откроет :${np}" 40 node_listening_or_bad "$np" && node_listening "$np"; then ok "remnanode слушает :${np} — теперь панель сможет подключиться"
  elif [ "$(node_log_state "")" != quiet ]; then :
  else warn "нода не открыла :${np} за 40 секунд"; sub "смотри: docker logs remnanode --tail 50"; fi
  fw_open "$np"
}

SYSCTL_FILE=/etc/sysctl.d/99-manual-cdn.conf
tune_write(){
  cat >"$SYSCTL_FILE" <<'EOF'
# Manual · origin за CDN (XHTTP packet-up)
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.ipv4.tcp_rmem = 4096 1048576 16777216
net.ipv4.tcp_wmem = 4096 1048576 16777216
net.core.netdev_max_backlog = 16384
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 16384
net.ipv4.ip_local_port_range = 10240 60999
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_max_tw_buckets = 1048576
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 16384
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
EOF
  [ -e /proc/sys/net/netfilter/nf_conntrack_max ] && printf 'net.netfilter.nf_conntrack_max = 262144\n' >>"$SYSCTL_FILE"
  case "${PORT:-}" in ''|*[!0-9]*) ;; *) [ "$PORT" -ge 10240 ] && [ "$PORT" -le 60999 ] && printf 'net.ipv4.ip_local_reserved_ports = %s\n' "$PORT" >>"$SYSCTL_FILE" ;; esac
  modprobe tcp_bbr 2>/dev/null || true
  sysctl -p "$SYSCTL_FILE" || true
}
do_tune(){
  dry "записал бы ${SYSCTL_FILE} (BBR, буферы, бэклоги)" && return 0
  bk "$SYSCTL_FILE"
  run "сетевой стек: BBR, буферы 16 МБ, бэклоги, порты" tune_write
  local cc; cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '?')
  if [ "$cc" = bbr ]; then ok "BBR включён"; else warn "BBR не включился (ядро без tcp_bbr, так бывает на OpenVZ/LXC), сейчас ${cc}"; fi
  case "$SRV_VIRT" in lxc|openvz) warn "контейнерная виртуализация ${SRV_VIRT}: часть параметров ядра хостер не даёт менять";; esac
}

NODE_VER=""; NODE_TAG=""; NODE_PICKED=""; NODE_IMAGE="${NODE_IMAGE:-}"; CDN_XRAY_MIN="${CDN_XRAY_MIN:-}"; NODE_TAGS=""
NODE_TAGS_BAKED="3.4.1 3.4.0 3.3.2 3.3.1 3.3.0 3.2.2 3.2.1 3.2.0 3.1.1 3.1.0 3.0.0 2.8.0 2.7.0 2.6.1 2.6.0 2.5.5 2.5.4 2.5.3 2.5.2 2.5.1 2.5.0 2.3.2 2.3.1 2.3.0 2.2.3 2.2.2 2.2.1 2.2.0 2.1.7 2.1.6 2.1.5 2.1.4 2.1.3 2.1.2 2.1.1 2.1.0 2.0.0"
node_image(){ if [ -n "${NODE_IMAGE:-}" ]; then printf '%s' "$NODE_IMAGE"; else printf 'remnawave/node:%s' "${NODE_TAG:-latest}"; fi; }
node_tags(){
  [ -n "$NODE_TAGS" ] && { printf '%s\n' $NODE_TAGS; return 0; }
  local t=""
  has python3 && t="$(curl -fsS --max-time 8 'https://hub.docker.com/v2/repositories/remnawave/node/tags?page_size=100' 2>/dev/null \
    | python3 -c 'import json,sys
for r in json.load(sys.stdin).get("results",[]): print(r["name"])' 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | tr '\n' ' ')"
  NODE_TAGS="${t:-$NODE_TAGS_BAKED}"
  printf '%s\n' $NODE_TAGS
}
node_tag_xray(){
  case "$1" in
    latest|3.*) echo 26.7.28 ;; 2.8.*) echo 26.6.27 ;; 2.7.*) echo 26.3.27 ;; 2.6.*) echo 26.2.6 ;;
    2.5.*|2.4.*|2.3.*) echo 25.12.8 ;; 2.1.*) echo 25.9.11 ;; 2.0.*) echo 25.6.8 ;; *) echo "" ;;
  esac
}
v_node_ver(){
  case "${1#v}" in
    latest|2|3|[23].[0-9]|[23].[0-9][0-9]|[23].[0-9]*.[0-9]*) return 0 ;;
    1|1.*) warn "панель 1.x устарела: её нода устроена по-другому — обнови панель до 2.x или 3.x"; return 1 ;;
  esac
  warn "версия вида 3.4.4, 2.7 или просто 3 / 2"; return 1
}
node_resolve(){
  local v="${1#v}" tags mm best="" t
  case "$v" in ''|latest|3) NODE_TAG=latest; return 0 ;; esac
  tags="$(node_tags)"
  if grep -qx "$v" <<<"$tags"; then NODE_TAG="$v"; return 0; fi
  mm="$(cut -d. -f1-2 <<<"$v")"
  best="$(grep -E "^${mm//./\\.}\." <<<"$tags" | sort -V | tail -1)"
  if [ -z "$best" ]; then
    best="$(for t in $(grep -E "^${v%%.*}\." <<<"$tags"); do ver_ge "$v" "$t" && echo "$t"; done | sort -V | tail -1)"
  fi
  [ -n "$best" ] || return 1
  NODE_TAG="$best"
}
node_pick_version(){
  local cur="" def=3 xv branch
  if [ -n "${NODE_IMAGE:-}" ]; then NODE_TAG="${NODE_IMAGE##*:}"; info "образ ноды задан: ${NODE_IMAGE}"; return 0; fi
  if [ -z "$NODE_VER" ] && has docker && docker inspect remnanode >/dev/null 2>&1; then
    cur="$(docker inspect -f '{{.Config.Image}}' remnanode 2>/dev/null)"; cur="${cur##*:}"
    case "$cur" in ''|latest|remnawave/node) ;; *) v_node_ver "$cur" >/dev/null 2>&1 && def="$cur" ;; esac
  fi
  ask NODE_VER "версия панели (слева внизу в панели: 3.4.4, 2.7.4…)" "$def" v_node_ver
  node_resolve "$NODE_VER" || die "не нашёл образ ноды под панель ${NODE_VER}" "задай точный тег: --node-image=remnawave/node:<версия>"
  branch="${NODE_VER#v}"; branch="${branch%%.*}"; [ "$branch" = latest ] && branch=3
  xv="$(node_tag_xray "$NODE_TAG")"
  NODE_PICKED="панель ${branch}.x${xv:+ · Xray ${xv}}"
  ok "нода $(val "$(node_image)") — для панели ${branch}.x${xv:+, ядро Xray ${xv}}"
  [ -n "$CDN_XRAY_MIN" ] && [ -n "$xv" ] && ! ver_ge "$xv" "$CDN_XRAY_MIN" || return 0
  card "Ядро этой ноды не потянет схему ${CDN_NAME}" "$W"
  cline "схеме нужен Xray ${B}${CDN_XRAY_MIN}+${Z}, а в $(val "$(node_image)") — ${xv}"
  local fit="" t
  for t in 2.0.0 2.1.7 2.3.2 2.5.5 2.6.1 2.7.0 2.8.0; do ver_ge "$(node_tag_xray "$t")" "$CDN_XRAY_MIN" && { fit="${t%.*}"; break; }; done
  if [ "$branch" = 2 ] && [ -n "$fit" ]; then
    cline "в ветке 2.x подходит нода ${fit}+: обнови панель до ${fit} или выше"
    cline "(внутри 2.x без ломки) и запусти с ${B}--node-version=<версия панели>${Z}"
  else
    cline "ни одна нода 2.x такого ядра не содержит — нужна панель 3.x"
  fi
  case "${NODE_VER#v}" in 2.8|2.8.*)
    cline "панель 2.8 работает и с нодой 3.x (Xray 26.7.28, проверено на стенде):"
    cline "  ${B}--node-version=3${Z}" ;;
  esac
  cnote "с таким ядром туннель поднимется, но данные через CDN не пойдут"
  cend
  if [ "$YES" != 1 ] && [ -n "$TTY_IN" ] && yesno "всё равно поставить ноду $(node_image)?" N; then return 0; fi
  NODE_STATUS=incompatible_core; NODE_FAILED=1
  info "ноду не ставлю, origin готов. Когда панель подойдёт:"
  cmdl "bash ${CDN_SCRIPT} --node --node-version=<версия панели>"
  return 1
}

NODE_SECRET_FILE=""; NO_NODE=0; PANEL_IP=""; MANUAL_STTY=""; NODE_FAILED=0; NODE_STATUS=""
secret_decode(){
  local k="$1" pad
  k="$(printf '%s' "$k" | tr '_-' '/+')"
  pad=$(( (4 - ${#k} % 4) % 4 )); k="${k}$(rep '=' "$pad")"
  printf '%s' "$k" | base64 -d 2>/dev/null | tr -d '\000'
}
secret_check(){
  local k="$1" j
  j="$(secret_decode "$k")"
  if [ -z "$j" ]; then bad "ключ не раскодировался — скопирован с лишними символами или не целиком"; return 1; fi
  case "$j" in *'}'|*'}'$'\n') ;; *) bad "ключ обрезан: скопируй строку SECRET_KEY целиком, до последнего символа"; return 1 ;; esac
  if ! grep -qiE 'certpem|jwtpublickey|cacert' <<<"$j"; then bad "это не ключ ноды Remnawave (внутри нет сертификатов панели)"; return 1; fi
  secret_deep_check "$j"
}
secret_deep_check(){
  has python3 && has openssl || return 0
  local d rc; d="$(mktemp -d /tmp/manualkey.XXXXXX)" || return 0
  printf '%s' "$1" | python3 -c '
import json,sys,os
d=sys.argv[1]
try: j=json.load(sys.stdin)
except Exception: sys.exit(3)
m={"caCertPem":"ca.pem","nodeCertPem":"node.pem","nodeKeyPem":"key.pem","jwtPublicKey":"jwt.pem"}
for k,f in m.items():
    v=j.get(k)
    if not isinstance(v,str) or "-----BEGIN" not in v: sys.exit(4)
    open(os.path.join(d,f),"w").write(v if v.endswith("\n") else v+"\n")
' "$d" 2>/dev/null; rc=$?
  if [ "$rc" = 0 ]; then
    if ! openssl x509 -noout -in "$d/ca.pem" 2>/dev/null || ! openssl x509 -noout -in "$d/node.pem" 2>/dev/null || ! openssl pkey -noout -in "$d/key.pem" 2>/dev/null \
       || ! openssl pkey -pubin -noout -in "$d/jwt.pem" 2>/dev/null; then rc=5
    elif ! openssl verify -CAfile "$d/ca.pem" "$d/node.pem" >/dev/null 2>&1; then rc=6
    elif ! cert_pair_ok "$d/node.pem" "$d/key.pem"; then rc=7; fi
  fi
  rm -rf "$d"
  case "$rc" in
    0) return 0 ;;
    3) bad "ключ испорчен: внутри битый JSON — скопируй SECRET_KEY заново целиком" ;;
    4) bad "в ключе нет сертификатов ноды — это не SECRET_KEY из панели" ;;
    5|6|7) bad "ключ испорчен при копировании (сертификаты внутри не сходятся) — возьми его заново из панели" ;;
  esac
  return 1
}
_stty_restore(){ [ -n "$MANUAL_STTY" ] && [ -n "$TTY_IN" ] && stty "$MANUAL_STTY" <"$TTY_IN" 2>/dev/null; MANUAL_STTY=""; return 0; }
read_secret(){
  local line all key
  [ -n "$TTY_IN" ] || return 1
  while :; do
    printf '  %s?%s вставь SECRET_KEY %s(строку или весь docker-compose.yml)%s и нажми Enter\n' "$A" "$Z" "$M" "$Z"
    printf '  %s  пустой Enter — пропустить, нода поднимется позже командой из подсказки%s\n  %s›%s ' "$M" "$Z" "$A" "$Z"
    MANUAL_STTY="$(stty -g <"$TTY_IN" 2>/dev/null)"
    stty -icanon -echo min 1 time 0 <"$TTY_IN" 2>/dev/null
    IFS= read -r line <"$TTY_IN"; all="$line"
    while IFS= read -r -t 0.4 line <"$TTY_IN"; do all="${all}"$'\n'"${line}"; done
    _stty_restore
    printf '%s(вставлено %s символов)%s\n' "$M" "${#all}" "$Z"
    key="$(parse_secret "$all")"
    if [ -z "$key" ]; then
      [ -z "$(printf '%s' "$all" | tr -d '[:space:]')" ] && return 1
      warn "не вижу ключа: он начинается с eyJ и длинный (несколько тысяч символов)"; continue
    fi
    secret_check "$key" || continue
    NODE_SECRET="$key"; return 0
  done
}
panel_peer(){
  ss -Htn state established "( sport = :${1:-2222} )" 2>/dev/null | awk '{print $4}' \
    | sed -E 's/^\[//; s/\]?:[0-9]+$//; s/^::ffff://' | grep -vE '^(127\.|::1$)' | sort -u | head -1
}
panel_connected(){ [ -n "$(panel_peer "$1")" ]; }
core_listens(){ core_ports_lo | grep -qx "$1"; }
node_log_state(){
  local lg; lg="$(docker logs ${1:+--since "$1"} remnanode 2>&1 | tr -d '\000' | tail -n 300)"
  if grep -qE 'is up and running|Attempt to start XTLS' <<<"$lg"; then echo ok
  elif grep -q 'SECRET_KEY contains invalid JSON' <<<"$lg"; then echo invalid_json
  elif grep -qE 'SECRET_KEY INVALID|payload validation failed|Invalid SECRET_KEY payload' <<<"$lg"; then echo invalid
  elif grep -q 'SECRET_KEY missing' <<<"$lg"; then echo missing
  elif grep -qiE 'EADDRINUSE|address already in use' <<<"$lg"; then echo port
  else echo quiet; fi
}
node_log_panel_ip(){ docker logs ${1:+--since "$1"} remnanode 2>&1 | tr -d '\000' | grep -aoE 'Attempt to start XTLS[^(]*\(IP: [^)]+\)' | tail -1 | sed -E 's/.*IP: (::ffff:)?//; s/\)$//'; }
node_diag(){
  local np="$1" since="${2:-}" st
  st="$(docker inspect -f '{{.State.Status}}, перезапусков {{.RestartCount}}' remnanode 2>/dev/null)"
  card "Нода не подключилась — разбор" "$W"
  crow "контейнер" "${st:-нет}"
  case "$(node_log_state "$since")" in
    invalid_json) cline "${E}✗${Z} ключ битый или обрезан (SECRET_KEY contains invalid JSON)"
                  cline "  скопируй SECRET_KEY заново целиком и запусти: bash ${CDN_SCRIPT} --node" ;;
    invalid)      cline "${E}✗${Z} ключ испорчен при копировании (SECRET_KEY INVALID) — возьми его заново из панели" ;;
    missing)      cline "${E}✗${Z} ключ пустой — в /opt/remnanode/.env нет SECRET_KEY" ;;
    port)         cline "${E}✗${Z} порт ${np} занят другой программой: ss -ltnp | grep ':${np} '" ;;
    *)
      cline "нода приняла ключ, но панель к ней не пришла. Причины по частоте:"
      cline "  · ключ от ДРУГОЙ панели: у каждой панели он свой (и один на все её ноды) —"
      cline "    панель тогда пишет у ноды «self-signed certificate in certificate chain»"
      cline "  · в панели у ноды Address ≠ $(val "${SRV_IP:-IP сервера}") или Port ≠ $(val "$np"), либо нода выключена"
      cline "  · входящий TCP ${np} закрыт у хостера (облачный файрвол) или в ufw"
      cline "  · панель помнит старый IP ноды (меняли сервер под тем же доменом) — перезапусти контейнер панели"
      cline "  · нода не той ветки, что панель ($(val "$(node_image)")): bash ${CDN_SCRIPT} --node --node-version=<версия панели>" ;;
  esac
  cnote "в панели у ноды есть строка статуса — её текст и есть точная причина"
  cnote "журнал ноды: docker logs --tail 50 remnanode"
  cend
}
node_fw_narrow(){
  local np="$1" ip="$2"
  [ -n "$ip" ] || return 0
  has ufw && ufw status 2>/dev/null | grep -qi 'status: active' || { sub "порт ${np} открыт всем; безопаснее открыть только панели: ufw allow from ${ip} to any port ${np} proto tcp"; return 0; }
  if yesno "оставить порт ${np} открытым только для панели ${ip}?" Y; then
    dry "сузил бы ufw: ${np} только для ${ip}" && return 0
    ufw allow from "$ip" to any port "$np" proto tcp >/dev/null 2>&1 && ufw delete allow "${np}/tcp" >/dev/null 2>&1
    ok "ufw: порт ${np} открыт только для ${ip}"
  fi
}
node_connect(){
  local port="$1" prof="${2:-профиль из шага выше}" tag="${3:-}" np="${NODE_PORT:-2222}" peer
  [ "$NO_NODE" = 1 ] && { NODE_STATUS=skipped; info "ноду не трогаю (--no-node)"; return 0; }
  [ -n "$NODE_SECRET_FILE" ] && [ -z "$NODE_SECRET" ] && NODE_SECRET="$(cat "$NODE_SECRET_FILE" 2>/dev/null)"
  [ -n "$NODE_SECRET" ] && NODE_SECRET="$(parse_secret "$NODE_SECRET")"
  if [ -z "$NODE_SECRET" ] && docker inspect remnanode >/dev/null 2>&1; then
    peer="$(node_log_panel_ip "")"
    if [ "$(node_log_state "")" = ok ] && pgrep -x rw-core >/dev/null 2>&1; then
      ok "remnanode уже стоит, панель подключена${peer:+ с ${peer}}"
      if core_listens "$port"; then NODE_STATUS=connected; ok "ядро слушает 127.0.0.1:${port}"
      else NODE_STATUS=no_inbound; warn "ядро не слушает :${port} — в панели выбери ноде профиль «${prof}»${tag:+ с инбаундом ${tag}}"; fi
      return 0
    fi
    warn "remnanode стоит, но панель к нему сейчас не подключена"
    NODE_STATUS=not_connected
    [ "$YES" = 1 ] && { node_diag "$np"; return 0; }
    yesno "поставить ноде новый ключ из панели?" Y || { node_diag "$np"; return 0; }
  fi
  if [ -n "$NODE_SECRET" ] || { [ "$YES" != 1 ] && [ -n "$TTY_IN" ]; }; then
    node_pick_version || return 0
  fi
  card "Нода в панели — нужен её ключ"
  cline "${A2}1${Z}  Панель → ${B}Ноды${Z} (Nodes) → ${B}+${Z} создать ноду:"
  crow "   Адрес (Address)" "$(val "${SRV_IP:-IP этого сервера}")  ${M}IP, не домен: панель его запоминает${Z}"
  crow "   Порт (Port)" "$(val "$np")"
  crow "   Профиль" "$(val "$prof")${tag:+  ${M}инбаунд${Z} $(val "$tag") ${M}включён${Z}}"
  [ -n "$NODE_PICKED" ] && crow "   Образ ноды" "$(val "$(node_image)")  ${M}${NODE_PICKED}${Z}"
  cline "${A2}2${Z}  Сохрани ноду → кнопка ${B}«Скопировать docker-compose.yml»${Z} (Copy docker-compose)"
  cline "${A2}3${Z}  Из него нужен ключ — строка ${B}SECRET_KEY=eyJ…${Z}. Вставь её ниже целиком"
  cnote "можно вставить весь docker-compose.yml — ключ скрипт найдёт сам;"
  cnote "ключ у панели один на все её ноды — чужая панель даст «self-signed certificate»"
  cend
  if [ -z "$NODE_SECRET" ]; then
    if [ "$YES" = 1 ] || [ -z "$TTY_IN" ]; then
      NODE_STATUS=no_key
      info "ключ не задан — ноду подними, когда создашь её в панели:"
      cmdl "bash ${CDN_SCRIPT} --node --node-version=<версия панели> --secret-key=eyJ…"
      return 0
    fi
    if ! read_secret; then
      NODE_STATUS=no_key
      info "ноду пропускаю. Когда будет ключ: bash ${CDN_SCRIPT} --node"
      return 0
    fi
  else
    secret_check "$NODE_SECRET" || die "ключ из флага не годится" "скопируй SECRET_KEY заново целиком"
  fi
  ok "ключ целый: ${NODE_SECRET:0:10}…${NODE_SECRET: -6} (${#NODE_SECRET} символов)"
  node_install "$NODE_SECRET" "$np"
  [ "$DRY" = 1 ] && return 0
  info "панель подключается к ноде сама, как только нода сохранена и включена (раз в ~10 секунд)"
  local t0=$SECONDS i=0 state="" since=""
  [ "$ANIM" = 1 ] && tput civis 2>/dev/null
  local lim="${NODE_WAIT:-240}"
  while [ $((SECONDS - t0)) -lt "$lim" ]; do
    state="$(node_log_state "$since")"
    case "$state" in ok|invalid_json|invalid|missing|port) break ;; esac
    if [ "$ANIM" = 1 ]; then
      printf '\r  %s%s%s жду, пока панель подключится к ноде по :%s %s%sс%s\e[K' "$A2" "${SPIN_FR[i % 10]}" "$Z" "$np" "$M" "$((SECONDS - t0))/${lim}" "$Z"
      i=$((i+1)); sleep 0.25
    else sleep 3; fi
  done
  [ "$ANIM" = 1 ] && { printf '\r\e[K'; tput cnorm 2>/dev/null; }
  if [ "$state" = ok ]; then
    peer="$(node_log_panel_ip "$since")"; [ -n "$peer" ] || peer="$(panel_peer "$np")"
    ok "панель подключилась к ноде${peer:+ с ${peer}} и запустила ядро Xray"
    node_fw_narrow "$np" "${PANEL_IP:-$peer}"
  else
    NODE_FAILED=1; NODE_STATUS="failed_${state:-quiet}"
    [ "$state" = quiet ] && warn "панель не подключилась за $([ "$lim" -ge 120 ] && echo "$((lim / 60)) мин" || echo "${lim} с")" || warn "нода не приняла ключ"
    node_diag "$np" "$since"
    return 0
  fi
  if wait_for "жду, пока панель зальёт профиль и ядро откроет :${port}" 90 core_listens "$port"; then
    NODE_STATUS=connected
    ok "ядро Xray запущено, инбаунд слушает 127.0.0.1:${port}"
  else
    NODE_STATUS=no_inbound
    warn "панель подключена, но ядро не открыло :${port}"
    local lp bp; lp="$(xhttp_ports_lo | tr '\n' ' ')"; bp="$(core_bind_fail)"
    if [ -n "$bp" ]; then sub "ядро не запускается: в профиле у инбаунда порт ${bp}, а его держит веб-сервер — верни в профиле ${port} (443 ставится только в хосте)"
    elif [ -n "$lp" ]; then sub "XHTTP-инбаунд слушает ${lp}— порт в профиле другой: сделай ${port} в профиле или перезапусти скрипт с --port"
    else sub "в панели у ноды выбери профиль «${prof}» и включи в нём инбаунд${tag:+ ${tag}}, затем сохрани"; fi
  fi
}

port_holder_hint(){  # порт владелец
  local p="$1" o="$2" c sites
  case "$o" in
    caddy)
      c="$(has docker && docker ps --format '{{.Names}} {{.Image}} {{.Ports}}' 2>/dev/null | grep -iE "caddy|:${p}->" | awk '{print $1}' | head -1)"
      if [ -n "$c" ]; then printf 'контейнер %s (часто selfsteal): docker rm -f %s' "$c" "$c"
      else
        sites="$(grep -E '^[^#[:space:]{(][^{]*\{[[:space:]]*$' /etc/caddy/Caddyfile 2>/dev/null | sed 's/[[:space:]]*{[[:space:]]*$//' | tr '\n' ' ' | sed 's/ $//' | cut -c1-120)"
        printf 'служба caddy.service%s — остановить: systemctl disable --now caddy' "${sites:+ с сайтами ${sites} (они перестанут открываться)}"
      fi ;;
    docker-proxy)
      c="$(has docker && docker ps --format '{{.Names}} {{.Ports}}' 2>/dev/null | grep -E ":${p}->" | awk '{print $1}' | head -1)"
      printf 'контейнер %s — убрать: docker rm -f %s' "${c:-?}" "${c:-<имя>}" ;;
    apache2|httpd) printf 'Apache — остановить: systemctl disable --now apache2' ;;
    *) printf '%s — освободи порт' "$o" ;;
  esac
}
ports_blockers_report(){
  local p o
  for p in 80 443; do
    o="$(port_owner "$p")"
    [ -z "$o" ] || [ "$o" = nginx ] && continue
    warn "установка остановится: :${p} держит ${o}"
    sub "$(port_holder_hint "$p" "$o")"
  done
  return 0
}
LE_STAGING="${LE_STAGING:-0}"
WEBROOT=/var/www/html

cert_days(){
  local f="$1" end now
  [ -r "$f" ] || return 1
  end=$(openssl x509 -enddate -noout -in "$f" 2>/dev/null | cut -d= -f2) || return 1
  [ -n "$end" ] || return 1
  end=$(date -d "$end" +%s 2>/dev/null) || return 1
  now=$(date +%s); printf '%s' $(( (end - now) / 86400 ))
}
cert_covers(){
  local f="$1" n="$2" sans
  sans=$(openssl x509 -noout -ext subjectAltName -in "$f" 2>/dev/null | tr ',' '\n' | sed -n 's/.*DNS://p')
  [ -n "$sans" ] || sans=$(openssl x509 -noout -subject -in "$f" 2>/dev/null | sed 's/.*CN *= *//')
  local s
  for s in $sans; do
    [ "$s" = "$n" ] && return 0
    case "$s" in \*.*) [ "${n#*.}" = "${s#*.}" ] && return 0 ;; esac
  done
  return 1
}
cert_issuer(){ openssl x509 -noout -issuer -in "$1" 2>/dev/null | sed 's/.*O *= *//; s/,.*//'; }
cert_pair_ok(){
  local a b
  a=$(openssl x509 -noout -pubkey -in "$1" 2>/dev/null | openssl sha256 2>/dev/null)
  b=$(openssl pkey -pubout -in "$2" 2>/dev/null | openssl sha256 2>/dev/null)
  [ -n "$a" ] && [ "$a" = "$b" ]
}

le_timed(){  # le_timed СЕКУНДЫ certbot …
  local s="$1" rc; shift
  if has timeout; then timeout "$s" "$@"; rc=$?; else "$@"; rc=$?; fi
  [ "$rc" = 124 ] && echo "MANUAL: certbot не уложился в ${s} с — завис на сети"
  return "$rc"
}
le_reach(){
  local u="https://acme-v02.api.letsencrypt.org/directory" v4 v6 r6
  v4=$(curl -4 -s -o /dev/null -m 10 -w '%{http_code}' "$u" 2>/dev/null); v4="${v4:-000}"
  r6=$(ip -6 route show default 2>/dev/null | head -1)
  if [ -n "$r6" ]; then v6=$(curl -6 -s -o /dev/null -m 10 -w '%{http_code}' "$u" 2>/dev/null); v6="${v6:-000}"; fi
  if [ "$v4" = 000 ]; then
    sub "до Let's Encrypt не достучаться по IPv4 — исходящий 443 режет хостер или файрвол"
    sub "проверка: curl -4 -I ${u}"
  elif [ -n "$r6" ] && [ "${v6:-000}" = 000 ]; then
    sub "по IPv4 Let's Encrypt отвечает, по IPv6 — нет, а certbot идёт сначала по IPv6 и ждёт"
    sub "пусть IPv4 идёт первым: echo 'precedence ::ffff:0:0/96 100' >> /etc/gai.conf — и повтори"
  else
    sub "Let's Encrypt отвечает и по IPv4${r6:+, и по IPv6} — повтори позже, или смотри /var/log/letsencrypt/letsencrypt.log"
  fi
}
le_explain(){
  local lg="$1" t
  t=$(tail -n 60 "$lg" 2>/dev/null)
  if grep -q 'MANUAL: certbot не уложился' <<<"$t"; then
    bad "certbot завис и снят по таймауту"
    le_reach
    return 0
  elif grep -qiE 'too many (certificates|failed authorizations)|rateLimited' <<<"$t"; then
    bad "лимит Let's Encrypt: на этот домен уже выпускали много сертификатов"
    sub "подожди (лимит недельный) или возьми другой поддомен; можно временно --cert=self"
  elif grep -qiE 'Timeout during connect|Connection refused|Fetching http' <<<"$t"; then
    bad "Let's Encrypt не достучался до :80 этого сервера"
    sub "открой 80/tcp у хостера (облачный файрвол / группа безопасности) и в ufw"
  elif grep -qiE 'NXDOMAIN|DNS problem' <<<"$t"; then
    bad "Let's Encrypt не нашёл домен в DNS"
    sub "проверь A-запись и подожди, пока она разойдётся"
  elif grep -qiE 'CAA' <<<"$t"; then
    bad "запись CAA у домена запрещает Let's Encrypt"
    sub "удали CAA или добавь: 0 issue \"letsencrypt.org\""
  elif grep -qiE 'unauthorized|Invalid response|404' <<<"$t"; then
    bad "проверочный файл не открылся по домену"
    sub "домен смотрит не сюда, либо перед ним прокси/CDN (Cloudflare — только серое облако)"
  else
    bad "certbot не выпустил сертификат"
  fi
  printf '      %s│ %s%s\n' "$M" "$(grep -iE 'detail|error|problem' "$lg" 2>/dev/null | tail -2 | tr '\n' ' ' | cut -c1-160)" "$Z"
}

LE_FORCE=0
_le_args(){
  printf '%s\n' --non-interactive --agree-tos --no-eff-email
  if [ "$LE_FORCE" = 1 ]; then printf '%s\n' --force-renewal --break-my-certs; else printf '%s\n' --keep-until-expiring; fi
  [ "$LE_STAGING" = 1 ] && printf '%s\n' --staging
  return 0
}
_le_webroot(){  # домен email webroot [ещё домены…]
  local d="$1" e="$2" w="$3"; shift 3
  local extra=() x; for x in "$@"; do extra+=(-d "$x"); done
  mapfile -t _a < <(_le_args)
  le_timed "${LE_ISSUE_SECS:-300}" certbot certonly --webroot -w "$w" --cert-name "$d" -d "$d" "${extra[@]}" -m "$e" "${_a[@]}"
}
_le_standalone(){  # домен email
  mapfile -t _a < <(_le_args)
  le_timed "${LE_ISSUE_SECS:-300}" certbot certonly --standalone --preferred-challenges http --cert-name "$1" -d "$1" -m "$2" "${_a[@]}"
}
le_live(){ printf '/etc/letsencrypt/live/%s' "$1"; }
le_have(){  # валидный LE на домен есть и живёт больше 20 дней
  local f days; f="$(le_live "$1")/fullchain.pem"
  days="$(cert_days "$f" 2>/dev/null)" || return 1
  [ -n "$days" ] && [ "$days" -gt 20 ] && cert_covers "$f" "$1"
}

le_ensure(){
  local d="$1" e="$2" how="$3"; shift 3
  local live days; live="$(le_live "$d")"
  local staged=0
  if [ "$LE_STAGING" != 1 ] && [ -s "$live/fullchain.pem" ] && cert_issuer "$live/fullchain.pem" | grep -qiE 'staging|fake|\(STAGING\)'; then
    staged=1; warn "на ${d} лежит тестовый сертификат staging — CDN его не примет, перевыпускаю боевой"
  fi
  if [ "$staged" = 0 ] && days=$(cert_days "$live/fullchain.pem") && [ "$days" -gt 20 ] && cert_covers "$live/fullchain.pem" "$d"; then
    ok "сертификат ${d} уже есть, действует ещё ${days} дн. — перевыпускать не нужно"
    CERT_FULL="$live/fullchain.pem"; CERT_KEY="$live/privkey.pem"; return 0
  fi
  has certbot || pkgs "certbot" certbot
  LE_FORCE="$staged"
  local rc
  if [ "$how" = standalone ]; then
    port_free 80 || die ":80 занят ($(port_any_owner 80)) — certbot в режиме standalone не сможет" "освободи :80 на минуту или выбери режим с nginx"
    run "выпускаю сертификат Let's Encrypt для ${d}" _le_standalone "$d" "$e"; rc=$?
  else
    [ "$DRY" = 1 ] || mkdir -p "$WEBROOT/.well-known/acme-challenge"
    run "выпускаю сертификат Let's Encrypt для ${d}" _le_webroot "$d" "$e" "$WEBROOT" "$@"; rc=$?
  fi
  if [ "$rc" != 0 ]; then le_explain "$LOG"; return 1; fi
  [ "$DRY" = 1 ] && { CERT_FULL="$live/fullchain.pem"; CERT_KEY="$live/privkey.pem"; return 0; }
  CERT_FULL="$live/fullchain.pem"; CERT_KEY="$live/privkey.pem"
  days=$(cert_days "$CERT_FULL" || echo '?')
  ok "сертификат готов: ${d}, ${days} дн., выпустил $(cert_issuer "$CERT_FULL")"
  [ "$LE_STAGING" = 1 ] && warn "это тестовый сертификат staging — CDN его не примет, только для проверки"
  return 0
}

self_ensure(){
  local d="$1" dir="$MANUAL_HOME/certs/$1"
  if [ -s "$dir/fullchain.pem" ] && cert_covers "$dir/fullchain.pem" "$d" && [ "$(cert_days "$dir/fullchain.pem" || echo 0)" -gt 30 ]; then
    ok "самоподписанный сертификат ${d} уже есть"
  else
    [ "$DRY" = 1 ] || { mkdir -p "$dir"; chmod 700 "$dir"; }
    run "делаю самоподписанный сертификат для ${d} на 10 лет" \
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
        -subj "/CN=${d}" -addext "subjectAltName=DNS:${d}" \
        -keyout "$dir/privkey.pem" -out "$dir/fullchain.pem" || die "openssl не сделал сертификат"
  fi
  CERT_FULL="$dir/fullchain.pem"; CERT_KEY="$dir/privkey.pem"
}

own_ensure(){
  local f="$1" k="$2" d="$3"
  [ -r "$f" ] || die "нет файла сертификата ${f}"
  [ -r "$k" ] || die "нет файла ключа ${k}"
  cert_pair_ok "$f" "$k" || die "сертификат и ключ не пара" "проверь, что ключ от этого сертификата"
  cert_covers "$f" "$d" || warn "сертификат не выписан на ${d}: CDN с проверкой имени его не примет"
  local days; days=$(cert_days "$f" || echo '?')
  [ "$days" != '?' ] && [ "$days" -lt 7 ] && warn "сертификат истекает через ${days} дн."
  CERT_FULL="$f"; CERT_KEY="$k"; ok "беру свой сертификат: ${f} (${days} дн.)"
}

renew_hook(){  # renew_hook "команды хука"
  local h="/etc/letsencrypt/renewal-hooks/deploy/manual-${CDN_SLUG}.sh"
  dry "записал бы хук продления ${h}" && return 0
  mkdir -p "$(dirname "$h")"; bk "$h"
  { printf '#!/bin/sh\n# Manual · %s: после продления сертификата\n' "$CDN_NAME"; printf '%s\n' "$1"; } >"$h"
  chmod 755 "$h"
  if systemctl list-unit-files 2>/dev/null | grep -q '^certbot.timer'; then
    systemctl enable --now certbot.timer >/dev/null 2>&1 && ok "автопродление: certbot.timer дважды в сутки + хук ${M}${h}${Z}"
  elif [ -f /etc/cron.d/certbot ]; then ok "автопродление: cron certbot + хук ${M}${h}${Z}"
  else
    bk /etc/cron.d/manual-certbot; printf '17 3,15 * * * root certbot -q renew\n' >/etc/cron.d/manual-certbot
    ok "автопродление: cron /etc/cron.d/manual-certbot + хук ${M}${h}${Z}"
  fi
}
renew_dry(){ le_timed "${LE_DRY_SECS:-180}" certbot renew --dry-run --cert-name "$1"; }
NGX_AV=/etc/nginx/sites-available
NGX_EN=/etc/nginx/sites-enabled
NGX_CONFD=/etc/nginx/conf.d
NGX_FILE=""; NGX_DOMAIN=""; NGX_NAMES=""; NGX_TLS=""; NGX_TLS_PORT=""; NGX_PLAIN=""; NGX_UP=""
NGX_KEEPALIVE=""; NGX_LOC=""; NGX_STUB=""; NGX_H_HOST=""; NGX_EXTRA_SRV=""; NGX_EXTRA_LOC=""; NGX_DROP=0
NGX_UPNAME=""; NGX_ERR=""; CERT_FULL=""; CERT_KEY=""

ngx_ver(){ nginx -v 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1; }
ipv6_on(){ [ -f /proc/net/if_inet6 ] && [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)" = 0 ]; }

ngx_ensure(){
  if ! has nginx; then
    pkgs "nginx" nginx
  else ok "nginx $(ngx_ver) уже стоит"; fi
  [ "$DRY" = 1 ] && ! has nginx && { dry "дальше настроил бы nginx"; return 0; }
  has nginx || die "nginx не поставился" "смотри журнал: ${LOG}"
  dry "подключил бы sites-enabled и включил nginx, если нужно" && return 0
  mkdir -p "$NGX_AV" "$NGX_EN" "$NGX_CONFD" "$WEBROOT"
  if ! grep -qE 'include[[:space:]]+/etc/nginx/sites-enabled/\*' /etc/nginx/nginx.conf 2>/dev/null; then
    bk /etc/nginx/nginx.conf
    sed -i '/include \/etc\/nginx\/conf.d\/\*.conf;/a\    include /etc/nginx/sites-enabled/*;' /etc/nginx/nginx.conf
    grep -q 'sites-enabled' /etc/nginx/nginx.conf && ok "nginx.conf: подключил sites-enabled"
  fi
  systemctl enable nginx >/dev/null 2>&1 || true
  systemctl is-active --quiet nginx || systemctl start nginx >/dev/null 2>&1 || true
}

ngx_clean_stray(){
  local f moved=""
  [ "$DRY" = 1 ] && return 0
  shopt -s nullglob
  for f in "$NGX_EN"/*.bak "$NGX_EN"/*.bak[.-][0-9]* "$NGX_EN"/*.old "$NGX_EN"/*.save "$NGX_EN"/*~ "$NGX_EN"/*.dpkg-* "$NGX_CONFD"/*.bak "$NGX_CONFD"/*.bak[.-][0-9]*; do
    bk "$f"; mkdir -p "$MANUAL_BK_ROOT/stray"
    mv -f "$f" "$MANUAL_BK_ROOT/stray/" 2>/dev/null && moved="${moved} $(basename "$f")"
  done
  shopt -u nullglob
  [ -n "$moved" ] && { warn "в sites-enabled лежали копии — nginx читал их как сайты:${moved}"; ok "убрал их в $MANUAL_BK_ROOT/stray"; }
  return 0
}

ngx_conflicts(){  # ngx_conflicts "наш-файл" домен…
  local ours="$1"; shift
  local f d hit
  shopt -s nullglob
  for f in "$NGX_EN"/* "$NGX_CONFD"/*.conf; do
    [ "$(readlink -f "$f")" = "$(readlink -f "$ours")" ] && continue
    hit=""
    for d in "$@"; do
      grep -v '^[[:space:]]*#' "$f" 2>/dev/null | grep -qE "server_name[^;]*[[:space:]]${d//./\\.}([[:space:]]|;)" && hit=1
    done
    [ -n "$hit" ] && printf '%s\n' "$f"
  done
  shopt -u nullglob
}
ngx_disable(){  # ngx_disable файл — снимает сайт с копией
  local f="$1"
  dry "выключил бы ${f}" && return 0
  bk "$f"
  if [ -L "$f" ]; then rm -f "$f"
  else mkdir -p "$MANUAL_BK_ROOT/disabled"; mv -f "$f" "$MANUAL_BK_ROOT/disabled/$(basename "$f").$(date +%s)"; fi
}
ngx_has_default(){  # порт → файл с default_server кроме нашего
  local p="$1" ours="$2" f
  shopt -s nullglob
  for f in "$NGX_EN"/* "$NGX_CONFD"/*.conf; do
    [ "$(readlink -f "$f")" = "$(readlink -f "$ours")" ] && continue
    grep -v '^[[:space:]]*#' "$f" 2>/dev/null | grep -qE "listen[[:space:]]+([^[:space:];]*:)?${p}([[:space:]][^;]*)?[[:space:]]default_server" && printf '%s\n' "$f"
  done
  shopt -u nullglob
}

ngx_test(){ NGX_ERR=$(nginx -t 2>&1); local rc=$?; printf '%s\n' "$NGX_ERR" >>"$LOG"; return $rc; }
ngx_reload(){ systemctl reload nginx 2>/dev/null || systemctl restart nginx 2>/dev/null; }
NGX_HASH_CONF="${NGX_CONFD:-/etc/nginx/conf.d}/manual-names-hash.conf"
ngx_hash_fix(){
  local want_b=128 want_m=2048 f long
  grep -q 'server_names_hash' <<<"$NGX_ERR" || return 1
  declare -F dk_on >/dev/null && dk_on && return 1     # nginx в контейнере — его conf.d не на хосте
  long=$(grep -rhoE '^[[:space:]]*server_name[[:space:]][^;]*' /etc/nginx/nginx.conf /etc/nginx/conf.d /etc/nginx/sites-enabled 2>/dev/null \
         | awk '{for(i=2;i<=NF;i++) if (length($i)>m) m=length($i)} END{print m+0}')
  while [ "$want_b" -lt $(( ${long:-0} + 32 )) ]; do want_b=$((want_b * 2)); done
  f=$(grep -ls '^[[:space:]]*server_names_hash_bucket_size' /etc/nginx/nginx.conf "${NGX_CONFD:-/etc/nginx/conf.d}"/*.conf 2>/dev/null | grep -vxF "$NGX_HASH_CONF" | head -1)
  if [ -n "$f" ]; then
    bk "$f"; sed -i -E "s/^([[:space:]]*server_names_hash_bucket_size)[[:space:]]+[0-9]+;/\1 ${want_b};/" "$f"
  else
    bk "$NGX_HASH_CONF"; printf '# Manual: длинные имена доменов (origin + раздача) — таблице имён nginx нужно больше места\nserver_names_hash_bucket_size %s;\n' "$want_b" >"$NGX_HASH_CONF"
  fi
  if grep -q 'server_names_hash_max_size' <<<"$NGX_ERR" && ! grep -qs '^[[:space:]]*server_names_hash_max_size' /etc/nginx/nginx.conf "${NGX_CONFD:-/etc/nginx/conf.d}"/*.conf; then
    bk "$NGX_HASH_CONF"; printf 'server_names_hash_max_size %s;\n' "$want_m" >>"$NGX_HASH_CONF"
  fi
  warn "у nginx мало места под имена доменов — поднял server_names_hash_bucket_size до ${want_b}"
  return 0
}
ngx_apply(){  # проверить и перечитать, иначе откат транзакции
  dry "проверил бы и перечитал nginx" && return 0
  local ok=0
  if ngx_test; then ok=1; elif ngx_hash_fix && ngx_test; then ok=1; fi
  if [ "$ok" = 0 ] && grep -q 'duplicate default server' <<<"$NGX_ERR" && declare -F ngx_drop_off >/dev/null; then
    ngx_drop_off; DROP=0; NGX_DROP=0
    warn "у другого сайта уже есть default_server — заглушку для чужих Host не ставлю"
    ngx_test && ok=1
  fi
  if [ "$ok" = 1 ]; then
    run "перечитываю nginx" ngx_reload || die "nginx не перезапустился" "systemctl status nginx"
    return 0
  fi
  bad "nginx -t не принял конфиг:"
  printf '%s\n' "$NGX_ERR" | grep -E 'emerg|error' | head -4 | sed "s/^/      ${M}│${Z} /"
  die "конфиг nginx не прошёл проверку — всё возвращаю как было"
}
ngx_on_rollback(){ has nginx && nginx -t >/dev/null 2>&1 && ngx_reload; return 0; }

ngx_defaults(){
  NGX_FILE="${NGX_FILE:-$NGX_AV/manual-${CDN_SLUG}.conf}"
  NGX_TLS="${NGX_TLS:-1}"; NGX_TLS_PORT="${NGX_TLS_PORT:-443}"; NGX_PLAIN="${NGX_PLAIN:-redirect}"
  NGX_KEEPALIVE="${NGX_KEEPALIVE:-1}"; NGX_LOC="${NGX_LOC:-/}"; NGX_STUB="${NGX_STUB:-}"
  NGX_H_HOST="${NGX_H_HOST:-\$host}"; NGX_EXTRA_SRV="${NGX_EXTRA_SRV:-}"; NGX_EXTRA_LOC="${NGX_EXTRA_LOC:-}"
  NGX_NAMES="${NGX_NAMES:-$NGX_DOMAIN}"
  NGX_UPNAME="xray_${CDN_SLUG//-/_}"
}
_ngx_proxy_block(){
  local target="http://127.0.0.1:${NGX_UP}"
  [ "$NGX_KEEPALIVE" = 1 ] && target="http://${NGX_UPNAME}"
  cat <<NGX
        proxy_pass ${target};
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host ${NGX_H_HOST};
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        proxy_buffering off;
        proxy_request_buffering off;
        proxy_cache off;
        add_header Cache-Control "no-store, no-cache, must-revalidate" always;
        add_header X-Accel-Buffering "no" always;

        client_max_body_size 0;
        client_body_timeout 3600s;
        proxy_connect_timeout 10s;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        send_timeout 3600s;
NGX
  [ -n "$NGX_EXTRA_LOC" ] && printf '%s\n' "$NGX_EXTRA_LOC"
  return 0
}
_ngx_locations(){
  local loc="$NGX_LOC"
  cat <<NGX
    location ^~ /.well-known/acme-challenge/ {
        root ${WEBROOT};
        default_type "text/plain";
        try_files \$uri =404;
    }
NGX
  if [ "$loc" = / ]; then
    printf '\n    location / {\n'; _ngx_proxy_block; printf '    }\n'
  else
    printf '\n    location ^~ %s {\n' "$loc"; _ngx_proxy_block; printf '    }\n'
    if [ -n "$NGX_STUB" ]; then
      printf '\n    location / {\n        root %s;\n        index index.html;\n        try_files $uri $uri/ /index.html;\n    }\n' "$NGX_STUB"
    else
      printf '\n    location / {\n        return 404;\n    }\n'
    fi
  fi
}
ngx_write_origin(){
  ngx_defaults
  local v listen_tls h2="" v6=0 out
  v="$(ngx_ver)"; ipv6_on && v6=1
  if [ -n "$v" ] && ver_ge "$v" 1.25.1; then listen_tls="listen ${NGX_TLS_PORT} ssl;"; h2="    http2 on;"
  else listen_tls="listen ${NGX_TLS_PORT} ssl http2;"; fi
  dry "записал бы ${NGX_FILE}: ${NGX_NAMES} → 127.0.0.1:${NGX_UP}, путь ${NGX_LOC}" && return 0
  out="$(mktemp /tmp/manualngx.XXXXXX)"
  {
    printf '# Manual · %s · origin для XHTTP\n# сделано установщиком %s v%s, %s — правки руками затрёт повторный запуск\n\n' "$CDN_NAME" "$CDN_SCRIPT" "$MANUAL_VER" "$(date '+%F %T')"
    if [ "$NGX_KEEPALIVE" = 1 ]; then
      cat <<NGX
# пул соединений к ядру: без него каждый запрос packet-up — новое TCP-соединение,
# и порты сервера пачками висят в TIME_WAIT
upstream ${NGX_UPNAME} {
    server 127.0.0.1:${NGX_UP};
    keepalive 512;
    keepalive_requests 1000000;
    keepalive_timeout 300s;
}

NGX
    fi
    printf 'server {\n    listen 80;\n'
    [ "$v6" = 1 ] && printf '    listen [::]:80;\n'
    printf '    server_name %s;\n' "$NGX_NAMES"
    case "$NGX_PLAIN" in
      proxy) printf '    access_log /var/log/nginx/access.log combined buffer=64k flush=5s;\n\n'; _ngx_locations ;;
      acme)  printf '\n    location ^~ /.well-known/acme-challenge/ {\n        root %s;\n        default_type "text/plain";\n    }\n    location / {\n        return 404;\n    }\n' "$WEBROOT" ;;
      *)     printf '\n    location ^~ /.well-known/acme-challenge/ {\n        root %s;\n        default_type "text/plain";\n    }\n    location / {\n        return 301 https://$host$request_uri;\n    }\n' "$WEBROOT" ;;
    esac
    printf '}\n'
    if [ "$NGX_TLS" = 1 ]; then
      printf '\nserver {\n    %s\n' "$listen_tls"
      [ "$v6" = 1 ] && printf '    %s\n' "${listen_tls/listen /listen [::]:}"
      [ -n "$h2" ] && printf '%s\n' "$h2"
      cat <<NGX
    server_name ${NGX_NAMES};

    ssl_certificate     ${CERT_FULL};
    ssl_certificate_key ${CERT_KEY};
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:manualssl:10m;
    ssl_session_timeout 1d;

    # эдж CDN держит соединение с origin долго: без этого nginx рвёт его через 65 с,
    # и каждый новый запрос туннеля снова платит за TCP и TLS
    keepalive_timeout 300s;
    keepalive_requests 1000000;

    access_log /var/log/nginx/access.log combined buffer=64k flush=5s;
NGX
      [ -n "$NGX_EXTRA_SRV" ] && printf '%s\n' "$NGX_EXTRA_SRV"
      printf '\n'; _ngx_locations
      printf '}\n'
    fi
  } >"$out"
  bk "$NGX_FILE" "$NGX_EN/$(basename "$NGX_FILE")"
  mv -f "$out" "$NGX_FILE"; chmod 644 "$NGX_FILE"
  ln -sf "$NGX_FILE" "$NGX_EN/$(basename "$NGX_FILE")"
}

ngx_write_drop(){
  local f="$NGX_CONFD/00-manual-drop.conf" v v6=0 dc dk
  dry "записал бы заглушку ${f}" && return 0
  v="$(ngx_ver)"; ipv6_on && v6=1
  bk "$f"
  {
    printf '# Manual · заглушка для чужих Host и голого IP: рвём соединение\n'
    printf 'server {\n    listen 80 default_server;\n'
    [ "$v6" = 1 ] && printf '    listen [::]:80 default_server;\n'
    printf '    listen %s ssl default_server;\n' "${NGX_TLS_PORT:-443}"
    [ "$v6" = 1 ] && printf '    listen [::]:%s ssl default_server;\n' "${NGX_TLS_PORT:-443}"
    printf '    server_name _;\n    access_log off;\n'
    if [ -n "$v" ] && ver_ge "$v" 1.19.4; then
      printf '    ssl_reject_handshake on;\n'
    else
      dc="$MANUAL_HOME/certs/_drop/fullchain.pem"; dk="$MANUAL_HOME/certs/_drop/privkey.pem"
      if [ ! -s "$dc" ]; then
        mkdir -p "$(dirname "$dc")"
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 -subj "/CN=invalid" -keyout "$dk" -out "$dc" >>"$LOG" 2>&1
      fi
      printf '    ssl_certificate %s;\n    ssl_certificate_key %s;\n' "$dc" "$dk"
    fi
    printf '    return 444;\n}\n'
  } >"$f"
}
ngx_drop_off(){ local f="$NGX_CONFD/00-manual-drop.conf"; [ "$DRY" = 1 ] && return 0; [ -f "$f" ] && { bk "$f"; rm -f "$f"; }; return 0; }

ngx_tune(){
  local c=/etc/nginx/nginx.conf cur
  [ -f "$c" ] || return 0
  dry "поднял бы лимиты nginx до 16384 соединений" && return 0
  cur=$(grep -oE 'worker_connections[[:space:]]+[0-9]+' "$c" | grep -oE '[0-9]+' | head -1)
  if [ -n "$cur" ] && [ "$cur" -ge 16384 ] && grep -q worker_rlimit_nofile "$c"; then ok "nginx: лимиты уже подняты (${cur} на воркер)"; return 0; fi
  bk "$c"
  if grep -q 'worker_connections' "$c"; then sed -i -E 's/worker_connections[[:space:]]+[0-9]+;/worker_connections 16384;/' "$c"
  else sed -i -E 's/^events[[:space:]]*\{/events {\n    worker_connections 16384;/' "$c"; fi
  grep -q 'worker_rlimit_nofile' "$c" || sed -i -E '0,/^worker_processes[^;]*;/s//&\nworker_rlimit_nofile 65535;/' "$c"
  grep -q 'worker_rlimit_nofile' "$c" || sed -i '1i worker_rlimit_nofile 65535;' "$c"
  mkdir -p /etc/systemd/system/nginx.service.d
  bk /etc/systemd/system/nginx.service.d/manual-limits.conf
  printf '[Service]\nLimitNOFILE=65535\n' >/etc/systemd/system/nginx.service.d/manual-limits.conf
  systemctl daemon-reload 2>/dev/null
  ok "nginx: 16384 соединений на воркер (было ${cur:-?}), лимит файлов 65535"
}

PORT_SET="${PORT_SET:-0}"; MANUAL_ON_PORT_CHANGE=""
ngx_port_fix(){
  local live; live="$(xhttp_ports_lo)"
  if [ -z "$live" ]; then
    core_ports_lo | grep -qx "$NGX_UP" && ok "ядро слушает 127.0.0.1:${NGX_UP}"
    return 0
  fi
  if grep -qx "$NGX_UP" <<<"$live"; then ok "порты сходятся: XHTTP-инбаунд слушает 127.0.0.1:${NGX_UP}, origin шлёт туда же"; return 0; fi
  if [ "$(grep -c . <<<"$live")" != 1 ]; then
    warn "у ядра несколько XHTTP-инбаундов на loopback (${live//$'\n'/, }), а origin шлёт на :${NGX_UP}"
    sub "выбери нужный и перезапусти: bash ${CDN_SCRIPT} --port=<порт>"
    return 0
  fi
  warn "XHTTP-инбаунд слушает 127.0.0.1:${live}, а origin шлёт на :${NGX_UP} — из-за этого будет 502"
  if [ "$PORT_SET" = 1 ]; then sub "порт :${NGX_UP} задан флагом --port — не переключаю; уверен в нём — поправь профиль в панели"; return 0; fi
  dry "переключил бы origin на :${live}" && return 0
  if yesno "переключить origin на :${live}?" Y; then
    sed -i "s|server 127.0.0.1:${NGX_UP};|server 127.0.0.1:${live};|; s|proxy_pass http://127.0.0.1:${NGX_UP};|proxy_pass http://127.0.0.1:${live};|" "$NGX_FILE"
    NGX_UP="$live"; ngx_apply; ok "origin шлёт на :${live}"
    [ -n "$MANUAL_ON_PORT_CHANGE" ] && "$MANUAL_ON_PORT_CHANGE" "$live"
  fi
}

ngx_is_stock(){
  local f; f="$(readlink -f "$1")"
  grep -qE 'root[[:space:]]+/var/www/html' "$f" 2>/dev/null || return 1
  grep -qE 'server_name[[:space:]]+_;' "$f" 2>/dev/null || return 1
  ! grep -vE '^[[:space:]]*#' "$f" | grep -qE 'proxy_pass|return[[:space:]]|ssl_certificate|include[[:space:]]+/etc/nginx/(sites|conf)|fastcgi_pass|uwsgi_pass'
}

ngx_prepare(){  # ngx_prepare домен… ; NGX_DROP=1 — будет заглушка
  ngx_defaults
  ngx_clean_stray
  local f list
  list="$(ngx_conflicts "$NGX_FILE" "$@")"
  if [ -n "$list" ]; then
    warn "этот домен уже описан в других конфигах nginx (обычно — старый установщик или ручная настройка):"
    printf '%s\n' "$list" | sed "s/^/      ${M}│${Z} /"
    if yesno "выключить их (копии сохраню) и оставить один наш конфиг?" Y; then
      while read -r f; do [ -n "$f" ] && ngx_disable "$f"; done <<<"$list"
      [ "$DRY" = 1 ] || ok "выключил, копии в ${BK_DIR:-$MANUAL_BK_ROOT}"
    else
      warn "оставляю как есть — nginx может взять чужой блок вместо нашего (conflicting server name)"
    fi
  fi
  if [ "${NGX_DROP:-0}" = 1 ]; then
    list="$( { ngx_has_default 80 "$NGX_CONFD/00-manual-drop.conf"; ngx_has_default "${NGX_TLS_PORT:-443}" "$NGX_CONFD/00-manual-drop.conf"; } | sort -u)"
    while read -r f; do
      [ -n "$f" ] || continue
      if [ "$(basename "$f")" = default ] && ngx_is_stock "$f"; then ngx_disable "$f"; [ "$DRY" = 1 ] || ok "выключил стандартную страницу nginx (default) — её место займёт заглушка"
      else warn "в ${f} уже есть default_server — заглушку не ставлю, чтобы не сломать чужой сайт"; NGX_DROP=0; fi
    done <<<"$list"
  fi
  return 0
}
CK_OK=0; CK_WARN=0; CK_BAD=0; CK_ITEMS=()
ck_reset(){ CK_OK=0; CK_WARN=0; CK_BAD=0; CK_ITEMS=(); }
ck_add(){ CK_ITEMS+=("$1"$'\x1f'"${STEP_NAME:-}"$'\x1f'"$2"$'\x1f'); }
ck_ok(){   CK_OK=$((CK_OK+1));     ok "$@";   ck_add ok "$*"; }
ck_warn(){ CK_WARN=$((CK_WARN+1)); warn "$@"; ck_add warn "$*"; }
ck_bad(){  CK_BAD=$((CK_BAD+1));   bad "$@";  ck_add bad "$*"; }
ck_fix(){  _wrap "      ${A}→${Z} " 8 "$*"; logf "[fix] $*"   # что сделать
  local n=${#CK_ITEMS[@]}; [ "$n" -gt 0 ] || return 0
  local it="${CK_ITEMS[$((n-1))]}" fx="${CK_ITEMS[$((n-1))]##*$'\x1f'}"
  CK_ITEMS[$((n-1))]="${it%$'\x1f'*}"$'\x1f'"${fx:+$fx; }$*"
}
ck_verdict(){ if [ "$CK_BAD" -gt 0 ]; then echo bad; elif [ "$CK_WARN" -gt 0 ]; then echo warn; else echo ok; fi; }
json_esc(){ local s="$1"
  s="$(printf '%s' "$s" | sed 's/\x1b\[[0-9;]*m//g' | tr '\t\037' '  ' | tr -d '\000-\010\013-\037')"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'\n'/\\n}"
  printf '%s' "$s"; }
ck_json(){
  [ "${DRY:-0}" = 1 ] && return 0
  local f="${MANUAL_HOME}/${CDN_SLUG}-check.json" it lv st ms fx first=1
  mkdir -p "$MANUAL_HOME" 2>/dev/null || return 0
  {
    printf '{\n  "script": "%s",\n  "version": "%s",\n  "action": "%s",\n' "$CDN_SLUG" "$(json_esc "${MANUAL_VER:-}")" "$(json_esc "${ACTION:-}")"
    printf '  "time": "%s",\n  "verdict": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(ck_verdict)"
    printf '  "ok": %s,\n  "warn": %s,\n  "bad": %s,\n' "$CK_OK" "$CK_WARN" "$CK_BAD"
    printf '  "domain": "%s",\n  "cdn_domain": "%s",\n' "$(json_esc "${DOMAIN:-}")" "$(json_esc "${CDN_DOMAIN:-}")"
    printf '  "params_file": "%s",\n  "log": "%s",\n  "items": [' "$(json_esc "${MANUAL_HOME}/${CDN_SLUG}-params.txt")" "$(json_esc "${LOG:-}")"
    for it in ${CK_ITEMS[@]+"${CK_ITEMS[@]}"}; do
      IFS=$'\x1f' read -r lv st ms fx <<<"$it"
      [ "$first" = 1 ] && first=0 || printf ','
      printf '\n    {"level": "%s", "step": "%s", "message": "%s", "fix": "%s"}' \
        "$lv" "$(json_esc "$st")" "$(json_esc "$ms")" "$(json_esc "$fx")"
    done
    printf '\n  ]\n}\n'
  } >"$f.tmp" 2>/dev/null && mv -f "$f.tmp" "$f" && chmod 600 "$f" 2>/dev/null
  CK_JSON="$f"
}
ck_summary(){
  local txt bg w n
  if [ "$CK_BAD" -gt 0 ]; then txt=" ✗  ЕСТЬ ОШИБКИ: ${CK_BAD}"; bg="$BGE"
  elif [ "$CK_WARN" -gt 0 ]; then txt=" !  РАБОТАЕТ, ЕСТЬ ЗАМЕЧАНИЯ: ${CK_WARN}"; bg="$BGW"
  else txt=" ✓  ВСЁ ЗЕЛЁНОЕ"; bg="$BGA"; fi
  txt="${txt}   ·   проверок ${CK_OK}, замечаний ${CK_WARN}, ошибок ${CK_BAD} "
  w=$(( $(twidth) - 4 )); [ "$w" -gt 78 ] && w=78   # как у карточек и линий шагов
  nl
  if [ -n "$bg" ]; then n=$(( w - $(_vl "$txt") )); [ "$n" -lt 0 ] && n=0
    printf '  %s%s%s%s%*s%s\n' "$bg" "$K" "$B" "$txt" "$n" '' "$Z"
  else printf '  [%s]\n' "$txt"; fi
  nl
  ck_json
  logf "[result] verdict=$(ck_verdict) ok=$CK_OK warn=$CK_WARN bad=$CK_BAD json=${CK_JSON:-}"
}

hcode(){ local u="$1"; shift; curl -s -o /dev/null -w '%{http_code}' --max-time 12 "$@" "$u" 2>/dev/null || true; }
hhead(){ local u="$1"; shift; curl -s -D- -o /dev/null --max-time 15 "$@" "$u" 2>/dev/null | tr -d '\r'; }

origin_code(){  # origin_code домен [порт] [путь] [схема]
  local d="$1" p="${2:-443}" path="${3:-/}" sch="${4:-https}"
  hcode "${sch}://${d}:${p}${path}" -k --resolve "${d}:${p}:127.0.0.1"
}
origin_verdict(){  # origin_verdict код порт-ядра
  case "$1" in
    400) ck_ok "origin отвечает 400 — запрос дошёл до ядра Xray, для XHTTP это правильный ответ на пустой GET" ;;
    404) ck_bad "origin отвечает 404 — путь туннеля в nginx и в инбаунде разный или запрос ушёл в заглушку"
         ck_fix "сверь path в инбаунде (панель → Config Profiles) и в конфиге ${ORIGIN_SVC:-nginx}" ;;
    502) ck_bad "origin отвечает 502 — ядро не слушает 127.0.0.1:${2:-?}"
         local bp; bp="$(core_bind_fail)"
         if [ -n "$bp" ]; then ck_fix "ядро не запускается: в профиле у инбаунда порт ${bp}, а его держит веб-сервер — верни в профиле ${2:-порт инбаунда} (443 ставится только в хосте)"
         else ck_fix "нода не подключена к панели, профиль без этого инбаунда или порт в профиле другой"; fi ;;
    504) ck_bad "origin отвечает 504 — ядро висит или порт закрыт файрволом на lo" ;;
    000|'') ck_bad "origin не отвечает — ${ORIGIN_SVC:-nginx} не запущен или не слушает этот порт"
         ck_fix "systemctl status ${ORIGIN_SVC:-nginx}" ;;
    301|302|308) ck_warn "origin отвечает редиректом ${1} — для туннеля это смерть, CDN не пойдёт следом" ;;
    200) ck_warn "origin отвечает 200 — на этом пути сайт, а не ядро" ;;
    *) ck_warn "origin ответил ${1} — ожидалось 400" ;;
  esac
}

tls_peek(){  # tls_peek хост [порт] [SNI] [IP для подключения]
  local h="$1" p="${2:-443}" sni="${3:-$1}" ip="${4:-$1}" pem end
  pem=$(echo | timeout 12 openssl s_client -connect "${ip}:${p}" -servername "$sni" 2>/dev/null | openssl x509 2>/dev/null) || return 1
  [ -n "$pem" ] || return 1
  end=$(openssl x509 -noout -enddate <<<"$pem" 2>/dev/null | cut -d= -f2)
  printf '%s|%s|%s\n' \
    "$(openssl x509 -noout -subject <<<"$pem" 2>/dev/null | sed 's/.*CN *= *//; s/,.*//')" \
    "$(openssl x509 -noout -issuer <<<"$pem" 2>/dev/null | sed 's/.*O *= *//; s/,.*//')" \
    "$(( ( $(date -d "$end" +%s 2>/dev/null || echo 0) - $(date +%s) ) / 86400 ))"
}

tw_stats(){  # tw_stats порт → «живых|time_wait»
  local p="$1" est tw
  est=$(ss -Htn state established "( dport = :$p or sport = :$p )" 2>/dev/null | wc -l)
  tw=$(ss -Htn state time-wait "( dport = :$p or sport = :$p )" 2>/dev/null | wc -l)
  printf '%s|%s' "$est" "$tw"
}
ngx_alerts(){ grep -c 'worker_connections are not enough' /var/log/nginx/error.log 2>/dev/null || echo 0; }

ck_node_common(){  # ck_node_common домен порт-ядра
  local d="$1" up="$2" days tw est a
  if [ -n "${CERT_FULL:-}" ] && days=$(cert_days "$CERT_FULL"); then
    if [ "$days" -lt 0 ]; then ck_bad "сертификат origin просрочен"; ck_fix "certbot renew --cert-name ${d} --force-renewal"
    elif [ "$days" -lt 14 ]; then ck_warn "сертификат origin кончится через ${days} дн."; ck_fix "certbot renew --dry-run — проверь, что продление проходит"
    else ck_ok "сертификат origin действует ещё ${days} дн."; fi
  fi
  if [ -d "/etc/letsencrypt/live/${d}" ]; then
    if systemctl is-active --quiet certbot.timer 2>/dev/null || [ -f /etc/cron.d/certbot ] || [ -f /etc/cron.d/manual-certbot ]; then ck_ok "автопродление сертификата включено"
    else ck_warn "автопродление не включено"; ck_fix "systemctl enable --now certbot.timer"; fi
  fi
  IFS='|' read -r est tw <<<"$(tw_stats "$up")"
  if [ "${tw:-0}" -gt 2000 ] && [ "${est:-0}" -lt 300 ]; then
    ck_warn "к ядру ${est} живых соединений и ${tw} в TIME_WAIT — nginx открывает новое соединение на каждый запрос"
    ck_fix "нужен keepalive-пул: перезапусти установку, он ставится сам"
  else ck_ok "соединений к ядру: ${est:-0} живых, ${tw:-0} в TIME_WAIT"; fi
  a=$(ngx_alerts)
  if [ "${a:-0}" -gt 0 ]; then ck_warn "nginx ${a} раз писал «worker_connections are not enough» — упирался в лимит"; ck_fix "пункт меню «Тюнинг» поднимет лимит до 16384"
  fi
  return 0
}

origin_after_install(){  # домен порт [порт-tls] [путь]
  local c; c="$(origin_code "$1" "${3:-443}" "${4:-/}")"
  ck_reset
  if [ "$c" = 502 ] && ! core_ports_lo | grep -qx "$2"; then
    warn "origin отвечает 502 — ядро ещё не слушает 127.0.0.1:${2}"
    sub "так и должно быть, пока нода не подключена к панели и профиль не выбран;"
    sub "после этого повтори проверку: bash ${CDN_SCRIPT} --check"
    return 0
  fi
  origin_verdict "$c" "$2"
}
CK_SUB="${CK_SUB:-}"; CK_TUNNEL="${CK_TUNNEL:-1}"

tun_xray_bin(){
  local pid b=/tmp/manual-xray-client
  pid="$(pgrep -x rw-core 2>/dev/null | head -1)"; [ -n "$pid" ] || pid="$(pgrep -x xray 2>/dev/null | head -1)"
  if [ -n "$pid" ] && cp -f "/proc/$pid/exe" "$b" 2>/dev/null && chmod +x "$b" && "$b" version >/dev/null 2>&1; then printf '%s' "$b"; return 0; fi
  command -v xray 2>/dev/null && return 0
  return 1
}
tun_js(){ python3 -c 'import json,sys;v=json.loads(sys.argv[1]).get(sys.argv[2],"");print(str(v).lower() if isinstance(v,bool) else v)' "$1" "$2" 2>/dev/null; }

tun_cfg(){  # tun_cfg socks-порт выход.json
  local sp="$1" out="$2" subf="" livef doms
  doms="${TUN_DOMAINS:-${CUSTOM_DOMAIN:-} ${CDN_DOMAIN:-}}"
  if [ -n "$CK_SUB" ]; then
    subf=$(mktemp /tmp/manualsub.XXXXXX)
    curl -s --max-time 20 -A 'Happ/3.7.0' -H 'x-hwid: manual-check' -H 'x-device-os: Linux' "$CK_SUB" -o "$subf" 2>/dev/null
    [ -s "$subf" ] || { rm -f "$subf"; printf '{"err":"подписка не скачалась"}'; return 0; }
  fi
  livef=$(mktemp /tmp/manuallive.XXXXXX); live_config >"$livef" 2>/dev/null
  python3 - "$sp" "$out" "${subf:-}" "$doms" "${TUN_EXTRA_FILE:-}" "${TUN_PATH:-${XPATH:-${TUNNEL_PATH:-}}}" "${FP:-firefox}" "$livef" "${TUN_ALPN:-h2,http/1.1}" "${TUN_PORT:-}" <<'PYC'
import base64,json,sys,urllib.parse as u
sp,out,subf,doms,extraf,xpath,fp,livef,alpn0,tport=sys.argv[1:11]
doms=[d for d in doms.split() if d]
def live_diff(xs):
    # подписка против живого инбаунда ноды: чужой extra в хосте (копия хоста другой CDN) ломает туннель молча
    try: c=json.loads(open(livef,encoding="utf-8",errors="ignore").read())
    except Exception: return ""
    ib=[i for i in c.get("inbounds",[]) if (i.get("streamSettings") or {}).get("xhttpSettings")]
    if tport: ib=[i for i in ib if str(i.get("port",""))==tport]
    elif xpath: ib=[i for i in ib if (i["streamSettings"]["xhttpSettings"].get("path") or "").rstrip("/")=="/"+xpath.strip("/")] or ib
    if len(ib)!=1: return ""
    x=ib[0]["streamSettings"]["xhttpSettings"]
    le={k.lower():v for k,v in (x.get("extra") or {}).items()}
    se={k.lower():v for k,v in (xs.get("extra") or {}).items()}
    d=[]
    lp=(x.get("path") or "/").rstrip("/"); sp_=(xs.get("path") or "/").rstrip("/")
    if lp!=sp_: d.append("путь %s, а в инбаунде %s" % (sp_ or "/", lp or "/"))
    for k,n in (("xpaddingheader","xPaddingHeader"),("xpaddingplacement","xPaddingPlacement"),("xpaddingkey","xPaddingKey"),
                ("uplinkhttpmethod","uplinkHTTPMethod"),("uplinkdataplacement","uplinkDataPlacement"),
                ("sessionidplacement","sessionIDPlacement"),("mode","mode")):
        if k in le and str(se.get(k,"—"))!=str(le[k]): d.append("%s %s, а в инбаунде %s" % (n, se.get(k,"нет"), le[k]))
    return "; ".join(d)
def fin(addr,port,sni,alpn,xs,uid,src,diff=""):
    ex=xs.get("extra") or {}
    lo={k.lower():v for k,v in ex.items()}
    ss={"network":"xhttp","security":"tls","tlsSettings":{"serverName":sni,"alpn":alpn,"fingerprint":fp},"xhttpSettings":xs}
    cfg={"log":{"loglevel":"warning"},"inbounds":[{"listen":"127.0.0.1","port":int(sp),"protocol":"socks","settings":{"udp":False}}],
         "outbounds":[{"protocol":"vless","settings":{"vnext":[{"address":addr,"port":int(port),"users":[{"id":uid,"encryption":"none"}]}]},"streamSettings":ss}]}
    json.dump(cfg,open(out,"w"))
    print(json.dumps({"src":src,"addr":addr,"port":int(port),"sni":sni,"alpn":",".join(alpn),"path":xs.get("path",""),"host":xs.get("host",""),
      "sid":lo.get("sessionidplacement",lo.get("sessionplacement","path")),"method":lo.get("uplinkhttpmethod","POST"),
      "upl":lo.get("uplinkdataplacement","body"),"ukey":lo.get("uplinkdatakey",""),"extra":bool(ex),"diff":diff},ensure_ascii=False))
if subf:
    body=open(subf,encoding="utf-8",errors="ignore").read().strip()
    try:
        js=json.loads(body)
        for c in (js if isinstance(js,list) else [js]):
            for o in c.get("outbounds",[]):
                s=o.get("streamSettings") or {}
                if o.get("protocol")!="vless" or s.get("network")!="xhttp": continue
                v=o["settings"]["vnext"][0]; t=s.get("tlsSettings") or {}
                if doms and not ({v["address"],t.get("serverName","")} & set(doms)): continue
                fp=t.get("fingerprint") or fp
                xs=s.get("xhttpSettings") or {}
                fin(v["address"],v["port"],t.get("serverName") or v["address"],t.get("alpn") or ["h2","http/1.1"],xs,v["users"][0]["id"],"подписка",live_diff(xs)); sys.exit()
    except SystemExit: raise
    except Exception: pass
    txt=body if "vless://" in body else base64.b64decode(body+"="*(-len(body)%4)).decode("utf-8","ignore")
    for l in txt.replace("\r","").split("\n"):
        l=l.strip()
        if not l.startswith("vless://"): continue
        p=u.urlsplit(l); q=dict(u.parse_qsl(p.query))
        if q.get("type") not in ("xhttp","splithttp"): continue
        if doms and not ({p.hostname,q.get("sni",""),q.get("host","")} & set(doms)): continue
        ex={}
        try: ex=json.loads(q.get("extra","") or "{}")
        except Exception: pass
        xs={"mode":q.get("mode","auto"),"path":q.get("path","/")}
        if q.get("host"): xs["host"]=q["host"]
        if ex: xs["extra"]=ex
        fp=q.get("fp") or fp
        fin(p.hostname,p.port or 443,q.get("sni") or p.hostname,[a for a in q.get("alpn","h2,http/1.1").split(",") if a],xs,p.username,"подписка",live_diff(xs)); sys.exit()
    print(json.dumps({"err":"в подписке нет XHTTP-хоста на "+(" / ".join(doms) or "домен раздачи")})); sys.exit()
try: c=json.loads(open(livef,encoding="utf-8",errors="ignore").read())
except Exception: print(json.dumps({"err":"конфиг ядра не читается — проверь по подписке: --sub=ссылка"})); sys.exit()
# за CDN стоит инбаунд на loopback/сокете без TLS; среди них — с нужным path
def score(i):
    ss=i.get("streamSettings") or {}; x=ss.get("xhttpSettings") or {}; lis=str(i.get("listen") or "")
    local=lis.startswith("127.") or lis.startswith("/") or lis.startswith("@") or lis=="::1"
    return (2 if local and (ss.get("security") or "none")=="none" else 0) + (1 if xpath and x.get("path")==xpath else 0)
cands=[i for i in c.get("inbounds",[]) if (i.get("streamSettings") or {}).get("xhttpSettings")]
if tport:
    cands=[i for i in cands if str(i.get("port",""))==tport]
    if not cands: print(json.dumps({"err":"в ядре нет XHTTP-инбаунда на 127.0.0.1:"+tport+" — добавь его в профиль ноды в панели"})); sys.exit()
ib=max(cands,key=score) if cands else None
if ib is None: print(json.dumps({"err":"у ядра нет XHTTP-инбаунда"})); sys.exit()
cl=(ib.get("settings") or {}).get("clients") or []
if not cl: print(json.dumps({"err":"у инбаунда нет пользователей — заведи хотя бы одного в панели"})); sys.exit()
x=ib["streamSettings"]["xhttpSettings"]
ex=x.get("extra") or {}
if extraf:
    try: ex=json.load(open(extraf))
    except Exception: pass
if not doms: print(json.dumps({"err":"домен раздачи не задан"})); sys.exit()
fin(doms[0],443,doms[0],[a for a in alpn0.split(",") if a],{"mode":x.get("mode","packet-up"),"path":x.get("path","/"),"extra":ex},cl[0]["id"],"эта нода")
PYC
  rm -f "${subf:-/nonexistent}" "$livef"
}

ck_tunnel(){
  has python3 || { ck_warn "для проверки трафика нужен python3"; return 0; }
  local xb cf s sp=10879 pid ok=0 t c ip yt dn up log
  xb="$(tun_xray_bin)" || { ck_warn "нет ядра Xray для живого клиента (нода не запущена)"; ck_fix "подними ноду или проверь по подписке с машины, где есть Xray"; return 0; }
  cf=$(mktemp /tmp/manualtc.XXXXXX); log=$(mktemp /tmp/manualtl.XXXXXX)
  [ -n "$CK_SUB" ] && warn "проверка по подписке займёт одно устройство у этого пользователя — потом удали в панели устройство manual-check"
  s="$(tun_cfg "$sp" "$cf")"
  if [ -n "$(tun_js "$s" err)" ]; then ck_warn "$(tun_js "$s" err)"; rm -f "$cf" "$log" /tmp/manual-xray-client; return 0; fi
  sub "клиент ($(tun_js "$s" src)): $(tun_js "$s" addr):$(tun_js "$s" port) · SNI $(tun_js "$s" sni) · ALPN $(tun_js "$s" alpn) · путь $(tun_js "$s" path)"
  [ "$(tun_js "$s" port)" = 443 ] || ck_bad "порт в хосте $(tun_js "$s" port) — эдж слушает только 443, клиент не подключится"
  [ "$(tun_js "$s" extra)" = true ] || ck_warn "у хоста нет xHTTP extra — клиент пойдёт с настройками по умолчанию"
  if [ -n "$(tun_js "$s" diff)" ]; then
    ck_bad "xHTTP extra хоста не совпадает с инбаундом ноды: $(tun_js "$s" diff)"
    ck_fix "панель → Hosts → этот хост → «Расширенные» → xHTTP: вставь extra из профиля (чужой — от копии хоста другой CDN — сотри); путь хоста — пусто"
  fi
  declare -F tun_precheck >/dev/null && tun_precheck "$s"
  "$xb" run -format json -c "$cf" >"$log" 2>&1 & pid=$!
  if ! wait_for "поднимаю клиент Xray" 10 sh -c "ss -Hltn 'sport = :${sp}' | grep -q ."; then
    ck_bad "клиент Xray не запустился: $(tail -1 "$log" | cut -c1-110)"; kill "$pid" 2>/dev/null; rm -f "$cf" "$log" /tmp/manual-xray-client; return 0
  fi
  for c in 1 2 3; do
    t="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 --socks5-hostname "127.0.0.1:${sp}" http://cp.cloudflare.com/generate_204 2>/dev/null)"
    [ "$t" = 204 ] && ok=$((ok+1))
  done
  ip="$(curl -s --max-time 15 --socks5-hostname "127.0.0.1:${sp}" https://api.ipify.org 2>/dev/null | tr -d '[:space:]')"
  yt="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 --socks5-hostname "127.0.0.1:${sp}" https://www.youtube.com/ 2>/dev/null)"
  dn="$(curl -s -o /dev/null -w '%{speed_download}' --max-time 30 --socks5-hostname "127.0.0.1:${sp}" https://proof.ovh.net/files/10Mb.dat 2>/dev/null)"
  head -c 2000000 /dev/urandom >"${cf}.up"
  up="$(curl -s -o /dev/null -w '%{http_code} %{speed_upload}' --max-time 40 --socks5-hostname "127.0.0.1:${sp}" -X POST --data-binary @"${cf}.up" https://speed.cloudflare.com/__up 2>/dev/null)"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  if [ "$ok" -ge 2 ]; then
    ck_ok "трафик через CDN идёт: generate_204 ${ok}/3, выход ${ip:-?}$([ -n "$ip" ] && [ "$ip" = "${SRV_IP:-}" ] && echo ' — этот сервер')"
    sub "YouTube ${yt:-000} · скачивание $(awk -v s="${dn:-0}" 'BEGIN{printf "%.0f", s*8/1000000}') Мбит/с · отдача 2 МБ: $([ "${up%% *}" = 200 ] && awk -v s="${up#* }" 'BEGIN{printf "%.0f Мбит/с", s*8/1000000}' || echo "не прошла (${up%% *})")"
    [ "${up%% *}" = 200 ] || { ck_bad "скачивание идёт, а отдача не проходит — у клиента пинг есть, а сайты грузятся через раз"; ck_fix "сверь xHTTP extra хоста с инбаундом"; }
    [ -z "$CK_SUB" ] && sub "у пользователя при этом нет пинга — проверь его подпиской: --tunnel --sub='ссылка' (или старое ядро Xray в приложении)"
  else
    ck_bad "трафик через CDN не идёт (generate_204 ${ok}/3) — у клиента не будет пинга"
    grep -iE 'error|failed|40[0-9]|reject' "$log" | tail -2 | cut -c1-120 | sed "s/^/      ${M}│${Z} /"
    ck_fix "сервер отвечает, а туннель нет: сверь хост (адрес, порт 443, SNI, путь) и xHTTP extra с тем, что печатает --params"
  fi
  rm -f "$cf" "${cf}.up" "$log" /tmp/manual-xray-client
  return 0
}

act_tunnel(){
  declare -F cdn_check_inputs >/dev/null && cdn_check_inputs
  ck_reset; steps 1
  step "Трафик через CDN"; ck_tunnel
  ck_summary
  [ "${CK_EXIT:-0}" = 1 ] && [ "${CK_BAD:-0}" -gt 0 ] && exit 3
  return 0
}
ACTION=""; NODE=0; NODE_SECRET=""; NODE_PORT="${NODE_PORT:-}"; ANY_OPT=0

manual_help(){
  MANUAL_ARGS="--help"; QUIET_SPLASH=0; NO_CLEAR=1; ANIM=0
  splash
  local o f v m h
  card "Как запускать"
  cline "без флагов — меню с вопросами; с флагами — сразу установка без вопросов"
  for o in "${EXAMPLES[@]}"; do cline "${A2}${o}${Z}"; done
  cend
  card "Настройки ${CDN_NAME}"
  for o in "${OPTS[@]}"; do
    IFS='|' read -r f v m h <<<"$o"
    printf '  %s│%s %s%s=%s%s\n' "$CARD_C" "$Z" "$A2" "$f" "$m" "$Z"
    printf '  %s│%s     %s%s%s\n' "$CARD_C" "$Z" "$M" "$h" "$Z"
  done
  for o in "${SWITCHES[@]}"; do
    IFS='|' read -r f v h <<<"$o"
    printf '  %s│%s %s%s%s\n' "$CARD_C" "$Z" "$A2" "$f" "$Z"
    printf '  %s│%s     %s%s%s\n' "$CARD_C" "$Z" "$M" "$h" "$Z"
  done
  cend
  card "Действия и общее"
  printf '  %s│%s %s%s%s %s\n' "$CARD_C" "$Z" "$A2" "$(padr "--check" 22)" "$Z" "проверить связку: origin, DNS, эдж, туннель"
  printf '  %s│%s %s%s%s %s\n' "$CARD_C" "$Z" "$A2" "$(padr "--params" 22)" "$Z" "показать, что вписать в кабинет и панель"
  printf '  %s│%s %s%s%s %s\n' "$CARD_C" "$Z" "$A2" "$(padr "--tune" 22)" "$Z" "только тюнинг ядра и nginx под нагрузку"
  printf '  %s│%s %s%s%s %s\n' "$CARD_C" "$Z" "$A2" "$(padr "--uninstall" 22)" "$Z" "откат: вернуть файлы из копии"
  printf '  %s│%s %s%s%s %s\n' "$CARD_C" "$Z" "$A2" "$(padr "--node" 22)" "$Z" "заодно поднять remnanode (нужен --secret-key)"
  printf '  %s│%s %s%s%s %s\n' "$CARD_C" "$Z" "$A2" "$(padr "--secret-key=eyJ…" 22)" "$Z" "ключ ноды из панели (Ноды → Создать)"
  printf '  %s│%s %s%s%s %s\n' "$CARD_C" "$Z" "$A2" "$(padr "--node-port=2222" 22)" "$Z" "порт, на который панель ходит к ноде"
  printf '  %s│%s %s%s%s %s\n' "$CARD_C" "$Z" "$A2" "$(padr "--node-version=3" 22)" "$Z" "версия панели: 3 (по умолч.), 2, 2.7, 3.4.4…"
  printf '  %s│%s %s%s%s %s\n' "$CARD_C" "$Z" "$A2" "$(padr "--secret-key-file=…" 22)" "$Z" "ключ ноды из файла (не светится в истории)"
  printf '  %s│%s %s%s%s %s\n' "$CARD_C" "$Z" "$A2" "$(padr "--panel-ip=IP" 22)" "$Z" "открыть порт ноды только для панели"
  printf '  %s│%s %s%s%s %s\n' "$CARD_C" "$Z" "$A2" "$(padr "--no-node" 22)" "$Z" "ноду не ставить и не трогать"
  printf '  %s│%s %s%s%s %s\n' "$CARD_C" "$Z" "$A2" "$(padr "--yes" 22)" "$Z" "не задавать вопросов, брать умолчания"
  printf '  %s│%s %s%s%s %s\n' "$CARD_C" "$Z" "$A2" "$(padr "--dry-run" 22)" "$Z" "показать, что будет сделано, ничего не меняя"
  printf '  %s│%s %s%s%s %s\n' "$CARD_C" "$Z" "$A2" "$(padr "--staging" 22)" "$Z" "тестовый сертификат Let's Encrypt (без лимитов)"
  printf '  %s│%s %s%s%s %s\n' "$CARD_C" "$Z" "$A2" "$(padr "--no-anim" 22)" "$Z" "без анимации и крутилок (для журналов)"
  cend
  nl
}

manual_parse(){
  local a k v o f var m h found
  while [ $# -gt 0 ]; do
    a="$1"; shift
    case "$a" in
      -h|--help|--list) ACTION=help; continue ;;
      -y|--yes) YES=1; continue ;;
      --dry-run|--dry) DRY=1; continue ;;
      --no-anim) ANIM=0; continue ;;
      --no-color) NO_COLOR=1; manual_colors; ANIM=0; continue ;;
      --no-clear) NO_CLEAR=1; continue ;;
      --quiet) QUIET_SPLASH=1; continue ;;
      --staging) LE_STAGING=1; continue ;;
      --check) ACTION=check; continue ;;
      --params) ACTION=params; continue ;;
      --tune) ACTION=tune; continue ;;
      --uninstall|--rollback|--restore) ACTION=uninstall; continue ;;
      --install) ACTION=install; continue ;;
      --node) NODE=1; ANY_OPT=1; continue ;;
      --secret-key=*) NODE_SECRET="${a#*=}"; NODE=1; ANY_OPT=1; continue ;;
      --node-port=*) NODE_PORT="${a#*=}"; continue ;;
      --secret-key-file=*) NODE_SECRET_FILE="${a#*=}"; NODE=1; ANY_OPT=1; continue ;;
      --no-node) NO_NODE=1; continue ;;
      --panel-ip=*) PANEL_IP="${a#*=}"; continue ;;
      --node-version=*|--panel-version=*) NODE_VER="${a#*=}"; continue ;;
      --node-image=*) NODE_IMAGE="${a#*=}"; continue ;;
      --version) printf '%s %s\n' "$CDN_SCRIPT" "$MANUAL_VER"; exit 0 ;;
    esac
    found=0
    k="${a%%=*}"
    for o in "${OPTS[@]}"; do
      IFS='|' read -r f var m h <<<"$o"
      [ "$k" = "$f" ] || continue
      if [[ "$a" == *=* ]]; then v="${a#*=}"
      elif [ $# -gt 0 ] && [[ "$1" != --* ]]; then v="$1"; shift
      else die "у флага ${f} нет значения" "пример: ${f}=${m}"; fi
      printf -v "$var" '%s' "$v"; found=1; ANY_OPT=1
      [ "$var" = PORT ] && PORT_SET=1
      break
    done
    if [ "$found" = 0 ]; then
      for o in "${SWITCHES[@]}"; do
        IFS='|' read -r f var h <<<"$o"
        [ "$a" = "$f" ] || continue
        printf -v "${var%%=*}" '%s' "${var#*=}"; found=1; ANY_OPT=1; break
      done
    fi
    [ "$found" = 1 ] || die "не понял флаг: ${a}" "все флаги: bash $(basename "$0") --help"
  done
  [ "$ANIM" = 1 ] && [ ! -t 1 ] && ANIM=0
  return 0
}

manual_menu(){
  local i=0 o k l h ch
  card "$(printf '%s›_%s Что делаем' "$A$B" "$Z")"
  cline ""
  for o in "${MENU[@]}"; do
    i=$((i+1)); IFS='|' read -r k l h <<<"$o"
    printf '  %s│%s  %s  %s%s%s%s\n' "$CARD_C" "$Z" "$(badge " $i ")" "$B" "$l" "$Z" \
      "$([ "$i" = 1 ] && printf '  %s· Enter%s' "$M" "$Z")"
    [ -n "$h" ] && printf '  %s│%s        %s%s%s\n' "$CARD_C" "$Z" "$M" "$h" "$Z"
    cline ""
  done
  printf '  %s│%s  %s  %sвыход%s\n' "$CARD_C" "$Z" "$(badge " 0 " k)" "$M" "$Z"
  [ -n "${MENU_NOTE:-}" ] && { cline ""; printf '  %s│%s  %s›%s %s%s%s\n' "$CARD_C" "$Z" "$A" "$Z" "$M" "$MENU_NOTE" "$Z"; }
  cend
  if [ -z "$TTY_IN" ]; then manual_help; exit 0; fi
  while :; do
    _read ch "  ${A}›${Z} номер ${M}[1]${Z}: "; ch="${ch:-1}"
    [ "$ch" = 0 ] && { nl; exit 0; }
    if [[ "$ch" =~ ^[0-9]+$ ]] && [ "$ch" -ge 1 ] && [ "$ch" -le "${#MENU[@]}" ]; then
      o="${MENU[$((ch-1))]}"; ACTION="${o%%|*}"; return 0
    fi
    warn "введи номер из списка"
  done
}

params_to_file(){
  local f="$MANUAL_HOME/${CDN_SLUG}-params.txt"
  [ "$DRY" = 1 ] && return 0
  mkdir -p "$MANUAL_HOME"
  ( NO_COLOR=1; manual_colors; ANIM=0; COLUMNS=78; act_params ) >"$f" 2>/dev/null
  chmod 600 "$f" 2>/dev/null
  PARAMS_FILE="$f"
}

manual_result(){
  [ "${DRY:-0}" = 1 ] && return 0
  local f="${MANUAL_HOME}/${CDN_SLUG}-result.json" pf="${MANUAL_HOME}/${CDN_SLUG}-params.txt"
  mkdir -p "$MANUAL_HOME" 2>/dev/null && [ -w "$MANUAL_HOME" ] || return 0
  [ -f "$pf" ] || pf=""
  if [ -z "${NODE_STATUS:-}" ]; then
    if pgrep -x rw-core >/dev/null 2>&1; then NODE_STATUS=connected
    elif has docker && docker inspect remnanode >/dev/null 2>&1; then NODE_STATUS=not_connected
    else NODE_STATUS=absent; fi
  fi
  {
    printf '{\n  "script": "%s",\n  "version": "%s",\n  "action": "%s",\n  "exit_code": %s,\n' \
      "$CDN_SLUG" "$(json_esc "${MANUAL_VER:-}")" "$(json_esc "${ACTION:-}")" "${1:-0}"
    printf '  "time": "%s",\n  "server_ip": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(json_esc "${SRV_IP:-}")"
    printf '  "domain": "%s",\n  "cdn_domain": "%s",\n' "$(json_esc "${DOMAIN:-}")" "$(json_esc "${CDN_DOMAIN:-}")"
    printf '  "node": "%s",\n' "$(json_esc "${NODE_STATUS:-}")"
    printf '  "node_image": "%s",\n' "$(json_esc "$(docker inspect -f '{{.Config.Image}}' remnanode 2>/dev/null)")"
    printf '  "error": "%s",\n  "error_fix": "%s",\n' "$(json_esc "${MANUAL_ERR:-}")" "$(json_esc "${MANUAL_FIX:-}")"
    printf '  "params_file": "%s",\n  "check_file": "%s",\n  "log": "%s"\n}\n' \
      "$(json_esc "$pf")" "$(json_esc "${CK_JSON:-}")" "$(json_esc "${LOG:-}")"
  } >"$f.tmp" 2>/dev/null && mv -f "$f.tmp" "$f" && chmod 600 "$f" 2>/dev/null
  logf "[result] action=${ACTION} rc=${1:-0} node=${NODE_STATUS:-} json=$f"
}

manual_footer(){
  nl
  printf '  %s%s  ·  журнал %s%s\n' "$M" "$CDN_MANUAL" "$LOG" "$Z"
  printf '  %sповторить: bash %s  ·  справка: bash %s --help%s\n\n' "$M" "$CDN_SCRIPT" "$CDN_SCRIPT" "$Z"
}

manual_main(){
  MANUAL_ARGS="$*"
  manual_parse "$@"
  if [ "$ACTION" = help ]; then manual_help; exit 0; fi
  need_root
  log_init
  state_load || true
  [ "$DRY" = 1 ] && ANY_OPT=1
  splash
  spin_eval "смотрю, что за сервер" srv_probe \
    SRV_HOST SRV_OS SRV_OS_ID SRV_OS_VER SRV_KERNEL SRV_VIRT SRV_CPU SRV_RAM SRV_RAM_FREE SRV_DISK SRV_LOAD SRV_STEAL \
    SRV_IP SRV_IP6 SRV_CC SRV_COLO SRV_ORG SRV_NGINX SRV_DOCKER SRV_NODE SRV_NODE_NET SRV_XUI SRV_CORE_PORTS SRV_P80 SRV_P443 SRV_NTP
  passport
  need_os
  if [ -z "$ACTION" ]; then
    if [ "$ANY_OPT" = 1 ] || [ "$YES" = 1 ]; then ACTION=install
    else manual_menu; fi
  fi
  [ "$DRY" = 1 ] && { nl; printf '  %s  %sничего не меняю — только показываю, что сделал бы%s\n' "$(badge 'ХОЛОСТОЙ ХОД' w)" "$M" "$Z"; }
  declare -F "act_${ACTION}" >/dev/null || die "в этом установщике нет действия «${ACTION}»"
  "act_${ACTION}"
  manual_footer
  local rc=0
  [ "$ACTION" = node ] && [ "${NODE_FAILED:-0}" = 1 ] && rc=1
  [ "$ACTION" = check ] && [ "${CK_BAD:-0}" -gt 0 ] && rc=2
  manual_result "$rc"
  exit "$rc"
}

CDN_SLUG=yandex-cdn
CDN_XRAY_MIN=26.3.27   # ядро ноды для схемы: полигон 29.09: 26.3.27 (нода 2.7.0) ок, 26.2.6 (2.6.1) — трафика нет
CDN_NAME="Yandex Cloud CDN"
CDN_SCRIPT=manual-yandex-cdn.sh
CDN_MANUAL=yandex-cdn
CDN_TITLE="нода Remnawave за CDN Яндекса"
CDN_SUB="nginx-origin · Let's Encrypt · keepalive · отдача в заголовках"
CDN_RGB="255 219 77"; CDN_FG="20 20 20"
CHAIN=( "клиент|:443 TLS" "эдж Яндекса|yccdn" "nginx :443|origin" "Xray XHTTP|127.0.0.1" "интернет|выход" )

DOMAIN=""; CDN_DOMAIN=""; EMAIL=""; PORT=""; SOCKET=""; XPATH=""; MASK=""; DECOY=""
FRONT=""; DEST_PORT=""; CERT_MODE=""; CERT_FILE=""; KEY_FILE=""; CDN_CERT=""
DROP=""; TUNE=""; MSS=""; MTU=""; ORIGIN_HTTP=""; NO_NODE=""; FORCE_DNS=""
NODE_IMAGE=""; PANEL_IP=""; SERVER=""; Y_CT_STOP=""; SECRET_FILE=""; UNINSTALL_NODE=""; RESTORE_DIR=""
CK_EXT=""; CK_EDGE=""; CK_SUB=""; CK_RENEW=""; CK_DEEP=""; CK_EXIT=""; REMOTE=""
PAD_HEADER="X-Cache"; INB_TAG=""; NODE_PORT_SET=0; PORT_SET=0; SOCKET_SET=0
DECOY_DIR=/var/www/manual-decoy
YC_ACCESS_LOG=/var/log/nginx/access.log
YC_OLD_STATE=/root/.manual-yandex
YC_MSS_UNIT=/etc/systemd/system/manual-mss.service
YC_CT_FILE=/etc/manual/yandex-cdn-stopped-container
YC_XRAY_MIN=26.3.27
YC_UP_KEY="X-Request-Trace"; YC_UP_BYTES=24000; YC_UP_GAP=10; YC_HDR_MAX=65536; YC_NGX_HDR="8 64k"
YC_EDGES="188.72.103.3 188.72.103.4 188.72.110.3 188.72.110.4 188.72.110.5 188.72.110.17 188.72.110.23 188.72.110.24 188.72.110.34 188.72.110.35 188.72.110.36 188.72.110.50 188.72.110.51 188.72.110.52 188.72.111.2 188.72.111.7 188.72.111.8 188.72.111.18 188.72.111.19 188.72.111.20 188.72.111.35 188.72.111.36 188.72.111.37 188.72.111.50 188.72.111.51 188.72.111.52"

OPTS=(
  "--origin|DOMAIN|node.example.ru|домен origin, A-запись на этот сервер (старое имя --domain)"
  "--cdn|CDN_DOMAIN|cdn.example.ru|домен раздачи, CNAME на Яндекс; можно позже (старое --cdn-domain)"
  "--email|EMAIL|me@example.ru|почта для Let's Encrypt"
  "--port|PORT|4443|порт инбаунда на 127.0.0.1 (иначе из живого ядра или 4443)"
  "--socket|SOCKET|/dev/shm/xhttp.socket|хоп nginx → ядро через unix-сокет вместо порта"
  "--mask|MASK|off|off — всё в туннель · root — «ok» на / · path · sessions"
  "--path|XPATH|/api/v2/sync/|путь туннеля для --mask=path"
  "--decoy|DECOY|stub|сайт для масок path/sessions: stub или selfsteal"
  "--front|FRONT|nginx|кто держит :443: nginx или reality (nginx за Reality)"
  "--server|SERVER|system|nginx: system — из apt; docker — уйти с контейнера cdn-nginx"
  "--dest-port|DEST_PORT|8443|порт nginx на 127.0.0.1 для --front=reality"
  "--cert|CERT_MODE|le|сертификат origin: le — Let's Encrypt, own — свои файлы"
  "--cert-file|CERT_FILE|/путь/fullchain.pem|свой сертификат (с --cert=own)"
  "--key-file|KEY_FILE|/путь/privkey.pem|ключ к нему (с --cert=own)"
  "--cdn-cert|CDN_CERT|le|запасной сертификат домена раздачи через сам CDN"
  "--secret-key-file|SECRET_FILE|/root/compose.yml|ключ ноды из файла (можно docker-compose.yml)"
  "--tag|INB_TAG|YANDEX_CDN|тег инбаунда (VLESS_XHTTP_CDN); в панели теги не повторяются"
  "--node-image|NODE_IMAGE|remnawave/node:latest|образ ноды: тег под версию панели"
  "--panel-ip|PANEL_IP|1.2.3.4|порт ноды открыть только для IP панели"
  "--mtu|MTU|1280|вместе с --mss-clamp: MTU основного интерфейса"
  "--sub|CK_SUB|https://sub.example.ru/…|для --check: живой туннель по подписке"
)
SWITCHES=(
  "--drop-bots|DROP=1|заглушка для чужих Host и голого IP (по умолчанию да)"
  "--no-drop|DROP=0|без заглушки (оно же --no-drop-bots)"
  "--no-tune|TUNE=0|не трогать ядро и лимиты nginx"
  "--mss-clamp|MSS=1|подрезка MSS: лечит обрывы больших загрузок, когда в сети маленький MTU"
  "--origin-http|ORIGIN_HTTP=1|:80 тоже ведёт в туннель — только для диагностики"
  "--no-node|NO_NODE=1|не ставить и не трогать remnanode"
  "--force-dns|FORCE_DNS=1|продолжать, даже если DNS origin смотрит не сюда"
  "--inbound-json|ACTION=inbound|напечатать JSON профиля для панели и выйти"
  "--fix-port|ACTION=fixport|перевести nginx на порт живого инбаунда"
  "--renew-fix|ACTION=renewfix|продление сертификата → webroot + хук nginx"
  "--node-only|ACTION=node|только нода: ключ из панели → remnanode → панель подключилась"
  "--uninstall-node|UNINSTALL_NODE=1|при откате остановить и remnanode"
  "--ext|CK_EXT=1|для --check: виден ли origin из РФ (check-host.net)"
  "--edge-scan|CK_EDGE=1|для --check: какие эджи Яндекса отвечают отсюда"
  "--renew-test|CK_RENEW=1|для --check: пробное продление certbot --dry-run"
  "--deep|CK_DEEP=1|для --check --sub: инбаунд напрямую, мимо nginx и CDN"
  "--tunnel|ACTION=tunnel|только проверка трафика через CDN: живой клиент Xray через эдж"
  "--no-tunnel|CK_TUNNEL=0|--check без живого трафика через CDN"
  "--remote|REMOTE=1|--check с любой машины, без пунктов про сервер"
  "--exit-code|CK_EXIT=1|для --check: код выхода 3, если есть ошибки"
)
MENU=(
  "install|Установить или починить|nginx, сертификат, нода, тюнинг — повторный запуск чинит сломанное"
  "check|Проверить|сервер, сертификаты, Яндекс, подключение панели"
  "params|Что вписать в Яндекс и панель|ресурс CDN, DNS, профиль, нода, хост"
  "uninstall|Откат|вернуть всё, как было до первого запуска"
)
MENU_NOTE="редкие действия (нода, тюнинг, запасной сертификат): --help"
EXAMPLES=(
  "bash manual-yandex-cdn.sh"
  "bash manual-yandex-cdn.sh --origin=node.example.ru --email=me@example.ru"
  "bash manual-yandex-cdn.sh --mask=path --path=/api/v2/sync/"
  "bash manual-yandex-cdn.sh --front=reality --dest-port=8443"
  "bash manual-yandex-cdn.sh --check --ext"
  "bash manual-yandex-cdn.sh --inbound-json > profile.json"
)

eval "$(declare -f manual_parse | sed '1s/^manual_parse /_lib_manual_parse /')"
manual_parse(){
  local a out=() nodeonly=1
  for a in "$@"; do
    case "$a" in
      --node|--node-only|--secret-key=*|--secret-key-file=*|--node-port=*|--panel-ip=*|--node-image=*|--tag=*|--no-anim|--yes|-y|--dry-run) ;;
      *) nodeonly=0 ;;
    esac
    case "$a" in
      --domain=*) out+=("--origin=${a#*=}") ;;
      --domain) out+=(--origin) ;;
      --cdn-domain=*) out+=("--cdn=${a#*=}") ;;
      --cdn-domain) out+=(--cdn) ;;
      --no-drop-bots) out+=(--no-drop) ;;
      --tune-only) out+=(--tune) ;;
      --restore=*) RESTORE_DIR="${a#*=}"; out+=(--uninstall) ;;
      *) out+=("$a") ;;
    esac
  done
  _lib_manual_parse ${out[@]+"${out[@]}"}
  [ -n "$NODE_PORT" ] && NODE_PORT_SET=1
  [ -n "$PORT" ] && PORT_SET=1; [ -n "$SOCKET" ] && SOCKET_SET=1
  [ "${CERT_MODE:-}" = existing ] && CERT_MODE=own
  _y_enum MASK "off root path sessions"; _y_enum FRONT "nginx reality"; _y_enum DECOY "stub selfsteal"
  _y_enum CERT_MODE "le own"; _y_enum CDN_CERT "le"; _y_enum SERVER "system docker"
  [ -n "${SECRET_KEY:-}" ] && [ -z "$NODE_SECRET" ] && NODE_SECRET="$SECRET_KEY"
  if [ "$NO_NODE" != 1 ] && [ -n "${SECRET_FILE}${NODE_SECRET}" ]; then NODE=1; fi
  if [ -z "$ACTION" ] && [ "$NODE" = 1 ] && [ "$nodeonly" = 1 ] && [ "$NO_NODE" != 1 ] \
     && { [ -f "$(state_file)" ] || [ -f "$YC_OLD_STATE" ]; }; then ACTION=node; fi
  if [ -z "$ACTION" ]; then
    if [ -n "${CK_EXT}${CK_EDGE}${CK_SUB}${CK_RENEW}${CK_DEEP}${REMOTE}${CK_EXIT}" ]; then ACTION=check
    elif [ -n "$UNINSTALL_NODE" ] || [ -n "$RESTORE_DIR" ]; then ACTION=uninstall
    elif [ "$CDN_CERT" = le ]; then ACTION=cdncert; fi
  fi
  [ "$REMOTE" = 1 ] && ACTION=check
  if [ "$ACTION" = inbound ]; then
    { state_load || true; } 2>/dev/null
    [ "$(id -u)" = 0 ] && { YES=1 y_live_pick >/dev/null 2>&1 || true; }
    PORT="${PORT:-4443}"; XPATH="${XPATH:-/}"
    profile_json; exit 0
  fi
  return 0
}
eval "$(declare -f bk_restore | sed '1s/^bk_restore /_lib_bk_restore /')"
bk_restore(){
  local d="${1:-}" rc
  _lib_bk_restore "$@"; rc=$?
  if [ "$rc" = 0 ] && [ -n "$d" ] && [ "$d" = "${BK_DIR:-}" ] && [ "${TXN:-0}" = 1 ] && [ -d "$d" ]; then
    mv -f "$d" "${d}.undone" 2>/dev/null && BK_DIR="${d}.undone"
  fi
  return $rc
}
eval "$(declare -f need_dig | sed '1s/^need_dig /_lib_need_dig /')"
need_dig(){ has dig && return 0; [ "$DRY" = 1 ] && return 1; _lib_need_dig; }

_y_enum(){  # _y_enum ПЕРЕМЕННАЯ "допустимые значения"
  local v="${!1:-}"
  [ -z "$v" ] && return 0
  [[ " $2 " == *" $v "* ]] && return 0
  die "непонятное значение «${v}»" "допустимо: $2"
}

need_root(){
  [ "${REMOTE:-0}" = 1 ] && return 0
  [ "$(id -u)" = 0 ] || die "нужен root" "повтори так: sudo bash $(basename "$0") ${MANUAL_ARGS:-}"
}
eval "$(declare -f need_os | sed '1s/^need_os /_lib_need_os /')"
need_os(){ [ "${REMOTE:-0}" = 1 ] && return 0; _lib_need_os; need_space; }
eval "$(declare -f passport | sed '1s/^passport /_lib_passport /')"
passport(){
  [ "${REMOTE:-0}" = 1 ] && { info "проверка с этой машины, серверные пункты пропускаю"; return 0; }
  _lib_passport
  y_mem_warn
}
y_mem_warn(){
  local mem swp
  mem=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
  swp=$(awk '/SwapTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
  if [ "${mem:-0}" -gt 0 ] && [ "$mem" -lt 1900 ] && [ "${swp:-0}" -lt 256 ]; then
    warn "памяти ${mem} МБ и нет свопа: при нехватке ядро убьёт ноду, и она встанет с пустым конфигом"
    sub "добавь своп на 1–2 ГБ: fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile"
  fi
  return 0
}

eval "$(declare -f state_load | sed '1s/^state_load /_lib_state_load /')"
state_load(){
  _lib_state_load && { INB_TAG="${INB_TAG:-VLESS_XHTTP_CDN}"; return 0; }
  INB_TAG="${INB_TAG:-VLESS_XHTTP_CDN}"
  [ -r "$YC_OLD_STATE" ] || return 1
  local d c p
  d=$(sed -n 's/^DOMAIN=//p' "$YC_OLD_STATE" | head -1); c=$(sed -n 's/^CDN=//p' "$YC_OLD_STATE" | head -1)
  p=$(sed -n 's/^PORT=//p' "$YC_OLD_STATE" | head -1)
  [ -z "$DOMAIN" ] && DOMAIN="$d"; [ -z "$CDN_DOMAIN" ] && CDN_DOMAIN="$c"; [ -z "$PORT" ] && PORT="$p"
  return 0
}
y_state_save(){
  state_save DOMAIN CDN_DOMAIN EMAIL PORT SOCKET XPATH MASK DECOY FRONT DEST_PORT CERT_MODE CERT_FILE KEY_FILE \
    DROP TUNE MSS MTU ORIGIN_HTTP NODE_PORT NODE_IMAGE PANEL_IP INB_TAG
}

y_core_pids(){ { pgrep -x rw-core; pgrep -x xray; pgrep -f 'xray-linux-[a-z0-9]+ ' ; } 2>/dev/null | awk '!s[$0]++'; }

y_live_config(){
  local out pid cfg cwd
  out="$(live_config 2>/dev/null)"
  if [ -n "$out" ] && [ "${out#\{}" != "$out" ]; then printf '%s' "$out"; return 0; fi
  for pid in $(y_core_pids); do
    cfg=$(tr '\0' '\n' <"/proc/$pid/cmdline" 2>/dev/null | awk 'p{print; exit} /^(-c|-config|--config)$/{p=1} /^(-c|-config|--config)=/{sub(/^[^=]*=/,""); print; exit}')
    [ -n "$cfg" ] || continue
    case "$cfg" in /*) ;; *) cwd=$(readlink "/proc/$pid/cwd" 2>/dev/null); cfg="${cwd}/${cfg}" ;; esac
    if [ -r "/proc/$pid/root$cfg" ]; then cat "/proc/$pid/root$cfg"; return 0; fi
  done
  [ -r /usr/local/x-ui/bin/config.json ] && { cat /usr/local/x-ui/bin/config.json; return 0; }
  return 1
}

y_live_rows(){
  has python3 || return 2
  y_live_config | python3 -c '
import json,sys
try: c=json.load(sys.stdin)
except Exception: sys.exit(2)
for i in c.get("inbounds") or []:
    ss=i.get("streamSettings") or {}
    net=(ss.get("network") or "")
    if net in ("xhttp","splithttp"):
        x=ss.get("xhttpSettings") or ss.get("splithttpSettings") or {}
        ex=x.get("extra") if isinstance(x.get("extra"),dict) else {}
        top=lambda k,d="": x.get(k) if x.get(k) not in (None,"") else ex.get(k,d)
        ext=lambda k,d="": ex.get(k) if ex.get(k) not in (None,"") else x.get(k,d)
        rng=lambda v: str(v).split("-")[-1] if not isinstance(v,dict) else v.get("to",v.get("from",""))
        print("|".join(str(v) for v in ["X",i.get("tag",""),i.get("listen","0.0.0.0"),i.get("port",""),
            top("path","/"),top("mode","auto"),ss.get("security","none"),ext("uplinkHTTPMethod","POST"),
            ext("xPaddingHeader",""),x.get("host","") or "",1 if ex else 0,
            ext("uplinkDataPlacement","auto"),rng(ext("scMaxEachPostBytes",1000000)),ext("serverMaxHeaderBytes",8192),ext("uplinkDataKey","")]))
    rs=ss.get("realitySettings")
    if ss.get("security")=="reality" and isinstance(rs,dict):
        print("|".join(str(v) for v in ["R",i.get("tag",""),i.get("port",""),rs.get("dest","") or "",
            rs.get("target","") or "",",".join(rs.get("serverNames") or [])]))
fs=""
for o in c.get("outbounds") or []:
    if o.get("protocol")=="freedom":
        fs=(o.get("settings") or {}).get("domainStrategy","") or "AsIs"; break
print("O|%s|%s" % (fs, (c.get("dns") or {}).get("queryStrategy","") or ""))
' 2>/dev/null
}

LIVE_SRC=""; LIVE_TAG=""; LIVE_LISTEN=""; LIVE_PORT=""; LIVE_PATH=""; LIVE_MODE=""; LIVE_SEC=""
LIVE_METHOD=""; LIVE_PAD=""; LIVE_HOST=""; LIVE_EXTRA=""; LIVE_UPPL=""; LIVE_UPMAX=""; LIVE_HDRMAX=""; LIVE_UPKEY=""; LIVE_N=0; LIVE_OUT=""; LIVE_DNS=""; Y_PORT_WAS=""
LIVE_R_TAG=""; LIVE_R_PORT=""; LIVE_R_DEST=""; LIVE_R_TARGET=""; LIVE_R_SNI=""
XRAY_VER=""; XUI=""; XUI_VER=""

y_live_pick(){
  local rows xr n=0 opts=() r pick="" t lis port
  LIVE_SRC=""; LIVE_N=0
  if [ "${PORT_SET:-0}" = 0 ]; then case "$PORT" in 53|61000|"${NODE_PORT:-2222}") PORT="" ;; esac; fi
  rows="$(y_live_rows 2>/dev/null)"
  IFS='|' read -r _ LIVE_OUT LIVE_DNS <<<"$(grep '^O|' <<<"$rows" | head -1)"
  IFS='|' read -r _ LIVE_R_TAG LIVE_R_PORT LIVE_R_DEST LIVE_R_TARGET LIVE_R_SNI <<<"$(grep '^R|' <<<"$rows" | awk -F'|' '$3==443' | head -1)"
  xr="$(grep '^X|' <<<"$rows")"
  if [ -z "$xr" ]; then
    [ -n "$rows" ] && return 1
    port="$(core_ports_lo | grep -vxE "53|61000|62789|10085|${NODE_PORT:-2222}|${DEST_PORT:-8443}" | sort -n | head -1)"
    [ -n "$port" ] || return 1
    LIVE_SRC=ports; LIVE_PORT="$port"; LIVE_LISTEN=127.0.0.1; LIVE_N=1
    [ -z "$PORT" ] && [ -z "$SOCKET" ] && PORT="$port"
    return 0
  fi
  while IFS= read -r r; do n=$((n+1)); opts+=("$r"); done <<<"$xr"
  LIVE_N=$n
  if [ "$n" -gt 1 ]; then
    for r in "${opts[@]}"; do
      IFS='|' read -r _ t lis port _ <<<"$r"
      { [ -n "$PORT" ] && [ "$port" = "$PORT" ]; } || { [ -n "$SOCKET" ] && [ "${lis%%,*}" = "$SOCKET" ]; } || [ "$t" = "$INB_TAG" ] && { pick="$r"; break; }
    done
    if [ -z "$pick" ]; then
      local ch="" list=() i=0 def="" sec
      for r in "${opts[@]}"; do i=$((i+1)); IFS='|' read -r _ t lis port _ _ sec _ <<<"$r"; list+=("${i}|${t} — ${lis}:${port}|")
        if [ -z "$def" ] && [ "$sec" = none ]; then case "$lis" in 127.*|/*|@*) def="$i" ;; esac; fi
      done
      def="${def:-1}"
      choose ch "у ядра несколько XHTTP-инбаундов — какой пустить через Яндекс?" "$def" "${list[@]}"
      pick="${opts[$((ch-1))]}"
    fi
  else pick="${opts[0]}"; fi
  IFS='|' read -r _ LIVE_TAG LIVE_LISTEN LIVE_PORT LIVE_PATH LIVE_MODE LIVE_SEC LIVE_METHOD LIVE_PAD LIVE_HOST LIVE_EXTRA LIVE_UPPL LIVE_UPMAX LIVE_HDRMAX LIVE_UPKEY <<<"$pick"
  LIVE_SRC=config
  Y_PORT_WAS=""
  if [ "${PORT_SET:-0}" = 0 ] && [ "${SOCKET_SET:-0}" = 0 ]; then
    case "$LIVE_LISTEN" in
      /*|@*) [ -n "$PORT$SOCKET" ] && [ "$SOCKET" != "${LIVE_LISTEN%%,*}" ] && Y_PORT_WAS="${SOCKET:-$PORT}"
             SOCKET="${LIVE_LISTEN%%,*}"; PORT="" ;;
      *) [ -n "$PORT$SOCKET" ] && [ "$PORT" != "$LIVE_PORT" ] && Y_PORT_WAS="${SOCKET:-$PORT}"
         PORT="$LIVE_PORT"; SOCKET="" ;;
    esac
  fi
  return 0
}

y_xray_version(){
  local pid v=""
  for pid in $(y_core_pids); do
    v=$(timeout 5 "/proc/$pid/exe" version 2>/dev/null | grep -oE 'Xray [0-9]+\.[0-9]+\.[0-9]+' | head -1)
    [ -n "$v" ] || v=$(timeout 5 "/proc/$pid/exe" -version 2>/dev/null | grep -oE 'Xray [0-9]+\.[0-9]+\.[0-9]+' | head -1)
    [ -n "$v" ] && break
  done
  if [ -z "$v" ] && has docker && docker inspect remnanode >/dev/null 2>&1; then
    v=$(timeout 8 docker exec remnanode rw-core version 2>/dev/null | grep -oE 'Xray [0-9]+\.[0-9]+\.[0-9]+' | head -1)
    [ -n "$v" ] || v=$(timeout 8 docker exec remnanode xray version 2>/dev/null | grep -oE 'Xray [0-9]+\.[0-9]+\.[0-9]+' | head -1)
  fi
  XRAY_VER="${v#Xray }"
  if systemctl is-active --quiet x-ui 2>/dev/null; then
    XUI=1
    local b; b=$(ls /usr/local/x-ui/bin/xray-linux-* 2>/dev/null | head -1)
    [ -n "$b" ] && XUI_VER=$(timeout 5 "$b" version 2>/dev/null | grep -oE 'Xray [0-9]+\.[0-9]+\.[0-9]+' | head -1 | sed 's/^Xray //')
    [ -z "$XRAY_VER" ] && XRAY_VER="$XUI_VER"
  fi
  return 0
}

y_inspect_inbound(){  # y_inspect_inbound [ck] — с ck пишет в счёт проверки
  local f_ok=ok f_w=warn f_b=bad
  [ "${1:-}" = ck ] && { f_ok=ck_ok; f_w=ck_warn; f_b=ck_bad; }
  if [ "$LIVE_SRC" = ports ]; then
    $f_w "ядро слушает 127.0.0.1:${LIVE_PORT}, но его конфиг отсюда не прочитать — сверь инбаунд в панели сам"
    return 0
  fi
  [ "$LIVE_SRC" = config ] || return 0
  $f_ok "инбаунд ${LIVE_TAG}: ${LIVE_LISTEN}:${LIVE_PORT}, path ${LIVE_PATH}, ${LIVE_MODE}, аплинк ${LIVE_METHOD}"
  case "$LIVE_LISTEN" in
    127.0.0.1|localhost|::1) ;;
    /*|@*) [[ "$LIVE_LISTEN" == *,0666 ]] || { $f_b "сокет ${LIVE_LISTEN} без прав 0666 — nginx получит 502"; ck_fix "в профиле: \"listen\": \"${LIVE_LISTEN%%,*},0666\""; } ;;
    *) $f_w "инбаунд слушает ${LIVE_LISTEN}: порт ${LIVE_PORT} виден из интернета мимо nginx"; ck_fix "в профиле поставь \"listen\": \"127.0.0.1\"" ;;
  esac
  [ "$LIVE_SEC" = none ] || { $f_b "у инбаунда security ${LIVE_SEC}: за nginx нужен none, TLS снимает nginx"; ck_fix "в профиле: \"security\": \"none\""; }
  [ "$LIVE_MODE" = packet-up ] || { $f_b "режим ${LIVE_MODE}: Яндекс держит только packet-up, stream-up и stream-one рвутся на эдже"; ck_fix "в профиле и в extra: \"mode\": \"packet-up\""; }
  case "$LIVE_METHOD" in
    GET) ;;
    HEAD) $f_b "аплинк HEAD: через Яндекс проверена и работает схема с GET — с HEAD данные от клиента могут не дойти"
          ck_fix "в extra инбаунда: \"uplinkHTTPMethod\": \"GET\"" ;;
    *) $f_b "аплинк ${LIVE_METHOD}: Яндекс пропускает только GET и HEAD, ${LIVE_METHOD} получит 405 — туннель не встанет"
       ck_fix "в extra инбаунда: \"uplinkHTTPMethod\": \"GET\"" ;;
  esac
  [ "$LIVE_EXTRA" = 1 ] || { $f_w "у инбаунда нет extra: клиент получит его только с хоста"; ck_fix "на хосте в поле xHTTP extra впиши mode packet-up, uplinkHTTPMethod GET и паддинг"; }
  y_inspect_uplink "$f_ok" "$f_b"
  if [ -n "$LIVE_HOST" ] && [ "$LIVE_HOST" != "${CDN_DOMAIN:-}" ]; then
    $f_w "в инбаунде зашит host ${LIVE_HOST} — клиент понесёт его, если Host на хосте пуст"
    ck_fix "убери host из xhttpSettings инбаунда или впиши на хосте Host = ${CDN_DOMAIN:-домен раздачи}"
  fi
  local want="${XPATH:-/}"
  if [ "${MASK:-off}" != path ] && [ "$LIVE_PATH" != / ]; then
    $f_w "path инбаунда ${LIVE_PATH}, а nginx шлёт в ядро всё подряд — туннель работает, но проще path \"/\""
  elif [ "${MASK:-off}" = path ] && [ "${LIVE_PATH%/}/" != "${want%/}/" ]; then
    $f_b "path инбаунда ${LIVE_PATH}, а nginx ведёт в туннель только ${want}"; ck_fix "путь совпадает в трёх местах: инбаунд = nginx = хост"
  fi
  if [ -n "$XRAY_VER" ]; then
    if ver_ge "$XRAY_VER" "$YC_XRAY_MIN"; then $f_ok "Xray ${XRAY_VER}: GET-аплинк и отдачу в заголовках умеет"
    else $f_b "Xray ${XRAY_VER}: GET-аплинк с отдачей в заголовках — с ${YC_XRAY_MIN}, на этой версии туннель молча не встанет"; ck_fix "обнови образ ноды (или ядро 3x-ui) до ${YC_XRAY_MIN}+"; fi
  fi
  return 0
}

y_inspect_uplink(){  # y_inspect_uplink ok-функция bad-функция
  local f_ok="$1" f_b="$2" up="${LIVE_UPMAX:-1000000}" hm="${LIVE_HDRMAX:-8192}"
  [ -n "$LIVE_UPPL" ] && [ "$LIVE_EXTRA" = 1 ] || return 0
  if [ "$LIVE_UPPL" != header ]; then
    $f_b "отдача в теле GET (uplinkDataPlacement ${LIVE_UPPL}): Яндекс режет такие запросы (413) — пинг есть, трафика нет"
    ck_fix "в extra инбаунда: \"uplinkDataPlacement\": \"header\", \"uplinkDataKey\": \"${YC_UP_KEY}\", \"scMaxEachPostBytes\": ${YC_UP_BYTES}, \"scMinPostsIntervalMs\": ${YC_UP_GAP}, \"serverMaxHeaderBytes\": ${YC_HDR_MAX}"
    return 0
  fi
  $f_ok "отдача в заголовках: пакет до ${up} байт, ядро принимает заголовки до ${hm} байт"
  [[ "$up" =~ ^[0-9]+$ ]] && [ "$up" -gt 30000 ] && { $f_b "пакет отдачи ${up} байт не влезет в заголовки Яндекса"; ck_fix "в extra инбаунда: \"scMaxEachPostBytes\": ${YC_UP_BYTES}"; }
  [[ "$hm" =~ ^[0-9]+$ ]] && [ "$hm" -lt 40000 ] && { $f_b "ядро примет заголовки только до ${hm} байт — пакеты отдачи получат 431"; ck_fix "в extra инбаунда: \"serverMaxHeaderBytes\": ${YC_HDR_MAX}"; }
  return 0
}

y_owner_kind(){
  case "$1" in
    ''|nginx) printf nginx ;;
    rw-core|xray|xray-linux*) printf core ;;
    *) printf other ;;
  esac
}
y_ngx_ct(){
  has docker || return 0
  docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null | \
    awk '$1=="cdn-nginx" || tolower($2) ~ /(^|\/)(nginx|openresty)(:|$)/ {print $1; exit}'
}
y_caddy_name(){ has docker && docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null | grep -i caddy | awk '{print $1}' | head -1; }

y_old_s_files(){
  local f
  for f in /etc/nginx/conf.d/00-xray-upstream.conf /etc/nginx/conf.d/01-drop-bots.conf; do
    [ -f "$f" ] && grep -q 'Manual' "$f" && printf '%s\n' "$f"
  done
  if [ -e /etc/nginx/sites-enabled/default ] && grep -q 'proxy_pass http://xray_xhttp' /etc/nginx/sites-enabled/default 2>/dev/null; then
    printf '%s\n' /etc/nginx/sites-enabled/default
  fi
  return 0
}

y_guess_domain(){
  local d mine n=0 hit=""
  mine="$(my_addrs)"
  for d in /etc/letsencrypt/live/*/; do
    d="$(basename "$d")"; [ "$d" = README ] && continue; [ "$d" = '*' ] && continue
    if dns_a "$d" 2>/dev/null | grep -qxF -f <(printf '%s\n' "$mine"); then hit="$d"; n=$((n+1)); fi
  done
  [ "$n" = 1 ] && printf '%s' "$hit"
  return 0
}
y_guess_email(){
  grep -rhoE '"mailto:[^"]+' /etc/letsencrypt/accounts/*/directory/*/regr.json 2>/dev/null | head -1 | sed 's/^"mailto://'
}
y_acmesh_cert(){  # → «fullchain|key» или пусто
  local d="$1" dir c k
  for dir in "/root/cert/$d" "/root/.acme.sh/${d}_ecc" "/root/.acme.sh/$d"; do
    [ -d "$dir" ] || continue
    c=""; k=""
    for c in "$dir/fullchain.pem" "$dir/fullchain.cer" "$dir/cert.pem"; do [ -s "$c" ] && break; c=""; done
    for k in "$dir/privkey.pem" "$dir/private.key" "$dir/${d}.key" "$dir/key.pem"; do [ -s "$k" ] && break; k=""; done
    [ -n "$c" ] && [ -n "$k" ] && { printf '%s|%s' "$c" "$k"; return 0; }
  done
  return 1
}
y_dig(){ has dig || return 1; dig +short +time=3 +tries=1 "$@" 2>/dev/null | grep -v '^;' | grep -v '^[[:space:]]*$'; }
y_cname_chain(){ y_dig "$1" CNAME; y_dig "$1" | grep -E '\.$'; }
y_issuer(){
  local i; i=$(openssl x509 -noout -issuer -in "$1" 2>/dev/null)
  if grep -q 'O *=' <<<"$i"; then sed 's/.*O *= *//; s/,.*//' <<<"$i"; else sed 's/.*CN *= *//; s/,.*//' <<<"$i"; fi
}
ngx_alerts(){ local n; n=$(grep -c 'worker_connections are not enough' /var/log/nginx/error.log 2>/dev/null); printf '%s' "${n:-0}"; }
y_iface(){ ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'; }
y_mtu(){ local i; i="$(y_iface)"; [ -n "$i" ] && cat "/sys/class/net/$i/mtu" 2>/dev/null; }

y_up_target(){ if [ -n "$SOCKET" ]; then printf 'unix:%s' "$SOCKET"; else printf '127.0.0.1:%s' "$PORT"; fi; }
y_decoy_root(){
  if [ "${DECOY:-stub}" = selfsteal ] && [ -s /var/www/selfsteal/index.html ]; then printf '/var/www/selfsteal'
  else printf '%s' "$DECOY_DIR"; fi
}
_y_proxy(){
  cat <<NGX
        proxy_pass http://${NGX_UPNAME};
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        # ни nginx, ни Яндекс ничего не копят и не кешируют: иначе туннель встаёт колом
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_cache off;
        add_header Cache-Control "no-store, no-cache, must-revalidate" always;
        add_header X-Accel-Buffering "no" always;

        client_max_body_size 0;
        client_body_timeout 3600s;
        proxy_connect_timeout 10s;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        send_timeout 3600s;
NGX
}
_y_acme(){
  cat <<NGX
    # проверяющий Яндекса и Let's Encrypt ходят за файлом сюда — в туннель его не пускаем
    location ^~ /.well-known/acme-challenge/ {
        root ${WEBROOT};
        default_type "text/plain";
        try_files \$uri =404;
    }
NGX
}
_y_decoy_loc(){
  cat <<NGX

    # сайт-обманка: no-store обязателен — Яндекс иначе залипает на кеше корня
    location / {
        root $(y_decoy_root);
        index index.html;
        try_files \$uri \$uri/ =404;
        add_header Cache-Control "no-store" always;
    }
NGX
}
_y_locations(){
  _y_acme
  case "${MASK:-off}" in
    root)
      printf '\n    # голый корень — «ok» вместо 400 ядра; туннель ходит на /<сессия>, сюда не попадает\n'
      printf '    location = / {\n        default_type text/plain;\n        add_header Cache-Control "no-store" always;\n        return 200 "ok\\n";\n    }\n'
      printf '\n    location / {\n'; _y_proxy; printf '    }\n' ;;
    path)
      printf '\n    # туннель — только на своём пути, он же path в инбаунде и на хосте\n'
      printf '    location ^~ %s {\n' "$XPATH"; _y_proxy; printf '    }\n'
      _y_decoy_loc ;;
    sessions)
      printf '\n    # туннель — только пути сессий XHTTP: /<uuid> (вниз) и /<uuid>/<номер> (вверх)\n'
      printf '    location ~ "^/[0-9a-fA-F-]{36}(/[0-9]+)?$" {\n'; _y_proxy; printf '    }\n'
      _y_decoy_loc ;;
    *)
      printf '\n    location / {\n'; _y_proxy; printf '    }\n' ;;
  esac
}
y_write_origin(){
  ngx_defaults
  local v v6=0 lt h2="" out addr
  v="$(ngx_ver)"; ipv6_on && v6=1
  if [ "${FRONT:-nginx}" = reality ]; then addr="127.0.0.1:${DEST_PORT}"; else addr="443"; fi
  if [ -n "$v" ] && ver_ge "$v" 1.25.1; then lt="listen ${addr} ssl;"; h2="    http2 on;"
  else lt="listen ${addr} ssl http2;"; fi
  out="$(mktemp /tmp/manualngx.XXXXXX)"
  {
    printf '# Manual · %s · origin для XHTTP\n' "$CDN_NAME"
    printf '# сделано установщиком %s v%s, %s — правки руками затрёт повторный запуск\n\n' "$CDN_SCRIPT" "$MANUAL_VER" "$(date '+%F %T')"
    if [ "$NGX_TLS" = 1 ] || [ "$NGX_PLAIN" = proxy ]; then
      cat <<NGX
# пул соединений к ядру: без него каждый запрос packet-up — новое TCP-соединение,
# и порты сервера пачками висят в TIME_WAIT
upstream ${NGX_UPNAME} {
    server $(y_up_target);
    keepalive 512;
    keepalive_requests 1000000;
    keepalive_timeout 300s;
}

NGX
    fi
    printf 'server {\n    listen 80;\n'
    [ "$v6" = 1 ] && printf '    listen [::]:80;\n'
    printf '    server_name %s;\n\n' "$NGX_NAMES"
    case "$NGX_PLAIN" in
      proxy)
        printf '    # ВНИМАНИЕ: :80 тоже ведёт в туннель (--origin-http) — только для диагностики\n'
        printf '    access_log %s combined buffer=64k flush=5s;\n\n' "$YC_ACCESS_LOG"
        _y_locations ;;
      acme)
        _y_acme; printf '\n    location / {\n        return 404;\n    }\n' ;;
      *)
        _y_acme; printf '\n    location / {\n        return 301 https://$host$request_uri;\n    }\n' ;;
    esac
    printf '}\n'
    if [ "$NGX_TLS" = 1 ]; then
      printf '\nserver {\n    %s\n' "$lt"
      [ "$v6" = 1 ] && [ "${FRONT:-nginx}" != reality ] && printf '    %s\n' "${lt/listen /listen [::]:}"
      [ -n "$h2" ] && printf '%s\n' "$h2"
      [ "${FRONT:-nginx}" = reality ] && printf '    # за Reality: :443 держит Xray, чужой TLS он отдаёт сюда (dest = 127.0.0.1:%s)\n' "$DEST_PORT"
      cat <<NGX
    server_name ${NGX_NAMES};

    ssl_certificate     ${CERT_FULL};
    ssl_certificate_key ${CERT_KEY};
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:manualyc:10m;
    ssl_session_timeout 1d;

    access_log ${YC_ACCESS_LOG} combined buffer=64k flush=5s;
NGX
      case "${MASK:-off}" in path|sessions) printf '    error_page 404 /404.html;\n' ;; esac
      printf '\n'; _y_locations
      printf '}\n'
    fi
  } >"$out"
  bk "$NGX_FILE" "$NGX_EN/$(basename "$NGX_FILE")"
  mv -f "$out" "$NGX_FILE"; chmod 644 "$NGX_FILE"
  ln -sf "$NGX_FILE" "$NGX_EN/$(basename "$NGX_FILE")"
}

YC_HDR_CONF="$NGX_CONFD/manual-yandex-headers.conf"
y_hdr_elsewhere(){ grep -ls '^[[:space:]]*large_client_header_buffers' /etc/nginx/nginx.conf "$NGX_CONFD"/*.conf 2>/dev/null | grep -vxF "$YC_HDR_CONF" | head -1; }
y_ngx_old_h2(){ local v; v="$(ngx_ver)"; [ -n "$v" ] && ! ver_ge "$v" 1.19.7; }
y_h2_elsewhere(){ grep -ls "^[[:space:]]*$1" /etc/nginx/nginx.conf "$NGX_CONFD"/*.conf 2>/dev/null | grep -vxF "$YC_HDR_CONF" | head -1; }
y_write_hdrbuf(){
  local other; other="$(y_hdr_elsewhere)"
  bk "$YC_HDR_CONF"
  {
    printf '# Manual · %s · отдача XHTTP в заголовках (Яндекс режет GET с телом)\n' "$CDN_NAME"
    printf '# пакет %s байт = ~32 КБ заголовков; по умолчанию у nginx 8 КБ — ответ 400\n' "$YC_UP_BYTES"
    [ -z "$other" ] && printf 'large_client_header_buffers %s;\n' "$YC_NGX_HDR"
    if y_ngx_old_h2; then
      [ -z "$(y_h2_elsewhere http2_max_field_size)" ] && printf 'http2_max_field_size 16k;\n'
      [ -z "$(y_h2_elsewhere http2_max_header_size)" ] && printf 'http2_max_header_size 64k;\n'
    fi
  } >"$YC_HDR_CONF"
  grep -q '^[a-z]' "$YC_HDR_CONF" || rm -f "$YC_HDR_CONF"
  if [ -n "$other" ]; then
    local was; was="$(grep -m1 -h '^[[:space:]]*large_client_header_buffers' "$other" | sed 's/^[[:space:]]*//')"
    if ! y_hdr_ok; then
      bk "$other"; sed -i -E "s/^([[:space:]]*large_client_header_buffers)[[:space:]]+[^;]+;/\1 ${YC_NGX_HDR};/" "$other"
      warn "лимит заголовков в ${other} был мал (${was}) — поднял до ${YC_NGX_HDR}"
    else sub "лимит заголовков уже задан в ${other}: ${was} — хватает"; fi
  fi
  return 0
}
y_hdr_bytes(){   # общий объём: число буферов × размер (без директивы — 4 × 8k)
  local n v; read -r n v <<<"$(nginx -T 2>/dev/null | awk '/^[[:space:]]*large_client_header_buffers/{gsub(";","");print $2, $3; exit}')"
  n="${n:-4}"; v="${v:-8k}"
  case "$v" in *[kK]) v=$(( ${v%?} * 1024 )) ;; *[mM]) v=$(( ${v%?} * 1048576 )) ;; esac
  printf '%s %s' "$(( n * v ))" "$v"
}
y_hdr_ok(){ local t l; read -r t l <<<"$(y_hdr_bytes)"; [ "${t:-0}" -ge 49152 ] && [ "${l:-0}" -ge 8192 ]; }

y_write_drop(){
  local f="$NGX_CONFD/00-manual-drop.conf" v v6=0 dc dk
  v="$(ngx_ver)"; ipv6_on && v6=1
  bk "$f"
  {
    printf '# Manual · заглушка для чужих Host и голого IP: рвём соединение\n'
    printf '# эдж Яндекса ходит строго с Host = %s, всё остальное — сканеры\n' "$DOMAIN"
    printf 'server {\n    listen 80 default_server;\n'
    [ "$v6" = 1 ] && printf '    listen [::]:80 default_server;\n'
    if [ "${FRONT:-nginx}" = reality ]; then
      printf '    listen 127.0.0.1:%s ssl default_server;\n' "$DEST_PORT"
    else
      printf '    listen 443 ssl default_server;\n'
      [ "$v6" = 1 ] && printf '    listen [::]:443 ssl default_server;\n'
    fi
    printf '    server_name _;\n    access_log off;\n'
    if [ -n "$v" ] && ver_ge "$v" 1.19.4; then
      printf '    ssl_reject_handshake on;\n'
    else
      dc="$MANUAL_HOME/certs/_drop/fullchain.pem"; dk="$MANUAL_HOME/certs/_drop/privkey.pem"
      if [ ! -s "$dc" ]; then
        mkdir -p "$(dirname "$dc")"
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 -subj "/CN=invalid" -keyout "$dk" -out "$dc" >>"$LOG" 2>&1
      fi
      printf '    ssl_certificate %s;\n    ssl_certificate_key %s;\n' "$dc" "$dk"
    fi
    printf '    return 444;\n}\n'
  } >"$f"
}

y_decoy_stub(){
  local d="$DECOY_DIR"
  mkdir -p "$d"
  bk "$d/index.html" "$d/404.html"
  cat >"$d/index.html" <<HTML
<!doctype html>
<html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>${DOMAIN}</title>
<style>body{margin:0;min-height:100vh;display:grid;place-items:center;font:16px/1.5 system-ui,sans-serif;color:#1d2327;background:#f4f5f2}
main{max-width:30rem;padding:2rem}h1{font-size:1.4rem;margin:0 0 .5rem}p{margin:0;color:#5b6570}</style></head>
<body><main><h1>${DOMAIN}</h1><p>Сайт обновляется. Загляните чуть позже.</p></main></body></html>
HTML
  cat >"$d/404.html" <<'HTML'
<!doctype html>
<html lang="ru"><head><meta charset="utf-8"><title>404</title></head>
<body style="font:16px system-ui,sans-serif;padding:3rem;color:#1d2327"><h1>404</h1><p>Страница не найдена.</p></body></html>
HTML
  chmod 755 "$d"; chmod 644 "$d/index.html" "$d/404.html"
}

y_migrate_old(){
  local list f
  list="$(y_old_s_files)"
  [ -n "$list" ] || return 0
  warn "на сервере конфиг прошлого установщика (install-yandex-nginx.sh до 27.09):"
  printf '%s\n' "$list" | sed "s/^/      ${M}│${Z} /"
  if yesno "перенести его в копию и поставить новый?" Y; then
    while read -r f; do [ -n "$f" ] && ngx_disable "$f"; done <<<"$list"
    ok "старые файлы убраны, копии в ${BK_DIR:-$MANUAL_BK_ROOT}"
  else
    warn "оставляю: два upstream и две заглушки могут не пройти nginx -t"
  fi
}

y_ngx_stock_default(){  # файл → 0, если это нетронутая страница nginx из пакета
  local f="$1" body
  body="$(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "$f" 2>/dev/null)"
  grep -qE 'root[[:space:]]+/var/www/html;' <<<"$body" || return 1
  grep -qE 'server_name[[:space:]]+_;' <<<"$body" || return 1
  grep -qE 'proxy_pass|fastcgi_pass|uwsgi_pass|grpc_pass|return[[:space:]]|ssl_certificate|include[[:space:]]+[^;]*(sites|conf\.d)|alias[[:space:]]' <<<"$body" && return 1
  [ "$(grep -cE '^[[:space:]]*server[[:space:]]*\{' <<<"$body")" -le 1 ] || return 1
  return 0
}
eval "$(declare -f ngx_prepare | sed '1s/^ngx_prepare /_lib_ngx_prepare /')"
ngx_prepare(){
  local f
  if [ "${NGX_DROP:-0}" = 1 ]; then
    for f in "$NGX_EN/default" "$NGX_CONFD/default.conf"; do
      [ -e "$f" ] || continue
      grep -qE 'default_server' "$f" 2>/dev/null || continue
      y_ngx_stock_default "$f" && continue
      warn "${f} с default_server изменён руками — это чужой сайт, не трогаю"
      sub "заглушку для чужих Host не ставлю; если это мусор — убери его и запусти снова"
      NGX_DROP=0
    done
  fi
  _lib_ngx_prepare "$@"
}

y_listener_ok(){
  if [ "${FRONT:-nginx}" = reality ]; then ss -H -ltnp "sport = :${DEST_PORT}" 2>/dev/null | grep -q '"nginx"'
  else [ "$(port_owner 443)" = nginx ]; fi
}

y_logrotate(){
  local f=/etc/logrotate.d/nginx sz
  if [ -f "$f" ] && has logrotate; then ok "logrotate для nginx на месте"
  else
    bk "$f"
    cat >"$f" <<'ROT'
/var/log/nginx/*.log {
    daily
    missingok
    rotate 7
    compress
    delaycompress
    notifempty
    create 0640 www-data adm
    sharedscripts
    postrotate
        [ -s /run/nginx.pid ] && kill -USR1 "$(cat /run/nginx.pid)" 2>/dev/null || true
    endscript
}
ROT
    ok "logrotate: логи nginx по дням, 7 копий, сжатие"
  fi
  sz=$(du -m "$YC_ACCESS_LOG" 2>/dev/null | awk '{print $1}')
  [ "${sz:-0}" -gt 1024 ] && warn "access.log уже ${sz} МБ — logrotate подберёт его ночью, место освободится"
  return 0
}

y_mss_on(){
  local ifc ipt ipb cur
  ifc="$(y_iface)"; ipt="$(command -v iptables)"; ipb="$(command -v ip)"
  [ -n "$ifc" ] || { warn "не нашёл основной сетевой интерфейс — подрезку MSS пропускаю"; return 0; }
  [ -n "$ipt" ] || { warn "нет iptables — подрезку MSS пропускаю"; return 0; }
  cur="$(y_mtu)"
  bk "$YC_MSS_UNIT"
  {
    printf '[Unit]\nDescription=Manual · MSS-клэмп для origin за Yandex CDN\nAfter=network-online.target\nWants=network-online.target\n\n'
    printf '[Service]\nType=oneshot\nRemainAfterExit=yes\n'
    printf "ExecStart=/bin/sh -c '%s -t mangle -C POSTROUTING -o %s -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || %s -t mangle -A POSTROUTING -o %s -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu'\n" "$ipt" "$ifc" "$ipt" "$ifc"
    [ -n "$MTU" ] && printf 'ExecStart=%s link set dev %s mtu %s\n' "$ipb" "$ifc" "$MTU"
    printf "ExecStop=/bin/sh -c '%s -t mangle -D POSTROUTING -o %s -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true'\n" "$ipt" "$ifc"
    [ -n "$MTU" ] && [ -n "$cur" ] && printf 'ExecStop=%s link set dev %s mtu %s\n' "$ipb" "$ifc" "$cur"
    printf '\n[Install]\nWantedBy=multi-user.target\n'
  } >"$YC_MSS_UNIT"
  systemctl daemon-reload 2>/dev/null
  if run "подрезка MSS на ${ifc}${MTU:+, MTU ${MTU}}" systemctl enable --now manual-mss.service; then
    ok "большие пакеты между Яндексом и сервером больше не теряются (подрезка MSS)"
  else warn "подрезка MSS не включилась (контейнер без iptables?) — смотри: systemctl status manual-mss"; fi
}
y_mss_off(){
  [ -f "$YC_MSS_UNIT" ] || return 0
  systemctl disable --now manual-mss.service >/dev/null 2>&1 || true
  ok "подрезка MSS снята"
}
y_ct_back(){
  local ct; ct="$(head -1 "$YC_CT_FILE" 2>/dev/null)"
  [ -n "$ct" ] && has docker || { rm -f "$YC_CT_FILE"; return 0; }
  systemctl stop nginx >/dev/null 2>&1; systemctl disable nginx >/dev/null 2>&1
  if docker update --restart=unless-stopped "$ct" >>"$LOG" 2>&1 && docker start "$ct" >>"$LOG" 2>&1; then
    ok "контейнер ${ct} запущен обратно, системный nginx выключен"
  else
    warn "контейнер ${ct} не запустился"; sub "docker start ${ct}; журнал: docker logs ${ct}"
  fi
  rm -f "$YC_CT_FILE"
}
y_on_rollback(){
  ngx_on_rollback
  [ -n "$Y_CT_STOP" ] && y_ct_back
  [ -f "$YC_MSS_UNIT" ] || { systemctl stop manual-mss.service >/dev/null 2>&1; systemctl daemon-reload >/dev/null 2>&1; }
  return 0
}

y_renew_conf(){ printf '/etc/letsencrypt/renewal/%s.conf' "$1"; }
y_renew_auth(){ sed -n 's/^authenticator *= *//p' "$(y_renew_conf "$1")" 2>/dev/null | head -1; }

y_renew_to_webroot(){
  local d="$1" f; f="$(y_renew_conf "$1")"
  [ -f "$f" ] || return 1
  bk "$f"
  sed -i -E 's/^authenticator *= *.*/authenticator = webroot/' "$f"
  sed -i -E '/^installer *= *nginx/d; /^(pre_hook|post_hook) *= *.*(nginx|systemctl|service|docker).*/d' "$f"
  grep -q '^webroot_path' "$f" || sed -i "/^authenticator = webroot/a webroot_path = ${WEBROOT}," "$f"
  grep -q '^\[\[webroot_map\]\]' "$f" || printf '[[webroot_map]]\n%s = %s\n' "$d" "$WEBROOT" >>"$f"
  mkdir -p "$WEBROOT/.well-known/acme-challenge"
  ok "продление ${d}: теперь webroot, nginx при продлении не останавливается"
}

y_renew_hook(){ renew_hook "nginx -t >/dev/null 2>&1 && systemctl reload nginx"; }

y_cert_valid(){  # домен → 0, если живой сертификат LE > 20 дней, покрывает имя и не тестовый
  local f; f="$(le_live "$1")/fullchain.pem"
  local d; d=$(cert_days "$f" 2>/dev/null) || return 1
  y_cert_staging "$f" && [ "${LE_STAGING:-0}" != 1 ] && return 1
  [ "$d" -gt 20 ] && cert_covers "$f" "$1"
}
y_cert_staging(){ openssl x509 -noout -issuer -in "$1" 2>/dev/null | grep -qiE 'staging|fake|\(STG\)'; }

_le_args(){
  printf '%s\n' --non-interactive --agree-tos --no-eff-email
  if [ "${Y_LE_FORCE:-0}" = 1 ]; then printf '%s\n' --force-renewal --break-my-certs; else printf '%s\n' --keep-until-expiring; fi
  [ "$LE_STAGING" = 1 ] && printf '%s\n' --staging; return 0
}
le_ensure(){
  local d="$1" e="$2" how="$3"; shift 3
  local live days rc; live="$(le_live "$d")"
  Y_LE_FORCE=0
  if days=$(cert_days "$live/fullchain.pem") && [ "$days" -gt 20 ] && cert_covers "$live/fullchain.pem" "$d"; then
    if y_cert_staging "$live/fullchain.pem" && [ "${LE_STAGING:-0}" != 1 ]; then
      warn "у ${d} тестовый сертификат (staging) — эдж Яндекса ему не верит, выпускаю настоящий"
      Y_LE_FORCE=1
    else
      ok "сертификат ${d} уже есть, действует ещё ${days} дн. — перевыпускать не нужно"
      CERT_FULL="$live/fullchain.pem"; CERT_KEY="$live/privkey.pem"; return 0
    fi
  fi
  has certbot || pkgs "certbot" certbot
  if [ "$how" = standalone ]; then
    port_free 80 || die ":80 занят ($(port_any_owner 80)) — certbot в режиме standalone не сможет" "освободи :80 на минуту или выбери режим с nginx"
    run "выпускаю сертификат Let's Encrypt для ${d}" _le_standalone "$d" "$e"; rc=$?
  else
    [ "$DRY" = 1 ] || mkdir -p "$WEBROOT/.well-known/acme-challenge"
    run "выпускаю сертификат Let's Encrypt для ${d}" _le_webroot "$d" "$e" "$WEBROOT" "$@"; rc=$?
  fi
  Y_LE_FORCE=0
  if [ "$rc" != 0 ]; then le_explain "$LOG"; y_le_email_hint; return 1; fi
  CERT_FULL="$live/fullchain.pem"; CERT_KEY="$live/privkey.pem"
  [ "$DRY" = 1 ] && return 0
  days=$(cert_days "$CERT_FULL" || echo '?')
  ok "сертификат готов: ${d}, ${days} дн., выпустил $(cert_issuer "$CERT_FULL")"
  [ "$LE_STAGING" = 1 ] && warn "это тестовый сертификат staging — CDN его не примет, только для проверки"
  return 0
}
y_le_email_hint(){
  grep -qiE 'invalid email|contact email|forbidden domain' <(tail -n 60 "$LOG" 2>/dev/null) || return 0
  sub "Let's Encrypt не принял почту ${EMAIL} — укажи настоящую: --email=ты@твой-домен"
}
v_email(){
  [[ "$1" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || { warn "это не email"; return 1; }
  local dom; dom="$(tr 'A-Z' 'a-z' <<<"${1#*@}")"
  if [[ "$dom" =~ (^|\.)example\.[a-z]+$ ]] || [[ "$dom" =~ \.(test|example|invalid|localhost|local)$ ]]; then
    warn "${1} — почта-пример, Let's Encrypt такую не примет: укажи настоящую"; return 1
  fi
  return 0
}

y_cert_step(){
  if [ "$CERT_MODE" = own ]; then
    own_ensure "$CERT_FILE" "$KEY_FILE" "$DOMAIN"
    local iss; iss="$(y_issuer "$CERT_FILE")"
    if [ "$(openssl x509 -noout -issuer -in "$CERT_FILE" 2>/dev/null | sed 's/^issuer= *//')" = "$(openssl x509 -noout -subject -in "$CERT_FILE" 2>/dev/null | sed 's/^subject= *//')" ]; then
      warn "сертификат самоподписанный — Яндекс такой источник не примет"
      sub "для работы через Яндекс нужен настоящий: --cert=le или файлы от acme.sh"
    else ok "издатель: ${iss:-?}"; fi
    sub "продлевать эти файлы — тебе; после продления: systemctl reload nginx"
    return 0
  fi
  if ! y_cert_valid "$DOMAIN" && { ! [ -L "$NGX_EN/$(basename "$NGX_FILE")" ] || ! grep -qE "server_name[^;]*[[:space:]]${DOMAIN//./\\.}([[:space:]]|;)" "$NGX_FILE" 2>/dev/null; }; then
    NGX_TLS=0; NGX_PLAIN=acme; y_write_origin; ngx_drop_off; ngx_apply
  fi
  le_ensure "$DOMAIN" "$EMAIL" webroot || die "сертификат не выпущен" "исправь причину выше и запусти снова — повтор безопасен"
  case "$(y_renew_auth "$DOMAIN")" in
    standalone|nginx) warn "сертификат ${DOMAIN} продлевается через «$(y_renew_auth "$DOMAIN")» — с работающим nginx это сорвётся"
                      y_renew_to_webroot "$DOMAIN" ;;
  esac
  y_renew_hook
}

y_cdn_path_ok(){  # доходит ли файл из webroot через эдж
  local tok got
  tok="manual-$(date +%s)-$$"
  mkdir -p "$WEBROOT/.well-known/acme-challenge"
  printf '%s' "$tok" >"$WEBROOT/.well-known/acme-challenge/$tok"
  got=$(curl -s --max-time 20 "http://${CDN_DOMAIN}/.well-known/acme-challenge/${tok}" 2>/dev/null)
  rm -f "$WEBROOT/.well-known/acme-challenge/$tok"
  [ "$got" = "$tok" ]
}
act_cdncert(){
  ask DOMAIN "домен origin" "${DOMAIN:-}" v_domain; DOMAIN="$(norm_domain "$DOMAIN")"; state_domain_check
  ask CDN_DOMAIN "домен раздачи CDN" "${CDN_DOMAIN:-}" v_domain; CDN_DOMAIN="$(norm_domain "$CDN_DOMAIN")"
  ask EMAIL "почта для Let's Encrypt" "$(y_guess_email)" v_email
  steps 3
  step "Путь проверки через CDN"
  need_dig >/dev/null 2>&1
  local ch; ch="$(y_cname_chain "$CDN_DOMAIN" | tr '\n' ' ')"
  grep -q yccdn <<<"$ch" || die "${CDN_DOMAIN} ещё не смотрит на Яндекс (${ch:-не резолвится})" "сначала ресурс CDN и CNAME, потом этот сертификат"
  if spin_eval "кладу проверочный файл и забираю его через эдж" _y_cdn_probe Y_CDN_PATH && [ "$Y_CDN_PATH" = 1 ]; then
    ok "файл из ${WEBROOT} доходит через эдж — Let's Encrypt его увидит"
  else
    warn "файл через эдж не дошёл (отсюда эдж может не отвечать — это не всегда поломка)"
    sub "в ресурсе: «Переадресация клиентов» = Не использовать, кеширование выключено"
    yesno "всё равно просить сертификат?" N || { info "ничего не менял"; return 0; }
  fi
  step "Выпуск"
  le_ensure "$CDN_DOMAIN" "$EMAIL" webroot || die "сертификат на ${CDN_DOMAIN} не выпущен" "проверь переадресацию и кеширование в ресурсе и повтори"
  y_renew_hook
  step "Загрузка в Certificate Manager"
  local live; live="$(le_live "$CDN_DOMAIN")"
  card "Certificate Manager → Добавить сертификат → Пользовательский"
  crow "Имя" "$(val "manual-${CDN_DOMAIN//./-}")"
  crow "Сертификат" "$(val "${live}/cert.pem")"
  crow "Цепочка" "$(val "${live}/chain.pem")"
  crow "Закрытый ключ" "$(val "${live}/privkey.pem")"
  cnote "содержимое для вставки: cat ${live}/cert.pem (и так же chain, privkey)"
  cgap
  cline "затем ресурс → Дополнительно → Сертификат из Certificate Manager → этот"
  cnote "сервер продлевает его сам раз в 60 дней, а в Яндекс новый файл загружай руками"
  cend
}
_y_cdn_probe(){ Y_CDN_PATH=0; y_cdn_path_ok && Y_CDN_PATH=1; return 0; }

NODE_ST=""; NODE_NET=""; NODE_IMG=""; NODE_PEER=""; NODE_ENV_KEY=""
y_node_state(){
  NODE_ST=""; NODE_NET=""; NODE_IMG=""; NODE_PEER=""; NODE_ENV_KEY=""
  if [ -f /opt/remnanode/.env ]; then
    NODE_ENV_KEY="$(parse_secret "$(grep -E '^SECRET_KEY' /opt/remnanode/.env 2>/dev/null)")"
    [ -z "$NODE_PORT" ] && NODE_PORT="$(sed -n 's/^NODE_PORT=//p' /opt/remnanode/.env | tr -d '"'"'"' ' | head -1)"
  fi
  NODE_PORT="${NODE_PORT:-2222}"
  if has docker && docker inspect remnanode >/dev/null 2>&1; then
    NODE_ST=$(docker inspect -f '{{.State.Status}}' remnanode 2>/dev/null)
    NODE_NET=$(docker inspect -f '{{.HostConfig.NetworkMode}}' remnanode 2>/dev/null)
    NODE_IMG=$(docker inspect -f '{{.Config.Image}}' remnanode 2>/dev/null)
  fi
  local _i; for _i in 1 2 3 4; do
    NODE_PEER=$(ss -Htn state established "( sport = :${NODE_PORT} )" 2>/dev/null | awk '{print $4}' | sed 's/:[0-9]*$//; s/^\[//; s/\]$//' | grep -v '^127\.' | head -1)
    [ -n "$NODE_PEER" ] || [ "$NODE_ST" != running ] && break; sleep 2
  done
  return 0
}

node_write(){  # node_write SECRET NODE_PORT
  dry "записал бы /opt/remnanode/.env и docker-compose.yml" && return 0
  mkdir -p /opt/remnanode
  bk /opt/remnanode/.env /opt/remnanode/docker-compose.yml
  ( umask 077; printf 'NODE_PORT=%s\nSECRET_KEY=%s\n' "$2" "$1" >/opt/remnanode/.env )
  {
    printf 'services:\n  remnanode:\n    container_name: remnanode\n    hostname: remnanode\n'
    printf '    image: %s\n    restart: always\n    network_mode: host\n    env_file:\n      - .env\n' "$(node_image)"
    case "$SOCKET" in /dev/shm/*) printf '    volumes:\n      - /dev/shm:/dev/shm:rw   # сокет ядра для nginx\n' ;; esac
    printf '    ulimits:\n      nofile:\n        soft: 1048576\n        hard: 1048576\n'
    printf '    logging:\n      driver: json-file\n      options:\n        max-size: "20m"\n        max-file: "3"\n'
  } >/opt/remnanode/docker-compose.yml
}
eval "$(declare -f node_up | sed '1s/^node_up /_lib_node_up /')"
node_up(){
  local img i; img="$(node_image)"
  [ "$img" = remnawave/node:latest ] && { _lib_node_up; return; }
  cd /opt/remnanode || return 1
  for i in 1 2 3; do timeout 600 docker compose pull -q && break; sleep 3; done
  docker image inspect "$img" >/dev/null 2>&1 || { echo "образа ${img} нет и скачать не вышло"; return 1; }
  docker compose up -d --force-recreate
}
eval "$(declare -f core_listens | sed '1s/^core_listens /_lib_core_listens /')"
core_listens(){ case "$1" in /*) [ -S "$1" ] ;; *) _lib_core_listens "$1" ;; esac; }

y_inbound_up(){
  if [ -n "$SOCKET" ]; then [ -S "$SOCKET" ]; else ss -Hltn "sport = :${PORT}" 2>/dev/null | grep -q .; fi
}
y_core_bind_web(){
  has docker && docker inspect remnanode >/dev/null 2>&1 || return 1
  { docker logs remnanode --tail 200 2>&1
    timeout 8 docker exec remnanode sh -c 'tail -n 100 /var/log/supervisor/xray.err.log /var/log/supervisor/xray.out.log 2>/dev/null' 2>/dev/null
  } | tr -d '\000' | grep -qE 'failed to listen.* on (80|443)([^0-9]|$)|listen tcp [^ ]*:(80|443): bind'
}
y_node_logs(){
  has docker || return 0
  local l; l=$(docker logs remnanode --tail 80 2>&1 | grep -E 'ERR_OSSL|PEM|Required|INVALID|invalid JSON|EADDRINUSE' | tail -3)
  [ -n "$l" ] || { sub "смотри: docker logs remnanode --tail 50"; return 0; }
  printf '%s\n' "$l" | cut -c1-150 | sed "s/^/      ${M}│${Z} /"
  case "$l" in
    *PEM*|*OSSL*|*INVALID*|*JSON*) sub "ключ скопирован не целиком — возьми его заново: bash ${CDN_SCRIPT} --node" ;;
    *Required*) sub "в .env нет SECRET_KEY или NODE_PORT — перезапусти: bash ${CDN_SCRIPT} --node" ;;
    *EADDRINUSE*) sub "порт ${NODE_PORT} занят другим процессом: ss -ltnp | grep ${NODE_PORT}" ;;
  esac
}

y_node_key_prep(){
  [ -n "$SECRET_FILE" ] && [ -z "$NODE_SECRET_FILE" ] && NODE_SECRET_FILE="$SECRET_FILE"
  if [ -n "$NODE_SECRET_FILE" ] && [ -z "$NODE_SECRET" ]; then
    [ -r "$NODE_SECRET_FILE" ] || die "не читается файл ключа ${NODE_SECRET_FILE}" "проверь путь: ls -l ${NODE_SECRET_FILE}"
    NODE_SECRET="$(parse_secret "$(cat "$NODE_SECRET_FILE")")"
    [ -n "$NODE_SECRET" ] || die "в ${NODE_SECRET_FILE} нет ключа ноды" "нужна строка SECRET_KEY=eyJ… или весь docker-compose.yml из панели"
    local np; np="$(grep -oE 'NODE_PORT[=: ]+"?[0-9]+' "$NODE_SECRET_FILE" | grep -oE '[0-9]+$' | head -1)"
    [ -n "$np" ] && [ "${NODE_PORT_SET:-0}" = 0 ] && NODE_PORT="$np"
  fi
  [ -n "$NODE_SECRET" ] && NODE_SECRET="$(parse_secret "$NODE_SECRET")"
  return 0
}

YC_PROFILE_NAME="Yandex-CDN"
node_stage(){
  mkdir -p "$MANUAL_HOME"
  profile_json >"$MANUAL_HOME/${CDN_SLUG}-profile.json"; chmod 600 "$MANUAL_HOME/${CDN_SLUG}-profile.json"
  y_node_state
  if [ "$XUI" = 1 ]; then
    info "на сервере 3x-ui — ноду Remnawave не ставлю, инбаунд заводится в 3x-ui"
    y_xui_card; return 0
  fi
  y_node_key_prep
  if [ "$NO_NODE" != 1 ] && [ -z "$NODE_SECRET" ] && [ "${Y_NODE_ACT:-0}" != 1 ] && y_inbound_up && [ -n "$NODE_PEER" ]; then
    ok "ядро уже слушает $([ -n "$SOCKET" ] && echo "${SOCKET}" || echo "127.0.0.1:${PORT}") — нода и профиль на месте"
    [ -n "$NODE_PEER" ] && sub "панель подключена к ноде с ${NODE_PEER}"
    return 0
  fi
  if [ -n "$NODE_SECRET" ] && [ "$NODE_SECRET" = "$NODE_ENV_KEY" ] && [ "$NODE_ST" = running ] && [ "$NODE_NET" = host ] \
     && [ "$(node_log_state "")" = ok ]; then
    ok "remnanode уже работает с этим ключом, панель подключена${NODE_PEER:+ с ${NODE_PEER}} — не пересоздаю"
    y_inbound_up && ok "ядро слушает $([ -n "$SOCKET" ] && echo "${SOCKET}" || echo "127.0.0.1:${PORT}")" \
      || sub "ядро пока не слушает — в панели выбери ноде профиль «${YC_PROFILE_NAME}» с инбаундом ${INB_TAG}"
    return 0
  fi
  card "Панель → Профили конфигурации (Config Profiles) → +"
  cnote "уже создал профиль по мануалу — этот шаг пропусти, ниже только ключ ноды"
  crow "Имя профиля" "$(val "$YC_PROFILE_NAME")  ${M}любое, дальше выберешь его у ноды${Z}"
  crow "Инбаунд" "$(val "$INB_TAG")  ${M}на $([ -n "$SOCKET" ] && echo "${SOCKET}" || echo "127.0.0.1:${PORT}"), путь ${XPATH:-/}${Z}"
  cline "Сотри шаблон в редакторе и вставь JSON ниже ${B}целиком${Z}, сохрани"
  cnote "тот же текст: ${MANUAL_HOME}/${CDN_SLUG}-profile.json  ·  bash ${CDN_SCRIPT} --inbound-json"
  cnote "панель ответила «Inbound tags must be unique» — тег ${INB_TAG} уже в другом профиле:"
  cnote "  bash ${CDN_SCRIPT} --node --tag=YANDEX_CDN"
  cend
  profile_json | sed "s/^/    /"
  NODE_PORT="${NODE_PORT:-2222}"
  node_connect "${SOCKET:-$PORT}" "$YC_PROFILE_NAME" "$INB_TAG"
  if y_inbound_up; then y_live_pick >/dev/null 2>&1 && y_inspect_inbound; fi
  return 0
}

Y_P80=""; Y_P443=""; Y_CADDY=""; Y_NGXCT=""; Y_OLD=""; Y_MTU=""; Y_IFACE=""
y_scan_bg(){
  Y_P80="$(port_owner 80)"; Y_P443="$(port_owner 443)"; Y_CADDY="$(y_caddy_name)"; Y_NGXCT="$(y_ngx_ct)"
  Y_OLD="$(y_old_s_files | tr '\n' ' ')"; Y_IFACE="$(y_iface)"; Y_MTU="$(y_mtu)"
  y_xray_version
}
y_scan(){
  spin_eval "смотрю ядро, nginx, порты и следы прошлых установок" y_scan_bg \
    Y_P80 Y_P443 Y_CADDY Y_NGXCT Y_OLD Y_IFACE Y_MTU XRAY_VER XUI XUI_VER
  y_live_pick || true
  card "Что нашёл"
  crow ":80 / :443" "${Y_P80:-свободен} ${M}/${Z} ${Y_P443:-свободен}"
  case "$LIVE_SRC" in
    config) crow "инбаунд" "${LIVE_TAG} ${M}·${Z} ${LIVE_LISTEN}:${LIVE_PORT} ${M}·${Z} ${LIVE_MODE}, аплинк ${LIVE_METHOD}" ;;
    ports)  crow "инбаунд" "ядро слушает 127.0.0.1:${LIVE_PORT}, конфиг не читается" ;;
    *)      crow "инбаунд" "${M}пока нет — появится после профиля в панели${Z}" ;;
  esac
  [ "$LIVE_N" -gt 1 ] && cnote "XHTTP-инбаундов у ядра: ${LIVE_N}"
  [ -n "$Y_PORT_WAS" ] && cnote "в прошлый раз origin смотрел на ${Y_PORT_WAS}, беру живой инбаунд"
  [ -n "$XRAY_VER" ] && crow "Xray" "${XRAY_VER}$(ver_ge "$XRAY_VER" "$YC_XRAY_MIN" || printf '  %sстарше %s нужен для GET-аплинка%s' "$W" "$YC_XRAY_MIN" "$Z")"
  [ -n "$LIVE_R_TAG" ] && crow "Reality :443" "${LIVE_R_TAG} ${M}·${Z} dest ${LIVE_R_DEST:-${LIVE_R_TARGET:-?}}"
  [ "$XUI" = 1 ] && crow "3x-ui" "работает${XUI_VER:+, ядро ${XUI_VER}}"
  [ -n "$Y_NGXCT" ] && crow "nginx в docker" "${W}${Y_NGXCT}${Z}"
  [ -n "$Y_OLD" ] && crow "старый установщик" "${W}${Y_OLD}${Z}"
  [ -n "$Y_MTU" ] && crow "MTU ${Y_IFACE}" "${Y_MTU}$([ "$Y_MTU" -lt 1500 ] 2>/dev/null && printf '  %sменьше 1500 — пригодится --mss-clamp%s' "$W" "$Z")"
  cend
}

y_cdn_dns_hint(){  # что сейчас с DNS домена раздачи — только подсказки, установку не останавливает
  [ -n "$CDN_DOMAIN" ] || { info "домен раздачи не задан — CNAME на Яндекс заведёшь после ресурса"; return 0; }
  local ch a x mine
  ch="$(y_cname_chain "$CDN_DOMAIN" | tr '\n' ' ')"; a="$(dns_a "$CDN_DOMAIN")"; mine="$(my_addrs)"
  if grep -q yccdn <<<"$ch"; then ok "${CDN_DOMAIN} уже смотрит на Яндекс: ${ch}"; return 0; fi
  [ -z "$a" ] && { info "${CDN_DOMAIN} пока не резолвится — CNAME заведёшь после создания ресурса"; return 0; }
  for x in $a; do
    if grep -qxF "$x" <<<"$mine"; then
      warn "${CDN_DOMAIN} → ${x}: это сам сервер, а не Яндекс"
      sub "клиенты пойдут мимо CDN — нужна CNAME на …topology.gslb.yccdn.ru"; return 0
    fi
    if y_is_cf "$x"; then warn "${CDN_DOMAIN} → ${x}: это Cloudflare — выключи оранжевое облако (DNS only)"; return 0; fi
  done
  warn "${CDN_DOMAIN} → ${a//$'\n'/ }: это не Яндекс — CNAME ещё не заведён или ведёт не туда"
}
y_is_cf(){ [[ "$1" =~ ^(104\.(1[6-9]|2[0-9]|3[01])|172\.(6[4-9]|7[01])|188\.114\.(9[6-9])|162\.158|141\.101|108\.162|190\.93|197\.234|198\.41|173\.245)\. ]]; }

act_install(){
  section "Разведка"
  y_scan

  section "Параметры"
  ask DOMAIN "домен origin (A-запись на этот сервер)" "$(y_guess_domain)" v_domain; DOMAIN="$(norm_domain "$DOMAIN")"; state_domain_check
  ask_opt CDN_DOMAIN "домен раздачи CDN, например cdn.${DOMAIN#*.}" v_domain; CDN_DOMAIN="$(norm_domain "$CDN_DOMAIN")"
  [ -n "$CDN_DOMAIN" ] && [ "$CDN_DOMAIN" = "$DOMAIN" ] && die "домен раздачи совпал с доменом origin" "это два разных имени: origin смотрит на сервер, раздача — CNAME на Яндекс"
  if [ -n "$CDN_DOMAIN" ] && [ "$(awk -F. '{print NF}' <<<"$CDN_DOMAIN")" -le 2 ]; then
    warn "${CDN_DOMAIN} — корень зоны: CNAME на корень почти нигде не поставить, бери поддомен (cdn.${CDN_DOMAIN})"
  fi

  if [ -n "$Y_NGXCT" ] && [[ " ${Y_P80} ${Y_P443} " =~ \ (nginx|docker-proxy|openresty)\  ]] && \
     ! systemctl is-active --quiet nginx 2>/dev/null; then
    warn ":80/:443 держит nginx из контейнера ${Y_NGXCT}"
    sub "системный nginx сам видит /dev/shm и сокет ядра — контейнер больше не нужен"
    sub "конфиг контейнера не трогаю; при откате запущу его обратно"
    yesno "остановить ${Y_NGXCT} и поставить системный nginx?" Y || \
      die "двум nginx на :443 не ужиться" "останови контейнер сам (docker stop ${Y_NGXCT}) или ставь origin на другой сервер"
    Y_CT_STOP="$Y_NGXCT"; Y_P80=""; Y_P443=""
  elif [ "$SERVER" = docker ]; then
    info "--server=docker: ставлю системный nginx — сокет ядра он видит сам"
  fi
  SERVER=system

  case "$(y_owner_kind "$Y_P80")" in other)
    case "$Y_P80" in caddy|docker-proxy|apache2|httpd) die ":80 держит ${Y_P80}" "$(port_holder_hint 80 "$Y_P80") — и запусти снова; Let's Encrypt и редирект живут на :80" ;; esac
    die ":80 держит ${Y_P80}" "освободи порт${Y_CADDY:+ (Caddy от selfsteal: docker rm -f ${Y_CADDY})} и запусти снова — Let's Encrypt и редирект живут на :80" ;;
  esac
  case "$(y_owner_kind "$Y_P443")" in
    other) case "$Y_P443" in caddy|docker-proxy|apache2|httpd) die ":443 держит ${Y_P443}" "$(port_holder_hint 443 "$Y_P443") — origin для Яндекса это nginx на :443, либо отдельный сервер" ;; esac
      die ":443 держит ${Y_P443}" "origin для Яндекса — это nginx на :443${Y_CADDY:+; Caddy убирается так: docker rm -f ${Y_CADDY}}. Caddy/Apache/HAProxy сними или ставь origin на отдельный сервер" ;;
    core)
      [ "$FRONT" = nginx ] && die ":443 держит ядро Xray (${Y_P443}), а ты просишь nginx на :443" "перенеси Reality с :443 или запусти с --front=reality"
      if [ -z "$FRONT" ]; then info ":443 держит ядро Xray — ставлю nginx за Reality self-steal (--front=reality)"; FRONT=reality; fi ;;
  esac
  FRONT="${FRONT:-nginx}"
  if [ "$FRONT" = reality ]; then
    local rd="${LIVE_R_DEST:-$LIVE_R_TARGET}"
    [[ "$rd" =~ ^(127\.0\.0\.1:)?([0-9]+)$ ]] && [ -z "$DEST_PORT" ] && DEST_PORT="${BASH_REMATCH[2]}"
    ask DEST_PORT "порт nginx на 127.0.0.1 (dest у Reality)" "8443" v_port
    [ "$DEST_PORT" = 443 ] && die "dest = 127.0.0.1:443 — это сам Xray, петля" "возьми 8443"
    [ "$(y_owner_kind "$Y_P443")" = core ] || warn ":443 сейчас не у ядра: пока Reality не встанет на :443, Яндексу стучаться некуда"
    if [ -n "$LIVE_R_DEST" ] && [ -n "$LIVE_R_TARGET" ] && [ "$LIVE_R_DEST" != "$LIVE_R_TARGET" ]; then
      warn "в Reality-инбаунде dest ${LIVE_R_DEST} и target ${LIVE_R_TARGET} разные — это одно поле, Reality отдаст TLS alert 80"
    fi
    if [ -n "$rd" ] && ! [[ "$rd" =~ ^(127\.0\.0\.1:)?${DEST_PORT}$ ]]; then
      warn "Reality сейчас отдаёт чужой TLS на ${rd}, а nginx будет ждать на 127.0.0.1:${DEST_PORT}"
      sub "в профиле Reality-инбаунда: \"dest\": \"127.0.0.1:${DEST_PORT}\" (и target, если есть), \"xver\": 0"
    fi
    if [ -n "$LIVE_R_SNI" ] && [[ ",${LIVE_R_SNI}," != *",${DOMAIN},"* ]]; then
      warn "в serverNames Reality нет ${DOMAIN} — эдж Яндекса придёт с этим SNI"
      sub "добавь ${DOMAIN} в serverNames Reality-инбаунда"
    fi
  fi

  local mdef=off
  [ "$LIVE_SRC" = config ] && [ "${LIVE_PATH:-/}" != / ] && mdef=path
  [ "$FRONT" = reality ] && [ "$mdef" = off ] && mdef=sessions
  choose MASK "что отдавать на домене origin" "$mdef" \
    "off|всё в туннель|проверено на боевых нодах; голый / отвечает 400 ядра" \
    "root|«ok» на голом корне, остальное в туннель|корень не светит 400 ядра" \
    "path|сайт + туннель на своём пути|путь один в трёх местах: инбаунд, nginx, хост" \
    "sessions|сайт + туннель только на путях сессий|сканер видит сайт; для path \"/\" у инбаунда"
  if [ "$MASK" = path ]; then
    local pdef=/api/v2/sync/
    [ "$LIVE_SRC" = config ] && [ "${LIVE_PATH:-/}" != / ] && pdef="$LIVE_PATH"
    ask XPATH "путь туннеля" "$pdef" v_path
    XPATH="${XPATH%/}/"
    [ "$XPATH" = / ] && die "для --mask=path нужен свой путь, не «/»" "например /api/v2/sync/"
  else
    XPATH=/
    [ "$MASK" = sessions ] && [ "$LIVE_SRC" = config ] && [ "${LIVE_PATH:-/}" != / ] && \
      die "пути сессий ловятся только при path \"/\" в инбаунде, а у живого ${LIVE_PATH}" "возьми --mask=path --path=${LIVE_PATH}"
  fi
  if [ "$MASK" = path ] || [ "$MASK" = sessions ]; then
    local ddef=stub; [ -s /var/www/selfsteal/index.html ] && ddef=selfsteal
    choose DECOY "какой сайт показывать" "$ddef" \
      "selfsteal|сайт из /var/www/selfsteal|уже сделан генератором selfsteal" \
      "stub|простая страница Manual|нейтральная заглушка с твоим доменом"
    [ "$DECOY" = selfsteal ] && [ ! -s /var/www/selfsteal/index.html ] && { warn "в /var/www/selfsteal сайта нет — ставлю простую страницу"; DECOY=stub; }
  fi

  local acm=""; acm="$(y_acmesh_cert "$DOMAIN" || true)"
  if [ -z "$CERT_MODE" ] && [ -n "$acm" ] && ! y_cert_valid "$DOMAIN"; then
    info "нашёл сертификат acme.sh: ${acm%%|*}"
    [ -z "$CERT_FILE" ] && CERT_FILE="${acm%%|*}"; [ -z "$KEY_FILE" ] && KEY_FILE="${acm#*|}"
    choose CERT_MODE "сертификат для origin" own \
      "own|сертификат acme.sh|уже есть, продлевает acme.sh" \
      "le|новый Let's Encrypt|certbot, продлевается сам с перезагрузкой nginx"
  fi
  choose CERT_MODE "сертификат для origin" le \
    "le|Let's Encrypt|бесплатный, продлевается сам — выбирай его" \
    "own|свои файлы|уже есть fullchain и privkey на этот домен"
  if [ "$CERT_MODE" = le ]; then ask EMAIL "почта для Let's Encrypt" "$(y_guess_email)" v_email
  else ask CERT_FILE "путь к fullchain.pem" ""; ask KEY_FILE "путь к privkey.pem" ""; fi

  NODE_PORT="${NODE_PORT:-2222}"
  if [ -n "$SOCKET" ]; then
    [[ "$SOCKET" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "сокет — абсолютный путь, например /dev/shm/xhttp.socket"
    PORT=""
  else
    ask PORT "порт XHTTP-инбаунда на 127.0.0.1" "${PORT:-4443}" v_port
    case "$PORT" in 80|443|"$NODE_PORT"|"${DEST_PORT:-x}"|53|61000) die "порт инбаунда ${PORT} занят под другое" "возьми любой свободный, например 4443" ;; esac
    local po; po="$(port_any_owner "$PORT")"
    if [ -n "$po" ] && [ "$(y_owner_kind "$po")" != core ]; then die "порт ${PORT} слушает ${po}, а не ядро Xray" "возьми другой порт инбаунда"; fi
  fi
  [ -z "$DROP" ] && { yesno "ставить заглушку для чужих Host? (сканеры не будут доходить до ядра)" Y && DROP=1 || DROP=0; }
  [ -z "$TUNE" ] && TUNE=1
  if [ -z "$MSS" ]; then
    MSS=0
    if [ -n "$Y_MTU" ] && [ "$Y_MTU" -lt 1500 ] 2>/dev/null; then yesno "MTU ${Y_MTU} меньше 1500 — включить подрезку MSS от обрывов больших потоков?" N && MSS=1; fi
  fi
  ORIGIN_HTTP="${ORIGIN_HTTP:-0}"
  if [ -n "$LIVE_SRC" ]; then section "Инбаунд живого ядра"; y_inspect_inbound; fi

  y_plan
  yesno "начинаем?" Y || { warn "отменил, ничего не менял"; return 0; }
  y_install_run
}

y_plan(){
  local hop; hop="$([ -n "$SOCKET" ] && echo "unix:${SOCKET}" || echo "127.0.0.1:${PORT}")"
  card "План"
  if [ "$FRONT" = reality ]; then crow "origin" "$(val "$DOMAIN")  ${M}Reality :443 → nginx 127.0.0.1:${DEST_PORT} → ${hop}${Z}"
  else crow "origin" "$(val "$DOMAIN")  ${M}→ nginx :443 → ${hop}${Z}"; fi
  crow "раздача" "${CDN_DOMAIN:-${M}впишешь в кабинете позже${Z}}"
  case "$MASK" in
    root) crow "пути" "«ok» на голом корне, остальное в туннель" ;;
    path) crow "пути" "сайт ($(y_decoy_root)) + туннель на ${XPATH}" ;;
    sessions) crow "пути" "сайт ($(y_decoy_root)) + туннель на путях сессий" ;;
    *) crow "пути" "весь домен в туннель, ACME-путь отдельно" ;;
  esac
  crow "сертификат" "$([ "$CERT_MODE" = le ] && echo "Let's Encrypt webroot, почта ${EMAIL}" || echo "свой: ${CERT_FILE}")"
  crow "заглушка" "$([ "$DROP" = 1 ] && echo 'да — чужие Host и голый IP рвутся' || echo 'нет')"
  crow "тюнинг" "$([ "$TUNE" = 1 ] && echo 'BBR, буферы 16 МБ, лимиты nginx 16384, logrotate' || echo 'нет')$([ "$MSS" = 1 ] && echo ', подрезка MSS')"
  if [ "$XUI" = 1 ]; then crow "ядро" "3x-ui — инбаунд покажу, ноду не ставлю"
  elif [ "$NO_NODE" = 1 ]; then crow "нода" "не трогаю (--no-node)"
  else crow "нода" "$([ -n "$SRV_NODE" ] && echo "remnanode уже есть (${SRV_NODE}), не пересоздаю без ключа" || echo 'спрошу SECRET_KEY после профиля')"; fi
  [ "$ORIGIN_HTTP" = 1 ] && crow "ВНИМАНИЕ" "${E}:80 тоже ведёт в туннель — трафик эдж→origin открытым текстом${Z}"
  cnote "не трогаю: чужие сайты nginx, сертификаты других доменов, работающую ноду"
  cend
}

y_dry_preview(){
  local tmp f miss=() p
  tmp="$(mktemp -d /tmp/manualdry.XXXXXX)" || return 0
  section "Что сделал бы"
  for p in nginx certbot openssl curl ca-certificates dnsutils logrotate python3; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || miss+=("$p")
  done
  if [ "${#miss[@]}" -gt 0 ]; then dry "поставил бы пакеты: ${miss[*]}"; else ok "пакеты на месте"; fi
  [ -n "$Y_CT_STOP" ] && dry "остановил бы контейнер ${Y_CT_STOP} (при откате запущу обратно)"
  dry "открыл бы в файрволе 80 и 443 (до выпуска сертификата)"
  [ -n "$(y_old_s_files)" ] && dry "убрал бы в копию конфиг старого установщика: $(y_old_s_files | tr '\n' ' ')"
  if [ "$DROP" = 1 ] && [ -e "$NGX_EN/default" ]; then
    if y_ngx_stock_default "$NGX_EN/default"; then dry "выключил бы стандартную страницу nginx (default)"
    else warn "${NGX_EN}/default изменён руками — не тронул бы, заглушку не ставил бы"; DROP=0; fi
  fi
  if [ "$CERT_MODE" = own ]; then CERT_FULL="$CERT_FILE"; CERT_KEY="$KEY_FILE"; info "сертификат: свои файлы ${CERT_FILE}"
  else
    CERT_FULL="$(le_live "$DOMAIN")/fullchain.pem"; CERT_KEY="$(le_live "$DOMAIN")/privkey.pem"
    if y_cert_valid "$DOMAIN"; then ok "сертификат ${DOMAIN} уже есть — перевыпускать не стал бы"
    else dry "выпустил бы Let's Encrypt для ${DOMAIN} (webroot, почта ${EMAIL})"; fi
  fi
  case "$MASK" in path|sessions) [ "$(y_decoy_root)" = "$DECOY_DIR" ] && dry "положил бы сайт-обманку в ${DECOY_DIR}" ;; esac
  NGX_FILE="$tmp/manual-${CDN_SLUG}.conf"
  ( NGX_EN="$tmp"; NGX_DOMAIN="$DOMAIN"; NGX_NAMES="$DOMAIN${CDN_DOMAIN:+ $CDN_DOMAIN}"; NGX_UP="${PORT:-0}"
    NGX_TLS=1; NGX_PLAIN=$([ "$ORIGIN_HTTP" = 1 ] && echo proxy || echo redirect); y_write_origin ) 2>/dev/null
  f="$NGX_FILE"; NGX_FILE=""
  if [ -s "$f" ]; then
    dry "записал бы ${NGX_AV}/manual-${CDN_SLUG}.conf — вот он:"
    sed "s/^/      ${M}│${Z} /" "$f"
    if [ -f "$NGX_AV/manual-${CDN_SLUG}.conf" ]; then
      if diff -q <(grep -v '^#' "$NGX_AV/manual-${CDN_SLUG}.conf") <(grep -v '^#' "$f") >/dev/null 2>&1; then ok "живой конфиг совпадает с этим — менять нечего"
      else sub "живой конфиг отличается: diff ${NGX_AV}/manual-${CDN_SLUG}.conf покажет разницу после настоящего запуска"; fi
    fi
  fi
  rm -rf "$tmp"
  [ "$DROP" = 1 ] && dry "поставил бы заглушку для чужих Host: ${NGX_CONFD}/00-manual-drop.conf"
  [ "$TUNE" = 1 ] && dry "поднял бы лимиты nginx и параметры ядра под packet-up"
  [ "$MSS" = 1 ] && dry "включил бы подрезку MSS"
  dry "сохранил бы профиль Xray в ${MANUAL_HOME}/${CDN_SLUG}-profile.json"
  [ "$NODE" = 1 ] && dry "поднял бы remnanode на :${NODE_PORT}"
  nl; info "это был холостой ход — запусти без --dry-run, чтобы сделать"
}

y_install_run(){
  [ "$DRY" = 1 ] && { y_dry_preview; return 0; }
  steps 7
  txn_begin
  MANUAL_ON_ROLLBACK=y_on_rollback

  step "Проверяю DNS origin"
  need_dig >/dev/null 2>&1
  if dns_points_here "$DOMAIN"; then ok "${DOMAIN} смотрит на этот сервер (${SRV_IP})"
  elif [ "$FORCE_DNS" = 1 ]; then warn "продолжаю по --force-dns"
  elif [ "$CERT_MODE" = le ]; then
    yesno "с таким DNS Let's Encrypt не выдаст сертификат. Всё равно пробовать?" N || die "поправь DNS и запусти снова" "повтор безопасен: сделанное не задвоится"
  fi
  y_cdn_dns_hint

  step "Пакеты и nginx"
  local extra=()
  [ "$MSS" = 1 ] && extra+=(iptables)
  if [ -n "$Y_CT_STOP" ]; then
    mkdir -p "$(dirname "$YC_CT_FILE")"; [ "$DRY" = 1 ] || printf '%s\n' "$Y_CT_STOP" >"$YC_CT_FILE"
    run "останавливаю контейнер ${Y_CT_STOP}" sh -c "docker update --restart=no '${Y_CT_STOP}' && docker stop '${Y_CT_STOP}'" || \
      die "контейнер ${Y_CT_STOP} не остановился" "docker stop ${Y_CT_STOP}"
  fi
  pkgs "веб и сертификаты" nginx certbot openssl curl ca-certificates dnsutils logrotate python3 ${extra[@]+"${extra[@]}"} || die "пакеты не поставились"
  ngx_ensure
  fw_open 80 443
  y_migrate_old
  NGX_DROP="$DROP"; NGX_TLS_PORT=$([ "$FRONT" = reality ] && echo "$DEST_PORT" || echo 443)
  ngx_prepare "$DOMAIN" ${CDN_DOMAIN:+"$CDN_DOMAIN"}; DROP="$NGX_DROP"
  NGX_DOMAIN="$DOMAIN"; NGX_NAMES="$DOMAIN${CDN_DOMAIN:+ $CDN_DOMAIN}"; NGX_UP="${PORT:-0}"

  step "Сертификат origin"
  y_cert_step

  step "nginx-origin"
  NGX_TLS=1; NGX_PLAIN=$([ "$ORIGIN_HTTP" = 1 ] && echo proxy || echo redirect)
  case "$MASK" in path|sessions) [ "$(y_decoy_root)" = "$DECOY_DIR" ] && y_decoy_stub ;; esac
  y_write_origin
  if [ "$DROP" = 1 ]; then y_write_drop; else ngx_drop_off; fi
  y_write_hdrbuf
  ngx_apply
  wait_for "жду, пока nginx займёт порт" 8 y_listener_ok || \
    die "nginx перечитал конфиг, но $([ "$FRONT" = reality ] && echo "127.0.0.1:${DEST_PORT}" || echo ':443') не держит" "кто-то занял порт: ss -ltnp | grep -E ':(443|${DEST_PORT:-8443}) '"
  nginx -T 2>/dev/null | grep -E "server_name[^;]*[[:space:]]${DOMAIN//./\\.}([[:space:]]|;)" >/dev/null || \
    die "nginx не подключил наш конфиг" "проверь, что nginx.conf читает sites-enabled: nginx -T | grep manual"
  ok "origin: ${DOMAIN} → keepalive-пул → $(y_up_target)"
  if y_hdr_ok; then ok "заголовки до $(( $(y_hdr_bytes | cut -d' ' -f1) / 1024 )) КБ — отдача клиента в заголовках пройдёт"
  else warn "nginx принимает заголовки только до $(( $(y_hdr_bytes | cut -d' ' -f1) / 1024 )) КБ — отдача в заголовках не пройдёт"; fi
  [ "$DROP" = 1 ] && ok "заглушка: чужие Host и голый IP рвутся без ответа"
  [ "$DROP" = 1 ] && [ -z "$CDN_DOMAIN" ] && sub "в ресурсе Host к источнику ставь «Своё значение = ${DOMAIN}» — с Host клиента эдж упрётся в заглушку"
  [ "$ORIGIN_HTTP" = 1 ] && warn ":80 тоже ведёт в туннель — это только для диагностики; для работы клиентов запусти установку без --origin-http"

  step "Тюнинг под packet-up"
  if [ "$TUNE" = 1 ]; then do_tune; ngx_tune; ngx_apply; else info "ядро и лимиты не трогаю (--no-tune)"; fi
  y_logrotate
  [ "$MSS" = 1 ] && y_mss_on

  txn_commit
  y_state_save

  step "Профиль Xray и нода"
  node_stage

  step "Проверяю origin"
  y_origin_after
  params_to_file
  act_params
}

profile_json(){
  local listen port path="${XPATH:-/}" v4=0 dns="" fs=""
  if [ -n "$SOCKET" ]; then listen="${SOCKET},0666"; port=0; else listen=127.0.0.1; port="${PORT:-4443}"; fi
  [ -z "$(ip -6 route show default 2>/dev/null)" ] && v4=1
  [ "$v4" = 1 ] && { dns='  "dns": { "queryStrategy": "UseIPv4" },'$'\n'; fs=', "settings": { "domainStrategy": "UseIPv4" }'; }
  cat <<JSON
{
  "log": { "loglevel": "warning" },
${dns}  "inbounds": [
    {
      "tag": "${INB_TAG}",
      "listen": "${listen}",
      "port": ${port},
      "protocol": "vless",
      "settings": { "clients": [], "decryption": "none" },
      "sniffing": { "enabled": true, "destOverride": ["http","tls","quic"] },
      "streamSettings": {
        "network": "xhttp",
        "security": "none",
        "xhttpSettings": {
          "mode": "packet-up",
          "path": "${path}",
          "extra": {
            "mode": "packet-up",
            "path": "${path}",
            "uplinkHTTPMethod": "GET",
            "xPaddingHeader": "${PAD_HEADER}",
            "xPaddingKey": "_dc",
            "xPaddingMethod": "tokenish",
            "xPaddingObfsMode": true,
            "xPaddingPlacement": "queryInHeader",
            "uplinkDataPlacement": "header",
            "uplinkDataKey": "${YC_UP_KEY}",
            "scMaxEachPostBytes": ${YC_UP_BYTES},
            "scMinPostsIntervalMs": ${YC_UP_GAP},
            "serverMaxHeaderBytes": ${YC_HDR_MAX}
          }
        }
      }
    }
  ],
  "outbounds": [
    { "tag": "DIRECT", "protocol": "freedom"${fs} },
    { "tag": "BLOCK", "protocol": "blackhole" }
  ],
  "routing": { "rules": [ { "type": "field", "protocol": ["bittorrent"], "outboundTag": "BLOCK" } ] }
}
JSON
}
act_inbound(){ nl; profile_json; nl; }

y_extra_json(){ printf '{"mode":"packet-up","path":"%s","uplinkHTTPMethod":"GET","xPaddingHeader":"%s","xPaddingKey":"_dc","xPaddingMethod":"tokenish","xPaddingObfsMode":true,"xPaddingPlacement":"queryInHeader","uplinkDataPlacement":"header","uplinkDataKey":"%s","scMaxEachPostBytes":%s,"scMinPostsIntervalMs":%s,"serverMaxHeaderBytes":%s}' "${XPATH:-/}" "$PAD_HEADER" "$YC_UP_KEY" "$YC_UP_BYTES" "$YC_UP_GAP" "$YC_HDR_MAX"; }
y_urlenc(){ python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe=""))' "$1" 2>/dev/null || printf '%s' "$1"; }

y_xui_card(){
  local c="${CDN_DOMAIN:-cdn.example.ru}" p="${XPATH:-/}"
  card "3x-ui → Инбаунды → Добавить"
  crow "протокол" "$(val vless)  ${M}·${Z} listen $(val 127.0.0.1)  ${M}·${Z} порт $(val "${PORT:-4443}")"
  crow "транспорт" "$(val xhttp)  ${M}·${Z} security $(val none)"
  cnote "streamSettings — целиком, с extra:"
  cend
  printf '    {"network":"xhttp","security":"none","xhttpSettings":{"mode":"packet-up","path":"%s",\n' "$p"
  printf '     "extra":%s}}\n' "$(y_extra_json)"
  card "3x-ui: подводные камни"
  cline "после создания инбаунд не пересохраняй: API 3x-ui срезает extra, и туннель встаёт"
  if [ -n "$XUI_VER" ] && ! ver_ge "$XUI_VER" "$YC_XRAY_MIN"; then
    cline "${W}ядро 3x-ui ${XUI_VER} — GET-аплинк с ${YC_XRAY_MIN}, обнови:${Z}"
    cnote "cd /usr/local/x-ui/bin && cp -f xray-linux-amd64 xray.bak"
    cnote "curl -fsSL -o /tmp/xr.zip https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-64.zip"
    cnote "unzip -o /tmp/xr.zip xray -d /tmp/xrn && cp -f /tmp/xrn/xray xray-linux-amd64 && systemctl restart x-ui"
  fi
  cline "подписка 3x-ui не несёт extra — клиенту отдавай ссылку по шаблону:"
  cend
  printf '    vless://UUID@%s:443?encryption=none&security=tls&type=xhttp&mode=packet-up&path=%s&host=%s&sni=%s&fp=firefox&alpn=h2%%2Chttp%%2F1.1&extra=%s#CDN\n' \
    "$c" "$(y_urlenc "$p")" "$c" "$c" "$(y_urlenc "$(y_extra_json)")"
}

act_params(){
  local o="${DOMAIN:-<домен origin>}" c="${CDN_DOMAIN:-<домен раздачи>}" gs=""
  [ -z "$LIVE_SRC" ] && [ "$(id -u)" = 0 ] && { YES=1 y_live_pick >/dev/null 2>&1 || true; }
  [ -n "${CDN_DOMAIN:-}" ] && gs="$(y_dig "$CDN_DOMAIN" CNAME | grep yccdn | head -1 | sed 's/\.$//')"

  card "Кабинет Яндекса → Certificate Manager → Let's Encrypt"
  crow "доменное имя" "$(val "$c")"
  crow "проверка прав" "$(val DNS)  ${M}→ CNAME _acme-challenge (ниже, в DNS)${Z}"
  cnote "статус Issued — обычно через 2–15 минут; висит больше часа"
  cnote "при верной записи — удали сертификат и закажи заново"
  cnote "запись _acme-challenge не удаляй: на ней держится продление"
  cend

  card "Cloud CDN → Создать ресурс → Контент"
  crow "доступ к контенту" "$(val включить)"
  crow "запрос контента" "$(val 'Из одного источника')  ${M}·${Z} тип $(val Сервер)"
  crow "домен источника" "$(val "$o")"
  crow "протокол" "$(val HTTPS)  ${M}(для источников)${Z}"
  crow "SNI вручную" "$(val включить)"
  crow "имя SNI-хоста" "$(val "$o")  ${W}ровно домен сервера${Z}"
  crow "заголовок Host" "$(val 'Своё значение') → $(val "$o")"
  crow "доменное имя" "$(val "$c")  ${M}единственное место для него${Z}"
  cnote "SNI = домен раздачи → Яндекс сверит сертификат origin с чужим"
  cnote "именем, TLS к origin молча упадёт: у клиента 000 при живом сервере"
  cend

  card "Ресурс → Дополнительно и Безопасность"
  crow "сертификат" "$(val 'из Certificate Manager') → на $(val "$c")"
  crow "перенаправления" "$(val выключены)  ${M}и к источнику, и от него${Z}"
  crow "профиль TLS" "$(val 'Безопасный (TLSv1.2+)')"
  crow "переадресация" "$(val 'Не использовать')  ${M}нужна для проверки по :80${Z}"
  crow "токен, IP-доступ" "$(val выключены)"
  cend

  card "Ресурс → Кеширование и HTTP-заголовки"
  crow "кеширование" "$(val ВЫКЛ)  ${M}снять галку и в CDN, и в браузере${Z}"
  crow "gzip, сегментация" "$(val ВЫКЛ)  ${M}cookie и query не игнорировать${Z}"
  crow "заголовки, CORS" "$(val 'ничего не добавлять')"
  crow "методы" "$(val 'GET, HEAD')  ${M}OPTIONS можно; POST Яндекс режет 405${Z}"
  crow "экранирование" "$(val 'не включать')  ${M}платно, только при блоке IP в РФ${Z}"
  cend

  card "DNS — без проксирования (в Cloudflare серое облако)"
  cline "$(val "$o")  ${M}A →${Z} ${SRV_IP:-IP сервера}"
  cline "$(val "$c")  ${M}CNAME →${Z} ${gs:-<id>.topology.gslb.yccdn.ru}"
  cnote "   адрес — из карточки ресурса; A-записей на это имя быть не должно"
  cline "$(val "_acme-challenge.${c}")  ${M}CNAME →${Z} <хеш>.cm.yandexcloud.net"
  cnote "   значение — со страницы сертификата, вкладка «CNAME-запись»"
  cnote "в поле «Имя» — часть слева от зоны: cdn, _acme-challenge.cdn;"
  cnote "полное имя даст ….домен.домен. TTL лучше 60–300"
  cend

  y_params_panel "$c"

  card "Дальше"
  crow "сквад" "Internal Squads → включи $(val "$INB_TAG")"
  cnote "без этого хоста в подписке не будет"
  crow "раскатка" "сертификат эджа расходится по машинам 20–40 минут"
  cnote "всё это время часть подключений падает, Happ переподключается сам"
  crow "проверка" "добавь подписку в Happ — хост должен пинговаться и открывать сайты"
  cnote "ответ 400 от CDN значит только, что сервер отвечает; работу туннеля видно в приложении"
  crow "переезд" "старый сервер не гаси, пока сюда не пойдут эджи"
  crow "проверка" "$(val "bash ${CDN_SCRIPT} --check")  ${M}·${Z} из РФ $(val '--ext')"
  [ -n "${PARAMS_FILE:-}" ] && cnote "эти значения сохранены: ${PARAMS_FILE}"
  cend
}

y_params_panel(){
  local c="$1" p="${PORT:-4443}" path="${XPATH:-/}" mode=packet-up meth=GET pad="$PAD_HEADER" hop
  if [ "$LIVE_SRC" = config ]; then
    p="$LIVE_PORT"; mode="$LIVE_MODE"; meth="$LIVE_METHOD"; pad="${LIVE_PAD:-нет}"
    [ "${MASK:-off}" = path ] && path="$LIVE_PATH"
  fi
  if [ -n "$SOCKET" ]; then hop="сокет ${SOCKET},0666"; else hop="127.0.0.1:${p}"; fi
  if [ "$XUI" = 1 ]; then y_xui_card; return 0; fi
  card "Панель → Config Profiles"
  crow "инбаунд" "$(val "$INB_TAG")  ${M}${hop}, security none${Z}"
  crow "режим" "$(val "$mode")  ${M}·${Z} uplinkHTTPMethod $(val "$meth")"
  crow "путь" "$(val "$path")  ${M}·${Z} паддинг $(val "$pad"), placement queryInHeader"
  crow "отдача" "$(val "${LIVE_UPPL:-header}")  ${M}·${Z} ключ $(val "$YC_UP_KEY"), пакет $(val "$YC_UP_BYTES"), ядро до $(val "$YC_HDR_MAX") байт заголовков"
  [ "$LIVE_SRC" = config ] && cnote "значения взяты у живого ядра" || cnote "готовый JSON: ${MANUAL_HOME}/${CDN_SLUG}-profile.json  ·  --inbound-json"
  cnote "инбаунд, дописанный в уже привязанный профиль, на ноде сам не включится:"
  cnote "Ноды → профиль → Изменить → включить"
  cend
  card "Панель → Nodes"
  crow "Address" "$(val "${SRV_IP:-IP сервера}")  ${M}IP надёжнее домена${Z}"
  crow "Port" "$(val "${NODE_PORT:-2222}")"
  cnote "нода offline, в логах панели SSL alert 40 — образ ноды новее панели:"
  cnote "перезапусти с --node --node-version=<версия панели>"
  cend
  card "Панель → Hosts → Create на ${INB_TAG}"
  crow "Адрес" "$(val "$c")"
  if [ -n "$SOCKET" ]; then crow "Порт" "$(val 443)  ${M}у инбаунда на сокете порт 0 — в хосте нужен 443${Z}"
  else crow "Порт" "$(val 443)  ${W}панель подставит ${p} — перебей${Z}"
    cnote "443 — только здесь; порт инбаунда в профиле не трогай: 443 держит nginx, ядро не запустится"; fi
  crow "SNI" "$(val "$c")"
  crow "Security" "$(val TLS)  ${M}·${Z} ALPN $(val h2,http/1.1)"
  crow "Отпечаток" "$(val firefox)  ${M}не chrome; на разных серверах разный${Z}"
  crow "Хост" "$(val пусто) или $(val "$c")  ${W}любое другое — нет пинга${Z}"
  crow "Путь" "$([ "$path" = / ] && val пусто || val "$path")"
  if [ "$LIVE_SRC" = config ] && [ "$LIVE_EXTRA" != 1 ]; then
    crow "xHTTP extra" "у инбаунда extra нет — впиши сюда:"
  else
    crow "xHTTP extra" "кнопка xHTTP → JSON ниже  ${M}тот же extra, что в профиле — подойдёт любой версии панели${Z}"
  fi
  cline "${A2}$(y_extra_json)${Z}"
  cnote "хост скопирован с другой ноды/CDN — «Расширенные» → кнопка xHTTP → замени чужой extra на этот"
  cend
}

y_uuid(){ cat /proc/sys/kernel/random/uuid 2>/dev/null || python3 -c 'import uuid;print(uuid.uuid4())'; }
y_tun_path(){
  local p="/"
  if [ "${MASK:-off}" = path ]; then p="${XPATH:-/}"
  elif [ "${MASK:-off}" = off ] && [ "$LIVE_SRC" = config ] && [ -n "$LIVE_PATH" ]; then p="$LIVE_PATH"; fi
  case "$p" in */) ;; *) p="${p}/" ;; esac
  printf '%s%s' "$p" "$(y_uuid)"
}
y_req(){
  local u="$1" tf h c; shift
  tf=$(mktemp /tmp/manualb.XXXXXX)
  h=$(curl -s -D- -o "$tf" --max-time 12 "$@" "$u" 2>/dev/null | tr -d '\r')
  c=$(grep -m1 '^HTTP' <<<"$h" | awk '{print $2}')
  printf '%s|%s|%s|%s' "${c:-000}" "$(md5sum "$tf" 2>/dev/null | cut -c1-12)" \
    "$(grep -i '^cache-control:' <<<"$h" | head -1 | sed 's/^[^:]*: *//')" "$(grep -ci '^x-cache:' <<<"$h")"
  rm -f "$tf"
}
y_direct(){  # y_direct путь
  if [ -n "$SOCKET" ]; then y_req "http://localhost$1" --unix-socket "$SOCKET"
  else y_req "http://127.0.0.1:${PORT:-4443}$1"; fi
}
y_via_origin(){  # y_via_origin путь [доп. опции]
  local p="$1"; shift
  y_req "https://${DOMAIN}$p" -k --resolve "${DOMAIN}:443:127.0.0.1" "$@"
}

y_origin_verdict(){  # y_origin_verdict [after] → печатает, 0 — ядро отвечает через nginx
  local tp o d oc om occ dc dm hop
  tp="$(y_tun_path)"; hop="$([ -n "$SOCKET" ] && echo "${SOCKET}" || echo "127.0.0.1:${PORT}")"
  IFS='|' read -r oc om occ _ <<<"$(y_via_origin "$tp")"
  IFS='|' read -r dc dm _ _ <<<"$(y_direct "$tp")"
  if [ "$oc" = 400 ] && [ "$om" = "$dm" ]; then
    ck_ok "origin → ядро: 400 на пути туннеля, ответ тот же, что у ядра напрямую"
    grep -qi 'no-store' <<<"$occ" && ck_ok "ответы с no-store — Яндекс их не закеширует" || ck_warn "в ответе нет Cache-Control: no-store"
    return 0
  fi
  if [ "${1:-}" = after ] && [ "$dc" = 000 ] && [ "$oc" = 502 ]; then
    warn "origin отвечает 502 — ядро ещё не слушает ${hop}"
    sub "так и должно быть, пока нода не подключена к панели и профиль не выбран;"
    sub "после этого повтори проверку: bash ${CDN_SCRIPT} --check"
    return 1
  fi
  case "$oc" in
    400) if [ "$dc" = 000 ]; then ck_bad "origin отвечает 400, а ядро на ${hop} молчит — отвечает кто-то другой"
         else ck_bad "origin отвечает 400, но не так, как ядро — nginx отвечает сам: proxy_pass не должен вести на :443"; fi
         ck_fix "в upstream должен быть ${hop}: grep server ${NGX_FILE:-/etc/nginx/sites-available/manual-yandex-cdn.conf}" ;;
    502) ck_bad "origin отвечает 502 — ядро не слушает ${hop}"
         ck_fix "нода подключена к панели? профиль с этим инбаундом выбран? порт в профиле другой — bash ${CDN_SCRIPT} --fix-port"
         [ "$NODE_NET" != host ] && [ -n "$NODE_NET" ] && ck_fix "remnanode в сети ${NODE_NET}: nginx не видит его 127.0.0.1 — перезапусти с --node" ;;
    404) ck_bad "origin отвечает 404 на пути туннеля — путь в nginx и в инбаунде разный"
         ck_fix "путь совпадает в трёх местах: инбаунд = nginx = хост; у ядра path без слэша? ядро дописывает / само" ;;
    504) ck_bad "origin отвечает 504 — ядро висит или порт закрыт на lo" ;;
    200) ck_bad "на пути туннеля отвечает сайт, а не ядро (200)"; ck_fix "маска путей не совпадает с инбаундом — перезапусти установку с нужным --mask" ;;
    301|302|308) ck_bad "origin отвечает редиректом ${oc} — CDN за ним не пойдёт" ;;
    000) ck_bad "origin не отвечает — nginx не слушает :443 или не читается сертификат"; ck_fix "systemctl status nginx; nginx -t" ;;
    *) ck_warn "origin ответил ${oc} — ожидалось 400" ;;
  esac
  return 1
}
y_root_verdict(){
  local c m cc body
  IFS='|' read -r c m cc _ <<<"$(y_via_origin /)"
  case "${MASK:-off}" in
    off) [ "$c" = 400 ] && ck_ok "корень / ведёт в ядро (400) — так и настроено" || ck_warn "корень / ответил ${c}, ждал 400 ядра" ;;
    root) body=$(curl -sk --max-time 8 --resolve "${DOMAIN}:443:127.0.0.1" "https://${DOMAIN}/" 2>/dev/null)
          [ "$c" = 200 ] && [ "$body" = ok ] && ck_ok "корень / отвечает «ok», ядро не светится" || ck_warn "корень / ответил ${c}, ждал 200 «ok»" ;;
    *) [ "$c" = 200 ] && ck_ok "корень / показывает сайт ($(y_decoy_root))" || ck_warn "корень / ответил ${c}, ждал сайт (200)" ;;
  esac
  case "${MASK:-off}" in off) ;; *) grep -qi 'no-store' <<<"$cc" || ck_warn "сайт на корне без no-store — Яндекс может залипнуть на кеше" ;; esac
}

ngx_port_fix(){
  [ -n "$SOCKET" ] && return 0
  local sp="$PORT" ss="$SOCKET" live
  YES=1 y_live_pick >/dev/null 2>&1 || true
  PORT="$sp"; SOCKET="$ss"
  if [ "$LIVE_SRC" != config ]; then
    if [ "$LIVE_SRC" = ports ] && [ "$LIVE_PORT" != "$NGX_UP" ]; then
      warn "конфиг ядра не читается, на loopback вижу :${LIVE_PORT}, а origin шлёт на :${NGX_UP}"
      sub "сам не переключаю: это может быть служебный порт. Если это инбаунд — bash ${CDN_SCRIPT} --port=${LIVE_PORT}"
    fi
    return 0
  fi
  case "$LIVE_LISTEN" in /*|@*)
    warn "инбаунд слушает сокет ${LIVE_LISTEN%%,*}, а origin шлёт на :${NGX_UP}"
    sub "перезапусти установку с --socket=${LIVE_LISTEN%%,*}"; return 0 ;;
  esac
  live="$LIVE_PORT"
  if [ "$live" = "$NGX_UP" ]; then ok "порты сходятся: XHTTP-инбаунд слушает 127.0.0.1:${NGX_UP}, origin шлёт туда же"; return 0; fi
  case "$live" in 53|61000|"${NODE_PORT:-2222}"|"${DEST_PORT:-x}"|"") return 0 ;;
    80|443) warn "в профиле у инбаунда порт ${live} — его держит nginx"; sub "верни в профиле \"port\": ${NGX_UP}; 443 пишут только в хосте"; return 0 ;; esac
  if [ "$LIVE_N" -gt 1 ]; then
    warn "у ядра несколько XHTTP-инбаундов, ни один не на :${NGX_UP}"
    sub "выбери нужный: bash ${CDN_SCRIPT} --port=<порт>"; return 0
  fi
  if [ "${PORT_SET:-0}" = 1 ]; then
    warn "ядро пока слушает :${live}, а ты задал --port=${NGX_UP}"
    sub "после смены профиля в панели (порт ${NGX_UP}) nginx уже ждёт его — до этого origin ответит 502"
    return 0
  fi
  warn "XHTTP-инбаунд слушает 127.0.0.1:${live}, а origin шлёт на :${NGX_UP} — из-за этого будет 502"
  dry "переключил бы origin на :${live}" && return 0
  yesno "переключить origin на :${live}?" Y || return 0
  sed -i "s|server 127.0.0.1:${NGX_UP};|server 127.0.0.1:${live};|; s|proxy_pass http://127.0.0.1:${NGX_UP};|proxy_pass http://127.0.0.1:${live};|" "$NGX_FILE"
  NGX_UP="$live"; ngx_apply; ok "origin шлёт на :${live}"
  PORT="$live"; y_state_save
  [ -f "$MANUAL_HOME/${CDN_SLUG}-profile.json" ] && profile_json >"$MANUAL_HOME/${CDN_SLUG}-profile.json"
  return 0
}

y_origin_after(){
  ck_reset
  y_origin_verdict after || true
  [ -z "$SOCKET" ] && [ -f "${NGX_FILE:-}" ] && ngx_port_fix
  return 0
}

y_ngx_up(){ grep -oE 'server (127\.0\.0\.1:[0-9]+|unix:[^;]+);' "$NGX_FILE" 2>/dev/null | head -1 | sed 's/^server //; s/;$//'; }
y_ck_server(){
  local e up o
  if ! has nginx; then ck_bad "nginx не стоит"; ck_fix "запусти установку: bash ${CDN_SCRIPT}"; return 0; fi
  if e=$(nginx -t 2>&1); then ck_ok "nginx -t: конфиг цел"
  else ck_bad "nginx -t: $(grep -m1 -E 'emerg|error' <<<"$e" | cut -c1-110)"; fi
  if y_listener_ok; then ck_ok "nginx держит $([ "${FRONT:-nginx}" = reality ] && echo "127.0.0.1:${DEST_PORT} за Reality" || echo ':443')"
  else o="$(port_owner 443)"; ck_bad "на $([ "${FRONT:-nginx}" = reality ] && echo "127.0.0.1:${DEST_PORT}" || echo ':443') не nginx${o:+ (${o})}"; ck_fix "перезапусти установку — она покажет, кто занял порт"; fi
  if nginx -T 2>/dev/null | grep -E "server_name[^;]*[[:space:]]${DOMAIN//./\\.}([[:space:]]|;)" >/dev/null; then ck_ok "конфиг для ${DOMAIN} подключён"
  else ck_bad "nginx не видит server_name ${DOMAIN}"; ck_fix "конфиг не подключён (sites-enabled?) — перезапусти установку"; fi
  if y_ngx_old_h2; then
    local h2; h2="$(nginx -T 2>/dev/null | awk '/^[[:space:]]*http2_max_header_size/{gsub(";","");print $2; exit}')"; h2="${h2:-16k}"
    case "$h2" in *[kK]) h2=$(( ${h2%?} * 1024 )) ;; *[mM]) h2=$(( ${h2%?} * 1048576 )) ;; esac
    if [ "$h2" -lt 32768 ] 2>/dev/null; then
      ck_bad "nginx $(ngx_ver): по HTTP/2 заголовки только до $((h2/1024)) КБ — пакеты отдачи не пройдут"
      ck_fix "в ${YC_HDR_CONF}: http2_max_field_size 16k; http2_max_header_size 64k; — или перезапусти установку"
    fi
  fi
  e="$(y_hdr_bytes | cut -d' ' -f1)"
  if y_hdr_ok; then ck_ok "nginx принимает заголовки до $((e/1024)) КБ — отдача в заголовках пройдёт"
  else ck_bad "nginx принимает заголовки только до $((e/1024)) КБ — пакеты отдачи получат 400"; ck_fix "впиши в ${YC_HDR_CONF}: large_client_header_buffers ${YC_NGX_HDR}; (или в nginx.conf, если там уже задан), потом nginx -t && systemctl reload nginx"; fi
  up="$(y_ngx_up)"
  y_xray_version
  YES=1 y_live_pick >/dev/null 2>&1 || true
  if [ -z "$LIVE_SRC" ]; then
    if y_core_bind_web; then
      ck_bad "ядро не запустилось: инбаунд в профиле на порту 80/443, а его держит nginx (failed to listen)"
      ck_fix "Config Profiles → инбаунд ${INB_TAG} → \"port\": ${PORT:-4443}; порт 443 пишут только в хосте"
    elif node_stopped_by_panel; then
      ck_bad "ядро не слушает: панель сама остановила его — у ноды не осталось включённых инбаундов или нода выключена"
      ck_fix "менял профиль и тег инбаунда сменился? Ноды → нода → профиль → включи инбаунд; затем в хостах и сквадах выбери этот инбаунд заново"
    else
      ck_bad "ядро не слушает XHTTP-инбаунд"
      ck_fix "нода подключена к панели, профиль выбран, инбаунд включён? (Ноды → профиль → Изменить)"
    fi
  else
    y_inspect_inbound ck
    if [ -n "$up" ]; then
      case "$LIVE_LISTEN" in
        /*|@*) [ "unix:${LIVE_LISTEN%%,*}" = "$up" ] && ck_ok "nginx шлёт в тот же сокет, где слушает ядро" || { ck_bad "nginx шлёт в ${up}, а ядро слушает ${LIVE_LISTEN%%,*}"; ck_fix "перезапусти установку с --socket=${LIVE_LISTEN%%,*}"; } ;;
        *) if [ "127.0.0.1:${LIVE_PORT}" = "$up" ]; then ck_ok "порты сходятся: nginx → ${up}, ядро там же"
           else ck_bad "nginx шлёт в ${up}, а ядро слушает :${LIVE_PORT} — из-за этого 502"; ck_fix "bash ${CDN_SCRIPT} --fix-port"; fi ;;
      esac
    fi
  fi
  y_node_state
  if [ "$XUI" = 1 ]; then ck_ok "ядро — 3x-ui${XUI_VER:+ (Xray ${XUI_VER})}"
  elif [ -n "$NODE_ST" ]; then
    [ "$NODE_ST" = running ] && ck_ok "remnanode ${NODE_ST} (${NODE_IMG})" || { ck_bad "remnanode ${NODE_ST}"; y_node_logs; }
    [ "$NODE_NET" = host ] || { ck_bad "remnanode в сети ${NODE_NET}: nginx не видит его 127.0.0.1"; ck_fix "пересоздай: bash ${CDN_SCRIPT} --node --secret-key-file=…"; }
    if [ -n "$NODE_PEER" ]; then ck_ok "панель ${NODE_PEER} подключена к ноде на :${NODE_PORT}"
    else ck_warn "к :${NODE_PORT} никто не подключён — панель не видит ноду"; ck_fix "в панели нажат Create? порт ${NODE_PORT} открыт для IP панели (и у хостера)?"; fi
    case "$SOCKET" in /dev/shm/*) docker inspect -f '{{range .Mounts}}{{.Destination}} {{end}}' remnanode 2>/dev/null | grep -q '/dev/shm' || { ck_bad "нода не видит /dev/shm — сокет ядра nginx не найдёт"; ck_fix "перезапусти с --node: compose получит volume /dev/shm"; } ;; esac
  elif [ "$LIVE_SRC" = "" ]; then ck_warn "remnanode не найден"; ck_fix "bash ${CDN_SCRIPT} --node"; fi
  if [ -z "$(ip -6 route show default 2>/dev/null)" ] && [ "$LIVE_SRC" = config ]; then
    case "${LIVE_OUT}${LIVE_DNS}" in
      *UseIPv4*|*ForceIPv4*) ck_ok "IPv6 на сервере нет, ядро ходит по IPv4 (UseIPv4)" ;;
      *) ck_warn "у сервера нет IPv6-маршрута, а ядро может ходить к сайтам по IPv6 — подключение будет, а сайты не откроются"
         ck_fix "в профиль: \"dns\": {\"queryStrategy\": \"UseIPv4\"} и у DIRECT \"domainStrategy\": \"UseIPv4\"" ;;
    esac
  fi
  return 0
}

y_ck_origin(){
  local c
  y_origin_verdict || true
  y_root_verdict
  c="$(hcode "https://${DOMAIN}$(y_tun_path)" -k --max-time 8)"
  case "$c" in
    400) ck_ok "снаружи по имени origin тоже отвечает 400" ;;
    000) ck_warn "по публичному имени origin отсюда не открылся"
         ck_fix "частая причина — сервер не может обратиться сам к себе по внешнему адресу; если и --ext из РФ молчит — закрыт файрвол хостера" ;;
    *) ck_warn "по публичному имени origin ответил ${c}" ;;
  esac
  if [ -n "$CDN_DOMAIN" ]; then
    c="$(hcode "https://${DOMAIN}$(y_tun_path)" -k --resolve "${DOMAIN}:443:127.0.0.1" -H "Host: ${CDN_DOMAIN}")"
    if [ "$c" = 400 ]; then ck_ok "с Host раздачи origin тоже ведёт в ядро"
    else ck_warn "с Host = ${CDN_DOMAIN} origin отвечает ${c}"; ck_fix "в ресурсе Host к источнику — только «Своё значение = ${DOMAIN}»"; fi
  fi
}

y_ck_origin_cert(){
  local f="" days d issr hk auth
  [ -s "$(le_live "$DOMAIN")/fullchain.pem" ] && f="$(le_live "$DOMAIN")/fullchain.pem"
  [ -z "$f" ] && [ -n "$CERT_FILE" ] && f="$CERT_FILE"
  [ -z "$f" ] && f="$(nginx -T 2>/dev/null | awk -v d="$DOMAIN" '/server_name/ && $0 ~ d {s=1} s && /ssl_certificate /{print $2; exit}' | tr -d ';')"
  if [ -z "$f" ] || ! days=$(cert_days "$f"); then ck_bad "не нашёл сертификат origin"; ck_fix "перезапусти установку"; return 0; fi
  issr="$(y_issuer "$f")"
  if [ "$days" -lt 0 ]; then ck_bad "сертификат origin просрочен — Яндекс рвёт TLS к origin"; ck_fix "certbot renew --cert-name ${DOMAIN} --force-renewal && systemctl reload nginx"
  elif [ "$days" -lt 20 ]; then ck_warn "сертификат origin кончится через ${days} дн."; ck_fix "certbot renew --dry-run --cert-name ${DOMAIN} — проверь, что продление проходит"
  else ck_ok "сертификат origin: ${issr:-?}, ещё ${days} дн."; fi
  cert_covers "$f" "$DOMAIN" || { ck_bad "сертификат не выписан на ${DOMAIN} — Яндекс сверяет имя по SNI"; ck_fix "перевыпусти: bash ${CDN_SCRIPT} (с --cert=le)"; }
  [ "$(openssl x509 -noout -issuer -in "$f" 2>/dev/null | sed 's/^issuer= *//')" = "$(openssl x509 -noout -subject -in "$f" 2>/dev/null | sed 's/^subject= *//')" ] && \
    { ck_bad "сертификат самоподписанный — Яндекс такой источник не примет"; ck_fix "bash ${CDN_SCRIPT} --cert=le"; }
  [ -d "$(le_live "$DOMAIN")" ] || return 0
  auth="$(y_renew_auth "$DOMAIN")"
  case "$auth" in
    webroot) ck_ok "продление через webroot — nginx не останавливается" ;;
    standalone|nginx) ck_bad "продление через ${auth} — при работающем nginx сорвётся, и на 90-й день CDN ляжет"; ck_fix "bash ${CDN_SCRIPT} --renew-fix" ;;
  esac
  if systemctl is-enabled --quiet certbot.timer 2>/dev/null || [ -f /etc/cron.d/certbot ] || [ -f /etc/cron.d/manual-certbot ]; then ck_ok "автопродление включено"
  else ck_warn "автопродление не включено"; ck_fix "systemctl enable --now certbot.timer"; fi
  hk=$(grep -ls 'nginx' /etc/letsencrypt/renewal-hooks/deploy/* 2>/dev/null | head -1)
  if [ -n "$hk" ] || grep -qE '^(renew_hook|deploy_hook).*nginx' "$(y_renew_conf "$DOMAIN")" 2>/dev/null; then ck_ok "после продления nginx перечитывает сертификат${hk:+ (${hk##*/})}"
  else ck_bad "нет хука перезагрузки nginx — продлённый сертификат nginx не увидит"; ck_fix "bash ${CDN_SCRIPT} --renew-fix"; fi
  if [ "$CK_RENEW" = 1 ]; then
    if run "пробное продление certbot --dry-run" renew_dry "$DOMAIN"; then ck_ok "пробное продление прошло"
    else ck_bad "пробное продление не прошло"; le_explain "$LOG"; fi
  fi
  return 0
}

y_ck_origin_dns(){
  local ttl
  if dns_points_here "$DOMAIN" >/tmp/manualdns.$$ 2>&1; then ck_ok "${DOMAIN} смотрит на этот сервер"
  else CK_BAD=$((CK_BAD+1)); sed 's/^/  /' /tmp/manualdns.$$ | tail -4; fi
  rm -f /tmp/manualdns.$$
  ttl=$(dig +noall +answer +time=3 +tries=1 "$DOMAIN" A 2>/dev/null | grep -v '^;' | awk 'NR==1{print $2}')
  [ -n "$ttl" ] && [ "$ttl" -gt 3600 ] 2>/dev/null && sub "TTL записи ${ttl} с — при переезде эджи ещё столько же будут ходить на старый IP"
  return 0
}

Y_EDGE_DEAD=0; Y_CDN_YC=0
y_zone_of(){  # ближайшая зона с NS: cdn.a.example.ru → example.ru
  local s="${1#*.}" z
  has dig || return 1
  while [[ "$s" == *.* ]]; do
    z="$(dig +noall +answer +time=3 +tries=1 NS "$s" 2>/dev/null | awk '$4=="NS"{print $1; exit}')"
    [ -n "$z" ] && { printf '%s' "${z%.}"; return 0; }
    s="${s#*.}"
  done
  return 1
}
y_ck_cdn_dns(){
  local ch a x mine r id code zone ns ac aa dz
  ch="$(y_cname_chain "$CDN_DOMAIN" | tr '\n' ' ')"; a="$(dns_a "$CDN_DOMAIN")"
  [ "${REMOTE:-0}" = 1 ] && mine="" || mine="$(my_addrs)"
  sub "${CDN_DOMAIN} → ${ch:-${a:-не резолвится}}"
  Y_CDN_YC=0
  if grep -q 'yccdn' <<<"$ch"; then ck_ok "CNAME ведёт на Yandex CDN"; Y_CDN_YC=1
  elif [ -z "$a" ]; then ck_bad "домен раздачи не резолвится"; ck_fix "CNAME ${CDN_DOMAIN} → адрес из карточки ресурса (…topology.gslb.yccdn.ru); только что создал — подожди"
  else
    r=""
    for x in $a; do
      if [ -n "$mine" ] && grep -qxF "$x" <<<"$mine"; then r=origin; break; fi
      y_is_cf "$x" && { r=cf; break; }
    done
    case "$r" in
      origin) ck_bad "${CDN_DOMAIN} смотрит прямо на этот сервер — клиенты идут мимо CDN"; ck_fix "удали A-запись, поставь CNAME на адрес ресурса" ;;
      cf) ck_bad "${CDN_DOMAIN} ведёт в Cloudflare — трафик уходит не в Яндекс"; ck_fix "в Cloudflare выключи оранжевое облако (DNS only)" ;;
      *) ck_bad "CNAME не на *.gslb.yccdn.ru — клиенты пойдут мимо CDN"; ck_fix "в поле «Имя» — короткое имя; в Cloudflare серое облако" ;;
    esac
  fi
  for r in 1.1.1.1 77.88.8.8; do
    has dig || break
    y_dig "@$r" "$CDN_DOMAIN" | grep -q yccdn || { grep -q yccdn <<<"$ch" && ck_warn "резолвер ${r} ещё не видит CNAME — запись расходится, подожди"; }
  done
  id="$(grep -oE '[a-z0-9-]+\.topology\.gslb\.yccdn\.ru' <<<"$ch" | head -1)"
  if [ -n "$id" ]; then
    code="$(hcode "http://${id}/" --max-time 10)"
    if [ "$code" != 000 ]; then ck_ok "ресурс отвечает по своему техническому имени ${id} (HTTP ${code})"
    else sub "техническое имя ресурса ${id} с этого сервера не ответило — это не ошибка, если ниже эдж отдаёт твой сертификат;"
         sub "если эдж тоже молчит — ресурс выключен или аккаунт Яндекса приостановлен (неоплата)"; fi
  fi
  has dig || return 0
  ac="$(y_dig CNAME "_acme-challenge.${CDN_DOMAIN}" | head -1)"
  zone="$(y_zone_of "$CDN_DOMAIN" || true)"
  if grep -q 'yandexcloud' <<<"$ac"; then ck_ok "_acme-challenge на месте: ${ac}"; return 0; fi
  if [ -n "$zone" ]; then
    ns="$(y_dig NS "$zone" | head -1)"
    [ -n "$ns" ] && aa="$(y_dig "@${ns}" CNAME "_acme-challenge.${CDN_DOMAIN}" | head -1)"
    dz="$(y_dig CNAME "_acme-challenge.${CDN_DOMAIN}.${zone}" | head -1)"
  fi
  if [ -n "${aa:-}" ]; then ck_warn "у NS зоны запись _acme-challenge есть (${aa}), у публичных резолверов ещё нет"; ck_fix "отрицательный кеш DNS держится до часа — подожди, ничего не меняй"
  elif [ -n "${dz:-}" ]; then ck_bad "запись лежит как _acme-challenge.${CDN_DOMAIN}.${zone} — зона задвоена"; ck_fix "в поле «Имя» впиши только _acme-challenge.${CDN_DOMAIN%."$zone"}"
  else ck_warn "нет CNAME _acme-challenge.${CDN_DOMAIN}"; ck_fix "без неё сертификат раздачи не выпустится и не продлится"; ck_fix "значение — на странице сертификата в Certificate Manager"; fi
}

y_ck_edge_cert(){
  local t cn iss dd i own=0 def=0 other=0 mind=9999 ct
  t="$(tls_peek "$CDN_DOMAIN")"
  if [ -z "$t" ]; then
    Y_EDGE_DEAD=1
    ck_warn "эдж не отдал сертификат по ${CDN_DOMAIN}:443 отсюда"
    ck_fix "эджи Яндекса часто не отвечают зарубежным серверам — повтори из РФ (или --check --remote с домашнего ПК)"
    return 0
  fi
  for i in 1 2 3 4 5 6 7 8 9 10; do
    [ "$i" -gt 1 ] && t="$(tls_peek "$CDN_DOMAIN")"
    IFS='|' read -r cn iss dd <<<"$t"
    if [ "$cn" = "$CDN_DOMAIN" ]; then own=$((own+1)); [ "${dd:-0}" -lt "$mind" ] && mind="$dd"
    elif grep -qi 'yccdn\|yandex' <<<"$cn"; then def=$((def+1))
    elif [ -n "$cn" ]; then other=$((other+1)); fi
  done
  if [ "$own" = 10 ]; then ck_ok "эдж отдаёт свой сертификат ${CDN_DOMAIN} 10 из 10 (${iss}, ещё ${mind} дн.)"
  elif [ "$own" -gt 0 ]; then ck_warn "свой сертификат ${own} из 10, стандартный ${def} — Яндекс ещё раскладывает сертификат по своим серверам"; ck_fix "обычно 20–40 минут; клиенты в это время переподключаются"
  elif [ "$def" -gt 0 ]; then
    ck_bad "эдж отдаёт дефолтный сертификат ${cn} — клиенты рвут TLS"
    ct="$(curl -s --max-time 15 "https://crt.sh/?q=${CDN_DOMAIN}&output=json" 2>/dev/null | grep -c 'Let' || true)"
    if [ "${ct:-0}" -gt 0 ]; then ck_fix "в CT-логах сертификат есть — он выпущен, но не привязан: ресурс → Дополнительно → Сертификат из Certificate Manager"
    else ck_fix "Яндекс ещё не выпустил сертификат: проверь статус в Certificate Manager и _acme-challenge; висит больше часа — закажи заново"; fi
  else ck_bad "эдж отдаёт чужой сертификат: ${cn:-?}"; fi
  [ "$own" -gt 0 ] && [ "$mind" -lt 20 ] && { ck_warn "сертификат раздачи кончится через ${mind} дн. — Яндекс не продлил"; ck_fix "проверь _acme-challenge (задвоенная зона — частая причина)"; }
  return 0
}

y_hdr(){ curl -s -D- -o /dev/null --max-time 20 "$@" 2>/dev/null | tr -d '\r'; }
y_ck_edge_chain(){
  local tp h code ch loc rid h1 h2 c1 c2 cp co cc
  tp="$(y_tun_path)"
  h="$(y_hdr "http://${CDN_DOMAIN}${tp}")"
  code="$(grep -m1 '^HTTP' <<<"$h" | awk '{print $2}')"; ch="$(grep -i '^cache-host' <<<"$h" | head -1 | sed 's/^[^:]*: *//')"
  loc="$(grep -i '^location' <<<"$h" | head -1 | sed 's/^[^:]*: *//')"; rid="$(grep -i '^x-request-id' <<<"$h" | head -1 | sed 's/^[^:]*: *//')"
  if [ -z "$code" ] && [ "$Y_EDGE_DEAD" = 1 ]; then
    ck_warn "эдж отсюда не отвечает и по :80 — цепочку проверь из РФ"
    ck_fix "bash ${CDN_SCRIPT} --check --remote --cdn=${CDN_DOMAIN} --origin=${DOMAIN} на машине в России"
    return 0
  fi
  if [ "$code" = 400 ] && [ -n "$ch" ]; then ck_ok "эдж ${ch} → origin → ядро: ответ 400 — цепочка до ядра работает"
  elif [ -n "$ch" ] && { [ "$code" = 502 ] || [ "$code" = 504 ]; }; then
    ck_bad "эдж ${ch} получил ${code} — до origin не достал"
    ck_fix "SNI-хост в ресурсе = ${DOMAIN}, протокол HTTPS; IP origin не заблокирован в РФ (--ext)"
    [ -n "$rid" ] && ck_fix "для поддержки Яндекса: x-request-id ${rid}"
  elif [[ "$code" =~ ^30 ]]; then
    case "$loc" in
      https://"$DOMAIN"*) ck_bad "эдж вернул редирект на https://${DOMAIN} — ресурс ходит к источнику по HTTP"; ck_fix "Протокол для источников = HTTPS" ;;
      https://"$CDN_DOMAIN"*) ck_warn "эдж переадресует :80 на HTTPS — смотрю цепочку по https"; ck_fix "для проверок и запасного сертификата: переадресация = Не использовать" ;;
      *) ck_bad "эдж ответил ${code} → ${loc:-?}" ;;
    esac
  elif [ -n "$ch" ] && [ "$code" = 200 ]; then ck_bad "эдж ${ch} ответил 200 на пути туннеля — там сайт или кеш, а не ядро"; ck_fix "маска путей nginx не совпадает с инбаундом, или Яндекс отдаёт старое из кеша"
  elif [ -n "$ch" ]; then ck_bad "эдж ${ch} ответил ${code} — до ядра не дошло"; ck_fix "Host к источнику = Своё значение → ${DOMAIN}; кеширование выключено"
  else ck_warn "ответ без cache-host (код ${code:-000}) — запрос шёл не через эдж Яндекса"; ck_fix "эджи в сетях операторов отвечают своим абонентам — повтори проверку из РФ"; fi

  h1="$(y_hdr "https://${CDN_DOMAIN}${tp}" -k --http1.1)"; c1="$(grep -m1 '^HTTP' <<<"$h1" | awk '{print $2}')"
  if curl -V 2>/dev/null | grep -qi http2; then
    h2="$(y_hdr "https://${CDN_DOMAIN}${tp}" -k --http2)"; c2="$(grep -m1 '^HTTP' <<<"$h2" | awk '{print $2}')"
  else c2="$c1"; fi
  if [ "$c1" = 400 ] && [ "$c2" = 400 ]; then ck_ok "по HTTPS туннель доходит до ядра и по HTTP/1.1, и по HTTP/2"
  elif [ "$c1" = 400 ]; then ck_warn "HTTP/1.1 доходит, HTTP/2 — ${c2:-нет ответа}"; ck_fix "у нового ресурса HTTP/2 включается не сразу — подожди несколько минут, ноду не трогай"
  elif [ -n "$c1$c2" ]; then ck_bad "по HTTPS ответ ${c1:-000}/${c2:-000} вместо 400"
  fi
  cc="$(y_hdr "https://${CDN_DOMAIN}/" -k)"
  if grep -qi '^age:' <<<"$cc"; then ck_bad "эдж отдаёт корень из кеша (есть age:)"; ck_fix "ресурс → Очистить кеш /* и выключи кеширование; не помогло — новый домен раздачи"
  elif [ -n "$cc" ] && grep -qi 'no-store' <<<"$cc"; then ck_ok "кеширования нет: no-store доходит до клиента"
  elif [ -n "$cc" ]; then ck_warn "эдж не передал no-store — проверь, что кеширование выключено"; fi
  cp="$(hcode "http://${CDN_DOMAIN}${tp}" -X POST)"
  case "$cp" in
    405) ck_ok "POST → 405: Яндекс не пропускает POST, поэтому аплинк в инбаунде — GET, всё верно" ;;
    400) ck_ok "POST пропускается (400) — методы в ресурсе шире GET/HEAD, аплинк GET всё равно нужен" ;;
    000|'') ;;
    *) sub "POST вернул ${cp}" ;;
  esac
  co="$(hcode "https://${CDN_DOMAIN}/" -k -H 'Host: example.com')"
  sub "чужой Host на эдже → ${co:-000}: эдж такие рвёт, это норма"
  [ "${PORT:-443}" != 443 ] && sub "порт хоста в панели — 443, не ${PORT}: на ${PORT} эдж не ответит"
  return 0
}

y_ck_load(){
  local est tw a wc n edge e5 top r1 r2 dt rate mon v
  if [ -z "$SOCKET" ] && [ -n "${PORT:-}" ]; then
    IFS='|' read -r est tw <<<"$(tw_stats "$PORT")"
    if { [ "${tw:-0}" -gt 200 ] && [ "${tw:-0}" -gt $(( ${est:-0} * 4 )) ]; } || { [ "${tw:-0}" -gt 2000 ] && [ "${est:-0}" -lt 300 ]; }; then ck_warn "к ядру ${est} живых соединений и ${tw} в TIME_WAIT — пула keepalive нет"; ck_fix "перезапусти установку: пул ставится сам"
    else ck_ok "соединений к ядру: ${est:-0} живых, ${tw:-0} в TIME_WAIT"; fi
  fi
  wc=$(grep -oE 'worker_connections[[:space:]]+[0-9]+' /etc/nginx/nginx.conf 2>/dev/null | grep -oE '[0-9]+' | head -1)
  a=$(ngx_alerts)
  if ! has nginx; then :
  elif [ "${a:-0}" -gt 0 ]; then ck_warn "nginx ${a} раз упирался в worker_connections (${wc:-?})"; ck_fix "bash ${CDN_SCRIPT} --tune"
  elif [ "${wc:-0}" -lt 16384 ]; then ck_warn "worker_connections ${wc:-768} — под нагрузкой этого мало, соединения начнут обрываться"; ck_fix "bash ${CDN_SCRIPT} --tune"
  else ck_ok "nginx: ${wc} соединений на воркер, в лимит не упирался"; fi
  if [ -r "$YC_ACCESS_LOG" ]; then
    n=$(tail -n 20000 "$YC_ACCESS_LOG" | wc -l)
    edge=$(tail -n 20000 "$YC_ACCESS_LOG" | grep -c '^188\.72\.' || true)
    e5=$(tail -n 20000 "$YC_ACCESS_LOG" | awk '$9 ~ /^5/' | wc -l)
    if [ "${n:-0}" -gt 0 ]; then
      top=$(tail -n 20000 "$YC_ACCESS_LOG" | awk '{print $1}' | sort | uniq -c | sort -rn | head -3 | awk '{printf "%s×%s ", $2, $1}')
      if [ "${FRONT:-nginx}" = reality ]; then sub "за Reality nginx видит всех как 127.0.0.1 — эджи по логу не отличить"
      elif [ "$edge" -gt 0 ]; then ck_ok "эджи Яндекса ходят сюда: ${edge} из ${n} последних запросов"
      else ck_warn "в логе нет запросов с 188.72.x — эджи сюда пока не ходят"
        ck_fix "IP МегаФона и Ростелекома бывают эджами Яндекса, проверка:"
        ck_fix "openssl s_client -connect <IP>:443 -servername ${DOMAIN}"; fi
      sub "чаще всего: ${top}"
      if [ "$e5" -gt 10 ] && [ "$e5" -gt $(( n / 50 )) ]; then
        local c5 p5 lp
        c5=$(tail -n 20000 "$YC_ACCESS_LOG" | awk '$9 ~ /^5/ {print $9}' | sort | uniq -c | sort -rn | awk '{printf "%s×%s ", $2, $1}')
        ck_warn "ответов 5xx: ${e5} из ${n} (${c5% })"
        p5=$(tail -n 20000 "$YC_ACCESS_LOG" | awk '$9 == 500 {print $7}' | sed -E 's#/[^/]+(/[0-9]+)?$#/#' | sort | uniq -c | sort -rn | head -1 | awk '{print $2}')
        lp="${LIVE_PATH:-/}"; case "$lp" in */) ;; *) lp="${lp}/" ;; esac
        if [ -n "$p5" ] && [ "$p5" != "$lp" ] && [ "$LIVE_SRC" = config ]; then
          ck_fix "500 идут на путь ${p5}, а у ядра ${lp} — это старые подписки: клиентам обновить подписку"
        else ck_fix "502 — ядро не слушает, 504 — ядро висит, 500 — путь или extra клиента не как у ядра; смотри --check выше"; fi
      fi
      r1=$(tail -n 20000 "$YC_ACCESS_LOG" | head -1 | grep -oE '\[[^]]+\]' | tr -d '[]' | sed 's#/# #g; s#:# #')
      r2=$(tail -n 1 "$YC_ACCESS_LOG" | grep -oE '\[[^]]+\]' | tr -d '[]' | sed 's#/# #g; s#:# #')
      dt=$(( $(date -d "$r2" +%s 2>/dev/null || echo 0) - $(date -d "$r1" +%s 2>/dev/null || echo 0) ))
      if [ "$dt" -gt 60 ]; then
        rate=$(( n * 86400 / dt )); mon=$(( rate * 30 / 1000000 ))
        if [ "$mon" -ge 100 ]; then ck_warn "запросов ~${rate} в сутки ≈ ${mon} млн в месяц — сверх 100 млн Яндекс берёт деньги"
        else sub "запросов ~${rate} в сутки ≈ ${mon} млн в месяц (бесплатно 100 млн на ресурс)"; fi
      fi
    fi
  fi
  v=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
  [ "$v" = bbr ] && ck_ok "BBR включён" || { ck_warn "управление перегрузкой ${v:-?}, не BBR"; ck_fix "bash ${CDN_SCRIPT} --tune"; }
  [ "$(sysctl -n net.ipv4.tcp_slow_start_after_idle 2>/dev/null)" = 0 ] || { ck_warn "tcp_slow_start_after_idle = 1: после паузы туннель разгоняется заново"; ck_fix "bash ${CDN_SCRIPT} --tune"; }
  ! has nginx || { has logrotate && [ -f /etc/logrotate.d/nginx ]; } || ck_warn "нет ротации логов nginx — access.log растёт до гигабайтов"
  [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = no ] && ck_warn "часы не синхронизированы — TLS может сбоить"
  v="$(y_mtu)"; [ -n "$v" ] && [ "$v" -lt 1500 ] 2>/dev/null && { [ -f "$YC_MSS_UNIT" ] && ck_ok "MTU ${v}, подрезка MSS включена" || { ck_warn "MTU ${v} меньше 1500 — большие потоки могут рваться"; ck_fix "bash ${CDN_SCRIPT} --tune --mss-clamp"; }; }
  v="$(awk '/^cpu /{t=$2+$3+$4+$5+$6+$7+$8+$9; if(t>0) printf "%.0f", $9*100/t}' /proc/stat 2>/dev/null)"
  [ "${v:-0}" -ge 5 ] && ck_warn "steal ${v}%: сосед по хосту отнимает процессор — пинг и скорость проседают"
  return 0
}

Y_CH_NODES="node=ru1.node.check-host.net&node=ru2.node.check-host.net&node=ru3.node.check-host.net"
y_ch_start(){  # y_ch_start tcp|http цель → request_id
  curl -s --max-time 15 -H 'Accept: application/json' "https://check-host.net/check-${1}?host=${2}&${Y_CH_NODES}" 2>/dev/null |
    python3 -c 'import json,sys;print(json.load(sys.stdin).get("request_id",""))' 2>/dev/null
}
y_ch_result(){  # y_ch_result id tcp|http → «успешных/всего|подробности»
  curl -s --max-time 15 -H 'Accept: application/json' "https://check-host.net/check-result/${1}" 2>/dev/null | python3 -c '
import json,sys
kind=sys.argv[1]
try: r=json.load(sys.stdin)
except Exception: print("0/0|нет ответа"); sys.exit()
ok=n=0; parts=[]
for node,v in sorted(r.items()):
    short=node.split(".")[0]; n+=1
    if not v or v==[None]: parts.append(short+": ждём"); continue
    x=v[0]
    if kind=="tcp":
        if isinstance(x,dict) and "time" in x: ok+=1; parts.append("%s: %.2fс" % (short,x["time"]))
        else: parts.append(short+": "+str((x or {}).get("error","нет"))[:24])
    else:
        code=str(x[3]) if isinstance(x,list) and len(x)>3 else "—"
        if code not in ("—","None"): ok+=1
        parts.append(short+": "+code)
print("%d/%d|%s" % (ok,n,"  ".join(parts)))
' "$2"
}
_y_ext_run(){
  local i1 i2 i3
  i1="$(y_ch_start tcp "${Y_EXT_IP}:443")"; i2="$(y_ch_start tcp "1.1.1.1:443")"
  [ -n "$CDN_DOMAIN" ] && i3="$(y_ch_start http "https://${CDN_DOMAIN}$(y_tun_path)")"
  sleep 12
  Y_EXT_O="$( [ -n "$i1" ] && y_ch_result "$i1" tcp)"; Y_EXT_C="$( [ -n "$i2" ] && y_ch_result "$i2" tcp)"
  Y_EXT_H="$( [ -n "${i3:-}" ] && y_ch_result "$i3" http)"
  return 0
}
y_ck_ext(){
  has python3 || { ck_warn "для --ext нужен python3"; return 0; }
  Y_EXT_IP="$(dns_a "$DOMAIN" | head -1)"; Y_EXT_IP="${Y_EXT_IP:-$SRV_IP}"
  [ -n "$Y_EXT_IP" ] || { ck_warn "не знаю IP origin"; return 0; }
  spin_eval "спрашиваю узлы check-host в РФ (≈15 с)" _y_ext_run Y_EXT_O Y_EXT_C Y_EXT_H
  local oo oc
  oo="${Y_EXT_O%%|*}"; oc="${Y_EXT_C%%|*}"
  [ -n "$Y_EXT_O" ] || { ck_warn "check-host не ответил — повтори позже"; return 0; }
  sub "origin ${Y_EXT_IP}:443 из РФ — ${Y_EXT_O#*|}"
  sub "контроль 1.1.1.1:443 — ${Y_EXT_C#*|}"
  if [ "${oo%%/*}" -ge 2 ]; then ck_ok "origin виден из РФ (${oo})"
  elif [ "${oc%%/*}" -ge 2 ]; then ck_bad "из РФ origin не открывается (${oo}), а контроль открывается — IP origin заблокирован"; ck_fix "кеши Яндекса внутри операторов ходят через тот же фильтр и отдадут 504. Лечится новым IP; экранирование источников — платная крайняя мера"
  else ck_warn "узлы check-host сами недоступны — результат не показателен"; fi
  [ -n "$Y_EXT_H" ] && sub "https://${CDN_DOMAIN} из РФ — ${Y_EXT_H#*|}  (400 — значит, отвечает)"
  return 0
}

_y_scan_one(){ printf '%s %s\n' "$2" "$(curl -sk -o /dev/null -w '%{http_code}' --connect-timeout 4 --max-time 8 --resolve "${1}:443:${2}" "https://${1}${3}" 2>/dev/null)"; }
_y_scan_run(){
  local tp; tp="$(y_tun_path)"
  export -f _y_scan_one
  Y_SCAN="$(printf '%s\n' $YC_EDGES | xargs -P 13 -I{} bash -c '_y_scan_one "$0" "$1" "$2"' "$CDN_DOMAIN" {} "$tp" 2>/dev/null | sort -V | tr '\n' ';')"
  return 0
}
y_ck_edge_scan(){
  spin_eval "стучусь в $(wc -w <<<"$YC_EDGES") эджей Яндекса" _y_scan_run Y_SCAN
  local good="" bad=0 ip c n=0
  while IFS=' ' read -r ip c; do
    [ -n "$ip" ] || continue; n=$((n+1))
    if [ "$c" = 400 ]; then good="${good} ${ip}"; else bad=$((bad+1)); fi
  done < <(tr ';' '\n' <<<"$Y_SCAN")
  if [ -n "$good" ]; then
    ck_ok "отвечают 400 отсюда: $(wc -w <<<"$good") из ${n}"
    printf '%s\n' $good | paste -sd' ' | fold -s -w 70 | sed "s/^/      ${A2}/; s/$/${Z}/"
    sub "закрепить эдж: на хосте Адрес = IP эджа, SNI и Host = ${CDN_DOMAIN}"
  else ck_warn "отсюда не ответил ни один эдж из ${n}"; ck_fix "эджи Яндекса часто закрыты для зарубежных сетей — повтори --edge-scan из РФ"; fi
}

y_xray_bin(){
  local b pid
  for b in "$(command -v xray 2>/dev/null)" /usr/local/bin/xray /usr/local/x-ui/bin/xray-linux-*; do
    [ -n "$b" ] && [ -x "$b" ] && { printf '%s' "$b"; return 0; }
  done
  pid="$(pgrep -x rw-core 2>/dev/null | head -1)"
  if [ -n "$pid" ] && cp "/proc/$pid/exe" /tmp/manual-xray-check 2>/dev/null; then chmod 700 /tmp/manual-xray-check; printf '/tmp/manual-xray-check'; return 0; fi
  return 1
}
y_sub_parse(){  # y_sub_parse файл-подписки домен socks-порт выход.json [direct-порт]
  python3 - "$@" <<'PY'
import base64,json,sys,urllib.parse as u
src,cdn,socks,out=sys.argv[1],sys.argv[2],int(sys.argv[3]),sys.argv[4]
direct=sys.argv[5] if len(sys.argv)>5 else ""
body=open(src,encoding="utf-8",errors="ignore").read().strip()
txt=body
if "vless://" not in body:
    try: txt=base64.b64decode(body+"="*(-len(body)%4)).decode("utf-8","ignore")
    except Exception: txt=body
links=[l.strip() for l in txt.replace("\r","").split("\n") if l.strip().startswith("vless://")]
cands=[]
for l in links:
    p=u.urlsplit(l); q=dict(u.parse_qsl(p.query))
    if q.get("type") not in ("xhttp","splithttp"): continue
    score=2 if cdn in (p.hostname,q.get("sni"),q.get("host")) else 1
    cands.append((score,p,q))
if not cands:
    print(json.dumps({"err":"в подписке нет xhttp-ссылок","links":len(links)})); sys.exit()
cands.sort(key=lambda c:-c[0]); _,p,q=cands[0]
extra={}
if q.get("extra"):
    try: extra=json.loads(q["extra"])
    except Exception: extra={}
xs={"path":q.get("path","/"),"mode":q.get("mode","auto")}
if q.get("host"): xs["host"]=q["host"]
if extra: xs["extra"]=extra
ss={"network":"xhttp","xhttpSettings":xs,"security":"none"}
if q.get("security")=="tls":
    ss["security"]="tls"
    ss["tlsSettings"]={"serverName":q.get("sni") or p.hostname,"alpn":[a for a in q.get("alpn","h2,http/1.1").split(",") if a],"fingerprint":q.get("fp") or "firefox"}
def cfg(addr,port,stream,sp):
    return {"log":{"loglevel":"warning"},"inbounds":[{"listen":"127.0.0.1","port":sp,"protocol":"socks","settings":{"udp":False}}],
            "outbounds":[{"protocol":"vless","settings":{"vnext":[{"address":addr,"port":port,"users":[{"id":p.username,"encryption":"none"}]}]},"streamSettings":stream}]}
json.dump(cfg(p.hostname,p.port or 443,ss,socks),open(out,"w"))
if direct:
    ds=json.loads(json.dumps(ss)); ds["security"]="none"; ds.pop("tlsSettings",None); ds["xhttpSettings"]["host"]=cdn
    json.dump(cfg("127.0.0.1",int(direct),ds,socks+1),open(out+".direct","w"))
print(json.dumps({"addr":p.hostname,"port":p.port or 443,"sni":q.get("sni",""),"host":q.get("host",""),"path":q.get("path","/"),
  "alpn":q.get("alpn",""),"fp":q.get("fp",""),"mode":q.get("mode",""),"extra":bool(extra),
  "method":extra.get("uplinkHTTPMethod",q.get("uplinkHTTPMethod","POST")),
  "upl":extra.get("uplinkDataPlacement","body"),"ukey":extra.get("uplinkDataKey",""),"sec":q.get("security",""),"name":u.unquote(p.fragment or "")},ensure_ascii=False))
PY
}
y_js(){ python3 -c 'import json,sys;v=json.loads(sys.argv[1]).get(sys.argv[2],"");print(str(v).lower() if isinstance(v,bool) else v)' "$1" "$2" 2>/dev/null; }
y_tunnel_try(){  # y_tunnel_try бинарь конфиг socks-порт подпись → печатает ck_*
  local xb="$1" cf="$2" sp="$3" lbl="$4" pid ip i c t ok204=0 sp10 yt
  "$xb" run -c "$cf" >"/tmp/manual-xc.$$.log" 2>&1 &
  pid=$!
  if ! wait_for "поднимаю клиент Xray (${lbl})" 10 sh -c "ss -Hltn 'sport = :${sp}' | grep -q ."; then
    ck_bad "клиент Xray не запустился: $(tail -1 "/tmp/manual-xc.$$.log" | cut -c1-100)"; kill "$pid" 2>/dev/null; return 0
  fi
  ip="$(curl -s --max-time 20 --socks5-hostname "127.0.0.1:${sp}" "${MANUAL_IP_URL:-https://api.ipify.org}" 2>/dev/null | tr -d '[:space:]')"
  for i in 1 2 3; do
    c="$(curl -s -o /dev/null -w '%{http_code} %{time_total}' --max-time 15 --socks5-hostname "127.0.0.1:${sp}" "${MANUAL_204_URL:-http://cp.cloudflare.com/generate_204}" 2>/dev/null)"
    [[ "$c" == 204* ]] || [[ "$c" == 200* ]] && { ok204=$((ok204+1)); t="${c#* }"; }
  done
  yt="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 --socks5-hostname "127.0.0.1:${sp}" "${MANUAL_YT_URL:-https://www.youtube.com/}" 2>/dev/null)"
  sp10="$(curl -s -o /dev/null -w '%{speed_download}' --max-time 40 --socks5-hostname "127.0.0.1:${sp}" "${MANUAL_BIG_URL:-https://speed.cloudflare.com/__down?bytes=10000000}" 2>/dev/null)"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  if [ "$ok204" -ge 2 ]; then
    ck_ok "${lbl}: туннель живой — выход ${ip:-?}, generate_204 ${ok204}/3 (${t:-?} с)"
    [ -n "$sp10" ] && sub "YouTube ${yt:-000} · 10 МБ со скоростью $(awk -v s="${sp10:-0}" 'BEGIN{printf "%.1f", s*8/1000000}') Мбит/с"
  else
    ck_bad "${lbl}: туннель не встал (generate_204 ${ok204}/3, выход ${ip:-нет})"
    tail -3 "/tmp/manual-xc.$$.log" 2>/dev/null | cut -c1-120 | sed "s/^/      ${M}│${Z} /"
  fi
  rm -f "/tmp/manual-xc.$$.log"
}
y_sub_vs_live(){
  local s="$1" ck lk cp lp
  [ "$LIVE_SRC" = config ] || return 0
  ck="$(y_js "$s" ukey)"; lk="${LIVE_UPKEY:-}"
  if [ "$(y_js "$s" upl)" = header ] && [ "${LIVE_UPPL:-}" = header ]; then
    [ "${ck:-X-Data}" = "${lk:-X-Data}" ] || { ck_bad "ключ отдачи у клиента ${ck:-X-Data}, у ядра ${lk:-X-Data} — ядро не найдёт данные, трафика нет"; ck_fix "uplinkDataKey одинаковый в extra инбаунда и в xHTTP extra хоста"; }
  fi
  cp="$(y_js "$s" path)"; cp="${cp%/}"; lp="${LIVE_PATH%/}"
  [ "${cp:-}" = "${lp:-}" ] || { ck_bad "путь у клиента ${cp:-/}, у ядра ${lp:-/} — ядро ответит 404/500 на каждый запрос"; ck_fix "путь совпадает в трёх местах: инбаунд = хост (поле «Путь» и path в xHTTP extra) = подписка"; }
  return 0
}
y_ck_sub(){
  has python3 || { ck_warn "для --sub нужен python3"; return 0; }
  local xb tf cf s sp=10868 v
  xb="$(y_xray_bin)" || { ck_warn "нет бинаря Xray для живого теста"; ck_fix "поставь xray или запусти проверку на ноде с remnanode"; return 0; }
  tf=$(mktemp /tmp/manuals.XXXXXX); cf="${tf}.json"
  warn "проверка займёт одно устройство у этого пользователя — возьми тестового, потом удали в панели устройство manual-check"
  curl -s --max-time 20 -A 'Happ/3.7.0' -H 'x-hwid: manual-check' -H 'x-device-os: Linux' "$CK_SUB" -o "$tf" 2>/dev/null
  [ -s "$tf" ] || { ck_bad "подписка не скачалась: ${CK_SUB}"; rm -f "$tf"; return 0; }
  s="$(y_sub_parse "$tf" "${CDN_DOMAIN:-_}" "$sp" "$cf" "$([ "$CK_DEEP" = 1 ] && [ -z "$SOCKET" ] && echo "${PORT:-}")")"
  rm -f "$tf"
  v="$(y_js "$s" err)"; [ -n "$v" ] && { ck_bad "$v"; return 0; }
  sub "хост «$(y_js "$s" name)»: $(y_js "$s" addr):$(y_js "$s" port) · SNI $(y_js "$s" sni) · Host $(y_js "$s" host) · path $(y_js "$s" path)"
  sub "ALPN $(y_js "$s" alpn) · отпечаток $(y_js "$s" fp) · $(y_js "$s" mode), аплинк $(y_js "$s" method), отдача в $(y_js "$s" upl), extra $(y_js "$s" extra)"
  v="$(y_js "$s" host)"; [ -n "$v" ] && [ -n "$CDN_DOMAIN" ] && [ "$v" != "$CDN_DOMAIN" ] && { ck_bad "Host в хосте ${v} ≠ домену раздачи — Яндекс рвёт такие соединения, пинга не будет"; ck_fix "Hosts → хост → Host: пусто или ${CDN_DOMAIN}"; }
  [ "$(y_js "$s" port)" = 443 ] || { ck_bad "порт в хосте $(y_js "$s" port) — клиент ждёт эдж не там"; ck_fix "Hosts → Порт 443"; }
  [ "$(y_js "$s" fp)" = chrome ] && ck_warn "отпечаток chrome — поставь firefox или другой, разный на разных серверах"
  [ "$(y_js "$s" method)" = GET ] || { ck_bad "аплинк $(y_js "$s" method) у клиента: через Яндекс работает только GET"; ck_fix "uplinkHTTPMethod GET в extra инбаунда и в xHTTP extra хоста"; }
  y_sub_vs_live "$s"
  [ "$(y_js "$s" upl)" = header ] || { ck_bad "клиент шлёт отдачу в теле GET: Яндекс режет её (413) — пинг есть, трафика нет"; ck_fix "uplinkDataPlacement header и остальные поля — в extra инбаунда (bash ${CDN_SCRIPT} --inbound-json), клиентам обновить подписку"; }
  y_tunnel_try "$xb" "$cf" "$sp" "через CDN"
  [ -f "${cf}.direct" ] && y_tunnel_try "$xb" "${cf}.direct" "$((sp+1))" "инбаунд напрямую"
  rm -f "$cf" "${cf}.direct" /tmp/manual-xray-check
}

tun_precheck(){
  [ "$(tun_js "$1" method)" = GET ] || ck_bad "аплинк $(tun_js "$1" method) — через Яндекс работает только GET"
  [ "$(tun_js "$1" upl)" = header ] || ck_bad "отдача в теле запроса — Яндекс её режет (413): в extra нужен uplinkDataPlacement header"
  return 0
}
cdn_check_inputs(){
  ask_opt CDN_DOMAIN "домен раздачи CDN" v_domain; CDN_DOMAIN="$(norm_domain "$CDN_DOMAIN")"
  TUN_DOMAINS="$CDN_DOMAIN"; XPATH="${XPATH:-/}"
}
act_check(){
  ask DOMAIN "домен origin" "${DOMAIN:-}" v_domain; DOMAIN="$(norm_domain "$DOMAIN")"; state_domain_check
  ask_opt CDN_DOMAIN "домен раздачи CDN" v_domain; CDN_DOMAIN="$(norm_domain "$CDN_DOMAIN")"
  FRONT="${FRONT:-nginx}"; MASK="${MASK:-off}"; XPATH="${XPATH:-/}"; DEST_PORT="${DEST_PORT:-8443}"; NODE_PORT="${NODE_PORT:-2222}"
  ngx_defaults
  [ "${REMOTE:-0}" = 1 ] || need_dig >/dev/null 2>&1
  ck_reset
  local n=0
  [ "${REMOTE:-0}" = 1 ] || n=$((n+4))
  [ -n "$CDN_DOMAIN" ] && n=$((n+2))
  [ "$CK_EXT" = 1 ] && n=$((n+1)); [ "$CK_EDGE" = 1 ] && [ -n "$CDN_DOMAIN" ] && n=$((n+1))
  local tun=0; { [ -n "$CK_SUB" ] || { [ "${CK_TUNNEL:-1}" = 1 ] && [ "${REMOTE:-0}" != 1 ] && [ -n "$CDN_DOMAIN" ]; }; } && { tun=1; n=$((n+1)); }
  steps "$n"
  if [ "${REMOTE:-0}" != 1 ]; then
    step "Сервер: nginx, ядро, нода"; y_ck_server
    step "Origin изнутри и снаружи"; y_ck_origin
    step "Сертификат и DNS origin"; y_ck_origin_cert; y_ck_origin_dns
  fi
  if [ -n "$CDN_DOMAIN" ]; then
    step "DNS домена раздачи"; y_ck_cdn_dns
    step "Эдж: сертификат и путь до ядра"
    if [ "$Y_CDN_YC" = 1 ] || [ "${REMOTE:-0}" = 1 ]; then y_ck_edge_cert; y_ck_edge_chain
    else ck_warn "домен раздачи ещё не ведёт на Яндекс — эдж проверю, когда заработает CNAME"; fi
  else ck_warn "домен раздачи не задан — проверки эджа пропускаю"; ck_fix "bash ${CDN_SCRIPT} --check --cdn=cdn.example.ru"; fi
  [ "${REMOTE:-0}" = 1 ] || { step "Нагрузка и система"; y_ck_load; }
  [ "$CK_EXT" = 1 ] && { step "Виден ли origin из РФ"; y_ck_ext; }
  [ "$CK_EDGE" = 1 ] && [ -n "$CDN_DOMAIN" ] && { step "Какие эджи отвечают отсюда"; y_ck_edge_scan; }
  if [ "$tun" = 1 ]; then
    step "Трафик через CDN"
    if [ -n "$CK_SUB" ]; then y_ck_sub; else TUN_DOMAINS="$CDN_DOMAIN"; ck_tunnel; fi
  fi
  ck_summary
  if [ "$CK_BAD" = 0 ] && [ -z "$CK_SUB" ]; then
    sub "Сервер и Яндекс настроены. Если у пользователей не подключается — проверь хост в панели (адрес = домен раздачи, порт 443, Host пустой) и попроси их обновить подписку."
    sub "Проверить ровно как приложение: bash ${CDN_SCRIPT} --tunnel --sub='ссылка-подписки'"
  fi
  if [ "$CK_EXIT" = 1 ] && [ "$CK_BAD" -gt 0 ]; then manual_footer; exit 3; fi
  return 0
}

act_node(){
  NODE=1; Y_NODE_ACT=1; NODE_PORT="${NODE_PORT:-2222}"
  YES="$YES" y_live_pick >/dev/null 2>&1 || true
  [ -z "$PORT" ] && [ -z "$SOCKET" ] && PORT=4443
  XPATH="${XPATH:-/}"
  y_xray_version
  local ngx=0; [ -n "$DOMAIN" ] && has nginx && { ngx_defaults; [ -f "$NGX_FILE" ] && ngx=1; }
  steps $((1 + ngx)); step "Нода remnanode"
  txn_begin; MANUAL_ON_ROLLBACK=""
  node_stage
  txn_commit
  y_state_save
  [ "$ngx" = 1 ] && [ "$DRY" != 1 ] && { step "Проверяю origin"; ck_reset; y_origin_verdict after || true; }
  return 0
}

act_tune(){
  steps 3; txn_begin; MANUAL_ON_ROLLBACK=y_on_rollback
  step "Ядро"; do_tune
  step "nginx"; if has nginx; then ngx_tune; ngx_apply; y_logrotate; else info "nginx не стоит — пропускаю"; fi
  step "MTU"
  if [ "$MSS" = 1 ]; then pkgs "iptables" iptables || true; y_mss_on
  else local m; m="$(y_mtu)"; info "MTU $(y_iface) ${m:-?}$([ "${m:-1500}" -lt 1500 ] 2>/dev/null && echo ' — меньше 1500, добавь --mss-clamp')"; fi
  txn_commit
}

act_fixport(){
  ngx_defaults
  [ -f "$NGX_FILE" ] || die "нет конфига ${NGX_FILE}" "сначала установка: bash ${CDN_SCRIPT}"
  local up; up="$(y_ngx_up)"
  case "$up" in unix:*) die "nginx ходит в ядро через сокет ${up#unix:}" "порт тут ни при чём; сверь listen инбаунда";; esac
  NGX_UP="${up##*:}"
  YES=1 y_live_pick >/dev/null 2>&1 || true
  txn_begin; MANUAL_ON_ROLLBACK=ngx_on_rollback
  ngx_port_fix
  txn_commit
  [ "$NGX_UP" != "${up##*:}" ] && { PORT="$NGX_UP"; y_state_save; }
  return 0
}

act_renewfix(){
  ask DOMAIN "домен origin" "${DOMAIN:-}" v_domain; DOMAIN="$(norm_domain "$DOMAIN")"; state_domain_check
  [ -f "$(y_renew_conf "$DOMAIN")" ] || die "certbot не знает ${DOMAIN}" "сертификат выпускался не certbot (acme.sh?) — продление на нём"
  steps 2; txn_begin; MANUAL_ON_ROLLBACK=""
  step "Способ продления"
  case "$(y_renew_auth "$DOMAIN")" in
    webroot) ok "уже webroot" ;;
    *) y_renew_to_webroot "$DOMAIN" ;;
  esac
  y_renew_hook
  txn_commit
  step "Пробное продление"
  if run "certbot renew --dry-run для ${DOMAIN}" renew_dry "$DOMAIN"; then ok "продление проходит — через 60 дней сертификат обновится сам, nginx его перечитает"
  else le_explain "$LOG"; fi
}

act_uninstall(){
  if [ -n "$RESTORE_DIR" ]; then
    [ -f "$RESTORE_DIR/MANIFEST" ] || die "в ${RESTORE_DIR} нет копии установщика" "список копий: ls ${MANUAL_BK_ROOT}/${CDN_SLUG}"
    bk_restore "$RESTORE_DIR"; ngx_on_rollback; ok "вернул файлы из ${RESTORE_DIR}"; return 0
  fi
  local keep="" tune_keep="" f
  if [ -d /opt/remnanode ] && [ "$UNINSTALL_NODE" != 1 ]; then
    keep="$(mktemp -d /tmp/manualnode.XXXXXX)"; cp -a /opt/remnanode/. "$keep/" 2>/dev/null
  fi
  undo_all || { [ -n "$keep" ] && rm -rf "$keep"; return 0; }
  if [ -f "$SYSCTL_FILE" ] || yesno "вернуть и параметры ядра (тюнинг)? по умолчанию тюнинг останется" N; then :
  else tune_keep=1; fi
  systemctl stop manual-mss.service >/dev/null 2>&1 || true
  systemctl daemon-reload >/dev/null 2>&1 || true
  ngx_on_rollback
  local ngx_bad="" ct_was=""
  [ -s "$YC_CT_FILE" ] && ct_was=1
  [ -n "$ct_was" ] && y_ct_back
  if has nginx && [ -z "$ct_was" ] && ! ngx_test; then ngx_bad=1; fi
  if [ -n "$tune_keep" ]; then tune_write >/dev/null 2>&1 && ok "тюнинг ядра оставил: ${SYSCTL_FILE}"
  else sysctl --system >/dev/null 2>&1; sub "применённые параметры ядра вернутся после перезагрузки"; fi
  if [ "$UNINSTALL_NODE" = 1 ] && has docker && docker inspect remnanode >/dev/null 2>&1; then
    docker rm -f remnanode >>"$LOG" 2>&1 && ok "remnanode остановлен и удалён (--uninstall-node)"
  elif [ -n "$keep" ]; then
    mkdir -p /opt/remnanode
    for f in "$keep"/.env "$keep"/docker-compose.yml; do [ -e "$f" ] && [ ! -e "/opt/remnanode/$(basename "$f")" ] && cp -a "$f" /opt/remnanode/; done
    info "remnanode не трогаю — клиенты не отвалятся. Остановить её: --uninstall --uninstall-node"
  fi
  [ -n "$keep" ] && rm -rf "$keep"
  rm -f "$(state_file)" "$MANUAL_HOME/${CDN_SLUG}-profile.json" "$MANUAL_HOME/${CDN_SLUG}-params.txt"
  if [ -n "$ngx_bad" ]; then
    bad "файлы вернул, но nginx -t их не принимает — nginx остался на старом конфиге"
    printf '%s\n' "$NGX_ERR" | grep -E 'emerg|error' | head -4 | sed "s/^/      ${M}│${Z} /"
    sub "обычно это два default_server: сайт, добавленный после установки, и вернувшийся default"
    sub "поправь названный файл, затем: nginx -t && systemctl reload nginx"
    sub "копии, из которых вернул: ls ${MANUAL_BK_ROOT}/${CDN_SLUG}"
    die "откат не закончен — nginx -t не проходит" "исправь файл выше; повторять --uninstall не нужно"
  fi
  ok "откат сделан — сервер как до первого запуска установщика"
  sub "сертификаты в /etc/letsencrypt оставил: у Let's Encrypt лимит на повторный выпуск"
}

manual_main "$@"
