#!/usr/bin/env bash
#
# Runs the test suite. Downloads pinned copies of bats-core, bats-support and
# bats-assert into tests/.deps on first use.
#
#   tests/run.sh                    offline tests, simulated gh (default)
#   tests/run.sh tests/cli.bats     one file
#   RUN_LIVE_TESTS=1 tests/run.sh tests/live
#                                   read-only and dry-run tests against GitHub
#
# Extra arguments go to bats, for example: tests/run.sh --filter 'dry run' tests

set -euo pipefail

BATS_CORE_VERSION=v1.14.0
BATS_SUPPORT_VERSION=v0.3.0
BATS_ASSERT_VERSION=v2.2.4

tests_dir=$(cd "$(dirname "$0")" && pwd)
deps="${tests_dir}/.deps"

fetch() {
  local name="$1" version="$2" dir="${deps}/$1"
  if [ -f "${dir}/.version" ] && [ "$(cat "${dir}/.version")" = "$version" ]; then
    return 0
  fi
  rm -rf "$dir"
  git clone --quiet --depth 1 --branch "$version" "https://github.com/bats-core/${name}.git" "$dir" 2> /dev/null
  echo "$version" > "${dir}/.version"
}

fetch bats-core "$BATS_CORE_VERSION"
fetch bats-support "$BATS_SUPPORT_VERSION"
fetch bats-assert "$BATS_ASSERT_VERSION"

export BATS_LIB_PATH="${deps}${BATS_LIB_PATH:+:${BATS_LIB_PATH}}"

for tool in jq awk sed; do
  command -v "$tool" > /dev/null || { echo "The tests need ${tool}" >&2; exit 3; }
done

[ $# -gt 0 ] || set -- "$tests_dir"
exec "${deps}/bats-core/bin/bats" "$@"
