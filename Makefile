.PHONY: fmt fmt-check lint test check build review-dry-run serve dev-ui dev-tui dev-backend dev-up dev-shell dev-down

fmt:
	cd backend && gleam format
	cd apps/desktop/src-tauri && cargo fmt --all
	cd apps/tui && cargo fmt --all

fmt-check:
	cd backend && gleam format --check
	cd apps/desktop/src-tauri && cargo fmt --all -- --check
	cd apps/tui && cargo fmt --all -- --check

lint:
	cd apps/desktop && npm run typecheck
	cd apps/desktop/src-tauri && cargo clippy --all-targets -- -D warnings
	cd apps/tui && cargo clippy --all-targets -- -D warnings

test:
	cd backend && gleam test
	cd apps/desktop && npm test
	cd apps/desktop/src-tauri && cargo test
	cd apps/tui && cargo test

check: fmt-check lint test

build:
	cd backend && gleam build
	cd apps/desktop && npm run build
	cd apps/tui && cargo build

dev-backend:
	cd backend && gleam run -- serve --repo .. --port 4800

serve: dev-backend

review-dry-run:
	cd backend && gleam run -- review --repo .. --base main --dry-run

dev-ui:
	cd apps/desktop && npm run dev

dev-tui:
	cd apps/tui && cargo run -- --url http://127.0.0.1:4800

# Host-side Docker Compose helpers
dev-up:
	docker compose up -d --build dev

dev-shell:
	docker compose exec dev bash

dev-down:
	docker compose down
