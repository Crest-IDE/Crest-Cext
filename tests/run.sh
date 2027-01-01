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
unset CEXT_TOKEN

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
      GET:*"/me") emit '{"publisher_id":"p1","github_login":"testone","status":"active","is_maintainer":false}'; printf '200' ;;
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

echo
printf 'passed %d, failed %d\n' "$PASS" "$FAIL"
if [ $FAIL -gt 0 ]; then printf 'failed tests: %s\n' "${FAILED[*]}"; exit 1; fi
echo "ALL TESTS PASSED"
