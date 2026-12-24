#!/usr/bin/env bash
# Creates a Demofy demo job, waits for it, downloads the MP4 and reports it to GitHub Actions.
# Inputs arrive as environment variables (see action.yml). The API key is never echoed: it is
# masked, and curl reads the Authorization header from a private temp file, not from argv.
# Everything the API returns is checked before it reaches a path, a URL or GITHUB_OUTPUT.
set -euo pipefail

BASE_URL="${INPUT_BASE_URL:-https://app.demofy.io}"
BASE_URL="${BASE_URL%/}"
OUTPUT_FILE="${GITHUB_OUTPUT:-/dev/null}"
SUMMARY_FILE="${GITHUB_STEP_SUMMARY:-/dev/null}"
# Test seams: the mocked-API suite shortens the poll cadence and the deadline with these.
POLL_INITIAL="${DEMOFY_POLL_INITIAL:-10}"
POLL_MAX="${DEMOFY_POLL_MAX:-30}"
MAX_CONSECUTIVE_ERRORS=5
# The largest video the action downloads: the max-video-bytes input, 1 GiB by default.
# DEMOFY_MAX_VIDEO_BYTES is a test seam that wins over the input.
MAX_VIDEO_BYTES="${DEMOFY_MAX_VIDEO_BYTES:-${INPUT_MAX_VIDEO_BYTES:-1073741824}}"

# A workflow command carries one line: escape what would end or corrupt it.
fail() {
  local message="$1"
  message="${message//'%'/'%25'}"
  message="${message//$'\r'/'%0D'}"
  message="${message//$'\n'/'%0A'}"
  echo "::error title=Demofy::$message"
  exit 1
}

# set_output NAME VALUE. A value with a line break uses the delimiter form, so it can never
# add lines of its own to the output file.
set_output() {
  local name="$1" value="$2" delimiter
  if [[ "$value" == *$'\n'* || "$value" == *$'\r'* ]]; then
    delimiter="DEMOFY_$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
    printf '%s<<%s\n%s\n%s\n' "$name" "$delimiter" "$value" "$delimiter" >>"$OUTPUT_FILE"
  else
    printf '%s=%s\n' "$name" "$value" >>"$OUTPUT_FILE"
  fi
}

# ── Checks for values from the API ───────────────────────────────────────────────────────────
# Each accepts one line of plain characters only (no CR, LF or other controls).
# Characters of a URL after the host. Shell metacharacters ($ ( ) ` ' " ; ! * and spaces) are out.
URL_TAIL="[A-Za-z0-9._~:/?#@&+,=%-]*"
valid_job_id() { [[ "$1" =~ ^[A-Za-z0-9_-]{1,128}$ ]]; }
valid_status() { [[ "$1" =~ ^[A-Za-z][A-Za-z0-9_-]{0,63}$ ]]; }
valid_error_code() { [[ "$1" =~ ^[A-Za-z0-9_.-]{1,64}$ ]]; }
valid_path() { [[ "$1" =~ ^/$URL_TAIL$ && ${#1} -le 2048 ]]; }
# The URL the video is downloaded from. It goes only to curl (--url, never a shell), so the checks are
# the ones that matter for that: https (http to a loopback host when the base-url is a loopback, in
# tests), a plain host name with an optional port, and no whitespace or control character anywhere.
# Characters that real signed storage URLs use, such as ! ' ( ) * and percent escapes, are fine.
valid_download_url() {
  local https_re="^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?([/?#][^[:space:][:cntrl:]]*)?$"
  local loopback_re="^http://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]{1,5})?([/?#][^[:space:][:cntrl:]]*)?$"
  ((${#1} <= 8192)) || return 1
  [[ "$1" =~ $https_re ]] && return 0
  [[ "$LOOPBACK_HTTP" == true && "$1" =~ $loopback_re ]]
}

# A link from the API that is only reported (the video-url and share-url outputs and the summary): it
# is never fetched and must never fail the step. Percent-encode every byte outside URL characters, so
# the value is always one plain line that cannot carry a line break, a quote or a shell expansion.
# Characters real signed URLs contain ! ' ( ) * are encoded too (an equivalent form of the same URL).
LINK_SAFE_RE="^[A-Za-z0-9._~:/?#@&+,=%-]*$"
LINK_SUBDELIM_RE="^[A-Za-z0-9._~:/?#@&+,=%!'()*-]*$"
encode_link() {
  local value="$1" out="" char i LC_ALL=C
  if [[ "$value" =~ $LINK_SAFE_RE ]]; then
    printf '%s' "$value"
    return 0
  fi
  for ((i = 0; i < ${#value}; i++)); do
    char="${value:i:1}"
    case "$char" in
      [A-Za-z0-9._~:/?#@\&+,=%-]) out+="$char" ;;
      *) out+="$(printf '%%%02X' "'$char")" ;;
    esac
  done
  printf '%s' "$out"
}

[[ "$MAX_VIDEO_BYTES" =~ ^[0-9]{1,15}$ ]] || fail "max-video-bytes must be a whole number of bytes, got '$MAX_VIDEO_BYTES'."
MAX_VIDEO_BYTES=$((10#$MAX_VIDEO_BYTES))
((MAX_VIDEO_BYTES >= 1)) || fail "max-video-bytes must be at least 1."

for tool in curl jq; do
  command -v "$tool" >/dev/null 2>&1 || fail "$tool is required on the runner."
done

# ── Inputs ───────────────────────────────────────────────────────────────────────────────────
# The API key goes to base-url, so it must be an https origin. Plain http is accepted only for a
# loopback host (localhost, 127.0.0.1, [::1]), which is what the mocked-API tests use.
LOOPBACK_HTTP=false
BASE_HTTPS_RE='^https://([A-Za-z0-9.-]+)(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$'
BASE_LOOPBACK_RE='^http://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$'
if [[ "$BASE_URL" =~ $BASE_HTTPS_RE ]]; then
  BASE_HOST="$(tr '[:upper:]' '[:lower:]' <<<"${BASH_REMATCH[1]}")"
  if [[ "$BASE_HOST" != demofy.io && "$BASE_HOST" != *.demofy.io ]]; then
    echo "::warning title=Demofy::base-url points at $BASE_HOST, not demofy.io. The API key is sent there."
  fi
elif [[ "$BASE_URL" =~ $BASE_LOOPBACK_RE ]]; then
  LOOPBACK_HTTP=true
else
  fail "base-url must be an https:// origin such as https://app.demofy.io (plain http is accepted only for localhost, 127.0.0.1 and [::1])."
fi
# curl may speak and follow redirects to https only (http as well for a loopback base-url).
if [[ "$LOOPBACK_HTTP" == true ]]; then CURL_PROTO='=http,https'; else CURL_PROTO='=https'; fi

KEY="${DEMOFY_API_KEY:-}"
[[ -n "$KEY" ]] || fail "api-key is empty. Add a Demofy API key as a repository secret (e.g. DEMOFY_API_KEY) and pass it as api-key."
echo "::add-mask::$KEY"
# Demofy only treats a dmf_ token as an API key; anything else would be served as an anonymous guest.
[[ "$KEY" == dmf_* ]] || fail "api-key is not a Demofy API key (they start with dmf_). Create one in Demofy under Settings > API keys."
[[ -n "${INPUT_URL:-}" ]] || fail "url is required."
[[ -n "${INPUT_PROMPT:-}" ]] || fail "prompt is required."

WAIT="$(tr '[:upper:]' '[:lower:]' <<<"${INPUT_WAIT:-true}")"
TIMEOUT_MINUTES="${INPUT_TIMEOUT_MINUTES:-60}"
[[ "$TIMEOUT_MINUTES" =~ ^[0-9]+$ ]] || fail "timeout-minutes must be a whole number of minutes, got '$TIMEOUT_MINUTES'."
TIMEOUT_MINUTES=$((10#$TIMEOUT_MINUTES))
((TIMEOUT_MINUTES < 1)) && TIMEOUT_MINUTES=1
((TIMEOUT_MINUTES > 180)) && TIMEOUT_MINUTES=180
TIMEOUT_SECONDS="${DEMOFY_TIMEOUT_SECONDS:-$((TIMEOUT_MINUTES * 60))}"

ARTIFACT_NAME="${INPUT_ARTIFACT_NAME:-}"
ARTIFACT_NAME="${ARTIFACT_NAME%.mp4}"
[[ "$ARTIFACT_NAME" =~ ^[A-Za-z0-9._-]*$ ]] || fail "artifact-name may use only letters, digits, '.', '_' and '-'."

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
(umask 077 && printf 'Authorization: Bearer %s\n' "$KEY" >"$WORK_DIR/auth-header")
unset KEY DEMOFY_API_KEY

# ── HTTP ─────────────────────────────────────────────────────────────────────────────────────
BODY_FILE="$WORK_DIR/body.json"
HEADERS_FILE="$WORK_DIR/headers.txt"
CURL_ERROR_FILE="$WORK_DIR/curl-error.txt"

# api METHOD PATH [JSON_BODY_FILE_NAME] -> prints the HTTP status (000 on a network failure).
# curl runs inside WORK_DIR with relative file names: a native Windows curl under Git Bash does
# not translate a /tmp path that follows curl's @.
api() {
  local method="$1" path="$2" data="${3:-}" code
  local args=(-sS -X "$method" -o body.json -D headers.txt -w '%{http_code}'
    --connect-timeout 15 --max-time 60 --proto "$CURL_PROTO" --proto-redir "$CURL_PROTO"
    -H @auth-header -H 'Accept: application/json' -H 'User-Agent: demofy-github-action')
  if [[ -n "$data" ]]; then
    args+=(-H 'Content-Type: application/json' --data-binary @"$data")
  fi
  : >"$BODY_FILE"
  : >"$HEADERS_FILE"
  code="$(cd "$WORK_DIR" && curl "${args[@]}" "$BASE_URL$path" 2>curl-error.txt)" || true
  echo "${code:-000}"
}

# A native jq.exe under Git Bash writes CRLF; no value read here may carry the CR.
json() {
  { jq -r "$1" "$BODY_FILE" 2>/dev/null || true; } | tr -d '\r'
}

retry_after() {
  local value
  value="$(grep -i '^retry-after:' "$HEADERS_FILE" 2>/dev/null | tail -n1 | tr -dc '0-9')" || true
  echo "${value:-30}"
}

# The API's own sentence for a refusal: `message` when it has one, else `error`, plus 400 issues.
refusal_sentence() {
  local sentence issues
  sentence="$(json 'if type == "object" then (.message // .error // empty) else empty end')"
  [[ -n "$sentence" ]] || sentence="$(head -c 300 "$BODY_FILE" 2>/dev/null || true)"
  issues="$(json 'if type == "object" and (.issues | type) == "array" then [.issues[] | ((.path // []) | map(tostring) | join(".")) + ": " + (.message // "invalid")] | join("; ") else empty end')"
  [[ -n "$issues" ]] && sentence="$sentence ($issues)"
  echo "$sentence"
}

fail_http() {
  local code="$1" what="$2" sentence
  sentence="$(refusal_sentence)"
  case "$code" in
    401) fail "Demofy refused the API key (401) while $what: $sentence" ;;
    403) fail "Demofy refused the request (403) while $what: $sentence" ;;
    402) fail "This needs a paid Demofy plan (402) while $what: $sentence" ;;
    429) fail "Demofy allowance or rate limit reached (429, retry after $(retry_after)s) while $what: $sentence" ;;
    000) fail "Could not reach $BASE_URL while $what: $(head -c 300 "$CURL_ERROR_FILE" 2>/dev/null || true)" ;;
    *) fail "Demofy answered HTTP $code while $what: $sentence" ;;
  esac
}

# ── Create ───────────────────────────────────────────────────────────────────────────────────
# require_object INPUT_NAME VALUE
require_object() {
  if [[ -n "$2" ]] && ! jq -e 'type == "object"' >/dev/null 2>&1 <<<"$2"; then
    fail "$1 must be a JSON object."
  fi
}
require_object look "${INPUT_LOOK:-}"
require_object extra-json "${INPUT_EXTRA_JSON:-}"

jq -n \
  --arg url "$INPUT_URL" \
  --arg prompt "$INPUT_PROMPT" \
  --arg quality "${INPUT_QUALITY:-}" \
  --arg format "${INPUT_FORMAT:-}" \
  --arg captureProfile "${INPUT_CAPTURE_PROFILE:-}" \
  --arg connectionId "${INPUT_CONNECTION_ID:-}" \
  --arg pacing "${INPUT_PACING:-}" \
  --arg captions "${INPUT_CAPTIONS:-}" \
  --arg narration "${INPUT_NARRATION:-}" \
  --arg music "${INPUT_MUSIC:-}" \
  --arg voiceProfileId "${INPUT_VOICE_PROFILE_ID:-}" \
  --arg setupUrl "${INPUT_SETUP_URL:-}" \
  --arg look "${INPUT_LOOK:-}" \
  --arg extra "${INPUT_EXTRA_JSON:-}" \
  '{url: $url, prompt: $prompt, quality: $quality, format: $format, captureProfile: $captureProfile,
    connectionId: $connectionId, pacing: $pacing, captions: $captions, narration: $narration,
    music: $music, voiceProfileId: $voiceProfileId, setupUrl: $setupUrl}
   | with_entries(select(.value != ""))
   + (if $look == "" then {} else {look: ($look | fromjson)} end)
   + (if $extra == "" then {} else ($extra | fromjson) end)' >"$WORK_DIR/request.json"

# The page under test, on one line, for the log and the summary.
INPUT_URL_LINE="${INPUT_URL//[$'\r\n']/ }"
echo "Creating a Demofy demo of $INPUT_URL_LINE"
code="$(api POST /api/jobs request.json)"
[[ "$code" == "202" || "$code" == "200" || "$code" == "201" ]] || fail_http "$code" "creating the job"

JOB_ID="$(json '.id // empty')"
[[ -n "$JOB_ID" ]] || fail "Demofy accepted the job but returned no id."
# The id goes into a URL path, a file path and the step outputs.
valid_job_id "$JOB_ID" || fail "Demofy returned an unexpected job id (letters, digits, '_' and '-' only, up to 128)."
STATUS="$(json '.status // "queued"')"
valid_status "$STATUS" || fail "Demofy returned an unexpected job status for job $JOB_ID."
PAGE_PATH="$(json '.url // empty')"
[[ -z "$PAGE_PATH" ]] || valid_path "$PAGE_PATH" || fail "Demofy returned an unexpected job page path for job $JOB_ID."
PAGE_URL="$BASE_URL$PAGE_PATH"
[[ "$PAGE_URL" == "$BASE_URL" ]] && PAGE_URL="$BASE_URL/jobs/$JOB_ID"
set_output job-id "$JOB_ID"
set_output page-url "$PAGE_URL"
set_output status "$STATUS"
echo "Job $JOB_ID created ($STATUS): $PAGE_URL"

write_summary() {
  local outcome="$1" detail="${2:-}"
  detail="${detail//[$'\r\n']/ }"
  {
    echo "### Demofy demo: $outcome"
    echo
    echo "| | |"
    echo "| --- | --- |"
    echo "| Job | [\`$JOB_ID\`]($PAGE_URL) |"
    echo "| Status | \`$STATUS\` |"
    echo "| URL | $INPUT_URL_LINE |"
    [[ -n "${SHARE_URL:-}" ]] && echo "| Share link | $SHARE_URL |"
    [[ -n "${VIDEO_URL:-}" ]] && echo "| Video | [Download the MP4]($VIDEO_URL) (signed link, valid for 7 days) |"
    [[ -n "${VIDEO_BYTES:-}" ]] && echo "| Size | $VIDEO_BYTES bytes |"
    [[ -n "$detail" ]] && echo "| Detail | $detail |"
    echo
  } >>"$SUMMARY_FILE"
}

if [[ "$WAIT" == "false" ]]; then
  write_summary "created" "Not waited for (wait: false)."
  exit 0
fi

# ── Wait ─────────────────────────────────────────────────────────────────────────────────────
started=$SECONDS
deadline=$((SECONDS + TIMEOUT_SECONDS))
interval="$POLL_INITIAL"
errors=0
last_status=""
while :; do
  if ((SECONDS >= deadline)); then
    set_output status "$STATUS"
    write_summary "timed out" "Still $STATUS after $TIMEOUT_SECONDS s; the job keeps running in Demofy."
    fail "Timed out after $TIMEOUT_SECONDS s waiting for job $JOB_ID (last status: $STATUS). It keeps running in Demofy: $PAGE_URL"
  fi

  code="$(api GET "/api/jobs/$JOB_ID")"
  case "$code" in
    200)
      errors=0
      STATUS="$(json '.status // empty')"
      [[ -z "$STATUS" ]] || valid_status "$STATUS" || fail "Demofy returned an unexpected job status for job $JOB_ID."
      ;;
    429)
      wait_for="$(retry_after)"
      remaining=$((deadline - SECONDS))
      ((wait_for > remaining)) && wait_for=$((remaining > 0 ? remaining : 1))
      echo "Rate limited while polling; waiting ${wait_for}s."
      sleep "$wait_for"
      continue
      ;;
    000 | 5??)
      errors=$((errors + 1))
      ((errors >= MAX_CONSECUTIVE_ERRORS)) && fail_http "$code" "reading job $JOB_ID"
      echo "Demofy answered HTTP $code while polling ($errors/$MAX_CONSECUTIVE_ERRORS); retrying."
      sleep "$interval"
      continue
      ;;
    *) fail_http "$code" "reading job $JOB_ID" ;;
  esac

  if [[ "$STATUS" != "$last_status" ]]; then
    echo "Status: $STATUS ($((SECONDS - started))s)"
    last_status="$STATUS"
  fi

  sign_in="$(json 'if (.needsSignIn | type) == "array" and (.needsSignIn | length) > 0 then .needsSignIn[0] | "\(.site // "the site"): \(.reason // "sign-in needed") Sign in: \(.signInUrl // "")" else empty end')"
  if [[ -n "$sign_in" ]]; then
    set_output status "$STATUS"
    write_summary "paused for sign-in" "$sign_in"
    fail "Job $JOB_ID is paused for a sign-in, which only a person can give. $sign_in. Or record with a saved connection (connection-id)."
  fi

  case "$STATUS" in
    done) break ;;
    failed)
      error_code="$(json '.errorCode // empty')"
      [[ -z "$error_code" ]] || valid_error_code "$error_code" || fail "Demofy returned an unexpected error code for job $JOB_ID."
      error_sentence="$(json '.error // "The job failed."')"
      [[ "$(json '.cancelled // false')" == "true" ]] && error_sentence="Stopped: $error_sentence"
      set_output status failed
      set_output error-code "$error_code"
      write_summary "failed" "${error_code:+\`$error_code\`: }$error_sentence"
      fail "Job $JOB_ID failed${error_code:+ ($error_code)}: $error_sentence $PAGE_URL"
      ;;
  esac

  sleep "$interval"
  interval=$((interval * 3 / 2))
  ((interval > POLL_MAX)) && interval="$POLL_MAX"
done

# ── Deliver ──────────────────────────────────────────────────────────────────────────────────
VIDEO_URL="$(json '.video.url // empty')"
DOWNLOAD_URL="$(json '.video.downloadUrl // .video.url // empty')"
SHARE_URL="$(json '.shareUrl // empty')"
# The video and share links are only reported: they are written as one safe line, never refused.
for link in VIDEO_URL SHARE_URL; do
  if [[ -n "${!link}" && ! "${!link}" =~ $LINK_SUBDELIM_RE ]]; then
    echo "::warning title=Demofy::The $link returned for job $JOB_ID has characters that cannot go into an output as they are (for example a line break); they were percent-encoded."
  fi
  printf -v "$link" '%s' "$(encode_link "${!link}")"
done
set_output status "done"
set_output video-url "$VIDEO_URL"
set_output share-url "$SHARE_URL"
[[ -n "$DOWNLOAD_URL" ]] || fail "Job $JOB_ID is done but has no video URL."
valid_download_url "$DOWNLOAD_URL" || fail "Job $JOB_ID returned a download link that is not an https URL on one line without spaces, so it was not downloaded. The video is still in Demofy: $PAGE_URL"

# The file stays inside the runner's temp directory: the job id and the artifact name are both
# checked above and cannot carry a path separator.
TEMP_ROOT="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
OUT_DIR="$TEMP_ROOT/demofy-$JOB_ID"
VIDEO_PATH="$OUT_DIR/${ARTIFACT_NAME:-demofy-$JOB_ID}.mp4"
case "$VIDEO_PATH" in
  "$TEMP_ROOT"/demofy-*/*.mp4) ;;
  *) fail "Refusing to write the video outside the runner's temp directory." ;;
esac
[[ "$VIDEO_PATH" != */../* ]] || fail "Refusing to write the video outside the runner's temp directory."
mkdir -p "$OUT_DIR"
# A signed storage URL: no Authorization header goes with it. Only https is followed (http for a
# loopback base-url in tests), and the size and time are capped.
curl -fsSL -g --retry 3 --connect-timeout 15 --max-time 600 --max-filesize "$MAX_VIDEO_BYTES" \
  --proto "$CURL_PROTO" --proto-redir "$CURL_PROTO" -o "$VIDEO_PATH" --url "$DOWNLOAD_URL" ||
  fail "Could not download the video of job $JOB_ID."
VIDEO_BYTES="$(wc -c <"$VIDEO_PATH" | tr -d ' ')"
((VIDEO_BYTES > 0)) || fail "The downloaded video of job $JOB_ID is empty."
((VIDEO_BYTES <= MAX_VIDEO_BYTES)) || {
  rm -f "$VIDEO_PATH"
  fail "The downloaded video of job $JOB_ID is larger than the $MAX_VIDEO_BYTES byte limit."
}
set_output video-path "$VIDEO_PATH"

write_summary "done"
echo "Video ready after $((SECONDS - started))s: $VIDEO_BYTES bytes at $VIDEO_PATH"
