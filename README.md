# my-openclaw

Repo-local OpenClaw plugin/extension development with a rootless Podman gateway. The checked-in config and plugin sources live here; OpenClaw state, generated files, and credentials stay under ignored `.dev/`.

## Requirements

- Rootless Podman
- GNU Make
- OpenSSL (used once to generate a local gateway token)

The runtime uses the pinned official image `ghcr.io/openclaw/openclaw:2026.12.5`. `OPENCLAW_VERSION` in the `Makefile` is the container/plugin SDK pin; keep it aligned with the OpenClaw pin in `mise.toml` when upgrading.

## Start the gateway

```sh
make dev
make logs
```

Open the Control UI at <http://127.0.0.1:18789/> and use the token printed by `make dev`. The token and any provider/channel credentials go in ignored `.dev/dev.env`; add environment-variable lines there as needed. After changing the env file, restart with `make stop && make dev`.

The gateway listens inside the container and Podman publishes it only on host loopback. To use another host port, run `make dev HOST_PORT=18790`; the allowed Control UI origins are generated to match that port.

Useful commands:

```sh
make status
make cli ARGS='plugins list'
make shell
make stop
```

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

All configuration changes are made in the committed `config/openclaw.json`. Review and commit intentional changes. `make reset` removes only the ignored runtime state/cache directories after confirmation; it preserves `.dev/dev.env` and its secrets.

## Isolation notes

- `OPENCLAW_CONFIG_PATH`, `OPENCLAW_STATE_DIR`, `OPENCLAW_WORKSPACE_DIR`, and `HOME` are set explicitly inside the container; OpenClaw does not use the host's `~/.openclaw`.
- Only `config/`, `workspace/`, and `.dev/` are mounted into the container. The container runs as the current host UID using Podman's rootless `keep-id` mapping. Shared SELinux labels allow short-lived build/CLI containers to use the same mounts while the gateway is running.
- Do not put secrets in `config/openclaw.json` or commit `.dev/dev.env`. The gateway token is generated locally on first initialization. OpenClaw's `config/openclaw.json.bak*` recovery copies are ignored; review and commit intentional changes to `config/openclaw.json` itself.
- Rootless containers are not a complete security boundary for code that can read/write mounted workspace and state or access the network. Use test credentials and avoid mounting unrelated host files.
