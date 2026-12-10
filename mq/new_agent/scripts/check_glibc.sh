#!/usr/bin/env bash
# check_glibc.sh — agent-linux 바이너리 CentOS 6 호환 게이트 (REDESIGN_PLAN_v2 §6.3, §4.5)
#
# 사용법:
#   scripts/check_glibc.sh <binary>
#   scripts/check_glibc.sh --self-test      버전 비교 로직 단위 확인
#
# 게이트:
#   FAIL  요구 GLIBC_x.y 심볼 버전의 최댓값 > MAX_GLIBC (숫자 비교: 2.9 < 2.12)
#   FAIL  동적 의존(NEEDED, ldd)에 libcurl / libssl / libcrypto / librdkafka  (정적 링크 전제)
#   WARN  GLIBCXX_ / CXXABI_ 버전 의존                                     (-static-libstdc++ 전제)
#
# 종료 코드: 0 통과(경고 포함 가능), 1 게이트 실패, 2 사용법/도구/입력 오류
#
# 도구: readelf(--version-info, -d, --dyn-syms) 우선, 없으면 objdump(-p, -T). 둘 다 없으면 오류.
#       ldd 가 있으면 전이 의존 확인에 추가로 사용한다(실패해도 게이트 판단에는 영향 없음).

set -uo pipefail
export LC_ALL=C

# ============================================================================
MAX_GLIBC="2.12"                                          # CentOS 6 glibc
FORBIDDEN_DYN_LIB_RE='^lib(curl|ssl|crypto|rdkafka)([^a-z]|$)'  # 동적 링크 금지 라이브러리
# ============================================================================

usage() { sed -n '3,6p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
die()   { echo "check_glibc: 오류: $*" >&2; exit 2; }
words() { printf '%s\n' "$1" | sed '/^$/d' | paste -sd' ' -; }   # 줄 목록 → 한 줄

# ver_gt A B : 점으로 구분된 숫자 버전 A > B 이면 0 반환
ver_gt() {
  local -a a b
  IFS=. read -r -a a <<< "$1"
  IFS=. read -r -a b <<< "$2"
  local i n=$(( ${#a[@]} > ${#b[@]} ? ${#a[@]} : ${#b[@]} ))
  for (( i = 0; i < n; i++ )); do
    local x=$((10#${a[i]:-0})) y=$((10#${b[i]:-0}))
    (( x > y )) && return 0
    (( x < y )) && return 1
  done
  return 1
}

self_test() {
  local fails=0 a op b
  while read -r a op b; do
    local got
    if ver_gt "$a" "$b"; then got=">"; else got="<="; fi
    if [ "$got" = "$op" ]; then
      printf 'ok    %-8s %-2s %s\n' "$a" "$op" "$b"
    else
      printf 'FAIL  %-8s expected %-2s %s, got %s\n' "$a" "$op" "$b" "$got"; fails=$((fails + 1))
    fi
  done <<'EOF'
2.9 <= 2.12
2.12 <= 2.12
2.13 > 2.12
2.2.5 <= 2.12
2.3.4 <= 2.12
2.11.1 <= 2.12
2.12.1 > 2.12
2.34 > 2.12
3.0 > 2.12
2.10 > 2.9
2.08 <= 2.12
1.99 <= 2.12
EOF
  echo "self-test: 실패 $fails 건"
  [ "$fails" -eq 0 ]
}

[ $# -eq 1 ] || usage
case "$1" in
  --self-test) self_test; exit $? ;;
  -h|--help)   usage ;;
esac

BIN=$1
[ -f "$BIN" ] || die "파일이 없습니다: $BIN"
[ -r "$BIN" ] || die "읽을 수 없습니다: $BIN"
magic=$(head -c 4 -- "$BIN" | od -An -c | tr -d ' ')
[ "$magic" = '177ELF' ] || die "ELF 바이너리가 아닙니다: $BIN"

# ---- 도구 선택 및 원시 정보 수집 ------------------------------------------------
if command -v readelf >/dev/null 2>&1; then
  TOOL=readelf
  verneed=$(readelf --version-info -W -- "$BIN") || die "readelf --version-info 실패"
  # 'Version needs' 절의 Name 만 (Version definitions 는 제외)
  req_versions=$(printf '%s\n' "$verneed" \
    | awk '/^Version needs section/{f=1;next} /^Version (definition|symbols) section/{f=0} f' \
    | sed -n 's/.*Name: \([^ ]*\).*/\1/p')
  needed=$(readelf -d -W -- "$BIN" | sed -n 's/.*(NEEDED).*\[\(.*\)\].*/\1/p') || die "readelf -d 실패"
  # 심볼@버전 (정의되지 않은 참조만)
  dynsyms=$(readelf --dyn-syms -W -- "$BIN" \
    | awk '$7 == "UND" && $8 ~ /@/ { s=$8; sub(/ \([0-9]+\)$/, "", s); print s }')
elif command -v objdump >/dev/null 2>&1; then
  TOOL=objdump
  priv=$(objdump -p -- "$BIN") || die "objdump -p 실패"
  req_versions=$(printf '%s\n' "$priv" \
    | awk '/^Version References:/{f=1;next} /^[^ ]/{f=0} f && NF==4 {print $4}')
  needed=$(printf '%s\n' "$priv" | awk '$1 == "NEEDED" {print $2}')
  dynsyms=$(objdump -T -- "$BIN" 2>/dev/null \
    | awk '/\*UND\*/ { for (i=1;i<=NF;i++) if ($i ~ /^\(.*\)$/) { v=$i; gsub(/[()]/,"",v); print $NF "@" v } }')
else
  die "readelf 또는 objdump 가 필요합니다 (binutils 설치)"
fi

# ---- 1) GLIBC 최대 요구 버전 -----------------------------------------------------
glibc_list=$(printf '%s\n' "$req_versions" | grep -E '^GLIBC_[0-9]+(\.[0-9]+)+$' | sed 's/^GLIBC_//' \
  | sort -u -t. -k1,1n -k2,2n -k3,3n)
max_glibc=""
for v in $glibc_list; do
  if [ -z "$max_glibc" ] || ver_gt "$v" "$max_glibc"; then max_glibc=$v; fi
done

violations=()
warnings=()

over_versions=()
for v in $glibc_list; do
  ver_gt "$v" "$MAX_GLIBC" && over_versions+=("GLIBC_$v")
done
if [ ${#over_versions[@]} -gt 0 ]; then
  violations+=("GLIBC 요구 버전 > $MAX_GLIBC: ${over_versions[*]}")
fi

# ---- 2) 금지된 동적 라이브러리 --------------------------------------------------
bad_needed=$(printf '%s\n' "$needed" | grep -E "$FORBIDDEN_DYN_LIB_RE" || true)
if [ -n "$bad_needed" ]; then
  violations+=("동적 의존(NEEDED)에 금지 라이브러리: $(words "$bad_needed")")
fi

ldd_note="미사용"
if command -v ldd >/dev/null 2>&1 && [ -n "$needed" ]; then
  if ldd_out=$(ldd -- "$BIN" 2>&1); then
    ldd_note="확인함"
    bad_ldd=$(printf '%s\n' "$ldd_out" | awk '{print $1}' | sed 's#.*/##' \
      | grep -E "$FORBIDDEN_DYN_LIB_RE" | sort -u || true)
    # NEEDED 에서 이미 잡힌 것 외의 전이 의존만 추가 보고
    extra=$(comm -13 <(printf '%s\n' "$bad_needed" | sort -u) <(printf '%s\n' "$bad_ldd") | sed '/^$/d')
    [ -n "$extra" ] && violations+=("전이 동적 의존(ldd)에 금지 라이브러리: $(words "$extra")")
  else
    ldd_note="실행 실패(무시): $(printf '%s' "$ldd_out" | head -n1)"
  fi
fi

# ---- 3) libstdc++ 동적 의존 경고 -----------------------------------------------
cxx_list=$(printf '%s\n' "$req_versions" | grep -E '^(GLIBCXX|CXXABI)_' | sort -u || true)
if [ -n "$cxx_list" ]; then
  warnings+=("libstdc++ 버전 의존 존재(-static-libstdc++ 전제 위반 가능): $(words "$cxx_list")")
fi

# ---- 요약 출력 -----------------------------------------------------------------
echo "== check_glibc: $BIN"
echo "도구              : $TOOL"
echo "허용 최대 GLIBC   : $MAX_GLIBC"
if [ -n "$max_glibc" ]; then
  echo "요구 최대 GLIBC   : $max_glibc"
else
  echo "요구 최대 GLIBC   : (GLIBC 버전 참조 없음 — 정적 바이너리이거나 glibc 미사용)"
fi
echo "요구 GLIBC 목록   : $(words "${glibc_list:-없음}")"
echo "NEEDED            : $(words "${needed:-없음}")"
echo "ldd               : $ldd_note"

if [ ${#over_versions[@]} -gt 0 ] && [ -n "$dynsyms" ]; then
  echo "허용 초과 심볼:"
  for v in "${over_versions[@]}"; do
    printf '%s\n' "$dynsyms" | awk -v v="@$v" 'substr($0, length($0) - length(v) + 1) == v' | sort -u | sed 's/^/  /'
  done
fi

for w in "${warnings[@]+"${warnings[@]}"}"; do echo "경고: $w"; done
for x in "${violations[@]+"${violations[@]}"}"; do echo "위반: $x"; done

if [ ${#violations[@]} -gt 0 ]; then
  echo "결과: FAIL (위반 ${#violations[@]}건)"
  exit 1
fi
echo "결과: PASS${warnings[0]+ (경고 ${#warnings[@]}건)}"
exit 0
