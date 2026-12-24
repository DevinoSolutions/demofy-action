#!/usr/bin/env bash
# shellcheck disable=SC2016  # the checks are single-quoted on purpose: check() evals them later.
# Runs scripts/demofy.sh against tests/mock_api.py for each scenario and checks exit code,
# outputs, the error sentence and that the key never reaches the log.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PYTHON="${PYTHON:-python3}"
PORT="${MOCK_PORT:-18765}"
TMP="$(mktemp -d)"
"$PYTHON" "$ROOT/tests/mock_api.py" "$PORT" "$TMP" >"$TMP/mock.log" 2>&1 &
MOCK_PID=$!
trap 'kill "$MOCK_PID" 2>/dev/null || true; rm -rf "$TMP"' EXIT

for _ in $(seq 1 50); do
  curl -s --max-time 2 -o /dev/null "http://127.0.0.1:$PORT/files/ping" && break
  sleep 0.2
done

PASS=0
FAILED=0

# run_case NAME KEY EXPECTED_EXIT [VAR=value ...] -> leaves $OUT and $LOG for the checks.
run_case() {
  local name="$1" key="$2" expected="$3"
  shift 3
  OUT="$TMP/$name.out"
  LOG="$TMP/$name.log"
  : >"$OUT"
  local status=0
  # SYSTEMROOT keeps sockets working when this suite runs under Git Bash on Windows.
  env -i PATH="$PATH" HOME="${HOME:-/tmp}" SYSTEMROOT="${SYSTEMROOT:-}" \
    GITHUB_OUTPUT="$OUT" GITHUB_STEP_SUMMARY="$TMP/$name.md" RUNNER_TEMP="$TMP" \
    DEMOFY_API_KEY="$key" INPUT_URL="https://example.com" INPUT_PROMPT="Show the home page" \
    INPUT_BASE_URL="http://127.0.0.1:$PORT" INPUT_WAIT=true INPUT_TIMEOUT_MINUTES=5 \
    DEMOFY_POLL_INITIAL=1 DEMOFY_POLL_MAX=1 "$@" \
    bash "$ROOT/scripts/demofy.sh" >"$LOG" 2>&1 || status=$?
  CASE="$name"
  check "exit code $expected" "[[ $status == $expected ]]"
  # The runner hides the ::add-mask:: line; every other line must not carry the key.
  check "key not printed" "! grep -v '^::add-mask::' '$LOG' | grep -q -- '$key'"
}

check() {
  if eval "$2"; then
    PASS=$((PASS + 1))
  else
    FAILED=$((FAILED + 1))
    echo "FAIL [$CASE] $1"
    sed 's/^/    /' "$LOG"
  fi
}

output() { grep "^$1=" "$OUT" | tail -n1 | cut -d= -f2-; }

run_case success dmf_success 0 INPUT_QUALITY="" INPUT_PACING=unhurried INPUT_LOOK='{"backdrop":"beam"}'
check "job-id" '[[ $(output job-id) == job-success ]]'
check "status done" '[[ $(output status) == done ]]'
check "video-url" '[[ $(output video-url) == http://127.0.0.1:$PORT/files/job-success.mp4 ]]'
check "share-url" '[[ $(output share-url) == http://127.0.0.1:$PORT/s/abc ]]'
check "page-url" '[[ $(output page-url) == http://127.0.0.1:$PORT/jobs/job-success ]]'
check "mp4 downloaded as demofy-<job-id>.mp4" '[[ -s $(output video-path) && $(output video-path) == */demofy-job-success.mp4 ]]'
check "summary links the video" 'grep -q "Download the MP4" "$TMP/success.md"'
check "body has pacing and look, drops empty quality" \
  'jq -e ".pacing == \"unhurried\" and .look.backdrop == \"beam\" and (has(\"quality\") | not) and .url == \"https://example.com\"" "$TMP/success.json" >/dev/null'

run_case named dmf_success 0 INPUT_ARTIFACT_NAME=release-demo.mp4 INPUT_TIMEOUT_MINUTES=08
check "artifact-name sets the file name" '[[ $(output video-path) == */release-demo.mp4 ]]'

run_case failed dmf_fail 1
check "status failed" '[[ $(output status) == failed ]]'
check "error-code" '[[ $(output error-code) == page_not_found ]]'
check "API sentence shown" 'grep -q "page not found screen" "$LOG"'

run_case timeout dmf_stuck 1 DEMOFY_TIMEOUT_SECONDS=3
check "timeout message" 'grep -q "Timed out after 3 s" "$LOG"'
check "status capturing" '[[ $(output status) == capturing ]]'

run_case unauthorized dmf_bad 1
check "401 sentence" 'grep -q "refused the API key (401) while creating the job: This API key is not valid." "$LOG"'
check "no job-id" '[[ -z $(output job-id) ]]'

run_case forbidden dmf_scope 1
check "403 sentence" 'grep -q "(403) while creating the job: This key cannot do this" "$LOG"'

run_case invalid dmf_invalid 1 INPUT_QUALITY=best
check "400 issues listed" 'grep -q "HTTP 400 while creating the job: invalid request (quality: Invalid enum value)" "$LOG"'

run_case upgrade dmf_pro 1 INPUT_QUALITY=high
check "402 sentence" 'grep -q "paid Demofy plan (402).*High quality is a Pro feature." "$LOG"'

run_case quota dmf_quota 1
check "429 sentence with Retry-After" 'grep -q "(429, retry after 3600s).*today.s 3 demos" "$LOG"'

run_case signin dmf_signin 1
check "sign-in URL shown" 'grep -q "job-signin#sign-in" "$LOG"'

run_case flaky dmf_flaky 0
check "recovered to done" '[[ $(output status) == done ]]'

run_case nowait dmf_success 0 INPUT_WAIT=false
check "created only" '[[ $(output status) == queued && -z $(output video-path) ]]'

run_case not-a-key not_a_demofy_key 1
check "non-dmf key refused locally" 'grep -q "not a Demofy API key" "$LOG"'

run_case bad-look dmf_success 1 INPUT_LOOK='[1]'
check "look must be an object" 'grep -q "look must be a JSON object" "$LOG"'

# ── Hostile API responses and unsafe endpoints ───────────────────────────────────────────────
# The forged line would be read by the runner as an output of the step.
forged() { grep -q '^video-path=/etc/forged' "$OUT"; }

run_case evilcreate dmf_evilcreate 1
check "newline in the created status refused" 'grep -q "unexpected job status" "$LOG"'
check "no forged output line (create)" '! forged'

run_case evilpoll dmf_evilpoll 1 DEMOFY_TIMEOUT_SECONDS=3
check "newline in a polled status refused" 'grep -q "unexpected job status" "$LOG"'
check "no forged output line (poll)" '! forged'

run_case evilerror dmf_evilerror 1
check "newline in errorCode refused" 'grep -q "unexpected error code" "$LOG"'
check "no forged output line (errorCode)" '! forged'

# The links that are only reported never fail the step; they are written as one safe line.
run_case evilshare dmf_evilshare 0
check "newline in shareUrl does not fail the step" '[[ $(output status) == done && -s $(output video-path) ]]'
check "no forged output line (shareUrl)" '! forged'
check "the share-url output is one encoded line" '[[ $(output share-url) == */s/abc%0Avideo-path=/etc/forged ]]'
check "a warning says the link was encoded" 'grep -q "::warning title=Demofy::The SHARE_URL" "$LOG"'
check "exactly one share-url line in the outputs" '[[ $(grep -c "^share-url" "$OUT") == 1 && $(wc -l <"$OUT") == $(grep -c "=" "$OUT") ]]'

run_case evilvideo dmf_evilvideo 0
check "CR LF in the video url does not fail the step" '[[ $(output status) == done && -s $(output video-path) ]]'
check "no forged output line (video url)" '! forged'
check "the video-url output is one encoded line" '[[ $(output video-url) == */job-evilvideo.mp4%0*video-path=/etc/forged ]]'
check "the summary shows the encoded link on one line" 'grep -q "job-evilvideo.mp4%0.*video-path=/etc/forged" "$TMP/evilvideo.md"'

run_case dollarshare dmf_dollarshare 0
check "shell metacharacters in shareUrl do not fail the step" '[[ $(output status) == done ]]'
check "the share-url output is the encoded text" '[[ $(output share-url) == */s/%24%28touch%24%7BIFS%7Dpwned%29 ]]'
check "nothing was executed" '[[ ! -e pwned && ! -e "$TMP/pwned" ]]'

# A real signed storage URL can contain ! ' ( ) *: it downloads, and the links are reported.
run_case punctuated dmf_punctuated 0
check "download with ! ' ( ) * in the URL works" '[[ -s $(output video-path) ]]'
check "video-url has the characters encoded" '[[ $(output video-url) == */job-punctuated.mp4?sig=a%21b%27c%28d%29e%2Af ]]'
check "share-url has the characters encoded" '[[ $(output share-url) == */s/a%21b%27c%28d%29e%2Af ]]'
check "no warning for those characters alone" '! grep -q "::warning title=Demofy::The" "$LOG"'

# The download URL is only handed to curl, but a line break or a space cannot be a URL: refused, after the outputs are set.
run_case evildownload dmf_evildownload 1
check "CR LF in the download URL refused" 'grep -q "download link that is not an https URL" "$LOG"'
check "no forged output line (download url)" '! forged'
check "the job outputs were still set" '[[ $(output status) == done && -z $(output video-path) ]]'

run_case spacedownload dmf_spacedownload 1
check "a space in the download URL refused" 'grep -q "download link that is not an https URL" "$LOG"'

run_case traversal dmf_traversal 1
check "path segments in the job id refused" 'grep -q "unexpected job id" "$LOG"'
check "no job-id output" '[[ -z $(output job-id) ]]'
check "nothing written outside the job directory" '[[ ! -e "$TMP/escape.mp4" && ! -e "$TMP/../escape.mp4" ]]'

printf 'not a video\n' >"$TMP/secret.txt"
run_case fileurl dmf_fileurl 1
check "file:// download URL refused" 'grep -q "download link that is not an https URL" "$LOG"'
check "the local file was not copied" '[[ -z $(output video-path) && ! -e "$TMP/demofy-job-fileurl/demofy-job-fileurl.mp4" ]]'

run_case oversize dmf_success 1 DEMOFY_MAX_VIDEO_BYTES=100
check "a video over the size limit is refused" 'grep -q "Could not download the video" "$LOG"'
check "no video-path for an oversize video" '[[ -z $(output video-path) ]]'

# The size limit is an input (1 GiB by default).
run_case maxbytes-small dmf_success 1 INPUT_MAX_VIDEO_BYTES=100
check "max-video-bytes below the video size refuses it" 'grep -q "Could not download the video" "$LOG"'
run_case maxbytes-large dmf_success 0 INPUT_MAX_VIDEO_BYTES=5000
check "max-video-bytes above the video size downloads it" '[[ -s $(output video-path) ]]'
for bad_max in abc 0 -5 1.5; do
  run_case "maxbytes-bad-$bad_max" dmf_success 1 INPUT_MAX_VIDEO_BYTES="$bad_max"
  check "max-video-bytes '$bad_max' refused before any request" 'grep -q "max-video-bytes must" "$LOG" && [[ -z $(output job-id) ]]'
done

for bad_url in http://example.invalid ftp://example.invalid file:///etc/passwd \
  https://app.demofy.io@example.invalid http://127.0.0.1.example.invalid "https://exa mple.invalid"; do
  run_case "base-url-$(printf '%s' "$bad_url" | tr -c 'A-Za-z0-9' '_')" dmf_success 1 INPUT_BASE_URL="$bad_url"
  check "base-url '$bad_url' refused before any request" 'grep -q "base-url must" "$LOG" && [[ -z $(output job-id) ]]'
done

# curl is wrapped to record its flags; the wrapper then runs the real curl.
mkdir -p "$TMP/bin"
cat >"$TMP/bin/curl" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CURL_LOG"
exec "$REAL_CURL" "$@"
EOS
chmod +x "$TMP/bin/curl"
REAL_CURL="$(command -v curl)"

: >"$TMP/curl-https.log"
run_case https-flags dmf_success 1 INPUT_BASE_URL=https://127.0.0.1:9 PATH="$TMP/bin:$PATH" \
  CURL_LOG="$TMP/curl-https.log" REAL_CURL="$REAL_CURL"
check "https base-url: API calls allow only https" \
  'grep -q -- "--proto =https --proto-redir =https" "$TMP/curl-https.log"'

: >"$TMP/curl-dl.log"
run_case download-flags dmf_success 0 PATH="$TMP/bin:$PATH" CURL_LOG="$TMP/curl-dl.log" REAL_CURL="$REAL_CURL"
check "the download is size and time limited" \
  'grep -- "files/job-success.mp4" "$TMP/curl-dl.log" | grep -q -- "--max-filesize" && grep -- "files/job-success.mp4" "$TMP/curl-dl.log" | grep -q -- "--max-time"'
check "the download restricts protocols" \
  'grep -- "files/job-success.mp4" "$TMP/curl-dl.log" | grep -q -- "--proto =http,https --proto-redir =http,https"'
check "the download carries no Authorization header" \
  '! grep -- "files/job-success.mp4" "$TMP/curl-dl.log" | grep -qi -- "authorization\|auth-header"'

echo "$PASS checks passed, $FAILED failed"
((FAILED == 0))
