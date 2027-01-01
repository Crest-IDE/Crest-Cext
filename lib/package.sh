# package.sh - manifest validation + deterministic .cpm building.
# Mirrors Crest-IDE/Extensions/scripts/build-cpm.py behaviour without
# requiring Python: same layout (extension/...), fixed timestamps.

cext_pkg_require_tools() {
  cext_require_cmds jq zip unzip sha256sum
}

# Validates extension.json at $1. Prints "<field>: <problem>" lines to
# stderr; returns 1 on any problem. Mirrors validate.py/registry rules.
cext_pkg_validate_manifest() {
  local manifest="$1" ok=0 overall=0
  [ -f "$manifest" ] || { echo "extension.json: not found at $manifest" >&2; return 1; }
  jq -e . "$manifest" >/dev/null 2>&1 || { echo "extension.json: invalid JSON" >&2; return 1; }

  # Required string fields (non-empty)
  local f
  for f in id name version; do
    local v; v="$(jq -r ".${f} // \"\"" "$manifest" 2>/dev/null || true)"
    if [ -z "$v" ] || [ "$v" = "null" ]; then
      echo "extension.json: $f is required" >&2; ok=1
    fi
  done

  local id version schema_version caps
  id="$(jq -r '.id // ""' "$manifest")"
  version="$(jq -r '.version // ""' "$manifest")"
  schema_version="$(jq -r '.schemaVersion // 1' "$manifest")"
  caps="$(jq -c '.capabilities // []' "$manifest" 2>/dev/null || echo '[]')"

  # ID format (mirrors registry is_valid_id)
  if [ -n "$id" ]; then
    case "$id" in
      *..*|.*|*-|*_ |*.) : ;;
    esac
    if ! printf '%s' "$id" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]*$'; then
      echo "extension.json: id '$id' is invalid" >&2; ok=1
    elif printf '%s' "$id" | grep -q '\.\.'; then
      echo "extension.json: id '$id' must not contain '..'" >&2; ok=1
    elif printf '%s' "$id" | grep -Eq '[.\-_]$'; then
      echo "extension.json: id '$id' must not end with '.', '-' or '_'" >&2; ok=1
    else
      local seg bad=0
      IFS='.' read -ra segs <<< "$id"
      for seg in "${segs[@]}"; do [ -n "$seg" ] || bad=1; done
      if [ $bad -eq 1 ]; then echo "extension.json: id '$id' has empty segments" >&2; ok=1; fi
    fi
  fi

  # SemVer (strict, mirrors registry SEMVER_RE)
  if [ -n "$version" ] && ! printf '%s' "$version" | grep -Eq '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'; then
    echo "extension.json: version '$version' is not valid SemVer" >&2; ok=1
  fi

  if [ "$schema_version" != "1" ]; then
    echo "extension.json: schemaVersion $schema_version is unsupported (expected 1)" >&2; ok=1
  fi

  # Capabilities must be an array of known strings
  if ! printf '%s' "$caps" | jq -e 'type == "array" and all(.[]; type == "string")' >/dev/null 2>&1; then
    echo "extension.json: capabilities must be an array of strings" >&2; ok=1
  else
    local unknown
    unknown="$(printf '%s' "$caps" | jq -r '.[]' | grep -vxF -e workspace:read -e workspace:write -e commands -e editor:read -e editor:edit -e editor:decorations -e terminal:exec -e network 2>/dev/null || true)"
    if [ -n "$unknown" ]; then
      echo "extension.json: unknown capabilities: $unknown" >&2; ok=1
    fi
  fi

  # main/icon paths must exist relative to the extension root
  local field path
  for field in main icon; do
    path="$(jq -r ".${field} // \"\"" "$manifest" 2>/dev/null || true)"
    if [ -n "$path" ] && [ "$path" != "null" ] && [ ! -f "$(dirname "$manifest")/$path" ]; then
      echo "extension.json: $field path '$path' does not exist" >&2; ok=1
    fi
  done

  [ $ok -eq 0 ] && echo "manifest valid" >&2
  return $ok
}

# Builds <id>-<version>.cpm deterministically into $2 from source dir $1.
# Sets globals: CEXT_PKG_SHA256, CEXT_PKG_SIZE, CEXT_PKG_PATH
cext_pkg_build() {
  local src_dir="$1" out_file="$2"
  local work_zip
  work_zip="$(mktemp -d "${TMPDIR:-/tmp}/cext-src.XXXXXX")" || return 1
  # Copy the source tree so timestamps can be normalized without ever
  # modifying the developer's files. Deterministic: fixed 1980-01-01
  # timestamps (ZIP epoch), sorted entries, no extra attributes.
  mkdir -p "$work_zip/extension" || { rm -rf "$work_zip"; return 1; }
  cp -a "$src_dir/." "$work_zip/extension/" || { rm -rf "$work_zip"; return 1; }
  rm -rf "$work_zip/extension/dist"
  find "$work_zip/extension" -name '*.cpm' -type f -delete 2>/dev/null || true
  (cd "$work_zip" && find . -type f -exec touch -d '1980-01-01 00:00:00' {} + 2>/dev/null) || true
  local tmp_zip listf
  tmp_zip="$(mktemp "${TMPDIR:-/tmp}/cext-build.XXXXXX.zip")" || { rm -rf "$work_zip"; return 1; }
  rm -f "$tmp_zip"
  listf="$(mktemp "${TMPDIR:-/tmp}/cext-list.XXXXXX")" || { rm -rf "$work_zip" "$tmp_zip"; return 1; }
  (cd "$work_zip" && find extension -type f | LC_ALL=C sort) > "$listf" || { rm -rf "$work_zip" "$tmp_zip" "$listf"; return 1; }
  (cd "$work_zip" && zip -q -X -D "$tmp_zip" -@ < "$listf" 2>/dev/null) || { rm -rf "$work_zip" "$tmp_zip" "$listf"; return 1; }
  rm -f "$listf"
  if ! unzip -l "$tmp_zip" 2>/dev/null | grep -q 'extension/extension.json'; then
    echo "error: built archive is missing extension/extension.json" >&2
    rm -rf "$work_zip" "$tmp_zip"; return 1
  fi
  rm -rf "$work_zip"
  mkdir -p "$(dirname "$out_file")" || { rm -f "$tmp_zip"; return 1; }
  mv -f "$tmp_zip" "$out_file" || { rm -f "$tmp_zip"; return 1; }
  CEXT_PKG_PATH="$out_file"
  CEXT_PKG_SHA256="$(sha256sum "$out_file" | awk '{print $1}')"
  CEXT_PKG_SIZE="$(wc -c < "$out_file" | tr -d ' ')"
  return 0
}

# Verifies an existing .cpm matches expected sha256 (echoes yes/no).
cext_pkg_verify_sha() {
  local file="$1" expected="$2" got
  got="$(sha256sum "$file" | awk '{print $1}')"
  [ "$got" = "$expected" ] && printf 'yes' || printf 'no'
}
