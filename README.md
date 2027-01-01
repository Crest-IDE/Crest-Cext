# Crest-Cext (`cext`)

Build and publish Crest extensions to the Crest Extensions Registry.
A small Bash CLI — no Python, Node, or Rust required.

## Workflow

```sh
cext login          # paste a publisher token (hidden prompt), or set CEXT_TOKEN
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

- Token: mint one in the registry web UI (needs a browser session),
  then `cext login`. Stored at `${XDG_CONFIG_HOME:-~/.config}/cext/token`
  with mode `600`. Never printed.
- CI: `CEXT_TOKEN=... cext publish .` (env wins over stored token).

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
| `XDG_CONFIG_HOME` | Config base (default `~/.config`) |

## Tests

```sh
bash tests/run.sh   # unit + mock-HTTP, no network, no real tokens
```

## License

Apache-2.0. See `LICENSE`.
