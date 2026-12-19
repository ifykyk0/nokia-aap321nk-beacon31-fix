#!/bin/sh
set -eu
src=/configs/wsfix/ambient
web=/webs/web_whw
page=$web/index.html
test -s "$page"
tmp="$page.ambient.$$"
trap 'rm -f "$tmp"' EXIT
if [ "${1:-}" = off ]; then
    touch "$src/disabled"
    sed 's@<!--ambient:start-->.*<!--ambient:end-->@@' "$page" > "$tmp"
else
    [ ! -e "$src/disabled" ] || exit 0
    mkdir -p "$web/ambient"
    for file in ambient.css ambient.js hands.png loop.mp4; do
        test -s "$src/$file"
        if ! cmp -s "$src/$file" "$web/ambient/$file"; then
            cp "$src/$file" "$web/ambient/$file.$$"
            chmod 644 "$web/ambient/$file.$$"
            mv "$web/ambient/$file.$$" "$web/ambient/$file"
        fi
    done
    if grep -q 'ambient:start' "$page"; then exit 0; fi
    grep -q '<app-root>' "$page"
    sed 's@</head>@<!--ambient:start--><link rel="stylesheet" href="ambient/ambient.css"><script defer src="ambient/ambient.js"></script><!--ambient:end--></head>@' "$page" > "$tmp"
    grep -q 'ambient:end' "$tmp"
fi
grep -q '</head>' "$tmp"
chmod 644 "$tmp"
mv "$tmp" "$page"
