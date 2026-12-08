# Changelog

Plain-language notes on what changed and why. Build ids refer to the
`build` field in `shelfmark.koplugin/manifest.json`, which is what
**Shelfmark → Check for updates** compares against.

## 2026-12-08 — v0.9.11

Readest sync. Bookbridge doesn't talk to Readest's servers itself: it calls
functions inside Readest's own plugin, and Readest updates itself. Every
call was compared, argument by argument, with Readest 0.12.12 and 0.12.26:
all of them fit. Tested: the check below against the real sources of both
versions and in the desktop KOReader with the real 0.12.26 (clean, then
with two functions renamed on purpose); the two fixes against stand-ins.
Not tested against Readest's servers.

- **A Readest that renamed something Bookbridge uses is said**, instead of
  one step of the sync quietly not happening. Status & setup shows "Update
  Bookbridge" on the Readest row, **Sync now** names what is missing, and
  the debug log has the list. It only reports: every step Readest still has
  runs as before. It compares names, so a function that kept its name and
  changed what it takes is not seen.
- **Sync: no books go up or down when Readest's book list couldn't be
  fetched.** Without the list this device can't tell which of its books are
  already in the cloud or were removed from it, and it used to carry on
  regardless: on a new sign-in with a failed fetch that could upload the
  library a second time and bring removed books back. Statistics still
  sync; **Sync now** says the list couldn't be fetched.
- **"Upload books I read": not a very big file, and not to a full
  account.** Readest's upload holds the screen until the file is sent, and
  the book being read had no size limit (the library upload stops at
  40 MB). A full account was also tried again at every sitting; it now
  waits a day, like the library upload.

Found by the same review and left for now: the "Synced" time and the
ten-minute wait are set even when nothing got through; a book the server
refuses is tried again every run, ahead of the others; Sync now reports
success when the statistics calls failed; a download that fails shows
Readest's own message again every run; books uploaded from the library
folder carry the file name as their title; "storage full" is remembered
for the device, not per account.

## 2026-12-08 — v0.9.10

A bug sweep: four reviewers read the whole plugin. Tested here: the
Bookshelf park (against the real Bookshelf plugin, twice in a row), the
Hardcover retry wait and Wi-Fi-off behaviour, the import language, the
Shelfmark source list, "Also ask", and the safe saving of state files. Not
separately tested, changed by reading the code: the Review-matches pick,
the failed re-download retry, the proxy after an import, the Anna's
re-download, the cover cache, the 15-minute download limit and the "Less
work" items.

- **Hardcover: closing a book from the Bookshelf home screen counts as a
  close again**, every time. Since the rename to Bookbridge only the first
  park of a session did; later ones waited for the real close (30-40 s idle,
  or opening the menu).
- **Hardcover: a book it can't record stops being retried on every close.**
  A push Hardcover refuses for good ("no page count for this edition", a
  deleted book) was sent again on every close, wake and Wi-Fi connect, for
  days. "No page count" is now asked again every 6 hours, other refusals
  every half hour; the progress stays queued and goes through by itself if
  Hardcover's record is fixed.
- **Hardcover: nothing is sent while Wi-Fi is off.** Each close or wake
  used to start a helper and wait out a connection timeout.
- **Hardcover: picking a book in Review matches while offline keeps the
  waiting progress** instead of dropping it.
- **Sync: a changed book whose re-download failed is tried again next
  sync.** It used to be marked as checked and skipped from then on.
- **Set up another device: "any language" stays "any language".** A blank
  Hardcover language arrived as English, which pushed non-English releases
  to the bottom of every search. A Kindle that reaches your servers over
  Tailscale also gets its proxy back straight after an import.
- **Searching: one failed request to Shelfmark no longer slows every search
  until restart**, and **"Also ask ..." asks only the sources not asked
  yet**, keeping the files already found.
- **Downloads: big books can finish.** A book download had 60 seconds in
  all; it now has 15 minutes, and still stops after 15 seconds of silence.
- **Downloads: getting a book again from Anna's Archive replaces the old
  copy** instead of leaving the new one behind as a `.downloading` file.
- **Covers: a cancelled cover fetch no longer leaves a broken cover** in
  the cache.
- **Saved state can't be half-written.** The Hardcover choices, the record
  of synced books and the pending lists are written to a new file and
  swapped in; a full disk or a power cut mid-save used to be able to empty
  them (and an emptied sync record uploads every book again).
- **Less work:** the Hardcover menu reads its match file once per paint
  instead of three times; the sync writes its progress once per percent
  instead of once per book; the cover cache is measured every ten minutes
  instead of after every results page.

Six more, the same day, each found by a reviewer and each reproduced before
it was changed (the duplicate upload excepted: that one was read, not run).
Tested: series titles, the certificate check (a local server with a trusted
certificate for the wrong site is refused; GitHub itself passes), asleep at
99%, the typing link, and cover pages (also driven in the desktop KOReader
against a slow server).

- **Hardcover: books of a series written "Series: Book" are told apart.**
  "The Expanse: Caliban's War" was matched without asking to the more-read
  "The Expanse: Leviathan Wakes", because titles were compared with
  everything after the colon dropped. That part now counts when both titles
  have one. A subtitle on one side only ("Sapiens" / "Sapiens: A Brief
  History of Humankind") still matches silently; a bare series name with
  several of its books on offer goes to Review matches.
- **Updates and companions: GitHub's certificate is checked.** KOReader's
  HTTPS checks nothing by default, so someone on the same network could
  have answered an update check with their own files. For GitHub's hosts
  the certificate chain is now checked against KOReader's own list of
  authorities and the certificate's name against the site, on every
  redirect. A failed check refuses the download and says so ("check this
  reader's date and time" -- a wrong clock is the usual cause). An update
  address of your own, Anna's mirrors and covers connect as before. A
  KOReader without `data/ca-bundle.crt` can't check: that is logged and the
  download goes ahead as it always did.
- **Hardcover: a book asleep at 99% isn't marked Read.** Letting the reader
  sleep with the book open counted 99% as finished, and it woke to the
  review code. Asleep, a book is finished only on its last page; closing it
  keeps the 99% rule.
- **Sync: stopping a sync can't cause a duplicate upload.** Which books had
  been uploaded was written down only when the run ended, so a run stopped
  after an upload sent the same book again next time. It is written after
  each upload now.
- **Type on your phone: the link stops working once it has sent
  something.** It stayed good for the rest of its ten minutes. A dialog with
  several boxes (a login) keeps it for two minutes after each send, so the
  next box needs no second scan.
- **Search results: turning a page no longer waits for covers.** Pages
  after the first downloaded their covers before appearing -- up to five in
  a row, with the reader frozen meanwhile. The page appears at once and its
  covers are painted in when they arrive.

A third pass over what the reviewers had left. Tested: the queue and match
file during a push, the catalog at other page sizes, typed addresses.
Changed by reading the code: the updater's two items.

- **Hardcover: a book closed while another is being sent keeps its
  progress.** The queue and the list of matches were written back from
  copies read before the request went out; a book closed in those seconds,
  or a match picked under Review matches, was written over.
- **Sync: the library is read whole whatever Calibre-Web's "books per
  page" is.** The catalog was stepped through 60 books at a time, the
  default; at 25 a page, 35 of every 60 books were skipped and treated as
  not in the library.
- **Settings: an address typed without `http://` works**, and stray spaces
  from a phone keyboard or a paste are dropped (all five address boxes).
- **Updater: an update that can't be put in place says so** instead of
  reporting it installed, and the restart offer after a GitHub release names
  the release (it said "vnil").

Looked at and left alone, because they are not faults: a request that is
still waiting for approval stays on the watch list (one short, silent check
per wake); a source search inside the together-search runs its request
directly, as intended; the series list is fetched at most once per sync and
only when a book needs it.

## 2026-11-12 — v0.9.9

- **The Reading Ledger is no longer offered.** Bookbridge stops listing it
  in Status & setup, offering to install it, and updating it, and *Set up
  another device* no longer copies its choices (runner, rival, names). A
  Ledger that's already installed keeps working, and its own **Check for
  updates** still reaches it. Nothing else changes: Readest sync,
  Hardcover, requests and every source work as before -- they never needed
  the Ledger.

## 2026-10-08 — v0.9.8

- **Smoother opening and closing of books**: the reader no longer listens
  for your phone all the time. It used to stop and start its little phone
  receiver (port 8090) every time a book opened or closed -- firewall rules
  out and back in, about 0.1 s on a Kindle each time. Now it starts only for
  **Type on your phone** and **Set up another device**, and stops once their
  code has run out (or the reader sleeps).
- **Removed**: sending text to the reader from a phone shortcut
  (`http://<reader>:8090/clip?text=...`) and the "Phone clipboard" line in
  Status & setup. **Type on your phone** does the same job when a box is
  open.

## 2026-10-07 — v0.9.7

- **Series come with books from Calibre-Web**: a book downloaded from your
  server (Get it, My requests) arrived without its series -- Calibre-Web's
  "embed metadata" stays off so Readest sees one copy of each book -- so
  *Heir to the Empire* said "N/A" on the Kindle while the server knew it as
  *Star Wars: The Thrawn Trilogy* #1. Bookbridge now puts the server's series,
  number and summary in KOReader's own record of the book (what Book
  information > edit writes): the file itself is untouched, and nothing set
  by hand is replaced. For books you already have, **Refresh from
  Calibre-Web** (long-press the book) adds them.

## 2026-10-07 — v0.9.6

- **Faster when Z-Library doesn't have the book**: the sources after the
  first are now asked at the same time instead of one after the other, so
  the list waits for the slowest of them, not all of them added up -- on
  Matt's Kindle, Anna's Archive and Shelfmark took about 5 s each. The first
  source (Z-Library by default) is still asked alone: it answers in about a
  second, and when it has the exact book nothing else is asked.

## 2026-10-07 — v0.9.5

- **Smoother reading**: with "upload books I read" on (Readest sync), the
  fifth page turn of a new book took 1.6 s instead of 0.4, and the next
  two turns could stall for another second each. Readest's upload holds
  the screen while it works: it opened a second copy of the book to get
  its cover, then sent the book and the cover. The upload now starts a
  couple of seconds after the page is up, while you read it, and the
  cover comes from the book that's already open.

## 2026-10-07 — v0.9.4

- **Fixed**: sending text from your phone could stop working after closing a
  book, until the Kindle next slept and woke. Closing a book restarts the
  receiver, and a background task started while it was up (a Readest upload,
  a book search) can still hold its port for a moment, so the restart failed
  and didn't try again. It now tries again every 3 seconds for a minute.

## 2026-10-07 — v0.9.3

- **Better matches**: the right book often sat lower in the list than it
  should. On Z-Library's real answer for *The Kaiju Preservation Society*,
  the English book titled "Kaiju Preservation Society" (no "The") got no
  credit for its title, so two Italian editions went above it; for *Dust*,
  "The Silo Series Collection: Wool, Shift, Dust..." scored the same as the
  book. Titles are now compared word for word, ignoring a leading "The", a
  subtitle, brackets ("(9780765389138)", "(Wool 3)") and series prefixes
  ("Silo 03 - Dust"); the author is checked in the release's own author
  field; your language counts (the one Hardcover matching uses, English by
  default); collections, summaries and study guides go down; EPUB comes
  before MOBI before PDF.
- **Stops when it finds the book**: the sources are asked in order, and the
  first one with the exact book (title and author, your language, EPUB) ends
  the search -- Z-Library usually answers in a second, so the list comes up
  without waiting for Anna's Archive and Shelfmark. The list's second row,
  "Also ask Anna's Archive, Shelfmark", asks the rest. Settings > Sources >
  "Stop at the first source that has the exact book" switches this off.

## 2026-10-07 — v0.9.2

- **Faster**: getting a book through a Shelfmark server took about 35 s
  before the files appeared. 25 s of it was Shelfmark searching Anna's
  Archive -- which Bookbridge had just searched itself -- through a headless
  browser solving a bot check. With Anna's Archive set up in Bookbridge,
  Shelfmark is now asked for its other sources only (Prowlarr and the like);
  without it, Shelfmark searches everything as before.
- **Fixed**: the release search passed its "Asking Shelfmark..." message
  where the request body goes, so the waiting box showed a number and the
  timeouts were off by one place (150 s per read instead of 30).

## 2026-10-07 — v0.9.1

Bug fixes from a review of v0.9.0.

- **Fixed**: searching your own book server stopped silently, and
  **Library** could close KOReader when the download folder was missing.
  Both came from a name used before it was defined further down the file;
  a new check (`tests/audit-globals.sh`, part of `tests/run-all.sh`) now
  fails the build on any such slip.
- **Fixed**: after a companion plugin updated itself, the "restart to
  finish" prompt didn't appear.
- **Fixed** (Readest sync): books no longer upload while you're reading
  (it looked at the wrong screen to tell); the statistics push before
  sleep no longer stops the sync on wake; a book you deleted from the
  Readest cloud on another device isn't uploaded again; dictionaries and
  Amazon purchases (DRM) aren't uploaded; a cloud book that's already on
  this device isn't downloaded a second time; Readest's own download
  folder setting is left as you set it; "storage full" only when Readest
  says so; uploads wait for the cloud list to arrive; an upload that fails
  part-way no longer blocks later syncs; books over 40 MB are skipped.
- **Fixed**: after installing Bookbridge, the Readest sign-in sometimes
  didn't appear after the first restart (Readest hadn't loaded yet); it
  now waits for Readest.
- **Fixed**: a book server that's down no longer reads as a wrong
  password ("Login failed -- check your username/password"); it says it
  couldn't be reached. The same for Calibre-Web, Anna's Archive's helper
  server, GitHub update checks and companion installs while offline.
- **Fixed**: "Files from your sources" (and the Ledger's "Get it") asked
  Shelfmark, which can't search by words, and showed its raw error; a
  plain request isn't offered for those either (Shelfmark needs a book
  picked in its catalogue).
- **Changed**: a source that isn't set up (no Anna's key, Z-Library not
  installed) is mentioned only when nothing was found -- not on every
  search that found books elsewhere.
- **Fixed**: with the Reading Ledger installed and not set up yet, its
  setup is the welcome on first start (it covers Readest, Z-Library and
  Anna's), not Bookbridge's status screen on top of it.
- **Fixed**: a companion in another plugins folder (desktop, Android,
  KOReader's extra plugin paths) showed as "v?" and could be installed a
  second time.
- **Changed**: Sources say when Anna's key was rejected; pairing's import
  summary names the sources and the Ledger choices; messages say where to
  fix a login ("Bookbridge settings > Connections").

## 2026-10-06 — v0.9.0, build 9c51bcd

Your devices in step, through Readest.

- **New**: **statistics, library and progress stay in step between your
  devices.** Readest's plugin already syncs reading statistics both ways,
  but only around an open book (it pushes when a book closes and pulls when
  one opens), so a device that lives on the home screen or sleeps with
  Wi-Fi off never caught up. Bookbridge now syncs on wake, when Wi-Fi comes
  back, when the Reading Ledger opens, and just before sleep (statistics
  only) -- whenever Readest is signed in with auto sync on, and never
  turning Wi-Fi on itself. **Readest sync > Sync now** does it on the spot.
- **New**: **the Readest cloud library is the library your devices share.**
  Every book in your library folder goes up on Wi-Fi, a few per sync
  (never while a book is open); a book you're partway through on another
  device comes down. "Storage full" (500 MB on Readest's free plan) stops
  the uploads for a day and says so once. **Readest sync** has the choices
  (every book / books I open / off; get books I'm reading elsewhere) and
  **Cloud library** (Readest's own library, with every book in it). This
  replaces v0.8's yes/no upload switch, which was decided automatically
  and isn't carried over.
- **New**: **Set up another device** also copies the Reading Ledger's
  choices: your runner, your rival, their names, the race look.
- **Change**: **Readest comes first.** It's the first line of *Start here*,
  the first row of Status & setup ("your library & sync, every device"),
  and the first step in the README. One tap does whatever it needs next:
  install, restart, sign in -- with Readest's own sign-in box and the offer
  to type it on your phone -- then auto sync switches on by itself and a
  one-time note says what now stays in step, including the free plan's
  500 MB. After Bookbridge installs Readest, the sign-in follows the
  restart on its own.
- **Change**: the status screen's Readest row says when it last synced, or
  that storage is full; tapping it syncs.

## 2026-10-06 — v0.8.2, build dd2fc37

- **Fix**: **Find a book** no longer skips Z-Library. With a server
  connected, the search was Shelfmark's catalogue only and the sources came
  in only after picking an edition; the results now open with *Files for
  "…" from your sources…*, and an empty catalogue answer asks the sources
  straight away. A source that is on but not ready -- the Z-Library plugin
  waiting for a restart, no Anna's key yet -- is named in a short notice
  above the list rather than left out in silence.

## 2026-10-06 — v0.8.1, build fbe62fa

- **New**: the **Reading Ledger** is a companion. Bookbridge installs and
  updates it from its GitHub release like the Z-Library and Readest plugins
  (Status & setup > *Reading Ledger -- home screen*), with the previous
  version kept for a rollback; the Ledger's own Settings > Check for updates
  goes through the same path. Its KOReader menu entry is never tucked.
- **New**: for a home screen (the Ledger), `zlibraryState` / `zlibrarySignIn`
  / `annasState`: each book source as one state and one tap -- install the
  Z-Library plugin, restart, sign in through the plugin's own dialog; enter
  the Anna's Archive key.
- **Fix**: a top-level constant read by the new code was declared below it.

## 2026-10-06 — v0.8.0, build b3effab

The no-server experience. Nothing here needs a server; a server of your own
stays the optional add-on it was.

- **New**: **Bookbridge > Library** opens the folder books land in, in
  KOReader's own file browser -- your library, on the device.
- **New**: **Set up another device without a server.** Settings > Set up
  another device > *Show setup code* on one reader, *Import settings from
  another reader* on the other: it fetches the first reader's settings over
  the Wi-Fi, straight from that reader. What travels: logins, keys and
  tokens (Shelfmark, Calibre-Web, Anna's Archive, Hardcover), your sources
  and the relays -- never the download folder. Encrypted with a key that
  exists only in the code, handed out once, for five minutes; afterwards the
  other reader is offered the same plugins. Readers on different networks
  go through the server's pairing relay as before; codes from older
  versions still import.
- **Change**: **Library (Readest)** is now **Readest sync** -- the companion
  keeps your place in step with the Readest app. Putting the book file into
  Readest's cloud too is now a switch, off by default (*Put books I read
  here into Readest's cloud*; the free plan holds 500 MB). A reader where
  it was running at the time of this update (Readest signed in with auto
  sync on) keeps it on; one that was signed out gets off and can turn it
  back on there.
- **Change**: first run and the status screen lead with the no-server path:
  *Start here: no server needed* opens a picker (the Z-Library plugin, an
  Anna's Archive key, the Readest plugin, another reader's settings, or --
  optional -- a book server); sources are listed before the servers, and
  the Shelfmark and Calibre-Web rows say *(optional)*. *What you need to
  host* now opens with "Nothing, to start".
- **Reading Ledger**: a fresh install is handed to Bookbridge's own first
  screen; a trending book says *Set up Bookbridge to get it* until a source
  or server exists; "waiting for N" only shows with a server.
- **Fix**: a refused connection to the pairing relay is told apart from an
  HTTP status (it was reported as "rejected the request").
- **Removed**: the unused *Connection status* screen (Status & setup does it).

## 2026-10-06 — v0.7.1, build 9421943

- **Fix**: a book whose filename says nothing Calibre-Web recognises
  ("9780141439686.epub", "book(1).epub") was uploaded even when the library
  already held it under its real title (found by the server-side pipeline
  run). Before uploading, the sync now takes one look at the file's own
  embedded title and author and asks Calibre-Web once more -- same word and
  volume gates, so it can only turn an upload into a match or a "check
  manually", never the reverse. Proven on the live library: 79 ISBN-named
  copies matched, 15 look-alikes not in the library still upload.
- **New**: **Anna's Archive straight from the reader.** With your member
  key alone (Settings > Connections > Anna's Archive), Bookbridge signs in,
  searches and downloads -- no helper server. The site's bot check comes
  and goes per domain, so a domain that blocks is skipped for the next one
  (gd, gl, pk, plus a list kept in this repository) and the one that works
  is remembered; a stale sign-in is renewed by itself. The
  `annas-archive-api` helper stays as the advanced option.
- **Change**: the Anna's Archive settings ask for the key first; the
  status screen counts a key alone as set up and checks it on open.
- **Fix**: a domain switch found during the status check was not kept
  unless a Hardcover token was set.
- **Fix** (deep review of the companions installer and the direct Anna's
  code): a companion folder that is a symlink (a development checkout) is
  never replaced or deleted; the live/previous folder swap now happens
  after the download subprocess finishes, so "tap to cancel" can't leave
  half a swap, and **Go back to the previous version** appears in a
  companion's menu while the previous folder is kept; a Windows-made zip
  (backslashes) unpacks; Readest's `-10` re-upload beats `-9`; a manual
  install and the automatic one no longer run on the same companion at
  once; formats with a digit (azw3, fb2, cbz) are read from Anna's result
  cards; the session cookie is never sent to the file host a download link
  redirects to; a rejected key is reported by code, not by matching its
  English text; an unreachable `mirrors.json` is retried after a quarter
  of an hour, not on every search; a direct search that found no domain
  answering says so once instead of looping; the ISBN lookup after a
  download runs off the UI thread; importing a server's settings drops
  the reader's own Anna's session (the helper takes over).
- **Fix**: a failed download ("sign in to Z-Library first") no longer
  throws the results list away; it stays open underneath.
- **Fix**: from GitHub, automatic updates install only a strictly newer
  version. A copy of the same version whose files differ (a checkout, a
  release being prepared) was being "updated" to the published files.
  "Check for updates" still offers it; a self-hosted update server is
  followed build for build as before.
- **Change**: Settings > Sources says "not installed" / "restart needed"
  for Z-Library rather than "not set up"; the Review-unmatched entry
  doesn't show a count of 0.

## 2026-10-06 — v0.6.0, build 6a9a785

- **New**: **no server needed.** Bookbridge now finds books through
  *sources* you choose (Settings > Sources: on/off and order): **Z-Library**,
  **Anna's Archive**, and a Shelfmark server if you have one. **Find a book**
  asks them directly when no server is connected; a book is downloaded to
  your home folder and offered to open.
- **New**: **companions.** Bookbridge installs and keeps up to date the two
  plugins it builds on -- the Z-Library plugin (ZlibraryKO) and the Readest
  plugin -- from their own GitHub releases, verified against GitHub's
  checksums, with the previous version kept for a rollback. Their menus live
  under **Bookbridge > Z-Library** and **Bookbridge > Library (Readest)**;
  "Show companions in KOReader's menu too" brings them back. Both are
  credited in the README.
- **Change**: menu entries that need a server (Most popular, My requests,
  Sync library, Send debug log) are greyed out without one; the status
  screen shows the companions and the sources.
- **Reading Ledger**: Settings > Bookbridge opens Bookbridge when a source is
  set up (no more detour to "connect a server"); a trending book offers
  **Get it with Bookbridge** without a server.

## 2026-10-05 — v0.5.0, build 18b355e

- **New**: **Connect a book server.** Bookbridge finds your server on the
  Wi-Fi and shows a code (with a QR code); approve it on your phone with the
  server password and the reader gets every address and login by itself.
  Needs the server's new one-command install
  ([bookbridge-server](https://github.com/TheFactor1/bookbridge-server)).
  **Type an address instead** covers a server elsewhere, like its Tailscale
  address.
- **New**: **Type on your phone.** Boxes that want a key or a password
  (Shelfmark, Calibre-Web, Hardcover, Anna's Archive, AI, connection
  settings) have a button that shows a QR code; the page it opens on your
  phone sends what you type straight into the box on the reader.
- **Change**: *Import from server* is gone from the menu, along with the
  server's setup wizard it worked with.
- **Fix**: the phone clipboard receiver kept working only for the first
  file browser of a session; it now belongs to KOReader as a whole.
- **New**: after a download from your library, Bookbridge offers to open
  the book. New books land in KOReader's home folder (on a Kindle,
  `documents` unless you chose another), where the file browser opens.
- **Fix**: updates never go backwards -- a newer build is no longer
  replaced by an older release.
- **Security**: text sent to the reader's phone receiver only ever goes into
  the box on top of the screen, never into KOReader's Terminal (where a
  newline would have run it as a command), and the typing page only works
  with the code the reader showed. A device trickling a request slowly can
  no longer freeze the reader.

## 2026-10-02 — build 4c5c45e

- **Fix**: when Anna's Archive is slow, choosing a book no longer comes back
  with no Anna's Archive results. Bookbridge gave up after 10 seconds; the
  server needed about 10.5. It now waits up to 30.

## 2026-09-27 — build e5a52f4

- **Fix**: downloading from Anna's Archive no longer hits an error in the
  background when the book has no known ISBN. That error had also saved a
  bad value as the book's ISBN, which could confuse Hardcover matching;
  such values are now ignored and cleaned up.
- **Internal**: Bookbridge no longer updates itself when it runs from a
  copy of its source code (a developer's desktop), where an update would
  overwrite the work in progress.

## 2026-09-26 — build 5481a79

- **Internal**: no change to what Bookbridge does. Reorganised the code to
  free up room in the plugin's main file, which had hit LuaJIT's limit of 200
  top-level variables and would have refused to load on the next addition.

## 2026-09-25 — v0.4.0, build 4b5a6b5

- **New**: setting up from nothing is now one server command and one code.
  Run the setup wizard from shelfmark-stack, unzip Bookbridge into KOReader,
  and enter the wizard's 6-character code under **Status & setup > Start
  here**. It fills in the servers, finds Tailscale by itself, and shows what's
  left to do.
- **New**: installs without their own update server now update themselves
  from the published GitHub releases -- checked and verified the same way.
- **Fix**: "Import from server" with just an address (no port) now finds the
  wizard; before, it looked in the wrong place and always failed.

## 2026-09-25 — build 1a45005

- **New**: **Status & setup > What you need to host** explains, on the
  reader, which servers and accounts Bookbridge needs, which are optional,
  and which helpers aren't public yet. The README now opens with the same
  guide, with links to each project.

## 2026-09-25 — build 14271aa

- **New**: your Anna's Archive download key is now actually tested when you
  save it (and in Status & setup) -- without using up a download. You'll see
  "Key works", "Key refused", or that the mirror is down.
- **New**: a new device with nothing set up opens Status & setup by itself
  the first time, starting with "Start here: import settings from your
  server".
- **New**: on a Kindle using Tailscale, the proxy setting fills itself in --
  no more typing 127.0.0.1:1055.
- **Change**: Shelfmark settings now ask only for the address, username and
  password. The proxy and pairing relay moved to an **Advanced** button.
- **New**: when a search, request, download or Hardcover list fails, the
  message has a **Status & setup** button that shows what's wrong.

## 2026-09-25 — build ae4c182

- **Fix**: the Anna's Archive check only confirms the service answers, and now
  says so ("Up, key untested"); your download key is checked on your first
  download, since testing it would use one up.

## 2026-09-25 — build 16ec9aa

- **New**: saving Shelfmark, Calibre-Web, Hardcover or Anna's Archive
  settings now tests the login right away and tells you: "signed in as …",
  "refused this username or password", "locked, try again in 30 minutes" or
  "couldn't reach". No more finding out on the next search.
- **Fix**: Status & setup checks the connections when you open it, so lines
  say "Signed in" instead of "Set up" (which read like an instruction).

## 2026-09-25 — build d906eda

- **New**: **Status & setup**, the first item in the Bookbridge menu. One
  screen shows every part -- Shelfmark, Calibre-Web, Hardcover, Readest,
  Anna's Archive, updates, the phone clipboard and the download folder --
  with its state on the right. Tap a line to fix it: it opens the right
  settings, the Hardcover review list, or turns Readest's auto sync on. A new
  device starts with "Start here: import settings from your server".
  "Check connections now" tests each login once and shows what it found
  (Signed in / Wrong login / Locked / Can't reach / Token refused).

## 2026-09-25 — build 0920cc8

- **New**: books you read on the Kindle go into your Readest library on their
  own. After a few pages in one sitting, the Kindle uploads its copy to
  Readest (quietly), so your phone and iPad open the exact same file and
  progress syncs -- no more "Upload to Cloud" by hand. Books already in
  Readest are left alone; if the Kindle is offline it tries again next time
  you read. Needs Readest's auto sync on.

## 2026-09-25 — build efaeb45

- **Fix**: the after-wake Readest sync from the previous build asked too soon,
  while the Kindle was still reconnecting, so it could still miss the iPad's
  page. It now waits a few seconds for the connection to settle and checks
  twice.

## 2026-09-25 — build 797486d

- **Fix**: after reading further on your phone or iPad, waking the Kindle now
  moves it to that page once Wi-Fi reconnects. Before, the Readest plugin
  asked for the new position a moment too early, while Wi-Fi was still coming
  back, and never asked again -- the Kindle stayed where you left it.

## 2026-09-25 — build daeef7b

- **New**: putting the Kindle to sleep now saves your reading position to
  Readest straight away, so your phone or iPad picks up exactly where you
  stopped -- before, the last page or two before pressing power only synced
  after the Kindle woke up again. Quiet (no pop-ups), and only when Readest's
  auto sync is on and the Kindle is online.

## 2026-09-25 — build c8b7783

- **Fix**: when Bookbridge replaces a book on the Kindle with Calibre-Web's
  copy (after an edit in Calibre-Web, or after a book you sent is imported),
  KOReader now recognises it as the new file. Before, a book you'd already
  opened kept the old file's identity, so Readest treated it as a different
  book from the one your phone or iPad downloaded and wouldn't sync it.
  Hardcover keeps its match for the book.

## 2026-09-25 — build 488817e

- **Fix**: finishing a book no longer pops up "marked Read" and flashes the
  screen -- it's recorded on Hardcover silently, like reading progress.
- **Fix**: the few Hardcover notes that remain (errors, "waiting under Review
  matches") no longer flash the whole Kindle screen; only the small note in
  the corner is drawn.
- **Fix**: if Hardcover stops accepting your API token, you're now told once
  and Bookbridge stops trying until you enter a new one. Before, a newly
  opened book kept retrying silently on every close and wake, and sync just
  quietly stopped.

## 2026-09-23 — build 217322b

- **Fix**: closing a book for the first time no longer pops up "Hardcover:
  synced as ..." and flashes the screen. The first sync of a newly matched
  book is now silent, like every later one. Long-press a book → "Hardcover
  sync status" to see where it stands. Errors and "waiting under Review
  matches" notes still appear.

## 2026-09-23 — build c2a0cad

The second round of fixes from the stress test.

- **Fix**: a wrong Shelfmark password is no longer re-tried quietly every time
  the Kindle wakes -- that alone could get the account locked for half an
  hour. After Shelfmark refuses it, background checks wait until you fix the
  password (anything you do yourself still tries, and still says why).
- **New**: "Send to Calibre-Web" on a book that was already uploaded but never
  showed up now asks whether to send it again (with a note about duplicates)
  instead of refusing forever.
- **Fix**: if the Kindle's clock was wrong and then corrected, automatic
  updates no longer switch themselves off until the clock catches up.
- **Fix**: after "Later", the one-time "Shelfmark is now Bookbridge -- restart?"
  question no longer comes back every time you open a book.
- **Fix**: "Suggest match" stops at the first error and tells you what's wrong
  (password, lockout, or can't reach Calibre-Web) instead of trying every
  word of the title and then saying "no candidates".
- **Fix**: if a requested book fails to download, you're now told once
  ("Couldn't be delivered") instead of never hearing about it.
- **Fix**: an expired or revoked Hardcover token is now reported once, clearly,
  instead of failing silently forever. Enter a new token and syncing resumes.
- **Tidy**: download hints for books you've deleted are cleaned up.

## 2026-09-23 — build 28c2b2a

Fixes from a stress test that looked for more problems like the repeating
"no page count" notice -- things that go wrong once and then repeat or pile
up.

- **Fix**: a wrong Calibre-Web password no longer floods the server. A
  library sync used to keep going through every book after the first
  refusal -- dozens of requests in seconds, which is what locks the account
  out -- and then say "Done.". It now stops after the first refusal and tells
  you to check the password (or, if Calibre-Web has locked you out, to wait a
  minute).
- **Fix**: a finished book that Hardcover won't mark as Read no longer stops
  every other book's reading progress from syncing.
- **Fix**: no more empty pop-up box after the automatic update check.
- **Fix**: a patchy Wi-Fi connection no longer shows "Hardcover couldn't
  record ..." after closing a book -- it just retries quietly.
- **Fix**: any Hardcover error that won't go away on its own (not only "no page
  count") is now shown once per book instead of after every close. Retries
  continue quietly in the background.
- **Fix**: if several things trigger a Hardcover sync at once (waking the
  Kindle, reconnecting, closing a book), they no longer run over each other --
  no more double updates or duplicate notices.

## 2026-09-23 — build 761a652

- **Fix**: "Hardcover couldn't record ... Hardcover has no page count for
  this edition" no longer pops up every time you close a book. Some
  editions on Hardcover simply have no page count, and progress is
  recorded in pages, so that book can't sync -- but the notice used to
  repeat forever. Now it's shown once per book. The plugin keeps quietly
  retrying, so if Hardcover ever adds a page count for that edition, the
  book starts syncing on its own without you doing anything.

## 2026-09-18 — build 6a7309c

- **Change**: closing a book no longer shows a "synced" toast -- after
  extensive testing, that notification was tied to exactly the moment
  this Kindle's screen sometimes updates slowly, and nothing running on
  the device can make that reliable. The sync itself is unaffected: it
  still happens silently on every close, same as always. In its place,
  long-press a book's cover and choose "Hardcover sync status" any time
  you want to check -- it reads instantly from what's already saved on
  the device, no network wait, no display quirk to fight.

## 2026-09-18 — build 1335c18

- **Change**: the Kindle notice's own refresh can report success while
  the screen still takes ~26s to actually update -- confirmed the delay
  is happening below anything KOReader's own display code can reach
  (Amazon's own display layer, not this plugin). Added a direct,
  lower-level push to the e-ink panel using eips, a stock Kindle tool
  that bypasses that layer entirely, on top of the existing refresh --
  Kindle-only, and doesn't change anything if it's not available.

## 2026-09-18 — build 16b5937

- **Fix**: the last change fixed the real delay (confirmed: the whole
  thing now completes in a few seconds), but it also meant the screen
  could flash 5-6 times for one book close -- both the placeholder and
  the real notice were each retrying their flash 3 times, and now that
  every attempt actually works, that was just excess flashing, not a
  safety net. Down to one flash per close: the immediate placeholder is
  removed (no longer needed now that the wait is short), and the real
  notice tries once instead of three times.

## 2026-09-18 — build de4081a

- **Change**: the Kindle notice can still take a while to physically
  appear -- traced it to something below KOReader's own display APIs
  (Amazon's own display layer, not this plugin) holding the refresh, past
  what any of the last three fixes could reach. Rather than keep chasing
  that, closing a book now shows an immediate generic "syncing" notice
  riding the screen change that always happens right away when you close
  a book, so you get instant feedback -- the real page-number notice
  still follows a couple seconds later once the sync actually confirms.

## 2026-09-18 — build a9cdaf7

- **Fix**: the Kindle notice was still taking 30-40s to appear even after
  the last fix confirmed the widget stayed open and the flash was being
  requested correctly. Turns out requesting the flash only queues it --
  it doesn't run until KOReader's own UI loop happens to wake up again,
  which with nothing else going on could take a while. Now forces that
  queued refresh to actually run right away, and does it immediately when
  the notice appears instead of waiting a second first.

## 2026-09-18 — build a4b9476

- **Fix**: found the actual cause of the Kindle notice delay -- the debug
  log showed the notice being closed within a second of appearing, well
  before anyone could have tapped it. The reader-to-FileManager screen
  transition delivers a leftover gesture/keypress that this notice was
  reacting to as a dismissal (a mechanism already known from elsewhere in
  this plugin, just not connected to this before). It now ignores any
  dismiss for the first second after showing; a real tap or the 6s
  auto-dismiss still work normally.

## 2026-09-18 — build 0475deb

- **Fix**: re-applied the Kindle notice-delay fix from build 51c5cd8
  (reverted a few builds ago alongside an unrelated change, over a report
  that turned out to be about the Android app's own separate issue).
  Confirmed the Kindle delay is real and this is the right fix for it --
  see build 51c5cd8's entry below for the detail. Does not bring back
  build a7b0a84's cross-device progress-push change, which is unrelated.

## 2026-09-18 — build f94d395

- **Reverted**: builds a7b0a84, 0539fab, and 51c5cd8 (the cross-device
  progress-push dedup, the Kindle notice-refresh diagnostic logging, and
  the flashui fix), back to build ef2eeb9. A "notice doesn't show up
  until I hit the menu" report came in on a different device (Android)
  than the one those changes targeted (Kindle), with no confirmed link
  between the two -- reverting the whole set rather than guessing which
  part, if any, is actually responsible.

## 2026-09-18 — build 51c5cd8

- **Fix**: the Hardcover after-close notice could take 25-32s to actually
  appear on a Kindle, confirmed by the diagnostic logging just added --
  the retries were firing and succeeding on schedule the whole time, but
  the "fast" refresh mode they used could be silently coalesced by the
  e-ink driver without actually flashing the screen, no error raised.
  Switched to KOReader's own escalated refresh mode for exactly this
  case, which forces the real flash.

## 2026-09-18 — build 0539fab

- **Diagnostics**: the Hardcover after-close notice can take far longer
  than expected to actually appear on a real Kindle -- past the two
  repaint retries already built in for a known e-ink driver quirk. Those
  retries now log whether they ran, whether the notice was still on
  screen when they did, and whether the repaint itself succeeded, so the
  next occurrence has real evidence instead of a guess. No behavior
  change.

## 2026-09-18 — build a7b0a84

- **Fix**: closing a book on one device, then opening the same book on
  another (already caught up to that position by whatever syncs your
  actual reading progress) could push the same page to Hardcover a second
  time and show a redundant notice, even though nothing had actually
  advanced. Each device only tracks its own last push, so it couldn't see
  what another device had already recorded -- now it checks Hardcover's
  own stored page first, and skips the update (and the notice) when it's
  already correct.

## 2026-09-15 — build 5ad953d

- **Fix**: adjusting the font or margins mid-read could pop a disruptive
  "connection failed" notice. The reader's config-menu-close event fires
  far more broadly than an actual book being parked under the shelf, and
  a leftover poll for that was firing on every one of those events,
  wrongly treating ordinary menu navigation as the book closing and
  kicking off a live sync attempt. Now only a genuine park triggers it.

## 2026-09-14 — build e917d0c

- **Optimization**: the automatic slug-lookup retry (piggybacked on
  ordinary progress syncs) is now capped at 3 tries instead of retrying
  forever for a book it genuinely can't find a link for. Audited the rest
  of the Hardcover integration for similar issues and found nothing else.

## 2026-09-14 — build 9fd6795

- **Fixed a regression from the last build.** Parking an unmatched book
  after one search (to stop the battery drain) accidentally also stopped
  it from ever completing a real match automatically, even when Hardcover
  was genuinely sure about it -- every such book would have been stuck
  showing only a guess link forever. Confident matches now complete for
  real again, same as before either fix; only genuinely unconfident books
  get parked and left alone.

## 2026-09-14 — build 3063b3c

- **Fixed a real battery drain.** A finished book with no Hardcover match
  at all could end up retrying a live search on every single book close
  afterward, forever, instead of just once -- each retry meant waking the
  WiFi radio for no reason. Now it's tried once and then left alone
  (parked under Hardcover > Review matches, same as any other ambiguous
  book) until you resolve it yourself.
- Also fixed: a book explicitly marked never-sync could still get the
  automatic review popup. It won't now.

## 2026-09-14 — build 1100c10

- **New: an ISBN is now captured at download time when downloading
  through Anna's Archive**, and used as a fallback for Hardcover matching
  whenever the file's own metadata has none (common after DeDRM/format
  conversion, which routinely strips it). Needs the companion
  annas-archive-api service redeployed to actually take effect.

## 2026-09-13 — build 3e79f6b

- **Fixed: the review popup could fire twice for the same book.** Caught
  live -- a book that got the new "best guess" popup would sometimes show
  it again moments later once it resolved to a real, confirmed match. Now
  it only ever shows once per finish, guess or confirmed.

## 2026-09-13 — build cabcb5b

Five follow-ups in one build:

- **Finishing a book with no confident Hardcover match now shows the
  review popup too**, using the same best-guess search the manual
  "Review on Hardcover" action already had -- it used to show nothing at
  all for these.
- **A best guess is now labeled as one** in the popup, so it's clear when
  the link isn't a confirmed match.
- **"Review on Hardcover" moved up** in the long-press menu, right after
  Currently Reading/Read instead of last.
- **A repeated guess for the same book no longer repeats the search** --
  remembered for the rest of the session.
- **New toggle**: Hardcover settings > "Show a review reminder when a
  book finishes" (on by default) turns off both automatic popups. The
  manual "Review on Hardcover" action still works either way.

## 2026-09-13 — build 0cd0342

- **"Review on Hardcover" now uses the book's own ISBN/ASIN when it's
  known**, for an exact match instead of a fuzzy title/author guess. This
  metadata was already sitting in the book's own file info -- it just
  wasn't being passed along to the search yet.

## 2026-09-13 — build 29d7a78

- **"Review on Hardcover" now finds the right book even when it was never
  matched at all**, instead of just showing a search page. When there's no
  recorded match, it searches Hardcover live and links straight to
  whichever candidate has the most readers/reviews -- the real entry
  reliably has far more than any near-duplicate, so this is usually right.
  This doesn't change which book gets your reading progress or ratings
  synced -- only which page one tap opens.

## 2026-09-13 — build d6e8413

- **Fixed: finishing a book could still show a search page instead of the
  actual book**, for books matched to Hardcover before this plugin started
  remembering their direct link. The previous fix only covered the manual
  "Review on Hardcover" action; now an already-matched book's link gets
  filled in quietly during ordinary reading (on its next normal progress
  sync), so by the time you actually finish it, the direct link is already
  there.

## 2026-09-13 — build abd34c4

- **Fixed: "Review on Hardcover" kept showing a search page instead of
  the actual book, for books already matched to Hardcover.** Those books
  were matched before this plugin started caching a direct link at match
  time, so the lookup always came up empty. It now fetches the link live
  the first time you use it on such a book and remembers it after that.
- **The search fallback now includes the author, not just the title** --
  a title-only search for something like "Dune" was too ambiguous to be
  useful on its own.

## 2026-09-13 — build 84695a7

- **New: "Review on Hardcover" on a book's long-press menu.** Long-press
  any book's cover (FileManager, History, Collections, or a file search
  result) to pull up the same congrats-and-QR/link dialog on demand, any
  time -- not only right when a book finishes. Uses the same direct link
  when the book's already matched to Hardcover, the same search-link
  fallback when it isn't. Only shown when a Hardcover token is configured.

## 2026-09-13 — build ca97ea4

- **The finish dialog is tap-anywhere-to-dismiss on the phone/button
  version too now**, not just the plain Kindle QR version -- tapping the
  buttons still works exactly as before, tapping anywhere else now closes
  it too.
- **Stays up longer**: 15s -> 30s.

## 2026-09-13 — build bf7c156

- **The finish message now includes a random quote**, picked from a small
  bank of public-domain lines (Carroll, Austen, Alcott, Montgomery,
  Henley, Dickens) alongside the congratulations.
- **The direct link now goes straight to Hardcover's review editor**
  (`/books/<slug>/reviews/edit`) instead of the plain book page -- one
  step closer to actually writing something, whether you scan it or tap
  it.

## 2026-09-13 — build a93353e

- **The review QR is smaller and says what it's for.** It now shows a
  "Congratulations, you've finished X! Consider reviewing it on Hardcover"
  message above a QR code about half the previous size.
- **On a phone, it's a real link instead of a code to scan.** Scanning a
  QR shown on the very screen you're holding never made sense -- devices
  that can open a link themselves (Android, chiefly) now get "Open in
  browser" and "Close" buttons instead of a code to point a second camera
  at. Kindles keep the tap-anywhere QR dialog as before.

## 2026-09-13 — build dc36b70

- **The review QR now shows up even if the Kindle has no internet at
  all.** It used to wait on the Hardcover write actually going through
  first, which needs the Kindle's OWN connection -- offline, nothing
  showed at all. Now it shows immediately: a direct link if this book was
  already matched to Hardcover before (the usual case), or a Hardcover
  search link for the title if not -- either way built entirely from what's
  already on the device, no network needed to show it. The actual Read
  status and rating/review still sync in the background and retry until
  they land, same as before.
- **Fixed a real bug this surfaced:** a genuinely offline Kindle (not just
  a slow one) could crash the background sync instead of retrying quietly,
  because of a mis-ordered helper function. Only mattered when a Hardcover
  write actually failed outright.

## 2026-09-13 — build 0e52652

- **Finishing a book now shows a QR code straight to its Hardcover page.**
  Right after a book syncs as Read, a tap-to-dismiss QR code pops up (15s,
  or tap/any key to close sooner) linking to that book's own page on
  hardcover.app -- scan it with your phone to leave a fuller review than
  KOReader's Book Status note field gives room for. If Hardcover can't be
  reached for the extra lookup this needs, it's skipped silently -- the
  Read status and rating/review already went through by that point either
  way.

## 2026-09-13 — build d6aa67b

- **Ratings and reviews now come straight from KOReader's own Book Status
  screen, instead of a dialog Bookbridge showed itself.** Set a star rating
  or write a review there (the same screen used to mark a book Finished)
  and it syncs to Hardcover along with the Read status -- no separate popup.
  This removes the risk that came with building that popup from scratch,
  but it also means nothing prompts for a rating anymore: skip Book Status
  and Hardcover just gets the Read status with no rating, same as any book
  synced without one.

## 2026-09-14 — build a308ef6

- **The finish-a-book prompt is now one compact dialog instead of two.**
  Stars and the review field show together, with one Save/Skip pair --
  tapping a star no longer closes the box, it just updates which stars are
  filled. Should also fix the review step never appearing at all: that was
  very likely caused by two separate dialogs opening and closing back to
  back with no pause in between, which this removes entirely by combining
  them.

## 2026-09-13 — build 9e378af

- **Fixed: the finish/rating prompt kept popping back up on every book
  close, not just the finished one.** A network hiccup mid-write ("HTTP
  wantread" -- a transport-level blip, not anything Hardcover actually
  said) threw away the star rating and review you'd already given and left
  the book stuck asking again, on every subsequent close, regardless of
  what book that close was for. Your answer is now kept: if a write fails,
  it retries quietly in the background using what you already chose,
  without asking a second time.

## 2026-09-13 — build 9838843

- **Fixed: the rating prompt still didn't show up for some finished books.**
  It only worked for a book Bookbridge had already synced with Hardcover
  before. A book reaching Hardcover for the very first time already
  finished -- a short book, or one read start to finish in one sitting --
  fell through to the ordinary sync instead. Confirmed live: two of the
  first three books tested hit exactly this.

## 2026-09-14 — build a6ae41b

- **The Read-marking prompt is now a row of tappable stars, plus an
  optional written review.** Replaces the earlier number picker with real
  stars matching KOReader's own rating look, and adds a second step to
  write a few words about the book if you want to.
- **New, first live verification in progress.** The review field in
  particular is an educated guess at what Hardcover's API expects -- if it
  reports "marked Read, but the review didn't save," that's the part
  needing a follow-up fix, same as the rating mutation from the last build.

## 2026-09-14 — build fc9464a

- **Fixed: the "mark as Read" prompt never showed up.** It was keyed on
  KOReader's own "Book status: Finished" flag, which turns out not to get
  set just by reading to the end and closing a book -- confirmed live on two
  books that both reached 100% and were pushed the ordinary way instead.
  Reaching the end of a book now triggers it too.

## 2026-09-14 — build 5cd4767

- **Marking a book Finished in KOReader can now mark it Read on Hardcover
  too.** Finishing a book (the real "Book status: Finished" action, not just
  reaching 100%) offers to record a star rating and syncs both to Hardcover
  in one step -- previously nothing ever moved a book off "Currently
  Reading," so finished books sat there indefinitely. A re-read is told
  apart from an ordinary resync automatically.
- **New, first live verification in progress.** The rating half of this
  reached the real Hardcover API for the first time after this build shipped
  -- if rating a book reports success but doesn't show up on Hardcover, that
  half needs a follow-up fix; marking Read (no rating chosen) uses the same
  calls this plugin has pushed reading progress with all along.

## 2026-09-13 — build a9ad4d4

- **Hardcover corner notices now wrap and stay out of your way while
  reading.** Longer messages no longer get cut off mid-sentence, and a tap
  anywhere on the screen dismisses the notice while still doing whatever
  that tap was already going to do (turn the page, and so on).

## 2026-09-13 — build 21eacec

- **Hardcover notices in the bottom-left corner now stack instead of
  replacing each other.** If more than one shows up close together, they
  pile upward so all of them stay readable instead of the newest one
  wiping out the last.

## 2026-09-13 — build 13af8cb

- **Hardcover sync notices moved to a small box in the bottom-left corner.**
  Closing a book still tells you the page it recorded, but no longer with a
  box parked mid-screen for 6 seconds — it's a small, low-key notice tucked
  out of the way instead.

## 2026-09-13 — build 1779c14

- **Hardcover now syncs quietly.** Closing a book no longer pops a box
  reporting the page it just recorded — that sync happens in the background
  and the page number is on Hardcover anyway. A notice appears only when
  Hardcover genuinely could not record your progress; a push that failed
  because the device had no network stays silent and retries on its own.
  Books that need you to confirm a match still say so.

## 2026-09-12 — build 539040c

- **Menus now say "Calibre-Web" instead of "CWA."** *Sync library with
  Calibre-Web*, *Send to Calibre-Web*, *Calibre-Web settings*, and so on.
  "CWA" was short for Calibre-Web-Automated specifically; the plugin works
  with any Calibre-Web server, so it now says that. Your settings are
  untouched — only the wording changed.

## 2026-09-12 — build 0bc2e8c

- **Library sync is faster, especially the first one on a new device.** The
  book list Bookbridge already downloads at the start of every sync is now
  used to recognise your books directly, instead of asking CWA to search for
  each one. On a 40-book device that is 111 requests down to 72; the effect is
  largest on a first sync, where nothing is tracked yet. Books it cannot
  recognise that way are searched for exactly as before.
- **Fixed a book that was re-uploaded on every sync.** A file whose name had a
  "?" where the apostrophe should be (some download sources substitute it) —
  for example "The Handmaid?s Tale" — could never be found in CWA by search,
  so it was treated as missing and uploaded again each time. It now matches
  the copy you already have.

## 2026-09-11 — build bf07a69

- **Send to CWA recognises more filename shapes.** A browser's re-download
  suffix ("Title - Author (1)") no longer counts as "volume 1"; titles that
  end in a number ("Fahrenheit 451: A Novel") aren't mistaken for a series
  tag; bracket tags ("[Series 02]", "[Kindle Edition]"), "Title by Author"
  and en/em-dash separators are understood; and a new volume named
  "Series III: Title", "Author - Series 2 - Title" or "Series 02 - Title -
  Author" is uploaded instead of being held back as a possible duplicate
  of book 1. Two of these shapes used to upload a duplicate of a book CWA
  already had.

## 2026-09-10 — build 5d6a711

- **Your reading shelves are back in "Browse a Hardcover list."** Want to
  Read / Currently Reading / Read / Did Not Finish appear first, for the
  device owner's own account, with counts.
- **Fixed a Send-to-CWA parse edge case** that could upload a duplicate of a
  book named with two underscores (e.g. "…Book 2_ Book II of the … Saga").

## 2026-09-10 — build d854622

- **Text shared from your phone now lands straight in the open field.** If a
  text box is open on the Kindle when you share, the text is typed into it
  for you (a "Pasted: …" note confirms). Nothing open? It waits in the
  clipboard as before — long-press → Clipboard → paste.
- **Bluetooth keyboard removed.** The feature and its menu are gone in favour
  of sharing text from the phone.

## 2026-09-10 — build 0b7b9a7

- **Hardcover lists are now the device owner's, not the server's.** "Browse a
  Hardcover list" used to go through the Shelfmark server's own Hardcover
  account, so every Kindle saw the same person's lists. It now reads the
  lists (followed and own) with the device's own Hardcover token, and
  browses a list's books the same way — each Kindle sees its owner's lists.
  "Most Popular" is global by design and is unchanged.

## 2026-09-10 — build 5f2b1f3

- **Send to CWA: "Series N_ Title" downloads now upload.** The earlier fix
  never engaged on the device (it depended on the author being recognised),
  and the search's prefix-shortening then re-found book 1 of the same
  series anyway. The real title is now read off whichever side carries the
  volume marker, and a confidently-parsed title skips the shortening, so a
  book you don't have is uploaded instead of parked in "check manually."

## 2026-09-10 — build 649edf7

- **Send to CWA now handles "Series N_ Title" download names.** A file named
  like "Author - Series 2_ Actual Title" was searching CWA for the series
  name, matching book 1 of the same series, and skipping the upload as a
  possible duplicate — so a book you didn't have never got added. It now
  reads the real title after the volume number and uploads correctly.

## 2026-09-10 — build 71c3876

- **Fixed: author search hung silently.** The new author picker crashed
  internally (a loop variable shadowed gettext), so searching an author
  showed "Searching Hardcover..." and then nothing. Now it lists matches as
  intended.

## 2026-09-10 — build 3a584b9

- **Send text to the Kindle from your phone.** Bookbridge now runs a small
  always-on receiver (port 8090). Send `http://<kindle>:8090/clip?text=...`
  (e.g. from a phone share-sheet shortcut) and the text lands in KOReader's
  clipboard — long-press any input field → Clipboard → paste, instead of
  typing on the device. It does only this one thing (it does not expose the
  device like the debug HTTP inspector), starts on launch and after wake, and
  a brief on-screen note confirms each receipt.

## 2026-09-10 — build 44057c8

- **Following an author now lets you choose.** Instead of following whatever
  Hardcover ranked first — often a "summary of" or study-guide account rather
  than the real author — the plugin lists the matches (each with its book
  count, so a 102-book author stands out from a 1-book imitator) and lets you
  pick. A single clear match still confirms in one tap.
  (Note: Hardcover only lets a token follow authors if it carries the
  `write:social` scope; a token without it gets an HTTP 403 at the follow
  step. Regenerate the token with social/write access at
  hardcover.app/account/api if following fails.)

## 2026-09-10 — build dcbe3c0

- **Anna's Archive finds a working mirror on its own.** When the current
  mirror is down, the plugin now switches to a live one and retries without
  asking — the backend verifies a candidate is really Anna's Archive before
  switching, so your donator key is never sent to a squatted domain. Falls
  back to other sources only when every mirror is unreachable.

## 2026-09-08 — build 0838c07

- **Automatic updates retry sooner.** A check that couldn't reach the update
  server (Kindle awake before Wi-Fi or Tailscale is back) no longer counts as
  the six-hourly check; it tries again ten minutes later.

## 2026-09-08 — build 5557266

- **Updates install themselves.** With a self-hosted update source set, the
  plugin checks it quietly when the device wakes, reconnects, or starts (at
  most every six hours), installs a changed build, and asks only whether to
  restart now. *Bookbridge → Install updates automatically* turns it off.
  Verified end to end on the desktop KOReader: a stale install, a Resume
  event, the served build installed with no dialogs, and a second wake inside
  the interval doing nothing.

## 2026-09-08 — build 3d02dd3

- **Bluetooth keyboard: "ready" in a few seconds after waking**, not a
  minute. The engine was waiting for a log line the radio never writes, so
  every wake ran out its full 15-round wait, and each round re-read the
  Kindle's entire archived system log (about a quarter million lines). It
  now reads the live log and matches the real "radio on" line. Measured on
  a Paperwhite 5: the ready step finishes 7 s after waking (was 68 s), and
  the phone's keyboard is attached about 7 s after the wake.
- The README's Bluetooth section now describes the current behaviour: the
  Kindle stays listening for as long as it is awake, not for 10 minutes.

## 2026-09-08 — build 6dfdfee

- **Bluetooth keyboard: keep-ready now survives a quick sleep/wake** (the
  wake-time step waits for the sleep-time radio-off to finish instead of
  giving up), and the keep-ready switch flips in place with a check mark.

## 2026-09-08 — build ddfec2a

### Bluetooth keyboard: smoother

- **Ready in about two seconds** when the radio is already on (it used to
  wait 15–20 s), and instant if the Kindle is already listening.
- **The Kindle stays connectable the whole time it's awake**, not just for
  10 minutes — and with *Keep Bluetooth ready when the Kindle wakes* on,
  the radio goes off when it sleeps and comes back when it wakes, so
  reconnecting is just choosing Kindle in the phone's app.
- **"Keyboard connected"** appears the moment the link comes up.

## 2026-09-08 — build 4e9a426

- **Bluetooth keyboard: "Pair from scratch"** when the phone has forgotten
  the Kindle (the Kindle still remembered it and said "already paired").
  The saved phone address from the earlier Bluetooth plugin is picked up
  automatically.

## 2026-09-08 — build 26fa851

- **Bluetooth keyboard: "Pair the phone" on an already-paired phone now just
  starts listening** (about 20 s) instead of timing out. Open the keyboard
  app on the phone and choose Kindle.

## 2026-09-08 — build 8b1bfd8

### Bluetooth keyboard, now part of Bookbridge (Kindle)

- **Bookbridge → Bluetooth keyboard** replaces the separate plugin. One tap
  pairs the phone: the first time it installs the keyboard rule (asks
  first) and asks for the phone's Bluetooth address once; then the Kindle
  starts the pairing, you tap Pair on the phone, and it's done the moment
  the phone confirms — already listening for the keyboard app.
- **Ready for keyboard now** after a sleep, or **Keep Bluetooth ready when
  the Kindle wakes** to make reconnecting just "choose Kindle in the app".
- Status, Bluetooth off, Forget the paired phone, Install/Uninstall rule.

## 2026-09-08 — build 314d83e

### The plugin is now called Bookbridge

- Shelfmark is one of the services it connects to, not the plugin, so the
  plugin is **Bookbridge** (`bookbridge.koplugin`) and the menu entry says
  Bookbridge. "Shelfmark" remains the name of the request feature and its
  server settings.
- **Nothing to redo on your devices.** Check for updates as usual; the new
  build moves itself into its own folder and asks to restart once. All your
  settings, Hardcover matches, CWA registry and logs stay exactly as they
  are (their files keep their old names on purpose).
- README carries a plain "written 100% by an AI" disclaimer at the top.

## 2026-09-08 — build 6f36f79

- **"Restart now" after an update.** When Check for updates installs a new
  build, the confirmation now offers to restart KOReader on the spot (a
  clean restart — settings and reading position are saved first), instead
  of leaving you to find the restart yourself.

## 2026-09-08 — build f808bd4

### Matching: identifiers first, Open Library as a second opinion

- **Books with an ISBN, ASIN or Hardcover id in their metadata match
  exactly** — one query, no guessing — and progress is recorded against
  that very edition's page count. About two thirds of a typical sideloaded
  library carries one.
- **When the title search isn't sure, Open Library is asked** for the work
  by title and author and its ISBNs settle the match on Hardcover. Ambiguous
  classics, translations and omnibus editions that used to land in the
  review list now resolve on their own.
- Nothing changes for books that already matched confidently.

## 2026-09-08 — build a86ccdb

- **Fixed: a book closed while offline landed in "Review Hardcover matches"
  with nothing to choose from.** A failed lookup (no network) was being
  treated like "Hardcover found nothing". Now an unreachable Hardcover
  leaves the book queued and it is looked up again when you're back online,
  and opening a review entry that has no candidates asks Hardcover again
  first — so any such entry you already have fixes itself when opened.

## 2026-09-07 — build e70c72e

- **The library sync now writes its report to the debug log** (each line as
  `[sync] …`) followed by one summary line with counts: found, tracked,
  matched, uploaded, importing, unmatched, ambiguous, re-downloaded, failed.
  Same for "Send to CWA". Nothing on screen changes; it makes "what did the
  sync do on that device" answerable from a sent log.
- README gained Credits and Authorship sections.

## 2026-09-07 — build 969f16f

### New: reading progress syncs to Hardcover

- **Close a book, and Hardcover knows where you are.** Turn on
  **Hardcover → Sync reading progress to Hardcover** (with your API token
  in Hardcover settings). When you close a book the plugin records the
  percentage the footer shows, matches the book to Hardcover, and sends
  the position as *page X of Y* for that edition, marking it *Currently
  Reading* if it wasn't. A short notice after the close says what it did.
- **Matches are silent when they're sure, and ask when they're not.**
  Author surname, title, edition language (English by default — change it
  in Hardcover settings), omnibus-vs-single-book and popularity all count.
  The books it wasn't sure about wait under **Review Hardcover matches**
  with their progress kept; pick the right one and it syncs. "None of
  these" means never sync that file. **Forget Hardcover book choices**
  starts over.
- **Offline is fine.** Positions queue up and go out when the network is
  back or the device next wakes. Nothing polls in the background, and a
  position Hardcover already has is not sent twice.
- **The percentage is the one you see.** It's the footer's figure, which
  leaves out front and back matter some EPUBs mark as non-linear; the raw
  page ratio could read higher.

### Fixed: the notice only appeared after opening the menu

- The Bookshelf home screen "parks" a book you close from it instead of
  closing it, and only really closes it after half a minute of no input
  or when you open the menu — so the plugin wasn't told about the close
  until then. The park now counts as the close. On the Kindle the notice
  appears within a couple of seconds of closing; on Android it's the
  system toast, which the phone draws immediately.

### Also

- Book metadata is read the way devices actually write it: several
  credited people, "unknown author" lines, series tags in brackets after
  the title, curly quotes.
- **Send debug log to server** in the Settings menu uploads the log to the pairing
  relay, for the times a device can't be plugged in.

## 2026-09-06 — build 501b324

### Better battery life on the Kindle

- **No more popup every time you wake the device.** If you had a book
  request outstanding, Shelfmark used to flash a "Talking to Shelfmark…"
  message on every single wake. On e-ink that means a full screen
  refresh, which is one of the more power-hungry things the device does.
  It now checks quietly and only interrupts you when a book is actually
  ready to read.
- **Gives up faster when the server can't be reached.** If you wake the
  Kindle with Wi-Fi still off, or before Tailscale has reconnected, that
  same check used to sit there waiting up to 45 seconds for an answer
  that was never coming — keeping the processor awake the whole time. It
  now gives up after 12. Nothing is lost by waiting less: it simply
  tries again next time you wake the device.
- **The debug log can no longer grow forever.** It was append-only with
  no size limit and was only ever emptied by hand, so it quietly ate
  storage over time. It now caps at 256 KB and keeps one older copy, so
  recent history is always there without the file running away.
  "Clear log" empties both.

### Library sync is quicker

- **Fewer repeated questions to the server.** Sync was asking the server
  the same things more than once — re-requesting book details it had
  already fetched, and re-running identical searches for different
  files. This is especially wasteful with series, where every volume
  ends up searching for the same series name.
- On a first-time sync of a library with a lot of series, this is
  roughly **30% fewer requests**. Ordinary syncs of an
  already-established library were already fast and are unchanged.
- **Which books get matched is exactly the same.** This was only about
  asking fewer times, never about changing what counts as a match — the
  full matching test suite produces identical results before and after.

### Sync now shows progress

- **"Sync library with CWA"** and the per-book **"Send to CWA"** now
  show a progress bar instead of one static message that sat there for
  the whole run with no sign of how far along it was.

### Buttons that used to freeze the screen

Six places would lock up the interface until whatever they'd started
finished talking to the network — no progress, no way to cancel, just an
unresponsive screen:

- Starting a library sync
- **"Yes"** when accepting a suggested book match
- **Both** buttons on the "Anna's Archive seems to be down" prompt
- Hardcover **"Mark as \<status\>"**
- Hardcover **"Follow this author"**

All six now run properly in the background, so the screen stays alive.
This is also why the new sync progress bar didn't appear at first — the
sync was blocking the very thing that would have drawn it.

### Note

Everything above was tested as far as it can be off-device: the matching,
update and sync test suites all pass, and the log rotation and progress
maths were exercised directly under the same Lua runtime KOReader uses.
The screen-freeze fixes are the exception — a freeze that no longer
happens looks like nothing at all, so those are best confirmed by using
the buttons listed above.
