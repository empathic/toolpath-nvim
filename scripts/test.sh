#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

# Add the plugin to Neovim's runtimepath so require("toolpath") works
NVIM=(nvim --headless --cmd 'set rtp+=.')

failed=0

echo "=== Syntax check ==="
for f in lua/toolpath/init.lua lua/toolpath/health.lua plugin/toolpath.lua \
         test/harness.lua test/test_internals.lua test/test_api.lua; do
  if luac -p "$f"; then
    echo "  OK  $f"
  else
    echo "  FAIL $f"
    failed=1
  fi
done

echo ""
echo "=== test/test_internals.lua ==="
if "${NVIM[@]}" -l test/test_internals.lua; then
  :
else
  failed=1
fi

echo ""
echo "=== test/test_api.lua ==="
if "${NVIM[@]}" -l test/test_api.lua; then
  :
else
  failed=1
fi

echo ""
if [ "$failed" -ne 0 ]; then
  echo "SOME CHECKS FAILED"
  exit 1
else
  echo "ALL CHECKS PASSED"
fi
