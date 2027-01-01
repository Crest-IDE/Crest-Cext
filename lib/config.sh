# config.sh - paths, environment, and token/config file handling.
# Never prints token values. Config dir honors XDG_CONFIG_HOME.
CEXT_HOME="${XDG_CONFIG_HOME:-$HOME/.config}/cext"
CEXT_CONFIG_FILE="$CEXT_HOME/config.json"
CEXT_TOKEN_FILE="$CEXT_HOME/token"
CEXT_ENV_TOKEN="${CEXT_TOKEN:-}"

cext_config_dir() { printf '%s' "$CEXT_HOME"; }

cext_ensure_config_dir() {
  mkdir -p "$CEXT_HOME" || { echo "error: cannot create config directory $CEXT_HOME" >&2; return 1; }
  chmod 700 "$CEXT_HOME" 2>/dev/null || true
}

# Echoes the effective registry base URL (no trailing slash).
cext_registry_url() {
  local url="${CEXT_REGISTRY_URL:-https://cpm-registry-api-staging.saishnotfound.workers.dev}"
  url="${url%/}"
  printf '%s' "$url"
}

# Writes "<key>=<value>" style config as JSON via jq (values stay private).
cext_config_set() {
  local key="$1" value="$2" tmp
  cext_ensure_config_dir || return 1
  command -v jq >/dev/null 2>&1 || { echo "error: jq is required (see --help dependencies)" >&2; return 1; }
  tmp="${CEXT_CONFIG_FILE}.tmp.$$"
  if [ -f "$CEXT_CONFIG_FILE" ]; then
    jq --arg k "$key" --arg v "$value" '.[$k]=$v' "$CEXT_CONFIG_FILE" > "$tmp" || { rm -f "$tmp"; return 1; }
  else
    jq -n --arg k "$key" --arg v "$value" '{($k):$v}' > "$tmp" || { rm -f "$tmp"; return 1; }
  fi
  chmod 600 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$CEXT_CONFIG_FILE" || { rm -f "$tmp"; return 1; }
  chmod 600 "$CEXT_CONFIG_FILE" 2>/dev/null || true
}

# Echoes config value for key, empty when unset.
cext_config_get() {
  local key="$1"
  [ -f "$CEXT_CONFIG_FILE" ] || { printf ''; return 0; }
  jq -r --arg k "$key" '.[$k] // ""' "$CEXT_CONFIG_FILE" 2>/dev/null || printf ''
}

# Stores the publisher token with restrictive permissions. Value is
# passed as $1 and written via a temp file with umask protection.
cext_token_store() {
  local token="$1"
  cext_ensure_config_dir || return 1
  (umask 077; printf '%s' "$token" > "${CEXT_TOKEN_FILE}.tmp.$$") || return 1
  chmod 600 "${CEXT_TOKEN_FILE}.tmp.$$" 2>/dev/null || true
  mv -f "${CEXT_TOKEN_FILE}.tmp.$$" "$CEXT_TOKEN_FILE" || return 1
  chmod 600 "$CEXT_TOKEN_FILE" 2>/dev/null || true
}

cext_token_clear() {
  rm -f "$CEXT_TOKEN_FILE"
}

# Echoes the effective token: env wins over stored file. Never logs it.
cext_token_get() {
  if [ -n "${CEXT_TOKEN:-}" ]; then printf '%s' "$CEXT_TOKEN"; return 0; fi
  if [ -n "$CEXT_ENV_TOKEN" ]; then printf '%s' "$CEXT_ENV_TOKEN"; return 0; fi
  if [ -f "$CEXT_TOKEN_FILE" ]; then
    local t; t="$(cat "$CEXT_TOKEN_FILE" 2>/dev/null || true)"
    printf '%s' "$t"; return 0
  fi
  printf ''
}

cext_token_source() {
  if [ -n "${CEXT_TOKEN:-}" ] || [ -n "$CEXT_ENV_TOKEN" ]; then printf 'env'; return 0; fi
  if [ -f "$CEXT_TOKEN_FILE" ]; then printf 'file'; return 0; fi
  printf 'none'
}
