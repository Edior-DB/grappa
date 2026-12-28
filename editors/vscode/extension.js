'use strict';
const vscode = require('vscode');
const fs = require('fs');
const path = require('path');
const { parseOutput, utf16Column, run, terminalCommand } = require('./check');

let collection;
const running = new Map(); // source uri -> the check in progress
const results = new Map(); // source uri -> Map(target uri -> diagnostics)
let missingReported = false;

const grappaPath = () => vscode.workspace.getConfiguration('grappa').get('path') || 'grappa';
const isGrappa = (document) => document.languageId === 'grappa' && document.uri.scheme === 'file';

// One file may report into another (a loaded cup), and several sources may
// report into the same one, so each target shows the union.
function publish(target) {
  const uri = vscode.Uri.parse(target);
  const all = [];
  const seen = new Set();
  for (const byTarget of results.values()) {
    for (const item of byTarget.get(target) || []) {
      const key = `${item.range.start.line}:${item.range.start.character}:${item.severity}:${item.message}`;
      if (!seen.has(key)) { seen.add(key); all.push(item); }
    }
  }
  if (all.length) collection.set(uri, all);
  else collection.delete(uri);
}

function setResults(source, byTarget) {
  const targets = new Set([...(results.get(source) || new Map()).keys(), ...byTarget.keys()]);
  if (byTarget.size) results.set(source, byTarget);
  else results.delete(source);
  targets.forEach(publish);
}

function diagnosticsFor(output, directory) {
  const byTarget = new Map();
  const texts = new Map();
  for (const found of parseOutput(output)) {
    const file = path.resolve(directory, found.path);
    if (!texts.has(file)) {
      // From disk, not from an unsaved editor: it is what grappa read.
      let text = '';
      try { text = fs.readFileSync(file, 'utf8'); } catch { /* keep column 0 */ }
      texts.set(file, text.split(/\r\n|\r|\n/));
    }
    const line = Math.max(found.line - 1, 0);
    const text = texts.get(file)[line] || '';
    const column = utf16Column(text, found.column);
    const word = /^(?:[^\s()[\],]+|.)/u.exec(text.slice(column));
    const range = new vscode.Range(line, column, line, column + (word ? word[0].length : 1));
    const severity = found.warning ? vscode.DiagnosticSeverity.Warning : vscode.DiagnosticSeverity.Error;
    const item = new vscode.Diagnostic(range, found.message, severity);
    item.source = 'grappa';
    const target = vscode.Uri.file(file).toString();
    if (!byTarget.has(target)) byTarget.set(target, []);
    byTarget.get(target).push(item);
  }
  return byTarget;
}

function cancel(source) {
  const current = running.get(source);
  if (current) current.cancel();
  running.delete(source);
}

// A saved file is read again, so what other files' checks said about it is old.
function forget(document) {
  const target = document.uri.toString();
  for (const byTarget of results.values()) byTarget.delete(target);
  publish(target);
}

function check(document) {
  if (!isGrappa(document) || !vscode.workspace.isTrusted) return;
  const source = document.uri.toString();
  cancel(source);
  if (!vscode.workspace.getConfiguration('grappa', document.uri).get('check')) {
    setResults(source, new Map());
    return;
  }
  const file = document.uri.fsPath;
  const directory = path.dirname(file);
  running.set(source, run(grappaPath(), ['check', file], { cwd: directory }, (result) => {
    running.delete(source);
    if (result.error) {
      setResults(source, new Map());
      if (result.error.code !== 'ENOENT' && result.error.code !== 'EACCES') {
        vscode.window.showErrorMessage(`Grappa check failed: ${result.error.message}`);
      } else if (!missingReported) {
        missingReported = true;
        vscode.window.showErrorMessage(`Cannot run "${grappaPath()}". Set "grappa.path" to the grappa executable.`);
      }
      return;
    }
    missingReported = false;
    if (result.timedOut) {
      setResults(source, new Map());
      vscode.window.setStatusBarMessage('grappa check stopped after 10 s', 5000);
      return;
    }
    const found = diagnosticsFor(result.output, directory);
    if (!found.size && result.code !== 0) {
      vscode.window.setStatusBarMessage(`grappa check: ${result.output.trim() || 'failed'}`, 5000);
    }
    setResults(source, found);
  }));
}

async function runInTerminal(mode) {
  const editor = vscode.window.activeTextEditor;
  if (!vscode.workspace.isTrusted) {
    vscode.window.showWarningMessage('Grappa does not run files in an untrusted folder.');
    return;
  }
  if (!editor || !isGrappa(editor.document)) {
    vscode.window.showWarningMessage('Open a saved Grappa file first.');
    return;
  }
  const document = editor.document;
  if (document.isDirty && !(await document.save())) return;
  const file = document.uri.fsPath;
  vscode.window.createTerminal({
    name: `grappa ${mode}: ${path.basename(file)}`,
    cwd: path.dirname(file),
    ...terminalCommand(grappaPath(), mode, file),
  }).show();
}

function activate(context) {
  collection = vscode.languages.createDiagnosticCollection('grappa');
  const checkAll = () => vscode.workspace.textDocuments.forEach(check);
  context.subscriptions.push(
    collection,
    vscode.commands.registerCommand('grappa.runFile', () => runInTerminal('run')),
    vscode.commands.registerCommand('grappa.runNative', () => runInTerminal('run-native')),
    vscode.workspace.onDidOpenTextDocument(check),
    vscode.workspace.onDidSaveTextDocument((document) => {
      if (isGrappa(document)) forget(document);
      check(document);
    }),
    vscode.workspace.onDidCloseTextDocument((document) => {
      const source = document.uri.toString();
      cancel(source);
      setResults(source, new Map());
    }),
    vscode.workspace.onDidChangeConfiguration((event) => {
      if (!event.affectsConfiguration('grappa')) return;
      missingReported = false;
      checkAll();
    }),
    vscode.workspace.onDidGrantWorkspaceTrust(checkAll),
    { dispose: () => [...running.keys()].forEach(cancel) },
  );
  checkAll();
}

function deactivate() {
  [...running.keys()].forEach(cancel);
}

module.exports = { activate, deactivate };
