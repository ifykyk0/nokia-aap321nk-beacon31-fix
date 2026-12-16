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

-- --- optional dashboard password (HTTP Basic, still mod_magnet) -------------
-- /configs/wsfix/dashboard_auth.sh writes the credentials file; when it is
-- missing the dashboard stays open on the LAN.  Checking here instead of in
-- lighttpd.conf means no daemon restart, so the stock Nokia app, its CGIs,
-- Wi-Fi and the firewall are untouched.
local AUTH_FILE = "/configs/wsfix/dashboard_auth.lua"
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function b64decode(s)
    s = s:gsub("%s", "")
    local out, buf, bits = {}, 0, 0
    for i = 1, #s do
        local c = s:sub(i, i)
        if c == "=" then break end
        local p = B64:find(c, 1, true)
        if p ~= nil then
            buf = buf * 64 + (p - 1)
            bits = bits + 6
            if bits >= 8 then
                bits = bits - 8
                out[#out + 1] = string.char(math.floor(buf / 2 ^ bits) % 256)
                buf = buf % 2 ^ bits
            end
        end
    end
    return table.concat(out)
end

-- false = password not configured, true = configured (cfg nil means the file
-- is there but broken, in which case access is denied).
local function auth_config()
    local fh = io.open(AUTH_FILE, "r")
    if fh == nil then
        return false, nil
    end
    fh:close()
    local chunk = loadfile(AUTH_FILE)
    if chunk == nil then
        return true, nil
    end
    local ok, cfg = pcall(chunk)
    if not ok or type(cfg) ~= "table" or type(cfg.user) ~= "string"
        or type(cfg.pass) ~= "string" then
        return true, nil
    end
    return true, cfg
end

local function authorized(cfg)
    local h = ""
    if r.req_header ~= nil then
        h = r.req_header["authorization"] or ""
    end
    local enc = h:match("^[Bb][Aa][Ss][Ii][Cc]%s+(.+)$")
    if enc == nil then
        return false
    end
    local user, pass = b64decode(enc):match("^([^:]*):(.*)$")
    if user == nil then
        return false
    end
    return user == cfg.user and pass == cfg.pass
end

if path:sub(1, 6) == "/wsfix" then
    local need_auth, cfg = auth_config()
    if need_auth and (cfg == nil or not authorized(cfg)) then
        lighty.header["WWW-Authenticate"] = 'Basic realm="Nokia WiFi - Live Clients", charset="UTF-8"'
        lighty.header["Cache-Control"] = "no-store"
        lighty.header["X-Robots-Tag"] = "noindex, nofollow, noarchive"
        lighty.header["X-Content-Type-Options"] = "nosniff"
        return 401
    end
end
-- --- end dashboard password -------------------------------------------------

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
