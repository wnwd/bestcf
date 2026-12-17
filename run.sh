#!/usr/bin/env bash
# bestcf — run XIU2 CloudflareSpeedTest, distribute the best IPs across
# per-domain records (each in its own zone), grouped + sticky:
#   * targets.conf lists records as: <fqdn> <zone name> <group>
#   * records in one group always share a single IP
#   * a group keeps its current IP while it stays in the qualified pool
#     (and is not already held by another group); only a group whose IP
#     dropped out or collided gets the best free pool IP
#   * if the qualified pool runs dry, nobody's records are touched
#
# Required env: CF_API_TOKEN. See .env.example / README.md for the rest.
set -u

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
API_BASE="${API_BASE:-https://api.cloudflare.com/client/v4}"
CFST_BIN="${CFST_BIN:-${SCRIPT_DIR}/cfst}"
RESULT_CSV="${RESULT_CSV:-/tmp/bestcf-result.csv}"

CF_API_TOKEN="${CF_API_TOKEN:-}"
TARGETS_FILE="${TARGETS_FILE:-/app/targets.conf}"
CF_TTL="${CF_TTL:-120}"
CF_PROXIED="${CF_PROXIED:-false}"          # records must stay grey-cloud
RUN_INTERVAL="${RUN_INTERVAL:-3600}"       # seconds; 0 = one-shot
CFST_ARGS="${CFST_ARGS:--dn 10}"           # need a deep enough pool to share out
MAX_LATENCY_MS="${MAX_LATENCY_MS:-300}"    # hard cap for a qualified IP
LATENCY_FACTOR="${LATENCY_FACTOR:-2}"      # ...and at most this x the best latency
MIN_SPEED_MBS="${MIN_SPEED_MBS:-0}"        # min download speed (MB/s); >0 required unless -dd
CURL_CONNECT_TIMEOUT="${CURL_CONNECT_TIMEOUT:-10}"
CURL_MAX_TIME="${CURL_MAX_TIME:-30}"

STOP_REQUESTED=0
CHILD_PID=""

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die() { log "ERROR: $*"; exit 1; }

on_signal() {
  STOP_REQUESTED=1
  if [ -n "${CHILD_PID:-}" ]; then
    kill "$CHILD_PID" 2>/dev/null || true
  fi
}
trap on_signal TERM INT

is_uint() { printf '%s' "$1" | grep -Eq '^[0-9]+$'; }
is_unumber() { printf '%s' "$1" | grep -Eq '^[0-9]+([.][0-9]+)?$'; }
is_positive_number() {
  is_unumber "$1" && awk -v v="$1" 'BEGIN { exit !((v + 0) > 0) }'
}
is_valid_host() { printf '%s' "$1" | grep -Eq '^[A-Za-z0-9._-]+$'; }

API_BODY=""
api() { # method path [json-data] -> sets API_BODY, returns 0 iff HTTP 2xx & .success == true
  local method="$1" path="$2" data="${3:-}"
  local raw http_code body err_msg
  local -a curl_cmd=(
    curl -sS -K -
    --connect-timeout "$CURL_CONNECT_TIMEOUT"
    --max-time "$CURL_MAX_TIME"
    -X "$method"
    -H 'Content-Type: application/json'
    -w $'\n%{http_code}'
  )
  if [ -n "$data" ]; then
    curl_cmd+=(--data "$data")
  fi
  curl_cmd+=("${API_BASE}${path}")

  API_BODY=""
  if ! raw="$(printf 'header = "Authorization: Bearer %s"\n' "$CF_API_TOKEN" | "${curl_cmd[@]}")"; then
    log "ERROR: API request failed (${method} ${path})"
    return 1
  fi
  http_code="${raw##*$'\n'}"
  body="${raw%$'\n'*}"
  if [ "$http_code" = "$raw" ]; then
    log "ERROR: malformed HTTP response (${method} ${path})"
    return 1
  fi
  if ! is_uint "$http_code" || [ "$http_code" -lt 200 ] || [ "$http_code" -ge 300 ]; then
    err_msg="$(printf '%s' "$body" | jq -r '(.errors // []) | map("\(.code // "?"): \(.message // "unknown")") | join("; ")' 2>/dev/null || true)"
    log "ERROR: API HTTP ${http_code} (${method} ${path})${err_msg:+: ${err_msg}}"
    return 1
  fi
  if ! printf '%s' "$body" | jq -e '.success == true' >/dev/null 2>&1; then
    err_msg="$(printf '%s' "$body" | jq -r '(.errors // []) | map("\(.code // "?"): \(.message // "unknown")") | join("; ")' 2>/dev/null || true)"
    log "ERROR: API returned non-success JSON (${method} ${path})${err_msg:+: ${err_msg}}"
    return 1
  fi
  API_BODY="$body"
  return 0
}

declare -A ZONE_IDS=()
ZID=""
zone_id() { # zone name -> sets ZID (cached). No stdout: callers must not use
            # $(...) here, a subshell would throw the cache away.
  local name="$1"
  ZID=""
  if [ -z "${ZONE_IDS[$name]:-}" ]; then
    local id
    api GET "/zones?name=${name}" || { log "ERROR: zone lookup failed: ${name}"; return 1; }
    id="$(printf '%s' "$API_BODY" | jq -r '.result[0].id // empty')"
    if [ -z "$id" ]; then
      log "ERROR: zone not found (or token cannot see it): ${name}"
      return 1
    fi
    ZONE_IDS[$name]="$id"
    log "zone ${name} -> ${id}"
  fi
  ZID="${ZONE_IDS[$name]}"
  return 0
}

# ---- targets -------------------------------------------------------------
REC_NAME=(); REC_ZONE=(); REC_GROUP=(); T_GROUPS=()
load_targets() {
  [ -f "$TARGETS_FILE" ] || die "targets file not found: ${TARGETS_FILE} — mount your real targets.conf (see targets.conf.example); it is not baked into the image"
  REC_NAME=(); REC_ZONE=(); REC_GROUP=(); T_GROUPS=()
  local -A seen_rec=() seen_grp=()
  local line name zone group extra
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    line="${line%%#*}"
    name=""; zone=""; group=""; extra=""
    read -r name zone group extra <<< "$line"
    [ -z "$name" ] && continue
    [ -n "$zone" ] && [ -n "$group" ] && [ -z "$extra" ] \
      || die "bad targets line: ${line}"
    is_valid_host "$name" || die "invalid record name in targets: ${name}"
    is_valid_host "$zone" || die "invalid zone name in targets: ${zone}"
    [ -z "${seen_rec[$name]:-}" ] || die "duplicate record in targets: ${name}"
    seen_rec[$name]=1
    REC_NAME+=("$name"); REC_ZONE+=("$zone"); REC_GROUP+=("$group")
    if [ -z "${seen_grp[$group]:-}" ]; then
      seen_grp[$group]=1
      T_GROUPS+=("$group")
    fi
  done < "$TARGETS_FILE"
  [ "${#REC_NAME[@]}" -gt 0 ] || die "no targets in ${TARGETS_FILE}"
}

# ---- Cloudflare record read/write ---------------------------------------
CUR_ID=""; CUR_IP=""; CUR_TTL=""; CUR_PROXIED=""
record_current() { # zone-id fqdn -> sets CUR_ID / CUR_IP / CUR_TTL / CUR_PROXIED
  local zid="$1" name="$2" count
  CUR_ID=""; CUR_IP=""; CUR_TTL=""; CUR_PROXIED=""
  api GET "/zones/${zid}/dns_records?type=A&name=${name}" || return 1
  count="$(printf '%s' "$API_BODY" | jq -r '.result | length')" || return 1
  if [ "$count" -gt 1 ]; then
    log "WARN: ${name} has ${count} A records; only managing the first record"
  fi
  if [ "$count" -gt 0 ]; then
    CUR_ID="$(printf '%s' "$API_BODY" | jq -r '.result[0].id // empty')" || return 1
    CUR_IP="$(printf '%s' "$API_BODY" | jq -r '.result[0].content // empty')" || return 1
    CUR_TTL="$(printf '%s' "$API_BODY" | jq -r '.result[0].ttl // empty')" || return 1
    CUR_PROXIED="$(printf '%s' "$API_BODY" | jq -r 'if .result[0].proxied == true then "true" elif .result[0].proxied == false then "false" else "" end')" || return 1
  fi
  return 0
}

sync_record() { # zone-id fqdn ip current-id current-ip current-ttl current-proxied
  local zid="$1" name="$2" ip="$3" rid="$4" cur_ip="$5" cur_ttl="$6" cur_proxied="$7" payload
  payload="$(jq -cn --arg name "$name" --arg content "$ip" \
    --argjson ttl "$CF_TTL" --argjson proxied "$CF_PROXIED" \
    '{type:"A", name:$name, content:$content, ttl:$ttl, proxied:$proxied}')"
  if [ -z "$rid" ]; then
    api POST "/zones/${zid}/dns_records" "$payload" \
      || { log "ERROR: create failed for ${name}"; return 1; }
    log "created  ${name} -> ${ip}"
  elif [ "$cur_ip" = "$ip" ] && [ "$cur_ttl" = "$CF_TTL" ] && [ "$cur_proxied" = "$CF_PROXIED" ]; then
    log "unchanged ${name} = ${ip}"
  else
    api PUT "/zones/${zid}/dns_records/${rid}" "$payload" \
      || { log "ERROR: update failed for ${name}"; return 1; }
    if [ "$cur_ip" = "$ip" ]; then
      log "updated  ${name}: ${ip} (ttl ${cur_ttl}->${CF_TTL}, proxied ${cur_proxied}->${CF_PROXIED})"
    else
      log "updated  ${name}: ${cur_ip} -> ${ip}"
    fi
  fi
  return 0
}

# ---- qualification pool ---------------------------------------------------
parse_cfst_args() { # populates CFST_ARGS_ARR and REQUIRE_SPEED without globbing
  CFST_ARGS_ARR=()
  REQUIRE_SPEED=1
  local a
  set -f
  read -ra CFST_ARGS_ARR <<< "$CFST_ARGS"
  set +f
  for a in "${CFST_ARGS_ARR[@]:-}"; do
    if [ "$a" = "-dd" ]; then
      REQUIRE_SPEED=0
      break
    fi
  done
}

qualified_pool() { # RESULT_CSV -> one qualified IPv4 per line, best first
  local require_speed="${1:-1}"
  [ -s "$RESULT_CSV" ] || return 0
  awk -F',' \
    -v maxms="$MAX_LATENCY_MS" \
    -v factor="$LATENCY_FACTOR" \
    -v minspeed="$MIN_SPEED_MBS" \
    -v reqspeed="$require_speed" '
    BEGIN {
      maxms += 0; factor += 0; minspeed += 0; reqspeed += 0
      has_min = 0
    }
    NR > 1 {
      gsub(/\r/, "", $0)
      ip_v = $1
      if (ip_v !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) next
      loss_v = $4 + 0
      lat_v  = $5 + 0
      spd_v  = $6 + 0
      if (loss_v != 0 || lat_v <= 0) next
      if (reqspeed && spd_v <= 0) next
      if (spd_v < minspeed) next
      n++
      ip[n] = ip_v
      lat[n] = lat_v
      if (!has_min || lat_v < min) { min = lat_v; has_min = 1 }
    }
    END {
      if (!has_min) exit
      cap = min * factor
      if (cap > maxms) cap = maxms
      for (i = 1; i <= n; i++) {
        if (lat[i] <= cap) print ip[i]
      }
    }' "$RESULT_CSV" 2>/dev/null
}

in_list() { local needle="$1"; shift; local x; for x in "$@"; do [ "$x" = "$needle" ] && return 0; done; return 1; }

run_once() {
  local -a CFST_ARGS_ARR=()
  local REQUIRE_SPEED=1
  parse_cfst_args

  rm -f "$RESULT_CSV"
  log "running: cfst ${CFST_ARGS}"
  "$CFST_BIN" ${CFST_ARGS_ARR[@]:+"${CFST_ARGS_ARR[@]}"} -o "$RESULT_CSV" </dev/null &
  CHILD_PID=$!
  local cfst_rc=0
  wait "$CHILD_PID" || cfst_rc=$?
  CHILD_PID=""
  if [ "$STOP_REQUESTED" = "1" ]; then
    return 0
  fi
  if [ "$cfst_rc" -ne 0 ]; then
    log "ERROR: cfst exited non-zero (${cfst_rc})"
    return 1
  fi

  local -a POOL=()
  mapfile -t POOL < <(qualified_pool "$REQUIRE_SPEED")
  if [ "${#POOL[@]}" -eq 0 ]; then
    log "ERROR: no qualified IPs this round; all records left untouched"
    return 1
  fi
  log "qualified pool (${#POOL[@]}): ${POOL[*]}"

  # read current state
  local -a CURID=() CURIP=() CURTTL=() CURPROXIED=()
  local i zid
  for i in "${!REC_NAME[@]}"; do
    zone_id "${REC_ZONE[i]}" || return 1
    zid="$ZID"
    record_current "$zid" "${REC_NAME[i]}" \
      || { log "ERROR: query failed for ${REC_NAME[i]}"; return 1; }
    CURID[i]="$CUR_ID"
    CURIP[i]="$CUR_IP"
    CURTTL[i]="$CUR_TTL"
    CURPROXIED[i]="$CUR_PROXIED"
  done

  # sticky assignment per group (deduplicated across groups)
  local -A GROUP_IP=() GROUP_CUR=() USED=()
  local g ip pick fallback_idx=0
  for g in "${T_GROUPS[@]}"; do
    GROUP_CUR[$g]=""
    for i in "${!REC_NAME[@]}"; do
      if [ "${REC_GROUP[i]}" = "$g" ] && [ -n "${CURIP[i]}" ]; then
        GROUP_CUR[$g]="${CURIP[i]}"
        break
      fi
    done
  done
  for g in "${T_GROUPS[@]}"; do
    if [ -n "${GROUP_CUR[$g]}" ] \
      && [ -z "${USED[${GROUP_CUR[$g]}]:-}" ] \
      && in_list "${GROUP_CUR[$g]}" "${POOL[@]}"; then
      GROUP_IP[$g]="${GROUP_CUR[$g]}"
      USED["${GROUP_CUR[$g]}"]=1
      log "group ${g}: sticky keep ${GROUP_CUR[$g]}"
    fi
  done
  for g in "${T_GROUPS[@]}"; do
    [ -n "${GROUP_IP[$g]:-}" ] && continue
    pick=""
    for ip in "${POOL[@]}"; do
      if [ -z "${USED[$ip]:-}" ]; then pick="$ip"; break; fi
    done
    if [ -z "$pick" ]; then
      pick="${POOL[$((fallback_idx % ${#POOL[@]}))]}"
      fallback_idx=$((fallback_idx + 1))
      log "group ${g}: pool exhausted, sharing pool IP ${pick}"
    else
      log "group ${g}: reassign ${GROUP_CUR[$g]:-none} -> ${pick}"
    fi
    GROUP_IP[$g]="$pick"
    USED["$pick"]=1
  done

  # write out
  local rc=0
  for i in "${!REC_NAME[@]}"; do
    zone_id "${REC_ZONE[i]}" || { rc=1; continue; }
    zid="$ZID"
    sync_record "$zid" "${REC_NAME[i]}" "${GROUP_IP[${REC_GROUP[i]}]}" \
      "${CURID[i]}" "${CURIP[i]}" "${CURTTL[i]}" "${CURPROXIED[i]}" || rc=1
  done
  return $rc
}

validate_config() {
  [ -n "$CF_API_TOKEN" ] || die "CF_API_TOKEN is required"
  case "$CF_API_TOKEN" in
    *[[:space:]]*|*\"*|*\\*) die "CF_API_TOKEN contains invalid whitespace or quote characters" ;;
  esac
  case "$CF_PROXIED" in true|false) ;; *) die "CF_PROXIED must be true or false" ;; esac
  is_uint "$CF_TTL" || die "CF_TTL must be an integer"
  if [ "$CF_TTL" -ne 1 ] && { [ "$CF_TTL" -lt 60 ] || [ "$CF_TTL" -gt 86400 ]; }; then
    die "CF_TTL must be 1 (auto) or between 60 and 86400"
  fi
  is_uint "$RUN_INTERVAL" || die "RUN_INTERVAL must be a non-negative integer"
  is_positive_number "$MAX_LATENCY_MS" || die "MAX_LATENCY_MS must be a positive number"
  is_positive_number "$LATENCY_FACTOR" || die "LATENCY_FACTOR must be a positive number"
  is_unumber "$MIN_SPEED_MBS" || die "MIN_SPEED_MBS must be a non-negative number"
  is_uint "$CURL_CONNECT_TIMEOUT" && [ "$CURL_CONNECT_TIMEOUT" -gt 0 ] || die "CURL_CONNECT_TIMEOUT must be a positive integer"
  is_uint "$CURL_MAX_TIME" && [ "$CURL_MAX_TIME" -gt 0 ] || die "CURL_MAX_TIME must be a positive integer"
}

main() {
  cd "$SCRIPT_DIR" || die "failed to enter ${SCRIPT_DIR}"
  validate_config
  load_targets
  log "targets: ${#REC_NAME[@]} records in ${#T_GROUPS[@]} groups"
  while true; do
    run_once
    local rc=$?
    if [ "$STOP_REQUESTED" = "1" ]; then
      log "received stop signal, exiting"
      exit 0
    fi
    if [ "$RUN_INTERVAL" = "0" ]; then
      log "one-shot mode, exit ${rc}"
      exit "$rc"
    fi
    [ "$rc" = "0" ] || log "cycle failed; will retry next round"
    log "sleeping ${RUN_INTERVAL}s"
    sleep "$RUN_INTERVAL" &
    CHILD_PID=$!
    wait "$CHILD_PID" 2>/dev/null || true
    CHILD_PID=""
    if [ "$STOP_REQUESTED" = "1" ]; then
      log "received stop signal, exiting"
      exit 0
    fi
  done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
