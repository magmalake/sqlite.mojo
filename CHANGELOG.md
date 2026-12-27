# Changelog

## Unreleased

### Deprecated

- This fork. Use [ehsanmok/sqlite](https://github.com/ehsanmok/sqlite), on Mojo
  Forge as `sqlite`.

## 0.4.6 - 2026-12-25

## 0.4.5 - 2026-12-21

### Changed

- Builds with pixi-build-mojo 0.3, pinned to `0.3.*`. The package stays a
  precompiled `.mojoc` (`pkg.format = "precompiled"`); 0.3 would otherwise
  ship the sources as a noarch package and reject `pkg.extra-args`.

## 0.4.4 - 2026-12-19

### Changed

- Pins lint-mojo 0.2.4.

## 0.4.3 - 2026-12-02

### Changed

- Pins lint-mojo 0.2.3.

## 0.4.2 - 2026-11-26

### Changed

- Pins lint-mojo 0.2.2.

## 0.4.1 - 2026-11-25

### Changed

- Pins lint-mojo 0.2.1.

## 0.4.0 - 2026-11-20

### Changed

- Pins lint-mojo 0.2.0.

## 0.3.5 - 2026-11-03

- libsqlite3 is found without `CONDA_PREFIX`: after `$CONDA_PREFIX/lib`,
  the tin looks next to the executable, in its `../lib`, and then asks the
  dynamic linker, which searches the binary's rpath (the environment
  `mojo build` ran in) before the system. A binary built with `pixi run
  mojo build` now runs from a plain shell with the environment's
  libsqlite3. The search lives in `sqlite/_dlopen.mojo`, shared with the
  other magmalake tins that load a library.
- A libsqlite3 that can't be loaded is an Error raised by the first call
  that needs it, naming every place searched and saying to set
  `CONDA_PREFIX`. It used to abort the process.
