#!/bin/bash
# @DESCRIPTION: Scan committed history of each repo, fail if any leak.
# @USES_ENV: REPOS
# @CAPABILITIES:
#   • Loads configuration from /opt/rabbit-hole/.env and aborts if the file is missing.
#   • Splits a comma‑separated list of repository locations into separate entries for processing.
#   • Trims surrounding whitespace from each repository path before scanning.
#   • Runs gitleaks detection on each repository with redaction, no banner, and verbose output.
#   • Marks any repository that fails the gitleaks scan, setting a failure flag.
#   • Exits with a non‑zero status if any repository scan reported leaks, otherwise exits zero.

# If something shows up: git show <FIRST_7_CHARS_OF_COMMIT>:<FILE> | sed -n 'AFFECTED,LINESp'

set -u

if [ -f "/opt/rabbit-hole/.env" ]; then
    source "/opt/rabbit-hole/.env"
else
    echo "❌ .env file not found in /opt/rabbit-hole"
    exit 1
fi

rc=0
IFS=',' read -ra REPO_ARRAY <<< "${REPOS[*]}"
for r in "${REPO_ARRAY[@]}"; do
  r=$(echo "$r" | xargs) # trim whitespace
  echo "== $r"
  gitleaks detect --redact --no-banner -v -s "$r" || rc=1
done
exit $rc
