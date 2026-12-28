// Tokenizes files with VS Code's own TextMate engine and prints, per line,
// the [startByte, endByte, scope] of every token.
'use strict';
const fs = require('fs');
const path = require('path');
const [engine, grammarPath, listPath] = process.argv.slice(2);
const textmate = require(path.join(engine, 'vscode-textmate/release/main.js'));
const oniguruma = require(path.join(engine, 'vscode-oniguruma/release/main.js'));

(async () => {
  await oniguruma.loadWASM(fs.readFileSync(path.join(engine, 'onig.wasm')).buffer);
  const registry = new textmate.Registry({
    onigLib: Promise.resolve({
      createOnigScanner: (patterns) => new oniguruma.OnigScanner(patterns),
      createOnigString: (text) => new oniguruma.OnigString(text),
    }),
    loadGrammar: async () => textmate.parseRawGrammar(fs.readFileSync(grammarPath, 'utf8'), grammarPath),
  });
  const grammar = await registry.loadGrammar('source.grappa');
  const out = {};
  for (const file of fs.readFileSync(listPath, 'utf8').split('\n').filter(Boolean)) {
    let state = textmate.INITIAL;
    out[file] = fs.readFileSync(file, 'utf8').split('\n').map((line) => {
      const result = grammar.tokenizeLine(line, state);
      state = result.ruleStack;
      const bytes = (units) => Buffer.byteLength(line.slice(0, Math.min(units, line.length)));
      return result.tokens.map((token) => [bytes(token.startIndex), bytes(token.endIndex), token.scopes.slice(1).pop() || '']);
    });
  }
  process.stdout.write(JSON.stringify(out));
})().catch((error) => { console.error(error); process.exit(1); });
