// check.js, and extension.js against a stand-in for the `vscode` module and
// the real grappa binary. No VS Code is started.
'use strict';
const assert = require('assert');
const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');
const Module = require('module');
const [grappa, scratch] = process.argv.slice(2);
const lib = require('../../editors/vscode/check');

assert.deepStrictEqual(
  lib.parseOutput("/a b/x:y.pn:3:7: warning: 'k' is a local variable\nnoise\ngrappa: z: FileNotFound\nq.pn:1:2: bad: thing\r\n"),
  [{ path: '/a b/x:y.pn', line: 3, column: 7, message: "'k' is a local variable", warning: true },
    { path: 'q.pn', line: 1, column: 2, message: 'bad: thing', warning: false }]);
// ü is 2 bytes and 1 unit, ქ 3 and 1, an emoji 4 and 2.
for (const [text, byte, unit] of [['abc', 1, 0], ['abc', 3, 2], ['ü)', 3, 1], ['ქ)', 4, 1], ['"😀" )', 8, 5], ['ab', 9, 2], ['', 1, 0]]) {
  assert.strictEqual(lib.utf16Column(text, byte), unit, `${text} ${byte}`);
}

// "Run file": hostile characters arrive as they are.
const odd = path.join(scratch, `it's "a" $(touch PWNED) ; \`x\` & b`);
const { shellPath, shellArgs } = lib.terminalCommand('printf', '%s|', odd);
const ran = spawnSync(shellPath, shellArgs, { input: '\n', encoding: 'utf8', cwd: scratch, timeout: 5000 });
assert(ran.stdout.startsWith(`${odd}|`), ran.stdout);
assert(!fs.existsSync(path.join(scratch, 'PWNED')));

const shown = [];
const diagnostics = new Map();
const handlers = {};
let configured = grappa;
let trusted = true;
const on = (name) => (handler) => { handlers[name] = handler; return { dispose() {} }; };
const uri = (file) => ({ scheme: 'file', fsPath: file, toString: () => `file://${file}` });
const vscode = {
  DiagnosticSeverity: { Error: 0, Warning: 1 },
  Range: class { constructor(a, b, c, d) { this.start = { line: a, character: b }; this.end = { line: c, character: d }; } },
  Diagnostic: class { constructor(range, message, severity) { Object.assign(this, { range, message, severity }); } },
  Uri: { file: uri, parse: (text) => uri(text.slice(7)) },
  languages: { createDiagnosticCollection: () => ({ set: (u, items) => diagnostics.set(u.fsPath, items), delete: (u) => diagnostics.delete(u.fsPath), dispose() {} }) },
  commands: { registerCommand: () => ({ dispose() {} }) },
  window: { showErrorMessage: (m) => shown.push(m), showWarningMessage: (m) => shown.push(m), setStatusBarMessage() {} },
  workspace: {
    get isTrusted() { return trusted; },
    textDocuments: [],
    getConfiguration: () => ({ get: (key) => (key === 'path' ? configured : true) }),
    onDidOpenTextDocument: on('open'), onDidSaveTextDocument: on('save'), onDidCloseTextDocument: on('close'),
    onDidChangeConfiguration: on('config'), onDidGrantWorkspaceTrust: on('trust'),
  },
};
const load = Module._load;
Module._load = (request, ...rest) => (request === 'vscode' ? vscode : load(request, ...rest));
require('../../editors/vscode/extension').activate({ subscriptions: [] });

const document = (name, text) => {
  const file = path.join(scratch, name);
  fs.writeFileSync(file, text);
  return { languageId: 'grappa', uri: uri(file) };
};
const wait = (ms) => new Promise((done) => setTimeout(done, ms));

(async () => {
  const bad = document('bad one.pn', 'x = 1\ns = "ქ" )\n');
  handlers.save(bad);
  await wait(500);
  let found = diagnostics.get(bad.uri.fsPath);
  assert.strictEqual(found.length, 1);
  assert.deepStrictEqual(found[0].range.start, { line: 1, character: 8 });

  // A diagnostic in a loaded file goes to that file, and leaves with it.
  const lib_ = document('helper.pn', 'x = (\n');
  const user = document('user.pn', 'load "helper" as h\n');
  handlers.open(user);
  await wait(500);
  assert(diagnostics.get(lib_.uri.fsPath), [...diagnostics.keys()].join());
  assert(!diagnostics.get(user.uri.fsPath));
  handlers.close(user);
  assert(!diagnostics.get(lib_.uri.fsPath));

  handlers.open(user);
  await wait(500);
  fs.writeFileSync(lib_.uri.fsPath, 'x = 1\n');
  handlers.save(lib_);
  await wait(500);
  assert(!diagnostics.get(lib_.uri.fsPath), 'a fixed file keeps no old problem');

  // The indentation patterns of the language configuration.
  const rules = require('../../editors/vscode/language-configuration.json');
  const opens = new RegExp(rules.indentationRules.increaseIndentPattern);
  const closes = new RegExp(rules.indentationRules.decreaseIndentPattern);
  const outdents = new RegExp(rules.onEnterRules[0].beforeText);
  for (const line of ['f = (x):', '. else:', 'x = (', 'if a == "#": # why', 'each(v):']) assert(opens.test(line), line);
  for (const line of ['if x: y.', 'say ":"', '# if x:', 'a = 1']) assert(!opens.test(line), line);
  for (const line of ['.', '  . else:', ')']) assert(closes.test(line), line);
  for (const line of ['./tool', 'x = 1.5']) assert(!closes.test(line), line);
  for (const line of ['  total = total + v.', '  n * fact(n - 1)..']) assert(outdents.test(line), line);
  for (const line of ['.', 'if x: y.', 'x = 1']) assert(!outdents.test(line), line);

  trusted = false;
  diagnostics.clear();
  handlers.save(bad);
  await wait(300);
  assert.strictEqual(diagnostics.size, 0);
  trusted = true;

  configured = path.join(scratch, 'no-such-grappa');
  handlers.save(bad);
  handlers.save(bad);
  await wait(300);
  handlers.save(bad);
  await wait(300);
  assert.strictEqual(shown.length, 1, shown.join('\n'));

  // A newer run replaces the older one; a run past the limit is killed.
  const calls = [];
  lib.run('sleep', ['5'], {}, () => calls.push('old')).cancel();
  lib.run('sleep', ['5'], { timeout: 100 }, (r) => calls.push(r.timedOut ? 'timeout' : 'other'));
  await wait(400);
  assert.deepStrictEqual(calls, ['timeout']);
  console.log('ok');
})().catch((error) => { console.error(error); process.exit(1); });
