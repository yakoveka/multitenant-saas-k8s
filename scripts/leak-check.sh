#!/usr/bin/env bash
# Fails when files about to be published contain private details.
# Generic patterns (private IPs, keys, tokens) live here. Private terms (app names, domains, registry paths)
# must not be published, so they come from a file outside this repo, set once per clone:
#   git config leakcheck.patterns /path/to/leak-patterns.txt
# A line carrying the marker "leak-check: allow" is exempt (e.g. a documented k3s default CIDR).
#
# Usage: scripts/leak-check.sh          scan staged files (pre-commit)
#        scripts/leak-check.sh --all    scan every tracked file
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

mode="--cached"
[[ "${1:-}" == "--all" ]] && mode=""

private_file="$(git config --get leakcheck.patterns || true)"
if [[ -z "$private_file" || ! -r "$private_file" ]]; then
  echo "leak-check: private pattern file not set or unreadable (git config leakcheck.patterns <path>)" >&2
  exit 2
fi

patterns="$(mktemp)"
trap 'rm -f "$patterns"' EXIT
cat > "$patterns" <<'EOF'
(^|[^0-9.])10\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}
(^|[^0-9.])192\.168\.[0-9]{1,3}\.[0-9]{1,3}
(^|[^0-9.])172\.(1[6-9]|2[0-9]|3[01])\.[0-9]{1,3}\.[0-9]{1,3}
-----BEGIN [A-Z ]*PRIVATE KEY
AGE-SECRET-KEY-
(ghp|gho|ghs|github_pat)_[A-Za-z0-9_]{20,}
EOF
# Comments and blank lines dropped: an empty pattern would match every line.
grep -v -E '^[[:space:]]*(#|$)' "$private_file" >> "$patterns" || true

# git grep exits 1 when nothing matches; that is the passing case.
hits="$(git grep $mode -n -I -i -E -f "$patterns" -- . ':!scripts/leak-check.sh' | grep -v 'leak-check: allow' || true)"
if [[ -n "$hits" ]]; then
  echo "leak-check: private details found (fix them, or mark a deliberate line 'leak-check: allow'):" >&2
  echo "$hits" >&2
  exit 1
fi
echo "leak-check: clean"
