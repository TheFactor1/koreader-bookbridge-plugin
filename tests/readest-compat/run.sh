#!/bin/bash
# Bookbridge calls functions inside Readest's plugin, and Readest updates
# itself. SYNC.missing (main.lua) says which of those names a Readest no
# longer has. This runs the real function against the NAMES defined in real
# Readest sources: every copy under ~/.cache/bookbridge-tests/readest/<version>/
# (or $READEST_SRC_DIRS, space separated). The sources are only read as text,
# never run. Names only -- a changed argument list is not seen.
# No copy at hand -> SKIP (put an unzipped readest.koplugin there).
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); REPO=$(cd "$HERE/../.." && pwd)
KDIR=${KOREADER_DIR:-$(ls -d ~/.local/opt/koreader-*/lib/koreader 2>/dev/null | sort -V | tail -1)}
[ -x "${KDIR:-/nonexistent}/luajit" ] || { echo "SKIP  no local KOReader (set KOREADER_DIR)"; exit 3; }
DIRS=${READEST_SRC_DIRS:-$(ls -d ~/.cache/bookbridge-tests/readest/*/ 2>/dev/null | tr '\n' ' ')}
[ -n "${DIRS// /}" ] || { echo "SKIP  no Readest plugin copy to check against"; exit 3; }
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
M="$REPO/bookbridge.koplugin/main.lua"
awk '/^-- ===== SYNC begin/{f=1} f{print} f&&/^-- ===== SYNC end/{exit}' "$M" | sed 's/^local SYNC = {/SYNC = {/' > "$W/fns.lua"
grep -q "^function SYNC.missing" "$W/fns.lua" || { echo "FAIL  could not extract SYNC.missing"; exit 1; }
cd "$KDIR" || exit 1
W="$W" DIRS="$DIRS" ./luajit - <<'LUA'
package.path = "frontend/?.lua;common/?.lua;" .. package.path
package.cpath = "common/?.so;libs/?.so;" .. package.cpath
local W = os.getenv("W")
_ = function(s) return s end
lfs = require("libs/libkoreader-lfs")
JSON = require("json"); T = require("ffi/util").template
DataStorage = { getSettingsDir = function() return W end }
local LOG = {}
debugLog = function(m) LOG[#LOG + 1] = m end
CO = { installedVersion = function() return "test" end }
assert(loadfile(W .. "/fns.lua"))()
local pass, fail = 0, 0
local function ck(c, m) if c then pass = pass + 1; print("PASS  " .. m) else fail = fail + 1; print("FAIL  " .. m) end end

-- the function names a source file defines, as a table of stand-ins
local function names(path)
    local f = io.open(path); if not f then return nil end
    local t = {}
    for line in f:lines() do
        local n = line:match("^function%s+[%w_]+[.:]([%w_]+)%s*%(") or line:match("^[%w_]+%.([%w_]+)%s*=%s*function")
        if n then t[n] = function() end end
    end
    f:close(); return t
end
local MODS = {}
for _unused, need in ipairs(SYNC.NEEDS.modules) do MODS[#MODS + 1] = need[1] end
local function readest(dir, edit)
    for _unused, m in ipairs(MODS) do package.loaded[m] = names(dir .. "/" .. m:gsub("%.", "/") .. ".lua") end
    local rs = names(dir .. "/main.lua") or {}
    rs.path = dir
    if edit then edit(rs) end
    SYNC.missing_for, SYNC.missing_list = nil, nil
    return rs
end

local n = 0
for dir in os.getenv("DIRS"):gmatch("%S+") do
    dir = dir:gsub("/$", "")
    if lfs.attributes(dir .. "/main.lua", "mode") == "file" then
        n = n + 1
        local gone = SYNC.missing(readest(dir))
        ck(#gone == 0, "Readest " .. dir:match("[^/]+$") .. " has everything Bookbridge calls"
            .. (#gone > 0 and (" -- GONE: " .. table.concat(gone, ", ")) or ""))
    end
end
ck(n > 0, n .. " Readest version(s) checked")
local dir = os.getenv("DIRS"):match("%S+"):gsub("/$", "")

-- a Readest that renamed things
LOG = {}
local rs = readest(dir, function(r) r.pushBookStats = nil; package.loaded["library.librarystore"]._getRowRaw = nil end)
local gone = SYNC.missing(rs)
ck(#gone == 2 and gone[1] == "pushBookStats" and gone[2] == "library.librarystore._getRowRaw", "a renamed plugin function and a renamed store function are both named")
ck(#LOG == 1 and LOG[1]:find("no longer has: pushBookStats", 1, true), "  ...and written to the debug log, once")
SYNC.missing(rs); ck(#LOG == 1, "  ...not again on the next look (the answer is kept)")
ck(#SYNC.missing(readest(dir)) == 0, "a new Readest object (after an update and restart) is looked at afresh")

-- a module that is on disk and won't load yet: not "gone", and asked again
local broken = W .. "/readest-loading"
os.execute("mkdir -p '" .. broken .. "/library' && cp '" .. dir .. "/main.lua' '" .. broken .. "/' && echo 'this is not lua' > '" .. broken .. "/library/syncbooks.lua'")
rs = readest(dir, function(r) r.path = broken; package.loaded["library.syncbooks"] = nil end)
package.path = broken .. "/?.lua;" .. package.path
gone = SYNC.missing(rs)
ck(#gone == 0 and SYNC.missing_list == nil, "a module that is there and won't load yet is not called gone, and is asked about again")
-- a module that is not there at all
os.remove(broken .. "/library/syncbooks.lua")
rs = readest(dir, function(r) r.path = broken; package.loaded["library.syncbooks"] = nil end)
gone = SYNC.missing(rs)
ck(#gone == 1 and gone[1] == "library.syncbooks", "a module that is not on disk at all is named")
ck(#SYNC.missing(nil) == 0 and #SYNC.missing("x") == 0, "no Readest at all -> nothing to report")
print(("\n%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
LUA
