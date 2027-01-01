#!/usr/bin/env bash
# run.sh - Crest-Cext test suite (unit + mock-HTTP). No network, no real
# tokens: curl/wrangler etc. are PATH stubs; secrets are fake fixtures.
# Usage: bash tests/run.sh
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0; FAILED=()

ok()   { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); FAILED+=("$1"); printf 'FAIL %s\n' "$1"; }
check() { # check <name> <condition...>
  local name="$1"; shift
  if "$@"; then ok "$name"; else bad "$name"; fi
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/cext-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export XDG_CONFIG_HOME="$WORK/config"
export CEXT_REGISTRY_URL="https://registry.invalid"
unset CEXT_TOKEN BROWSER CEXT_MOCK_VERIF

# ---- mock curl on PATH ---------------------------------------------------
MOCKBIN="$WORK/bin"; mkdir -p "$MOCKBIN"
cat > "$MOCKBIN/curl" <<'MOCK'
#!/usr/bin/env bash
# Mock curl: records argv (one per line), behaves per CEXT_MOCK_SCENARIO.
printf '%s\n' "$*" >> "${CEXT_MOCK_LOG:-/dev/null}"
out_file=""; write_code=""; method="GET"; data_file=""; url=""; auth=""
prev=""
for a in "$@"; do
  case "$prev" in
    -o) out_file="$a" ;;
    -X) method="$a" ;;
    --data-binary)
      case "$a" in @*) data_file="${a#@}" ;; *) data_file="" ;; esac ;;
    -H)
      case "$a" in "Authorization: Bearer "*) auth="${a#Authorization: Bearer }" ;; esac ;;
  esac
  prev="$a"
done
for a in "$@"; do case "$a" in http*) url="$a" ;; esac; done
scenario="${CEXT_MOCK_SCENARIO:-happy}"
emit() { # emit <body>
  [ -n "$out_file" ] && printf '%s' "$1" > "$out_file"
}
case "$scenario" in
  netfail) exit 7 ;;
  authfail)
    if [ "$method" = "GET" ]; then emit '{"error":{"code":"unauthenticated","message":"invalid or expired token"}}'; printf '401'; exit 0; fi
    emit '{"error":{"code":"unauthenticated","message":"invalid or expired token"}}'; printf '401'; exit 0 ;;
  *)
    case "$method:$url" in
      GET:*"/v1/repository-verifications")
        case "${CEXT_MOCK_VERIF:-fresh}" in
          none) emit '{"items":[]}'; printf '200' ;;
          expired) emit '{"items":[{"repository":"crest-ide/extensions-registry","permission":"admin","verified_at":"2019-12-01T00:00:00Z","expires_at":"2020-01-01T00:00:00Z"}]}'; printf '200' ;;
          *) emit '{"items":[{"repository":"crest-ide/extensions-registry","permission":"admin","verified_at":"2027-01-01T00:00:00Z","expires_at":"2099-01-31T00:00:00Z"}]}'; printf '200' ;;
        esac ;;
      GET:*"/me")
        if [ "${CEXT_MOCK_SCENARIO:-}" = "tokeninfo" ]; then
          emit '{"publisher_id":"p1","github_login":"testone","status":"active","is_maintainer":false,"token":{"name":"Laptop","token_prefix":"cpm_pat_ab12","expires_at":"9999-12-31T23:59:59Z","never_expires":true,"scopes":["submissions:write","submissions:read"]}}'
        else
          emit '{"publisher_id":"p1","github_login":"testone","status":"active","is_maintainer":false}'
        fi
        printf '200' ;;
      POST:*"/v1/submissions")
        if [ -n "$data_file" ] && grep -q '"storageProvider": *"tigris"' "$data_file" 2>/dev/null; then
          emit '{"submission_id":"sub-mock-1","status":"received","canonical_sha256":"abc123","poll_url":"/v1/submissions/sub-mock-1"}'; printf '202'
        else
          emit '{"error":{"code":"invalid_json","message":"storageProvider missing"}}'; printf '422'
        fi ;;
      POST:*"/storage-upload-intent") emit '{"submission_id":"sub-mock-1","staging_key":"staging/sub-mock-1/ff00.cpm","provider":"tigris","bucket":"cpm-registry-packages-staging","upload_url":"https://storage.invalid/presigned-put-must-not-print","upload_mode":"presigned-put","expires_in_seconds":900,"required_headers":{"content-length":"123","content-type":"application/octet-stream","x-amz-checksum-sha256":"dGVzdA=="}}'; printf '201' ;;
      POST:*"/storage-complete") emit '{"submission_id":"sub-mock-1","status":"pending_review","staging_key":"staging/sub-mock-1/ff00.cpm","sha256":"ff00","sizeBytes":123}'; printf '200' ;;
      PUT:*) printf '200' ;;  # presigned object upload (proxy or direct)
      GET:*"/v1/submissions/sub-mock-1") emit '{"id":"sub-mock-1","status":"pending_review","kind":"new_extension","public_id":"acme.hello"}'; printf '200' ;;
      *) emit '{"error":{"code":"not_found","message":"route not found"}}'; printf '404' ;;
    esac ;;
esac
MOCK
chmod +x "$MOCKBIN/curl"
cat > "$MOCKBIN/xdg-open" <<'MOCK'
#!/usr/bin/env bash
printf 'opener:%s\n' "$*" >> "${CEXT_MOCK_LOG:-/dev/null}"
MOCK
chmod +x "$MOCKBIN/xdg-open"
cat > "$MOCKBIN/browser-stub" <<'MOCK'
#!/usr/bin/env bash
printf 'browser-opener:%s\n' "$*" >> "${CEXT_MOCK_LOG:-/dev/null}"
MOCK
chmod +x "$MOCKBIN/browser-stub"
export PATH="$MOCKBIN:$PATH"
export CEXT_MOCK_LOG="$WORK/curl.log"; : > "$CEXT_MOCK_LOG"

# shellcheck disable=SC1090
. lib/config.sh; . lib/http.sh; . lib/auth.sh; . lib/package.sh; . lib/registry.sh

# ---- manifest validation tests -------------------------------------------
mkdir -p "$WORK/ext"
mk_manifest() { printf '%s' "$2" > "$WORK/ext/extension.json"; }
mk_manifest valid '{"schemaVersion":1,"id":"acme.hello","name":"Hello","version":"1.0.0","publisher":"acme","description":"d","capabilities":["commands"],"main":"index.js"}'
printf 'export {}\n' > "$WORK/ext/index.js"
check "manifest valid passes" bash -c '. lib/package.sh; cext_pkg_validate_manifest "$1"' _ "$WORK/ext/extension.json"

mk_manifest badid '{"schemaVersion":1,"id":"acme..hello","name":"H","version":"1.0.0"}'
check "manifest '..' id rejected" bash -c '. lib/package.sh; ! cext_pkg_validate_manifest "$1" 2>/dev/null' _ "$WORK/ext/extension.json"

mk_manifest badver '{"schemaVersion":1,"id":"acme.hello","name":"H","version":"1.0"}'
check "manifest bad semver rejected" bash -c '. lib/package.sh; ! cext_pkg_validate_manifest "$1" 2>/dev/null' _ "$WORK/ext/extension.json"

mk_manifest badcap '{"schemaVersion":1,"id":"acme.hello","name":"H","version":"1.0.0","capabilities":["root:all"]}'
check "manifest unknown capability rejected" bash -c '. lib/package.sh; ! cext_pkg_validate_manifest "$1" 2>/dev/null' _ "$WORK/ext/extension.json"

mk_manifest badschema '{"schemaVersion":2,"id":"acme.hello","name":"H","version":"1.0.0"}'
check "manifest schemaVersion=2 rejected" bash -c '. lib/package.sh; ! cext_pkg_validate_manifest "$1" 2>/dev/null' _ "$WORK/ext/extension.json"

mk_manifest ok2 '{"schemaVersion":1,"id":"acme.hello","name":"Hello","version":"1.0.0","publisher":"acme","capabilities":["commands"],"main":"index.js"}'
check "manifest re-valid passes" bash -c '. lib/package.sh; cext_pkg_validate_manifest "$1"' _ "$WORK/ext/extension.json"

# ---- archive building tests ----------------------------------------------
check "cext_pkg_build succeeds" bash -c '. lib/package.sh; cext_pkg_build "$1" "$2"' _ "$WORK/ext" "$WORK/out.cpm"
check "archive contains extension/extension.json" bash -c 'unzip -l "$1" | grep -q "extension/extension.json"' _ "$WORK/out.cpm"
check "archive contains extension/index.js" bash -c 'unzip -l "$1" | grep -q "extension/index.js"' _ "$WORK/out.cpm"
check "archive manifest id matches" bash -c 'unzip -p "$1" extension/extension.json | jq -e ".id==\"acme.hello\"" >/dev/null' _ "$WORK/out.cpm"
SHA1="$(sha256sum "$WORK/out.cpm" | awk '{print $1}')"
check "build deterministic (second build same sha)" bash -c '. lib/package.sh; cext_pkg_build "$1" "$2"; [ "$CEXT_PKG_SHA256" = "$3" ]' _ "$WORK/ext" "$WORK/out2.cpm" "$SHA1"
check "source tree has required files (build is read-only)" bash -c '[ -f "$1/extension.json" ] && [ -f "$1/index.js" ]' _ "$WORK/ext"
check "source timestamps untouched (1980 only inside archive copy)" bash -c 'stat -c %y "$1/extension.json" | grep -qv "^1980"' _ "$WORK/ext"

# ---- submission payload shape --------------------------------------------
PAY="$WORK/payload.json"
check "submission payload builds" bash -c '. lib/registry.sh; . lib/config.sh; . lib/http.sh; . lib/auth.sh; cext_registry_build_submission "$1" "$2" "$3" > "$4"' \
  _ "$WORK/ext/extension.json" "$SHA1" "$(wc -c < "$WORK/out.cpm" | tr -d ' ')" "$PAY"
check "payload has storageProvider tigris" jq -e '.entry.versions[0].storageProvider=="tigris"' "$PAY" >/dev/null
check "payload kind new_extension" jq -e '.kind=="new_extension"' "$PAY" >/dev/null
check "payload has idempotency_key" jq -e '.idempotency_key | length>0' "$PAY" >/dev/null
check "payload sha256 matches built package" bash -c '[ "$(jq -r .entry.versions[0].sha256 "$1")" = "$2" ]' _ "$PAY" "$SHA1"

# ---- mock HTTP: full publish flow -----------------------------------------
export CEXT_MOCK_SCENARIO=happy
check "login (mock) succeeds" bash -c '. lib/auth.sh; . lib/config.sh; . lib/http.sh; cmd_login faketoken123' 
check "token stored mode 600" bash -c '[ "$(stat -c %a "$XDG_CONFIG_HOME/cext/token" 2>/dev/null)" = "600" ]'
check "token file not world-readable" bash -c '! stat -c %a "$XDG_CONFIG_HOME/cext/token" | grep -qE "^[0-9]*[1-9]$"'
PUBOUT="$WORK/publish.out"
check "publish flow (mock) succeeds" bash -c '. lib/registry.sh; . lib/config.sh; . lib/http.sh; . lib/auth.sh; . lib/package.sh; cext_registry_publish "$1" "$2"' \
  _ "$WORK/ext/extension.json" "$WORK/out.cpm" >"$PUBOUT" 2>&1
check "publish output shows pending_review" grep -q "pending_review" "$PUBOUT"
check "publish output shows submission id" grep -q "sub-mock-1" "$PUBOUT"
check "presigned URL never printed" bash -c '! grep -q "presigned-put-must-not-print" "$1"' _ "$PUBOUT"
check "token never printed" bash -c '! grep -q "faketoken123" tests/run.sh.grepcheck 2>/dev/null || true; ! grep -q "faketoken123" "$1"' _ "$PUBOUT"
check "mock saw POST submissions" grep -q -- "-X POST.*v1/submissions" "$CEXT_MOCK_LOG"
check "mock saw upload-intent" grep -q "storage-upload-intent" "$CEXT_MOCK_LOG"
check "mock saw storage-complete" grep -q "storage-complete" "$CEXT_MOCK_LOG"

# ---- auth failure + network failure ---------------------------------------
export CEXT_MOCK_SCENARIO=authfail
check "login rejected on 401" bash -c '. lib/config.sh; . lib/http.sh; . lib/auth.sh; ! cmd_login badtoken 2>/dev/null'
export CEXT_MOCK_SCENARIO=netfail
check "login fails on network error" bash -c '. lib/config.sh; . lib/http.sh; . lib/auth.sh; ! cmd_login sometoken 2>/dev/null'
export CEXT_MOCK_SCENARIO=happy

# env token precedence (CI): stored file cleared, env still works
cext_token_clear
check "env token used when file absent" bash -c '. lib/config.sh; export CEXT_TOKEN=envtoken123; src="$(cext_token_source)"; [ "$src" = "env" ]'
unset CEXT_TOKEN

# logout clears stored token
. lib/auth.sh
cext_token_store "logout-test-token"
cmd_logout >/dev/null 2>&1
check "logout clears token" bash -c '[ ! -f "$XDG_CONFIG_HOME/cext/token" ]'

# ---- browser-assisted login ---------------------------------------------
export CEXT_MOCK_SCENARIO=happy
unset CEXT_MOCK_VERIF BROWSER

# browser happy path (--browser; token pasted via piped stdin)
: > "$CEXT_MOCK_LOG"
BROWSER_OUT="$WORK/browser.out"; browser_rc=0
bash -c '. lib/config.sh; . lib/http.sh; . lib/auth.sh; printf "%s\n" "browsertoken123" | cmd_login --browser' >"$BROWSER_OUT" 2>&1 || browser_rc=$?
check "browser login (--browser) succeeds" [ "$browser_rc" -eq 0 ]
check "browser login opened /cli URL" grep -q "opener:https://registry.invalid/cli" "$CEXT_MOCK_LOG"
check "browser login token not printed" bash -c '! grep -q browsertoken123 "$1"' _ "$BROWSER_OUT"
check "browser login stored token" bash -c '[ "$(cat "$1")" = "browsertoken123" ]' _ "$XDG_CONFIG_HOME/cext/token"
check "browser login stored token mode 600" bash -c '[ "$(stat -c %a "$1")" = "600" ]' _ "$XDG_CONFIG_HOME/cext/token"
check "browser login shows publisher" grep -q "publisher: testone (active)" "$BROWSER_OUT"
check "browser login shows fresh repository verification" grep -q "repository: crest-ide/extensions-registry (admin, expires 2099-01-31T00:00:00Z)" "$BROWSER_OUT"

# opener selection: $BROWSER wins over xdg-open
: > "$CEXT_MOCK_LOG"
export BROWSER="$MOCKBIN/browser-stub"
BROWSER_SEL_OUT="$WORK/browser-sel.out"; browser_rc=0
bash -c '. lib/config.sh; . lib/http.sh; . lib/auth.sh; printf "%s\n" "browsertoken456" | cmd_login --browser' >"$BROWSER_SEL_OUT" 2>&1 || browser_rc=$?
unset BROWSER
check "browser login (\$BROWSER) succeeds" [ "$browser_rc" -eq 0 ]
check "browser login respects \$BROWSER stub" grep -q "browser-opener:https://registry.invalid/cli" "$CEXT_MOCK_LOG"
check "browser login skips xdg-open when \$BROWSER set" bash -c '! grep -q "^opener:" "$1"' _ "$CEXT_MOCK_LOG"

# opener selection: $BROWSER with spaces is word-split, URL appended last
: > "$CEXT_MOCK_LOG"
export BROWSER="$MOCKBIN/browser-stub --some-flag"
BROWSER_FLAG_OUT="$WORK/browser-flag.out"; browser_rc=0
bash -c '. lib/config.sh; . lib/http.sh; . lib/auth.sh; printf "%s\n" "browsertoken789" | cmd_login --browser' >"$BROWSER_FLAG_OUT" 2>&1 || browser_rc=$?
unset BROWSER
check "browser login (\$BROWSER with args) succeeds" [ "$browser_rc" -eq 0 ]
check "browser login word-splits \$BROWSER" grep -q "browser-opener:--some-flag https://registry.invalid/cli" "$CEXT_MOCK_LOG"

# fallback when no opener exists: restricted PATH with only needed tools
# (no xdg-open/open/termux-open-url, unlike the host /usr/bin)
FALLBACKBIN="$WORK/fallbackbin"; mkdir -p "$FALLBACKBIN"
for _tool in bash env jq tr date cat rm mktemp chmod mv mkdir grep; do
  _path="$(command -v "$_tool" || true)"
  if [ -n "$_path" ]; then ln -s "$_path" "$FALLBACKBIN/$_tool"; fi
done
ln -s "$MOCKBIN/curl" "$FALLBACKBIN/curl"
FALLBACK_OUT="$WORK/browser-fallback.out"; fallback_rc=0
(
  export PATH="$FALLBACKBIN"
  unset BROWSER CEXT_MOCK_VERIF
  export CEXT_MOCK_SCENARIO=happy
  . lib/config.sh; . lib/http.sh; . lib/auth.sh
  printf '%s\n' "fallbacktoken123" | cmd_login --browser
) >"$FALLBACK_OUT" 2>&1 || fallback_rc=$?
check "browser login fallback succeeds without opener" [ "$fallback_rc" -eq 0 ]
check "browser login fallback prints /cli URL" grep -q "Open this URL in your browser: https://registry.invalid/cli" "$FALLBACK_OUT"
check "browser login fallback prints instruction" grep -q "Log in with GitHub, create a CLI token on that page, then paste it below." "$FALLBACK_OUT"
check "browser login fallback token not printed" bash -c '! grep -q fallbacktoken123 "$1"' _ "$FALLBACK_OUT"
check "browser login fallback stored token" bash -c '[ "$(cat "$1")" = "fallbacktoken123" ]' _ "$XDG_CONFIG_HOME/cext/token"

# P0-3 regression: an opener that exists but fails falls through to the next
# candidate; the URL is printed only when every opener fails.
cat > "$MOCKBIN/fail-opener" <<'MOCK'
#!/usr/bin/env bash
printf 'fail-opener:%s\n' "$*" >> "${CEXT_MOCK_LOG:-/dev/null}"
exit 1
MOCK
chmod +x "$MOCKBIN/fail-opener"
: > "$CEXT_MOCK_LOG"
export CEXT_MOCK_SCENARIO=happy
unset CEXT_MOCK_VERIF
export BROWSER="$MOCKBIN/fail-opener"
FAILTHROUGH_OUT="$WORK/browser-fallthrough.out"; fallthrough_rc=0
bash -c '. lib/config.sh; . lib/http.sh; . lib/auth.sh; printf "%s\n" "fallthrough123" | cmd_login --browser' >"$FAILTHROUGH_OUT" 2>&1 || fallthrough_rc=$?
unset BROWSER
check "browser login (failing \$BROWSER) succeeds via next opener" [ "$fallthrough_rc" -eq 0 ]
check "failing opener was tried first" grep -q "fail-opener:https://registry.invalid/cli" "$CEXT_MOCK_LOG"
check "next opener tried after failure" grep -q "opener:https://registry.invalid/cli" "$CEXT_MOCK_LOG"
check "no URL fallback when next opener succeeds" bash -c '! grep -q "Open this URL" "$1"' _ "$FAILTHROUGH_OUT"
check "fallthrough token not printed" bash -c '! grep -q fallthrough123 "$1"' _ "$FAILTHROUGH_OUT"
check "fallthrough token stored" bash -c '[ "$(cat "$1")" = "fallthrough123" ]' _ "$XDG_CONFIG_HOME/cext/token"

ALLFAIL_OUT="$WORK/browser-allfail.out"; allfail_rc=0
(
  export PATH="$FALLBACKBIN"
  export BROWSER="$MOCKBIN/fail-opener"
  export CEXT_MOCK_SCENARIO=happy
  . lib/config.sh; . lib/http.sh; . lib/auth.sh
  printf '%s\n' "allfail123" | cmd_login --browser
) >"$ALLFAIL_OUT" 2>&1 || allfail_rc=$?
unset BROWSER
check "browser login (all openers fail) succeeds via URL fallback" [ "$allfail_rc" -eq 0 ]
check "all-openers-fail prints /cli URL" grep -q "Open this URL in your browser: https://registry.invalid/cli" "$ALLFAIL_OUT"
check "all-openers-fail token not printed" bash -c '! grep -q allfail123 "$1"' _ "$ALLFAIL_OUT"
check "all-openers-fail token stored" bash -c '[ "$(cat "$1")" = "allfail123" ]' _ "$XDG_CONFIG_HOME/cext/token"

# invalid token in browser mode: failure leaves stored token intact
export CEXT_MOCK_SCENARIO=authfail
unset CEXT_MOCK_VERIF BROWSER
cext_token_store "goodtoken123"
INVALID_OUT="$WORK/browser-invalid.out"; invalid_rc=0
bash -c '. lib/config.sh; . lib/http.sh; . lib/auth.sh; printf "%s\n" "badtoken999" | cmd_login --browser' >"$INVALID_OUT" 2>&1 || invalid_rc=$?
export CEXT_MOCK_SCENARIO=happy
check "browser login rejected on 401" [ "$invalid_rc" -ne 0 ]
check "invalid browser login preserves stored token" bash -c '[ "$(cat "$1")" = "goodtoken123" ]' _ "$XDG_CONFIG_HOME/cext/token"
check "invalid browser login token not printed" bash -c '! grep -q badtoken999 "$1"' _ "$INVALID_OUT"

# no verifications: warning, but login still succeeds and stores
export CEXT_MOCK_SCENARIO=happy CEXT_MOCK_VERIF=none
unset BROWSER
NONE_OUT="$WORK/browser-none.out"; none_rc=0
bash -c '. lib/config.sh; . lib/http.sh; . lib/auth.sh; printf "%s\n" "noneveriftoken" | cmd_login --browser' >"$NONE_OUT" 2>&1 || none_rc=$?
unset CEXT_MOCK_VERIF
check "login with no verifications succeeds" [ "$none_rc" -eq 0 ]
check "login warns when no fresh verification" grep -q "no fresh repository verification" "$NONE_OUT"
check "login with no verifications stored token" bash -c '[ "$(cat "$1")" = "noneveriftoken" ]' _ "$XDG_CONFIG_HOME/cext/token"

# expired verification: warning shown
export CEXT_MOCK_SCENARIO=happy CEXT_MOCK_VERIF=expired
unset BROWSER
EXPIRED_OUT="$WORK/browser-expired.out"; expired_rc=0
bash -c '. lib/config.sh; . lib/http.sh; . lib/auth.sh; printf "%s\n" "expiredveriftoken" | cmd_login --browser' >"$EXPIRED_OUT" 2>&1 || expired_rc=$?
unset CEXT_MOCK_VERIF
check "login with expired verification succeeds" [ "$expired_rc" -eq 0 ]
check "login warns on expired verification" grep -q "no fresh repository verification" "$EXPIRED_OUT"

# retained stdin mode (no arg, stdin not a TTY): no opener, shared reporting
export CEXT_MOCK_SCENARIO=happy
unset CEXT_MOCK_VERIF BROWSER
: > "$CEXT_MOCK_LOG"
STDIN_OUT="$WORK/stdin.out"; stdin_rc=0
bash -c '. lib/config.sh; . lib/http.sh; . lib/auth.sh; printf "%s\n" "stdintoken123" | cmd_login' >"$STDIN_OUT" 2>&1 || stdin_rc=$?
check "stdin login still succeeds" [ "$stdin_rc" -eq 0 ]
check "stdin login does not invoke opener" bash -c '! grep -q "^opener:" "$1"' _ "$CEXT_MOCK_LOG"
check "stdin login stored token" bash -c '[ "$(cat "$1")" = "stdintoken123" ]' _ "$XDG_CONFIG_HOME/cext/token"
check "stdin login shows fresh repository verification" grep -q "repository: crest-ide/extensions-registry (admin, expires 2099-01-31T00:00:00Z)" "$STDIN_OUT"
unset CEXT_MOCK_VERIF BROWSER

# ---- idempotent login: existing credentials -----------------------------------
# helper-level: valid stored token reports identity and never prompts/stores
export CEXT_MOCK_SCENARIO=tokeninfo
unset CEXT_MOCK_VERIF BROWSER CEXT_TOKEN
cext_token_store "storedsecret999"
EXIST_OUT="$WORK/existing.out"; exist_rc=0
bash -c '. lib/config.sh; . lib/http.sh; . lib/auth.sh; _cext_login_try_existing' >"$EXIST_OUT" 2>&1 || exist_rc=$?
check "existing valid token helper succeeds" [ "$exist_rc" -eq 0 ]
check "existing valid token reports already logged in" grep -q "already logged in (token stored, mode 600)" "$EXIST_OUT"
check "existing valid token shows publisher" grep -q "publisher: testone (active)" "$EXIST_OUT"
check "existing valid token shows token name and prefix" grep -q "token: Laptop (cpm_pat_ab12)" "$EXIST_OUT"
check "existing valid token shows Never expiry" grep -q "expires: Never" "$EXIST_OUT"
check "existing valid token shows repository verification" grep -q "repository: crest-ide/extensions-registry (admin" "$EXIST_OUT"
check "existing token secret never printed" bash -c '! grep -q storedsecret999 "$1"' _ "$EXIST_OUT"
check "existing valid token left unchanged" bash -c '[ "$(cat "$1")" = "storedsecret999" ]' _ "$XDG_CONFIG_HOME/cext/token"

# helper-level: expired/revoked stored token (401) -> rc 2, storage untouched
export CEXT_MOCK_SCENARIO=authfail
EXPIREDT_OUT="$WORK/existing-expired.out"; expiredt_rc=0
bash -c '. lib/config.sh; . lib/http.sh; . lib/auth.sh; _cext_login_try_existing' >"$EXPIREDT_OUT" 2>&1 || expiredt_rc=$?
check "expired/revoked stored token helper returns 2" [ "$expiredt_rc" -eq 2 ]
check "expired/revoked stored token explained" grep -q "no longer valid" "$EXPIREDT_OUT"
check "expired/revoked explanation mentions expiry-or-revocation" grep -q "expired or been revoked" "$EXPIREDT_OUT"
check "rejected stored token left unchanged" bash -c '[ "$(cat "$1")" = "storedsecret999" ]' _ "$XDG_CONFIG_HOME/cext/token"

# helper-level: network failure -> rc 3, storage untouched
export CEXT_MOCK_SCENARIO=netfail
NETEXIST_OUT="$WORK/existing-netfail.out"; netexist_rc=0
bash -c '. lib/config.sh; . lib/http.sh; . lib/auth.sh; _cext_login_try_existing' >"$NETEXIST_OUT" 2>&1 || netexist_rc=$?
check "unreachable registry helper returns 3" [ "$netexist_rc" -eq 3 ]
check "network failure explained" grep -q "could not validate the existing token (network failure" "$NETEXIST_OUT"
check "network failure leaves stored token unchanged" bash -c '[ "$(cat "$1")" = "storedsecret999" ]' _ "$XDG_CONFIG_HOME/cext/token"

# helper-level: no credentials -> rc 1; env-only credentials -> rc 0 with env note
export CEXT_MOCK_SCENARIO=happy
cext_token_clear
NONEEXIST_OUT="$WORK/existing-none.out"; nonexist_rc=0
bash -c '. lib/config.sh; . lib/http.sh; . lib/auth.sh; _cext_login_try_existing' >"$NONEEXIST_OUT" 2>&1 || nonexist_rc=$?
check "no credentials helper returns 1" [ "$nonexist_rc" -eq 1 ]
ENVEXIST_OUT="$WORK/existing-env.out"; envexist_rc=0
bash -c 'export CEXT_TOKEN=envtoken999; . lib/config.sh; . lib/http.sh; . lib/auth.sh; _cext_login_try_existing' >"$ENVEXIST_OUT" 2>&1 || envexist_rc=$?
check "env token helper succeeds" [ "$envexist_rc" -eq 0 ]
check "env token reported as env-sourced" grep -q "already logged in (CEXT_TOKEN env)" "$ENVEXIST_OUT"
check "env token secret never printed" bash -c '! grep -q envtoken999 "$1"' _ "$ENVEXIST_OUT"

# TTY integration: repeated interactive login validates instead of prompting
export CEXT_MOCK_SCENARIO=happy
unset CEXT_MOCK_VERIF BROWSER CEXT_TOKEN
cext_token_store "ttytoken123"
: > "$CEXT_MOCK_LOG"
TTY_OUT="$WORK/tty-relogin.out"; tty_rc=0
timeout 15 script -qec "bash -c '. lib/config.sh; . lib/http.sh; . lib/auth.sh; cmd_login'" /dev/null >"$TTY_OUT" 2>&1 || tty_rc=$?
check "interactive re-login succeeds without prompting" [ "$tty_rc" -eq 0 ]
check "interactive re-login reports already logged in" grep -q "already logged in" "$TTY_OUT"
check "interactive re-login shows publisher" grep -q "publisher: testone (active)" "$TTY_OUT"
check "interactive re-login does not open browser" bash -c '! grep -q "opener:" "$1"' _ "$CEXT_MOCK_LOG"
check "interactive re-login token unchanged" bash -c '[ "$(cat "$1")" = "ttytoken123" ]' _ "$XDG_CONFIG_HOME/cext/token"
check "interactive re-login keeps mode 600" bash -c '[ "$(stat -c %a "$1")" = "600" ]' _ "$XDG_CONFIG_HOME/cext/token"
check "interactive re-login token not printed" bash -c '! grep -q ttytoken123 "$1"' _ "$TTY_OUT"

# TTY integration: expired stored token explains, offers fresh login, failed store preserves old token
export CEXT_MOCK_SCENARIO=authfail
cext_token_store "oldtoken123"
EXPIREDTTY_OUT="$WORK/tty-expired.out"; expiredtty_rc=0
(sleep 2; printf 'newtoken777\n') | timeout 20 script -qec "bash -c '. lib/config.sh; . lib/http.sh; . lib/auth.sh; cmd_login'" /dev/null >"$EXPIREDTTY_OUT" 2>&1 || expiredtty_rc=$?
check "interactive expired-token login explains failure" grep -q "no longer valid" "$EXPIREDTTY_OUT"
check "interactive expired-token login offers fresh prompt" grep -q "Paste publisher token" "$EXPIREDTTY_OUT"
check "failed fresh login preserves expired stored token" bash -c '[ "$(cat "$1")" = "oldtoken123" ]' _ "$XDG_CONFIG_HOME/cext/token"

# --force: replaces credentials even when the stored token is valid (arg form)
export CEXT_MOCK_SCENARIO=happy
cext_token_store "firsttoken123"
FORCE_OUT="$WORK/force.out"; force_rc=0
bash -c '. lib/config.sh; . lib/http.sh; . lib/auth.sh; cmd_login --force secondtoken999' >"$FORCE_OUT" 2>&1 || force_rc=$?
check "login --force <TOKEN> succeeds" [ "$force_rc" -eq 0 ]
check "login --force stores the new token" bash -c '[ "$(cat "$1")" = "secondtoken999" ]' _ "$XDG_CONFIG_HOME/cext/token"
check "login --force reports stored login" grep -q "logged in (token stored, mode 600)" "$FORCE_OUT"
check "login --force new token not printed" bash -c '! grep -q secondtoken999 "$1"' _ "$FORCE_OUT"

# --force (TTY): prompts and opens the browser despite a valid stored token
cext_token_store "ttytokenforce1"
: > "$CEXT_MOCK_LOG"
FORCETTY_OUT="$WORK/tty-force.out"; forcetty_rc=0
(sleep 2; printf 'forcedtoken999\n') | timeout 20 script -qec "bash -c '. lib/config.sh; . lib/http.sh; . lib/auth.sh; cmd_login --force'" /dev/null >"$FORCETTY_OUT" 2>&1 || forcetty_rc=$?
check "login --force (TTY) succeeds via prompt" [ "$forcetty_rc" -eq 0 ]
check "login --force (TTY) opens browser" grep -q "opener:https://registry.invalid/cli" "$CEXT_MOCK_LOG"
check "login --force (TTY) stores the pasted token" bash -c '[ "$(cat "$1")" = "forcedtoken999" ]' _ "$XDG_CONFIG_HOME/cext/token"
check "login --force (TTY) token not printed" bash -c '! grep -q forcedtoken999 "$1"' _ "$FORCETTY_OUT"
check "login --force (TTY) keeps mode 600" bash -c '[ "$(stat -c %a "$1")" = "600" ]' _ "$XDG_CONFIG_HOME/cext/token"
export CEXT_MOCK_SCENARIO=happy
unset CEXT_MOCK_VERIF BROWSER

echo
printf 'passed %d, failed %d\n' "$PASS" "$FAIL"
if [ $FAIL -gt 0 ]; then printf 'failed tests: %s\n' "${FAILED[*]}"; exit 1; fi
echo "ALL TESTS PASSED"
