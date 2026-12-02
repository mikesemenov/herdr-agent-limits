#!/bin/sh
# Prints the agents' usage limits as JSON for main.js:
# [{"agent", "name", "updated_at", "unlimited"?, "windows": [{"label", "minutes", "pct", "resets_at"}]}]
# Plans differ: some have no 5-hour window, some only a weekly or monthly one, some none
# ("unlimited": the server answered with no limits). Only windows that exist are listed.
# Local sources: Claude's rate_limits cached by statusline.sh beside this file (optional, set as
# Claude Code's statusLine), and the newest token_count rate_limits in ~/.codex/sessions.
# --live first asks the servers (Claude's OAuth usage API, Codex's app-server, Kimi's /usages,
# Grok's billing, Z.ai's quota/limit, the local OpenCode service for Go) and caches the answers;
# failures go to stderr and the local data is printed anyway. Accounts without a subscription
# sign-in (API keys) are skipped quietly; Z.ai is the exception: its plan is used through an API
# key, so that key is what it reads.
# Any argument that is not --live names an agent to include (claude, codex, kimi, grok, zai,
# opencodego); with no such arguments every agent is included. Hidden agents are neither fetched
# nor shown.

PATH="$PATH:/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/agent-limits"
CLAUDE_CACHE="$CACHE_DIR/claude.json"
CLAUDE_SERVER_CACHE="$CACHE_DIR/claude-server.json"
CLAUDE_WAIT="$CACHE_DIR/claude-wait-until"
CODEX_HOME="${CODEX_HOME:-$HOME/.codex}"
CODEX_CACHE="$CACHE_DIR/codex.json"
KIMI_CACHE="$CACHE_DIR/kimi.json"
GROK_CACHE="$CACHE_DIR/grok.json"
ZAI_CACHE="$CACHE_DIR/zai.json"
ZAI_KEY_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/herdr-app/data/agent-limits-zai.key"
OCGO_CACHE="$CACHE_DIR/opencode-go.json"

# Which agents to fetch and print: every argument that is not --live; empty means all.
LIVE=0
WANTED=""
for arg in "$@"; do
  case "$arg" in
    --live) LIVE=1 ;;
    *) WANTED="$WANTED $arg " ;;
  esac
done
# wanted <agent>: true when the agent is selected (no selection = all selected).
wanted() { case "$WANTED" in *" $1 "*) return 0 ;; *" "*) return 1 ;; *) return 0 ;; esac; }

# Runs a fetcher, keeping its stderr as that agent's last error (cleared on success),
# so a broken agent can still get a row with an "Err" mark even when it has no data.
# The file's first line is the epoch the error happened at; errors older than ERR_TTL
# seconds are dropped, so a transient network failure does not stick forever.
ERR_TTL=1800
run_fetch() {
  agent=$1; shift
  err=$("$@" 2>&1 >/dev/null)
  if [ -n "$err" ]; then printf '%s\n%s' "$(date +%s)" "$err" >"$CACHE_DIR/$agent.err"; else rm -f "$CACHE_DIR/$agent.err"; fi
}

# Print a cached error (without its timestamp line) while it is fresh.
print_err() {
  f=$1
  [ -f "$f" ] || return 0
  stamp=$(head -n 1 "$f")
  case "$stamp" in '' | *[!0-9]*) rm -f "$f"; return 0 ;; esac
  [ $(( $(date +%s) - stamp )) -le "$ERR_TTL" ] || { rm -f "$f"; return 0; }
  tail -n +2 "$f"
}

# Shared by every jq program below: a window's label from its length in minutes.
LABEL='def win_label: if . < 1440 then "\(. / 60 | floor)h" else "\(. / 1440 | floor)d" end;'

# Writes stdin to $1 only if it is a non-empty JSON value, replacing the file atomically.
save() {
  tmp="$1.$$"
  if jq -e . >"$tmp" 2>/dev/null; then mv -f "$tmp" "$1"; else rm -f "$tmp"; return 1; fi
}

fetch_claude() {
  # Claude Code keeps its sign-in in the macOS Keychain, elsewhere in .credentials.json.
  creds=""
  if command -v security >/dev/null 2>&1; then
    creds=$(security find-generic-password -s "Claude Code-credentials" -w 2>/dev/null)
  fi
  [ -n "$creds" ] || creds=$(cat "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.credentials.json" 2>/dev/null)
  token=$(printf '%s' "$creds" | jq -r '.claudeAiOauth.accessToken // empty' 2>/dev/null)
  if [ -z "$token" ]; then rm -f "$CACHE_DIR/claude.err"; return 0; fi
  # After a 429 the usage API is left alone until the time it asked for.
  now=$(date +%s)
  until=$(cat "$CLAUDE_WAIT" 2>/dev/null)
  case "$until" in '' | *[!0-9]*) until=0 ;; esac
  if [ "$until" -gt "$now" ]; then
    echo "Claude: the server asked to wait; next check in $(((until - now + 59) / 60)) min" >&2
    return
  fi
  # The token goes through stdin so it never shows in the process list.
  resp=$(printf 'Authorization: Bearer %s\n' "$token" |
    curl -sS -m 10 -H @- -H "anthropic-beta: oauth-2025-04-20" -w '\n%{http_code} %header{retry-after}' \
      https://api.anthropic.com/api/oauth/usage 2>&1)
  status=$(printf '%s' "$resp" | tail -n 1)
  code=${status%% *}
  retry=${status#* }
  body=$(printf '%s' "$resp" | sed '$d')
  case "$code" in
    200) rm -f "$CLAUDE_WAIT" ;;
    429)
      # Retry-After in seconds; a date, or a curl too old to read headers, gets 10 minutes.
      case "$retry" in '' | *[!0-9]*) retry=600 ;; esac
      echo $((now + retry)) >"$CLAUDE_WAIT"
      echo "Claude: too many requests; next check in $(((retry + 59) / 60)) min" >&2
      return
      ;;
    401) echo "Claude: sign-in expired; open Claude Code to renew it" >&2; return ;;
    000) echo "Claude: could not reach the server" >&2; return ;;
    *) echo "Claude: server answered HTTP $code" >&2; return ;;
  esac
  printf '%s' "$body" | jq -c --argjson now "$(date +%s)" '
    def epoch: if . == null then null
      else sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601? // null end;
    def win: if . == null then null else {used_percentage: .utilization, resets_at: (.resets_at | epoch)} end;
    ({five_hour: (.five_hour | win), seven_day: (.seven_day | win)} | with_entries(select(.value != null))) as $rl
    | {updated_at: $now, rate_limits: $rl, no_limits: ($rl == {})}' |
    save "$CLAUDE_SERVER_CACHE" || echo "Claude: unexpected answer from the server" >&2
}

fetch_codex() {
  command -v codex >/dev/null 2>&1 || return 0
  if [ "$(jq -r '.auth_mode // empty' "$CODEX_HOME/auth.json" 2>/dev/null)" != "chatgpt" ]; then rm -f "$CACHE_DIR/codex.err"; return 0; fi
  dir=$(mktemp -d)
  mkfifo "$dir/in"
  codex app-server <"$dir/in" >"$dir/out" 2>/dev/null &
  pid=$!
  exec 3>"$dir/in"
  printf '%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"herdr_agent_limits","title":"Herdr agent limits","version":"0.1.0"}}}' \
    '{"jsonrpc":"2.0","method":"initialized"}' \
    '{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read"}' >&3
  i=0
  while [ "$i" -lt 75 ] && ! grep -q '"id":2' "$dir/out" && kill -0 "$pid" 2>/dev/null; do
    sleep 0.2
    i=$((i + 1))
  done
  exec 3>&-
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  if ! grep -q '"id":2' "$dir/out"; then
    echo "Codex: no answer from codex app-server" >&2
  else
    err=$(jq -r 'select(.id == 2) | .error.message // empty' "$dir/out" 2>/dev/null)
    if [ -n "$err" ]; then
      echo "Codex: $err" >&2
    else
      jq -c --argjson now "$(date +%s)" "$LABEL"'
        def win: {label: (.windowDurationMins | win_label), minutes: .windowDurationMins,
                  pct: .usedPercent, resets_at: .resetsAt};
        select(.id == 2) | .result.rateLimits
        | [(.primary, .secondary) | select(. != null) | win] as $w
        | {agent: "codex", name: "Codex", updated_at: $now, unlimited: ($w == []), windows: $w}' "$dir/out" |
        save "$CODEX_CACHE" || echo "Codex: unexpected answer from codex app-server" >&2
    fi
  fi
  rm -rf "$dir"
}

# Kimi Code keeps no quota on disk; the /usages endpoint answers with
# {"usages": {"limit_5h": {"used_ratio": 0..1, "reset_time": ISO}, "limit_7d": …,
#  "limit_month_total": …}}. The token comes from ~/.kimi-code/credentials/*.json.
fetch_kimi() {
  token=$(jq -rs 'map(select((.expires_at // 0) > now)) | max_by(.expires_at) | .access_token // empty' \
    "$HOME/.kimi-code"/credentials/*.json 2>/dev/null)
  if [ -z "$token" ]; then rm -f "$CACHE_DIR/kimi.err"; return 0; fi
  printf 'Authorization: Bearer %s\n' "$token" |
    curl -sS -m 10 -H @- "${KIMI_CODE_BASE_URL:-https://api.kimi.com/coding/v1}/usages" 2>/dev/null |
    jq -c --argjson now "$(date +%s)" '
      def epoch: if . == null then null
        else sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601? // null end;
      {updated_at: $now, usages: (.usages // {} | with_entries(.value.resets_epoch = (.value.reset_time | epoch)))}' |
    save "$KIMI_CACHE" || echo "Kimi: could not fetch usage (sign in again with kimi?)" >&2
}

# Grok Build: grok.com answers GetGrokCreditsConfig (gRPC-web, protobuf) with the
# credits percentage and the reset epoch. Local CLIs offer no limit source
# (x.ai/billing is not on `grok agent stdio` in current versions), so this is the
# only read. The token is the grok.com / auth.x.ai key from ~/.grok/auth.json.
fetch_grok() {
  key=$(jq -r 'to_entries[] | select(.key | test("grok.com|auth.x.ai|accounts.x.ai")) | .value.key // empty' \
    "$HOME/.grok/auth.json" 2>/dev/null | head -1)
  if [ -z "$key" ]; then rm -f "$CACHE_DIR/grok.err"; return 0; fi
  # An empty gRPC-web data frame asks for the credits config. The answer has NUL
  # bytes, so it goes to a file: $(...) would strip them and desync the parser.
  tmp_grok=$(mktemp)
  http=$(printf '\0\0\0\0\0' |
    curl -sS -m 15 -X POST "https://grok.com/grok_api_v2.GrokBuildBilling/GetGrokCreditsConfig" \
      -H "Authorization: Bearer $key" -H "Origin: https://grok.com" -H "Referer: https://grok.com/?_s=usage" \
      -H "Content-Type: application/grpc-web+proto" -H "x-grpc-web: 1" -H "x-user-agent: connect-es/2.1.1" \
      --data-binary @- -o "$tmp_grok" -w '%{http_code}' 2>/dev/null)
  # An expired sign-in gets an empty 200 or a 401/403 instead of a billing answer.
  if [ -s "$tmp_grok" ] && [ "$http" = 200 ]; then :; else
    case "$http" in
      401 | 403 | 200) echo "Grok: sign-in expired; open grok to renew it" >&2 ;;
      *) echo "Grok: no answer from grok.com (HTTP $http)" >&2 ;;
    esac
    rm -f "$tmp_grok"
    return
  fi
  python3 -c '
import json, struct, sys, time
# Mirrors herdr-usage-bar grokwebbilling.go: walk the protobuf, take the first
# 0..100 fixed32 on a field numbered 1 as the used %, and the future epoch
# varint (path 1/5/1 preferred, else the smallest) as the reset.
data = open(sys.argv[1], "rb").read()
payloads, i = [], 0
while i + 5 <= len(data):
    flag, ln = data[i], int.from_bytes(data[i+1:i+5], "big")
    if flag & 0x80: break
    payloads.append(data[i+5:i+5+ln]); i += 5 + ln
floats, varints = [], []
def scan(buf, path):
    p = 0
    while p < len(buf):
        tag = buf[p]; p += 1
        field, wire = tag >> 3, tag & 7
        if wire == 0:
            v = 0; shift = 0
            while p < len(buf):
                b = buf[p]; p += 1; v |= (b & 0x7f) << shift; shift += 7
                if not b & 0x80: break
            varints.append((path + [field], v))
        elif wire == 5:
            if p + 4 > len(buf): return
            floats.append((path + [field], struct.unpack("<f", buf[p:p+4])[0])); p += 4
        elif wire == 2:
            v = 0; shift = 0
            while p < len(buf):
                b = buf[p]; p += 1; v |= (b & 0x7f) << shift; shift += 7
                if not b & 0x80: break
            sub = buf[p:p+v]; p += v
            scan(sub, path + [field])
        elif wire == 1: p += 8
        else: return
for pl in payloads: scan(pl, [])
now = time.time()
pct = next((v for pth, v in sorted(floats, key=lambda f: len(f[0]))
            if pth and pth[-1] == 1 and 0 <= v <= 100 and v == v), None)
epochs = [(pth, v) for pth, v in varints if 1_700_000_000 <= v <= 2_100_000_000 and v > now]
reset = next((v for pth, v in epochs if pth == [1, 5, 1]), min((v for _, v in epochs), default=None)) if epochs else None
if pct is None: sys.exit(1)
win = {"minutes": 10080 if reset and 0 < (reset - now) / 86400 <= 10 else 43200,
       "pct": round(pct, 1), "resets_at": int(reset) if reset else None}
print(json.dumps({"updated_at": int(now), "primary": win}))
' "$tmp_grok" | save "$GROK_CACHE" || echo "Grok: could not parse the billing answer (sign in again with grok?)" >&2
  rm -f "$tmp_grok"
}

# Z.ai GLM Coding Plan: the endpoint behind the Usage page of z.ai (not in the public API
# reference, but the one every usage tool reads). It answers {"data": {"level", "limits":
# [{type, unit, number, usage, currentValue, remaining, percentage, nextResetTime}]}}.
# CREDIT_LIMIT (credit plans) and TOKENS_LIMIT (older plans) rows are the plan's windows;
# unit counts hours (3/5 is the 5-hour window) or weeks (6/1 the weekly one). TIME_LIMIT is
# the monthly MCP budget, not the plan, and is skipped. percentage is the share used,
# nextResetTime an epoch in milliseconds.
# The key is the plan's API key: ZAI_API_KEY (else Z_AI_API_KEY / GLM_API_KEY), else the first
# line of $ZAI_KEY_FILE, else the key OpenCode stored when the plan was connected there
# (the credential table of its database, read-only).
zai_key() {
  for v in ZAI_API_KEY Z_AI_API_KEY GLM_API_KEY; do
    eval "k=\${$v:-}"
    [ -n "$k" ] && { printf '%s' "$k"; return 0; }
  done
  [ -s "$ZAI_KEY_FILE" ] && { head -n 1 "$ZAI_KEY_FILE"; return 0; }
  command -v sqlite3 >/dev/null 2>&1 || return 0
  sqlite3 "$HOME/.local/share/opencode/opencode.db" \
    "select json_extract(value, '$.key') from credential
     where integration_id = 'zai-coding-plan' order by time_updated desc limit 1;" 2>/dev/null
}

fetch_zai() {
  key=$(zai_key)
  if [ -z "$key" ]; then rm -f "$CACHE_DIR/zai.err"; return 0; fi
  # The key goes through stdin so it never shows in the process list.
  resp=$(printf 'Authorization: Bearer %s\n' "$key" |
    curl -sS -m 10 -H @- -H "Accept: application/json" -w '\n%{http_code}' \
      "${Z_AI_API_HOST:-https://api.z.ai}/api/monitor/usage/quota/limit" 2>&1)
  code=$(printf '%s' "$resp" | tail -n 1)
  body=$(printf '%s' "$resp" | sed '$d')
  case "$code" in
    200) ;;
    401 | 403) echo "Zai: key rejected by z.ai; check the plan's API key" >&2; return ;;
    000) echo "Zai: could not reach the server" >&2; return ;;
    *) echo "Zai: server answered HTTP $code" >&2; return ;;
  esac
  # A bad key still gets HTTP 200, with the refusal in the body: {"code": 401, "success": false}.
  fail=$(printf '%s' "$body" | jq -r 'select(.success == false)
    | "Zai: \(.msg // "key rejected") (code \(.code // "?")); check the Z.ai API key"' 2>/dev/null)
  if [ -n "$fail" ]; then echo "$fail" >&2; return; fi
  # A plan always has its windows; an answer without them is not "no limit" but a surprise,
  # so the last good answer stays and the error goes on the row.
  printf '%s' "$body" | jq -c --argjson now "$(date +%s)" "$LABEL"'
    def win($m): {label: ($m | win_label), minutes: $m, pct: .percentage,
                  resets_at: (if .nextResetTime then .nextResetTime / 1000 | floor else null end)};
    [.data.limits // [] | .[]
      | select(.type == "CREDIT_LIMIT" or .type == "TOKENS_LIMIT")
      | . + {minutes: (if .unit == 3 then .number * 60 elif .unit == 6 then .number * 10080 else 0 end)}
      | select(.minutes > 0) | win(.minutes)] as $w
    | if $w == [] then error("no plan windows in the answer") else
      {agent: "zai", name: "Z.ai", updated_at: $now, unlimited: false, windows: $w} end' 2>/dev/null |
    save "$ZAI_CACHE" || echo "Zai: unexpected answer from the server" >&2
}

# OpenCode Go: the local OpenCode service answers /api/experimental/usage/limits with the signed-in
# account's meters, and `opencode api` finds that service and signs the request. go.rolling is the
# 5-hour window, go.weekly and go.monthly the longer ones (percent is the share used, resetsAt an
# epoch in milliseconds, limited says requests are being refused). No account, or no Go subscription,
# means no row. The CLI reports failures on stdout with exit 0 ("HTTP 404 Not Found", "Error: Could
# not reach server …"), so the answer is judged by its shape. It only talks to a running service
# and never starts one; the usual install puts the binary in ~/.opencode/bin, off the PATH of a GUI app.
fetch_opencode_go() {
  bin=$(command -v opencode 2>/dev/null)
  if [ -z "$bin" ]; then
    for d in "$HOME/.opencode/bin" "$HOME/.local/bin" /opt/homebrew/bin /usr/local/bin; do
      [ -x "$d/opencode" ] && { bin="$d/opencode"; break; }
    done
  fi
  if [ -z "$bin" ]; then rm -f "$CACHE_DIR/opencode-go.err"; return 0; fi
  resp=$("$bin" api get /api/experimental/usage/limits 2>&1)
  case "$resp" in
    '{'*) ;;
    *"Could not reach server"*) echo "Opencodego: could not reach the OpenCode service (is OpenCode running?)" >&2; return ;;
    *) echo "Opencodego: $(printf '%s' "$resp" | head -n 1)" >&2; return ;;
  esac
  has=$(printf '%s' "$resp" | jq -r 'if .data == null or .data.go == null then "none" else "go" end' 2>/dev/null)
  case "$has" in
    none) rm -f "$OCGO_CACHE" "$CACHE_DIR/opencode-go.err"; return 0 ;;
    go) ;;
    *) echo "Opencodego: unexpected answer from the OpenCode service" >&2; return ;;
  esac
  printf '%s' "$resp" | jq -c --argjson now "$(date +%s)" "$LABEL"'
    def win($m): {label: ($m | win_label), minutes: $m,
                  pct: (if .limited and .percent < 100 then 100 else .percent end),
                  resets_at: (if .resetsAt then .resetsAt / 1000 | floor else null end)};
    {agent: "opencodego", name: "Go", full: "OpenCode Go", updated_at: $now, unlimited: false,
     windows: [(.data.go.rolling | win(300)), (.data.go.weekly | win(10080)), (.data.go.monthly | win(43200))]}' |
    save "$OCGO_CACHE" || echo "Opencodego: unexpected answer from the OpenCode service" >&2
}


# The statusline's numbers and the server's answer: whichever is newer. spend_limit comes
# from the statusline behind a Claude gateway (daily, weekly or monthly budgets).
claude_limits() {
  wanted claude || return 0
  for f in "$CLAUDE_CACHE" "$CLAUDE_SERVER_CACHE"; do [ -f "$f" ] && cat "$f"; done |
    jq -sc "$LABEL"'
      def win($m): {label: ($m | win_label), minutes: $m, pct: .used_percentage, resets_at};
      max_by(.updated_at // 0) // empty
      | [(.rate_limits.five_hour // empty | win(300)),
         (.rate_limits.seven_day // empty | win(10080)),
         (.rate_limits.spend_limit // empty
          | win({daily: 1440, weekly: 10080, monthly: 43200}[.period // "monthly"] // 43200))] as $w
      | {agent: "claude", name: "Claude", updated_at, unlimited: (.no_limits == true and $w == []), windows: $w}' 2>/dev/null
}

# Resumed Codex sessions keep appending to their original dated file, so order by mtime.
codex_from_logs() {
  [ -d "$CODEX_HOME/sessions" ] || return 0
  find "$CODEX_HOME/sessions" -name '*.jsonl' -mtime -8 -exec ls -t {} + 2>/dev/null | head -10 |
    while IFS= read -r f; do
      grep -h '"token_count"' "$f" | grep -E '"(primary|secondary)":\{' | tail -1
    done |
    jq -Rnc "$LABEL"'
      def win: {label: (.window_minutes | win_label), minutes: .window_minutes, pct: .used_percent, resets_at};
      [inputs | fromjson? | select(.payload.type? == "token_count")
        | select(.payload.rate_limits.primary != null or .payload.rate_limits.secondary != null)]
      | max_by(.timestamp) // empty
      | {agent: "codex", name: "Codex",
         updated_at: (.timestamp | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601? // null),
         windows: [(.payload.rate_limits.primary, .payload.rate_limits.secondary) | select(. != null) | win]}'
}

# The server's answer and the session logs: whichever is newer.
codex_limits() {
  wanted codex || return 0
  { codex_from_logs; [ -f "$CODEX_CACHE" ] && cat "$CODEX_CACHE"; } |
    jq -sc 'max_by(.updated_at // 0) // empty'
}

# The newest Kimi /usage answer cached by fetch_kimi.
kimi_limits() {
  wanted kimi || return 0
  [ -f "$KIMI_CACHE" ] || return 0
  cat "$KIMI_CACHE" |
    jq -c "$LABEL"'
      def epoch: if . == null then null
        else sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601? // null end;
      def win($k; $m; $l): (.usages[$k] // empty) |
        {label: ($l // ($m | win_label)), minutes: $m, pct: (.used_ratio * 100), resets_at: (.reset_time | epoch)};
      {agent: "kimi", name: "Kimi", updated_at, windows: [
         win("limit_5h"; 300; null), win("limit_7d"; 10080; null),
         win("limit_month_total"; 43200; null)]}' 2>/dev/null
}

# The newest Grok web-billing answer cached by fetch_grok.
grok_limits() {
  wanted grok || return 0
  [ -f "$GROK_CACHE" ] || return 0
  cat "$GROK_CACHE" |
    jq -c "$LABEL"'
      def win: {label: (.minutes | win_label), minutes, pct, resets_at};
      {agent: "grok", name: "Grok", updated_at, windows: ([.primary, .secondary | select(. != null) | win])}' 2>/dev/null
}

# The newest Z.ai quota answer cached by fetch_zai.
zai_limits() {
  wanted zai || return 0
  [ -f "$ZAI_CACHE" ] || return 0
  cat "$ZAI_CACHE" |
    jq -c "$LABEL"'
      def win: {label: (.minutes | win_label), minutes, pct, resets_at};
      {agent: "zai", name: "Z.ai", updated_at, unlimited, windows: [.windows[] | win]}' 2>/dev/null
}

# The newest OpenCode Go answer cached by fetch_opencode_go.
opencodego_limits() {
  wanted opencodego || return 0
  [ -f "$OCGO_CACHE" ] || return 0
  cat "$OCGO_CACHE" |
    jq -c "$LABEL"'
      def win: {label: (.minutes | win_label), minutes, pct, resets_at};
      {agent: "opencodego", name, full, updated_at, unlimited, windows: [.windows[] | win]}' 2>/dev/null
}

if [ "$LIVE" = 1 ]; then
  mkdir -p "$CACHE_DIR"
  wanted claude && run_fetch claude fetch_claude &
  wanted codex && run_fetch codex fetch_codex &
  wanted kimi && run_fetch kimi fetch_kimi &
  wanted grok && run_fetch grok fetch_grok &
  wanted zai && run_fetch zai fetch_zai &
  wanted opencodego && run_fetch opencodego fetch_opencode_go &
  wait
fi

# Errors live in the cache, not in a single run's stderr: a non-live read does not
# fetch at all, and a fetch that is skipped (no sign-in) emits nothing. Report the
# cached state on every run, so the "Err" mark on the row stays until it is fixed
# (run_fetch rewrites/removes the file whenever a live fetch actually ran).
for agent in claude codex kimi grok zai opencodego; do
  wanted "$agent" || continue
  msg=$(print_err "$CACHE_DIR/$agent.err")
  [ -n "$msg" ] && printf '%s\n' "$msg" >&2
done

# Rows with no windows are kept: an agent whose sign-in broke keeps its row so the
# error can sit on it, instead of only a shared indicator that names no one.
rows=$({ claude_limits; codex_limits; kimi_limits; grok_limits; zai_limits; opencodego_limits; } | jq -sc '.')

# A wanted agent with a recorded error but no data still gets a row: its error is
# shown on the row (main.js paints "Err" at its end), not as a nameless badge.
for pair in claude:Claude codex:Codex kimi:Kimi grok:Grok zai:Z.ai opencodego:Go; do
  agent=${pair%%:*}; name=${pair#*:}
  wanted "$agent" || continue
  echo "$rows" | jq -e --arg a "$agent" 'map(.agent) | index($a) != null' >/dev/null && continue
  [ -f "$CACHE_DIR/$agent.err" ] || continue
  rows=$(echo "$rows" | jq -c --arg a "$agent" --arg n "$name" '. + [{agent: $a, name: $n, windows: []}]')
done
echo "$rows"
