# my-openclaw

Repo-local OpenClaw plugin/extension development with rootless Podman. The checked-in config and plugin sources live here; OpenClaw state, Forgejo repositories, generated files, and credentials stay under ignored `.dev/`.

## Requirements

- Rootless Podman
- GNU Make
- mise (pinned Go/Python toolchain and Forgejo MCP binary)
- OpenSSL (used once to generate local credentials)

The runtime uses the pinned official images `ghcr.io/openclaw/openclaw:2026.12.5` and `codeberg.org/forgejo/forgejo:17.0.4-rootless`. `OPENCLAW_VERSION` and `FORGEJO_VERSION` in the `Makefile` are the image pins; keep the OpenClaw version aligned with the pin in `mise.toml` when upgrading.

## Start the development services

```sh
make dev
```

`make dev` starts Forgejo first, idempotently ensures its `openclaw` service account and PAT, then starts the Gateway with the Forgejo MCP server configured. Healthy services are left running; stale or unreachable Podman containers are automatically recreated, with prior logs archived and `.dev` state preserved. You can still start either service independently with `make dev-openclaw` or `make dev-forgejo`; a fresh Forgejo MCP bootstrap is performed by `make dev`.

- OpenClaw Control UI: <http://127.0.0.1:18789/>. The gateway token is printed by `make dev-openclaw` and stored in ignored `.dev/dev.env`.
- Forgejo UI/API: <http://127.0.0.1:3000/>. Log in as `forgejo-admin`; its generated password is printed by `make dev-forgejo` and stored in ignored `.dev/forgejo.env`.
- Forgejo MCP: exposed to OpenClaw over stdio; the Gateway starts the pinned `forgejo-mcp` process inside its own container and connects to Forgejo at `http://127.0.0.1:3000`.

After changing `.dev/dev.env`, restart OpenClaw with `make stop-openclaw && make dev-openclaw`. If you change the Forgejo env file or image version, use `make stop-forgejo && make dev-forgejo`. To change the OpenClaw host port, remove the pod first with `make stop`, then run `make dev HOST_PORT=18790`; state and credentials remain in `.dev/`.

Both services run in a rootless Podman pod that shares their network namespace. The host ports are published only on `127.0.0.1`; inside either container, Forgejo is at `http://127.0.0.1:3000/` and the gateway is at `http://127.0.0.1:18789/`. Forgejo clone links therefore work from both the host and gateway container. Forgejo uses SQLite, allows no public sign-ups, disables SSH, and starts with no sample repositories. It is intended for local integration tests, not durable repository hosting. No webhook is configured; a future plugin can provide a receiver endpoint for manually configured Forgejo callbacks.

`make dev` creates or reuses the Forgejo `openclaw` account, makes it an instance administrator, and provisions a non-expiring PAT with all API scopes under the stable name `openclaw-mcp`. The token is kept in ignored `.dev/forgejo-mcp.env` (mode `600`) and passed only to the Gateway container. The MCP server is a stdio child of the Gateway, so no separate MCP container is needed. Use `make mcp-check` to probe the connection. The service account is deliberately high-privilege for this disposable local integration environment; do not reuse it for production.

Useful commands:

```sh
make status                 # OpenClaw health
make status-forgejo         # Forgejo container status
make doctor                 # Check Podman records, host PIDs, OCI exec, and HTTP readiness
make mcp-check              # Probe Forgejo MCP tool discovery/connectivity
make logs                   # Follow OpenClaw logs
make logs-forgejo           # Follow Forgejo logs
make cli ARGS='plugins list'
make shell
make stop-openclaw          # Stop only OpenClaw
make stop-forgejo           # Stop only Forgejo
make stop                   # Stop both and remove the pod (keeps .dev data)
```

If Podman reports a container as running but its process or port is unavailable, `make dev` detects the stale state, archives container stdout/stderr under `.dev/recovery-logs/`, and recreates the containers and pod without deleting `.dev/state`, `.dev/forgejo`, sessions, repositories, or credentials. Use `make doctor` to inspect runtime state without changing it.

## Create and test a plugin

The OpenClaw workspace is `workspace/`. Workspace plugins are auto-discovered from `workspace/.openclaw/extensions/`. OpenClaw-generated prompt/persona files and `workspace/memory/` are ignored by default because they may contain personal or session-derived content; force-add only reviewed files that should be reproducible project inputs.

```sh
make plugin-new ID=hello-tools NAME='Hello Tools' TYPE=tool
make plugin-check PLUGIN=hello-tools
make enable ID=hello-tools
```

`TYPE` can be `tool`, `provider`, or `feature`. `plugin-new` also pins the scaffold's local OpenClaw development dependency to the same version as the gateway and installs its dependencies. `plugin-check` runs available test/build/validation scripts and `openclaw plugins lint` using cached dependencies; run `make plugin-deps PLUGIN=hello-tools` after changing dependencies. Commit plugin source, metadata, and lockfiles; generated `node_modules/`, `dist/`, coverage, and local artifacts are ignored.

After editing an enabled plugin, rebuild it as appropriate and apply the changes with:

```sh
make reload ID=hello-tools
```

Review a plugin before enabling it. If it requests capabilities, OpenClaw may require explicit acceptance. You can inspect and accept those with `make cli ARGS='plugins inspect hello-tools'` and `make cli ARGS='plugins enable --accept-capabilities hello-tools'`.

All configuration changes are made in the committed `config/openclaw.json`. Review and commit intentional changes. `make reset` removes both services' ignored state after confirmation; use `make reset-openclaw` or `make reset-forgejo` to reset just one service. All reset targets preserve `config/openclaw.json`, `.dev/dev.env`, and `.dev/forgejo.env`, including the model selection, local gateway token, and Forgejo admin password. Resets do remove OpenClaw runtime state under `.dev/state` and `.dev/home`, including sessions and saved provider sign-ins; reauthenticate `openai:manual` after a reset if its credential was stored there. A Forgejo reset also removes `.dev/forgejo-mcp.env` so the next `make dev` creates a fresh service account/PAT; an OpenClaw-only reset preserves that PAT.

## Isolation notes

- `OPENCLAW_CONFIG_PATH`, `OPENCLAW_STATE_DIR`, `OPENCLAW_WORKSPACE_DIR`, and `HOME` are set explicitly inside the container; OpenClaw does not use the host's `~/.openclaw`.
- Only `config/`, `workspace/`, and `.dev/` are mounted into the OpenClaw container. The Podman pod maps the current host user to container UID/GID 1000, shared by both rootless service images. Shared SELinux labels allow short-lived build/CLI containers to use the same mounts while the gateway is running.
- Do not put secrets in `config/openclaw.json` or commit files under `.dev/`. The gateway token is generated locally on first initialization. The Forgejo MCP PAT is passed to the Gateway from `.dev/forgejo-mcp.env`; this local agent has broad access to that credential. OpenClaw's `config/openclaw.json.bak*` recovery copies are ignored; review and commit intentional changes to `config/openclaw.json` itself.
- Rootless containers are not a complete security boundary for code that can read/write mounted workspace and state or access the network. Use test credentials and avoid mounting unrelated host files. Forgejo data is disposable and stored under ignored `.dev/forgejo/`.
