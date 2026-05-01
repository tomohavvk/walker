export ENV_FILE_PATH=./.env

APP_NAME  := walker
CMD_DIR   := ./cmd
TMP_DIR   := ./tmp

# Load .env if present
ifneq (,$(wildcard $(ENV_FILE_PATH)))
  include $(ENV_FILE_PATH)
  export
endif

# ==============================================================================
# Help

#? help: Get more info on make commands
help: Makefile
	@echo 'Usage:'
	@echo '  make [target]'
	@echo ''
	@echo 'Targets:'
	@sed -n 's/^#?//p' $< | column -t -s ':' | sort | sed -e 's/^/ /'

# ==============================================================================
# Build & Run

#? build: Build the binary
.PHONY: build
build:
	go build -o $(TMP_DIR)/$(APP_NAME) $(CMD_DIR)

#? run: Run the service with hot reload
.PHONY: run
run: docker-up
	go tool air --build.cmd "go build -o ./tmp/main ./cmd" --build.bin "./tmp/main"

#? run-local: Run the service without hot reload
.PHONY: run-local
run-local: docker-up
	go run $(CMD_DIR)/main.go

#? clean: Remove build artifacts
.PHONY: clean
clean:
	rm -rf $(TMP_DIR)

# ==============================================================================
# Testing

#? test: Run all tests
.PHONY: test
test:
	go test -count=1 -race -timeout 120s ./... --cover

#? test-verbose: Run all tests with verbose output
.PHONY: test-verbose
test-verbose:
	go test -count=1 -race -timeout 120s -v ./... --cover

#? test-cover: Run tests with coverage report
.PHONY: test-cover
test-cover:
	go test -count=1 -coverprofile=coverage.out -covermode=atomic ./...
	go tool cover -func=coverage.out
	@echo ""
	@echo "To view HTML report: go tool cover -html=coverage.out"

# ==============================================================================
# Code Quality

#? fmt: Format code
.PHONY: fmt
fmt:
	go fmt ./...

#? vet: Run go vet
.PHONY: vet
vet:
	go vet ./...

#? lint: Format + vet
.PHONY: lint
lint: fmt vet

#? tidy: Tidy go modules
.PHONY: tidy
tidy:
	go mod tidy

# ==============================================================================
# Database

#? docker-up: Start TimescaleDB container
.PHONY: docker-up
docker-up:
	@if [ "$$(docker compose ps -q 2>/dev/null)" = "" ]; then \
		echo "Starting Docker containers..."; \
		docker compose up -d --wait; \
	else \
		echo "Docker containers are already running."; \
	fi

#? docker-down: Stop Docker containers
.PHONY: docker-down
docker-down:
	docker compose down

#? db-logs: Tail database logs
.PHONY: db-logs
db-logs:
	docker compose logs -f timescaledb

#? db-reset: Reset database (destroy data + restart)
.PHONY: db-reset
db-reset: docker-down
	docker volume rm go-walker-v2_pgdata 2>/dev/null || true
	docker compose up -d --wait
	@echo "Database reset complete"

#? db-cleanup: Truncate all tables
.PHONY: db-cleanup
db-cleanup:
	docker compose exec -T timescaledb psql -U $(DB_USER) -d $(DB_NAME) < dev/db/cleanup.sql
	@echo "All tables truncated"

#? db-psql: Open psql shell to the database
.PHONY: db-psql
db-psql:
	docker compose exec timescaledb psql -U $(DB_USER) -d $(DB_NAME)

#? bot: Run bots behaviour
.PHONY: bot
bot:
	go run ./bots -group-share-with 9E7C9B53-7A28-44DA-BECD-71D79CFDF043
