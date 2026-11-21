#!/usr/bin/env bash
# Host compiler cache only. Keep content checks and avoid permissive time/path
# sloppiness inherited from the pinned Android make defaults.
set -euo pipefail
[[ -n ${CCACHE_DIR:-} && -d $CCACHE_DIR && $# -gt 0 ]]
export CCACHE_COMPILERCHECK=content CCACHE_SLOPPINESS= CCACHE_MAXSIZE=10G
unset CCACHE_BASEDIR CCACHE_IGNOREOPTIONS CCACHE_NODIRECT
# Ninja can filter CCACHE_EXEC and use a restricted PATH. The Android launcher
# binds the verified binary next to this wrapper in its private scratch.
cache="${BASH_SOURCE[0]%/*}/ccache"
if [[ ! -x $cache ]]; then cache=$(command -v ccache); fi
exec "$cache" "$@"
