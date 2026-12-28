// The parts of the extension that do not need VS Code, so node can test them.
'use strict';
const { spawn } = require('child_process');

// `path:line:column: message`; anything else (a continuation, or
// `grappa: file: error`) is not a diagnostic.
function parseOutput(text) {
  const found = [];
  for (const line of text.split(/\r?\n/)) {
    const match = /^(.+?):(\d+):(\d+): (.*)$/.exec(line);
    if (!match) continue;
    const warning = match[4].startsWith('warning: ');
    found.push({
      path: match[1], line: Number(match[2]), column: Number(match[3]),
      message: warning ? match[4].slice(9) : match[4], warning,
    });
  }
  return found;
}

// Grappa counts columns in bytes from 1; VS Code counts UTF-16 units from 0.
function utf16Column(lineText, byteColumn) {
  let bytes = 0;
  let units = 0;
  for (const char of lineText) {
    bytes += Buffer.byteLength(char);
    if (bytes >= byteColumn) break;
    units += char.length;
  }
  return units;
}

// Runs `command args` without a shell. `done` is called once, unless the run
// is cancelled: then it is never called.
function run(command, args, options, done) {
  const limit = options.timeout || 10000;
  let output = '';
  let finished = false;
  let timer;
  const finish = (result) => {
    if (finished) return;
    finished = true;
    clearTimeout(timer);
    done(result);
  };
  let child;
  try {
    child = spawn(command, args, { cwd: options.cwd, stdio: ['ignore', 'ignore', 'pipe'], shell: false });
  } catch (error) {
    process.nextTick(() => finish({ error, output }));
    return { cancel() { finished = true; } };
  }
  const kill = () => child.kill('SIGKILL');
  timer = setTimeout(() => { kill(); finish({ timedOut: true, output }); }, limit);
  child.stderr.setEncoding('utf8');
  child.stderr.on('data', (chunk) => { if (output.length < 1 << 20) output += chunk; });
  child.on('error', (error) => finish({ error, output }));
  child.on('close', (code) => finish({ code, output }));
  return { cancel() { finished = true; clearTimeout(timer); kill(); } };
}

// The terminal of "Run file". The paths are positional arguments of sh, never
// part of its script, so no character in them is read as shell syntax. The
// final `read` keeps the output on screen after the program ends.
function terminalCommand(grappa, mode, file) {
  const script = '"$@"; status=$?; printf \'\\n[grappa exited with %s; press Enter to close]\' "$status"; read -r _';
  return { shellPath: '/bin/sh', shellArgs: ['-c', script, 'sh', grappa, mode, file] };
}

module.exports = { parseOutput, utf16Column, run, terminalCommand };
