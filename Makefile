SHELL := /bin/bash
.DEFAULT_GOAL := help

OPENCLAW_VERSION ?= 2026.12.5
OPENCLAW_IMAGE ?= ghcr.io/openclaw/openclaw:$(OPENCLAW_VERSION)
CONTAINER_NAME ?= openclaw-plugin-dev
HOST_PORT ?= 18789
PLUGIN ?=
PLUGIN_DIR ?= workspace/.openclaw/extensions/$(PLUGIN)
ID ?=
NAME ?=
TYPE ?= tool
ARGS ?=

# Shared SELinux labels let the gateway and short-lived CLI/build containers use these mounts concurrently.
PODMAN_VOLUMES = \
	-v "$(CURDIR)/config:/work/config:rw,z" \
	-v "$(CURDIR)/workspace:/work/workspace:rw,z" \
	-v "$(CURDIR)/.dev:/work/.dev:rw,z"
PODMAN_ENV = \
	--env-file "$(CURDIR)/.dev/dev.env" \
	-e HOME=/work/.dev/home \
	-e NPM_CONFIG_CACHE=/work/.dev/npm-cache \
	-e OPENCLAW_STATE_DIR=/work/.dev/state \
	-e OPENCLAW_CONFIG_PATH=/work/config/openclaw.json \
	-e OPENCLAW_WORKSPACE_DIR=/work/workspace \
	-e OPENCLAW_VERSION=$(OPENCLAW_VERSION) \
	-e OPENCLAW_GATEWAY_ORIGIN=http://127.0.0.1:$(HOST_PORT) \
	-e OPENCLAW_GATEWAY_ORIGIN_LOCALHOST=http://localhost:$(HOST_PORT)
PODMAN_USER = --userns=keep-id --user "$$(id -u):$$(id -g)"

.PHONY: help init image dev stop logs status cli shell plugin-new plugin-deps plugin-check enable reload reset

help:
	@printf '%s\n' \
	  'make init                         Create repo-local runtime dirs and token' \
	  'make dev                          Pull image if needed and start the gateway' \
	  'make logs                         Follow gateway logs (Ctrl-C to stop following)' \
	  'make stop                         Stop and remove the gateway container' \
	  'make status                       Show gateway status' \
	  'make cli ARGS="plugins list"       Run an OpenClaw CLI command in the container' \
	  'make shell                        Open a shell in the running container' \
	  'make plugin-new ID=my-plugin      Scaffold under workspace/.openclaw/extensions' \
	  'make plugin-deps PLUGIN=my-plugin Reinstall plugin dependencies in the container' \
	  'make plugin-check PLUGIN=my-plugin Test/build/lint plugin using cached deps' \
	  'make enable ID=my-plugin          Enable a plugin in the committed config' \
	  'make reload ID=my-plugin          Reload a running plugin after source changes' \
	  'make reset                        Remove runtime state after confirmation'

init:
	@mkdir -p config workspace/.openclaw/extensions .dev/state .dev/home .dev/npm-cache
	@chmod 700 .dev .dev/state .dev/home .dev/npm-cache
	@if [[ ! -f .dev/dev.env ]]; then \
	  printf 'OPENCLAW_GATEWAY_TOKEN=%s\n' "$$(openssl rand -hex 32)" > .dev/dev.env; \
	  echo 'Created .dev/dev.env with a private gateway token.'; \
	fi
	@chmod 600 .dev/dev.env

image:
	@if ! podman image exists "$(OPENCLAW_IMAGE)"; then podman pull "$(OPENCLAW_IMAGE)"; fi

dev: init image
	@podman run --detach --replace --name "$(CONTAINER_NAME)" \
	  $(PODMAN_USER) \
	  --publish "127.0.0.1:$(HOST_PORT):18789" \
	  $(PODMAN_VOLUMES) $(PODMAN_ENV) \
	  "$(OPENCLAW_IMAGE)" openclaw gateway run --bind lan --port 18789
	@printf 'Gateway container started: %s\n' '$(CONTAINER_NAME)'
	@printf 'Control UI: http://127.0.0.1:%s/\n' '$(HOST_PORT)'
	@printf 'Token:      %s\n' "$$(awk -F= '$$1 == "OPENCLAW_GATEWAY_TOKEN" { print $$2 }' .dev/dev.env)"
	@echo 'Use `make logs` to follow startup and gateway logs.'

stop:
	@podman stop "$(CONTAINER_NAME)" >/dev/null 2>&1 || true
	@podman rm "$(CONTAINER_NAME)" >/dev/null 2>&1 || true

logs:
	@podman logs --follow "$(CONTAINER_NAME)"

status:
	@podman exec "$(CONTAINER_NAME)" openclaw health

cli:
	@test -n "$(ARGS)" || { echo 'Usage: make cli ARGS="plugins list"' >&2; exit 2; }
	@podman exec -it "$(CONTAINER_NAME)" openclaw $(ARGS)

shell:
	@podman exec -it "$(CONTAINER_NAME)" sh

plugin-new: init image
	@test -n "$(ID)" || { echo 'Usage: make plugin-new ID=my-plugin [NAME="My Plugin"] [TYPE=tool|provider|feature]' >&2; exit 2; }
	@podman run --rm $(PODMAN_USER) $(PODMAN_VOLUMES) $(PODMAN_ENV) \
	  --entrypoint /bin/sh "$(OPENCLAW_IMAGE)" -lc 'set -eu; \
	    openclaw plugins init "$$1" --name "$$2" --type "$$3" --directory "$$4"; \
	    cd "$$4"; \
	    npm install --include=dev --save-dev --save-exact "openclaw@$$OPENCLAW_VERSION"' \
	  sh "$(ID)" "$(if $(NAME),$(NAME),$(ID))" "$(TYPE)" \
	  "/work/workspace/.openclaw/extensions/$(ID)"

plugin-deps: init image
	@test -n "$(PLUGIN)" || { echo 'Usage: make plugin-deps PLUGIN=my-plugin' >&2; exit 2; }
	@podman run --rm $(PODMAN_USER) $(PODMAN_VOLUMES) $(PODMAN_ENV) \
	  --entrypoint /bin/sh "$(OPENCLAW_IMAGE)" -lc 'set -eu; \
	    cd "/work/$(PLUGIN_DIR)"; \
	    if [ -f package-lock.json ]; then npm ci --include=dev; else npm install --include=dev; fi'

plugin-check: init image
	@test -n "$(PLUGIN)" || { echo 'Usage: make plugin-check PLUGIN=my-plugin' >&2; exit 2; }
	@podman run --rm $(PODMAN_USER) $(PODMAN_VOLUMES) $(PODMAN_ENV) \
	  --entrypoint /bin/sh "$(OPENCLAW_IMAGE)" -lc 'set -eu; \
	    cd "/work/$(PLUGIN_DIR)"; \
	    if [ ! -d node_modules ]; then \
	      if [ -f package-lock.json ]; then npm ci --include=dev; else npm install --include=dev; fi; \
	    fi; \
	    npm test --if-present; \
	    npm run build --if-present; \
	    npm run plugin:build --if-present; \
	    npm run validate --if-present; \
	    npm run plugin:validate --if-present; \
	    openclaw plugins lint --root .'

enable: init
	@test -n "$(ID)" || { echo 'Usage: make enable ID=my-plugin' >&2; exit 2; }
	@podman exec -it "$(CONTAINER_NAME)" openclaw plugins enable "$(ID)"

reload:
	@test -n "$(ID)" || { echo 'Usage: make reload ID=my-plugin' >&2; exit 2; }
	@podman exec -it "$(CONTAINER_NAME)" openclaw plugins reload "$(ID)"

reset:
	@read -r -p 'Delete .dev/state, .dev/home, and .dev/npm-cache? [y/N] ' answer; \
	  [[ "$$answer" == [yY] ]] || { echo 'Cancelled.'; exit 1; }
	@$(MAKE) stop
	@rm -rf .dev/state .dev/home .dev/npm-cache
	@mkdir -p .dev/state .dev/home .dev/npm-cache
	@chmod 700 .dev/state .dev/home .dev/npm-cache
	@echo 'Runtime state reset. .dev/dev.env and its credentials were kept.'
