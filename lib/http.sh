# http.sh - thin curl wrapper with meaningful errors and exit codes.
# Never prints Authorization headers, tokens, or presigned URLs.
# Relies on caller-provided body files; responses go to temp files.

cext_require_cmds() {
  local missing="" c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
  done
  if [ -n "$missing" ]; then
    echo "error: required command(s) not found:$missing" >&2
    echo "hint: install them with your package manager (e.g. apt install curl jq zip unzip)" >&2
    return 1
  fi
}

# HTTP request. Args: method url [auth_token] [body_file]
# Sets globals: CEXT_HTTP_STATUS, CEXT_HTTP_BODY_FILE
# Returns 0 on any HTTP response (even 4xx), 1 on network failure.
cext_http_request() {
  local method="$1" url="$2" token="${3:-}" body_file="${4:-}"
  CEXT_HTTP_STATUS=""
  CEXT_HTTP_BODY_FILE="$(mktemp "${TMPDIR:-/tmp}/cext-http.XXXXXX")" || return 1
  local -a args=(-sS -X "$method" --max-time 120 -o "$CEXT_HTTP_BODY_FILE" -w '%{http_code}')
  if [ -n "$token" ]; then args+=(-H "Authorization: Bearer $token"); fi
  args+=(-H "User-Agent: cext/1.0")
  if [ -n "$body_file" ]; then
    args+=(--data-binary "@$body_file")
  fi
  local http_code
  http_code="$(curl "${args[@]}" "$url" 2>/dev/null)"
  local rc=$?
  if [ $rc -ne 0 ]; then
    CEXT_HTTP_STATUS="000"
    return 1
  fi
  CEXT_HTTP_STATUS="$http_code"
  return 0
}

# Uploads a file body to a presigned URL with exact required headers.
# Args: PUT url body_file header1 header2 ...  (headers as "Name: value")
# Presigned URL is used internally only; never printed or logged.
cext_http_presigned_put() {
  local url="$1" body_file="$2"; shift 2
  local http_code
  http_code="$(curl -sS -X PUT --max-time 300 -o /dev/null -w '%{http_code}' \
    -H "User-Agent: cext/1.0" "$@" --data-binary "@$body_file" "$url" 2>/dev/null)"
  local rc=$?
  if [ $rc -ne 0 ]; then CEXT_HTTP_STATUS="000"; return 1; fi
  CEXT_HTTP_STATUS="$http_code"
  return 0
}

# Extracts (code, message) from a Worker error body file and prints a
# one-line human error to stderr. Args: body_file [fallback-message]
cext_http_show_error() {
  local file="$1" fallback="${2:-request failed}"
  local msg=""
  if command -v jq >/dev/null 2>&1 && [ -s "$file" ]; then
    msg="$(jq -r '.error.message // empty' "$file" 2>/dev/null || true)"
  fi
  if [ -n "$msg" ]; then
    echo "error: $msg" >&2
  else
    echo "error: $fallback (HTTP $CEXT_HTTP_STATUS)" >&2
  fi
}
