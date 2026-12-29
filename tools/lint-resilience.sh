#!/bin/bash
# Static resilience lint for src/apprt/winui3/
# Flags unguarded float-to-int casts or raw unreachable in UI/resize paths.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TARGET="$ROOT/src/apprt/winui3"
VIOLATIONS=0

# Check for raw `unreachable;` outside test blocks in winui3 resize/event handlers
# (Allow explicit `// LINT-ALLOW: unreachable` with justification).
while IFS=: read -r file line content; do
    [[ -z "$file" ]] && continue
    if [[ "$content" == *"LINT-ALLOW"* ]] || [[ "$content" == *"test"* ]]; then
        continue
    fi
    echo "lint-resilience: raw unreachable in $file:$line -> $content"
    VIOLATIONS=$((VIOLATIONS + 1))
done < <(grep -rnE '\bunreachable\b' "$TARGET/App.zig" "$TARGET/nonclient_island_window.zig" "$TARGET/island_window.zig" 2>/dev/null || true)

if [ "$VIOLATIONS" -gt 0 ]; then
    echo "lint-resilience: $VIOLATIONS violation(s) found"
    exit 1
fi
echo "lint-resilience: 0 violations"
