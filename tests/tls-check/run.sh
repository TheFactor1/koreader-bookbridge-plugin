#!/bin/bash
# GitHub downloads check the certificate: its chain and its name.
#
# KOReader's HTTPS checks neither by default, and LuaSec's verify = "peer"
# checks the chain only -- a certificate for ANOTHER site, signed by a
# trusted CA, is accepted. The updater and the companion installer run what
# they download, so Bookbridge.verifiedTls (main.lua) checks both for
# GitHub's hosts. This runs the real function against two local TLS servers
# (a throwaway CA; one certificate for "localhost", one for another name)
# and, when online, against GitHub itself with KOReader's own CA bundle.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); REPO=$(cd "$HERE/../.." && pwd)
KDIR=${KOREADER_DIR:-$(ls -d ~/.local/opt/koreader-*/lib/koreader 2>/dev/null | sort -V | tail -1)}
[ -x "${KDIR:-/nonexistent}/luajit" ] || { echo "SKIP  no local KOReader (set KOREADER_DIR)"; exit 3; }
command -v openssl >/dev/null || { echo "SKIP  no openssl"; exit 3; }

W=$(mktemp -d); PIDS=()
trap 'for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; rm -rf "$W"' EXIT
awk '/^-- ===== GitHub.s certificate is checked =====/{f=1} /^local function doHttpDownloadToFile/{exit} f{print}' \
    "$REPO/bookbridge.koplugin/main.lua" > "$W/fn.lua"
grep -q "^function Bookbridge.verifiedTls" "$W/fn.lua" || { echo "FAIL  could not extract verifiedTls from main.lua"; exit 1; }

( cd "$W"
  openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 2 -subj "/CN=Throwaway CA" 2>/dev/null
  openssl req -x509 -newkey rsa:2048 -nodes -keyout other-ca.key -out other-ca.crt -days 2 -subj "/CN=Some other CA" 2>/dev/null
  for n in localhost wrong.example; do
      openssl req -newkey rsa:2048 -nodes -keyout $n.key -out $n.csr -subj "/CN=$n" 2>/dev/null
      printf 'subjectAltName=DNS:%s\n' "$n" > $n.ext
      openssl x509 -req -in $n.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out $n.crt -days 2 -extfile $n.ext 2>/dev/null
  done )
P_OK=${TLS_PORT_OK:-39461}; P_BAD=${TLS_PORT_BAD:-39462}
openssl s_server -accept "$P_OK"  -cert "$W/localhost.crt"     -key "$W/localhost.key"     -www -quiet >/dev/null 2>&1 & PIDS+=($!)
openssl s_server -accept "$P_BAD" -cert "$W/wrong.example.crt" -key "$W/wrong.example.key" -www -quiet >/dev/null 2>&1 & PIDS+=($!)
for _ in $(seq 20); do
    (exec 3<>/dev/tcp/127.0.0.1/"$P_OK") 2>/dev/null && (exec 3<>/dev/tcp/127.0.0.1/"$P_BAD") 2>/dev/null && break
    sleep 0.2
done

# (an install folder of the test's own, for "KOReader started from another folder")
mkdir -p "$W/app/plugins/bookbridge.koplugin" "$W/app/data" && cp "$KDIR/data/ca-bundle.crt" "$W/app/data/"
cd "$KDIR" || exit 1
KDIR="$KDIR" W="$W" P_OK="$P_OK" P_BAD="$P_BAD" BOOKBRIDGE_TLS_TEST_HOST=localhost ./luajit - <<'LUA'
local KDIR, W = os.getenv("KDIR"), os.getenv("W")
package.path = KDIR.."/frontend/?.lua;"..KDIR.."/common/?.lua;"..package.path
package.cpath = KDIR.."/common/?.so;"..KDIR.."/libs/?.so;"..package.cpath
local ffi = require("ffi")
ffi.cdef[[int setenv(const char *, const char *, int); int unsetenv(const char *);]]
local socket, http, https, ltn12 = require("socket"), require("socket.http"), require("ssl.https"), require("ltn12")
local lfs = require("libs/libkoreader-lfs")
local LOG = {}
local src = io.open(W.."/fn.lua"):read("*a")
local Bookbridge = {}
assert(load("local Bookbridge, socket, http, https, lfs, debugLog, getPluginDir = ...\n"..src))(
    Bookbridge, socket, http, https, lfs, function(m) LOG[#LOG + 1] = m end, function() return W.."/app/plugins/bookbridge.koplugin" end)

local pass, fail = 0, 0
local function ck(c, m) if c then pass = pass + 1; print("PASS  "..m) else fail = fail + 1; print("FAIL  "..m) end end
local function get(url, ca)
    if ca then ffi.C.setenv("BOOKBRIDGE_TLS_TEST_CA", ca, 1) else ffi.C.unsetenv("BOOKBRIDGE_TLS_TEST_CA") end
    local request = { method = "GET", url = url, sink = ltn12.sink.null() }
    local requester = Bookbridge.verifiedTls(request)
    local checked = requester ~= nil
    local ok, code = pcall(function() return socket.skip(1, (requester or https).request(request)) end)
    return checked, ok and code or ("raised: "..tostring(code))
end

-- the names a certificate may carry
local function cert(names, cn)
    return { extensions = function() return names and { ["2.5.29.17"] = { name = "X509v3 Subject Alternative Name", dNSName = names } } or {} end,
             subject = function() return { { name = "commonName", value = cn or "nobody" } } end }
end
ck(Bookbridge.certNamesHost(cert({ "github.com", "www.github.com" }), "GitHub.com") == true, "an exact name fits, whatever the case")
ck(Bookbridge.certNamesHost(cert({ "*.github.com" }), "api.github.com") == true, "*.github.com fits api.github.com")
ck(not Bookbridge.certNamesHost(cert({ "*.github.com" }), "github.com"), "  ...but not the bare github.com")
ck(not Bookbridge.certNamesHost(cert({ "*.github.com" }), "a.b.github.com"), "  ...nor two labels deep")
ck(not Bookbridge.certNamesHost(cert({ "*.github.com" }), "evilgithub.com"), "  ...nor a look-alike")
ck(not Bookbridge.certNamesHost(cert({ "example.org" }, "api.github.com"), "api.github.com"), "the common name is ignored when alternative names are listed")
ck(Bookbridge.certNamesHost(cert(nil, "api.github.com"), "api.github.com") == true, "no alternative names at all -> the common name counts")
ck(not Bookbridge.certNamesHost(nil, "api.github.com"), "no certificate -> refused")

-- which hosts are checked
local function checks(url) ffi.C.unsetenv("BOOKBRIDGE_TLS_TEST_CA"); return Bookbridge.verifiedTls({ url = url }) ~= nil end
ck(checks("https://api.github.com/repos/x/y/releases/latest"), "api.github.com is checked")
ck(checks("https://raw.githubusercontent.com/x/y/main/f"), "raw.githubusercontent.com is checked")
ck(checks("https://release-assets.githubusercontent.com/a?b=c"), "release downloads' own host is checked")
ck(checks("https://github.com/x/y/releases/download/v1/z.zip"), "github.com is checked")
ck(not checks("https://books.example.org/manifest.json"), "your own update server is left as it was")
ck(not checks("https://notgithub.com/x"), "a look-alike host is not treated as GitHub")
ck(not checks("http://github.com/x"), "plain http is left alone (nothing to check)")
ck(Bookbridge.verifiedTls({ url = "https://api.github.com/", create = function() end }) == nil, "a request already going through the proxy is left alone")

-- against real servers
local P_OK, P_BAD = os.getenv("P_OK"), os.getenv("P_BAD")
local checked, code = get("https://localhost:"..P_OK.."/", W.."/ca.crt")
ck(checked and code == 200, "right name, trusted CA -> downloaded (HTTP "..tostring(code)..")")
checked, code = get("https://localhost:"..P_BAD.."/", W.."/ca.crt")
ck(checked and code == "certificate is for another site" and Bookbridge.tlsRefused(code),
    "a trusted certificate for ANOTHER site -> refused ("..tostring(code)..")")
checked, code = get("https://localhost:"..P_OK.."/", W.."/other-ca.crt")
ck(checked and type(code) == "string" and Bookbridge.tlsRefused(code), "right name, CA nobody trusts -> refused ("..tostring(code)..")")
checked, code = get("https://localhost:"..P_OK.."/", KDIR.."/data/ca-bundle.crt")
ck(checked and type(code) == "string" and Bookbridge.tlsRefused(code), "  ...same against KOReader's own CA bundle")
-- what an unchecked request does with the same wrong-name server: this is the hole
local request = { method = "GET", url = "https://localhost:"..P_BAD.."/", sink = ltn12.sink.null() }
local _ok, plain = pcall(function() return socket.skip(1, https.request(request)) end)
ck(plain == 200, "(KOReader's plain https accepts that wrong-name server: HTTP "..tostring(plain)..")")
-- no bundle on this KOReader: says so, goes ahead unchecked
LOG = {}
checked, code = get("https://localhost:"..P_OK.."/", W.."/no-such-bundle.crt")
ck(not checked and code == 200 and (LOG[1] or ""):find("not being checked", 1, true), "no CA bundle -> logged, and the download goes ahead unchecked")

ck(not Bookbridge.tlsRefused("tlsv13 alert certificate required") and not Bookbridge.tlsRefused("connection refused") and not Bookbridge.tlsRefused(200),
    "another server's own certificate demand, or a plain failure, isn't reported as a failed check")
-- KOReader started from another folder: the bundle is still found, beside the plugin
do
    local here = lfs.currentdir(); lfs.chdir("/")
    ffi.C.unsetenv("BOOKBRIDGE_TLS_TEST_CA"); LOG = {}
    ck(Bookbridge.verifiedTls({ url = "https://api.github.com/x" }) ~= nil and #LOG == 0, "started from another folder: the CA bundle is found all the same")
    lfs.chdir(here)
end

-- GitHub itself, with the bundle KOReader ships
ck(lfs.attributes("data/ca-bundle.crt", "mode") == "file", "this KOReader ships data/ca-bundle.crt")
local probe = socket.tcp(); probe:settimeout(4)
local online = probe:connect("api.github.com", 443); probe:close()
if not online then
    print("SKIP  offline: GitHub's own certificate not tried")
else
    for _, url in ipairs({ "https://api.github.com/zen", "https://raw.githubusercontent.com/TheFactor1/koreader-bookbridge-plugin/master/README.md",
                           "https://github.com/TheFactor1/koreader-bookbridge-plugin/archive/refs/tags/v0.9.8.zip" }) do
        local c2, code2 = get(url, nil)
        ck(c2 and code2 == 200, "GitHub passes the check: "..url:match("^https://([^/]+)").." (HTTP "..tostring(code2)..")")
    end
end

print(pass.." passed, "..fail.." failed")
os.exit(fail == 0 and 0 or 1)
LUA
