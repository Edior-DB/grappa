ZIG ?= zig
BUILD_DIR ?= build
# How many fixtures and book examples run at a time; JOBS=1 runs them one at a time, as before.
JOBS ?= 4
SOURCES := $(wildcard src/*.zig src/hosted/*.zig)
# Fixtures that compile or build (run-native, build, build-cup) and dominate
# the suite's wall time; `make test-quick` leaves them out.
COMPILED_FIXTURES := test_compiled_cups test_static_extensions test_cups test_hosted test_shared
QUICK := $(foreach fixture,$(COMPILED_FIXTURES),-k not $(fixture)) -k not run-native

.PHONY: all test test-quick test-changed site site-preview
all: $(BUILD_DIR)/grappa

# The runtime of `build --shared`, which grappa otherwise builds at first use.
.PHONY: shared
shared: $(BUILD_DIR)/grappa
	ZIG_GLOBAL_CACHE_DIR="$(abspath $(BUILD_DIR)/zig-global)" $(BUILD_DIR)/grappa build --shared

$(BUILD_DIR)/grappa: $(SOURCES) Makefile
	mkdir -p "$(BUILD_DIR)"
	$(ZIG) build-exe src/main.zig -lc $(shell pkg-config --libs ncursesw) -O ReleaseSafe --cache-dir "$(BUILD_DIR)/zig-cache" --global-cache-dir "$(BUILD_DIR)/zig-global" -femit-bin="$@"

test: $(BUILD_DIR)/grappa
	$(ZIG) test src/binder.zig
	$(ZIG) test src/runtime.zig -lc
	$(ZIG) test src/line_editor.zig -lc
	$(ZIG) test src/show.zig -lc
	GRAPPA_TEST_JOBS=$(JOBS) ZIG_GLOBAL_CACHE_DIR="$(abspath $(BUILD_DIR)/zig-global)" python3 tests/compatibility.py "$(BUILD_DIR)/grappa"
	ZIG_GLOBAL_CACHE_DIR="$(abspath $(BUILD_DIR)/zig-global)" python3 tests/tui_ncurses.py "$(BUILD_DIR)/grappa"
	GRAPPA_TEST_JOBS=$(JOBS) python3 tests/book.py "$(BUILD_DIR)/grappa"

# Only what the files changed since BASE (default HEAD) affect. Not the suite.
BASE ?= HEAD
test-changed: $(BUILD_DIR)/grappa
	GRAPPA_TEST_JOBS=$(JOBS) ZIG_GLOBAL_CACHE_DIR="$(abspath $(BUILD_DIR)/zig-global)" python3 tests/compatibility.py "$(BUILD_DIR)/grappa" --changed "$(BASE)"

# The static site (plans/site.md): docs/ and _site/ are build output.
# The generator is a program of its own: `make site` compiles it once and
# runs the executable, so the site build needs no interpreter at run time.
$(BUILD_DIR)/generate: $(BUILD_DIR)/grappa site/generate.pn $(wildcard site/cups/*.pn)
	$(BUILD_DIR)/grappa build site/generate.pn -o "$@"

site: $(BUILD_DIR)/generate
	rm -rf docs _site
	mkdir -p docs _site
	$(BUILD_DIR)/generate BOOK.md docs _site

site-preview: site
	cd _site && python3 -m http.server 8000

# The interpreter-only half: no run-native or build fixtures. Pass
# GRAPPA_TEST_FILTER=<substring> to run a single fixture in seconds.
test-quick: $(BUILD_DIR)/grappa
	$(ZIG) test src/binder.zig
	$(ZIG) test src/runtime.zig -lc
	$(ZIG) test src/line_editor.zig -lc
	$(ZIG) test src/show.zig -lc
	GRAPPA_TEST_JOBS=$(JOBS) ZIG_GLOBAL_CACHE_DIR="$(abspath $(BUILD_DIR)/zig-global)" python3 tests/compatibility.py "$(BUILD_DIR)/grappa" $(QUICK)
	ZIG_GLOBAL_CACHE_DIR="$(abspath $(BUILD_DIR)/zig-global)" python3 tests/tui_ncurses.py "$(BUILD_DIR)/grappa" $(QUICK)
	GRAPPA_TEST_JOBS=$(JOBS) python3 tests/book.py "$(BUILD_DIR)/grappa"

# The editor folders under editors/, checked against the lexer. Not in `test`.
.PHONY: test-editors
test-editors: $(BUILD_DIR)/grappa
	ZIG="$(ZIG)" python3 tests/editors.py "$(BUILD_DIR)/grappa"
