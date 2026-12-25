.PHONY: build release test lint msrv fmt check conformance clean install release-patch release-minor release-major update-deps nix-fmt-check nix-eval nix-shell-check nix-check nix-ci ci-tools release-metadata lock-check release-build release-verify-binary release-package release-sdist publish-crate publish-crate-dry-run publish-pypi pypi-check release-dry-run-summary homebrew-formula homebrew-publish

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

# Release steps. .github/workflows/release.yml calls these targets and runs no
# tool inline, so every step it takes can be run here first. The dry-run forms
# (release-metadata DRY_RUN=true, publish-crate-dry-run, pypi-check,
# homebrew-publish DRY_RUN=true) publish nothing.
BIN := dotpick
# The Rust target triple to build; defaults to this machine.
TARGET ?= $(shell rustc -vV | sed -n 's/^host: //p')
# The tag on a release (v1.2.3), the branch on a workflow_dispatch dry run.
RELEASE_VERSION ?= $(GITHUB_REF_NAME)
# Where release-package writes the archive and its checksum.
RELEASE_DIR ?= .
# Where the release job downloads the build artifacts.
ARTIFACTS ?= artifacts
TARGET_DIR := $(or $(CARGO_TARGET_DIR),target)
HOMEBREW_TARGETS := x86_64-apple-darwin aarch64-apple-darwin x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu
HOMEBREW_TAP ?= git@github.com:rvben/homebrew-tap.git
HOMEBREW_TAP_DRY_RUN ?= https://github.com/rvben/homebrew-tap.git

# Refuse to release anything but the version in Cargo.toml, and on a tag push
# or a real dispatch, anything but the tag for it. REQUESTED_VERSION and
# DRY_RUN come from the workflow_dispatch inputs.
release-metadata:
	@set -e; \
	manifest_version=$$(grep "^version = \"" Cargo.toml | head -1 | cut -d\" -f2); \
	version="$${REQUESTED_VERSION#v}"; \
	version="$${version:-$$manifest_version}"; \
	printf '%s\n' "$$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+([+-][0-9A-Za-z.-]+)?$$'; \
	test "$$manifest_version" = "$$version"; \
	tag="v$$version"; \
	if [ "$$GITHUB_EVENT_NAME" = "push" ]; then \
		test "$$GITHUB_REF_NAME" = "$$tag"; \
	elif [ "$$DRY_RUN" != "true" ]; then \
		test "$$GITHUB_REF_TYPE" = "tag"; \
		test "$$GITHUB_REF_NAME" = "$$tag"; \
	fi; \
	echo "Release metadata matches $$tag"

# Fail if Cargo.lock is out of date.
lock-check:
	cargo check --locked

release-build:
	cargo build --release --target $(TARGET)

release-verify-binary:
	$(TARGET_DIR)/$(TARGET)/release/$(BIN) --version

# $(BIN)-<version>-<target>.tar.gz and its .sha256, in RELEASE_DIR.
release-package:
	@set -e; \
	test -n "$(RELEASE_VERSION)" || { echo "Error: RELEASE_VERSION is required" >&2; exit 1; }; \
	archive="$(BIN)-$(RELEASE_VERSION)-$(TARGET)"; \
	stage=$$(mktemp -d); \
	cp "$(TARGET_DIR)/$(TARGET)/release/$(BIN)" "$$stage/$(BIN)"; \
	tar -czf "$(RELEASE_DIR)/$$archive.tar.gz" -C "$$stage" $(BIN); \
	rm -rf "$$stage"; \
	cd "$(RELEASE_DIR)"; \
	if [ "$$(uname -s)" = "Darwin" ]; then \
		shasum -a 256 "$$archive.tar.gz" > "$$archive.tar.gz.sha256"; \
	else \
		sha256sum "$$archive.tar.gz" > "$$archive.tar.gz.sha256"; \
	fi; \
	cat "$$archive.tar.gz.sha256"

release-sdist:
	uvx --from maturin==1.14.1 maturin sdist --out dist

# CARGO_REGISTRY_TOKEN comes from crates.io Trusted Publishing in the workflow.
publish-crate:
	cargo publish --locked

publish-crate-dry-run:
	cargo publish --dry-run --locked

# UV_PUBLISH_TOKEN comes from the workflow's secrets.
publish-pypi:
	uv publish $(ARTIFACTS)/wheel-*/*.whl $(ARTIFACTS)/sdist/*.tar.gz

PYPI_ARTIFACTS ?= $(ARTIFACTS)/wheel-*/*.whl $(ARTIFACTS)/sdist/*.tar.gz
pypi-check:
	uvx --from twine==6.2.0 twine check --strict $(PYPI_ARTIFACTS)

release-dry-run-summary:
	@echo "Dry run complete. Artifacts built but nothing published."
	@find $(ARTIFACTS)/release-* $(ARTIFACTS)/wheel-* $(ARTIFACTS)/sdist -type f | sort

# Render packaging/homebrew/$(BIN).rb.in for RELEASE_VERSION, with each
# platform's checksum read from the release artifacts. A missing checksum is an
# error, never an empty sha256 in a published formula.
HOMEBREW_FORMULA ?= /tmp/$(BIN).rb
homebrew-formula:
	@set -e; \
	test -n "$(RELEASE_VERSION)" || { echo "Error: RELEASE_VERSION is required" >&2; exit 1; }; \
	version="$(RELEASE_VERSION)"; \
	expressions="-e s/VERSION_NUM/$${version#v}/g -e s/VERSION/$$version/g"; \
	for target in $(HOMEBREW_TARGETS); do \
		sha=$$(awk '{print $$1}' "$(ARTIFACTS)/release-$$target/$(BIN)-$$version-$$target.tar.gz.sha256"); \
		test -n "$$sha" || { echo "Error: no checksum for $$target" >&2; exit 1; }; \
		key=$$(printf 'SHA_%s' "$$target" | tr 'a-z-' 'A-Z_'); \
		expressions="$$expressions -e s/$$key/$$sha/g"; \
	done; \
	sed $$expressions packaging/homebrew/$(BIN).rb.in > "$(HOMEBREW_FORMULA)"; \
	echo "Wrote $(HOMEBREW_FORMULA) for $$version"

# Commit the rendered formula to rvben/homebrew-tap with the deploy key in
# HOMEBREW_TAP_DEPLOY_KEY. DRY_RUN=true clones the tap read-only over HTTPS,
# shows the change and stops before writing any key, committing or pushing.
homebrew-publish: homebrew-formula
	@set -e; \
	tap=$$(mktemp -d); \
	if [ "$(DRY_RUN)" = "true" ]; then \
		git clone -q --depth 1 $(HOMEBREW_TAP_DRY_RUN) "$$tap"; \
		mkdir -p "$$tap/Formula"; \
		cp "$(HOMEBREW_FORMULA)" "$$tap/Formula/$(BIN).rb"; \
		git -C "$$tap" add Formula/$(BIN).rb; \
		git -C "$$tap" diff --cached --stat; \
		rm -rf "$$tap"; \
		echo "Dry run: nothing committed or pushed"; \
		exit 0; \
	fi; \
	test -n "$$HOMEBREW_TAP_DEPLOY_KEY" || { echo "Error: HOMEBREW_TAP_DEPLOY_KEY is required" >&2; exit 1; }; \
	mkdir -p ~/.ssh; \
	echo "$$HOMEBREW_TAP_DEPLOY_KEY" > ~/.ssh/id_ed25519; \
	chmod 600 ~/.ssh/id_ed25519; \
	ssh-keyscan -t ed25519 github.com >> ~/.ssh/known_hosts 2>/dev/null; \
	git clone $(HOMEBREW_TAP) "$$tap"; \
	mkdir -p "$$tap/Formula"; \
	cp "$(HOMEBREW_FORMULA)" "$$tap/Formula/$(BIN).rb"; \
	cd "$$tap"; \
	git config user.name "github-actions[bot]"; \
	git config user.email "github-actions[bot]@users.noreply.github.com"; \
	git add Formula/$(BIN).rb; \
	git diff --cached --quiet || git commit -m "Update $(BIN) to $(RELEASE_VERSION)"; \
	git push
