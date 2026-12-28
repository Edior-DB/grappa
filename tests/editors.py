"""Checks the editor folders under editors/ against Grappa itself.

Colours are compared, byte by byte, with the tokens of `tokenize` in
core/frontend.zig, for every .pn file of the repository, every ```grappa block
of BOOK.md and tests/editors/tricky.pn: Vim's in a headless Neovim, VS Code's
with the TextMate engine inside an installed VS Code, which is only read.

Usage: python3 tests/editors.py bin/grappa
"""

import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
GRAPPA = Path(sys.argv[1]).resolve()
HERE = ROOT / "tests" / "editors"
VIM = ROOT / "editors" / "vim"
CODE = Path(os.getenv("VSCODE_RESOURCES", "/usr/share/code/resources/app"))

# Words the editors colour beyond the reserved ones; all are ordinary messages.
KEYWORDS = set("if elsif else while loop return break continue load export extend async await "
               "Class Mixin say print raise self".split())
# Lines of repository files that `gg=G` moves, with the reason.
INDENT_EXCEPTIONS = {
    # The chain under `text` is indented as one expression, but a newline ends a
    # statement in Grappa, so each line is its own and sits at the block's level.
    "site/cups/escape.pn": [15, 16, 17, 18, 19],
    # Aligned one column inside a `(`, not by shiftwidth.
    "site/probe.pn": [13],
}

failures = []


def run(args, limit=20, **options):
    return subprocess.run([str(a) for a in args], capture_output=True, timeout=limit, **options)


def check(condition, message):
    if not condition:
        failures.append(message)


def sources(scratch):
    listed = run(["git", "ls-files", "-co", "--exclude-standard", "*.pn"], cwd=ROOT, check=True).stdout.decode().split()
    files = [ROOT / name for name in listed]
    book = re.findall(r"^```grappa[ \t]*\n(.*?)^```[ \t]*$", (ROOT / "BOOK.md").read_text(), re.S | re.M)
    for number, block in enumerate(book, 1):
        path = scratch / f"book-{number:03}.pn"
        path.write_text(block)
        files.append(path)
    return files, len(listed), len(book)


def lexer(scratch, files):
    tool = scratch / "tokens"
    run([os.getenv("ZIG", "zig"), "build-exe", "--dep", "frontend", f"-Mroot={HERE / 'tokens.zig'}",
         f"-Mfrontend={ROOT / 'core' / 'frontend.zig'}", "--cache-dir", ROOT / "build" / "zig-cache",
         "--global-cache-dir", ROOT / "build" / "zig-global", f"-femit-bin={tool}"], limit=120, check=True)
    tokens = {}
    for line in run([tool, *files], check=True).stdout.decode().splitlines():
        kind, _, rest = line.partition(" ")
        if kind == "F":
            current = tokens[rest] = []
        elif kind == "E":
            failures.append(f"the lexer rejects a test file: {rest}")
        else:
            start, end = rest.split()
            current.append((kind, int(start), int(end)))
    return tokens


def expected(data, tokens):
    """(start, end, class) for every token; `word` is any uncoloured name."""
    code = [t for t in tokens if t[0] != "comment"]
    text = [data[s:e].decode() for _, s, e in code]
    result = []
    for kind, start, end in tokens:
        word = data[start:end].decode()
        if kind == "comment":
            group = "comment"
        elif kind in ("string", "path"):
            group = kind
        elif kind in ("integer", "decimal"):
            group = "number"
        elif kind in ("nil", "yes", "no"):
            group = "constant"
        elif kind in ("logical_and", "logical_or", "not", "catch_op") and word[0].isalpha():
            group = "reserved"
        elif kind == "identifier":
            at = code.index((kind, start, end))
            alias = (word == "as" and 0 < at < len(code) - 1 and code[at - 1][0] == "string"
                     and code[at + 1][0] == "identifier")
            group = ("keyword" if word in KEYWORDS or alias else "global" if "A" <= word[0] <= "Z" else "word")
        else:
            group = "punctuation"
        result.append((start, end, group))
    return result


VIM_CLASSES = {"Comment": "comment", "String": "string", "StringStart": "string", "StringEnd": "string",
               "Quote": "string", "Escape": "string", "Number": "number", "Path": "path",
               "Constant": "constant", "Logical": "reserved", "Conditional": "keyword", "Repeat": "keyword",
               "Statement": "keyword", "Keyword": "keyword", "Class": "keyword", "Builtin": "keyword",
               "Self": "keyword", "Global": "global", "Word": "word", "Operator": "punctuation", "": "none"}
SCOPE_CLASSES = [("comment.", "comment"), ("string.", "string"), ("constant.character.escape", "string"),
                 ("constant.numeric", "number"), ("variable.other.member.path", "path"),
                 ("constant.language", "constant"), ("keyword.operator.word", "reserved"),
                 ("keyword.operator", "punctuation"), ("keyword.", "keyword"), ("support.", "keyword"),
                 ("variable.language", "keyword"), ("variable.other.global", "global")]


def compare(editor, path, data, tokens, colours):
    """`colours` holds the class the editor gives each byte of the file."""
    covered = bytearray(len(data))
    for start, end, group in expected(data, tokens):
        covered[start:end] = b"\1" * (end - start)
        # Newlines inside strings have no colour in either editor.
        got = {colours[i] for i in range(start, end) if data[i] not in b"\r\n"}
        allowed = {group}
        if group == "word":
            allowed = {"word", "none"}
        elif group == "punctuation":
            allowed = {"punctuation", "none"}
        if not got <= allowed:
            line = data.count(b"\n", 0, start) + 1
            failures.append(f"{editor}: {path.name}:{line}: {data[start:end]!r} should be {group}, is {sorted(got)}")
    for i, byte in enumerate(data):
        if not covered[i] and byte not in b" \t\r\n\x0b\x0c" and colours[i] not in ("none",):
            failures.append(f"{editor}: {path.name}: byte {i} outside any token is {colours[i]}")


def spread(data, lines):
    """Per-line lists of per-byte classes, as one list over the file."""
    colours = []
    for line, classes in zip(data.split(b"\n"), lines):
        assert len(line) == len(classes), (line, classes)
        colours += classes + ["none"]
    return colours[:len(data)]


def nvim(scratch, script, *commands, **variables):
    environment = dict(os.environ, **{k: str(v) for k, v in variables.items()})
    for name in ("CONFIG", "DATA", "STATE", "CACHE"):
        environment[f"XDG_{name}_HOME"] = str(scratch / "xdg" / name.lower())
    args = ["nvim", "--headless", "--clean", "-i", "NONE", "-n",
            "--cmd", f"set rtp^={VIM}", "--cmd", "filetype plugin indent on", "--cmd", "syntax on"]
    for command in commands:
        args += ["-c", command]
    if script:
        args += ["-S", script]
    result = run(args, env=environment, stdin=subprocess.DEVNULL)
    check(result.returncode == 0 and b"Error" not in result.stderr, f"nvim: {result.stderr.decode()[-2000:]}")
    return result


def vim_colours(scratch, files, tokens):
    listing, out = scratch / "files", scratch / "vim.out"
    listing.write_text("".join(f"{f}\n" for f in files))
    nvim(scratch, HERE / "dump.vim", GRAPPA_LIST=listing, GRAPPA_OUT=out)
    dumped = {}
    for line in out.read_text().split("\n")[:-1]:
        if line.startswith("BADFT"):
            failures.append(f"filetype not detected: {line}")
        elif line.startswith("F "):
            current = dumped[line[2:]] = []
        else:
            names = line.split(",") if line else []
            # A line of one uncoloured byte dumps as an empty line.
            current.append([VIM_CLASSES[n.removeprefix("grappa")] for n in names])
    for path in files:
        data = path.read_bytes()
        lines = [c or ["none"] * len(l) for c, l in zip(dumped[str(path)], data.split(b"\n"))]
        compare("vim", path, data, tokens[str(path)], spread(data, lines))


def textmate_engine(scratch):
    """Copies the two modules out of VS Code's archive; VS Code is not run."""
    archive = CODE / "node_modules.asar"
    wasm = CODE / "node_modules.asar.unpacked" / "vscode-oniguruma" / "release" / "onig.wasm"
    if not archive.is_file() or not wasm.is_file():
        return None
    engine = scratch / "engine"
    with archive.open("rb") as stream:
        header = stream.read(16)
        base = 8 + struct.unpack("<I", header[4:8])[0]
        index = json.loads(stream.read(struct.unpack("<I", header[12:16])[0]))
        for name in ("vscode-textmate/release/main.js", "vscode-oniguruma/release/main.js"):
            entry = index
            for part in name.split("/"):
                entry = entry["files"][part]
            stream.seek(base + int(entry["offset"]))
            (engine / name).parent.mkdir(parents=True, exist_ok=True)
            (engine / name).write_bytes(stream.read(entry["size"]))
    shutil.copy(wasm, engine / "onig.wasm")
    return engine


def code_colours(scratch, files, tokens):
    engine = textmate_engine(scratch)
    if engine is None:
        print(f"SKIP VS Code colours: no TextMate engine under {CODE}")
        return False
    listing = scratch / "files"
    listing.write_text("".join(f"{f}\n" for f in files))
    result = run(["node", HERE / "textmate.js", engine, ROOT / "editors/vscode/grappa.tmLanguage.json", listing],
                 check=True)
    dumped = json.loads(result.stdout)
    for path in files:
        data = path.read_bytes()
        lines = []
        for line, spans in zip(data.split(b"\n"), dumped[str(path)]):
            classes = ["none"] * len(line)
            for start, end, scope in spans:
                group = next((g for prefix, g in SCOPE_CLASSES if scope.startswith(prefix)), "none")
                classes[start:end] = [group] * (end - start)
            lines.append(classes)
        compare("vscode", path, data, tokens[str(path)], spread(data, lines))
    return True


def indentation(scratch, files):
    moved = {}
    for path in files:
        copy = scratch / "indent.pn"
        copy.write_bytes(path.read_bytes())
        nvim(scratch, None, f"edit {copy}", "setlocal shiftwidth=2 expandtab", "silent normal! gg=G", "silent write", "qall!")
        before, after = path.read_text().split("\n"), copy.read_text().split("\n")
        lines = [n for n, (a, b) in enumerate(zip(before, after), 1) if a != b]
        if lines:
            moved[str(path.relative_to(ROOT))] = lines
    for name, lines in moved.items():
        check(lines == INDENT_EXCEPTIONS.get(name), f"indent: gg=G moves {name} lines {lines}")


def quickfix(scratch):
    cases = {
        "an error": ('x = 1\ns = "ქ" )\n', "2 11 E"),
        "a warning": ('table = (x="one")\nkey = "x"\ntable at key say\n', "3 10 W"),
    }
    # A space and a quote, in the file's name and in the executable's.
    grappa = scratch / "it's here" / "grappa"
    grappa.parent.mkdir()
    grappa.symlink_to(GRAPPA)
    for name, (text, want) in cases.items():
        path = scratch / f"{name}'s file.pn"
        path.write_text(text)
        out = scratch / "quickfix"
        nvim(scratch, None, "let g:grappa_command = $G", "execute 'edit ' . fnameescape($F)", "silent make!",
             "call writefile(map(filter(getqflist(), 'v:val.valid'), "
             "'v:val.lnum . \" \" . v:val.col . \" \" . (v:val.type ==? \"w\" ? \"W\" : \"E\")'), $O)",
             "qall!", G=grappa, F=path, O=out)
        got = out.read_text().strip() if out.exists() else ""
        check(got == want, f"quickfix for {name}: {got!r}, not {want!r}")


def shebang(scratch):
    script, out = scratch / "tool", scratch / "filetype"
    script.write_text("#!/usr/bin/env grappa\n1 say\n")
    nvim(scratch, None, f"edit {script}", f"call writefile([&filetype, &commentstring], '{out}')", "qall!")
    check(out.read_text() == "grappa\n# %s\n", f"shebang script: {out.read_text()!r}")
    docs = scratch / "doc"
    shutil.copytree(VIM / "doc", docs)
    nvim(scratch, None, f"helptags {docs}", "qall!")
    check("grappa.txt" in (docs / "tags").read_text(), "help tags")


def package(scratch):
    """The folder as a Neovim package, found without any 'runtimepath' help."""
    data = scratch / "package"
    start = data / "nvim" / "site" / "pack" / "grappa" / "start"
    start.mkdir(parents=True)
    (start / "grappa").symlink_to(VIM)
    script, out = scratch / "packaged.pn", scratch / "packaged"
    script.write_text("if x:\n1\n.\n")
    environment = dict(os.environ, XDG_DATA_HOME=str(data))
    for name in ("CONFIG", "STATE", "CACHE"):
        environment[f"XDG_{name}_HOME"] = str(scratch / "packaged-xdg" / name.lower())
    run(["nvim", "--headless", "-i", "NONE", "-n", "-c", "set shiftwidth=2 expandtab", "-c", "normal! gg=G",
         "-c", f"call writefile([&filetype, b:current_compiler, trim(getline(2), '', 2) . len(getline(2))], '{out}')",
         "-c", "set filetype=text",
         "-c", f"call writefile([&l:makeprg . '|' . &commentstring], '{out}', 'a')",
         "-c", "qall!", script], env=environment, stdin=subprocess.DEVNULL)
    got = out.read_text().split("\n") if out.exists() else []
    check(got[:3] == ["grappa", "grappa", "  13"] and "grappa" not in got[3] and "# " not in got[3],
          f"Neovim package: {got}")


def main():
    with tempfile.TemporaryDirectory(prefix="grappa-editors.") as directory:
        scratch = Path(directory)
        files, pn, book = sources(scratch)
        tokens = lexer(scratch, files)
        count = sum(len(t) for t in tokens.values())
        print(f"{len(files)} files ({pn} .pn, {book} BOOK.md blocks), {count} tokens")
        for manifest in (ROOT / "editors/vscode").glob("*.json"):
            json.loads(manifest.read_text())
        if shutil.which("nvim"):
            vim_colours(scratch, files, tokens)
            indentation(scratch, [f for f in files if f.is_relative_to(ROOT) and f.parent != HERE])
            quickfix(scratch)
            shebang(scratch)
            package(scratch)
            print("Vim: colours, indentation, :make and filetype checked")
        else:
            print("SKIP Vim: nvim is not installed")
        if shutil.which("node"):
            if code_colours(scratch, files, tokens):
                print("VS Code: colours checked")
            result = run(["node", HERE / "extension_test.js", GRAPPA, scratch])
            check(result.returncode == 0, f"extension: {result.stderr.decode()[-2000:]}")
        else:
            print("SKIP VS Code: node is not installed")
    for failure in failures[:60]:
        print("FAIL", failure)
    print(f"{len(failures)} failures")
    return 1 if failures else 0


sys.exit(main())
