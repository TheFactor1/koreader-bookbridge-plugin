#!/bin/bash
# Turning to a results page no longer waits for that page's covers.
#
# The covers of every page after the first were downloaded inside the
# menu's own repaint, on the main process: up to five downloads in a row
# before the page appeared, each allowed 30 s. Bookbridge.fetchCoversBehind
# (main.lua) now fetches them in a subprocess while the page is already on
# screen and paints it again when they are in. This runs the real function
# with KOReader's real fork (ffi/util) and a download stub that takes its
# time, and checks: the call returns at once; the covers arrive; the page
# is painted again only if the menu is still open; a page turned meanwhile
# gets its own fetch; nothing is asked twice; no subprocess is left behind.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); REPO=$(cd "$HERE/../.." && pwd); M="$REPO/bookbridge.koplugin/main.lua"
KDIR=${KOREADER_DIR:-$(ls -d ~/.local/opt/koreader-*/lib/koreader 2>/dev/null | sort -V | tail -1)}
[ -x "${KDIR:-/nonexistent}/luajit" ] || { echo "SKIP  no local KOReader (set KOREADER_DIR)"; exit 3; }
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
awk '/^function Bookbridge.fetchCoversBehind\(/{f=1} f{print} f&&/^end$/{exit}' "$M" > "$W/fn.lua"
grep -q "function Bookbridge.fetchCoversBehind" "$W/fn.lua" || { echo "FAIL  could not extract fetchCoversBehind"; exit 1; }
# the menu's side: the repaint must not download anything itself any more
awk '/^local function attachCoverSupport\(/{f=1} f{print} f&&/^end$/{exit}' "$M" > "$W/attach.lua"

cd "$KDIR" || exit 1
W="$W" ./luajit - <<'LUA'
package.path = "./?.lua;frontend/?.lua;common/?.lua;" .. package.path
package.cpath = "common/?.so;libs/?.so;" .. package.cpath
local W = os.getenv("W")
local ffiutil = require("ffi/util")
lfs = require("libs/libkoreader-lfs")
COVER_CACHE_DIR = W .. "/covers"; lfs.mkdir(COVER_CACHE_DIR)
coverCacheKey = function(u) return (u:gsub("[^%w]", "_")) end
local EVICTS = 0
evictOldCovers = function() EVICTS = EVICTS + 1 end
-- the download: 0.4 s a cover; "missing" ones never arrive; each ask leaves a mark
downloadCoverToPath = function(_server, _cookie, url)
    local mark = io.open(W .. "/asked", "a"); mark:write(url, "\n"); mark:close()
    ffiutil.usleep(400000)
    if url:find("missing", 1, true) then return nil end
    local f = io.open(COVER_CACHE_DIR .. "/" .. coverCacheKey(url), "w"); f:write("img"); f:close()
end
local QUEUE = {}
UIManager = { scheduleIn = function(_s, t, f) QUEUE[#QUEUE + 1] = f end }
Bookbridge = {}
dofile(W .. "/fn.lua")

local pass, fail = 0, 0
local function ck(c, m) if c then pass = pass + 1; print("PASS  " .. m) else fail = fail + 1; print("FAIL  " .. m) end end
local function asked() local n = 0; local f = io.open(W .. "/asked"); if f then for _ in f:lines() do n = n + 1 end f:close() end return n end
-- runs the scheduled polls until nothing is scheduled (or 10 s)
local function settle()
    local t0 = os.time()
    while #QUEUE > 0 and os.time() - t0 < 10 do
        local q = QUEUE; QUEUE = {}
        for _, f in ipairs(q) do f() end
        ffiutil.usleep(50000)
    end
end
local function new_menu(n)
    local menu = { perpage = 5, page = 1, item_table = {}, paints = 0, closes = 0 }
    for i = 1, n do menu.item_table[i] = { cover_url = "http://x/cover" .. i } end
    -- what the real repaint does about covers: shows the ones there, asks for the rest
    menu.updateItems = function(self)
        self.paints = self.paints + 1
        local offset, missing = (self.page - 1) * self.perpage, {}
        for _, item in ipairs(self.item_table) do item.state = nil end
        for idx = 1, self.perpage do
            local item = self.item_table[offset + idx]
            if item and item.cover_url and not item.cover_path and not item._cover_fetch_failed then missing[#missing + 1] = item end
            if item and item.cover_path then item.state = {} end
        end
        if #missing > 0 then Bookbridge.fetchCoversBehind(self, missing, "s", "c") end
    end
    menu.onCloseWidget = function(self) self.closes = self.closes + 1 end
    return menu
end
local function now() return ffiutil.getTimestamp and ffiutil.getTimestamp() or os.clock() end

-- 1. the page turn itself: back at once, covers follow, one more paint
local menu = new_menu(10)
local sock = require("socket")
local t0 = sock.gettime()
menu:updateItems()
local took = sock.gettime() - t0
ck(took < 0.2, string.format("the page is painted without waiting (%.0f ms; its five covers take 2 s)", took * 1000))
ck(menu._bb_cover_fetch ~= nil and menu.item_table[1].cover_path == nil, "...its covers are on their way")
menu:updateItems(); menu:updateItems()
settle()
local all = true; for i = 1, 5 do all = all and menu.item_table[i].cover_path ~= nil and menu.item_table[i].state ~= nil end
ck(all, "the covers arrived and are on the page")
ck(menu.paints == 4, "...with one more paint for them (" .. menu.paints .. " in all: three asked for, one for the covers)")
ck(asked() == 5, "painting twice more meanwhile asked for nothing twice (" .. asked() .. " downloads)")
ck(menu._bb_cover_fetch == nil and EVICTS == 1 and menu.item_table[6].cover_path == nil, "the next page's covers are left for when it is visited")

-- 2. turned to the next page while the first fetch runs: it gets its own
os.remove(W .. "/asked")
menu = new_menu(10); menu.item_table[8].cover_url = "http://x/missing8"
menu:updateItems()
menu.page = 2; menu:updateItems()
settle()
local second = true; for _, i in ipairs({ 6, 7, 9, 10 }) do second = second and menu.item_table[i].cover_path ~= nil and menu.item_table[i].state ~= nil end
ck(second, "a page turned to meanwhile gets its covers too")
ck(menu.item_table[8]._cover_fetch_failed == true and menu.item_table[8].cover_path == nil, "a cover that can't be had is marked, not shown")
local n = asked(); menu:updateItems(); settle()
ck(asked() == n and n == 10, "...and never asked for again (" .. n .. " downloads for 10 books)")

-- 3. the menu closed mid-fetch: no paint afterwards, nothing left running
menu = new_menu(5)
for i = 1, 5 do menu.item_table[i].cover_url = "http://x/late" .. i end
menu:updateItems()
local pid = menu._bb_cover_fetch
menu:onCloseWidget()
ck(menu.closes == 1 and menu._bb_cover_closed == true, "closing the menu still runs its own close")
settle()
ck(menu.paints == 1, "a closed menu is never painted again")
ck(ffiutil.isSubProcessDone(pid) and menu._bb_cover_fetch == nil, "...and its subprocess was waited for (no zombie)")
ck(menu.item_table[1].cover_path ~= nil, "...the covers it fetched are in the cache all the same")

-- 4. the real repaint no longer downloads on the main process
local src = io.open(W .. "/attach.lua"):read("*a")
ck(not src:find("downloadCoverToPath(", 1, true) and src:find("Bookbridge.fetchCoversBehind(", 1, true),
    "the menu's repaint hands the downloads over instead of doing them")

print(pass .. " passed, " .. fail .. " failed")
os.exit(fail == 0 and 0 or 1)
LUA
