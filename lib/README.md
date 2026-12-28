# lib

`libgrappa.so`, the runtime of `build --shared` programs, arrives here from
`make shared`, or from the first `build --shared` if there is no current one.
Compiled `.cup` files are meant to live here later.

`grappa` looks for this folder in `GRAPPA_HOME/lib` when that variable is set,
and otherwise finds it from its own location: beside the `bin/` folder it is in,
or beside itself when its folder is not named `bin`.

Everything here except this README is git-ignored.
