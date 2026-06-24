#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ -f "${REPO_DIR}/.env.local" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "${REPO_DIR}/.env.local"
  set +a
elif [[ -f "${REPO_DIR}/.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "${REPO_DIR}/.env"
  set +a
fi

F2B_CONTAINER="${DISCORD_NOTIFY_CONTAINER:-${F2B_CONTAINER:-}}"
STATE_DIR="${DISCORD_NOTIFY_STATE_DIR:-${REPO_DIR}/runtime/discord-notify}"
LOG_FILE="${DISCORD_NOTIFY_LOG_FILE:-${REPO_DIR}/runtime/docker-fail2ban-discord.log}"
BAN_DETAIL_FILE="${BAN_DETAIL_FILE:-${STATE_DIR}/ban-details.json}"
LOCK_FILE="${DISCORD_NOTIFY_LOCK_FILE:-${STATE_DIR}/notify.lock}"
WEBHOOK_URL="${DISCORD_WEBHOOK_URL:-${WEBHOOK_URL:-}}"
DRY_RUN="${DISCORD_NOTIFY_DRY_RUN:-false}"

resolve_repo_path() {
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *) printf '%s/%s\n' "${REPO_DIR}" "$1" ;;
  esac
}

STATE_DIR="$(resolve_repo_path "${STATE_DIR}")"
LOG_FILE="$(resolve_repo_path "${LOG_FILE}")"
BAN_DETAIL_FILE="$(resolve_repo_path "${BAN_DETAIL_FILE}")"
LOCK_FILE="$(resolve_repo_path "${LOCK_FILE}")"

log() {
  mkdir -p "$(dirname "${LOG_FILE}")"
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "${LOG_FILE}"
}

require_command() {
  if ! command -v "$1" >/dev/null 2>&1; then
    log "ERROR: 必要なコマンドが見つかりません: $1"
    exit 1
  fi
}

current_timestamp() {
  date '+%Y-%m-%d %H:%M:%S'
}

timestamp_to_epoch() {
  date -d "$1" '+%s' 2>/dev/null || true
}

duration_seconds_between() {
  local started_at="$1"
  local ended_at="$2"
  local started_epoch ended_epoch

  started_epoch="$(timestamp_to_epoch "${started_at}")"
  ended_epoch="$(timestamp_to_epoch "${ended_at}")"
  if [[ -z "${started_epoch}" || -z "${ended_epoch}" || "${ended_epoch}" -lt "${started_epoch}" ]]; then
    return
  fi

  printf '%s\n' "$((ended_epoch - started_epoch))"
}

format_duration() {
  local total_seconds="$1"
  total_seconds="${total_seconds%.*}"
  if [[ ! "${total_seconds}" =~ ^[0-9]+$ ]]; then
    return
  fi

  local days hours minutes parts
  days=$((total_seconds / 86400))
  hours=$(((total_seconds % 86400) / 3600))
  minutes=$(((total_seconds % 3600) / 60))
  parts=()

  if [[ "${days}" -gt 0 ]]; then
    parts+=("${days}日")
  fi
  if [[ "${hours}" -gt 0 ]]; then
    parts+=("${hours}時間")
  fi
  if [[ "${minutes}" -gt 0 ]]; then
    parts+=("${minutes}分")
  fi
  if [[ "${#parts[@]}" -eq 0 ]]; then
    parts=("1分未満")
  fi

  printf '%s\n' "${parts[*]}"
}

format_bantime() {
  local total_seconds="$1"
  total_seconds="${total_seconds%.*}"
  if [[ ! "${total_seconds}" =~ ^[0-9]+$ ]]; then
    printf '不明\n'
    return
  fi

  if [[ "${total_seconds}" -ge 31536000 ]]; then
    printf '1年\n'
    return
  fi

  format_duration "${total_seconds}"
}

detect_fail2ban_container() {
  if [[ -n "${F2B_CONTAINER}" ]]; then
    return
  fi

  F2B_CONTAINER="$(
    docker ps \
      --filter label=com.docker.compose.service=fail2ban \
      --format '{{.Names}}' |
      head -1
  )"
  if [[ -z "${F2B_CONTAINER}" ]]; then
    F2B_CONTAINER="$(docker ps --format '{{.Names}}' | grep -i fail2ban | head -1 || true)"
  fi
  if [[ -z "${F2B_CONTAINER}" ]]; then
    log "ERROR: fail2ban コンテナが見つかりません"
    exit 1
  fi
}

get_current_bans() {
  docker exec "${F2B_CONTAINER}" sh -lc '
    jails=$(fail2ban-client status | sed -n "s/.*Jail list:[[:space:]]*//p" | tr "," " ")
    for jail in $jails; do
      jail=$(echo "$jail" | xargs)
      [ -n "$jail" ] || continue
      fail2ban-client status "$jail" | sed -n "s/^.*Banned IP list:[[:space:]]*//p" | tr " " "\n" |
        awk -v jail="$jail" "NF { print \$1 \"|\" jail }"
    done
  ' 2>/dev/null | sort -u
}

bans_to_json() {
  jq -Rn '
    [inputs | select(length > 0) | split("|") | {ip: .[0], jail: .[1]}]
  ' <<< "$1"
}

get_jail_bantimes() {
  local raw jail seconds human
  raw="$(
    docker exec "${F2B_CONTAINER}" sh -lc '
      jails=$(fail2ban-client status | sed -n "s/.*Jail list:[[:space:]]*//p" | tr "," " ")
      for jail in $jails; do
        jail=$(echo "$jail" | xargs)
        [ -n "$jail" ] || continue
        printf "%s|%s\n" "$jail" "$(fail2ban-client get "$jail" bantime)"
      done
    ' 2>/dev/null || true
  )"

  local json="{}"
  while IFS='|' read -r jail seconds; do
    [[ -n "${jail:-}" && -n "${seconds:-}" ]] || continue
    human="$(format_bantime "${seconds}")"
    json="$(
      jq --arg jail "${jail}" --arg seconds "${seconds}" --arg human "${human}" \
        '. + {($jail): {seconds: $seconds, human: $human}}' <<< "${json}"
    )"
  done <<< "${raw}"

  jq -c . <<< "${json}"
}

count_ip_bans() {
  local ip="$1"
  docker exec "${F2B_CONTAINER}" awk -v ip="${ip}" '
    index($0, "NOTICE") && index($0, "] Ban ") && $NF == ip { n++ }
    END { print n + 0 }
  ' /var/log/fail2ban.log 2>/dev/null || printf '0\n'
}

annotate_ban_counts() {
  local events_json="$1"
  local row index ip count

  while IFS=$'\t' read -r index ip; do
    [[ -n "${index:-}" && -n "${ip:-}" ]] || continue
    count="$(count_ip_bans "${ip}")"
    events_json="$(
      jq --argjson index "${index}" --argjson count "${count:-0}" \
        '.[$index].ban_count = $count' <<< "${events_json}"
    )"
  done <<< "$(jq -r 'to_entries[] | select(.value.type == "ban") | [.key, .value.ip] | @tsv' <<< "${events_json}")"

  printf '%s\n' "${events_json}"
}

build_embed_payload() {
  local events_json="$1"
  local current_bans_json="${2:-[]}"
  local jail_bantimes_json="${3:-}"
  local timestamp footer report_label payload
  local new_bans_count unbans_count current_count recidive_count death_count
  local current_breakdown overview description lines jails jail duration

  timestamp="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  footer="Fail2ban Discord Bot (09:00 / 21:00 Report)"
  if [[ -z "${jail_bantimes_json}" ]]; then
    jail_bantimes_json="{}"
  fi
  if [[ "$(date '+%H')" -lt 12 ]]; then
    report_label="朝"
  else
    report_label="夜"
  fi
  payload='{"embeds":[]}'

  append_embed() {
    local title="$1"
    local color="$2"
    local embed_description="$3"
    payload="$(
      jq \
        --arg title "${title}" \
        --argjson color "${color}" \
        --arg description "${embed_description}" \
        --arg timestamp "${timestamp}" \
        --arg footer "${footer}" \
        '.embeds += [{title: $title, description: $description, color: $color, timestamp: $timestamp, footer: {text: $footer}}]' \
        <<< "${payload}"
    )"
  }

  append_text_embeds() {
    local title="$1"
    local color="$2"
    local text="$3"
    local max_description_length=3500
    local chunk="" line candidate part=1

    while IFS= read -r line; do
      candidate="${chunk}${chunk:+$'\n'}${line}"
      if [[ "${#candidate}" -gt "${max_description_length}" && -n "${chunk}" ]]; then
        append_embed "${title} (${part})" "${color}" "${chunk}"
        part=$((part + 1))
        chunk="${line}"
      else
        chunk="${candidate}"
      fi
    done <<< "${text}"

    if [[ -n "${chunk}" ]]; then
      if [[ "${part}" -gt 1 ]]; then
        append_embed "${title} (${part})" "${color}" "${chunk}"
      else
        append_embed "${title}" "${color}" "${chunk}"
      fi
    fi
  }

  jail_duration() {
    jq -r --arg jail "$1" '.[$jail].human // "不明"' <<< "${jail_bantimes_json}"
  }

  new_bans_count="$(jq '[.[] | select(.type == "ban")] | length' <<< "${events_json}")"
  unbans_count="$(jq '[.[] | select(.type == "unban")] | length' <<< "${events_json}")"
  recidive_count="$(jq '[.[] | select(.type == "ban" and .jail == "recidive")] | length' <<< "${events_json}")"
  death_count="$(jq '[.[] | select(.type == "ban" and .jail == "death-penalty")] | length' <<< "${events_json}")"
  current_count="$(jq 'length' <<< "${current_bans_json}")"
  current_breakdown="$(
    jq -r --argjson bantimes "${jail_bantimes_json}" '
      group_by(.jail)
      | map({jail: .[0].jail, count: length})
      | sort_by(-.count, .jail)
      | map("- " + .jail + ": " + (.count | tostring) + " (" + ($bantimes[.jail].human // "不明") + ")")
      | join("\n")
    ' <<< "${current_bans_json}"
  )"

  overview="$(
    printf '対象期間: 前回通知から今回まで\n\n'
    printf '概要\n'
    printf '%s\n' "- 新規BAN: ${new_bans_count}件"
    printf '%s\n' "- 解除: ${unbans_count}件"
    printf '%s\n' "- 現在BAN中: ${current_count}件"
    printf '%s\n' "- recidive新規: ${recidive_count}件"
    printf '%s\n' "- death-penalty新規: ${death_count}件"
    printf '\n現在BAN中の内訳\n'
    if [[ -n "${current_breakdown}" ]]; then
      printf '%s\n' "${current_breakdown}"
    else
      printf '%s\n' '- なし'
    fi
  )"
  append_text_embeds "Fail2ban ${report_label}レポート" 3447003 "${overview}"

  description=""
  for jail in death-penalty recidive; do
    lines="$(
      jq -r --arg jail "${jail}" '
        .[]
        | select(.type == "ban" and .jail == $jail)
        | "- `" + .ip + "`" + (if (.ban_count // 0) > 0 then " - 通算" + (.ban_count | tostring) + "回目" else "" end)
      ' <<< "${events_json}"
    )"
    if [[ -n "${lines}" ]]; then
      duration="$(jail_duration "${jail}")"
      description="${description}${description:+$'\n\n'}${jail}:${duration}"$'\n'"${lines}"
    fi
  done
  if [[ -n "${description}" ]]; then
    append_text_embeds "最優先BAN" 10027008 "${description}"
  fi

  description=""
  jails="$(jq -r '.[] | select(.type == "ban" and .jail != "death-penalty" and .jail != "recidive") | .jail' <<< "${events_json}" | sort -u)"
  while read -r jail; do
    [[ -n "${jail}" ]] || continue
    duration="$(jail_duration "${jail}")"
    lines="$(
      jq -r --arg jail "${jail}" '
        .[]
        | select(.type == "ban" and .jail == $jail)
        | "- `" + .ip + "`" + (if (.ban_count // 0) > 0 then " - 通算" + (.ban_count | tostring) + "回目" else "" end)
      ' <<< "${events_json}"
    )"
    description="${description}${description:+$'\n\n'}${jail}:${duration}"$'\n'"${lines}"
  done <<< "${jails}"
  if [[ -n "${description}" ]]; then
    append_text_embeds "新規BAN" 16711680 "${description}"
  fi

  description=""
  jails="$(jq -r '.[] | select(.type == "unban") | .jail' <<< "${events_json}" | sort -u)"
  while read -r jail; do
    [[ -n "${jail}" ]] || continue
    duration="$(jail_duration "${jail}")"
    lines="$(
      jq -r --arg jail "${jail}" '
        .[]
        | select(.type == "unban" and .jail == $jail)
        | "- `" + .ip + "` - " + ((.ban_duration // .duration // "不明") | tostring)
      ' <<< "${events_json}"
    )"
    description="${description}${description:+$'\n\n'}${jail}:${duration}"$'\n'"${lines}"
  done <<< "${jails}"
  if [[ -n "${description}" ]]; then
    append_text_embeds "Unban" 65280 "${description}"
  fi

  printf '%s\n' "${payload}"
}

send_discord() {
  local payload="$1"
  local embed_count index chunk status

  if [[ "${DRY_RUN}" == "true" ]]; then
    log "INFO: 試験実行のため Discord へ送信しません"
    return 0
  fi

  if [[ -z "${WEBHOOK_URL}" ]]; then
    log "INFO: DISCORD_WEBHOOK_URL が未設定のため通知を省略しました"
    return 0
  fi

  embed_count="$(jq '.embeds | length' <<< "${payload}")"
  if [[ "${embed_count}" -eq 0 ]]; then
    log "INFO: 送信対象の Discord embed がありません"
    return 0
  fi

  for ((index = 0; index < embed_count; index++)); do
    chunk="$(jq --argjson index "${index}" '{embeds: [.embeds[$index]]}' <<< "${payload}")"
    status="$(
      curl -sS -o /tmp/docker-fail2ban-discord-response.txt -w '%{http_code}' \
        -H 'Content-Type: application/json' \
        -X POST \
        --data "${chunk}" \
        "${WEBHOOK_URL}" || true
    )"

    if [[ "${status}" != "204" ]]; then
      log "ERROR: Discord 通知に失敗しました。HTTP ${status}"
      return 1
    fi
  done

  log "INFO: Discord 通知を送信しました (${embed_count} embed)"
  return 0
}

build_sample_payload() {
  local sample_started_at sample_ended_at sample_duration_seconds sample_duration_human sample_events_json
  local sample_current_bans_json sample_jail_bantimes_json
  sample_started_at="${DISCORD_NOTIFY_SAMPLE_STARTED_AT:-2026-05-06 10:15:00}"
  sample_ended_at="${DISCORD_NOTIFY_SAMPLE_ENDED_AT:-2026-05-13 12:45:00}"
  sample_duration_seconds="$(duration_seconds_between "${sample_started_at}" "${sample_ended_at}")"
  sample_duration_human="$(format_duration "${sample_duration_seconds}")"

  sample_events_json="$(
    jq -n \
      --arg normal_ban_ip "198.51.100.23" \
      --arg recidive_ban_ip "198.51.100.44" \
      --arg death_ban_ip "198.51.100.99" \
      --arg unban_ip "203.0.113.45" \
      --arg short_unban_ip "203.0.113.88" \
      --arg started_at "${sample_started_at}" \
      --arg ended_at "${sample_ended_at}" \
      --arg duration "${sample_duration_human}" \
      --argjson duration_seconds "${sample_duration_seconds:-null}" \
      '[
        {type: "ban", ip: $normal_ban_ip, jail: "wordpress", timestamp: $ended_at, ban_count: 2},
        {type: "ban", ip: $recidive_ban_ip, jail: "recidive", timestamp: $ended_at, ban_count: 5},
        {type: "ban", ip: $death_ban_ip, jail: "death-penalty", timestamp: $ended_at, ban_count: 9},
        {
          type: "unban",
          ip: $unban_ip,
          jail: "scan-404",
          timestamp: $ended_at,
          ban_started_at: $started_at,
          ban_duration: $duration,
          ban_duration_seconds: $duration_seconds
        },
        {
          type: "unban",
          ip: $short_unban_ip,
          jail: "basic",
          timestamp: $ended_at,
          ban_started_at: "2026-05-13 11:40:00",
          ban_duration: "1時間 5分",
          ban_duration_seconds: 3900
        }
      ]'
  )"
  sample_current_bans_json="$(
    jq -c -n '[
      {ip: "198.51.100.23", jail: "wordpress"},
      {ip: "198.51.100.44", jail: "recidive"},
      {ip: "198.51.100.99", jail: "death-penalty"},
      {ip: "203.0.113.77", jail: "scan-404"},
      {ip: "203.0.113.78", jail: "scan-404"},
      {ip: "203.0.113.79", jail: "probe-uris"}
    ]'
  )"
  sample_jail_bantimes_json="$(
    jq -c -n '{
      "wordpress": {seconds: "604800", human: "7日"},
      "recidive": {seconds: "2592000", human: "30日"},
      "death-penalty": {seconds: "31557600", human: "1年"},
      "scan-404": {seconds: "604800", human: "7日"},
      "basic": {seconds: "604800", human: "7日"},
      "probe-uris": {seconds: "604800", human: "7日"}
    }'
  )"

  build_embed_payload "${sample_events_json}" "${sample_current_bans_json}" "${sample_jail_bantimes_json}"
}

main() {
  if [[ "${1:-}" == "--sample" || "${1:-}" == "sample" ]]; then
    require_command jq
    build_sample_payload
    exit 0
  fi

  require_command docker
  require_command jq
  require_command curl

  log "INFO: docker-fail2ban-discord.sh 開始"
  detect_fail2ban_container

  mkdir -p "${STATE_DIR}"
  if command -v flock >/dev/null 2>&1; then
    exec 9>"${LOCK_FILE}"
    if ! flock -n 9; then
      log "INFO: 別の通知処理が実行中のため終了します"
      exit 0
    fi
  fi

  if [[ ! -f "${BAN_DETAIL_FILE}" ]]; then
    printf '{}\n' > "${BAN_DETAIL_FILE}"
  fi

  local previous_json current_bans current_bans_json jail_bantimes_json events_json new_json
  previous_json="$(cat "${BAN_DETAIL_FILE}")"
  if ! jq -e type >/dev/null 2>&1 <<< "${previous_json}"; then
    log "WARNING: 状態ファイルが壊れているため作り直します: ${BAN_DETAIL_FILE}"
    previous_json="{}"
  fi

  current_bans="$(get_current_bans)"
  current_bans_json="$(bans_to_json "${current_bans}")"
  jail_bantimes_json="$(get_jail_bantimes)"
  events_json="[]"

  while IFS='|' read -r ip jail; do
    [[ -n "${ip:-}" && -n "${jail:-}" ]] || continue
    local key="${ip}|${jail}"
    if ! jq -e --arg key "${key}" 'has($key)' >/dev/null <<< "${previous_json}"; then
      log "INFO: 新しい BAN を検知しました: ${ip} (${jail})"
      events_json="$(
        jq --arg ip "${ip}" --arg jail "${jail}" --arg ts "$(date '+%Y-%m-%d %H:%M:%S')" \
          '. += [{type: "ban", ip: $ip, jail: $jail, timestamp: $ts}]' <<< "${events_json}"
      )"
    fi
  done <<< "${current_bans}"

  while read -r key; do
    [[ -n "${key}" ]] || continue
    local ip jail
    ip="$(jq -r --arg key "${key}" '.[$key].ip // ($key | split("|")[0])' <<< "${previous_json}")"
    jail="$(jq -r --arg key "${key}" '.[$key].jail // ($key | split("|")[1] // "unknown")' <<< "${previous_json}")"
    if ! grep -Fxq "${key}" <<< "${current_bans}"; then
      local ban_started_at ban_ended_at ban_duration_seconds ban_duration_human
      ban_started_at="$(jq -r --arg key "${key}" '.[$key].seen_at // empty' <<< "${previous_json}")"
      ban_ended_at="$(current_timestamp)"
      ban_duration_seconds="$(duration_seconds_between "${ban_started_at}" "${ban_ended_at}")"
      ban_duration_human="$(format_duration "${ban_duration_seconds}")"
      log "INFO: BAN 解除を検知しました: ${ip} (${jail})"
      events_json="$(
        jq --arg ip "${ip}" \
          --arg jail "${jail}" \
          --arg ts "${ban_ended_at}" \
          --arg ban_started_at "${ban_started_at}" \
          --arg ban_duration "${ban_duration_human}" \
          --argjson ban_duration_seconds "${ban_duration_seconds:-null}" \
          '. += [{
            type: "unban",
            ip: $ip,
            jail: $jail,
            timestamp: $ts,
            ban_started_at: $ban_started_at,
            ban_duration: $ban_duration,
            ban_duration_seconds: $ban_duration_seconds
          }]' <<< "${events_json}"
      )"
    fi
  done <<< "$(jq -r 'keys[]?' <<< "${previous_json}")"

  events_json="$(annotate_ban_counts "${events_json}")"
  send_discord "$(build_embed_payload "${events_json}" "${current_bans_json}" "${jail_bantimes_json}")"

  new_json="{}"
  while IFS='|' read -r ip jail; do
    [[ -n "${ip:-}" && -n "${jail:-}" ]] || continue
    local key="${ip}|${jail}"
    local first_seen_at
    first_seen_at="$(jq -r --arg key "${key}" '.[$key].seen_at // empty' <<< "${previous_json}")"
    if [[ -z "${first_seen_at}" ]]; then
      first_seen_at="$(current_timestamp)"
    fi
    new_json="$(
      jq --arg key "${key}" --arg ip "${ip}" --arg jail "${jail}" --arg ts "${first_seen_at}" \
        '. + {($key): {ip: $ip, jail: $jail, seen_at: $ts}}' <<< "${new_json}"
    )"
  done <<< "${current_bans}"

  printf '%s\n' "${new_json}" > "${BAN_DETAIL_FILE}"
  log "INFO: docker-fail2ban-discord.sh 完了"
}

main "$@"
