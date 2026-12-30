# Vendored Kconfiglib

OpenSoC vendors only the Python/terminal subset of Kconfiglib required by the
offline SoC configuration flow. `guiconfig.py` is intentionally excluded.

| Item | Value |
|---|---|
| Upstream | `https://github.com/ulfalizer/Kconfiglib` |
| Version | `14.1.0` |
| Upstream commit | `061e71f7d78cb057762d88de088055361863deff` |
| Source archive | `https://files.pythonhosted.org/packages/source/k/kconfiglib/kconfiglib-14.1.0.tar.gz` |
| Archive SHA-256 | `bed2cc2216f538eca4255a83a4588d8823563cdd50114f86cf1a2674e602c93c` |
| License | ISC, retained in `LICENSE.txt` |

Imported files are `kconfiglib.py`, `menuconfig.py`, `defconfig.py`,
`olddefconfig.py`, `savedefconfig.py`, and `LICENSE.txt`. The runtime performs
no network access and uses Python's standard `curses` module for menuconfig.
