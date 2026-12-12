#!/bin/sh
set -eu
# Resolve a symlink installed by a package manager before locating the adjacent payload.
launcher=$(readlink -f "$0")
prefix=$(CDPATH= cd -P -- "$(dirname -- "$launcher")/.." && pwd)
export NEURON_LOOPS_DATA="${NEURON_LOOPS_DATA:-$HOME/.local/share/garrett/data}"
case "$NEURON_LOOPS_DATA" in
    /*) ;;
    *) NEURON_LOOPS_DATA="$PWD/$NEURON_LOOPS_DATA" ;;
esac
if [ "$#" -eq 0 ] || [ "$1" = --desk ] || [ "$1" = --server-only ]; then
    (umask 077 && mkdir -p "$NEURON_LOOPS_DATA")
    cd "$NEURON_LOOPS_DATA/.."
fi
exec "$prefix/lib/agent-garrett/garrett" "$@"
