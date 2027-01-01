# auth.sh - publisher token login/logout/status.
# Interactive login opens <registry>/cli in a browser ($BROWSER, xdg-open,
# open, or termux-open-url) where the user logs in with GitHub and creates
# a CLI token, then pastes it at a hidden prompt. Manual modes remain:
# `cext login <TOKEN>`, a token piped on stdin, or CEXT_TOKEN env (CI).
# Tokens are validated via GET /me before storing and are never printed.
# Plain `cext login` on a terminal is idempotent: a still-valid stored
# token is validated and reported instead of prompting again; --force
# skips that check and always replaces the stored credentials.

# cext_auth_require_token: echoes token or fails with guidance.
cext_auth_require_token() {
  local token
  token="$(cext_token_get)"
  if [ -z "$token" ]; then
    echo "error: not logged in. Run 'cext login' or set CEXT_TOKEN." >&2
    echo "hint: run 'cext login' to create a CLI token in your browser, or set CEXT_TOKEN" >&2
    return 1
  fi
  printf '%s' "$token"
}

# cext_open_browser <url>: try $BROWSER (word-split intentionally, URL as
# final arg), then xdg-open, open, termux-open-url. Each opener is invoked
# with the URL as a single quoted arg and its output suppressed. An opener
# that exists but fails (nonzero exit) falls through to the next candidate;
# returns 0 only if an opener ran successfully, 1 if none did (the caller
# then prints the URL). The URL contains no secrets; tokens are never passed.
cext_open_browser() {
  local url="$1"
  if [ -n "${BROWSER:-}" ]; then
    local browser_cmd="${BROWSER%% *}"
    local browser_found=0
    if [ -n "$browser_cmd" ]; then
      case "$browser_cmd" in
        */*) [ -x "$browser_cmd" ] && browser_found=1 ;;
        *) command -v "$browser_cmd" >/dev/null 2>&1 && browser_found=1 ;;
      esac
    fi
    if [ "$browser_found" -eq 1 ]; then
      # Word-splitting of $BROWSER is intentional (e.g. "browser --flag").
      # shellcheck disable=SC2086
      if $BROWSER "$url" >/dev/null 2>&1; then
        return 0
      fi
    fi
  fi
  local opener
  for opener in xdg-open open termux-open-url; do
    if command -v "$opener" >/dev/null 2>&1; then
      if "$opener" "$url" >/dev/null 2>&1; then
        return 0
      fi
    fi
  done
  return 1
}

# _cext_login_report_verifications <base> <token>: best-effort report of
# repository verifications after a successful login. Never fails login.
_cext_login_report_verifications() {
  local base="$1" token="$2"
  local now; now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if ! cext_http_request GET "$base/v1/repository-verifications" "$token"; then
    echo "note: could not check repository verifications" >&2
    if [ -n "${CEXT_HTTP_BODY_FILE:-}" ]; then rm -f "$CEXT_HTTP_BODY_FILE"; fi
    return 0
  fi
  if [ "$CEXT_HTTP_STATUS" != "200" ]; then
    echo "note: could not check repository verifications" >&2
    rm -f "$CEXT_HTTP_BODY_FILE"
    return 0
  fi
  local fresh=0 repository permission expires_at
  while IFS=$'\t' read -r repository permission expires_at; do
    printf 'repository: %s (%s, expires %s)\n' "$repository" "$permission" "$expires_at"
    if { [ "$permission" = "admin" ] || [ "$permission" = "push" ]; } && [[ "$expires_at" > "$now" ]]; then
      fresh=1
    fi
  done < <(jq -r '.items[]? | [(.repository // ""), (.permission // ""), (.expires_at // "")] | @tsv' "$CEXT_HTTP_BODY_FILE" 2>/dev/null || true)
  rm -f "$CEXT_HTTP_BODY_FILE"
  if [ "$fresh" -eq 0 ]; then
    echo "warning: no fresh repository verification (admin/push) found; publishing may be rejected until you claim a repository (30-day validity)." >&2
  fi
  return 0
}

# _cext_login_print_identity: print publisher (and, when the registry
# provides it, non-secret token details) from the GET /me body file.
# Reads $CEXT_HTTP_BODY_FILE; the caller owns/removes that file.
_cext_login_print_identity() {
  local login status
  login="$(jq -r '.github_login // "?"' "$CEXT_HTTP_BODY_FILE" 2>/dev/null || printf '?')"
  status="$(jq -r '.status // "?"' "$CEXT_HTTP_BODY_FILE" 2>/dev/null || printf '?')"
  printf 'publisher: %s (%s)\n' "$login" "$status"
  if jq -e '.token' "$CEXT_HTTP_BODY_FILE" >/dev/null 2>&1; then
    local tname tprefix texpires tnever
    tname="$(jq -r '.token.name // ""' "$CEXT_HTTP_BODY_FILE" 2>/dev/null || true)"
    tprefix="$(jq -r '.token.token_prefix // ""' "$CEXT_HTTP_BODY_FILE" 2>/dev/null || true)"
    texpires="$(jq -r '.token.expires_at // ""' "$CEXT_HTTP_BODY_FILE" 2>/dev/null || true)"
    tnever="$(jq -r '.token.never_expires // false' "$CEXT_HTTP_BODY_FILE" 2>/dev/null || printf 'false')"
    printf 'token: %s (%s)\n' "${tname:-unnamed}" "${tprefix:-unknown}"
    if [ "$tnever" = "true" ] || [ "$texpires" = "9999-12-31T23:59:59Z" ]; then
      echo "expires: Never"
    elif [ -n "$texpires" ]; then
      printf 'expires: %s\n' "$texpires"
    fi
  fi
}

# _cext_login_validate_and_store <token>: shared step for every login mode.
# Strips whitespace, rejects empty, validates via GET /me before storing
# (a failed validation leaves any previously stored token intact), then
# stores the token and reports verifications. Never prints the token.
_cext_login_validate_and_store() {
  local token
  token="$(printf '%s' "$1" | tr -d ' \r\n')"
  if [ -z "$token" ]; then
    echo "error: empty token" >&2; return 1
  fi
  # Verify against the registry before storing anything.
  local base; base="$(cext_registry_url)"
  if ! cext_http_request GET "$base/me" "$token"; then
    echo "error: network failure reaching $base" >&2
    if [ -n "${CEXT_HTTP_BODY_FILE:-}" ]; then rm -f "$CEXT_HTTP_BODY_FILE"; fi
    return 1
  fi
  if [ "$CEXT_HTTP_STATUS" != "200" ]; then
    echo "error: token rejected (HTTP $CEXT_HTTP_STATUS)" >&2
    cext_http_show_error "$CEXT_HTTP_BODY_FILE" "token rejected"
    rm -f "$CEXT_HTTP_BODY_FILE"; return 1
  fi
  if ! cext_token_store "$token"; then
    echo "error: cannot store token" >&2
    rm -f "$CEXT_HTTP_BODY_FILE"; return 1
  fi
  echo "logged in (token stored, mode 600)"
  _cext_login_print_identity
  rm -f "$CEXT_HTTP_BODY_FILE"
  _cext_login_report_verifications "$base" "$token"
  return 0
}

# _cext_login_try_existing: validate already-present credentials (stored
# token file first, then CEXT_TOKEN env) WITHOUT prompting or storing.
# Returns 0 = valid (identity + verifications already printed),
# 1 = no credentials present, 2 = rejected by the server (expired or
# revoked; caller explains and offers a fresh login),
# 3 = could not validate (network failure; caller aborts, nothing changed).
# The token itself is only ever sent as the Authorization header.
_cext_login_try_existing() {
  local token="" source=""
  token="$(cat "$CEXT_TOKEN_FILE" 2>/dev/null || true)"
  source="file"
  if [ -z "$token" ] && [ -n "${CEXT_TOKEN:-}" ]; then
    token="$CEXT_TOKEN"
    source="env"
  fi
  token="$(printf '%s' "$token" | tr -d ' \r\n')"
  if [ -z "$token" ]; then return 1; fi
  local base; base="$(cext_registry_url)"
  if ! cext_http_request GET "$base/me" "$token"; then
    echo "note: could not validate the existing token (network failure reaching $base)" >&2
    if [ -n "${CEXT_HTTP_BODY_FILE:-}" ]; then rm -f "$CEXT_HTTP_BODY_FILE"; fi
    return 3
  fi
  if [ "$CEXT_HTTP_STATUS" != "200" ]; then
    echo "note: the existing token is no longer valid (HTTP $CEXT_HTTP_STATUS) — it may have expired or been revoked" >&2
    cext_http_show_error "$CEXT_HTTP_BODY_FILE" "token rejected"
    rm -f "$CEXT_HTTP_BODY_FILE"
    return 2
  fi
  if [ "$source" = "env" ]; then
    echo "already logged in (CEXT_TOKEN env)"
  else
    echo "already logged in (token stored, mode 600)"
  fi
  _cext_login_print_identity
  rm -f "$CEXT_HTTP_BODY_FILE"
  _cext_login_report_verifications "$base" "$token"
  return 0
}

cmd_login() {
  cext_require_cmds curl jq || return 1
  local token="" browser_mode=0 force=0
  local _arg
  for _arg in "$@"; do
    case "$_arg" in
      --force) force=1 ;;
      --browser) browser_mode=1 ;;
      *) [ -z "$token" ] && token="$_arg" ;;
    esac
  done
  if [ "$force" -eq 0 ] && [ -z "$token" ] && [ "$browser_mode" -eq 0 ] && [ -t 0 ]; then
    # Interactive default path: already-stored credentials win. A valid
    # token reports the current login and exits without prompting; an
    # expired/revoked one explains itself and falls through to a fresh
    # login below; a network failure aborts without touching storage.
    local existing_rc=0
    _cext_login_try_existing || existing_rc=$?
    if [ "$existing_rc" -eq 0 ]; then return 0; fi
    if [ "$existing_rc" -eq 3 ]; then
      echo "error: could not validate the existing token; stored credentials left unchanged. Re-run with 'cext login --force' to replace them." >&2
      return 1
    fi
    if [ "$existing_rc" -eq 2 ]; then
      echo "hint: paste a fresh token below to replace the stored one, or press Ctrl+C to abort" >&2
    fi
    browser_mode=1
  elif [ -z "$token" ] && [ "$browser_mode" -eq 0 ]; then
    if [ -t 0 ]; then
      browser_mode=1
    else
      token="$(cat)"
    fi
  fi
  if [ "$browser_mode" -eq 1 ]; then
    local base url
    base="$(cext_registry_url)"; url="$base/cli"
    if ! cext_open_browser "$url"; then
      echo "Open this URL in your browser: $url" >&2
      echo "Log in with GitHub, create a CLI token on that page, then paste it below." >&2
    fi
    printf 'Paste publisher token (input hidden): ' >&2
    # Prefer /dev/tty only on a real terminal; when stdin is a pipe (tests,
    # redirected input) read from stdin instead. /dev/tty can pass a -r
    # test yet fail to open when there is no controlling terminal.
    if [ -t 0 ] && [ -r /dev/tty ]; then
      IFS= read -rs token < /dev/tty || token=""
      echo >&2
    else
      IFS= read -rs token || token=""
      echo >&2
    fi
  fi
  _cext_login_validate_and_store "$token"
}

cmd_logout() {
  local before; before="$(cext_token_get)"
  cext_token_clear
  if [ -n "$CEXT_ENV_TOKEN" ]; then
    echo "note: CEXT_TOKEN env is still set in this shell; unset it to fully log out" >&2
  fi
  if [ -n "$before" ]; then echo "logged out"; else echo "already logged out"; fi
  return 0
}

cmd_status() {
  cext_require_cmds curl jq || return 1
  local token source base
  token="$(cext_token_get)"; source="$(cext_token_source)"
  base="$(cext_registry_url)"
  printf 'registry: %s\n' "$base"
  printf 'token source: %s\n' "$source"
  if [ -z "$token" ]; then
    echo "status: not logged in"
    return 1
  fi
  if ! cext_http_request GET "$base/me" "$token"; then
    echo "error: network failure reaching $base" >&2; return 1
  fi
  if [ "$CEXT_HTTP_STATUS" != "200" ]; then
    echo "status: token rejected (HTTP $CEXT_HTTP_STATUS)"
    cext_http_show_error "$CEXT_HTTP_BODY_FILE" "token rejected"
    rm -f "$CEXT_HTTP_BODY_FILE"; return 1
  fi
  local login status
  login="$(jq -r '.github_login // "?"' "$CEXT_HTTP_BODY_FILE" 2>/dev/null || printf '?')"
  status="$(jq -r '.status // "?"' "$CEXT_HTTP_BODY_FILE" 2>/dev/null || printf '?')"
  rm -f "$CEXT_HTTP_BODY_FILE"
  printf 'publisher: %s (%s)\n' "$login" "$status"
  echo "status: logged in"
  return 0
}
