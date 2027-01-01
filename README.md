# Crest-Cext (`cext`)

Build and publish Crest extensions to the Crest Extensions Registry.
A small Bash CLI — no Python, Node, or Rust required.

## Workflow

```sh
cext login          # browser-assisted login (opens <registry>/cli; or set CEXT_TOKEN)
cext build          # validate manifest + build deterministic .cpm
cext publish        # build, submit metadata, upload, verify
cext status         # login status, or poll a submission: cext status <id>
cext logout         # remove the stored token
```

`publish` follows the deployed registry protocol exactly (Stage 8
proven): `POST /v1/submissions` (storage-backed) → `storage-upload-intent`
(presigned PUT) → upload the `.cpm` with the required headers →
`storage-complete`. The submission then awaits maintainer approval;
`cext status <submission_id>` polls it. GitHub Actions is not involved.

## Requirements

- `curl`, `jq`, `zip`, `unzip`, `sha256sum` — `cext` checks and tells
  you how to install missing ones.

## Authentication

- Already logged in? Plain `cext login` on a terminal first validates the
  stored token (`GET /me`): if it is still valid it prints the publisher,
  token name/expiration (when the registry provides them) and repository
  verifications, then exits without prompting. If the stored token was
  revoked or expired it explains that and offers a fresh login; if the
  registry cannot be reached it aborts without touching the stored token.
  `cext login --force` skips the check and always replaces credentials.
- Interactive (browser-assisted): run `cext login` on a terminal — this
  is the default — or `cext login --browser` to force it. `cext` opens
  `<registry>/cli` in your browser (via `$BROWSER`, `xdg-open`, `open`,
  or `termux-open-url`; if no opener is available it prints the URL).
  Log in with GitHub, create a CLI token on that page, then paste it at
  the hidden prompt. The token is validated (`GET /me`) before storing,
  and the publisher plus any repository verifications are shown (with a
  warning when no fresh admin/push verification exists). Stored at
  `${XDG_CONFIG_HOME:-~/.config}/cext/token` with mode `600`. Never printed.
- Manual: `cext login <TOKEN>`, or pipe a token on stdin
  (`printf '%s' "$TOKEN" | cext login` when stdin is not a TTY) — both
  retained and validated the same way.
- CI unchanged: `CEXT_TOKEN=... cext publish .` (env wins over stored token).

## Manifest

`cext build` reads `extension.json` in the extension directory.
Required: `id`, `name`, `version` (SemVer). Optional:
`publisher` (defaults to the id prefix before the first dot),
`description`, `category` (default `extension`), `tags`, `license`,
`repository`, `homepage`, `schemaVersion` (must be `1`),
`capabilities`, `minCrestVersion` (default `0.2.0`), `maxCrestVersion`,
`changelogUrl`, `main`, `icon`.

The archive is deterministic: fixed 1980-01-01 timestamps, sorted
entries, `extension/` layout — same bytes on rebuilds, so the SHA-256
is stable. Source files are never modified.

## Environment

| Variable | Meaning |
|---|---|
| `CEXT_TOKEN` | Publisher token (CI; preferred over stored token) |
| `CEXT_REGISTRY_URL` | Registry base URL (default: staging worker) |
| `BROWSER` | Browser opener for `cext login --browser` (fallback: `xdg-open`, `open`, `termux-open-url`) |
| `XDG_CONFIG_HOME` | Config base (default `~/.config`) |

## Tests

```sh
bash tests/run.sh   # unit + mock-HTTP, no network, no real tokens
```

## License

Apache-2.0. See `LICENSE`.
