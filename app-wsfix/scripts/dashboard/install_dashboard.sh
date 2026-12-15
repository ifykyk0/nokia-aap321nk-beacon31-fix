#!/bin/sh
# Install the local dashboard from /configs/wsfix/www into the tmpfs web root.
#
# /webs is an overlay on tmpfs, so the dashboard disappears on reboot and has
# to be copied back by the boot hook.  The persistent source lives on
# /configs/wsfix/www.  Idempotent: files are only replaced when their content
# changed, so repeated runs during firewall reloads are cheap.
#
# Layout (the vendor lighttpd only runs CGIs that live directly in /webs, a
# CGI in a subdirectory returns 500 even when it is an untouched stock CGI):
#
#   /webs/wsfix/index.html   -> http://<router>/wsfix/
#   /webs/wsfix_api.cgi      -> http://<router>/wsfix_api.cgi
#
# The page calls the API with an absolute path, so it works from /wsfix/.

set -e

SRC_DIR=/configs/wsfix/www
DST_DIR=/webs/wsfix

[ -d "$SRC_DIR" ] || exit 0

mkdir -p "$DST_DIR"

copy_if_changed() {
    src="$1"
    dst="$2"
    [ -f "$src" ] || return 0
    if [ -f "$dst" ] && [ "$(md5sum < "$src")" = "$(md5sum < "$dst")" ]; then
        return 0
    fi
    cp -f "$src" "$dst"
}

copy_if_changed "$SRC_DIR/index.html" "$DST_DIR/index.html"
copy_if_changed "$SRC_DIR/api.cgi"    "/webs/wsfix_api.cgi"

# Remove the old layout, where the API lived inside the subdirectory and
# could never execute.
rm -f "$DST_DIR/api.cgi"

chmod 755 "$DST_DIR" /webs/wsfix_api.cgi 2>/dev/null || true
chmod 644 "$DST_DIR/index.html" 2>/dev/null || true
