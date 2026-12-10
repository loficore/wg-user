# wg-user build orchestration
# Use: make build / make test / make clean / make package / make verify

SHELL := /bin/bash
ROOT_DIR := $(shell pwd)
SCRIPTS  := $(ROOT_DIR)/scripts
BIN      := $(ROOT_DIR)/bin
DIST     := $(ROOT_DIR)/dist
VERSION  := $(shell sed -n 's/^version=//p' $(ROOT_DIR)/module.prop)

ARCHS := arm64-v8a armeabi-v7a x86_64 x86
GOWBINS := $(addprefix $(BIN)/,$(addsuffix /wg-user,$(ARCHS)))
WEBUI_DIR := $(ROOT_DIR)/webui
WEBROOT := $(ROOT_DIR)/webroot

# Files that make up the distributable module zip.
# NOTE: etc/wireproxy.conf and etc/tunnel.conf* are deliberately absent —
# they hold real keys. customize.sh seeds them from the example (or keeps
# the copy already on the device).
PKG_FILES := module.prop customize.sh uninstall.sh sepolicy.rule service.sh wg-user common/ etc/wireproxy.conf.example webroot/ bin/arm64-v8a bin/armeabi-v7a bin/x86_64 bin/x86 README.md LICENSE docs/INSTALL.md docs/CONFIG.md docs/TUNNEL-SERVER.md docs/CHANGELOG.md docs/ARCHITECTURE.md

# Entries the archive must contain. PKG_FILES is hand-maintained and `zip -r`
# exits 0 when a named entry is missing (it just leaves it out), so an omission
# would ship silently; check-archive asserts the result. Paths are relative to
# the archive root, exactly as zipinfo -1 prints them. The list is deliberately
# runtime-only: docs/, LICENSE and sepolicy.rule are packaged but not asserted
# (a missing doc degrades the package, a missing script/binary breaks it).
# common/watchdog.sh is required because service.sh copies it to
# wg-user-reload at boot and aborts under `set -eu` when that copy fails.
PKG_REQUIRED := module.prop wg-user service.sh customize.sh uninstall.sh \
	common/util.sh common/abi.sh common/watchdog.sh \
	webroot/app.js webroot/index.html \
	etc/wireproxy.conf.example \
	bin/arm64-v8a/wg-user bin/armeabi-v7a/wg-user \
	bin/x86_64/wg-user bin/x86/wg-user

.PHONY: build build-go test test-race webui webui-clean clean check-bins check-archive package package-only verify interop help FORCE

help:
	@echo "make build      - cross-compile the single wg-user binary for 4 arches"
	@echo "make build-go   - same as build (kept for CI compatibility)"
	@echo "make test       - go vet + go test"
	@echo "make test-race  - go test -race ./... (needs cgo/gcc)"
	@echo "make webui      - rebuild the Preact+Tailwind KSU WebUI (needs node)"
	@echo "make clean      - remove build artifacts"
	@echo "make package    - zip the module for distribution (after build)"
	@echo "make verify     - shell syntax checks + the CLI/install/watchdog/archive suites"
	@echo "make interop    - run the tests against the real wstunnel v11 server (needs $(BIN)/interop/wstunnel)"

build: build-go

build-go: $(GOWBINS)
	@sh $(ROOT_DIR)/test/shell/build_test.sh

# One cross-compile per arch. build.sh loops over all four when ARCH is unset;
# the pattern rule builds just the arch it was asked for.
#
# FORCE: Go does its own dependency tracking inside the build cache, and make
# cannot see the package graph, so every build re-runs the cross-compile
# instead of calling a stale bin/<arch>/wg-user up to date.
$(BIN)/%/wg-user: FORCE $(SCRIPTS)/build.sh
	ARCH=$* bash $(SCRIPTS)/build.sh

test:
	go vet ./... && go test ./...

# The race detector needs cgo (a C compiler); CI's ubuntu runner has gcc.
# It rebuilds every package with instrumentation, so it is slower than
# `make test` and runs as its own CI step.
test-race:
	go test -race ./...

webui:
	@echo "==> building Preact + TypeScript + Tailwind WebUI -> $(WEBROOT)..."
	@cd $(WEBUI_DIR) && pnpm install --frozen-lockfile
	@cd $(WEBUI_DIR) && pnpm run check

webui-clean:
	rm -f $(WEBROOT)/app.js $(WEBROOT)/index.html $(WEBROOT)/style.css

# NOTE: this deliberately does not run webui-clean. webroot/app.js, index.html
# and style.css are tracked in git and shipped in the module zip, and make build
# does not regenerate them, so wiping them here would record three deletions of
# files the module cannot do without. Rebuild the bundle explicitly with
# `make webui` (or `make webui-clean` to drop it on purpose).
clean:
	rm -rf $(BIN)/*/wg-user $(BIN)/interop $(DIST)

# zip exits 0 when a named entry is missing, it just leaves it out — so a
# package run after `make clean` would "succeed" with empty bin/<arch>/ dirs.
# Refuse to build an archive unless all four cross-compiles are present.
check-bins:
	@missing=""; \
	for b in $(GOWBINS); do \
	    if [ ! -f "$$b" ] || [ ! -x "$$b" ]; then missing="$$missing $$b"; fi; \
	done; \
	if [ -n "$$missing" ]; then \
	    echo "ERROR: cannot package, missing wg-user binaries:$$missing"; \
	    echo "       run 'make build' first (or 'make package', which builds)."; \
	    exit 1; \
	fi

# Assert the archive just written has every required entry. Runs after the zip
# step (zip exits 0 for a missing PKG_FILES entry). If only the tar fallback
# exists (no `zip`, hence no archive tool at all) the check is reported, not
# attempted. zipinfo is not implied by `zip`: Debian/Ubuntu package it in
# `unzip`, so fall back to `unzip -Z1` and fail with an install hint rather than
# a bare "command not found".
check-archive:
	@set -e; \
	zip="$(DIST)/wg-user-$(VERSION).zip"; \
	tarball="$(DIST)/wg-user-$(VERSION).tar.gz"; \
	if [ ! -f "$$zip" ]; then \
	    if [ -f "$$tarball" ]; then \
	        echo "  archive check: SKIPPED ($$tarball; check assumes a zip)"; \
	        exit 0; \
	    fi; \
	    echo "ERROR: no archive in $(DIST)"; \
	    exit 1; \
	fi; \
	if command -v zipinfo >/dev/null 2>&1; then \
	    listing=$$(zipinfo -1 "$$zip"); \
	elif command -v unzip >/dev/null 2>&1; then \
	    listing=$$(unzip -Z1 "$$zip"); \
	else \
	    echo "ERROR: cannot inspect $$zip: neither zipinfo nor unzip is installed."; \
	    echo "       Install unzip (it provides zipinfo) or package on a host that has it."; \
	    exit 1; \
	fi; \
	missing=""; \
	for e in $(PKG_REQUIRED); do \
	    printf '%s\n' "$$listing" | grep -Fqx "$$e" || missing="$$missing $$e"; \
	done; \
	if [ -n "$$missing" ]; then \
	    echo "ERROR: $$zip is missing mandatory entries:"; \
	    for e in $$missing; do echo "         $$e"; done; \
	    echo "       Fix PKG_FILES in the Makefile and re-run 'make package'."; \
	    rm -f "$$zip"; \
	    exit 1; \
	fi; \
	echo "  archive check: all $(words $(PKG_REQUIRED)) required entries present in $$zip"

package: build check-bins webui
	@echo "==> packaging wg-user v$(VERSION)..."
	@mkdir -p $(DIST)
	@# Start from a clean archive: `zip -r` updates an existing one, so an entry
	@# that left PKG_FILES would otherwise survive inside the new package.
	@# -9 is worth it here: four static ~9 MB binaries dominate the archive and a
	@# one-off build can afford the extra deflate level (~100 KB smaller).
	@rm -f $(DIST)/wg-user-$(VERSION).zip $(DIST)/wg-user-$(VERSION).tar.gz
	@cd $(ROOT_DIR) && zip -9 -r $(DIST)/wg-user-$(VERSION).zip $(PKG_FILES) 2>/dev/null || \
	  (echo "zip not found, trying tar:" && tar czf $(DIST)/wg-user-$(VERSION).tar.gz $(PKG_FILES))
	@$(MAKE) --no-print-directory check-archive
	@ls -lh $(DIST)

# Same archive, but without re-running the cross-compiles. Use after
# touching only webui/ or docs/.
package-only: check-bins webui
	@echo "==> packaging wg-user v$(VERSION) (no rebuild)..."
	@mkdir -p $(DIST)
	@rm -f $(DIST)/wg-user-$(VERSION).zip $(DIST)/wg-user-$(VERSION).tar.gz
	@cd $(ROOT_DIR) && zip -9 -r $(DIST)/wg-user-$(VERSION).zip $(PKG_FILES) 2>/dev/null || \
	  (echo "zip not found, trying tar:" && tar czf $(DIST)/wg-user-$(VERSION).tar.gz $(PKG_FILES))
	@$(MAKE) --no-print-directory check-archive
	@ls -lh $(DIST)

# No Go toolchain and no built binaries required: syntax-check every script
# with the interpreter named in its shebang, then run the shell suites (CLI,
# installer/uninstaller, watchdog and the archive check). Every suite is named
# explicitly and must exist: a renamed or deleted suite fails here instead of
# being skipped, because a gate that silently disappears is worse than no gate.
verify:
	@echo "==> syntax checks (interpreter from the shebang)..."
	@ok=0; fail=0; \
	for f in customize.sh uninstall.sh service.sh wg-user scripts/*.sh common/*.sh test/shell/*.sh; do \
	    [ -f "$$f" ] || continue; \
	    interp=sh; \
	    if head -n 1 "$$f" | grep -q bash; then interp=bash; fi; \
	    if command -v $$interp >/dev/null 2>&1 && $$interp -n "$$f" 2>/dev/null; then \
	        echo "  ok: $$f ($$interp)"; ok=$$((ok+1)); \
	    else \
	        echo "  FAIL: $$f ($$interp)"; $$interp -n "$$f"; fail=$$((fail+1)); \
	    fi; \
	done; \
	if [ $$fail -gt 0 ]; then echo "$$fail file(s) failed syntax"; exit 1; fi
	@echo "==> shell tests..."
	@for t in test/shell/cli_test.sh test/shell/install_test.sh test/shell/watchdog_test.sh test/shell/archive_test.sh; do \
	    if [ -f "$$t" ]; then echo "  running $$t"; sh "$$t" || exit 1; \
	    else echo "  MISSING: $$t (a suite may not be skipped)"; exit 1; fi; \
	done
	@echo "==> toolchain pin..."
	@set -e; \
	tv=""; \
	if [ -f .tool-versions ]; then \
	    tv=$$(sed -n 's/^golang[[:space:]][[:space:]]*//p' .tool-versions | head -n 1); \
	fi; \
	if [ ! -f .tool-versions ]; then \
	    echo "ERROR: .tool-versions is missing; it is the source of truth for the Go pin."; \
	    exit 1; \
	fi; \
	if [ -z "$$tv" ]; then \
	    echo "ERROR: .tool-versions has no 'golang <version>' line, so .go-version cannot be checked."; \
	    echo "       add one (e.g. 'golang 1.26.5') or fix the line that is already there."; \
	    exit 1; \
	fi; \
	if [ ! -f .go-version ]; then \
	    echo "ERROR: .go-version is missing; .tool-versions pins golang $$tv."; \
	    echo "       create it with: printf '%s\n' '$$tv' > .go-version"; \
	    exit 1; \
	fi; \
	gv=$$(cat .go-version); \
	if [ ! -s .go-version ] || [ -z "$$gv" ]; then \
	    echo "ERROR: .go-version is empty; it must hold the golang version from .tool-versions ($$tv)."; \
	    echo "       fix it with: printf '%s\n' '$$tv' > .go-version"; \
	    exit 1; \
	fi; \
	if [ "$$gv" != "$$tv" ]; then \
	    echo "ERROR: Go version mismatch."; \
	    echo "       .tool-versions golang = $$tv"; \
	    echo "       .go-version           = $$gv"; \
	    echo "       keep both in sync: setup-go reads .go-version, so a drift here"; \
	    echo "       builds CI against a different toolchain than the local one."; \
	    exit 1; \
	fi; \
	echo "  ok: .go-version ($$gv) matches .tool-versions golang ($$tv)"

# Interoperability tests against the official wstunnel v11 server. The binary is
# scratch (bin/interop/ is git-ignored); fetch it with the commands printed when
# it is missing. Pass WSTUNNEL_SERVER_BIN to use a different build.
#
# Fetch commands are inline (not a download target) because this is a manual,
# local-only step. Note the asset name: v11.0.0 names its Linux x86_64 build
# wstunnel_11.0.0_linux_amd64.tar.gz (the older wstunnel-v11.0.0-x86_64-... form
# 404s), the tarball stores the binary without the exec bit (hence chmod), and
# the checksum is the verified SHA-256 of that tarball.
#
# -count=1 is required: the test cache does not see the server binary (it is
# exec'd, not read through the instrumented file APIs) and WSTUNNEL_SERVER_BIN
# keeps the same path when the pinned server is swapped, so a cached PASS would
# defeat exactly the drift check this target exists to be.
interop:
	@if [ ! -x "$${WSTUNNEL_SERVER_BIN:-$(BIN)/interop/wstunnel}" ]; then \
	    echo "missing wstunnel v11.0.0 server binary ($${WSTUNNEL_SERVER_BIN:-$(BIN)/interop/wstunnel}); fetch it with:"; \
	    echo "  mkdir -p $(BIN)/interop && curl -fsSL -o /tmp/wstunnel.tar.gz \\"; \
	    echo "    https://github.com/erebe/wstunnel/releases/download/v11.0.0/wstunnel_11.0.0_linux_amd64.tar.gz"; \
	    echo "  echo '9708a99717b5a951453c2ff7c14c25d3418d02ca7fcb96fdb382a8f2083bab5e  /tmp/wstunnel.tar.gz' | sha256sum -c -"; \
	    echo "  tar -xzf /tmp/wstunnel.tar.gz -C $(BIN)/interop wstunnel && chmod +x $(BIN)/interop/wstunnel"; \
	    exit 1; \
	fi
	@WSTUNNEL_SERVER_BIN=$${WSTUNNEL_SERVER_BIN:-$(BIN)/interop/wstunnel} \
	    go test -tags interop ./internal/wstunnel -run Interop -v -count=1
