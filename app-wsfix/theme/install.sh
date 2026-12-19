#!/bin/sh
# Install / refresh the login-page theme on a running gateway.
# The theme files must already be copied to /configs/wsfix/ambient/.
set -eu
cd /configs/wsfix
[ -f ambient/apply.sh ] || {
    echo "missing /configs/wsfix/ambient/apply.sh -- copy the theme files first" >&2
    exit 1
}
chmod 755 ambient/apply.sh

if ! grep -q 'ambient/apply.sh' ws_app_boot.sh; then
    grep -q '^    # Local dashboard (live clients' ws_app_boot.sh
    sed '/^    # Local dashboard (live clients/i\    [ ! -f /configs/wsfix/ambient/apply.sh ] || /bin/sh /configs/wsfix/ambient/apply.sh || true' ws_app_boot.sh > ambient/newhook
    sh -n ambient/newhook
    chmod 755 ambient/newhook
    mv ambient/newhook ws_app_boot.sh
fi

sh ambient/apply.sh
grep -c ambient:start /webs/web_whw/index.html
for f in loop.mp4 hands.png ambient.js ambient.css; do
    curl -ksm 8 -o /dev/null -w '%{http_code} %{content_type} %{size_download}\n' https://127.0.0.1/web_whw/ambient/$f
done
