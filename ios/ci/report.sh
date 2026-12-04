#!/usr/bin/env bash
# Builds phase3-report.txt from the check logs: a summary first, then the most
# common errors, the missing symbols, and each full log at the end.
# Usage: report.sh <out> <name>=<log> ...
out=$1; shift
{
  echo "Halo 2 iPad port - CI report"
  echo "commit ${GITHUB_SHA:-local}, run ${GITHUB_RUN_ID:-local}, $(date -u '+%Y-%m-%d %H:%M UTC')"
  echo
  echo "== Summary"
  for pair in "$@"; do
    name=${pair%%=*}; log=${pair#*=}
    if [ ! -f "$log" ]; then printf '%-22s not run\n' "$name"; continue; fi
    status=$(grep -m1 -E '^RESULT: ' "$log" | sed 's/^RESULT: //')
    errs=$(grep -c ' error: ' "$log" || true)
    undef=$(grep -cE '^\s+"_[A-Za-z0-9_]+", referenced from:' "$log" || true)
    printf '%-22s %-8s compile errors: %-5s missing symbols: %s\n' "$name" "${status:-?}" "$errs" "$undef"
  done
  for pair in "$@"; do
    name=${pair%%=*}; log=${pair#*=}
    [ -f "$log" ] || continue
    echo; echo "== $name: most common errors"
    grep -oE ' error: .*' "$log" | sed -E "s/'[^']*'/'X'/g" | sort | uniq -c | sort -rn | head -25
    echo; echo "== $name: first error in each failing file"
    awk '/ error: /{f=$1; sub(/:[0-9]+:[0-9]+:$/,"",f); if(!(f in s)){s[f]=1; print}}' "$log" | head -40
    echo; echo "== $name: missing symbols (link)"
    grep -oE '^\s+"_[A-Za-z0-9_]+", referenced from:' "$log" | sed -E 's/^\s+"_//; s/", referenced from://' | sort -u | head -200
  done
  for pair in "$@"; do
    name=${pair%%=*}; log=${pair#*=}
    [ -f "$log" ] || continue
    echo; echo "=================== full log: $name ==================="
    cat "$log"
  done
} > "$out"
