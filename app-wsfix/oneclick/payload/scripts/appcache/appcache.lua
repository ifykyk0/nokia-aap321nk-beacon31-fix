-- wsfix appcache (first-open / discovery fix) for lighttpd mod_magnet.
--
-- Installed at: /configs/wsfix/appcache.lua
-- Wired in by   install_appcache.sh (appends a magnet.attract-raw-url-to block
--                to /webs/config/lighttpd.conf on every boot).
--
-- The Nokia WiFi app fires four parallel "GET /login_app.cgi?chk" probes when
-- it opens.  On stock firmware each probe costs 1.7-2.6 s and they serialise,
-- so the first launch waited 5-9 s and the app showed
-- "Can't find your Nokia WiFi device".  The same applies to the devmap CGI
-- (2.8-4.7 s).  This script answers those two probes from a tmpfs cache in
-- milliseconds.
--
-- Only plain GET requests with the exact stock query string are intercepted.
-- POST, other query strings, a missing cache file, and refresh probes carrying
-- X-WS-Refresh: 1 continue to the real CGI, so behaviour stays compatible.

local r = lighty.r
local path = r.req_attr["uri.path"] or ""
local query = r.req_attr["uri.query"] or ""
local method = r.req_attr["request.method"] or ""
local refresh = ""

if r.req_header ~= nil then
    refresh = r.req_header["x-ws-refresh"] or ""
end

if refresh == "1" then
    return 0
end

local function serve(file)
    if lighty.stat(file) == nil then
        return 0
    end
    lighty.header["Content-Type"] = "text/html;charset=UTF-8"
    lighty.header["Cache-Control"] = "no-cache, no-store, must-revalidate"
    lighty.header["Pragma"] = "no-cache"
    lighty.header["Expires"] = "0"
    lighty.header["X-Frame-Options"] = "SAMEORIGIN"
    lighty.header["X-Content-Type-Options"] = "nosniff"
    lighty.header["X-XSS-Protection"] = "1; mode=block"
    lighty.header["Referrer-Policy"] = "no-referrer"
    lighty.header["Content-Security-Policy"] =
        "default-src 'self' *.NokiaWifi.com ws://www.webgui.nokiawifi.com:8099 'unsafe-inline' 'unsafe-eval';img-src * data: 'unsafe-inline'"
    lighty.header["Strict-Transport-Security"] = "max-age=2592000; includeSubdomains"
    lighty.header["Access-Control-Allow-Origin"] = "http://localhost:8080"
    lighty.header["Access-Control-Allow-Credentials"] = "true"
    lighty.header["X-WS-Cache"] = "hit"
    lighty.content = { { filename = file } }
    return 200
end

if method == "GET" and path == "/login_app.cgi" and query == "chk" then
    return serve("/webs/appcache/login_chk.html")
elseif method == "GET" and path == "/get_devmap_cap_status_app.cgi" and query == "" then
    return serve("/webs/appcache/devmap.html")
end

return 0
