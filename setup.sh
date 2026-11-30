#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 joelyeaton. Free software under the GNU GPL, version 3 or later (see LICENSE).
# One-time setup for Reaper Refit's analyzer: a Python environment with librosa, numpy and
# soundfile. Run by "Reaper Refit - Setup" and by the panel's "Set up now" button, or by hand:
#   ./setup.sh            (creates .venv next to this file)
#   ./setup.sh /some/dir  (creates the environment there instead)
# Uses uv when it's installed (it can also download a suitable Python). Otherwise it looks for
# Python 3.10-3.13 (librosa needs numba, which can lag the newest Python release).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
venv="${1:-$here/.venv}"
# REAPER starts scripts with a minimal PATH; add the usual install locations
export PATH="$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"

if command -v uv >/dev/null 2>&1; then
  echo "Setting up with uv ($(command -v uv))"
  [ -x "$venv/bin/python" ] || uv venv --python 3.12 "$venv"
  uv pip install --python "$venv/bin/python" -r "$here/requirements.txt"
else
  py=""
  for v in 3.12 3.13 3.11 3.10; do
    for c in "python$v" "/opt/homebrew/bin/python$v" "/usr/local/bin/python$v" \
             "/Library/Frameworks/Python.framework/Versions/$v/bin/python3"; do
      if command -v "$c" >/dev/null 2>&1; then py="$(command -v "$c")"; break 2; fi
    done
  done
  if [ -z "$py" ]; then
    echo "error: no Python 3.10-3.13 found. Install uv (https://docs.astral.sh/uv/) or Python 3.12, then run setup again."
    exit 2
  fi
  echo "Setting up with $py"
  [ -x "$venv/bin/python" ] || "$py" -m venv "$venv"
  "$venv/bin/python" -m pip install --quiet --upgrade pip
  "$venv/bin/python" -m pip install -r "$here/requirements.txt"
fi
"$venv/bin/python" -c "import librosa, numpy, soundfile; print('ready: librosa', librosa.__version__)"
