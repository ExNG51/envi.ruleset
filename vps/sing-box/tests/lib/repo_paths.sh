#!/usr/bin/env bash

SING_BOX_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)" || return 1
GIT_ROOT="$(git -C "$SING_BOX_ROOT" rev-parse --show-toplevel)" || return 1
WORKFLOW_FILE="$GIT_ROOT/.github/workflows/sing-box.yml"
