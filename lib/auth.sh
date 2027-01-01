# auth.sh - publisher token login/logout/status.
# Token comes from the registry web UI (POST /me/tokens, browser session
# required) or from CEXT_TOKEN env (CI). The CLI only stores/competes it.

# cext_auth_require_token: echoes token or fails with guidance.
cext_auth_require_token() {
  local token
  token="$(cext_token_get)"
  if [ -z "$token" ]; then
    echo "error: not logged in. Run 'cext login' or set CEXT_TOKEN." >&2
    echo "hint: mint a token in the registry web UI (POST /me/tokens needs a browser session)" >&2
    return 1
  fi
  printf '%s' "$token"
}

cmd_login() {
  cext_require_cmds curl jq || return 1
  local token=""
  if [ -n "${1:-}" ]; then
    token="$1"
  elif [ ! -t 0 ]; then
    token="$(cat)"
  else
    printf 'Paste publisher token (input hidden): ' >&2
    if [ -r /dev/tty ]; then
      IFS= read -rs token < /dev/tty || token=""
      echo >&2
    else
      IFS= read -rs token || token=""
      echo >&2
    fi
  fi
  token="$(printf '%s' "$token" | tr -d ' \r\n')"
  if [ -z "$token" ]; then
    echo "error: empty token" >&2; return 1
  fi
  # Verify against the registry before storing anything.
  local base; base="$(cext_registry_url)"
  if ! cext_http_request GET "$base/me" "$token"; then
    echo "error: network failure reaching $base" >&2; return 1
  fi
  if [ "$CEXT_HTTP_STATUS" != "200" ]; then
    echo "error: token rejected (HTTP $CEXT_HTTP_STATUS)" >&2
    cext_http_show_error "$CEXT_HTTP_BODY_FILE" "token rejected"
    rm -f "$CEXT_HTTP_BODY_FILE"; return 1
  fi
  rm -f "$CEXT_HTTP_BODY_FILE"
  cext_token_store "$token" || { echo "error: cannot store token" >&2; return 1; }
  echo "logged in (token stored, mode 600)"
  return 0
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
