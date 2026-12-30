ZIG ?= zig
# Caches go to BUILD_DIR, executables to BIN_DIR.
BUILD_DIR ?= build
BIN_DIR ?= bin
# How many fixtures and book examples run at a time; JOBS=1 runs them one at a time, as before.
JOBS ?= 4
SOURCES := $(wildcard core/*.zig core/hosted/*.zig)
# Fixtures that compile or build (run-native, build, build-cup) and dominate
# the suite's wall time; `make test-quick` leaves them out.
COMPILED_FIXTURES := test_compiled_cups test_static_extensions test_cups test_hosted test_shared test_home_cups test_installed_cups test_install test_install_git test_build_cups
QUICK := $(foreach fixture,$(COMPILED_FIXTURES),-k not $(fixture)) -k not run-native

.PHONY: all test test-quick test-changed site site-preview
all: shared cups

# What keeps a build in this tree: the shell's GRAPPA_HOME is overridden, and a
# libgrappa.so already in the user's data folder does not count.
IN_TREE = GRAPPA_HOME="$(CURDIR)" XDG_DATA_HOME=/nonexistent/grappa-data ZIG_GLOBAL_CACHE_DIR="$(abspath $(BUILD_DIR)/zig-global)"

# The runtime of `build --shared`, which grappa otherwise builds at first use.
# Into this tree's lib/.
.PHONY: shared
shared: $(BIN_DIR)/grappa
	$(IN_TREE) $(BIN_DIR)/grappa build --shared

# The cups of cups/, ext/ and core/cups/, into lib/, after the runtime.
.PHONY: cups
cups: shared
	$(IN_TREE) $(BIN_DIR)/grappa build-cup --shared

$(BIN_DIR)/grappa: $(SOURCES) Makefile
	mkdir -p "$(BUILD_DIR)" "$(BIN_DIR)"
	$(ZIG) build-exe core/main.zig -lc $(shell pkg-config --libs ncursesw) -O ReleaseSafe --cache-dir "$(BUILD_DIR)/zig-cache" --global-cache-dir "$(BUILD_DIR)/zig-global" -femit-bin="$@"

test: $(BIN_DIR)/grappa
	$(ZIG) test core/binder.zig
	$(ZIG) test core/runtime.zig -lc
	$(ZIG) test core/line_editor.zig -lc
	$(ZIG) test core/show.zig -lc
	GRAPPA_TEST_JOBS=$(JOBS) ZIG_GLOBAL_CACHE_DIR="$(abspath $(BUILD_DIR)/zig-global)" python3 tests/compatibility.py "$(BIN_DIR)/grappa"
	ZIG_GLOBAL_CACHE_DIR="$(abspath $(BUILD_DIR)/zig-global)" python3 tests/tui_ncurses.py "$(BIN_DIR)/grappa"
	GRAPPA_TEST_JOBS=$(JOBS) python3 tests/book.py "$(BIN_DIR)/grappa"

# Only what the files changed since BASE (default HEAD) affect. Not the suite.
BASE ?= HEAD
test-changed: $(BIN_DIR)/grappa
	GRAPPA_TEST_JOBS=$(JOBS) ZIG_GLOBAL_CACHE_DIR="$(abspath $(BUILD_DIR)/zig-global)" python3 tests/compatibility.py "$(BIN_DIR)/grappa" --changed "$(BASE)"

# The static site (plans/site.md): docs/ and _site/ are build output.
# The generator is a program of its own: `make site` compiles it once and
# runs the executable, so the site build needs no interpreter at run time.
$(BIN_DIR)/grappa-site: $(BIN_DIR)/grappa site/generate.pn $(wildcard site/cups/*.pn)
	$(BIN_DIR)/grappa build site/generate.pn -o "$@"

site: $(BIN_DIR)/grappa-site
	rm -rf docs _site
	mkdir -p docs _site
	$(IN_TREE) $(BIN_DIR)/grappa site BOOK.md docs _site

site-preview: site
	cd _site && python3 -m http.server 8000

# The interpreter-only half: no run-native or build fixtures. Pass
# GRAPPA_TEST_FILTER=<substring> to run a single fixture in seconds.
test-quick: $(BIN_DIR)/grappa
	$(ZIG) test core/binder.zig
	$(ZIG) test core/runtime.zig -lc
	$(ZIG) test core/line_editor.zig -lc
	$(ZIG) test core/show.zig -lc
	GRAPPA_TEST_JOBS=$(JOBS) ZIG_GLOBAL_CACHE_DIR="$(abspath $(BUILD_DIR)/zig-global)" python3 tests/compatibility.py "$(BIN_DIR)/grappa" $(QUICK)
	ZIG_GLOBAL_CACHE_DIR="$(abspath $(BUILD_DIR)/zig-global)" python3 tests/tui_ncurses.py "$(BIN_DIR)/grappa" $(QUICK)
	GRAPPA_TEST_JOBS=$(JOBS) python3 tests/book.py "$(BIN_DIR)/grappa"

# The book again, by a program in Grappa: tests/book.pn answers as book.py does.
# It loads the `async` cup, so the cups are built first. Not in `test`.
.PHONY: test-book
test-book: cups
	GRAPPA_TEST_JOBS=$(JOBS) $(IN_TREE) $(BIN_DIR)/grappa run tests/book.pn -- "$(BIN_DIR)/grappa"

# The editor folders under editors/, checked against the lexer. Not in `test`.
.PHONY: test-editors
test-editors: $(BIN_DIR)/grappa
	ZIG="$(ZIG)" python3 tests/editors.py "$(BIN_DIR)/grappa"
