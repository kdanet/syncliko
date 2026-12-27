#!/bin/zsh
# Fetches the Linux and Windows files that GitHub Actions built from this commit, checked and under the names of a release:
#   scripts/clients.sh <folder>
# This Mac can't build them, and what is released should be what was tested. So the commit has to be on GitHub, with both workflows green.
set -euo pipefail
OUT=${1:?which folder?}; OUT=${OUT:a}
cd "${0:A:h:h}"
die() { print -u2 "✗ $*"; exit 1; }
REPO=kdanet/syncliko
FILES=(Syncliko-{x64,arm64}.exe syncliko-linux-{amd64,arm64}.{deb,rpm,pkg.tar.zst,tar.gz})

[[ -z "$(git status --porcelain)" ]] || die "commit your changes first: the files are built from a commit"
# This commit, or the last one that changed what the programs are built from.
COMMITS=($(git rev-parse HEAD) $(git log -1 --format=%H -- linux windows protocol .github LICENSE))
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
for workflow in Windows Linux; do
  run=
  for commit in $COMMITS; do
    [[ -n "$run" ]] || run=$(gh run list --repo $REPO --commit "$commit" --workflow $workflow --event push --status success --limit 1 --json databaseId --jq '.[].databaseId')
  done
  [[ -n "$run" ]] || die "no successful $workflow run for $COMMITS[1]; push it and wait for https://github.com/$REPO/actions"
  for artifact in ${(f)"$(gh api "repos/$REPO/actions/runs/$run/artifacts" --jq '.artifacts[].name | select(startswith("Syncliko-"))')"}; do
    gh run download "$run" --repo $REPO --name "$artifact" --dir "$TMP/$workflow/$artifact" &
  done
done
wait # whatever failed is missing below
mkdir -p "$OUT"
for exe in "$TMP"/Windows/*/*.exe; do (cd "${exe:h}" && tr -d '\r' < "${exe:t}.sha256" | shasum -a 256 -c - >/dev/null) || die "${exe:t} arrived damaged"; done # written on Windows
for file in $FILES; do
  found=("$TMP"/*/*/"$file"(N))
  (( $#found == 1 )) || die "$file is missing"
  cp "$found[1]" "$OUT/"
done
print -l $FILES
