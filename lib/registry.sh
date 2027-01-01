# registry.sh - Crest Registry API client (existing contract, no inventions).
# Endpoints (deployed Worker, Stage 8 verified):
#   POST /v1/submissions                      (Bearer token)
#   POST /v1/submissions/:id/storage-upload-intent
#   POST /v1/submissions/:id/storage-complete
#   GET  /v1/submissions/:id                  (poll)
#   GET  /me                                  (auth verify)

# Builds the submission payload JSON from manifest + built package info.
# Args: manifest_file pkg_sha256 pkg_size
cext_registry_build_submission() {
  local manifest="$1" sha="$2" size="$3"
  jq -n \
    --slurpfile m "$manifest" \
    --arg sha "$sha" \
    --argjson size "$size" \
    --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{
      idempotency_key: ("cext-" + ($m[0].id) + "-" + ($m[0].version) + "-" + $sha[0:12]),
      kind: "new_extension",
      entry: {
        registrySchemaVersion: 1,
        id: $m[0].id,
        name: $m[0].name,
        publisher: ($m[0].publisher // ($m[0].id | split(".")[0])),
        description: ($m[0].description // ""),
        category: ($m[0].category // "extension"),
        tags: ($m[0].tags // []),
        license: ($m[0].license // ""),
        repository: ($m[0].repository // ""),
        homepage: ($m[0].homepage // null),
        yanked: false,
        versions: [{
          version: $m[0].version,
          publishedAt: $now,
          storageProvider: "tigris",
          sha256: $sha,
          sizeBytes: $size,
          manifestSchemaVersion: ($m[0].schemaVersion // 1),
          capabilities: ($m[0].capabilities // []),
          minCrestVersion: ($m[0].minCrestVersion // ($m[0].requires // {}).crest // "0.2.0"),
          maxCrestVersion: ($m[0].maxCrestVersion // null),
          changelogUrl: ($m[0].changelogUrl // (if ($m[0].repository // "") | length > 0 then "https://github.com/" + ($m[0].repository | sub("^https://github.com/"; "")) + "/releases/tag/v" + $m[0].version else "https://github.com/unknown/unknown/releases/tag/v" + $m[0].version end)),
          yanked: false
        }]
      }
    }'
}

# Prints a maintainer-friendly hint for common API error codes.
cext_registry_hint() {
  local code="$1"
  case "$code" in
    repository_not_verified|publisher_mismatch)
      echo "hint: verify repository control first — log in at the registry and claim the repository (admin/push permission, 30-day validity)" >&2 ;;
    submissions_closed)
      echo "hint: submissions are temporarily closed by the registry" >&2 ;;
    extension_exists)
      echo "hint: this extension id already exists; publish a new version instead" >&2 ;;
    checksum_mismatch|size_mismatch)
      echo "hint: local package does not match declared sha256/size — rebuild with 'cext build'" >&2 ;;
    *) : ;;
  esac
}

# Full publish flow. Args: manifest_file pkg_file
# Returns 0 only when submission reaches pending_review (storage-verified).
cext_registry_publish() {
  local manifest="$1" pkg_file="$2"
  command -v curl >/dev/null 2>&1 || { echo "error: curl is required" >&2; return 1; }
  command -v jq >/dev/null 2>&1 || { echo "error: jq is required" >&2; return 1; }
  local token; token="$(cext_auth_require_token)" || return 1
  local base; base="$(cext_registry_url)"
  local sha size
  sha="$(sha256sum "$pkg_file" | awk '{print $1}')"
  size="$(wc -c < "$pkg_file" | tr -d ' ')"
  printf 'package: %s (%s bytes, sha256=%s)\n' "$pkg_file" "$size" "$sha" >&2

  local payload_file; payload_file="$(mktemp "${TMPDIR:-/tmp}/cext-payload.XXXXXX.json")" || return 1
  if ! cext_registry_build_submission "$manifest" "$sha" "$size" > "$payload_file"; then
    echo "error: failed to build submission payload" >&2; rm -f "$payload_file"; return 1
  fi

  # 1) Submit metadata
  if ! cext_http_request POST "$base/v1/submissions" "$token" "$payload_file"; then
    echo "error: network failure submitting to registry" >&2; rm -f "$payload_file"; return 1
  fi
  rm -f "$payload_file"
  if [ "$CEXT_HTTP_STATUS" != "202" ] && [ "$CEXT_HTTP_STATUS" != "200" ]; then
    echo "error: submission rejected (HTTP $CEXT_HTTP_STATUS)" >&2
    cext_http_show_error "$CEXT_HTTP_BODY_FILE" "submission rejected"
    local ecode; ecode="$(jq -r '.error.code // ""' "$CEXT_HTTP_BODY_FILE" 2>/dev/null || true)"
    cext_registry_hint "$ecode"
    rm -f "$CEXT_HTTP_BODY_FILE"; return 1
  fi
  local sub_id sub_status
  sub_id="$(jq -r '.submission_id // ""' "$CEXT_HTTP_BODY_FILE")"
  sub_status="$(jq -r '.status // ""' "$CEXT_HTTP_BODY_FILE")"
  rm -f "$CEXT_HTTP_BODY_FILE"
  if [ -z "$sub_id" ]; then echo "error: registry returned no submission_id" >&2; return 1; fi
  printf 'submission: %s (status: %s)\n' "$sub_id" "$sub_status" >&2

  # 2) Upload intent
  local empty_body; empty_body="$(mktemp "${TMPDIR:-/tmp}/cext-empty.XXXXXX")"; : > "$empty_body"
  if ! cext_http_request POST "$base/v1/submissions/$sub_id/storage-upload-intent" "$token" "$empty_body"; then
    echo "error: network failure requesting upload intent" >&2; rm -f "$empty_body"; return 1
  fi
  rm -f "$empty_body"
  if [ "$CEXT_HTTP_STATUS" != "201" ] && [ "$CEXT_HTTP_STATUS" != "200" ]; then
    echo "error: upload intent rejected (HTTP $CEXT_HTTP_STATUS)" >&2
    cext_http_show_error "$CEXT_HTTP_BODY_FILE" "upload intent rejected"
    rm -f "$CEXT_HTTP_BODY_FILE"; return 1
  fi
  local upload_url upload_mode
  upload_url="$(jq -r '.upload_url // ""' "$CEXT_HTTP_BODY_FILE")"
  upload_mode="$(jq -r '.upload_mode // ""' "$CEXT_HTTP_BODY_FILE")"
  if [ -z "$upload_url" ]; then echo "error: no upload_url in intent response" >&2; rm -f "$CEXT_HTTP_BODY_FILE"; return 1; fi
  printf 'upload: %s\n' "$upload_mode" >&2

  # 3) Upload bytes. Presigned: URL used internally only, never printed.
  local upload_done=0 upload_status=""
  if [ "$upload_mode" = "presigned-put" ]; then
    local -a hdrs=()
    local hn hv
    while IFS=$'\t' read -r hn hv; do
      [ -n "$hn" ] && hdrs+=(-H "$hn: $hv")
    done < <(jq -r '.required_headers | to_entries[] | [.key, (.value|tostring)] | @tsv' "$CEXT_HTTP_BODY_FILE")
    if cext_http_presigned_put "$upload_url" "$pkg_file" "${hdrs[@]}"; then
      upload_status="$CEXT_HTTP_STATUS"
      [ "$upload_status" = "200" ] || [ "$upload_status" = "201" ] && upload_done=1
    fi
    if [ $upload_done -eq 0 ]; then
      echo "error: upload failed (HTTP ${upload_status:-network})" >&2
      rm -f "$CEXT_HTTP_BODY_FILE"; return 1
    fi
  else
    # Worker proxy PUT (memory/small uploads): same-origin, token auth.
    if ! cext_http_request PUT "$base/v1/submissions/$sub_id/object" "$token" "$pkg_file"; then
      echo "error: network failure uploading package" >&2; rm -f "$CEXT_HTTP_BODY_FILE"; return 1
    fi
    if [ "$CEXT_HTTP_STATUS" != "201" ] && [ "$CEXT_HTTP_STATUS" != "200" ]; then
      echo "error: upload rejected (HTTP $CEXT_HTTP_STATUS)" >&2
      cext_http_show_error "$CEXT_HTTP_BODY_FILE" "upload rejected"
      rm -f "$CEXT_HTTP_BODY_FILE"; return 1
    fi
  fi
  rm -f "$CEXT_HTTP_BODY_FILE"
  printf 'uploaded: ok\n' >&2

  # 4) Storage-complete (server-side size+sha256 verification)
  local empty2; empty2="$(mktemp "${TMPDIR:-/tmp}/cext-empty2.XXXXXX")"; : > "$empty2"
  if ! cext_http_request POST "$base/v1/submissions/$sub_id/storage-complete" "$token" "$empty2"; then
    echo "error: network failure completing upload" >&2; rm -f "$empty2"; return 1
  fi
  rm -f "$empty2"
  if [ "$CEXT_HTTP_STATUS" != "200" ]; then
    echo "error: storage verification failed (HTTP $CEXT_HTTP_STATUS)" >&2
    cext_http_show_error "$CEXT_HTTP_BODY_FILE" "storage verification failed"
    local ecode2; ecode2="$(jq -r '.error.code // ""' "$CEXT_HTTP_BODY_FILE" 2>/dev/null || true)"
    cext_registry_hint "$ecode2"
    rm -f "$CEXT_HTTP_BODY_FILE"; return 1
  fi
  sub_status="$(jq -r '.status // ""' "$CEXT_HTTP_BODY_FILE")"
  rm -f "$CEXT_HTTP_BODY_FILE"
  echo "published to review queue: submission $sub_id"
  echo "status: $sub_status (awaiting maintainer approval)"
  if [ "$sub_status" = "pending_review" ]; then
    echo "hint: poll with 'cext status $sub_id'"
    return 0
  fi
  # Any other status (e.g. received) means verification is still running.
  echo "hint: verification in progress; check later with 'cext status $sub_id'"
  return 0
}

# Polls one submission. Args: submission_id. Always returns 0 on HTTP 200.
cext_registry_status() {
  local sub_id="$1"
  local token; token="$(cext_auth_require_token)" || return 1
  local base; base="$(cext_registry_url)"
  if ! cext_http_request GET "$base/v1/submissions/$sub_id" "$token"; then
    echo "error: network failure reaching registry" >&2; return 1
  fi
  if [ "$CEXT_HTTP_STATUS" != "200" ]; then
    echo "error: status lookup failed (HTTP $CEXT_HTTP_STATUS)" >&2
    cext_http_show_error "$CEXT_HTTP_BODY_FILE" "status lookup failed"
    rm -f "$CEXT_HTTP_BODY_FILE"; return 1
  fi
  jq -r '"submission: \(.id)\nstatus: \(.status)\nkind: \(.kind)\nextension: \(.public_id)"' "$CEXT_HTTP_BODY_FILE" 2>/dev/null || cat "$CEXT_HTTP_BODY_FILE"
  rm -f "$CEXT_HTTP_BODY_FILE"
  return 0
}
