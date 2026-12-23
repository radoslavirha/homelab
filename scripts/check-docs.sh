#!/usr/bin/env bash
# check-docs.sh — find stale references in docs and agent files.
#
# Checks one thing, exit 1 if it fails:
#   paths  every repo path a file mentions (iac/…, gitops/…, docs/…, provisioner/…, .apm/…,
#          .github/workflows/…) exists. The match stops at a placeholder (<x>, *, {x}, $X), so
#          templated paths are checked up to their last literal directory. URLs and ../relative
#          links are ignored. A line containing "check-docs:ignore" is skipped — use it for
#          history that names a removed path on purpose.
#
# Usage:
#   check-docs.sh               check README.md, AGENTS.md, docs/*.md and every .md under .apm/ and gitops/
#   check-docs.sh FILE...       check only these files
#
# Runs from anywhere inside the repo. Needs only git, awk, grep and sed (BSD or GNU) and bash 3.2,
# the macOS default.
set -eu

root=$(git rev-parse --show-toplevel)
cd "$root"

if [ $# -gt 0 ]; then
  files=("$@")
else
  files=(README.md AGENTS.md)
  for f in docs/*.md; do files+=("$f"); done
  while IFS= read -r f; do files+=("$f"); done < <(find .apm gitops -name '*.md' | sort)
fi

findings=$(mktemp)
trap 'rm -f "$findings"' EXIT

for f in "${files[@]}"; do
  [ -f "$f" ] || { echo "$f: no such file" >> "$findings"; continue; }

  # paths — a repo path starts the line or follows whitespace, a backtick, a quote, ( or [.
  grep -nE '(^|[[:space:]`"(\[])(iac|gitops|docs|provisioner|\.apm|\.github/workflows)/' "$f" |
    grep -v 'check-docs:ignore' |
    while IFS= read -r hit; do
      line=${hit%%:*}
      printf '%s\n' "${hit#*:}" |
        grep -oE '(^|[[:space:]`"(\[])(iac|gitops|docs|provisioner|\.apm|\.github/workflows)/[A-Za-z0-9._/-]*' |
        sed -E 's/^[[:space:]`"(\[]+//; s/[.,:;]+$//' |
        while IFS= read -r p; do
          [ -e "$p" ] || echo "$f:$line: missing path: $p" >> "$findings"
        done
    done
done

if [ -s "$findings" ]; then
  cat "$findings"
  echo "check-docs: $(wc -l < "$findings" | tr -d ' ') finding(s)"
  exit 1
fi
echo "check-docs: clean (${#files[@]} files)"
