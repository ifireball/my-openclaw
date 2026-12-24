SHELL := /bin/bash
.DEFAULT_GOAL := help

OPENCLAW_VERSION ?= 2026.12.5
OPENCLAW_IMAGE ?= ghcr.io/openclaw/openclaw:$(OPENCLAW_VERSION)
FORGEJO_VERSION ?= 17.0.4-rootless
FORGEJO_IMAGE ?= codeberg.org/forgejo/forgejo:$(FORGEJO_VERSION)
CONTAINER_NAME ?= openclaw-plugin-dev
FORGEJO_CONTAINER_NAME ?= forgejo-plugin-dev
POD_NAME ?= openclaw-plugin-dev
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
# Map the host user to UID/GID 1000 in the shared pod so both rootless images
# can write their repo-local bind mounts without changing host ownership.
PODMAN_USER = --user 1000:1000
PODMAN_USERNS = --userns=keep-id:uid=1000,gid=1000
PODMAN_CLI_USER = $(PODMAN_USERNS) $(PODMAN_USER)

.PHONY: help init image forgejo-image ensure-pod pod-ready dev dev-openclaw dev-forgejo stop stop-openclaw stop-forgejo logs logs-forgejo status status-forgejo cli shell plugin-new plugin-deps plugin-check enable reload reset reset-openclaw reset-forgejo

help:
	@printf '%s\n' \
	  'make init                         Create repo-local runtime dirs and credentials' \
	  'make dev                          Ensure both OpenClaw and Forgejo are running' \
	  'make dev-openclaw                 Ensure only the OpenClaw gateway is running' \
	  'make dev-forgejo                  Ensure only Forgejo is running' \
	  'make logs                         Follow OpenClaw logs (Ctrl-C to stop following)' \
	  'make logs-forgejo                 Follow Forgejo logs (Ctrl-C to stop following)' \
	  'make stop                         Stop both services and remove their pod' \
	  'make stop-openclaw                Stop/remove only the OpenClaw container' \
	  'make stop-forgejo                 Stop/remove only the Forgejo container' \
	  'make status                       Show OpenClaw health' \
	  'make status-forgejo               Show Forgejo container status' \
	  'make cli ARGS="plugins list"       Run an OpenClaw CLI command in the container' \
	  'make shell                        Open a shell in the running container' \
	  'make plugin-new ID=my-plugin      Scaffold under workspace/.openclaw/extensions' \
	  'make plugin-deps PLUGIN=my-plugin Reinstall plugin dependencies in the container' \
	  'make plugin-check PLUGIN=my-plugin Test/build/lint plugin using cached deps' \
	  'make enable ID=my-plugin          Enable a plugin in the committed config' \
	  'make reload ID=my-plugin          Reload a running plugin after source changes' \
	  'make reset                        Reset both services after confirmation' \
	  'make reset-openclaw               Reset only OpenClaw after confirmation' \
	  'make reset-forgejo                Reset only Forgejo after confirmation'

init:
	@mkdir -p config workspace/.openclaw/extensions .dev/state .dev/home .dev/npm-cache .dev/forgejo
	@chmod 700 .dev .dev/state .dev/home .dev/npm-cache .dev/forgejo
	@if [[ ! -f .dev/dev.env ]]; then \
	  printf 'OPENCLAW_GATEWAY_TOKEN=%s\n' "$$(openssl rand -hex 32)" > .dev/dev.env; \
	  echo 'Created .dev/dev.env with a private gateway token.'; \
	fi
	@if [[ ! -f .dev/forgejo.env ]]; then \
	  printf 'FORGEJO_ADMIN_PASSWORD=%s\n' "$$(openssl rand -hex 24)" > .dev/forgejo.env; \
	  echo 'Created .dev/forgejo.env with a private Forgejo admin password.'; \
	fi
	@chmod 600 .dev/dev.env .dev/forgejo.env

image:
	@if ! podman image exists "$(OPENCLAW_IMAGE)"; then podman pull "$(OPENCLAW_IMAGE)"; fi

forgejo-image:
	@if ! podman image exists "$(FORGEJO_IMAGE)"; then podman pull "$(FORGEJO_IMAGE)"; fi

# The first run migrates the old standalone gateway into this shared pod. Its
# state is bind-mounted under .dev/state and remains untouched.
ensure-pod:
	@if ! podman pod exists "$(POD_NAME)"; then \
	  if podman container exists "$(CONTAINER_NAME)"; then \
	    echo 'Migrating the existing gateway container into the shared pod (state is preserved).'; \
	    podman rm --force "$(CONTAINER_NAME)" >/dev/null; \
	  fi; \
	  podman pod create --name "$(POD_NAME)" --userns=keep-id:uid=1000,gid=1000 --publish "127.0.0.1:$(HOST_PORT):18789" --publish "127.0.0.1:3000:3000"; \
	fi

pod-ready: ensure-pod
	@infra_id="$$(podman pod inspect --format '{{.InfraContainerID}}' "$(POD_NAME)")"; \
	if [[ "$$(podman container inspect --format '{{.State.Running}}' "$$infra_id")" != true ]]; then \
	  podman start "$$infra_id" >/dev/null; \
	fi

# Idempotently ensure both independent services; running containers are left alone.
dev: init image forgejo-image
	@$(MAKE) --no-print-directory dev-openclaw
	@$(MAKE) --no-print-directory dev-forgejo

dev-openclaw: init image pod-ready
	@if ! podman container exists "$(CONTAINER_NAME)"; then \
	  podman run --detach --pod "$(POD_NAME)" --name "$(CONTAINER_NAME)" \
	    $(PODMAN_USER) \
	    $(PODMAN_VOLUMES) $(PODMAN_ENV) \
	    "$(OPENCLAW_IMAGE)" openclaw gateway run --bind lan --port 18789; \
	elif [[ "$$(podman container inspect --format '{{.State.Running}}' "$(CONTAINER_NAME)")" != true ]]; then \
	  podman start "$(CONTAINER_NAME)"; \
	else echo 'OpenClaw is already running.'; fi
	@printf 'Control UI: http://127.0.0.1:%s/\n' '$(HOST_PORT)'
	@printf 'Token:      %s\n' "$$(awk -F= '$$1 == "OPENCLAW_GATEWAY_TOKEN" { print $$2 }' .dev/dev.env)"

# Forgejo shares the pod network namespace with OpenClaw: both use localhost
# internally, while only the host's loopback interface receives published ports.
dev-forgejo: init forgejo-image pod-ready
	@if ! podman container exists "$(FORGEJO_CONTAINER_NAME)"; then \
	  podman run --detach --pod "$(POD_NAME)" --name "$(FORGEJO_CONTAINER_NAME)" \
	    --user 1000:1000 \
	    --label devservice=forgejo \
	    --volume "$(CURDIR)/.dev/forgejo:/var/lib/gitea:rw,z" \
	    --env-file "$(CURDIR)/.dev/forgejo.env" \
	    -e USER_UID=1000 -e USER_GID=1000 \
	    -e FORGEJO__server__ROOT_URL=http://127.0.0.1:3000/ \
	    -e FORGEJO__server__DOMAIN=127.0.0.1 \
	    -e FORGEJO__server__DISABLE_SSH=true \
	    -e FORGEJO__security__INSTALL_LOCK=true \
	    -e FORGEJO__service__DISABLE_REGISTRATION=true \
	    "$(FORGEJO_IMAGE)"; \
	elif [[ "$$(podman container inspect --format '{{.State.Running}}' "$(FORGEJO_CONTAINER_NAME)")" != true ]]; then \
	  podman start "$(FORGEJO_CONTAINER_NAME)"; \
	else echo 'Forgejo is already running.'; fi
	@if [[ ! -f .dev/forgejo/.admin-created ]]; then \
	  echo 'Waiting for Forgejo before creating its local admin account...'; \
	  for attempt in {1..30}; do \
	    if podman exec "$(FORGEJO_CONTAINER_NAME)" forgejo admin user create --username forgejo-admin --password "$$(awk -F= '$$1 == "FORGEJO_ADMIN_PASSWORD" { print $$2 }' .dev/forgejo.env)" --email forgejo-admin@localhost --admin --must-change-password=false >/dev/null 2>&1; then \
	      touch .dev/forgejo/.admin-created; break; \
	    fi; \
	    [[ "$$attempt" -lt 30 ]] || { echo 'Could not create the Forgejo admin account; :/:inspect `make logs-forgejo`.' >&2; exit 1; }; \
	    sleep 1; \
	  done; \
	fi
	@printf 'Forgejo:     http://127.0.0.1:3000/\n'
	@printf 'Admin user:  forgejo-admin\nPassword:    %s\n' "$$(awk -F= '$$1 == "FORGEJO_ADMIN_PASSWORD" { print $$2 }' .dev/forgejo.env)"

stop-openclaw:
	@podman rm --force "$(CONTAINER_NAME)" >/dev/null 2>&1 || true

stop-forgejo:
	@podman rm --force "$(FORGEJO_CONTAINER_NAME)" >/dev/null 2>&1 || true

stop: stop-openclaw stop-forgejo
	@podman pod rm --force "$(POD_NAME)" >/dev/null 2>&1 || true

logs:
	@podman logs --follow "$(CONTAINER_NAME)"

logs-forgejo:
	@podman logs --follow "$(FORGEJO_CONTAINER_NAME)"

status:
	@podman exec "$(CONTAINER_NAME)" openclaw health

status-forgejo:
	@podman inspect --format 'Forgejo: {{.State.Status}}' "$(FORGEJO_CONTAINER_NAME)"

cli:
	@test -n "$(ARGS)" || { echo 'Usage: make cli ARGS="plugins list"' >&2; exit 2; }
	@podman exec -it "$(CONTAINER_NAME)" openclaw $(ARGS)

shell:
	@podman exec -it "$(CONTAINER_NAME)" sh

plugin-new: init image
	@test -n "$(ID)" || { echo 'Usage: make plugin-new ID=my-plugin [NAME="My Plugin"] [TYPE=tool|provider|feature]' >&2; exit 2; }
	@podman run --rm $(PODMAN_CLI_USER) $(PODMAN_VOLUMES) $(PODMAN_ENV) \
	  --entrypoint /bin/sh "$(OPENCLAW_IMAGE)" -lc 'set -eu; \
	    openclaw plugins init "$$1" --name "$$2" --type "$$3" --directory "$$4"; \
	    cd "$$4"; \
	    npm install --include=dev --save-dev --save-exact "openclaw@$$OPENCLAW_VERSION"' \
	  sh "$(ID)" "$(if $(NAME),$(NAME),$(ID))" "$(TYPE)" \
	  "/work/workspace/.openclaw/extensions/$(ID)"

plugin-deps: init image
	@test -n "$(PLUGIN)" || { echo 'Usage: make plugin-deps PLUGIN=my-plugin' >&2; exit 2; }
	@podman run --rm $(PODMAN_CLI_USER) $(PODMAN_VOLUMES) $(PODMAN_ENV) \
	  --entrypoint /bin/sh "$(OPENCLAW_IMAGE)" -lc 'set -eu; \
	    cd "/work/$(PLUGIN_DIR)"; \
	    if [ -f package-lock.json ]; then npm ci --include=dev; else npm install --include=dev; fi'

plugin-check: init image
	@test -n "$(PLUGIN)" || { echo 'Usage: make plugin-check PLUGIN=my-plugin' >&2; exit 2; }
	@podman run --rm $(PODMAN_CLI_USER) $(PODMAN_VOLUMES) $(PODMAN_ENV) \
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
	@read -r -p 'Reset OpenClaw and Forgejo data? [y/N] ' answer; \
	  [[ "$$answer" == [yY] ]] || { echo 'Cancelled.'; exit 1; }
	@$(MAKE) stop
	@rm -rf .dev/state .dev/home .dev/npm-cache .dev/forgejo
	@mkdir -p .dev/state .dev/home .dev/npm-cache .dev/forgejo
	@chmod 700 .dev/state .dev/home .dev/npm-cache .dev/forgejo
	@echo 'Both services reset. .dev/dev.env and .dev/forgejo.env credentials were kept.'

reset-openclaw:
	@read -r -p 'Reset OpenClaw runtime state and caches? [y/N] ' answer; \
	  [[ "$$answer" == [yY] ]] || { echo 'Cancelled.'; exit 1; }
	@$(MAKE) stop-openclaw
	@rm -rf .dev/state .dev/home .dev/npm-cache
	@mkdir -p .dev/state .dev/home .dev/npm-cache
	@chmod 700 .dev/state .dev/home .dev/npm-cache
	@echo 'OpenClaw reset. .dev/dev.env credentials were kept.'

reset-forgejo:
	@read -r -p 'Reset Forgejo repositories and data? [y/N] ' answer; \
	  [[ "$$answer" == [yY] ]] || { echo 'Cancelled.'; exit 1; }
	@$(MAKE) stop-forgejo
	@rm -rf .dev/forgejo
	@mkdir -p .dev/forgejo
	@chmod 700 .dev/forgejo
	@echo 'Forgejo reset. .dev/forgejo.env credentials were kept.'
