#!/usr/bin/env bash
set -euo pipefail

# Container entrypoint for an ephemeral GitHub Actions GPU runner.
# Accepts the single-use encoded JIT config either via CLI argument or via
# ACTIONS_RUNNER_INPUT_JITCONFIG (preferred so it never appears on host argv).

jit_config=""
if [[ $# -ge 1 && -n $1 ]]; then
  jit_config="$1"
elif [[ -n ${ACTIONS_RUNNER_INPUT_JITCONFIG:-} ]]; then
  jit_config="$ACTIONS_RUNNER_INPUT_JITCONFIG"
else
  echo "error: provide encoded JIT config via ACTIONS_RUNNER_INPUT_JITCONFIG or \$1" >&2
  exit 1
fi

unset ACTIONS_RUNNER_INPUT_JITCONFIG

exec /home/runner/actions-runner/run.sh --jitconfig "$jit_config"
