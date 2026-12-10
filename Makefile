PROJECT   := $(shell grep module go.mod | rev | cut -d'/' -f1-2 | rev)
NAMESPACE := $(shell echo $(PROJECT) | cut -d'/' -f1)
REPO      := $(shell echo $(PROJECT) | cut -d'/' -f2)
MODULE    := $(shell go list -m)

VERSION ?= dev
COMMIT  ?= $(shell git rev-parse --short HEAD 2>/dev/null || echo none)
DATE    ?= $(shell date -u +%Y-%m-%dT%H:%M:%SZ)

ifneq ($(GITHUB_REF_NAME),)
VERSION=$(GITHUB_REF_NAME)
endif

GO_BUILD_FLAGS := -ldflags="-s -w -X '$(MODULE)/cmd.version=$(VERSION)' -X '$(MODULE)/cmd.commit=$(COMMIT)' -X '$(MODULE)/cmd.date=$(DATE)'"

OPENAPI_SPEC  := api/openapi.yaml
GEN_GO_FILE   := api/gen.go
INTERNAL_YAML := api/openapi.internal.gen.yaml
EXTERNAL_YAML := api/openapi.external.gen.yaml
INTERNAL_HTML := internal/server/docs/api.internal.html
EXTERNAL_HTML := internal/server/docs/api.public.html

WEB_DIR          := internal/server/web
STATIC_DIR       := $(WEB_DIR)/static
CSS_OUT          := $(STATIC_DIR)/css/tailwind.css
JS_OUT           := $(STATIC_DIR)/js/alpine.min.js
INPUT_CSS        := $(WEB_DIR)/input.css
HTML_FILES       := $(shell find $(WEB_DIR) -name "*.html")
TAILWIND_VERSION := 4.1.11
TAILWIND_CLI_VERSION := 4.1.11
REDOCLY_CLI_VERSION := 2.49.1

.PHONY: all build assets docs sdk clean
all: build

# Build API generated code, web assets(css/js), API docs
build: $(GEN_GO_FILE) assets docs
	@echo "==> Building binary..."
	@go build $(GO_BUILD_FLAGS) -o bin/$(REPO) .

# Build tailwind CSS/fetch alpine JS
assets: $(CSS_OUT) $(JS_OUT)

# Render API docs
docs: $(INTERNAL_HTML) $(EXTERNAL_HTML)

# Build API generated code
sdk: $(GEN_GO_FILE)

# API generated code + docs
$(GEN_GO_FILE) $(INTERNAL_YAML) $(EXTERNAL_YAML): $(OPENAPI_SPEC)
	@echo "==> Spec updated. Running go generate..."
	@go generate ./...
	@touch $(GEN_GO_FILE) $(INTERNAL_YAML) $(EXTERNAL_YAML)

# Tailwind Compilation
$(CSS_OUT): $(INPUT_CSS) $(HTML_FILES)
	@echo "==> Building & Compressing Tailwind CSS (v4)..."
	@mkdir -p $(STATIC_DIR)/css
	@docker run --rm -v $$PWD:/src -w /src node:slim \
		sh -c "npm init -y > /dev/null && \
		npm install --no-save --package-lock=false tailwindcss@$(TAILWIND_VERSION) @tailwindcss/cli@$(TAILWIND_CLI_VERSION) && \
		npx tailwindcss -i $(INPUT_CSS) -o $(CSS_OUT) --minify"
	@rm -f package.json package-lock.json
	@rm -rf node_modules

# AlpineJS Bundle
$(JS_OUT):
	@echo "==> Downloading AlpineJS..."
	@mkdir -p $(STATIC_DIR)/js
	@curl -sL https://unpkg.com/alpinejs@3.x.x/dist/cdn.min.js -o $(JS_OUT)

# API Doc (internal, no omitted fields)
$(INTERNAL_HTML): $(INTERNAL_YAML)
	$(call render_docs,dead-mans-switch-internal@v1,$<,$@)

# API Doc (external, omitted fields)
$(EXTERNAL_HTML): $(EXTERNAL_YAML)
	$(call render_docs,dead-mans-switch-external@v1,$<,$@)

.PHONY: run live test lint docker

# Run the server
run: build
	./bin/$(REPO) server

# Tests ofc
test: $(GEN_GO_FILE)
	@go test -v -coverprofile=coverage.out ./...
	@grep -v -E "api/gen.go" coverage.out > coverage.cleaned.out
	@mv coverage.cleaned.out coverage.out
	@go tool cover -func=coverage.out

# Lint ofc
lint:
	golangci-lint run -v

# Build docker image
docker:
	@docker build --build-arg VERSION=$(VERSION) --build-arg COMMIT=$(COMMIT) --build-arg DATE=$(DATE) -t $(PROJECT) .

# Function for rendering docs
define render_docs
    @echo "==> Building $(1)..."
    @docker run --rm \
      -v $$PWD:/tmp/project \
      -w /tmp/project \
      -e NODE_NO_WARNINGS=1 \
      -e npm_config_loglevel=error \
      node \
      sh -c "npx --yes --quiet @redocly/cli@$(REDOCLY_CLI_VERSION) bundle $(1) --output $(2) && \
             npx --yes --quiet @redocly/cli@$(REDOCLY_CLI_VERSION) build-docs $(2) --output $(3)"
endef

clean:
	@rm -rf bin/ coverage.out


# Monitoring stack
MON_COMPOSE := deploy/docker-compose/monitoring/docker-compose.yaml

.PHONY: monitoring monitoring-down

# Deploy the monitoring stack (Prometheus, Grafana, Loki, Promtail)
monitoring:
	@echo "==> Starting monitoring stack..."
	@docker compose -f $(MON_COMPOSE) up -d

# Stop the monitoring stack
monitoring-down:
	@echo "==> Stopping monitoring stack..."
	@docker compose -f $(MON_COMPOSE) down


# Authentik stack for authentication testing
AUTH_COMPOSE := deploy/docker-compose/authentik/docker-compose.yaml
AUTH_CREDS   := deploy/docker-compose/authentik/dms-credentials.env

.PHONY: auth auth-up auth-down

# Run authentik + bootstrap
auth: auth-up build
	@echo "==> Waiting for Authentik credentials..."
	@timeout=120; while [ ! -f $(AUTH_CREDS) ] && [ $$timeout -gt 0 ]; do \
		sleep 2; timeout=$$((timeout - 2)); \
		printf "."; \
	done; echo; \
	if [ ! -f $(AUTH_CREDS) ]; then \
		echo "ERROR: Timed out waiting for $(AUTH_CREDS)"; \
		docker compose -f $(AUTH_COMPOSE) logs authentik 2>&1 | tail -30; \
		exit 1; \
	fi
	@echo ""
	@docker compose -f $(AUTH_COMPOSE) logs authentik 2>&1 | sed -n '/═══/,/═══/p' | head -21
	@echo ""
	@echo "==> Loading credentials..."
	@. ./$(AUTH_CREDS) && echo "  Client ID:  $$CLIENT_ID" && echo "  Issuer URL: $$ISSUER_URL" && echo "" && \
	./bin/$(REPO) server \
		--auth-enabled \
		--auth-issuer-url "$$ISSUER_URL" \
		--auth-audience "$$CLIENT_ID" \
		--port 8080

# Start Authentik
auth-up:
	@echo "==> Starting Authentik..."
	@rm -f $(AUTH_CREDS)
	@docker compose -f $(AUTH_COMPOSE) up -d --force-recreate

# Stop Authentik (remove volumes so blueprints re-apply cleanly next start)
auth-down:
	@echo "==> Stopping Authentik..."
	@docker compose -f $(AUTH_COMPOSE) down -v