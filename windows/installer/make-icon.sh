#!/bin/sh
# Makes the icon of both programs and the picture in the window from the SVG of the Linux version. Needs rsvg-convert and ImageMagick:
#   docker run --rm -v "$PWD:/src" -w /src alpine sh -c 'apk add rsvg-convert imagemagick && sh windows/installer/make-icon.sh'
set -e
cd "$(dirname "$0")/../.."
svg=linux/packaging/icons/io.github.kdanet.Syncliko.svg
assets=windows/src/Syncliko.Window/Assets
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$assets"
# Windows gives small icons no margin of its own, so they get less than on Linux.
sed 's/viewBox="0 0 128 128"/viewBox="5 5 118 118"/' "$svg" > "$tmp/icon.svg"
grep -q 'viewBox="5 5 118 118"' "$tmp/icon.svg"
for n in 16 20 24 32 40 48 64 256; do rsvg-convert -w $n -h $n "$tmp/icon.svg" -o "$tmp/$n.png"; done
cp "$tmp/256.png" "$assets/Syncliko.png"
magick=$(command -v magick || command -v convert)
"$magick" "$tmp/16.png" "$tmp/20.png" "$tmp/24.png" "$tmp/32.png" "$tmp/40.png" "$tmp/48.png" "$tmp/64.png" "$tmp/256.png" "$assets/Syncliko.ico"
