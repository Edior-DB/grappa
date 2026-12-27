//! Minimal wide-character ncurses bindings for the built-in TUI backend.
//!
//! This module intentionally declares the C API with `extern` functions and
//! variables instead of importing the headers, so neither the interpreter
//! build nor generated native builds need ncurses `--cflags`. Signatures are
//! taken from `/usr/include/ncursesw/ncurses.h`.
//!
//! Threading: every binding here touches process-wide curses state. Call them
//! only from the UI (main) thread, as required by `plans/tui.md`.

pub const Window = opaque {};

/// glibc and musl both assign `LC_ALL` the category value 6.
pub const LC_ALL: c_int = 6;

pub const OK: c_int = 0;
pub const ERR: c_int = -1;

/// `get_wch` returns `KEY_CODE_YES` when the value is a key code rather than
/// a character.
pub const KEY_CODE_YES: c_int = 0o400;
pub const KEY_MIN: c_int = 0o401;
pub const KEY_MAX: c_int = 0o777;
/// Terminal resize pseudo-key. `KEY_MIN..KEY_MAX` are function keys; the UI
/// loop posts the rest under their spec names or spends them on a table view
/// (`plans/tui-views.md` §2, §4); everything unrecognized is still ignored.
pub const KEY_RESIZE: c_int = 0o632;
/// ncurses maps both the DEL byte and the backspace key to this code; the UI
/// loop posts it as `\x08` so either terminal convention edits the input line.
pub const KEY_BACKSPACE: c_int = 0o407;
/// Navigation and editing keys, verified against `ncurses.h`.
pub const KEY_DOWN: c_int = 0o402;
pub const KEY_UP: c_int = 0o403;
pub const KEY_LEFT: c_int = 0o404;
pub const KEY_RIGHT: c_int = 0o405;
pub const KEY_HOME: c_int = 0o406;
pub const KEY_F0: c_int = 0o410;
pub const KEY_DC: c_int = 0o512;
pub const KEY_IC: c_int = 0o513;
pub const KEY_NPAGE: c_int = 0o522;
pub const KEY_PPAGE: c_int = 0o523;
pub const KEY_ENTER: c_int = 0o527;
pub const KEY_END: c_int = 0o550;

// libc: must run before `initscr` so the wide-character conversions use the
// user's locale.
pub extern "c" fn setlocale(category: c_int, locale: [*:0]const u8) ?[*:0]u8;

pub extern "c" fn initscr() ?*Window;
pub extern "c" fn endwin() c_int;
pub extern "c" fn isendwin() bool;
pub extern "c" fn noecho() c_int;
pub extern "c" fn raw() c_int;
pub extern "c" fn keypad(window: ?*Window, enabled: bool) c_int;
pub extern "c" fn timeout(milliseconds: c_int) void;
pub extern "c" fn get_wch(character: *u32) c_int;
pub extern "c" fn curs_set(visibility: c_int) c_int;
pub extern "c" fn clear() c_int;
pub extern "c" fn erase() c_int;
pub extern "c" fn refresh() c_int;
pub extern "c" fn resizeterm(rows: c_int, columns: c_int) c_int;

pub extern "c" fn mvwaddwstr(window: ?*Window, row: c_int, column: c_int, text: [*:0]const u32) c_int;
pub extern "c" fn mvwaddnstr(window: ?*Window, row: c_int, column: c_int, text: [*]const u8, length: c_int) c_int;

pub extern "c" var stdscr: ?*Window;
pub extern "c" var COLS: c_int;
pub extern "c" var LINES: c_int;

/// A curses SCREEN, started with `newterm` and released with `delscreen`
/// after `endwin`, so a terminal without terminfo fails the session cleanly
/// instead of aborting inside curses.
pub const Screen = opaque {};

/// C `FILE*`, as `newterm` takes the output and input streams.
pub const FILE = opaque {};

pub extern "c" fn newterm(terminal_type: ?[*:0]const u8, out: ?*FILE, in: ?*FILE) ?*Screen;
pub extern "c" fn delscreen(screen: ?*Screen) void;
pub extern "c" var stdin: ?*FILE;
pub extern "c" var stdout: ?*FILE;

// Colors. `has_colors` gates `start_color`; `use_default_colors` lets a
// component of -1 mean the terminal default.
pub extern "c" fn has_colors() bool;
pub extern "c" fn start_color() c_int;
pub extern "c" fn use_default_colors() c_int;
pub extern "c" fn init_pair(pair: c_int, foreground: c_int, background: c_int) c_int;
pub extern "c" var COLOR_PAIRS: c_int;

// Attributes. On this LP64 install ncurses.h defines `chtype` as `unsigned`;
// the bits are `NCURSES_BITS(mask, shift) = mask << (shift + 8)`.
pub const chtype = c_uint;
pub const A_STANDOUT: chtype = 0x1_0000;
pub const A_UNDERLINE: chtype = 0x2_0000;
pub const A_REVERSE: chtype = 0x4_0000;
pub const A_DIM: chtype = 0x10_0000;
pub const A_BOLD: chtype = 0x20_0000;
pub const A_COLOR: chtype = 0xff00;

pub extern "c" fn attron(attributes: chtype) c_int;
pub extern "c" fn attroff(attributes: chtype) c_int;

/// The pair number packed into a `chtype` as its `A_COLOR` bits.
pub fn COLOR_PAIR(pair: c_int) chtype {
    return @as(chtype, @intCast(pair)) << 8 & A_COLOR;
}
