.PHONY: build release test lint msrv fmt check conformance clean install release-patch release-minor release-major update-deps nix-fmt-check nix-eval nix-shell-check nix-check nix-ci ci-tools

build:
	cargo build

release:
	cargo build --release

test:
	cargo nextest run

lint:
	cargo fmt -- --check
	cargo clippy --all-targets -- -D warnings

# The rust-version Cargo.toml declares, checked with that exact toolchain.
MSRV := $(shell sed -n 's/^rust-version *= *"\(.*\)"/\1/p' Cargo.toml)

msrv:
	cargo +$(MSRV) check --locked --all-targets

fmt:
	cargo fmt

check: lint test

# Score the binary against The CLI Spec (clispec.dev). Requires `clispec`
# (cargo install clispec). The schema's conformance to clispec v0.2 is also
# verified hermetically by `make test`.
conformance: release
	clispec score ./target/release/dotpick

clean:
	cargo clean

install: release
	mkdir -p ~/.local/bin
	cp target/release/dotpick ~/.local/bin/dotpick

update-deps:
	upd --apply --max-bump minor --lang rust,actions

release-patch:
	vership bump patch

release-minor:
	vership bump minor

release-major:
	vership bump major

# The Nix job of CI, one step per target; `make nix-ci` runs them all.
nix-fmt-check:
	nix fmt -- --check flake.nix nix/*.nix

# Evaluate every supported platform without building during evaluation.
nix-eval:
	nix flake check --all-systems --no-build --no-update-lock-file --option allow-import-from-derivation false

# The development shell provides the tools the Makefile and editors use.
nix-shell-check:
	nix develop --command bash -euc 'cargo --version; rustc --version; cargo nextest --version; test -d "$$RUST_SRC_PATH"'

# Build and test the native packages.
nix-check:
	nix flake check --print-build-logs --no-update-lock-file

nix-ci: nix-fmt-check nix-eval nix-shell-check nix-check

# Runner setup for the dependency-update job: the pinned toolchain from
# rust-toolchain.toml and the cargo-nextest version .mise.toml pins.
ci-tools:
	rustup toolchain install
	cargo install cargo-nextest --version 0.9.143 --locked
