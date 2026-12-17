# Build and install flashtex.el's programs without Nix.
#
#   make            fetch FlashTeX, apply patches/, build the engine host
#   make install    install the host and the viewer under PREFIX
#   make uninstall
#
# Needs git, a Rust toolchain (cargo), a C compiler and make.  The host
# reads TeX Live through the kpsewhich on PATH when it runs.

PREFIX ?= $(HOME)/.local
BINDIR ?= $(PREFIX)/bin
# The host finds its string pool beside its own executable.
LIBEXECDIR ?= $(PREFIX)/libexec/flashtex
BUILD ?= build
CARGO ?= cargo

FLASHTEX_URL := https://github.com/flash-tex/flashtex.git
FLASHTEX_REV := $(shell sed -n 's/.*"rev": *"\([0-9a-f]*\)".*/\1/p' nix/flashtex-source.json)
SOURCE := $(BUILD)/flashtex
HOST := $(SOURCE)/target/release/flashtex-host

.PHONY: all install install-host install-viewer uninstall clean

all: $(HOST)

$(SOURCE)/.patched: nix/flashtex-source.json $(wildcard patches/*.patch)
	rm -rf $(SOURCE)
	git init -q $(SOURCE)
	git -C $(SOURCE) fetch -q --depth 1 $(FLASHTEX_URL) $(FLASHTEX_REV)
	git -C $(SOURCE) checkout -q FETCH_HEAD
	for p in $(sort $(wildcard patches/*.patch)); do git -C $(SOURCE) apply $(CURDIR)/$$p || exit 1; done
	touch $@

$(HOST): $(SOURCE)/.patched
	cd $(SOURCE) && $(CARGO) build --release --locked -p flashtex-engine --bin flashtex-host

install: install-host install-viewer

install-host: $(HOST)
	install -Dm755 $(HOST) $(DESTDIR)$(LIBEXECDIR)/flashtex-host
	install -Dm644 $(SOURCE)/crates/flashtex-engine/pdftex.pool $(DESTDIR)$(LIBEXECDIR)/pdftex.pool
	mkdir -p $(DESTDIR)$(BINDIR)
	rm -f $(DESTDIR)$(BINDIR)/flashtex-host  # (older installs: a link to the binary)
	sed 's|@LIBEXECDIR@|$(LIBEXECDIR)|' bin/flashtex-host.in > $(DESTDIR)$(BINDIR)/flashtex-host
	chmod 755 $(DESTDIR)$(BINDIR)/flashtex-host

install-viewer:
	install -Dm755 viewer/flashtex-viewer.py $(DESTDIR)$(BINDIR)/flashtex-viewer

uninstall:
	rm -f $(DESTDIR)$(BINDIR)/flashtex-host $(DESTDIR)$(BINDIR)/flashtex-viewer
	rm -rf $(DESTDIR)$(LIBEXECDIR)

clean:
	rm -rf $(BUILD)
