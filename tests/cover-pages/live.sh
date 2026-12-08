#!/bin/bash
# Cover pages, live: the real desktop KOReader, a real search, a slow server.
#
# A stand-in Shelfmark (this script's own, on 127.0.0.1) answers a search
# with 12 books whose covers each take COVER_DELAY seconds. Turning to page
# two used to wait for five of them before the page appeared; now the page
# is there at once and the covers follow. Also turns a page and closes the
# menu while a fetch is still running, and checks KOReader carries on.
# Backs up and restores the desktop's own Bookbridge settings.
set -uo pipefail
KDIR=${KOREADER_DIR:-$(ls -d ~/.local/opt/koreader-*/lib/koreader 2>/dev/null | sort -V | tail -1)}
[ -x "${KDIR:-/nonexistent}/luajit" ] || { echo "SKIP  no local KOReader (set KOREADER_DIR)"; exit 3; }
INSPECT=8181; I="http://127.0.0.1:$INSPECT/koreader"
PORT=${COVER_TEST_PORT:-39471}; COVER_DELAY=${COVER_DELAY:-1.2}
CFG=~/.config/koreader; SET=$CFG/settings
W=$(mktemp -d); mkdir -p "$W/bak" "$W/books"
say() { printf '%-6s%s\n' "$1" "$2"; }; fail=0
for f in "$SET/shelfmark.lua" "$SET/shelfmark-debug.log" "$CFG/settings.reader.lua"; do [ -f "$f" ] && cp -a "$f" "$W/bak/$(basename "$f")"; done
stop_koreader() {
  setsid sh -c 'for p in $(ss -ltnp "( sport = :'"$INSPECT"' )" 2>/dev/null | grep -oE "pid=[0-9]+" | cut -d= -f2 | sort -u); do kill "$p" 2>/dev/null; done
    for p in $(pgrep -f "^(\./luajit \./reader\.lua|/bin/sh \./koreader\.sh)"); do tr "\0" "\n" < /proc/$p/environ 2>/dev/null | grep -q "^KO_HOME=" || kill "$p" 2>/dev/null; done; true' >/dev/null 2>&1
  for i in $(seq 1 10); do ss -ltn "( sport = :$INSPECT )" | tail -n +2 | grep -q . || break; sleep 1; done
}
cleanup() {
  stop_koreader
  [ -n "${SRV:-}" ] && kill "$SRV" 2>/dev/null
  rm -f "$SET/shelfmark.lua" "$SET/shelfmark-debug.log"
  for f in "$W"/bak/*; do [ -e "$f" ] || continue; case "$(basename "$f")" in settings.reader.lua) cp -a "$f" "$CFG/";; *) cp -a "$f" "$SET/";; esac; done
  [ -n "${KEEP_SHOT:-}" ] && cp "$W"/*.png "$KEEP_SHOT"/ 2>/dev/null
  rm -rf "$W"
}
trap cleanup EXIT

python3 - "$PORT" "$COVER_DELAY" "$W/requests.log" <<'PY' &
import sys, json, time, struct, zlib, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
port, delay, logp = int(sys.argv[1]), float(sys.argv[2]), sys.argv[3]
def png(shade):
    w, h = 60, 90
    raw = b''.join(b'\x00' + bytes([shade]) * w for _ in range(h))
    def chunk(t, d): return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
    return b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 0, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(raw)) + chunk(b'IEND', b'')
lock = threading.Lock()
def log(line):
    with lock, open(logp, 'a') as f: f.write('%.3f %s\n' % (time.time(), line))
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, body, ctype='application/json', extra=()):
        self.send_response(code); self.send_header('Content-Type', ctype); self.send_header('Content-Length', str(len(body)))
        for k, v in extra: self.send_header(k, v)
        self.end_headers(); self.wfile.write(body)
    def do_POST(self):
        self.rfile.read(int(self.headers.get('Content-Length') or 0))
        log('POST ' + self.path)
        self.send(200, b'{"success": true}', extra=[('Set-Cookie', 'session=probe; Path=/')])
    def do_GET(self):
        log('GET ' + self.path)
        if self.path.startswith('/api/metadata/search'):
            books = [{'title': 'Cover Probe %d' % n, 'author': 'Probe Author', 'provider': 'probe', 'provider_id': str(n),
                      'cover_url': '/api/covers/%d' % n} for n in range(1, 13)]
            return self.send(200, json.dumps({'books': books, 'has_more': False}).encode())
        if self.path.startswith('/api/covers/'):
            n = int(self.path.rsplit('/', 1)[1])
            time.sleep(delay)
            if n == 9: return self.send(404, b'{}')
            return self.send(200, png(40 + n * 15), 'image/png')
        self.send(200, b'{}')
ThreadingHTTPServer(('127.0.0.1', port), H).serve_forever()
PY
SRV=$!
for _ in $(seq 20); do (exec 3<>/dev/tcp/127.0.0.1/"$PORT") 2>/dev/null && break; sleep 0.2; done

mkdir -p "$SET"
cat > "$SET/shelfmark.lua" <<LUA
return { ["shelfmark"] = { ["download_dir"] = "$W/books", ["server_url"] = "http://127.0.0.1:$PORT", ["username"] = "probe", ["password"] = "probe" } }
LUA
: > "$SET/shelfmark-debug.log"
rm -f ~/.config/koreader/shelfmark_covers/_api_covers_* 2>/dev/null
stop_koreader
"$KDIR/luajit" -e "
local p=os.getenv('HOME')..'/.config/koreader/settings.reader.lua'
local ok,t=pcall(dofile,p); if not ok or type(t)~='table' then t={} end
t.httpinspector={port=$INSPECT,autostart=true}
local function ser(v,ind) ind=ind or '' if type(v)=='table' then local o={'{\n'} for k,x in pairs(v) do o[#o+1]=ind..'    ['..(type(k)=='string' and string.format('%q',k) or tostring(k))..'] = '..ser(x,ind..'    ')..',\n' end o[#o+1]=ind..'}' return table.concat(o) elseif type(v)=='string' then return string.format('%q',v) else return tostring(v) end end
local f=assert(io.open(p,'w')) f:write('return '..ser(t)..'\n') f:close()"
(cd "$KDIR" && setsid -f ./koreader.sh > "$W/koreader.log" 2>&1)
for i in $(seq 1 30); do curl -s -o /dev/null --max-time 2 "$I/" && break; sleep 1; done
curl -s -o /dev/null --max-time 2 "$I/" || { say FAIL "inspector never answered"; exit 1; }
[ "$(curl -s --max-time 5 "$I/ui/bookbridge/download_dir" | tr -d '"')" = "$W/books" ] && say PASS "driving the KOReader this run launched" || { say FAIL "wrong KOReader"; exit 1; }

get() { curl -s --max-time "${2:-8}" "$I/$1"; }
ms() { echo $(( $(date +%s%N) / 1000000 )); }
# the menu: the topmost window with an item_table
menu_path() {
  for n in 6 5 4 3 2 1; do
    if get "UIManager/_window_stack/$n/widget/item_table/1/text" 3 | grep -q "Cover Probe"; then echo "UIManager/_window_stack/$n/widget"; return; fi
  done
}
get "ui/bookbridge/startSearch/" >/dev/null; sleep 1
get "ui/bookbridge/search_dialog/input_fields/1/setText/%22probe%22" >/dev/null
get "ui/bookbridge/search_dialog/button_table/buttons/1/2/callback/" 30 >/dev/null
MENU=""; for i in $(seq 1 40); do MENU=$(menu_path); [ -n "$MENU" ] && break; sleep 0.5; done
[ -n "$MENU" ] && say PASS "search results on screen ($MENU)" || { say FAIL "results menu never appeared"; tail -5 "$W/koreader.log"; grep -c . "$W/requests.log"; exit 1; }
# (the inspector answers "No such table/object key" for a field that isn't set)
field() { local v; v=$(get "$MENU/item_table/$1/$2" 4 | tr -d '"\n'); case "$v" in *"No such"*|nil) echo "";; *) echo "$v";; esac; }
cover() { field "$1" cover_path; }
[ -s "$(cover 1)" ] && [ -s "$(cover 5)" ] && say PASS "first page's covers came with the search" || { say FAIL "first page has no covers ($(cover 1))"; fail=1; }
[ -z "$(cover 6)" ] && say PASS "page two's covers not fetched yet" || { say FAIL "page two already had covers"; fail=1; }

# page two: how long the turn itself takes
n_before=$(grep -c "GET /api/covers" "$W/requests.log")
t0=$(ms); get "$MENU/onNextPage/" 60 >/dev/null; t_turn=$(( $(ms) - t0 ))
page=$(get "$MENU/page" 4 | tr -d '\n')
[ "$page" = 2 ] && [ "$t_turn" -lt 1000 ] && say PASS "page two shown in ${t_turn} ms (its five covers take $(python3 -c "print(5*$COVER_DELAY)") s)" \
  || { say FAIL "page turn took ${t_turn} ms (page $page)"; fail=1; }
get "device/screen/shot/%22$W/page2-before.png%22" >/dev/null
[ -z "$(cover 6)" ] && say PASS "...shown without them" || { say FAIL "page two's covers were there the moment it was shown: the turn waited"; fail=1; }
for i in $(seq 1 60); do [ -n "$(cover 10)" ] && break; sleep 0.5; done
sleep 1
got=0; for n in 6 7 8 10; do c=$(cover $n); [ -n "$c" ] && [ -s "$c" ] && got=$((got+1)); done
[ "$got" = 4 ] && say PASS "its covers arrived behind it (4 of 4 that exist)" || { say FAIL "covers arrived: $got of 4"; fail=1; }
[ "$(field 9 _cover_fetch_failed)" = true ] && [ -z "$(cover 9)" ] && say PASS "the one the server doesn't have is marked, not retried" || { say FAIL "missing cover not marked"; fail=1; }
state=$(get "$MENU/item_table/6/state/dimen/w" 4 | tr -d '\n')
case "$state" in ''|nil|*"No such"*|*rror*) say FAIL "page two was not painted again with its covers ($state)"; fail=1;; *) say PASS "the page was painted again with them (cover ${state} px wide)";; esac
get "device/screen/shot/%22$W/page2-after.png%22" >/dev/null
n_after=$(grep -c "GET /api/covers" "$W/requests.log")
[ $((n_after - n_before)) = 5 ] && say PASS "five downloads for the page, none repeated" || { say FAIL "$((n_after - n_before)) cover downloads for page two"; fail=1; }

# back and forth quickly, then close the menu while page three is still fetching
get "$MENU/onPrevPage/" 20 >/dev/null; get "$MENU/onNextPage/" 20 >/dev/null
t0=$(ms); get "$MENU/onNextPage/" 60 >/dev/null; t_turn=$(( $(ms) - t0 ))
[ "$t_turn" -lt 1000 ] && say PASS "page three shown in ${t_turn} ms" || { say FAIL "page three took ${t_turn} ms"; fail=1; }
get "$MENU/onClose/" 20 >/dev/null
sleep $(python3 -c "print(int(2*$COVER_DELAY)+3)")
curl -s -o /dev/null --max-time 4 "$I/" && say PASS "menu closed mid-fetch: KOReader carries on" || { say FAIL "KOReader stopped answering"; fail=1; }
[ -z "$(menu_path)" ] && say PASS "the results menu is gone (not painted back)" || { say FAIL "results menu still in the window stack"; fail=1; }
kpid=$(ss -ltnp "( sport = :$INSPECT )" 2>/dev/null | grep -oE "pid=[0-9]+" | head -1 | cut -d= -f2)
z=$(ps -o stat= --ppid "${kpid:-0}" 2>/dev/null | grep -c '^Z'); [ "$z" = 0 ] && say PASS "no finished subprocess left waiting" || { say FAIL "$z zombie subprocess(es)"; fail=1; }
grep -E "ERROR|Traceback|attempt to|error in wrapped" "$W/koreader.log" | grep -v "Font " | grep -q . \
  && { say FAIL "KOReader logged an error:"; grep -E "ERROR|Traceback|attempt to|error in wrapped" "$W/koreader.log" | grep -v "Font " | head -3; fail=1; } || say PASS "no KOReader errors"
[ $fail -eq 0 ] && echo "=== COVER PAGES LIVE PASS" || echo "=== COVER PAGES LIVE FAIL"; exit $fail
