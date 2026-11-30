#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 joelyeaton. Free software under the GNU GPL, version 3 or later (see LICENSE).
# One-time setup for Reaper Refit's analyzer: a Python environment with librosa, numpy and
# soundfile. Run by "Reaper Refit - Setup" and by the panel, or by hand:
#   ./setup.sh            (creates .venv next to this file)
#   ./setup.sh /some/dir  (creates the environment there instead)
#
# Uses uv when it's installed, otherwise Python 3.10-3.13 (librosa needs numba, which can lag
# the newest Python release). When neither is found it exits with code 3 ("need-uv"), unless
# REFIT_INSTALL_UV=1: then it downloads uv from its GitHub release (checksum verified) into
# $REFIT_TOOLS/bin, and uv fetches its own Python into $REFIT_TOOLS/python. Nothing outside
# $REFIT_TOOLS and the environment is changed.
#
# REFIT_TOOLS                   where a downloaded uv and Python go (default: .tools here)
# REFIT_INSTALL_UV=1            allow downloading uv
# REFIT_IGNORE_SYSTEM_PYTHON=1  ignore any uv or Python already on this Mac (for testing)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
venv="${1:-$here/.venv}"
tools="${REFIT_TOOLS:-$here/.tools}"
system=1; [ "${REFIT_IGNORE_SYSTEM_PYTHON:-}" = 1 ] && system=0
# REAPER starts scripts with a minimal PATH; add the usual install locations
if [ $system = 1 ]; then
  export PATH="$tools/bin:$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
else
  export PATH="$tools/bin:/usr/bin:/bin:/usr/sbin:/sbin"
fi

uv=""
if [ -x "$tools/bin/uv" ]; then uv="$tools/bin/uv"
elif [ $system = 1 ] && command -v uv >/dev/null 2>&1; then uv="$(command -v uv)"
fi

py=""
if [ -z "$uv" ] && [ $system = 1 ]; then
  for v in 3.12 3.13 3.11 3.10; do
    for c in "python$v" "/opt/homebrew/bin/python$v" "/usr/local/bin/python$v" \
             "/Library/Frameworks/Python.framework/Versions/$v/bin/python3"; do
      if command -v "$c" >/dev/null 2>&1; then py="$(command -v "$c")"; break 2; fi
    done
  done
fi

if [ -z "$uv" ] && [ -z "$py" ]; then
  if [ "${REFIT_INSTALL_UV:-}" != 1 ]; then
    echo "need-uv: no Python 3.10-3.13 or uv found"
    exit 3
  fi
  case "$(uname -m)" in
    arm64) triple=aarch64-apple-darwin ;;
    x86_64) triple=x86_64-apple-darwin ;;
    *) echo "error: no uv download for $(uname -m)"; exit 2 ;;
  esac
  url="https://github.com/astral-sh/uv/releases/latest/download/uv-$triple.tar.gz"
  echo "Downloading uv…"
  tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
  curl -fsSL --retry 2 -o "$tmp/uv.tar.gz" "$url"
  want="$(curl -fsSL --retry 2 "$url.sha256" | awk '{print $1}')"
  got="$(shasum -a 256 "$tmp/uv.tar.gz" | awk '{print $1}')"
  if [ -z "$want" ] || [ "$want" != "$got" ]; then
    echo "error: the uv download didn't match its checksum; try again later"; exit 2
  fi
  tar -xzf "$tmp/uv.tar.gz" -C "$tmp"
  mkdir -p "$tools/bin"
  mv "$tmp/uv-$triple/uv" "$tools/bin/uv"
  uv="$tools/bin/uv"
fi

if [ -n "$uv" ]; then
  if [ "$uv" = "$tools/bin/uv" ]; then
    # our own uv keeps everything in $tools: its Python, and its cache (cleared at the end)
    export UV_PYTHON_INSTALL_DIR="$tools/python" UV_CACHE_DIR="$tools/cache" UV_PYTHON_PREFERENCE=only-managed
  fi
  echo "Setting up with uv ($uv)"
  if [ ! -x "$venv/bin/python" ]; then
    echo "Getting Python 3.12…"
    "$uv" venv --quiet --python 3.12 "$venv"
  fi
  echo "Installing librosa, numpy and soundfile…"
  "$uv" pip install --python "$venv/bin/python" -r "$here/requirements.txt"
  if [ "$uv" = "$tools/bin/uv" ]; then "$uv" cache clean >/dev/null 2>&1 || true; fi
else
  echo "Setting up with $py"
  [ -x "$venv/bin/python" ] || "$py" -m venv "$venv"
  "$venv/bin/python" -m pip install --quiet --upgrade pip
  echo "Installing librosa, numpy and soundfile…"
  "$venv/bin/python" -m pip install -r "$here/requirements.txt"
fi
echo "Checking…"
"$venv/bin/python" -c "import librosa, numpy, soundfile; print('ready: librosa', librosa.__version__)"
