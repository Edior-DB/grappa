# Grappa for VS Code

A plain folder: no build step and no npm packages. Link it and restart VS Code:

```sh
ln -s "$PWD/editors/vscode" ~/.vscode/extensions/grappa.grappa-0.1.0
```

- Colours, comment toggling, bracket matching, indentation, and snippets
  (`class`, `mixin`, `main`, `async`).
- `grappa check` runs when a file is opened and saved. It reports one error
  at a time.
- "Grappa: Run file" and "Grappa: Run native" save the file and run it in a
  terminal (they need `/bin/sh`).
- `grappa.path`: the executable, `grappa` on `PATH` by default. Only user or
  remote settings can set it, never a workspace, so that a repository cannot
  choose which program your editor starts.
- `grappa.check`: switch checking off.

In an untrusted folder nothing is checked or run.
