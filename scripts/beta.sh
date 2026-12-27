#!/bin/zsh
# A beta of the Linux and Windows clients, as a pre-release on GitHub. Phones and Macs stay with the version they have: "latest" doesn't
# move, and neither the Mac's update check nor Obtainium offers it. Whoever has a beta hears of the next one and of the final version.
#   scripts/beta.sh            collect the files and the notes in dist/beta/ and check them
#   scripts/beta.sh --publish  also tag vX.Y.Z-beta.N and create the pre-release
set -euo pipefail
cd "${0:A:h:h}"
die() { print -u2 "✗ $*"; exit 1; }
VERSION=$(sed -n 's/^version = "\(.*\)"/\1/p' linux/Cargo.toml)
WINDOWS=$(sed -n 's:.*<Version>\(.*\)</Version>.*:\1:p' windows/Directory.Build.props)
[[ "$VERSION" == "$WINDOWS" ]] || die "versions differ: Linux $VERSION, Windows $WINDOWS"
[[ "$VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+-beta\.[0-9]+$' ]] || die "$VERSION isn't a beta"
grep -q "^## $VERSION " CHANGELOG.md || die "CHANGELOG.md has no '## $VERSION' section"
OUT=dist/beta
rm -rf "$OUT"
FILES=($(scripts/clients.sh "$OUT"))
(cd "$OUT" && shasum -a 256 $FILES > SHA256SUMS)
{
  awk -v v="## $VERSION " 'index($0, v) == 1 {on=1; next} on && /^## / {exit} on' CHANGELOG.md
  print -- "\n### Install\n"
  print -- "- **Windows 11**: \`Syncliko-x64.exe\`, or \`Syncliko-arm64.exe\` on a PC with an Arm processor. It isn't signed yet, so Windows warns about an unknown publisher: More info → Run anyway. If Smart App Control is on, Windows doesn't let it run at all; wait for the final version then."
  print -- "- **Debian, Ubuntu**: \`sudo apt install ./syncliko-linux-amd64.deb\`. **Fedora**: \`sudo dnf install ./syncliko-linux-amd64.rpm\`. **Arch**: \`sudo pacman -U syncliko-linux-amd64.pkg.tar.zst\`. Needs GTK 4.14 and libadwaita 1.5, as in Ubuntu 24.04. On Arm take the files with \`arm64\`."
  print -- "- **Servers**: \`syncliko-linux-amd64.tar.gz\` has one program that runs on any Linux. \`syncliko join\` adds it to your devices."
  print -- "- Phone and Mac: Syncliko 0.6.0 from the [latest release](https://github.com/kdanet/syncliko/releases/latest)."
  print -- "\n### Verify\n"
  print -- "Built by [GitHub Actions](https://github.com/kdanet/syncliko/actions) from the code of this tag.\n"
  print '```'; cat "$OUT/SHA256SUMS"; print '```'
} > "$OUT/notes.md"
cat "$OUT/SHA256SUMS"
if [[ "${1:-}" == "--publish" ]]; then
  ! git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null || die "tag v$VERSION already exists"
  git tag -a "v$VERSION" -m "Syncliko $VERSION"
  git push origin "v$VERSION"
  (cd "$OUT" && gh release create "v$VERSION" $FILES SHA256SUMS --repo kdanet/syncliko --title "Syncliko $VERSION" --notes-file notes.md --prerelease --latest=false --verify-tag)
else
  print "\nCollected in $OUT. Run scripts/beta.sh --publish to tag and upload."
fi
