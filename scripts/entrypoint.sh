#!/bin/bash
set -e

if [ "$#" -eq 0 ]; then
    exec /run.sh
else
    exec "$@"
fi
