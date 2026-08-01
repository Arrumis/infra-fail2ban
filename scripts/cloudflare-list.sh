#!/usr/bin/env bash
set -euo pipefail

# Fail2ban の BAN 状態を Cloudflare の IP List へ反映する。
# 同じ IP を複数の jail が BAN した場合も、最後の jail が解除されるまで遮断を維持する。

readonly action="${1:?操作を指定してください}"
readonly ip="${2:?IPアドレスを指定してください}"
readonly jail="${3:?jail名を指定してください}"
readonly token_file="${CLOUDFLARE_API_TOKEN_FILE:?Token ファイルを指定してください}"
readonly account_id_file="${CLOUDFLARE_ACCOUNT_ID_FILE:?Account ID ファイルを指定してください}"
readonly list_name="${CLOUDFLARE_LIST_NAME:-fail2ban_blocked_ips}"
readonly api_base="https://api.cloudflare.com/client/v4"
readonly state_dir="/data/cloudflare-bans"

fail() { echo "cloudflare-list: $*" >&2; exit 1; }
read_value() { tr -d '\r\n' < "$1"; }

[[ -r "$token_file" ]] || fail "Token ファイルを読み取れません: $token_file"
[[ -r "$account_id_file" ]] || fail "Account ID ファイルを読み取れません: $account_id_file"
readonly token="$(read_value "$token_file")"
readonly account_id="$(read_value "$account_id_file")"
[[ -n "$token" ]] || fail "Token が空です"
[[ "$account_id" =~ ^[a-f0-9]{32}$ ]] || fail "Account ID の形式が正しくありません"
[[ "$list_name" =~ ^[a-z0-9_]{1,50}$ ]] || fail "List 名の形式が正しくありません"

api_request() {
    local method="$1" endpoint="$2" body="${3:-}" response status attempt
    for attempt in $(seq 1 12); do
        response="$(mktemp)"
        if [[ -n "$body" ]]; then
            status="$(curl --silent --show-error --output "$response" --write-out '%{http_code}' --request "$method" --header "Authorization: Bearer $token" --header 'Content-Type: application/json' --data "$body" "$api_base$endpoint")"
        else
            status="$(curl --silent --show-error --output "$response" --write-out '%{http_code}' --request "$method" --header "Authorization: Bearer $token" "$api_base$endpoint")"
        fi
        if [[ "$status" =~ ^2 ]] && jq -e '.success == true' "$response" >/dev/null; then
            cat "$response"; rm -f "$response"; return 0
        fi
        if [[ "$status" == '429' && "$attempt" -lt 12 ]]; then rm -f "$response"; sleep 5; continue; fi
        echo "Cloudflare API の呼び出しに失敗しました (HTTP $status)" >&2
        jq -c '.errors // .' "$response" >&2 || cat "$response" >&2
        rm -f "$response"; return 1
    done
}

urlencode() { jq -nr --arg value "$1" '$value | @uri'; }
list_id() { api_request GET "/accounts/$account_id/rules/lists" | jq -r --arg name "$list_name" '.result[] | select(.name == $name and .kind == "ip") | .id' | head -n 1; }
item_id() { local id="$1"; api_request GET "/accounts/$account_id/rules/lists/$id/items?search=$(urlencode "$ip")" | jq -r --arg ip "$ip" '.result[] | select(.ip == $ip) | .id' | head -n 1; }

add_remote_ip() {
    local id existing body
    id="$(list_id)"; [[ -n "$id" ]] || fail "Cloudflare の IP List $list_name が見つかりません"
    existing="$(item_id "$id")"; [[ -n "$existing" ]] && return 0
    body="$(jq -nc --arg ip "$ip" --arg jail "$jail" '[{ip: $ip, comment: ("Fail2ban: " + $jail)}]')"
    api_request POST "/accounts/$account_id/rules/lists/$id/items" "$body" >/dev/null
}
remove_remote_ip() {
    local id existing body
    id="$(list_id)"; [[ -n "$id" ]] || fail "Cloudflare の IP List $list_name が見つかりません"
    existing="$(item_id "$id")"; [[ -z "$existing" ]] && return 0
    body="$(jq -nc --arg id "$existing" '{items: [{id: $id}]}')"
    api_request DELETE "/accounts/$account_id/rules/lists/$id/items" "$body" >/dev/null
}

safe_ip="${ip//:/_}"; safe_ip="${safe_ip//\//_}"
marker_dir="$state_dir/$safe_ip"; marker="$marker_dir/$jail"
mkdir -p "$state_dir"; exec 9>"$state_dir/.lock"; flock 9
case "$action" in
    ban)
        [[ -e "$marker" ]] && exit 0
        first=true
        [[ -d "$marker_dir" ]] && [[ -n "$(find "$marker_dir" -mindepth 1 -maxdepth 1 -type f -print -quit)" ]] && first=false
        mkdir -p "$marker_dir"; touch "$marker"
        if "$first" && ! add_remote_ip; then rm -f "$marker"; rmdir "$marker_dir" 2>/dev/null || true; exit 1; fi
        ;;
    unban)
        [[ -e "$marker" ]] || exit 0
        rm -f "$marker"
        if [[ -z "$(find "$marker_dir" -mindepth 1 -maxdepth 1 -type f -print -quit)" ]]; then
            if ! remove_remote_ip; then touch "$marker"; exit 1; fi
            rmdir "$marker_dir" 2>/dev/null || true
        fi
        ;;
    *) fail "未知の操作です: $action" ;;
esac
