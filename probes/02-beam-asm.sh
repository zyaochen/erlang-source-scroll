#!/usr/bin/env bash
set -Eeuo pipefail
command -v erlc >/dev/null 2>&1 || { echo "SKIP: erlc not found"; exit 0; }
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
cat > "$d/sum.erl" <<'EOF'
-module(sum).
-export([loop/2]).
loop(0, Acc) -> Acc;
loop(N, Acc) -> loop(N - 1, Acc + N).
EOF
erlc -S -o "$d" "$d/sum.erl"
head -n 40 "$d/sum.S"
