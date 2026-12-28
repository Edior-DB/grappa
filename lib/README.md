# lib

`make` puts here `libgrappa.so`, the runtime of `build --shared` programs, and
`NAME.cup` for every cup of `cups/`, `ext/` and `core/cups/`, which `load`
takes from here. `make shared` and `make cups` do one of the two; `grappa`
also builds the runtime at the first `build --shared` if there is no current
one.

`grappa` looks for this folder in `GRAPPA_HOME/lib` when that variable is set,
and otherwise finds it from its own location: beside the `bin/` folder it is in,
or beside itself when its folder is not named `bin`.

Everything here except this README is git-ignored.
