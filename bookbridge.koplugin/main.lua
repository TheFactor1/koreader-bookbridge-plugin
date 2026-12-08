--[[--
Search and request books/audiobooks from a self-hosted Shelfmark server
(https://github.com/calibrain/shelfmark) directly from KOReader.

Talks to Shelfmark's JSON REST API using the same session-cookie login a
browser would use. Only requests the book -- the actual file still arrives
on the device the normal way, via your existing OPDS catalog once
Calibre-Web-Automated (or whatever ingests Shelfmark's downloads) has
imported it.

Designed for home WiFi / Tailscale use, not for reaching the server through
an interactive-login gateway (e.g. Cloudflare Access) -- there is nothing
here that could complete that kind of login flow.

Several patterns here were learned from reading zlibrary.koplugin's own
source (https://github.com/ZlibraryKO/zlibrary.koplugin), a KOReader plugin
already installed on this device -- primarily written by ZlibraryKO
(https://github.com/ZlibraryKO), the account behind the large majority of
its commits, per the repo's own contributor history; the LICENSE and
README name no individual, so this is the closest attribution actually
available. Patterns borrowed: embedding cover images in a Menu row via the
stock item.state field, the freed-row-widget crash a Menu repaint can hit
if that widget isn't rebuilt fresh on every update, KOReader's
TextBoxWidget bold-span markup for row titles, and downloading-into-a-temp-
file-then-polling-its-size for a live progress bar without needing the
download itself to report progress. Credit where it's due -- none of this
would have been found by guessing.

@module koplugin.shelfmark
]]

local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local InfoMessage = require("ui/widget/infomessage")
local JSON = require("json")
local bit = require("bit")
local LuaSettings = require("luasettings")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local QRMessage = require("ui/widget/qrmessage")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ffiUtil = require("ffi/util")
local http = require("socket.http")
local https = require("ssl.https")
local lfs = require("libs/libkoreader-lfs")
local ltn12 = require("ltn12")
local logger = require("logger")
local mime = require("mime")
local socket = require("socket")
local socketurl = require("socket.url")
local socketutil = require("socketutil")
local _ = require("gettext")
local T = ffiUtil.template

-- The companions (CO) and sources (SRC) blocks are filled in further down,
-- but functions above them use them too: declared here, so those functions
-- see these locals and not a nil global (tests/audit-globals.sh checks).
local CO, SRC

local Bookbridge = WidgetContainer:extend{
    name = "bookbridge",
    settings_file = DataStorage:getSettingsDir() .. "/shelfmark.lua",
    sm_settings = nil,
    session_cookie = nil,
}

-- Superseded: network requests now run through Trapper (see apiRequest
-- below), which moves the actual blocking work into a subprocess instead
-- of merely delaying when it starts on the main thread. Every entry point
-- that used to call deferBlocking(fn) now calls Trapper:wrap(fn) instead.

-- ===== settings =====

function Bookbridge:loadSettings()
    if not Bookbridge.settings then
        Bookbridge.settings = LuaSettings:open(self.settings_file)
        if not next(Bookbridge.settings.data) then
            Bookbridge.settings.data = { shelfmark = {} }
        end
    end
    self.sm_settings = Bookbridge.settings
    self.server_url = self.sm_settings.data.shelfmark.server_url
    self.username = self.sm_settings.data.shelfmark.username
    self.password = self.sm_settings.data.shelfmark.password
    self.socks5_proxy = self.sm_settings.data.shelfmark.socks5_proxy
    -- CWA (Calibre-Web-Automated) is a separate server with its own login --
    -- only needed for "My requests" to jump straight to a delivered book's
    -- entry in CWA's OPDS catalog and download it, since Shelfmark itself
    -- has no record of where a delivered file ended up (see downloadFromCwa).
    self.cwa_url = self.sm_settings.data.shelfmark.cwa_url
    self.cwa_username = self.sm_settings.data.shelfmark.cwa_username
    self.cwa_password = self.sm_settings.data.shelfmark.cwa_password
    -- Where saveCwaEntry() (the "My requests" tap-to-download) writes the
    -- file. Defaults to a folder inside KOReader's own app dir, which is
    -- out of the way of any actual library/documents folder the device
    -- browses by default -- customizable so it can go straight into
    -- wherever books are actually kept instead of needing a manual move.
    self.download_dir = self.sm_settings.data.shelfmark.download_dir
    -- Only used by the QR-code / paste-based settings transfer between
    -- two devices -- see showSetupQrCode/importSettingsFromText. Prompted
    -- for lazily the first time either is used rather than living in one
    -- of the main settings dialogs, since it's a one-off/rare setting.
    self.pairing_relay_url = self.sm_settings.data.shelfmark.pairing_relay_url
    -- The annas-archive-api companion service (github.com/bitesized/
    -- annas-archive-api) -- see the note above doAnnasSearch for why this
    -- exists alongside Shelfmark's own direct_download integration. No
    -- hardcoded default here on purpose: this used to fall back to a real
    -- URL/donator key baked into the source, which meant they sat in
    -- plain text in every clone of this (once-private) repo -- see
    -- editAnnasSettings below for where these are actually configured now.
    self.annas_url = self.sm_settings.data.shelfmark.annas_url
    self.annas_download_key = self.sm_settings.data.shelfmark.annas_download_key
    self.annas_tld = self.sm_settings.data.shelfmark.annas_tld or "gd"
    -- (the direct client's sign-in and the domain list, see AA)
    self.annas_session = self.sm_settings.data.shelfmark.annas_session
    self.annas_mirrors = self.sm_settings.data.shelfmark.annas_mirrors
    -- Companions (see CO) and sources (see SRC): what's installed, and in
    -- which order books are looked for.
    self.companions = self.sm_settings.data.shelfmark.companions or {}
    self.companions_in_ko_menu = self.sm_settings.data.shelfmark.companions_in_ko_menu == true
    self.sources_order = self.sm_settings.data.shelfmark.sources_order
    self.sources_enabled = self.sm_settings.data.shelfmark.sources_enabled or {}
    self.sources_stop_first = self.sm_settings.data.shelfmark.sources_stop_first == true
    -- stop at the first source that has the book itself (on unless switched off)
    self.sources_stop_exact = self.sm_settings.data.shelfmark.sources_stop_exact ~= false
    -- The Readest cloud library is the library your devices share (Matt,
    -- 2026-10-06): every book in the library folder goes up ("all"), or only
    -- books you open ("opened"), or none ("off"); books being read on another
    -- device come down ("reading") or don't ("off"). v0.8's yes/no switch was
    -- decided automatically, not by anyone, so it isn't carried over.
    local sm = self.sm_settings.data.shelfmark
    self.readest_library_upload = sm.readest_library_upload or "all"
    self.readest_download = sm.readest_download or "reading"
    self.readest_upload = self.readest_library_upload ~= "off"   -- (books you open)
    self.readest_last_sync = sm.readest_last_sync
    self.readest_quota_full_at = sm.readest_quota_full_at
    self.readest_welcome_pending = sm.readest_welcome_pending
    self.readest_welcomed = sm.readest_welcomed
    -- shelfmark-ai-relay: suggests a match for files doSyncLibrary could not
    -- resolve on its own. Optional -- everything works exactly as before when
    -- unset, the leftovers just stay reported as "check manually".
    self.ai_relay_url = self.sm_settings.data.shelfmark.ai_relay_url
    self.ai_relay_token = self.sm_settings.data.shelfmark.ai_relay_token
    -- Where "Check for updates" looks. Blank = GitHub releases for
    -- UPDATE_REPO, which is what a public install gets and what this shipped
    -- with -- but that path 404s while the repo is private, which is the
    -- whole reason this setting exists. Set it to a base URL serving
    -- manifest.json alongside the plugin files (the homeserver's
    -- shelfmark-update service) and updates work off the working tree, with
    -- no release to tag and no version to bump between test builds.
    --
    -- Deliberately just a base URL, and the manifest format is
    -- host-agnostic: pointing this at
    -- raw.githubusercontent.com/<repo>/main/shelfmark.koplugin once the repo
    -- is public is a settings change, not a code change. Clearing it falls
    -- back to the GitHub *releases* path below, unchanged.
    self.update_url = self.sm_settings.data.shelfmark.update_url
    -- Automatic updates from the self-hosted source: checked quietly when
    -- the device wakes, gets its network back, or starts (at most once every
    -- six hours), installed without asking, and only the restart is offered.
    -- Nothing is ever checked unasked against the GitHub-releases path.
    self.auto_update = self.sm_settings.data.shelfmark.auto_update
    if self.auto_update == nil then self.auto_update = true end
    self.last_auto_update_check = self.sm_settings.data.shelfmark.last_auto_update_check
    -- Hardcover (hardcover.app) -- a public HTTPS GraphQL API, unlike Anna's
    -- Archive/CWA/the Shelfmark server, so no self-hosted companion or
    -- SOCKS5 proxy is needed for this one; it's reachable directly.
    self.hardcover_token = self.sm_settings.data.shelfmark.hardcover_token
    -- Preferred language for Hardcover matches (ISO 639-1, e.g. "en"); blank
    -- means no preference. Default English: searches otherwise return foreign
    -- editions and near-empty duplicate entries ahead of the real book.
    self.hardcover_language = self.sm_settings.data.shelfmark.hardcover_language
    if self.hardcover_language == nil then self.hardcover_language = "en" end
    -- Opt-in: push reading progress to Hardcover on close/suspend (see onCloseDocument).
    self.hardcover_progress_sync = self.sm_settings.data.shelfmark.hardcover_progress_sync
    -- On by default (nil == never set, not "off"), matching hardcover_language's
    -- own default-on-nil pattern above. Only gates the AUTOMATIC finish-time
    -- popup (checkHardcoverFinishedBook/syncHardcoverFinish) -- the manual
    -- "Review on Hardcover" long-press action always shows it regardless,
    -- since tapping that is already an explicit request to see it.
    self.hardcover_review_qr_enabled = self.sm_settings.data.shelfmark.hardcover_review_qr_enabled
    if self.hardcover_review_qr_enabled == nil then self.hardcover_review_qr_enabled = true end
end

-- Where books go unless a folder was chosen: KOReader's home folder (the one
-- its file browser opens on), so a new book is where a new user looks.
-- A reader that already has the old default folder keeps it (library sync
-- reads this folder too, so it mustn't move under anyone); without a home
-- folder, that folder in KOReader's own data.
function Bookbridge:defaultDownloadDir()
    local old = DataStorage:getFullDataDir() .. "/shelfmark_downloads"
    if lfs.attributes(old, "mode") == "directory" then return old end
    local home = G_reader_settings and G_reader_settings:readSetting("home_dir")
    -- (no home folder chosen on a Kindle: its own books folder)
    if (type(home) ~= "string" or home == "") and require("device"):isKindle() then
        home = "/mnt/us/documents"
    end
    if type(home) == "string" and home ~= "" and lfs.attributes(home, "mode") == "directory" then
        return home
    end
    return old
end

-- The folder books land in -- the one chosen under Settings, else the
-- default above. The one place this is decided.
function Bookbridge:libraryDir()
    return (self.download_dir and self.download_dir ~= "") and self.download_dir or self:defaultDownloadDir()
end

-- Bookbridge > Library: that folder in KOReader's own file browser. No
-- list of its own -- the file browser already shows covers, progress and
-- the rest, and works with nothing hosted.
function Bookbridge:openLibraryFolder()
    local dir = self:libraryDir()
    if lfs.attributes(dir, "mode") ~= "directory" and not CO.mkdirp(dir) then
        local home = G_reader_settings and G_reader_settings:readSetting("home_dir")
        dir = (type(home) == "string" and home ~= "") and home or dir
    end
    local FileManager = require("apps/filemanager/filemanager")
    if self.ui and self.ui.document then
        -- (the sequence KOReader's own "File browser" entry uses)
        self.ui:onClose()
        FileManager:showFiles(dir)
    elseif FileManager.instance and FileManager.instance.file_chooser then
        FileManager.instance.file_chooser:changeToPath(dir)
    else
        FileManager:showFiles(dir)
    end
end

function Bookbridge:init()
    self:loadSettings()
    self:migratePluginFolder()
    self.ui.menu:registerToMainMenu(self)
    -- Automatic update check a little after start; the interval inside makes
    -- this free on every start but the first in six hours.
    if self.auto_update then
        UIManager:scheduleIn(30, function() self:autoCheckForUpdate("startup") end)
    end
    self:registerFileDialogButtons()
    -- (the phone receiver on 8090 starts only when Type on your phone or Set
    -- up another device needs it -- see startClipboardReceiver)
    -- (the other plugin instances exist a tick from now)
    UIManager:nextTick(function() self:tuckCompanions() end)
    if self.readest_welcome_pending and not (self.ui and self.ui.document) then
        UIManager:scheduleIn(2, function() self:readestOnboard() end)
    end
    self:maybeShowFirstRunSetup()
end

-- Writes every self.* setting field currently in memory -- shared by both
-- settings dialogs below, since each only edits its own subset of fields
-- but saveSetting() replaces the whole "shelfmark" table wholesale, not
-- a merge. Splitting one 8-field dialog into two 4-field ones was itself
-- the fix for the on-screen keyboard covering the lower fields/Apply
-- button on a Kindle-size screen -- confirmed live via screenshot.
function Bookbridge:saveAllSettings(msg)
    self.sm_settings:saveSetting("shelfmark", {
        server_url = self.server_url,
        username = self.username,
        password = self.password,
        socks5_proxy = self.socks5_proxy,
        cwa_url = self.cwa_url,
        cwa_username = self.cwa_username,
        cwa_password = self.cwa_password,
        download_dir = self.download_dir,
        pairing_relay_url = self.pairing_relay_url,
        annas_url = self.annas_url,
        annas_download_key = self.annas_download_key,
        annas_tld = self.annas_tld,
        annas_session = self.annas_session,
        annas_mirrors = self.annas_mirrors,
        companions = self.companions,
        companions_in_ko_menu = self.companions_in_ko_menu,
        sources_order = self.sources_order,
        sources_enabled = self.sources_enabled,
        sources_stop_first = self.sources_stop_first,
        sources_stop_exact = self.sources_stop_exact,
        readest_library_upload = self.readest_library_upload,
        readest_download = self.readest_download,
        readest_last_sync = self.readest_last_sync,
        readest_quota_full_at = self.readest_quota_full_at,
        readest_welcome_pending = self.readest_welcome_pending,
        readest_welcomed = self.readest_welcomed,
        hardcover_token = self.hardcover_token,
        hardcover_language = self.hardcover_language,
        hardcover_progress_sync = self.hardcover_progress_sync,
        hardcover_review_qr_enabled = self.hardcover_review_qr_enabled,
        ai_relay_url = self.ai_relay_url,
        ai_relay_token = self.ai_relay_token,
        update_url = self.update_url,
        auto_update = self.auto_update,
        last_auto_update_check = self.last_auto_update_check,
    })
    self.sm_settings:flush()
    -- Only when there is something to say. The automatic update check saves
    -- its timestamp through here with no message, and InfoMessage's default
    -- text is "", so every check (startup, wake, reconnect -- up to ~4 a day)
    -- flashed an empty box with just an icon. Same for the auto-update toggle.
    -- Those two message-less saves also used to drop the Shelfmark session,
    -- forcing a needless re-login every few hours -- one more strike toward
    -- Shelfmark's lockout whenever the saved password is wrong. Every save
    -- that can change the server or credentials is a settings dialog, and
    -- every one of those passes a message, so that is where it still happens.
    if msg then
        self.session_cookie = nil -- force re-login with new creds
        UIManager:show(InfoMessage:new{ text = msg, timeout = 2 })
    end
end

-- A server address as typed: spaces a phone keyboard or a paste adds are
-- dropped, so is a trailing slash, and "192.168.1.5:8084" gets the http://
-- the request layer needs (without it every request failed with an error
-- that named nothing). nil for an empty box.
function Bookbridge.tidyAddress(text)
    text = tostring(text or ""):gsub("%s+", "")
    text = text:gsub("/*$", "")
    if text == "" then return nil end
    if not text:match("^%a[%w+.-]*://") then text = "http://" .. text end
    return text
end

function Bookbridge:editServerSettings()
    self.settings_dialog = MultiInputDialog:new{
        title = _("Shelfmark server settings"),
        fields = {
            { text = self.server_url, hint = _("Server address, e.g. http://100.64.0.10:8084") },
            { text = self.username, hint = _("Username") },
            { text = self.password, text_type = "password", hint = _("Password") },
        },
        buttons = {
            self:phoneButtonRow(),
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(self.settings_dialog)
                    end,
                },
                {
                    -- The proxy and pairing relay used to be fields 4 and 5
                    -- here: jargon a new user had to read past to find Apply.
                    text = _("Advanced"),
                    callback = function()
                        UIManager:close(self.settings_dialog)
                        self:editAdvancedConnectionSettings()
                    end,
                },
                {
                    text = _("Apply"),
                    callback = function()
                        local fields = self.settings_dialog:getFields()
                        self.server_url = Bookbridge.tidyAddress(fields[1]) or ""
                        self.username = fields[2]
                        self.password = fields[3]
                        UIManager:close(self.settings_dialog)
                        self:saveAndVerify("shelfmark")
                    end,
                },
            },
        },
    }
    UIManager:show(self.settings_dialog)
    self.settings_dialog:onShowKeyboard()
end

function Bookbridge:editAdvancedConnectionSettings()
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Advanced connection settings"),
        fields = {
            {
                text = self.socks5_proxy,
                hint = _("SOCKS5 proxy host:port -- leave empty; filled in by itself when Tailscale runs on this device"),
            },
            {
                -- Used by device pairing and "Send debug log to server".
                text = self.pairing_relay_url,
                hint = _("Pairing relay URL (optional, e.g. http://homeserver:8086 -- pairing and debug-log upload)"),
            },
        },
        buttons = {
            self:phoneButtonRow(),
            {
                { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
                {
                    text = _("Apply"),
                    callback = function()
                        local fields = dialog:getFields()
                        self.socks5_proxy = fields[1] ~= "" and fields[1] or nil
                        self.pairing_relay_url = Bookbridge.tidyAddress(fields[2])
                        self._proxy_autoset_off = self.socks5_proxy == nil or nil
                        UIManager:close(dialog)
                        self:saveAllSettings(_("Saved."))
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Bookbridge:editCwaSettings()
    self.cwa_settings_dialog = MultiInputDialog:new{
        title = _("Calibre-Web settings"),
        fields = {
            { text = self.cwa_url, hint = _("Calibre-Web URL, optional -- e.g. http://cwa:8083 (for 'My requests' download)") },
            { text = self.cwa_username, hint = _("Calibre-Web username (optional)") },
            { text = self.cwa_password, text_type = "password", hint = _("Calibre-Web password (optional)") },
        },
        buttons = {
            self:phoneButtonRow(),
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(self.cwa_settings_dialog)
                    end,
                },
                {
                    text = _("Apply"),
                    callback = function()
                        local fields = self.cwa_settings_dialog:getFields()
                        self.cwa_url = Bookbridge.tidyAddress(fields[1])
                        self.cwa_username = fields[2] ~= "" and fields[2] or nil
                        self.cwa_password = fields[3] ~= "" and fields[3] or nil
                        UIManager:close(self.cwa_settings_dialog)
                        self:saveAndVerify("cwa")
                    end,
                },
            },
        },
    }
    UIManager:show(self.cwa_settings_dialog)
    self.cwa_settings_dialog:onShowKeyboard()
end

-- The relay only ever answers "which of these candidates is the same book",
-- and only for files the deterministic matcher already gave up on. The token
-- here grants nothing except the right to ask it that question -- the actual
-- model credentials (if a remote provider is configured) live on the server,
-- never on the device, which is the whole reason the relay exists rather
-- than the plugin calling a model API directly.
function Bookbridge:editAiSettings()
    self.ai_settings_dialog = MultiInputDialog:new{
        title = _("Match suggestions (AI)"),
        fields = {
            { text = self.ai_relay_url, hint = _("Relay URL, e.g. http://host:8089 (blank = disabled)") },
            { text = self.ai_relay_token, text_type = "password", hint = _("Relay token") },
        },
        buttons = {
            self:phoneButtonRow(),
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(self.ai_settings_dialog)
                    end,
                },
                {
                    text = _("Apply"),
                    callback = function()
                        local fields = self.ai_settings_dialog:getFields()
                        self.ai_relay_url = fields[1] ~= "" and fields[1]:gsub("/*$", "") or nil
                        self.ai_relay_token = fields[2] ~= "" and fields[2] or nil
                        UIManager:close(self.ai_settings_dialog)
                        self:saveAllSettings(_("Saved."))
                    end,
                },
            },
        },
    }
    UIManager:show(self.ai_settings_dialog)
    self.ai_settings_dialog:onShowKeyboard()
end

function Bookbridge:editUpdateSettings()
    self.update_settings_dialog = MultiInputDialog:new{
        title = _("Update source"),
        fields = {
            {
                text = self.update_url,
                hint = _("Base URL serving manifest.json (blank = GitHub releases)"),
            },
        },
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(self.update_settings_dialog)
                    end,
                },
                {
                    text = _("Apply"),
                    callback = function()
                        local fields = self.update_settings_dialog:getFields()
                        self.update_url = Bookbridge.tidyAddress(fields[1])
                        UIManager:close(self.update_settings_dialog)
                        self:saveAllSettings(_("Saved."))
                    end,
                },
            },
        },
    }
    UIManager:show(self.update_settings_dialog)
    self.update_settings_dialog:onShowKeyboard()
end

function Bookbridge:editAnnasSettings()
    self.annas_settings_dialog = MultiInputDialog:new{
        title = _("Anna's Archive settings"),
        description = _("Your member key from annas-archive.gd/account -- type it here, or tap 'Type on your phone' below. The reader talks to Anna's Archive directly; a helper server is only for the advanced option."),
        fields = {
            { text = self.annas_download_key, text_type = "password", hint = _("Member key") },
            { text = self.annas_tld, hint = _("Domain ending, e.g. gd, gl, pk (blank: automatic)") },
            { text = self.annas_url, hint = _("Advanced: annas-archive-api server URL (leave blank)") },
        },
        buttons = {
            self:phoneButtonRow(),
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(self.annas_settings_dialog)
                    end,
                },
                {
                    text = _("Apply"),
                    callback = function()
                        local fields = self.annas_settings_dialog:getFields()
                        self.annas_download_key = fields[1] ~= "" and fields[1]:gsub("%s", "") or nil
                        self.annas_tld = fields[2] ~= "" and fields[2]:lower():gsub("[%s%.]", "") or "gd"
                        self.annas_url = Bookbridge.tidyAddress(fields[3])
                        -- (a changed key or domain: start a fresh sign-in)
                        self.annas_session = nil
                        UIManager:close(self.annas_settings_dialog)
                        self:saveAndVerify("annas")
                    end,
                },
            },
        },
    }
    UIManager:show(self.annas_settings_dialog)
    self.annas_settings_dialog:onShowKeyboard()
end

-- hardcover.app account token, used to log reading status and follow
-- authors. Generate one at hardcover.app -> Account Settings -> API Tokens.
function Bookbridge:editHardcoverSettings()
    self.hardcover_settings_dialog = MultiInputDialog:new{
        title = _("Hardcover settings"),
        fields = {
            {
                description = _("Get a token at hardcover.app/account/api"),
                text = self.hardcover_token,
                text_type = "password",
                hint = _("Hardcover API token"),
            },
            {
                text = self.hardcover_language,
                hint = _("Preferred language for matches, 2-letter code (en, de, fr...) -- blank for any"),
            },
        },
        buttons = {
            self:phoneButtonRow(),
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(self.hardcover_settings_dialog)
                    end,
                },
                {
                    text = _("Apply"),
                    callback = function()
                        local fields = self.hardcover_settings_dialog:getFields()
                        self.hardcover_token = fields[1] ~= "" and fields[1] or nil
                        self.hardcover_language = (fields[2] or ""):lower():gsub("%s", "")
                        UIManager:close(self.hardcover_settings_dialog)
                        self:saveAndVerify("hardcover")
                    end,
                },
            },
        },
    }
    UIManager:show(self.hardcover_settings_dialog)
    self.hardcover_settings_dialog:onShowKeyboard()
end

-- Folder picker for the tap-to-download save location, in place of typing
-- a raw path -- easy to get wrong (confirmed live: typed "/mnt/books",
-- which doesn't exist on this device; the real library folder turned out
-- to be "/mnt/us/books", not the "/mnt/us/documents" this plugin guessed
-- at from what else was sitting there). Browsing and long-pressing the
-- actual folder sidesteps needing to already know its exact path.
function Bookbridge:chooseDownloadDir()
    local PathChooser = require("ui/widget/pathchooser")
    local start_path = self:libraryDir()
    if lfs.attributes(start_path, "mode") ~= "directory" then
        start_path = "/mnt/us"
    end
    -- FileChooser (which PathChooser is built on) hides the "up a level"
    -- row whenever the current path exactly equals KOReader's own global
    -- home_dir *and* "Lock home folder" is on -- confirmed live via
    -- screenshot (only "Long-press here to choose current folder" showed,
    -- no "../" row, "Page 1 of 1") plus settings.reader.lua on this
    -- device: home_dir is /mnt/us/books with lock_home_folder = true,
    -- exactly the folder this was starting in. That's a global KOReader
    -- setting the user has for their own file manager, not something to
    -- silently work around by disabling it -- so instead, start one level
    -- up (the current folder's parent) so the picker never opens exactly
    -- on the locked path in the first place; navigating back down into it
    -- from there works fine, it's only that one exact starting path that
    -- gets the up-row suppressed.
    if G_reader_settings:isTrue("lock_home_folder")
        and start_path == G_reader_settings:readSetting("home_dir")
    then
        start_path = start_path:match("^(.*)/[^/]+$") or "/mnt/us"
    end
    local path_chooser = PathChooser:new{
        title = _("Long-press the folder to use for downloads"),
        path = start_path,
        select_directory = true,
        select_file = false,
        show_files = false,
        onConfirm = function(new_path)
            self.download_dir = new_path:gsub("/*$", "")
            self:saveAllSettings(T(_("Download folder set to %1"), self.download_dir))
        end,
    }
    UIManager:show(path_chooser)
end

-- ===== HTTP / API plumbing =====

-- Pulls just the name=value out of a Set-Cookie header, ignoring
-- attributes like Path/HttpOnly/SameSite/Expires -- we only need the one
-- Flask session cookie, not a general-purpose cookie jar.
local function extractSessionCookie(headers)
    if not headers then return nil end
    for key, value in pairs(headers) do
        if key:lower() == "set-cookie" then
            local pair = value:match("^([^;]+)")
            if pair then return pair end
        end
    end
    return nil
end

-- Everything from here down to doApiRequest() runs inside a forked
-- subprocess (see Bookbridge:apiRequest below) -- plain functions taking
-- explicit arguments rather than methods, since a fork's child memory is a
-- copy: mutating `self.session_cookie` inside the child would never be
-- visible back in the parent. The cookie flows through return values
-- instead, and Bookbridge:apiRequest applies it to `self` once the
-- subprocess has actually returned to the parent.

-- KOReader's JSON library (rapidjson) represents a decoded JSON `null` as
-- a sentinel value that is not a plain nil -- confirmed live: it's what
-- printed as "function: 0x..." in an earlier list-display bug (Lua's
-- default tostring() only produces that exact format for a real function
-- value). That alone was survivable when everything ran in-process, but
-- now that responses have to cross the Trapper subprocess boundary,
-- LuaJIT's string.buffer serializer explicitly refuses to serialize
-- functions/userdata/threads at all -- so ANY response containing a null
-- field (nearly all of them; most BookMetadata fields are optional)
-- silently produced an empty, undecodable response, with no visible
-- error: exactly the "searching does not bring up anything" symptom.
-- Replaced with `false` rather than removed, so array positions/indices
-- are never disturbed, and because every consumer in this file already
-- type-checks fields it cares about (e.g. `type(x) == "number"`) rather
-- than just truthy-checking them, `false` is treated identically to
-- "absent" everywhere that matters.
local function stripJsonNull(value, seen)
    local t = type(value)
    if t == "function" or t == "userdata" or t == "thread" then
        return false
    end
    if t ~= "table" then
        return value
    end
    seen = seen or {}
    if seen[value] then return value end
    seen[value] = true
    for k, v in pairs(value) do
        value[k] = stripJsonNull(v, seen)
    end
    return value
end

-- Low-level request. `body` (if given) is a Lua table, JSON-encoded and
-- sent with Content-Type: application/json. Returns decoded JSON body (or
-- nil), the HTTP status code, the cookie to use from now on (unchanged if
-- the response didn't set a new one), and an error string on a
-- connection-level failure.
-- Plain file, not the logger module -- this runs inside the subprocess
-- (no UI, and no confirmation logger output actually reaches anywhere the
-- user can read without ADB set up), so writing directly to a file both
-- of us can inspect is the only debug channel actually available here.
-- Appends across sessions; rotates at DEBUG_LOG_MAX_BYTES (see below),
-- or clear it by hand from the "View debug log" menu.
-- Bumped by hand on any release tagged in the repo -- there's no build
-- step to derive this from git, so it has to be kept in sync manually
-- (matches the tag pushed via `gh release create`, e.g. this is "0.3.0"
-- for tag "v0.3.0").
local PLUGIN_VERSION = "0.9.11"
local UPDATE_REPO = "TheFactor1/koreader-bookbridge-plugin"

-- This file's own directory on disk, derived from the currently-executing
-- chunk's source rather than hardcoded -- kindle and kindle-pw don't
-- actually install to the same absolute path in every case, and this is
-- also how the self-update code below finds where to write the files it
-- downloads.
local function getPluginDir()
    -- (KOReader's user plugins dir ends in "/", so the source path reads
    -- "plugins//bookbridge.koplugin/main.lua"; one slash is enough)
    local src = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("//+", "/")
    return src:match("^(.*)/[^/]+$") or "."
end



local DEBUG_LOG_PATH = DataStorage:getSettingsDir() .. "/shelfmark-debug.log"
local DEBUG_LOG_PREV_PATH = DEBUG_LOG_PATH .. ".1"
-- One rotation rather than unbounded growth. This file is append-only across
-- every session and nothing ever truncated it except the manual "Clear log"
-- button in showDebugLog, so on a device left running a while it just grows
-- forever -- wasted flash on a Kindle, where flash writes aren't free
-- power-wise either. At the cap the current file becomes .1 (replacing any
-- previous .1) and logging restarts, so the worst case on disk is 2x the cap
-- and the most recent DEBUG_LOG_MAX_BYTES of history is always intact --
-- unlike a plain truncate, which would throw the history away at exactly the
-- moment something interesting had just filled it.
local DEBUG_LOG_MAX_BYTES = 256 * 1024
local function debugLog(msg)
    local ok, f = pcall(io.open, DEBUG_LOG_PATH, "a")
    if not (ok and f) then return end
    f:write(os.date("%Y-%m-%d %H:%M:%S") .. "  " .. tostring(msg) .. "\n")
    -- Size straight off the open handle rather than a separate
    -- lfs.attributes() stat: this runs on all ~76 call sites, some of them
    -- inside forked subprocesses, so it's worth not paying for a second
    -- syscall per line just to find out we're nowhere near the cap.
    local ok_size, size = pcall(f.seek, f, "end")
    f:close()
    if ok_size and size and size > DEBUG_LOG_MAX_BYTES then
        -- pcall'd, and the return value deliberately ignored: a failed
        -- rotation (read-only mount, .1 held open elsewhere) must not take
        -- down whatever real operation was only trying to log a line.
        pcall(os.rename, DEBUG_LOG_PATH, DEBUG_LOG_PREV_PATH)
    end
end

-- Renamed from Shelfmark (September 2026). The updater installs into the
-- folder the plugin runs from, so the first Bookbridge build lands inside
-- the old shelfmark.koplugin folder on every device. From there it copies
-- itself into bookbridge.koplugin, disables the old folder and asks for a
-- restart; the next start, running from the right folder, removes the old
-- one. Settings and log files keep their shelfmark* names on purpose --
-- nothing on the device is migrated by hand.
-- Once per KOReader session. The module loads once, but init -- and so this
-- -- runs for every FileManager and every Reader instance. Before 2026-09-23,
-- choosing "Later" meant the files were copied again and "Restart now?" came
-- back on the very next book open or return to the library.
local rename_prompted = false
function Bookbridge:migratePluginFolder()
    -- self.path is set by PluginLoader; the debug fallback covers a direct load.
    local dir = self.path or (debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/[^/]+$"))
    if not dir then return end
    local parent, folder = dir:match("^(.*)/([^/]+)$")
    if not folder then return end
    local disabled = G_reader_settings:readSetting("plugins_disabled") or {}
    if folder == "bookbridge.koplugin" then
        local old = parent .. "/shelfmark.koplugin"
        if lfs.attributes(old, "mode") == "directory" then
            os.execute("rm -rf '" .. old:gsub("'", "'\\''") .. "'")
            disabled.shelfmark = nil
            G_reader_settings:saveSetting("plugins_disabled", disabled)
            debugLog("[rename] removed the old shelfmark.koplugin folder")
        end
        return
    end
    if rename_prompted then return end
    local new_dir = parent .. "/bookbridge.koplugin"
    lfs.mkdir(new_dir)
    for _, f in ipairs({ "main.lua", "_meta.lua", "manifest.json", "installed-build" }) do
        local src = io.open(dir .. "/" .. f, "rb")
        if src then
            local data = src:read("*a"); src:close()
            local dst = io.open(new_dir .. "/" .. f, "wb")
            if dst then dst:write(data); dst:close() end
        end
    end
    local check = io.open(new_dir .. "/main.lua", "rb")
    if not check then debugLog("[rename] could not write " .. new_dir); return end   -- retried on the next start
    check:close()
    rename_prompted = true
    disabled[folder:gsub("%.koplugin$", "")] = true
    G_reader_settings:saveSetting("plugins_disabled", disabled)
    G_reader_settings:flush()
    debugLog("[rename] copied into " .. new_dir .. "; " .. folder .. " disabled; restart pending")
    UIManager:nextTick(function()
        local ConfirmBox = require("ui/widget/confirmbox")
        UIManager:show(ConfirmBox:new{
            text = _("Shelfmark is now Bookbridge. It has moved into its own folder; the change takes effect when KOReader restarts.\n\nRestart now?"),
            ok_text = _("Restart now"),
            cancel_text = _("Later"),
            ok_callback = function() UIManager:restartKOReader() end,
        })
    end)
end

-- Drops KOReader's own cached metadata/cover row for a book file this
-- plugin just overwrote, so the file browser and bookshelf re-read the
-- new file instead of showing the replaced copy's title/author/cover.
--
-- Confirmed live, the hard way: after a CWA-side metadata edit synced a
-- corrected file down (right title, right authors, description embedded),
-- the bookshelf still showed the OLD title and authors and no
-- description -- the file on disk was correct the whole time, hidden
-- behind coverbrowser's cached row for the previous copy.
-- coverbrowser's cache does record filesize/filemtime, and
-- bookshelf.koplugin's own startup "stale-sweep" purges rows whose
-- file changed underneath them -- which is why restarting KOReader
-- resolved it -- but nothing invalidated the row *during* a running
-- session, so a sync's own replacement stayed invisible until the next
-- restart. This closes that window.
--
-- MUST only be called from the main process: doSyncLibrary runs inside a
-- forked Trapper subprocess, and BookInfoManager opens its own SQLite
-- connection to a WAL database the parent also has open -- hence
-- doSyncLibrary collecting paths and syncLibrary invalidating them after
-- the fork has exited, rather than invalidating inline. Same
-- pcall-and-feature-check idiom bookshelf.koplugin's own stale-sweep
-- uses (lib/bookshelf_stale_sweep.lua), since coverbrowser is a separate
-- plugin that may not be installed at all.
local function invalidateBookInfoCache(path)
    if type(path) ~= "string" or path == "" then return end

    local ok_bim, BIM = pcall(require, "bookinfomanager")
    if ok_bim and BIM and BIM.deleteBookInfo then
        local ok_del, del_err = pcall(function() BIM:deleteBookInfo(path) end)
        if ok_del then
            debugLog("[cache] invalidated cached book info for " .. path)
        else
            debugLog("[cache] failed to invalidate " .. path .. ": " .. tostring(del_err))
        end
    else
        debugLog("[cache] coverbrowser BookInfoManager unavailable, skipping invalidation")
    end

    -- Dropping BIM's row alone refreshes the title/author/description but
    -- NOT the cover: bookshelf.koplugin keeps its own scaled-cover cache
    -- (in memory, mirrored to cache/bookshelf_covers on disk) keyed only
    -- by the file PATH -- which a sync replacing a book in place does not
    -- change. The superseded thumbnail therefore stayed valid-looking
    -- forever, which is why a synced cover change only appeared after a
    -- manual long-press "Refresh metadata". That is precisely the case
    -- ScaledCoverCache:drop() exists for -- its own docs cite "the book's
    -- source bytes changed ... must re-decode from BIM" -- and it clears
    -- the disk layer as well as the resident one.
    local ok_scc, SCC = pcall(require, "lib/bookshelf_scaled_cover_cache")
    if ok_scc and SCC and SCC.drop then
        local ok_drop, drop_err = pcall(function() SCC:drop(path) end)
        if ok_drop then
            debugLog("[cache] dropped scaled cover for " .. path)
        else
            debugLog("[cache] failed to drop scaled cover for " .. path .. ": " .. tostring(drop_err))
        end
    end
end

-- Registry of books this plugin has downloaded, keyed by CWA's uuid --
-- read by a separate homeserver-side script (shelfmark-kindle-sync in
-- homeserver-configs/scripts/) that polls CWA for metadata changes and
-- overwrites the file in place when it finds one, so an edit made in CWA
-- eventually reaches an already-downloaded copy without a manual
-- redownload. This plugin only ever writes to it; the sync script is the
-- only other reader/writer, over SSH, while the Kindle is on the LAN.
-- Same registry file the homeserver-side shelfmark-kindle-sync script
-- reads/writes over SSH -- shapes are compatible (that script only reads
-- entry.path/entry.title and ignores anything else), so both can operate
-- on it: the SSH-based script for the Kindle on its cron schedule, and
-- this in-plugin version (loadSyncRegistry/saveSyncRegistry/syncLibrary
-- below) for any device -- Android included -- where SSH access was
-- never set up at all.
local SYNC_REGISTRY_PATH = DataStorage:getSettingsDir() .. "/shelfmark_synced_books.json"

local function loadSyncRegistry()
    local f = io.open(SYNC_REGISTRY_PATH, "r")
    if not f then return {} end
    local content = f:read("*a")
    f:close()
    if not content or content == "" then return {} end
    local ok, decoded = pcall(JSON.decode, content)
    if ok and type(decoded) == "table" then return decoded end
    return {}
end

-- A book file's whole-download limit. It was 60 s, counted from before the
-- connect: a 50 MB PDF or comic on slow Wi-Fi could never finish, and a retry
-- hit the same wall. A stalled connection is still cut by the 15 s
-- no-data timeout that goes with it.
local BOOK_DOWNLOAD_TOTAL = 900

-- Every state file below is written through this: encoded first, written to
-- a sibling .tmp, then renamed over the old file. Opened with "w" directly,
-- the old contents were gone before the encode ran, so a full disk, a power
-- cut or an encode error left an empty file -- which the loaders read as {}
-- and the next save made permanent (the Hardcover choices, or the sync
-- registry: every tracked book then re-uploads as a duplicate).
local function writeJsonAtomic(path, t)
    local ok, body = pcall(JSON.encode, t)
    if not ok or type(body) ~= "string" then return false end
    -- (a name of this process's own: a forked sync writes these files too,
    -- and two writers sharing one ".tmp" could mix their bytes)
    local pid_ok, pid = pcall(function() return tonumber(require("ffi").C.getpid()) end)
    local tmp = path .. "." .. (pid_ok and pid or 0) .. ".tmp"
    local out = io.open(tmp, "w")
    if not out then return false end
    local wrote = out:write(body)
    out:close()
    if not wrote or not os.rename(tmp, path) then os.remove(tmp); return false end
    return true
end

local function saveSyncRegistry(registry)
    return writeJsonAtomic(SYNC_REGISTRY_PATH, registry)
end

-- Requests this device has submitted and is still waiting to hear back on,
-- keyed by Shelfmark's own numeric request id (as a string -- JSON object
-- keys are always strings, and this round-trips through JSON.encode/decode
-- on every save/load anyway) -> the book title, so the on-device
-- notification can name what's ready without a second API round-trip.
local PENDING_UPLOADS_PATH = DataStorage:getSettingsDir() .. "/shelfmark_pending_uploads.json"

-- Files this device pushed to CWA that have NOT been matched back into the
-- registry yet. CWA's ingest is async, and -- the case that made this
-- necessary -- an epub whose embedded author disagrees with its filename gets
-- indexed under metadata the filename-based matcher can't find (a real
-- "Suzanne Collins - The Hunger Games.epub" whose embedded author was "David
-- Wheeler"). Without this list such a file looks untracked on every sync and
-- is uploaded again and again, one duplicate per run. Keyed by local path: a
-- file we already pushed is never pushed a second time -- it only keeps
-- retrying the match until CWA imports it or its metadata is fixed.
local function loadPendingUploads()
    local f = io.open(PENDING_UPLOADS_PATH, "r")
    if not f then return {} end
    local content = f:read("*a"); f:close()
    if not content or content == "" then return {} end
    local ok, decoded = pcall(JSON.decode, content)
    if ok and type(decoded) == "table" then return decoded end
    return {}
end

local function savePendingUploads(t)
    return writeJsonAtomic(PENDING_UPLOADS_PATH, t)
end

local HARDCOVER_MAP_PATH = DataStorage:getSettingsDir() .. "/shelfmark_hardcover_map.json"
-- Maps a book's KOReader partial-md5 to its Hardcover identity and the user's
-- one-time decision, so a local file is matched to Hardcover exactly once and
-- then synced silently. Keyed by md5 -> { book_id, title, decision } where
-- decision is "sync" (matched -- keep pushing progress) or "skip" (declined --
-- never ask again). partial-md5, not path: a renamed/moved file keeps syncing.
local function loadHardcoverMap()
    local f = io.open(HARDCOVER_MAP_PATH, "r")
    if not f then return {} end
    local c = f:read("*a"); f:close()
    if not c or c == "" then return {} end
    local ok, d = pcall(JSON.decode, c)
    if ok and type(d) == "table" then return d end
    return {}
end
local function saveHardcoverMap(t)
    Bookbridge._hc_menu_map = nil   -- (hardcoverMapForMenu's copy is now old)
    return writeJsonAtomic(HARDCOVER_MAP_PATH, t)
end
-- For the menu's labels only (read-only): each paint of the Hardcover submenu
-- asked for the map three times, a full read and JSON decode of a file that
-- grows with every book opened. One read serves a paint; a save drops it, and
-- so does the next second (a forked sync writes from another process).
function Bookbridge:hardcoverMapForMenu()
    local now = os.time()
    if not Bookbridge._hc_menu_map or now ~= Bookbridge._hc_menu_map_at then
        Bookbridge._hc_menu_map, Bookbridge._hc_menu_map_at = loadHardcoverMap(), now
    end
    return Bookbridge._hc_menu_map
end

local HARDCOVER_PENDING_PATH = DataStorage:getSettingsDir() .. "/shelfmark_hardcover_pending.json"
-- Reading progress captured on close/suspend but not yet pushed. The push runs
-- the network from a calm context (FileManager, or on resume), never during
-- document teardown. md5 -> { title, author, percent, at }.
local function loadHardcoverPending()
    local f = io.open(HARDCOVER_PENDING_PATH, "r")
    if not f then return {} end
    local c = f:read("*a"); f:close()
    if not c or c == "" then return {} end
    local ok, d = pcall(JSON.decode, c)
    if ok and type(d) == "table" then return d end
    return {}
end
local function saveHardcoverPending(t)
    return writeJsonAtomic(HARDCOVER_PENDING_PATH, t)
end

local DOWNLOAD_ISBN_HINTS_PATH = DataStorage:getSettingsDir() .. "/shelfmark_download_isbn_hints.json"
-- Captured once, at Anna's Archive download time (doAnnasFetchIsbn), for a
-- book that hasn't been opened in KOReader yet and so has no
-- partial_md5_checksum to key the Hardcover map by. Keyed by absolute file
-- path instead -- stable from the moment the download completes -- so
-- captureReadingProgress/deriveFileDialogMetadata can pick it up as a
-- fallback identifier the first time the file's own metadata comes up
-- empty. Path -> ISBN-13 string.
local function loadDownloadIsbnHints()
    local f = io.open(DOWNLOAD_ISBN_HINTS_PATH, "r")
    if not f then return {} end
    local c = f:read("*a"); f:close()
    if not c or c == "" then return {} end
    local ok, d = pcall(JSON.decode, c)
    if not ok or type(d) ~= "table" then return {} end
    -- Drop anything that isn't an ISBN string: earlier builds could save a
    -- JSON null here, which decodes to the truthy null sentinel.
    local hints = {}
    for p, isbn in pairs(d) do
        if type(p) == "string" and type(isbn) == "string" and isbn ~= "" then hints[p] = isbn end
    end
    return hints
end
local function saveDownloadIsbnHints(t)
    return writeJsonAtomic(DOWNLOAD_ISBN_HINTS_PATH, t)
end
-- Records one hint, and drops the hints of books that have since been
-- deleted -- nothing else ever removed an entry, so the file only grew
-- (found 2026-09-23). Conservative on purpose: an entry goes only when its
-- FOLDER still exists and the file doesn't, so a folder that is briefly
-- missing (unmounted storage) never wipes hints for books still to be opened.
local function addDownloadIsbnHint(path, isbn13)
    local hints = loadDownloadIsbnHints()
    hints[path] = isbn13
    for p in pairs(hints) do
        if p ~= path then
            local dir = p:match("^(.*)/[^/]+$")
            if dir and lfs.attributes(dir, "mode") == "directory" and not lfs.attributes(p, "mode") then
                hints[p] = nil
            end
        end
    end
    return saveDownloadIsbnHints(hints)
end

local PENDING_NOTIFY_PATH = DataStorage:getSettingsDir() .. "/shelfmark_pending_notify.json"

local function loadPendingNotifyList()
    local f = io.open(PENDING_NOTIFY_PATH, "r")
    if not f then return {} end
    local content = f:read("*a")
    f:close()
    if not content or content == "" then return {} end
    local ok, decoded = pcall(JSON.decode, content)
    if ok and type(decoded) == "table" then return decoded end
    return {}
end

local function savePendingNotifyList(list)
    return writeJsonAtomic(PENDING_NOTIFY_PATH, list)
end

local function registerSyncedBook(uuid, path, title)
    if not uuid or uuid == "" then return end
    local registry = loadSyncRegistry()
    registry[uuid] = { path = path, title = title }
    saveSyncRegistry(registry)
end

-- Minimal SOCKS5 client (CONNECT command, no-auth only) -- for reaching a
-- Shelfmark instance over Tailscale from a device running Tailscale in
-- userspace-networking mode, where the OS has no route to 100.x.x.x
-- addresses at all and only this local proxy can reach tailnet peers.
-- LuaSocket has no built-in SOCKS5 support, but http.request accepts a
-- `create` function that must return a socket-like object; LuaSocket then
-- calls `:connect(host, port)` on it with the real destination itself. This
-- wraps a normal socket.tcp() (already timeout-patched by socketutil, see
-- above) and intercepts just that one call: connect to the proxy instead,
-- speak the SOCKS5 handshake to establish a tunnel to the real destination,
-- then hand the same live connection back for LuaSocket to use normally --
-- every other method (send/receive/close/settimeout/...) just delegates
-- straight through to the real socket.
-- LuaSocket's send() can do a partial write and returns how many bytes
-- actually went out (or nil, err, last_byte_sent on a partial failure) --
-- it's the caller's job to loop until everything is sent. The SOCKS5
-- handshake bytes are short, but not sending this loop is exactly the kind
-- of bug that only shows up against a real socket, never a mock that just
-- assumes a bare send() always succeeds in full.
local function sendAll(sock, data)
    local start = 1
    while start <= #data do
        local sent, err, last = sock:send(data, start)
        if sent then
            start = sent + 1
        elseif last then
            start = last + 1
        else
            return nil, err
        end
    end
    return true
end

local function makeSocks5Socket(proxy_host, proxy_port)
    local real = socket.tcp()
    local wrapper = {}

    function wrapper:connect(dest_host, dest_port)
        local ok, err = real:connect(proxy_host, proxy_port)
        if not ok then return nil, "socks5 proxy unreachable: " .. tostring(err) end

        -- Greeting: version 5, 1 auth method offered, method 0 = no-auth.
        local send_ok, send_err = sendAll(real, "\5\1\0")
        if not send_ok then return nil, "socks5 greeting send failed: " .. tostring(send_err) end
        local greet, greet_err = real:receive(2)
        if not greet or #greet < 2 then
            return nil, "socks5 greeting failed: " .. tostring(greet_err)
        end
        if greet:byte(1) ~= 5 or greet:byte(2) ~= 0 then
            return nil, "socks5 proxy requires auth or is not SOCKS5"
        end

        -- CONNECT request. Tailscale addresses are always numeric IPv4, so
        -- that's the only case that actually needs to work -- the domain
        -- name fallback (atyp 3) exists for defensiveness, not because
        -- this path is expected to see one.
        local a, b, c, d = dest_host:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
        local atyp, addr_bytes
        if a then
            atyp = 1
            addr_bytes = string.char(tonumber(a), tonumber(b), tonumber(c), tonumber(d))
        else
            atyp = 3
            addr_bytes = string.char(#dest_host) .. dest_host
        end
        local port_bytes = string.char(math.floor(dest_port / 256) % 256, dest_port % 256)
        local conn_send_ok, conn_send_err = sendAll(real, string.char(5, 1, 0, atyp) .. addr_bytes .. port_bytes)
        if not conn_send_ok then return nil, "socks5 connect-request send failed: " .. tostring(conn_send_err) end

        -- Reply: version, reply code, reserved, bound-address type (4 bytes
        -- fixed header), then a variable-length bound address to discard.
        local hdr, hdr_err = real:receive(4)
        if not hdr or #hdr < 4 then
            return nil, "socks5 connect reply failed: " .. tostring(hdr_err)
        end
        if hdr:byte(2) ~= 0 then
            return nil, "socks5 connect refused, code " .. tostring(hdr:byte(2))
        end
        local reply_atyp = hdr:byte(4)
        if reply_atyp == 1 then
            real:receive(4 + 2) -- IPv4 + port
        elseif reply_atyp == 4 then
            real:receive(16 + 2) -- IPv6 + port
        elseif reply_atyp == 3 then
            local lenb = real:receive(1)
            if lenb then real:receive(lenb:byte(1) + 2) end
        end

        return 1 -- LuaSocket connect() success convention
    end

    setmetatable(wrapper, {
        __index = function(_, key)
            return function(_, ...) return real[key](real, ...) end
        end,
    })
    return wrapper
end

local function doRawRequest(server_url, cookie, method, path, body, socks5_proxy, block_timeout, total_timeout)
    if not server_url or server_url == "" then
        return nil, nil, cookie, _("Shelfmark server URL isn't set -- check Settings.")
    end

    local headers = { ["Accept"] = "application/json" }
    if cookie then
        headers["Cookie"] = cookie
    end

    local body_json
    if body then
        body_json = JSON.encode(body)
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#body_json)
    end

    local url = server_url .. path
    debugLog("-> " .. method .. " " .. url)

    -- No timeout was ever set before this -- LuaSocket blocks forever by
    -- default, so a stalled connection (of any kind: DNS, TCP connect, a
    -- server that accepts the connection but never responds) had no way
    -- to ever give up, which is the likely cause of it sitting on "Talking
    -- to Shelfmark..." indefinitely. block_timeout bounds a single stalled
    -- read; total_timeout bounds the whole request once data starts
    -- arriving (needs socketutil.table_sink, not plain ltn12.sink.table,
    -- to actually be honored -- see socketutil.lua's own comment on why
    -- block_timeout alone is not enough). 15/45 is the default, right for
    -- login/status/metadata-search calls (every one of those has
    -- consistently finished in 1-10s in real use) -- but /api/releases can
    -- legitimately run far longer than that: Shelfmark's own docs say a
    -- release search that needs a fresh Anna's Archive bot-challenge solve
    -- can take 60-120s on a cold cache, and its own server-side search
    -- budget is 300s specifically to accommodate that. Confirmed live: a
    -- real release search hit exactly this and got cut off by this
    -- 45s default with "Request timed out" -- the server would likely have
    -- answered fine given more room. browseReleases passes a longer
    -- override; everything else keeps the tight default so a genuinely
    -- dead connection on those still fails fast.
    socketutil:set_timeout(block_timeout or 15, total_timeout or 45)
    local sink, sink_table = socketutil.table_sink()

    local request = {
        method = method,
        url = url,
        headers = headers,
        sink = sink,
    }
    if body_json then
        request.source = ltn12.source.string(body_json)
    end
    if socks5_proxy and socks5_proxy ~= "" then
        local proxy_host, proxy_port = socks5_proxy:match("^([^:]+):(%d+)$")
        if proxy_host then
            request.create = function() return makeSocks5Socket(proxy_host, tonumber(proxy_port)) end
        else
            debugLog("<- invalid socks5_proxy setting, ignoring: " .. socks5_proxy)
        end
    end

    local ok, code, resp_headers = pcall(function()
        return socket.skip(1, http.request(request))
    end)
    socketutil:reset_timeout()

    if not ok then
        debugLog("<- connection error: " .. tostring(code))
        return nil, nil, cookie, _("Couldn't reach the Shelfmark server -- are you on your home network?")
    end
    if code == socketutil.TIMEOUT_CODE or code == socketutil.SINK_TIMEOUT_CODE then
        debugLog("<- timed out: " .. tostring(code))
        return nil, nil, cookie, _("Request to Shelfmark timed out.")
    end
    -- LuaSocket reports a failed connection (refused, no route, DNS) as
    -- (nil, "message"), not by raising, so it lands here as a string where
    -- a status number belongs. Nothing was said by the server.
    if type(code) ~= "number" then
        debugLog("<- connection error: " .. tostring(code))
        return nil, nil, cookie, _("Couldn't reach the Shelfmark server -- are you on your home network?")
    end
    debugLog("<- HTTP " .. tostring(code))

    local new_cookie = extractSessionCookie(resp_headers) or cookie

    local content = table.concat(sink_table)
    debugLog("<- body length " .. tostring(#content))
    local decoded
    if content ~= "" then
        local decode_ok, result = pcall(JSON.decode, content)
        if decode_ok then
            decoded = stripJsonNull(result)
        else
            debugLog("<- JSON decode failed: " .. tostring(result))
        end
    end

    return decoded, code, new_cookie
end

-- Returns (true, cookie) on success, or (false, nil, error_string).
local function doLogin(server_url, username, password, socks5_proxy)
    local resp, code, cookie, raw_err = doRawRequest(server_url, nil, "POST", "/api/auth/login", {
        username = username,
        password = password,
    }, socks5_proxy)
    if code == 200 and resp and resp.success ~= false then
        return true, cookie
    end
    -- (not reached at all: say that, not "check your password")
    local err = resp and resp.error or raw_err or _("Login failed -- check your Shelfmark username and password (Bookbridge settings > Connections).")
    -- a refused username/password: Shelfmark's own words, plus where to fix
    -- them. ("Bookbridge settings", not a menu path: another plugin, such as
    -- the Reading Ledger, can open Bookbridge's menu from its own.)
    if code == 401 and resp and resp.error then
        err = tostring(resp.error) .. " " .. _("(Bookbridge settings > Connections)")
    end
    -- The status goes back too: 401 = wrong username/password, 429 = the
    -- account is locked after too many failures. nil = never reached the
    -- server, which says nothing about the credentials.
    return false, nil, err, code
end

-- The full operation: log in first if we don't have a session yet, do the
-- request, retry once on 401 in case the session expired mid-use. Returns
-- (decoded_body, http_code, cookie_to_remember, error_string).
local function doApiRequest(server_url, username, password, cookie, method, path, body, socks5_proxy, block_timeout, total_timeout)
    if not cookie then
        if not username or username == "" then
            return nil, nil, nil, _("No Shelfmark username set -- check Settings.")
        end
        local ok, new_cookie, login_err, login_code = doLogin(server_url, username, password, socks5_proxy)
        if not ok then return nil, nil, nil, login_err, login_code end
        cookie = new_cookie
    end

    local resp, code, new_cookie, err = doRawRequest(server_url, cookie, method, path, body, socks5_proxy, block_timeout, total_timeout)
    if err then return nil, nil, cookie, err end
    cookie = new_cookie

    if code == 401 then
        local ok, relog_cookie, login_err, login_code = doLogin(server_url, username, password, socks5_proxy)
        if not ok then return nil, nil, nil, login_err, login_code end
        cookie = relog_cookie
        resp, code, new_cookie, err = doRawRequest(server_url, cookie, method, path, body, socks5_proxy, block_timeout, total_timeout)
        if err then return nil, nil, cookie, err end
        cookie = new_cookie
    end

    return resp, code, cookie
end

-- CWA (Calibre-Web-Automated) plumbing -- a completely separate server
-- from Shelfmark, with its own plain HTTP Basic Auth (no session cookie),
-- used only so "My requests" can jump straight to a delivered book's OPDS
-- entry and download it. Shelfmark itself has no record of where a
-- delivered file ends up (see the note on Bookbridge:downloadFromCwa), so
-- this is the only way to close that loop from inside this plugin.

-- Per-run request guard for a library sync. CWA locks an account after 3
-- failed logins a minute and answers 429 from then on. Before this, a sync
-- with a wrong password carried on regardless -- one request per tracked book
-- and several per untracked file -- measured at 68 requests in 18 s on
-- 2026-09-23, 63 of them already refused by the lockout. While a run holds a
-- guard, the first 401/403/429 marks it stopped: every later request in that
-- run returns that code without touching the network, and doSyncLibrary ends
-- the run at its next checkpoint. nil outside a run, so no other caller of
-- doCwaRequest is affected.
local cwa_run_guard = nil

-- Returns the raw response body (a string; not JSON) plus the HTTP code.
local function doCwaRequest(cwa_url, username, password, path, socks5_proxy)
    if not cwa_url or cwa_url == "" then
        debugLog("[cwa] no cwa_url configured, aborting")
        return nil, nil, _("Calibre-Web URL isn't set -- add it under Bookbridge settings > Connections.")
    end
    if cwa_run_guard and cwa_run_guard.stopped then
        debugLog("[cwa] -- skipped " .. path .. " (run stopped after HTTP " .. tostring(cwa_run_guard.stopped) .. ")")
        return nil, cwa_run_guard.stopped
    end
    local headers = {}
    if username and username ~= "" then
        headers["Authorization"] = "Basic " .. mime.b64(username .. ":" .. (password or ""))
    end

    local url = cwa_url .. path
    debugLog("[cwa] -> GET " .. url)

    socketutil:set_timeout(15, 45)
    local sink, sink_table = socketutil.table_sink()
    local request = { method = "GET", url = url, headers = headers, sink = sink }
    if socks5_proxy and socks5_proxy ~= "" then
        local proxy_host, proxy_port = socks5_proxy:match("^([^:]+):(%d+)$")
        if proxy_host then
            request.create = function() return makeSocks5Socket(proxy_host, tonumber(proxy_port)) end
        end
    end

    local ok, code = pcall(function()
        return socket.skip(1, http.request(request))
    end)
    socketutil:reset_timeout()

    if not ok then
        debugLog("[cwa] <- connection error: " .. tostring(code))
        return nil, nil, _("Couldn't reach Calibre-Web -- check the Calibre-Web URL in Settings.")
    end
    if code == socketutil.TIMEOUT_CODE or code == socketutil.SINK_TIMEOUT_CODE then
        debugLog("[cwa] <- timed out: " .. tostring(code))
        return nil, nil, _("Request to Calibre-Web timed out.")
    end
    -- (a refused connection, no route or a DNS failure comes back as a
    -- message where the status belongs, not as an error)
    if type(code) ~= "number" then
        debugLog("[cwa] <- connection error: " .. tostring(code))
        return nil, nil, _("Couldn't reach Calibre-Web -- check the Calibre-Web URL in Settings.")
    end
    debugLog("[cwa] <- HTTP " .. tostring(code) .. ", body length " .. tostring(#table.concat(sink_table)))
    if cwa_run_guard and (code == 401 or code == 403 or code == 429) then
        cwa_run_guard.stopped = code
    end
    return table.concat(sink_table), code
end

-- Same idea, but streams straight to a file instead of building the whole
-- response up in memory first -- books can be a lot bigger than any JSON
-- response this plugin otherwise deals with. socketutil.file_sink (used
-- instead of plain ltn12.sink.file) is what makes the total_timeout above
-- actually apply to a slow/stalled download, not just to the JSON-style
-- requests -- see socketutil.lua's own comment on why the plain sink alone
-- can't enforce it.
-- Downloads into a sibling temp file, renamed onto save_path only on full
-- success, and treats any non-200 status as a real failure -- confirmed
-- live, the hard way, that this function previously did neither: it
-- opened save_path directly in truncating write mode before the request
-- even started, and reported "true" (success) after any completed HTTP
-- exchange regardless of status code. A CWA-side metadata edit changed
-- this exact book's title and broke its own file-serving path (still 404
-- afterward, not transient) -- doSyncLibrary's "changed in CWA,
-- re-downloading" step hit that 404, and this function destroyed the
-- reader's existing, perfectly good 1.1MB epub, replacing it with CWA's
-- own ~1.3KB HTML error page, silently reported as a successful sync.
-- Same temp-file-then-rename fix downloadFromAnnasArchive already uses,
-- for the identical reason.
-- KOReader records a book's partial-md5 fingerprint in its sidecar the first
-- time the book is opened and never recomputes it. After a download replaces
-- an already-opened book with CWA's copy, the sidecar kept the OLD file's
-- fingerprint, so Readest (and anything else keyed by it) saw a different
-- book from the one other devices downloaded. Re-stamp it from the new bytes,
-- and carry the Hardcover map/queue entries across so they don't re-match.
-- Skipped for the open document: its in-memory settings would write the old
-- value back on close.
local function refreshBookFingerprint(path)
    local ok_ds, DocSettings = pcall(require, "docsettings")
    if not ok_ds or not DocSettings:hasSidecarFile(path) then return end
    local ok_rui, ReaderUI = pcall(require, "apps/reader/readerui")
    local open_doc = ok_rui and ReaderUI.instance and ReaderUI.instance.document and ReaderUI.instance.document.file
    if open_doc == path then
        debugLog("[cwa] fingerprint: " .. tostring(path) .. " is open; left as is")
        return
    end
    local ok, err = pcall(function()
        local ds = DocSettings:open(path)
        local old = ds:readSetting("partial_md5_checksum")
        local new = require("util").partialMD5(path)
        if not new or new == old then return end
        ds:saveSetting("partial_md5_checksum", new)
        ds:flush()
        if old then
            local map = loadHardcoverMap()
            if map[old] and not map[new] then map[new] = map[old]; map[old] = nil; saveHardcoverMap(map) end
            local pend = loadHardcoverPending()
            if pend[old] and not pend[new] then pend[new] = pend[old]; pend[old] = nil; saveHardcoverPending(pend) end
        end
        debugLog("[cwa] fingerprint: " .. tostring(path) .. " " .. tostring(old) .. " -> " .. tostring(new))
    end)
    if not ok then debugLog("[cwa] fingerprint update failed for " .. tostring(path) .. ": " .. tostring(err)) end
end

local function doCwaFileDownload(cwa_url, username, password, path, socks5_proxy, save_path)
    if not cwa_url or cwa_url == "" then
        debugLog("[cwa] no cwa_url configured, aborting download")
        return nil, nil, _("Calibre-Web URL isn't set -- add it under Bookbridge settings > Connections.")
    end
    local headers = {}
    if username and username ~= "" then
        headers["Authorization"] = "Basic " .. mime.b64(username .. ":" .. (password or ""))
    end

    local temp_path = save_path .. ".downloading"
    local file, ferr = io.open(temp_path, "wb")
    if not file then
        debugLog("[cwa] couldn't open " .. tostring(temp_path) .. " for writing: " .. tostring(ferr))
        return nil, nil, _("Couldn't open file for writing: ") .. tostring(ferr)
    end

    local url = cwa_url .. path
    debugLog("[cwa] -> GET " .. url .. " (downloading to " .. tostring(temp_path) .. ")")

    -- 15 s without a byte still ends it; the whole file gets BOOK_DOWNLOAD_TOTAL.
    socketutil:set_timeout(15, BOOK_DOWNLOAD_TOTAL)
    local sink = socketutil.file_sink(file)
    local request = { method = "GET", url = url, headers = headers, sink = sink }
    if socks5_proxy and socks5_proxy ~= "" then
        local proxy_host, proxy_port = socks5_proxy:match("^([^:]+):(%d+)$")
        if proxy_host then
            request.create = function() return makeSocks5Socket(proxy_host, tonumber(proxy_port)) end
        end
    end

    local ok, code = pcall(function()
        return socket.skip(1, http.request(request))
    end)
    socketutil:reset_timeout()

    if not ok then
        debugLog("[cwa] <- connection error: " .. tostring(code))
        os.remove(temp_path)
        return nil, nil, _("Couldn't reach Calibre-Web -- check the Calibre-Web URL in Settings.")
    end
    if code == socketutil.TIMEOUT_CODE or code == socketutil.SINK_TIMEOUT_CODE then
        debugLog("[cwa] <- timed out: " .. tostring(code))
        os.remove(temp_path)
        return nil, nil, _("Download from Calibre-Web timed out.")
    end
    if type(code) ~= "number" or code >= 400 then
        debugLog("[cwa] <- HTTP " .. tostring(code) .. ", discarded -- left any existing file at "
            .. tostring(save_path) .. " untouched")
        os.remove(temp_path)
        return nil, code, T(_("Download from Calibre-Web failed (HTTP %1)."), tostring(code))
    end

    local replaced = lfs.attributes(save_path, "mode") == "file"
    if not os.rename(temp_path, save_path) then
        debugLog("[cwa] <- HTTP " .. tostring(code) .. " but couldn't move " .. temp_path .. " into place")
        os.remove(temp_path)
        return nil, code, _("Download succeeded but couldn't be saved.")
    end
    debugLog("[cwa] <- HTTP " .. tostring(code) .. " saved to " .. tostring(save_path))
    if replaced then refreshBookFingerprint(save_path) end
    return true, code
end

-- ===== Anna's Archive (via the annas-archive-api companion service) =====
--
-- A separate, self-hosted service (github.com/bitesized/annas-archive-api)
-- -- not part of Shelfmark itself. Every request is authenticated with an
-- Anna's Archive account secret key (never stored here, always passed
-- per-request via the Authorization header), which Anna's Archive
-- apparently doesn't challenge the way it challenges anonymous requests.
-- ===== AA begin: Anna's Archive, straight from the reader =====
-- With only a member key, no helper server: sign in (POST /account/ with
-- the key -> the aa_* cookies), fetch the search page as that member and
-- read the results out of its HTML, ask /dyn/api/fast_download.json for
-- the file's link. Anna's Archive runs the same site on several domains
-- (annas-archive.gd, .gl, .pk ...); each fronts a bot check (DDoS-Guard)
-- that a plain client can't pass, and whether a signed-in member gets
-- through differs per domain and per day -- so a challenge is treated like
-- a dead domain: the next one is tried, and the one that works is kept.
-- The list of domains ships here and is topped up from this repository
-- (mirrors.json), so a seized domain is replaced without a release.
--
-- Written from the site's behaviour (annas-archive-api was the reference
-- for what to ask; no code from it -- it carries no license). KOReader's
-- https never follows redirects itself and allows no custom socket, so
-- redirects are followed by hand and the Tailscale proxy isn't involved
-- (public hosts bypass it anyway, see proxyForUrl).
local AA = {}
AA.TLDS = { "gd", "gl", "pk" }
AA.UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"
AA.SESSION_TTL = 6 * 3600
AA.MIRRORS_TTL = 24 * 3600
AA.MAX_REDIRECTS = 5
AA.MIRROR_LIST_URL = "https://raw.githubusercontent.com/TheFactor1/koreader-bookbridge-plugin/main/mirrors.json"
AA.KEY_REJECTED = "Anna's Archive rejected the download key -- check it in Settings."

function AA.tld(tld)
    tld = type(tld) == "string" and tld:lower():gsub("^%.+", ""):gsub("%s", "") or ""
    if not tld:match("^%l%l+$") then tld = "gd" end
    return tld
end

function AA.base(tld)
    return "https://annas-archive." .. AA.tld(tld)
end

-- One HTTPS request. o: cookie, form (table), accept, block, total.
-- -> body, code, headers | nil, code, headers, err, err_code
function AA.request(method, url, o)
    o = o or {}
    local headers = { ["User-Agent"] = AA.UA, ["Accept-Language"] = "en-US,en;q=0.9" }
    if o.accept then headers["Accept"] = o.accept end
    if o.cookie then headers["Cookie"] = o.cookie end
    local source
    if o.form then
        local parts = {}
        for k, v in pairs(o.form) do parts[#parts + 1] = socketurl.escape(k) .. "=" .. socketurl.escape(v) end
        local body = table.concat(parts, "&")
        headers["Content-Type"] = "application/x-www-form-urlencoded"
        headers["Content-Length"] = tostring(#body)
        source = ltn12.source.string(body)
    end
    socketutil:set_timeout(o.block or 15, o.total or 40)
    local sink, chunks = socketutil.table_sink()
    local request = { method = method, url = url, headers = headers, sink = sink, source = source, redirect = false }
    local requester = Bookbridge.verifiedTls(request) or https
    local ok, code, rheaders = pcall(function() return socket.skip(1, requester.request(request)) end)
    socketutil:reset_timeout()
    if not ok then
        debugLog("[annas] connection error: " .. tostring(code))
        return nil, nil, nil, T(_("Couldn't reach Anna's Archive: %1"), tostring(code)), "MIRROR_DOWN"
    end
    if type(code) ~= "number" then
        debugLog("[annas] no answer: " .. tostring(code))
        return nil, nil, nil, T(_("Couldn't reach Anna's Archive (%1)."), tostring(code)), "MIRROR_DOWN"
    end
    return table.concat(chunks), code, rheaders or {}
end

-- The bot check: a 403 from DDoS-Guard, or a redirect to a ?check=1 page.
function AA.isChallenge(code, headers)
    headers = headers or {}
    if code == 403 and tostring(headers.server or headers.Server or ""):lower():find("ddos%-guard") then return true end
    if code and code >= 300 and code < 400 and tostring(headers.location or headers.Location or ""):find("[?&]check=1") then return true end
    return false
end

-- The real site writes its name with a curly apostrophe; a parked domain
-- answering 200 with somebody else's page has neither.
function AA.looksLikeAnnas(body)
    if type(body) ~= "string" then return false end
    return body:find("Anna\226\128\153s Archive", 1, true) ~= nil or body:find("Anna's Archive", 1, true) ~= nil
end

-- GET with redirects followed by hand (a challenge is reported, never
-- followed). -> body, code, headers | nil, code, headers, err, err_code
function AA.fetch(url, cookie, o)
    o = o or {}
    local current = url
    local home = url:match("^https?://([^/]+)")
    for _hop = 0, AA.MAX_REDIRECTS do
        -- (the session cookie goes to the domain it was issued for only;
        -- a redirect to a file host doesn't get it)
        local same_host = current:match("^https?://([^/]+)") == home
        local body, code, headers, err, err_code = AA.request("GET", current, { cookie = same_host and cookie or nil, accept = o.accept, block = o.block, total = o.total })
        if not body then return nil, code, headers, err, err_code end
        if AA.isChallenge(code, headers) then
            return nil, 401, headers, _("This Anna's Archive domain is behind a bot check right now."), "CHALLENGE"
        end
        local location = headers.location or headers.Location
        if code >= 300 and code < 400 and location then
            current = socketurl.absolute(current, location)
        else
            return body, code, headers
        end
    end
    return nil, nil, nil, _("Too many redirects from Anna's Archive."), "MIRROR_DOWN"
end

-- The session cookies out of a Set-Cookie header. LuaSocket joins several
-- Set-Cookie headers with commas, so split only before a "name=" (a comma
-- inside an Expires date stays put); keep the aa_* ones.
function AA.parseSetCookies(headers)
    local raw = headers and (headers["set-cookie"] or headers["Set-Cookie"])
    if type(raw) ~= "string" then return nil end
    local out = {}
    for part in (raw:gsub(",%s*([%w_%-]+=)", "\n%1") .. "\n"):gmatch("([^\n]*)\n") do
        local nv = part:match("^%s*(aa_[%w_]+=[^;]*)")
        if nv then out[#out + 1] = nv end
    end
    return #out > 0 and table.concat(out, "; ") or nil
end

-- -> cookie | nil, code, err, err_code ("MIRROR_DOWN", "CHALLENGE", "KEY")
function AA.login(base, key)
    debugLog("[annas] -> POST " .. base .. "/account/")
    local body, code, headers, err, err_code = AA.request("POST", base .. "/account/", { form = { key = key }, block = 15, total = 40 })
    if not body then return nil, code, err, err_code end
    if AA.isChallenge(code, headers) then
        return nil, 401, _("This Anna's Archive domain is behind a bot check right now."), "CHALLENGE"
    end
    local cookie = AA.parseSetCookies(headers)
    if cookie then
        debugLog("[annas] <- signed in (" .. tostring(code) .. ")")
        return cookie
    end
    if not AA.looksLikeAnnas(body) then
        return nil, code, _("This doesn't look like Anna's Archive -- the domain may be down."), "MIRROR_DOWN"
    end
    return nil, 401, _(AA.KEY_REJECTED), "KEY"
end

-- A signed-in session, reused for six hours. sess = {cookie, at, tld}.
-- -> cookie, sess | nil, code, err, err_code
function AA.session(tld, key, sess, force)
    tld = AA.tld(tld)
    if not force and type(sess) == "table" and sess.cookie and sess.tld == tld
            and type(sess.at) == "number" and os.time() - sess.at < AA.SESSION_TTL then
        return sess.cookie, sess
    end
    local cookie, code, err, err_code = AA.login(AA.base(tld), key)
    if not cookie then return nil, code, err, err_code end
    return cookie, { cookie = cookie, at = os.time(), tld = tld }
end

function AA.decodeEntities(s)
    if type(s) ~= "string" then return s end
    s = s:gsub("&#(%d+);", function(n)
        n = tonumber(n)
        if not n or n > 0x10FFFF then return "" end
        -- (UTF-8 by hand: KOReader's util.unicodeCodepointToUtf8 exists, but
        -- this block stays self-contained for the tests)
        if n < 0x80 then return string.char(n) end
        if n < 0x800 then return string.char(0xC0 + math.floor(n / 0x40), 0x80 + n % 0x40) end
        if n < 0x10000 then return string.char(0xE0 + math.floor(n / 0x1000), 0x80 + math.floor(n / 0x40) % 0x40, 0x80 + n % 0x40) end
        return string.char(0xF0 + math.floor(n / 0x40000), 0x80 + math.floor(n / 0x1000) % 0x40, 0x80 + math.floor(n / 0x40) % 0x40, 0x80 + n % 0x40)
    end)
    s = s:gsub("&#[xX](%x+);", function(h) return AA.decodeEntities("&#" .. tonumber(h, 16) .. ";") end)
    s = s:gsub("&quot;", '"'):gsub("&#39;", "'"):gsub("&apos;", "'"):gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&nbsp;", " "):gsub("&amp;", "&")
    return s
end

function AA.stripTags(s)
    return (tostring(s or ""):gsub("<script.-</script>", " "):gsub("<[^>]->", " "))
end

function AA.clean(s)
    return (AA.decodeEntities(AA.stripTags(s)):gsub("\194\160", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- The metadata line: "English [en] · MOBI · 1.8MB · 1818 · 📕 Book (fiction) · 🚀/lgli/zlib"
-- Segments are told apart by shape, not position (any of them can be
-- missing).
function AA.parseMeta(text)
    local out = { format = nil, language = nil, size = nil, year = nil, content_type = nil }
    for seg in (text .. "\194\183"):gmatch("(.-)\194\183") do
        seg = seg:gsub("^%s+", ""):gsub("%s+$", "")
        if seg ~= "" then
            local low = seg:lower()
            if not out.language and seg:match("%[%l%l%l?[-%w]*%]") then
                out.language = seg
            elseif not out.size and low:match("^[%d%.,]+%s?[kmg]?b$") then
                out.size = seg
            elseif not out.year and seg:match("^1[5-9]%d%d$") or (not out.year and seg:match("^20%d%d$")) then
                out.year = seg
            elseif not out.format and #low <= 6 and low:match("^%a[%w%-]*$") and not seg:find("[", 1, true) then
                out.format = low
            elseif not out.content_type and seg:find("\240[\128-\191][\128-\191][\128-\191]") and not seg:find("/", 1, true) then
                out.content_type = (seg:gsub("\240[\128-\191][\128-\191][\128-\191]", "")):gsub("^%s+", ""):gsub("%s+$", "")
            end
        end
    end
    return out
end

-- The results on a search page: one card per book, found by its title
-- link (href="/md5/<32 hex>" with class js-vim-focus); the card is the
-- stretch from the previous card marker. Everything is matched inside that
-- slice with string.find and init positions (a page is 300-600 KB).
function AA.parseSearch(html, base)
    local results = {}
    if type(html) ~= "string" then return results end
    base = (base or ""):gsub("/+$", "")
    local pos = 1
    while true do
        local s, e, md5, cls = html:find('<a href="/md5/(%x+)" class="([^"]*)"', pos)
        if not s then break end
        pos = e + 1
        if #md5 == 32 and cls:find("js-vim-focus", 1, true) then
            local title_end = html:find("</a>", e, true) or e
            local title = AA.clean(html:sub(e + 2, title_end - 1))
            -- the card: back to the nearest card marker, forward to the next title link
            local card_start = 1
            local p = 1
            while true do
                local q = html:find('pt-3 pb-3', p, true)
                if not q or q > s then break end
                card_start = q; p = q + 1
            end
            local next_title = html:find('class="[^"]*js%-vim%-focus', e) or #html
            local card = html:sub(card_start, next_title)
            local author = card:match('icon%-%[mdi%-%-user%-edit%][^>]*></span>%s*(.-)</a>')
            local cover = card:match('list_cover_aarecord_id__[^>]*>%s*<img[^>]-src="([^"]+)"')
            if cover and not cover:match("^https?://") then cover = base .. "/" .. cover:gsub("^/", "") end
            local meta_html = card:match('font%-semibold text%-sm leading%-%[1%.2%][^"]*">(.-)</div>')
            if not meta_html then
                for div in card:gmatch("<div[^>]*>(.-)</div>") do
                    if div:find("\194\183", 1, true) and (div:find("\240\159\147", 1, true) or div:find("MB", 1, true) or div:find("KB", 1, true)) then meta_html = div end
                end
            end
            local meta_text = ""
            if meta_html then
                local cut = meta_html:find("<a ", 1, true)
                meta_text = AA.clean(cut and meta_html:sub(1, cut - 1) or meta_html)
            end
            local meta = AA.parseMeta(meta_text)
            results[#results + 1] = {
                title = title, author = author and AA.clean(author) or "",
                format = meta.format, downloads = false,
                cover_url = cover, url = base .. "/md5/" .. md5, md5 = md5,
                size = meta.size, year = meta.year, language = meta.language, content_type = meta.content_type,
                meta_line = meta_text ~= "" and meta_text or nil,
            }
        end
    end
    return results
end

-- One search on one domain, signed in. opts.probe: one result (the key
-- check). -> results, 200, nil, nil, sess | nil, code, err, err_code, sess
function AA.searchOn(tld, key, query, sess, opts)
    opts = opts or {}
    tld = AA.tld(tld)
    local base = AA.base(tld)
    local cookie, s2, err, err_code = AA.session(tld, key, sess)
    if not cookie then return nil, s2, err, err_code, sess end
    sess = s2
    local url = base .. "/search?q=" .. socketurl.escape(query)
    debugLog("[annas] -> GET " .. url)
    local body, code, _headers, ferr, fcode = AA.fetch(url, cookie, { block = opts.probe and 10 or 15, total = opts.probe and 30 or 45 })
    if fcode == "CHALLENGE" and not opts.no_retry then
        -- a stale session looks exactly like being signed out: once more
        -- with a fresh sign-in
        cookie, s2, err, err_code = AA.session(tld, key, nil, true)
        if not cookie then return nil, s2, err, err_code, sess end
        sess = s2
        body, code, _headers, ferr, fcode = AA.fetch(url, cookie, { block = 15, total = 45 })
    end
    if not body then return nil, code, ferr, fcode, sess end
    if code ~= 200 then return nil, code, T(_("Anna's Archive answered HTTP %1."), tostring(code)), "MIRROR_DOWN", sess end
    local results = AA.parseSearch(body, base)
    if #results == 0 then
        if not AA.looksLikeAnnas(body) then
            return nil, code, _("This doesn't look like Anna's Archive -- the domain may be down."), "MIRROR_DOWN", sess
        end
        if body:find("/md5/", 1, true) then
            return nil, code, _("Anna's Archive changed its page layout; Bookbridge needs an update to read it."), "LAYOUT", sess
        end
    end
    local limit = opts.probe and 1 or 20
    while #results > limit do results[#results] = nil end
    debugLog("[annas] <- " .. #results .. " result(s) from annas-archive." .. tld)
    return results, 200, nil, nil, sess
end

-- The domains to try: the built-ins plus the list fetched from this
-- repository (cached a day), the current one first.
function AA.candidates(tld, mirrors)
    local seen, out = {}, {}
    local function add(t) t = AA.tld(t); if not seen[t] then seen[t] = true; out[#out + 1] = t end end
    add(tld)
    if type(mirrors) == "table" and type(mirrors.tlds) == "table" then
        for _unused, t in ipairs(mirrors.tlds) do if type(t) == "string" then add(t) end end
    end
    for _unused, t in ipairs(AA.TLDS) do add(t) end
    return out
end

function AA.remoteTlds()
    local body, code = AA.request("GET", AA.MIRROR_LIST_URL, { block = 10, total = 20 })
    if not body or code ~= 200 then return nil end
    local ok, d = pcall(JSON.decode, body)
    if not ok or type(d) ~= "table" or type(d.tlds) ~= "table" then return nil end
    local tlds = {}
    for _unused, t in ipairs(d.tlds) do if type(t) == "string" and t:match("^%l%l+$") then tlds[#tlds + 1] = t end end
    return #tlds > 0 and tlds or nil
end

-- Search across the domains: the current one, then the others when it is
-- down or behind a bot check. extra = {session, tld, switched, mirrors}.
-- -> results, 200, nil, nil, extra | nil, code, err, err_code, extra
-- The cached domain list, refetched from the repo once a day. A failed
-- fetch is remembered too (as a list stamped 15 minutes short of expiry),
-- so an offline mirrors.json doesn't cost every search an extra request.
AA.MIRRORS_RETRY = 15 * 60
function AA.mirrorList(mirrors, force)
    if not force and type(mirrors) == "table" and type(mirrors.at) == "number" and os.time() - mirrors.at <= AA.MIRRORS_TTL then
        return mirrors
    end
    local remote = AA.remoteTlds()
    local known = type(mirrors) == "table" and mirrors.tlds or nil
    return {
        tlds = remote or known or AA.TLDS,
        at = remote and os.time() or (os.time() - AA.MIRRORS_TTL + AA.MIRRORS_RETRY),
    }
end

function AA.search(tld, key, query, sess, mirrors, opts)
    opts = opts or {}
    mirrors = AA.mirrorList(mirrors)
    local start = AA.tld(tld)
    local last_code, last_err, last_err_code, saw_challenge
    for _unused, t in ipairs(AA.candidates(start, mirrors)) do
        local results, code, err, err_code, s2 = AA.searchOn(t, key, query, sess, opts)
        sess = s2 or sess
        if results then
            return results, 200, nil, nil, { session = sess, tld = t, switched = t ~= start, mirrors = mirrors }
        end
        last_code, last_err, last_err_code = code, err, err_code
        if err_code == "CHALLENGE" then saw_challenge = { code = code, err = err } end
        if err_code == "KEY" or err_code == "LAYOUT" then
            -- (a bad key or a changed page won't get better on another domain)
            return nil, code, err, err_code, { session = sess, tld = t, switched = false, mirrors = mirrors }
        end
        debugLog("[annas] annas-archive." .. t .. ": " .. tostring(err_code) .. " -- trying the next domain")
    end
    -- (a domain that answered with a bot check means the site is up and
    -- blocking -- worth saying over "unreachable")
    if saw_challenge then
        return nil, saw_challenge.code, saw_challenge.err, "CHALLENGE", { session = sess, tld = start, switched = false, mirrors = mirrors }
    end
    return nil, last_code, last_err, "MIRROR_DOWN", { session = sess, tld = start, switched = false, mirrors = mirrors }
end

-- Which domain answers (the current one checked first). The same shape
-- the helper's /api/mirror-refresh had: {previousTld, activeTld, switched, allDead}.
function AA.refreshMirror(tld, key, mirrors)
    local start = AA.tld(tld)
    mirrors = AA.mirrorList(mirrors, true)   -- (a hunt for a live domain always asks for the fresh list)
    for _unused, t in ipairs(AA.candidates(start, mirrors)) do
        local body, code, headers = AA.request("GET", AA.base(t) .. "/", { block = 10, total = 20 })
        local alive = body ~= nil and (AA.isChallenge(code, headers) or (code >= 300 and code < 400) or (code == 200 and AA.looksLikeAnnas(body)))
        if alive then
            return { previousTld = start, activeTld = t, switched = t ~= start, allDead = false, mirrors = mirrors }
        end
    end
    return { previousTld = start, activeTld = start, switched = false, allDead = true, mirrors = mirrors }
end

-- The file's link for a member: /dyn/api/fast_download.json.
-- -> url | nil, code, err
function AA.fastDownload(tld, key, md5)
    local url = AA.base(tld) .. "/dyn/api/fast_download.json?md5=" .. socketurl.escape(md5) .. "&key=" .. socketurl.escape(key or "")
    debugLog("[annas] -> GET " .. AA.base(tld) .. "/dyn/api/fast_download.json?md5=" .. md5)
    local body, code, headers, err, err_code = AA.fetch(url, nil, { block = 15, total = 40 })
    if not body then return nil, code, err, err_code end
    local ok, d = pcall(JSON.decode, body)
    if not ok or type(d) ~= "table" then return nil, code, _("Unreadable answer from Anna's Archive for the download link.") end
    d = stripJsonNull(d)
    if type(d.download_url) == "string" and d.download_url ~= "" then
        return d.download_url, code
    end
    local msg = type(d.error) == "string" and d.error or _("No download link in Anna's Archive's answer.")
    local info = type(d.account_fast_download_info) == "table" and d.account_fast_download_info or nil
    if info and info.downloads_left ~= nil then
        msg = msg .. " " .. T(_("(%1 fast downloads left today)"), tostring(info.downloads_left))
    end
    return nil, code, msg
end

-- Best-effort ISBN-13 off the book's own page. -> isbn13 | nil ; sess
function AA.fetchIsbn(tld, key, md5, sess)
    local cookie, s2 = AA.session(tld, key, sess)
    if not cookie then return nil, sess end
    local body = AA.fetch(AA.base(tld) .. "/md5/" .. md5, cookie, { block = 10, total = 30 })
    if not body then return nil, s2 end
    local text = AA.stripTags(body)
    local isbn = text:match("%f[%d](97[89]%d%d%d%d%d%d%d%d%d%d)%f[%D]")
    return isbn, s2
end
-- ===== AA end =====

-- Confirmed live: Shelfmark's own built-in direct_download integration
-- needs a real headless-Chrome DDoS-guard solve on every single search
-- (10-15s minimum, 60-120s+ on a cold cache per Shelfmark's own docs, and
-- it got rate-limited by Anna's Archive during testing the same day this
-- was found -- the actual cause of a real "Shelfmark request timeout"
-- report) -- this path instead completed in 3-6s across every test.
--
-- Reached over the same Tailscale SOCKS5 proxy as Shelfmark/CWA (it's a
-- Tailscale-only internal service, same constraint as those); the actual
-- book/cover files that come out of it are Anna's Archive's own public
-- mirror URLs, reached directly over the device's normal connection with
-- no proxy involved at all -- same as how CWA-delivered files already
-- work.

local function doAnnasSearch(annas_url, download_key, tld, query, socks5_proxy, opts)
    if not annas_url or annas_url == "" then
        -- no helper server: straight to Anna's Archive with the key (AA)
        if not download_key or download_key == "" then
            return nil, nil, _("Add your Anna's Archive key in Settings > Connections > Anna's Archive.")
        end
        return AA.search(tld, download_key, query, opts and opts.session, opts and opts.mirrors, opts)
    end
    -- opts.probe: the key check -- one result, no live download counts.
    local probe = opts and opts.probe
    local url = annas_url .. "/api/search?query=" .. socketurl.escape(query)
        .. "&limit=" .. (probe and "1&downloads=false" or "20") .. "&tld=" .. socketurl.escape(tld or "")
    local headers = {}
    if download_key and download_key ~= "" then
        headers["authorization"] = "Bearer " .. download_key
    end
    debugLog("[annas] -> GET " .. url)

    -- The service answers all at once, after it has searched Anna's Archive
    -- and looked up each result's download count: ~10.5 s for 20 results on
    -- a slow day (2026-10-02), so a 10 s silence limit gave up just before
    -- the answer arrived. The key check (probe) is one result, no counts.
    if probe then
        socketutil:set_timeout(10, 30)
    else
        socketutil:set_timeout(30, 45)
    end
    local sink, sink_table = socketutil.table_sink()
    local request = { method = "GET", url = url, headers = headers, sink = sink }
    if socks5_proxy and socks5_proxy ~= "" then
        local proxy_host, proxy_port = socks5_proxy:match("^([^:]+):(%d+)$")
        if proxy_host then
            request.create = function() return makeSocks5Socket(proxy_host, tonumber(proxy_port)) end
        end
    end

    local ok, code = pcall(function()
        return socket.skip(1, http.request(request))
    end)
    socketutil:reset_timeout()

    if not ok then
        debugLog("[annas] <- connection error: " .. tostring(code))
        return nil, nil, _("Couldn't reach the Anna's Archive service.")
    end
    if code == socketutil.TIMEOUT_CODE or code == socketutil.SINK_TIMEOUT_CODE then
        debugLog("[annas] <- timed out: " .. tostring(code))
        return nil, nil, _("Anna's Archive search timed out.")
    end
    if type(code) ~= "number" then   -- (refused, no route, DNS: a message, not a status)
        debugLog("[annas] <- connection error: " .. tostring(code))
        return nil, nil, _("Couldn't reach the Anna's Archive service.")
    end
    local body = table.concat(sink_table)
    debugLog("[annas] <- HTTP " .. tostring(code) .. ", body length " .. tostring(#body))
    if code ~= 200 then
        -- The backend's error code (e.g. "MIRROR_DOWN") rides in the JSON
        -- body, not the HTTP status -- previously discarded here, which is
        -- why a dead mirror looked identical to any other failure.
        local d_ok, d = pcall(JSON.decode, body)
        local err_code = d_ok and d and d.code or nil
        local err_msg = (d_ok and d and d.error) or T(_("Anna's Archive search failed (HTTP %1)."), tostring(code))
        return nil, code, err_msg, err_code
    end
    local decode_ok, decoded = pcall(JSON.decode, body)
    if not decode_ok or not decoded or not decoded.results then
        return nil, code, _("Anna's Archive returned an unreadable response.")
    end
    -- stripJsonNull, not the raw decoded table -- see its own note above:
    -- rapidjson's null sentinel is a function value, and LuaJIT's
    -- string.buffer serializer refuses to cross a Trapper subprocess
    -- boundary with any function/userdata/thread in the payload. Confirmed
    -- live, the hard way: real search results (title/author/format/md5
    -- all present, 20 of them, JSON-decodes and #'s correctly when tested
    -- directly on-device) still came back as a flat nil on the parent
    -- side, no error, nothing logged past this point -- exactly this
    -- same "searching does not bring up anything" symptom the doRawRequest
    -- version of this fix already documents. Some AA result almost
    -- certainly had a null author/cover_url/downloads field.
    return stripJsonNull(decoded.results), code
end

-- Called only when a search just failed with err_code "MIRROR_DOWN" (see
-- Bookbridge:annasSearch's caller) -- never on a timer. Asks the backend to
-- check whether its configured Anna's Archive mirror is actually still
-- Anna's Archive and, if not, switch to another known-alive one.
local function doAnnasMirrorRefresh(annas_url, socks5_proxy, opts)
    if not annas_url or annas_url == "" then
        return AA.refreshMirror(opts and opts.tld, opts and opts.key, opts and opts.mirrors), 200
    end
    local url = annas_url .. "/api/mirror-refresh"
    debugLog("[annas] -> GET " .. url)

    socketutil:set_timeout(10, 30)
    local sink, sink_table = socketutil.table_sink()
    local request = { method = "GET", url = url, sink = sink }
    if socks5_proxy and socks5_proxy ~= "" then
        local proxy_host, proxy_port = socks5_proxy:match("^([^:]+):(%d+)$")
        if proxy_host then
            request.create = function() return makeSocks5Socket(proxy_host, tonumber(proxy_port)) end
        end
    end

    local ok, code = pcall(function()
        return socket.skip(1, http.request(request))
    end)
    socketutil:reset_timeout()

    if not ok or type(code) ~= "number" then   -- (refused, no route, DNS, timeout: a message, not a status)
        debugLog("[annas] <- connection error: " .. tostring(code))
        return nil, nil, _("Couldn't reach the Anna's Archive service.")
    end
    local body = table.concat(sink_table)
    debugLog("[annas] <- HTTP " .. tostring(code) .. ", body length " .. tostring(#body))
    if code ~= 200 then
        return nil, code, T(_("Checking for a working mirror failed (HTTP %1)."), tostring(code))
    end
    local decode_ok, decoded = pcall(JSON.decode, body)
    if not decode_ok or not decoded then
        return nil, code, _("Anna's Archive returned an unreadable response.")
    end
    return decoded, code
end

local function doAnnasFetchDownloadUrl(annas_url, download_key, tld, md5, socks5_proxy)
    if not annas_url or annas_url == "" then
        if not download_key or download_key == "" then return nil, nil, _("Add your Anna's Archive key in Settings.") end
        return AA.fastDownload(tld, download_key, md5)
    end
    local url = annas_url .. "/api/download?md5=" .. socketurl.escape(md5)
        .. "&tld=" .. socketurl.escape(tld or "")
    local headers = { ["authorization"] = "Bearer " .. (download_key or "") }
    debugLog("[annas] -> GET " .. url)

    socketutil:set_timeout(10, 30)
    local sink, sink_table = socketutil.table_sink()
    local request = { method = "GET", url = url, headers = headers, sink = sink }
    if socks5_proxy and socks5_proxy ~= "" then
        local proxy_host, proxy_port = socks5_proxy:match("^([^:]+):(%d+)$")
        if proxy_host then
            request.create = function() return makeSocks5Socket(proxy_host, tonumber(proxy_port)) end
        end
    end
    local ok, code = pcall(function()
        return socket.skip(1, http.request(request))
    end)
    socketutil:reset_timeout()

    if not ok or type(code) ~= "number" then   -- (refused, no route, DNS, timeout: a message, not a status)
        debugLog("[annas] <- connection error: " .. tostring(code))
        return nil, nil, _("Couldn't reach the Anna's Archive service.")
    end
    local body = table.concat(sink_table)
    debugLog("[annas] <- HTTP " .. tostring(code) .. ", body length " .. tostring(#body))
    if code ~= 200 then
        local d_ok, d = pcall(JSON.decode, body)
        return nil, code, (d_ok and d and d.error) or T(_("Fetching the download link failed (HTTP %1)."), tostring(code))
    end
    local decode_ok, decoded = pcall(JSON.decode, body)
    if not decode_ok then return nil, code, _("Unreadable response fetching the download link.") end
    local dl_url = decoded.download_url or decoded.url
    if not dl_url then
        -- decoded.error over a generic message when present -- this is the
        -- one path a daily quota exhaustion (the account_fast_download_info
        -- quota confirmed live: 50/day, shared across both Kindles) would
        -- actually surface through, and "No download URL in response"
        -- alone gives no hint that's what happened.
        return nil, code, decoded.error or _("No download URL in response.")
    end
    return dl_url, code
end

-- Best-effort ISBN-13 for a just-downloaded Anna's Archive release, off
-- its own /api/isbn (see annas-archive-api's fetchIsbn). Anna's Archive's
-- own metadata is often the CLEANEST identifier a book will ever carry --
-- DeDRM/format conversion routinely strips or mangles whatever the file
-- itself had -- so this exists to capture it once, right at download
-- time, rather than hoping it survives into the file KOReader eventually
-- opens. Never a hard failure: a timeout, a non-200, an unreadable body,
-- or simply no isbn13 in the response all return nil the same way -- the
-- caller already treats "no hint" as the ordinary case, not an error.
local function doAnnasFetchIsbn(annas_url, download_key, tld, md5, socks5_proxy, session)
    if not annas_url or annas_url == "" then
        if not download_key or download_key == "" then return nil end
        return AA.fetchIsbn(tld, download_key, md5, session)
    end
    local url = annas_url .. "/api/isbn?md5=" .. socketurl.escape(md5)
        .. "&tld=" .. socketurl.escape(tld or "")
    local headers = { ["authorization"] = "Bearer " .. (download_key or "") }
    debugLog("[annas] -> GET " .. url)

    socketutil:set_timeout(10, 30)
    local sink, sink_table = socketutil.table_sink()
    local request = { method = "GET", url = url, headers = headers, sink = sink }
    if socks5_proxy and socks5_proxy ~= "" then
        local proxy_host, proxy_port = socks5_proxy:match("^([^:]+):(%d+)$")
        if proxy_host then
            request.create = function() return makeSocks5Socket(proxy_host, tonumber(proxy_port)) end
        end
    end
    local ok, code = pcall(function()
        return socket.skip(1, http.request(request))
    end)
    socketutil:reset_timeout()

    if not ok or code ~= 200 then
        debugLog("[annas] isbn lookup failed: " .. tostring(ok and code or "connection error"))
        return nil
    end
    local decode_ok, decoded = pcall(JSON.decode, table.concat(sink_table))
    -- The service answers {"isbn13": null} when it knows none, and JSON null
    -- decodes to KOReader's null sentinel (truthy, a function) -- so only a
    -- real string counts.
    if not decode_ok or type(decoded) ~= "table" or type(decoded.isbn13) ~= "string"
            or decoded.isbn13 == "" then
        return nil
    end
    return decoded.isbn13
end

-- ===== GitHub's certificate is checked =====
-- KOReader's HTTPS doesn't check certificates at all (ssl/https.lua:
-- verify = "none"), and LuaSec never compares a certificate's names with
-- the host even when told to verify (confirmed with a local server: a
-- certificate for another name, signed by a trusted CA, was accepted). The
-- updater and the companion installer run what they download, so for
-- GitHub's hosts -- the only ones those two talk to unless an update
-- address of your own is set -- the chain is checked against KOReader's own
-- CA bundle and the name against the host, on every hop of a redirect.
-- Everything else (your own servers, often plain http or self-signed;
-- Anna's mirrors; covers) connects exactly as before.
-- A KOReader without the bundle file can't check anything: said in the log,
-- and the download goes ahead unchecked as it always did -- an attacker
-- can't make that file go missing, and refusing would leave such a device
-- unable to update at all. A failed check refuses the download.
-- (BOOKBRIDGE_TLS_TEST_HOST / BOOKBRIDGE_TLS_TEST_CA: the tests' own host
-- and CA, so the refusal can be tried against a local server.)
function Bookbridge.certNamesHost(cert, host)
    if not cert then return nil, "certificate missing" end
    host = tostring(host):lower()
    local function fits(name)
        name = tostring(name):lower()
        if name == host then return true end
        -- "*.example.com": one label, never the bare domain
        local rest = name:match("^%*(%..+)$")
        if rest then
            local first, tail_ = host:match("^([^.]+)(%..+)$")
            return first ~= nil and tail_ == rest
        end
        return false
    end
    local seen_alt = false
    local ok, ext = pcall(function() return cert:extensions() end)
    if ok and type(ext) == "table" then
        for _oid, e in pairs(ext) do
            if type(e) == "table" and type(e.dNSName) == "table" then
                seen_alt = true
                for _i, name in ipairs(e.dNSName) do if fits(name) then return true end end
            end
        end
    end
    if not seen_alt then
        local sok, subject = pcall(function() return cert:subject() end)
        if sok and type(subject) == "table" then
            for _i, part in ipairs(subject) do
                if type(part) == "table" and part.name == "commonName" and fits(part.value) then return true end
            end
        end
    end
    return nil, "certificate is for another site"
end

-- Call with the request table just before sending it. Returns the module to
-- send it with: socket.http with a checking connection for GitHub's hosts,
-- nil (use what you had) for everything else.
function Bookbridge.verifiedTls(request)
    if type(request) ~= "table" or request.create then return nil end
    local host = tostring(request.url):match("^https://([^/:?#]+)")
    if not host then return nil end
    host = host:lower()
    local test_host = os.getenv("BOOKBRIDGE_TLS_TEST_HOST")
    if not (host == "github.com" or host:match("%.github%.com$") or host:match("%.githubusercontent%.com$")
            or (test_host and test_host ~= "" and host == test_host)) then
        return nil
    end
    local bundle = os.getenv("BOOKBRIDGE_TLS_TEST_CA")
    if not bundle or bundle == "" then
        bundle = "data/ca-bundle.crt"
        -- (KOReader runs from its own folder; if it ever doesn't, the same
        -- file two folders up from this plugin)
        if lfs.attributes(bundle, "mode") ~= "file" then
            local beside = getPluginDir():gsub("/+$", "") .. "/../../data/ca-bundle.crt"
            if lfs.attributes(beside, "mode") == "file" then bundle = beside end
        end
    end
    if lfs.attributes(bundle, "mode") ~= "file" then
        debugLog("[tls] no CA bundle at " .. bundle .. ": " .. host .. " is not being checked")
        return nil
    end
    local ok_ssl, ssl = pcall(require, "ssl")
    if not ok_ssl or type(ssl) ~= "table" or type(ssl.wrap) ~= "function" then
        debugLog("[tls] no ssl library: " .. host .. " is not being checked")
        return nil
    end
    request.create = function()
        local conn = {}
        conn.sock = socket.try(socket.tcp())
        local settimeout = getmetatable(conn.sock).__index.settimeout
        function conn:settimeout()
            return settimeout(self.sock, https.TIMEOUT)
        end
        function conn:connect(to_host, port)
            socket.try(self.sock:connect(to_host, port))
            self.sock = socket.try(ssl.wrap(self.sock, {
                mode = "client", protocol = "any",
                options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1" },
                verify = "peer", cafile = bundle,
            }))
            self.sock:sni(to_host)
            self.sock:settimeout(https.TIMEOUT)
            local shook, why = self.sock:dohandshake()
            if not shook then
                debugLog("[tls] " .. tostring(to_host) .. " refused: " .. tostring(why))
                socket.try(nil, why)
            end
            local named, why_not = Bookbridge.certNamesHost(self.sock:getpeercertificate(), to_host)
            if not named then
                debugLog("[tls] " .. tostring(to_host) .. " refused: " .. tostring(why_not))
                self.sock:close()
                socket.try(nil, why_not)
            end
            for name, method in pairs(getmetatable(self.sock).__index) do
                if type(method) == "function" then
                    conn[name] = function(me, ...) return method(me.sock, ...) end
                end
            end
            return 1
        end
        return conn
    end
    return http
end

-- True for what a refused certificate leaves where the status would be.
function Bookbridge.tlsRefused(code)
    -- (only the two refusals verifiedTls produces: a server of your own that
    -- wants a client certificate fails for another reason, with another text)
    return type(code) == "string" and (code:find("certificate verify failed", 1, true) ~= nil
        or code:find("certificate is for another site", 1, true) ~= nil
        or code == "certificate missing")
end

-- No socks5_proxy param -- this is a direct request to a public-internet
-- destination (Anna's Archive's own file mirror), not the Tailscale-only
-- annas-archive-api service the two functions above talk to. https.request
-- rather than http.request: these URLs are always https://, and plain
-- socket.http can't speak TLS at all -- confirmed necessary building the
-- companion koplugin (annasarchive.koplugin), which hit exactly this.
-- Shared by doAnnasFileDownload below and the self-update downloader
-- further down -- neither the Anna's Archive mirrors nor GitHub's raw
-- content host need the SOCKS5 proxy (both are reached over plain public
-- HTTPS, unlike the Tailscale-only Shelfmark/CWA/annas-archive-api calls
-- elsewhere in this file).
local function doHttpDownloadToFile(url, save_path, log_prefix, block_timeout, total_timeout, headers, socks5_proxy)
    local file, ferr = io.open(save_path, "wb")
    if not file then
        return nil, nil, _("Couldn't open file for writing: ") .. tostring(ferr)
    end
    debugLog(log_prefix .. " -> GET " .. url .. " (downloading to " .. save_path .. ")")

    socketutil:set_timeout(block_timeout or 15, total_timeout or 60)
    local sink = socketutil.file_sink(file)
    local requester = url:match("^https:") and https or http
    local request = { method = "GET", url = url, sink = sink, headers = headers }
    -- Same one-call interception the CWA/Shelfmark requests use: only set
    -- when a caller actually passes a proxy, so every existing caller
    -- (Anna's Archive, covers, the GitHub updater) is byte-for-byte
    -- unchanged.
    if socks5_proxy and socks5_proxy ~= "" then
        local proxy_host, proxy_port = socks5_proxy:match("^([^:]+):(%d+)$")
        if proxy_host then
            request.create = function() return makeSocks5Socket(proxy_host, tonumber(proxy_port)) end
        else
            debugLog(log_prefix .. " invalid socks5_proxy setting, ignoring: " .. socks5_proxy)
        end
    end
    requester = Bookbridge.verifiedTls(request) or requester
    local ok, code = pcall(function()
        return socket.skip(1, requester.request(request))
    end)
    socketutil:reset_timeout()

    if not ok then
        os.remove(save_path)
        debugLog(log_prefix .. " <- connection error: " .. tostring(code))
        return nil, nil, _("Couldn't reach the file server.")
    end
    if Bookbridge.tlsRefused(code) then
        os.remove(save_path)
        debugLog(log_prefix .. " <- certificate refused: " .. tostring(code))
        return nil, nil, _("The download site's security certificate couldn't be checked, so nothing was downloaded. Check this reader's date and time, then try again.")
    end
    -- SSL_HANDSHAKE_CODE ("wantread", confirmed as a real, named LuaSec
    -- return value in socketutil.lua itself -- "from LuaSec's ssl.c") was
    -- missing here, so a stalled HTTPS handshake fell through to the
    -- generic branch below and surfaced as the literal, confusing
    -- "Download failed (HTTP wantread)." instead of a real timeout
    -- message -- confirmed live against an actual Anna's Archive mirror
    -- connection that stalled mid-handshake.
    if code == socketutil.TIMEOUT_CODE or code == socketutil.SINK_TIMEOUT_CODE
            or code == socketutil.SSL_HANDSHAKE_CODE then
        os.remove(save_path)
        debugLog(log_prefix .. " <- timed out: " .. tostring(code))
        return nil, nil, _("Download timed out.")
    end
    -- luasocket signals a connection-level failure as a NON-NUMERIC second
    -- return ("connection refused", "host unreachable"), not as a status,
    -- and the timeout sentinels above are the only other non-numeric
    -- values. Folding the rest into the HTTP branch produced "Download
    -- failed (HTTP connection refused)", which names the wrong thing. It's
    -- the same couldn't-reach case the pcall branch above already handles,
    -- so it returns that same message -- which is also what lets
    -- doAnnasFileDownload's remap relabel it for Anna's mirror instead of
    -- leaking a raw socket string to the reader.
    if type(code) ~= "number" then
        os.remove(save_path)
        debugLog(log_prefix .. " <- request failed: " .. tostring(code))
        return nil, nil, _("Couldn't reach the file server.")
    end
    if code >= 400 then
        os.remove(save_path)
        debugLog(log_prefix .. " <- HTTP " .. tostring(code) .. ", removed partial file")
        return nil, code, T(_("Download failed (HTTP %1)."), tostring(code))
    end
    debugLog(log_prefix .. " <- HTTP " .. tostring(code) .. " saved to " .. save_path)
    return true, code
end

-- A real percentage progress bar needs the total size ahead of the actual
-- GET -- Anna's Archive's own search results don't carry one (confirmed
-- by reading annas-archive-api's scraper directly: it parses format out of
-- the metadata line but discards the size text next to it), so this asks
-- the mirror host itself via a plain HEAD. Best-effort only: some mirror
-- hosts may not support HEAD or omit Content-Length, in which case this
-- returns nil and the caller just shows a progress dialog with no bar.
local function doHttpHeadContentLength(url)
    socketutil:set_timeout(10, 15)
    local requester = url:match("^https:") and https or http
    local ok, code, headers = pcall(function()
        return socket.skip(1, requester.request{ method = "HEAD", url = url, sink = ltn12.sink.table({}) })
    end)
    socketutil:reset_timeout()
    if not ok or type(code) ~= "number" or code >= 400 or type(headers) ~= "table" then
        return nil
    end
    local len = tonumber(headers["content-length"])
    return (len and len > 0) and len or nil
end

local function doAnnasFileDownload(download_url, save_path)
    local ok, code, err = doHttpDownloadToFile(download_url, save_path, "[annas]", 15, BOOK_DOWNLOAD_TOTAL)
    if not ok and err then
        -- Keep the Anna's-Archive-specific wording this call already had
        -- rather than the generic fallback text.
        if err == _("Couldn't reach the file server.") then
            err = _("Couldn't reach Anna's Archive's file mirror.")
        elseif err == _("Download timed out.") then
            err = _("Download from Anna's Archive timed out.")
        end
    end
    return ok, code, err
end

-- ===== cover image caching =====
--
-- Disk-caches book cover images so results_menu/bibliography_menu can embed
-- them inline (see attachCoverSupport below). cover_url arrives in one of
-- two shapes, confirmed live against both real sources this feature covers:
-- an absolute upstream URL straight from Hardcover's own CDN (e.g.
-- "https://assets.hardcover.app/..." -- the author-bibliography path, which
-- queries Hardcover's GraphQL API directly) needing no auth at all, or a
-- path relative to the Shelfmark server itself (e.g. "/api/covers/..." --
-- the general-search path, via Shelfmark's own /api/metadata/search) which
-- 401s without the same session cookie every other Shelfmark API call uses.
local COVER_CACHE_DIR = DataStorage:getFullDataDir() .. "/shelfmark_covers"

-- Nothing else ever removes a cached cover, so left unchecked this grows
-- forever. 75MB cap by request, evicting oldest-accessed first once
-- exceeded -- same LRU-by-size approach as zlibrary.koplugin's own cover
-- cache (zlibrary/cache.lua's gc_clean), read directly as the reference
-- for this.
local COVER_CACHE_MAX_BYTES = 75 * 1024 * 1024

-- How many books' covers to prefetch synchronously before a results/
-- bibliography menu is ever shown -- matches attachCoverSupport's own
-- forced items_per_page, so the first page a reader actually sees never
-- needs its own lazy top-up. Covers for every page past the first are
-- fetched on demand, the first time that page is scrolled/paged to (see
-- attachCoverSupport's updateItems override) -- fetching all of them up
-- front, as before, meant waiting on covers for books the reader might
-- never scroll to, per explicit request for faster initial results.
local COVER_ITEMS_PER_PAGE = 5

local function evictOldCovers()
    -- Stats every file in the cache (a few thousand at the 75 MB cap), and
    -- ran after every results page that fetched a cover. The cap is a
    -- housekeeping limit, not an exact one: once every ten minutes is plenty.
    local now = os.time()
    if Bookbridge._covers_evicted_at and now >= Bookbridge._covers_evicted_at
            and now - Bookbridge._covers_evicted_at < 600 then return end
    Bookbridge._covers_evicted_at = now
    local files = {}
    local total = 0
    for name in lfs.dir(COVER_CACHE_DIR) do
        if name ~= "." and name ~= ".." then
            local path = COVER_CACHE_DIR .. "/" .. name
            local attr = lfs.attributes(path)
            if attr and attr.mode == "file" then
                total = total + (attr.size or 0)
                table.insert(files, { path = path, size = attr.size or 0, time = attr.access or attr.modification or 0 })
            end
        end
    end
    if total <= COVER_CACHE_MAX_BYTES then return end
    table.sort(files, function(a, b) return a.time < b.time end)
    for _, f in ipairs(files) do
        if total <= COVER_CACHE_MAX_BYTES then break end
        os.remove(f.path)
        total = total - f.size
    end
end

-- Cover URLs carry no reliably-unique short id across every provider
-- Shelfmark's search can return, so the sanitized URL itself is the cache
-- key -- collisions are harmless (worst case a stale image for one exact
-- URL gets reused until it's next re-downloaded), and this avoids pulling
-- in a hashing library for what's purely a best-effort cache.
--
-- The .jpg suffix is not cosmetic -- confirmed live, its absence crashes
-- the whole reader. KOReader's DocumentRegistry:isImageFile() (which
-- ImageWidget:_loadfile gates on before ever looking at the file's actual
-- bytes) only checks the filename's extension against a fixed allow-list;
-- with no recognized extension it hits ImageWidget's `error("Image file
-- type not supported.")` -- an uncaught error thrown from inside paintTo,
-- which takes the whole process down, not just that row. The %w-only
-- sanitizing below previously mangled every real extension (".jpeg" ->
-- "_jpeg", unrecognized), so every single cached cover hit exactly this.
-- A fixed .jpg here doesn't need to match the real upstream format:
-- confirmed by reading frontend/ui/renderimage.lua directly, the actual
-- pixel decode (RenderImage:renderImageData) dispatches purely on the
-- file's real magic bytes (GIF8/RIFF/<svg/JPEG SOI, MuPDF as the fallback
-- for everything else including PNG) -- the extension only ever matters
-- for isImageFile()'s upstream gate, never for picking a decoder.
local function coverCacheKey(cover_url)
    local key = cover_url:gsub("[^%w]", "_")
    if #key > 100 then key = key:sub(-100) end
    return key .. ".jpg"
end

-- Standalone (no `self`) so it can run inside prefetchCovers' forked
-- Trapper subprocess below. Best-effort only -- any failure just means no
-- cover for that row, never worth surfacing as an error.
-- Hardcover's own cover images are frequently just hotlinked from Amazon's
-- CDN (confirmed live: assets.hardcover.app/.../*._SL1500_*.jpg-style
-- filenames), which serves multiple pre-rendered sizes of the same image
-- via this exact filename suffix -- rewriting the number fetches a
-- genuinely smaller file directly from the CDN, no local decode/re-encode
-- needed at all (confirmed live: a real 1500px cover dropped from 235KB to
-- 27KB requesting 200px instead). This KOReader build has no image-encode
-- capability of its own to build a "resize and re-save" step with anyway
-- (frontend/ui/renderimage.lua only ever decodes; tj3Compress8 exists in
-- the raw turbojpeg FFI header but nothing wraps it) -- this sidesteps
-- needing one. Hardcover's own natively-hosted images (no such suffix,
-- already smaller on average) are left untouched; there's no equivalent
-- trick for those.
--
-- Applies to both the bibliography's direct-fetch path and the
-- general-search path below (which decodes and fetches the proxy's own
-- target URL directly rather than asking the proxy for a smaller size --
-- see downloadCoverToPath's own note on why: confirmed live the proxy
-- ignores the url= parameter and caches by hardcover_<id> alone, so
-- rewriting it while still going *through* the proxy has no effect).
local COVER_TARGET_PX = 300
local function shrinkAmazonImageUrl(url)
    local rewritten, n = url:gsub("(%._S[LX])%d+(_%.[%a]+)$", "%1" .. COVER_TARGET_PX .. "%2")
    return n > 0 and rewritten or url
end

local function downloadCoverToPath(server_url, session_cookie, cover_url)
    if not cover_url or cover_url == "" then return nil end
    if lfs.attributes(COVER_CACHE_DIR, "mode") ~= "directory" then
        lfs.mkdir(COVER_CACHE_DIR)
    end
    -- Keyed on the original cover_url, not the shrunk one -- it's still a
    -- unique, stable identifier for this exact cover regardless of which
    -- variant's bytes actually end up on disk.
    local path = COVER_CACHE_DIR .. "/" .. coverCacheKey(cover_url)
    if lfs.attributes(path, "mode") == "file" then
        return path
    end

    local full_url, headers
    if cover_url:match("^https?://") then
        full_url = shrinkAmazonImageUrl(cover_url)
    else
        -- Shelfmark's own /api/covers proxy carries the real upstream URL
        -- base64-encoded in its own "url" query parameter, and that
        -- upstream host (Hardcover's CDN, or the Amazon CDN it frequently
        -- hotlinks -- confirmed live, both serve these with no auth at
        -- all) can just be fetched directly instead of going through the
        -- proxy, applying the same Amazon-suffix shrink used above.
        -- Rewriting the size *within* the proxy's own url= param has no
        -- effect (confirmed live: that proxy caches by hardcover_<id>
        -- alone and ignores it) -- fetching the decoded target directly
        -- sidesteps that entirely, and saves the extra hop plus Shelfmark's
        -- own proxying bandwidth. Falls back to the proxied fetch (needs
        -- the session cookie) if decoding doesn't produce something that
        -- looks like a real URL -- never a hard failure, matching every
        -- other cover helper in this section.
        local prefix, encoded_url = cover_url:match("^(.-%?url=)(.+)$")
        local decoded_ok, decoded = false, nil
        if prefix then
            decoded_ok, decoded = pcall(function() return mime.unb64(socketurl.unescape(encoded_url)) end)
        end
        if decoded_ok and decoded and decoded:match("^https?://") then
            full_url = shrinkAmazonImageUrl(decoded)
        else
            if not session_cookie then return nil end
            full_url = server_url .. cover_url
            headers = { Cookie = session_cookie }
        end
    end

    -- To a .part beside it, renamed when whole: written straight to the cache
    -- path, a fetch cancelled mid-file (this runs in a subprocess the user can
    -- dismiss) left a truncated image that counted as a cache hit from then
    -- on -- a broken cover for that book until the cache evicted it.
    local part = path .. ".part"
    local ok = doHttpDownloadToFile(full_url, part, "[cover]", 10, 30, headers)
    if not ok or not os.rename(part, path) then
        os.remove(part)
        return nil
    end
    return path
end

-- Downloads/caches cover images for one freshly-fetched page of books,
-- setting book.cover_path in place. Wrapped in its own dismissable Trapper
-- subprocess -- this runs after the metadata search/bibliography fetch has
-- already returned (back on the main process), and a page's worth of
-- sequential cover GETs is exactly the kind of multi-second blocking work
-- that needs a cancelable progress dialog rather than freezing the UI.
-- Deliberately indexed with a plain numeric for loop rather than ipairs:
-- some books have no cover_url, and a hole in that table would make ipairs
-- stop early.
function Bookbridge:prefetchCovers(books)
    local server_url, session_cookie = self.server_url, self.session_cookie
    local n = #books
    local urls = {}
    for i = 1, n do urls[i] = books[i].cover_url end

    local Trapper = require("ui/trapper")
    -- pcall per-book: one malformed URL/response shouldn't cost the rest of
    -- the page their covers.
    local completed, paths = Trapper:dismissableRunInSubprocess(function()
        local results = {}
        for i = 1, n do
            local ok, res = pcall(downloadCoverToPath, server_url, session_cookie, urls[i])
            if ok then
                results[i] = res
            else
                debugLog("[cover] error for url " .. tostring(urls[i]) .. ": " .. tostring(res))
            end
        end
        return results
    end, _("Fetching covers..."))

    if completed and paths then
        for i = 1, n do
            books[i].cover_path = paths[i]
        end
    end

    -- Plain disk I/O on the main process, not inside the download
    -- subprocess above -- eviction doesn't need to compete with actual
    -- downloads for the fork's runtime, and a directory this size (a few
    -- hundred files at most under the 75MB cap) scans fast enough not to
    -- need its own progress dialog.
    if lfs.attributes(COVER_CACHE_DIR, "mode") == "directory" then
        evictOldCovers()
    end
end

-- A page's missing covers, fetched in a subprocess while the page is already
-- on screen; when they are in, the page is painted again with them -- if
-- the menu is still open (whatever page it is on by then: that repaint asks
-- for its own missing covers, so a reader paging quickly gets covers for
-- the page they stopped on). One fetch at a time per menu. Each item ends
-- with cover_path or _cover_fetch_failed set, so nothing is asked twice.
-- The subprocess only writes files into the cover cache; nothing is read
-- back from it but whether each file is there. It is always waited for,
-- menu open or not, so it never lingers as a zombie.
function Bookbridge.fetchCoversBehind(menu, items, server_url, session_cookie)
    if menu._bb_cover_fetch then return end
    local ffiutil = require("ffi/util")
    local urls = {}
    for i, item in ipairs(items) do urls[i] = item.cover_url end
    local pid = ffiutil.runInSubProcess(function()
        for i = 1, #urls do pcall(downloadCoverToPath, server_url, session_cookie, urls[i]) end
    end)
    if not pid then
        -- no subprocess to be had: these stay without a cover
        for _i, item in ipairs(items) do item._cover_fetch_failed = true end
        return
    end
    menu._bb_cover_fetch = pid
    if not menu._bb_cover_close_hooked then
        menu._bb_cover_close_hooked = true
        local orig_close = menu.onCloseWidget
        menu.onCloseWidget = function(m, ...)
            m._bb_cover_closed = true
            if orig_close then return orig_close(m, ...) end
        end
    end
    local polls = 0
    local poll
    poll = function()
        if not ffiutil.isSubProcessDone(pid) then
            -- Five covers at 30 s each is the most it should ever take.
            -- Counted in polls, not by the clock: a reader asleep for an
            -- hour mid-fetch hasn't given the downloads an hour.
            polls = polls + 1
            if polls > 600 then ffiutil.terminateSubProcess(pid) end
            UIManager:scheduleIn(0.3, poll)
            return
        end
        menu._bb_cover_fetch = nil
        local got = false
        for _i, item in ipairs(items) do
            local path = COVER_CACHE_DIR .. "/" .. coverCacheKey(item.cover_url)
            if lfs.attributes(path, "mode") == "file" then
                item.cover_path = path
                got = true
            else
                item._cover_fetch_failed = true
            end
        end
        if got then evictOldCovers() end
        if menu._bb_cover_closed then return end
        -- Painted again only when a cover of the page now showing came in,
        -- or that page still wants some (its turn to fetch).
        local perpage = menu.perpage or #menu.item_table
        local offset = ((menu.page or 1) - 1) * perpage
        local repaint = false
        for idx = 1, perpage do
            local item = menu.item_table[offset + idx]
            if item and item.cover_url and not item._cover_fetch_failed
                and (not item.cover_path or item.state == nil) then
                repaint = true
                break
            end
        end
        if repaint then menu:updateItems(nil, true) end
    end
    UIManager:scheduleIn(0.3, poll)
end

-- Embeds a small cover-image widget into a Menu's rows via item.state -- a
-- stock, generic MenuItem field (confirmed by reading
-- frontend/ui/widget/menu.lua directly: `local state_button = self.entry.state
-- or HorizontalSpan:new{}`, originally meant for TOC tree-expand icons, but
-- generic enough for any widget), not something requiring a custom
-- Menu:extend{} subclass the way zlibrary.koplugin's own cover list needs.
-- The simplification that makes a plain Menu enough here: every cover this
-- feature shows is already synchronously downloaded to disk (via
-- prefetchCovers above) before the menu is ever constructed, so there's no
-- async/debounced loading to orchestrate -- just one thing to get right,
-- which zlibrary's own comments document as a real, previously-encountered
-- crash: KOReader's Menu:updateItems frees every row's embedded widget
-- (VerticalGroup:clear -> free), and since item.state lives on item_table
-- (which outlives any one row), a widget left there after that point is a
-- *freed* widget -- painting it again crashes with "attempt to index field
-- '_bb' (a nil value)". That's reachable here too: with ~25-30 items and no
-- explicit items_per_page, Menu paginates internally, and its own
-- next/prev-page controls call updateItems repeatedly on the same
-- item_table. So: null every item's state first, then rebuild only the
-- page actually being shown, on every single updateItems call -- never let
-- a widget survive past the call that painted it.
local function attachCoverSupport(menu, shelfmark_self)
    local ImageWidget = require("ui/widget/imagewidget")
    local CenterContainer = require("ui/widget/container/centercontainer")
    local Geom = require("ui/geometry")
    local Size = require("ui/size")

    -- Confirmed live: KOReader's Menu never sizes a row to fit its content
    -- -- item_dimen.h is a fixed available_height/items_per_page slice
    -- (frontend/ui/widget/menu.lua:_recalculateDimen), set once from
    -- whatever generic per-page default was already in effect (sized for
    -- short, mostly single-line rows) and never revisited afterward. A
    -- cover's state_w reservation narrows the text column, which needs
    -- more lines to say the same thing -- so text was getting clipped
    -- vertically well before it ran out of content, not because wrapping
    -- itself failed. zlibrary.koplugin's own cover list hits this same
    -- tension and fixes it the same way: force a smaller items_per_page
    -- and re-run dimension calc *before* ever sizing the cover off
    -- item_dimen.h, rather than trying to fit a cover into whatever
    -- generic row height happened to already be in effect. 5, not a
    -- computed value like zlibrary's own getCoverItemsPerPage -- matches
    -- what's actually visible per page in zlibrary's own reference
    -- screenshot, which is the density being matched here, and matches
    -- COVER_ITEMS_PER_PAGE (how many covers doSearch/browseAuthorBibliography
    -- prefetch up front) so the very first page shown never needs a lazy
    -- top-up of its own.
    menu.items_per_page = COVER_ITEMS_PER_PAGE
    menu:_recalculateDimen(false)

    local cover_h = math.max(60, (menu.item_dimen and menu.item_dimen.h or 120) - 2 * Size.line.medium)
    local cover_w = math.floor(cover_h * 2 / 3)
    menu.state_w = cover_w + 8 * Size.padding.small

    local server_url, session_cookie = shelfmark_self.server_url, shelfmark_self.session_cookie

    local orig_updateItems = menu.updateItems
    menu.updateItems = function(self, select_number, no_recalculate_dimen)
        for _, item in ipairs(self.item_table) do
            item.state = nil
        end
        local perpage = self.perpage or #self.item_table
        local page = self.page or 1
        local idx_offset = (page - 1) * perpage

        -- Lazy top-up: only the first COVER_ITEMS_PER_PAGE books get
        -- prefetched before the menu is ever shown (see doSearch/
        -- browseAuthorBibliography); every later page fetches its own, the
        -- first time it is visited. That fetch used to run right here,
        -- before the page was painted: up to five downloads in a row on the
        -- main process, so a page turn on a slow connection froze the
        -- reader for as long as they took (each may wait 30 s), with
        -- nothing on screen to say why and no way to stop it. Now the page
        -- is painted straight away with the covers it has, and the missing
        -- ones arrive behind it (see fetchCoversBehind).
        local missing = {}
        for idx = 1, perpage do
            local item = self.item_table[idx_offset + idx]
            if item and item.cover_url and not item.cover_path and not item._cover_fetch_failed then
                missing[#missing + 1] = item
            end
        end
        if #missing > 0 then
            Bookbridge.fetchCoversBehind(self, missing, server_url, session_cookie)
        end

        for idx = 1, perpage do
            local item = self.item_table[idx_offset + idx]
            if item and item.cover_path then
                item.state = CenterContainer:new{
                    dimen = Geom:new{ w = cover_w, h = cover_h },
                    ImageWidget:new{
                        file = item.cover_path,
                        width = cover_w,
                        height = cover_h,
                        scale_factor = 0,
                        -- false, not true: at scale_factor=0, ImageWidget
                        -- decodes at the source's *native* resolution before
                        -- scaling down to fit the container (needed to
                        -- preserve aspect ratio -- see the class comment
                        -- above ImageWidget:_loadfile on why width/height
                        -- alone would double-scale). Confirmed live: caching
                        -- that full-resolution decode in KOReader's shared,
                        -- fixed-size ImageCache crashed the reader outright
                        -- with "not enough storage for cache" -- a single
                        -- Hardcover cover (source images run up to ~1500px)
                        -- decoded larger than the cache's entire budget, so
                        -- no amount of evicting other entries could ever
                        -- make room. file_do_cache=false keeps each
                        -- decoded bitmap scoped to its own widget instead,
                        -- freed the moment updateItems rebuilds the page
                        -- (item.state is already nulled out above every
                        -- time) -- the small re-decode cost on each repaint
                        -- is cheap for a disk-cached, already-small file.
                        file_do_cache = false,
                        alpha = false,
                        use_legacy_image_scaling = true,
                    },
                }
            end
        end
        return orig_updateItems(self, select_number, no_recalculate_dimen)
    end

    -- Forces one rebuild now, before the menu is ever shown -- the first
    -- construction pass already ran (with state_w still 0) to compute
    -- item_dimen, so this is what actually reserves the cover column and
    -- paints the images for the very first page.
    menu:updateItems()
end

-- ===== Hardcover (hardcover.app) =====
--
-- Unlike Anna's Archive, this is a normal public HTTPS GraphQL API with
-- Bearer-token auth and no bot-challenge -- no self-hosted companion or
-- SOCKS5 proxy needed, the device talks to it directly. Schema verified
-- directly against github.com/hardcoverapp/hardcover-docs before writing
-- any of this (search returns a plain ranked `ids` list alongside the
-- complex Typesense `results` blob, so the id list is used here and the
-- messy blob is never touched -- a plain books_by_pk/authors_by_pk lookup
-- gets a clean title/name for the confirmation dialog instead).
--
-- Every action here is manual and explicit -- triggered by a menu tap, with
-- a confirmation dialog showing exactly what was matched before anything is
-- written -- deliberately not automatic (e.g. no "detect when a book is
-- finished" heuristic), since that class of guess is exactly where a
-- reading-tracker silently logs the wrong thing.
-- Hardcover helpers used from a single place each live on this table rather
-- than as top-level locals: the main chunk is capped at 200 locals by LuaJIT.
local HC = {}
local HARDCOVER_API_URL = "https://api.hardcover.app/v1/graphql"

-- status_id values per Hardcover's own docs: 1 Want to Read, 2 Currently
-- Reading, 3 Read, 4 Paused, 5 Did Not Finish. Only the two that matter for
-- "track your reading habits" are exposed in the menu for now.
HC.HARDCOVER_STATUS_CURRENTLY_READING = 2
HC.HARDCOVER_STATUS_READ = 3

local function doHardcoverGraphQL(token, query, variables)
    if not token or token == "" then
        return nil, _("Hardcover API token isn't set -- check Settings.")
    end
    local body_json = JSON.encode({ query = query, variables = variables or {} })
    local headers = {
        ["Content-Type"] = "application/json",
        ["Content-Length"] = tostring(#body_json),
        ["Authorization"] = "Bearer " .. token,
    }
    debugLog("[hardcover] -> POST " .. HARDCOVER_API_URL)

    socketutil:set_timeout(10, 30)
    local sink, sink_table = socketutil.table_sink()
    local request = {
        method = "POST",
        url = HARDCOVER_API_URL,
        headers = headers,
        sink = sink,
        source = ltn12.source.string(body_json),
    }
    local ok, code = pcall(function()
        return socket.skip(1, http.request(request))
    end)
    socketutil:reset_timeout()

    if not ok then
        debugLog("[hardcover] <- connection error: " .. tostring(code))
        return nil, _("Couldn't reach Hardcover.")
    end
    if code == socketutil.TIMEOUT_CODE or code == socketutil.SINK_TIMEOUT_CODE then
        return nil, _("Hardcover request timed out.")
    end
    local raw_body = table.concat(sink_table)
    debugLog("[hardcover] <- HTTP " .. tostring(code) .. ", body length " .. tostring(#raw_body))
    if code == 401 or code == 403 then
        -- Its own wording, NOT "request failed": that phrase is classed as
        -- transient, so a revoked or expired token used to be retried silently
        -- forever with nobody told (found 2026-09-23). See HC_TOKEN_REJECTED.
        return nil, T(_("Hardcover rejected the API token (HTTP %1) -- update it under Bookbridge settings > Connections."), tostring(code))
    end
    if code ~= 200 then
        return nil, T(_("Hardcover request failed (HTTP %1)."), tostring(code))
    end
    local decode_ok, decoded = pcall(JSON.decode, raw_body)
    if not decode_ok or not decoded then
        return nil, _("Hardcover returned an unreadable response.")
    end
    decoded = stripJsonNull(decoded)
    -- Two different error shapes confirmed live: a bad/expired token gets
    -- rejected by an auth layer in front of GraphQL entirely, in OAuth-style
    -- {error, error_description} form (e.g. "invalid_token" / "Token is not
    -- associated with a user") -- distinct from an actual GraphQL execution
    -- error, which comes back as the standard {errors: [{message}]} array.
    if decoded.error then
        return nil, decoded.error_description or decoded.error
    end
    if decoded.errors and decoded.errors[1] then
        return nil, decoded.errors[1].message or _("Hardcover rejected the request.")
    end
    return decoded.data
end

-- Plain JSON GET with the same timeouts and sink as the Hardcover call.
-- Used for the Open Library second opinion; returns a table, or nil + why.
local function fetchJsonUrl(url, log_prefix, attempt)
    log_prefix = log_prefix or "[http]"
    attempt = attempt or 1
    socketutil:set_timeout(10, 20)
    local sink, sink_table = socketutil.table_sink()
    local ok, code = pcall(function()
        return socket.skip(1, http.request{
            method = "GET", url = url, sink = sink,
            headers = { ["User-Agent"] = "KOReader bookbridge.koplugin (https://github.com/TheFactor1/koreader-bookbridge-plugin)",
                        ["Accept"] = "application/json" },
        })
    end)
    socketutil:reset_timeout()
    debugLog(log_prefix .. " GET " .. (url:gsub("%?.*$", "?...")) .. " -> " .. tostring(ok and code or ("error: " .. tostring(code))))
    -- Open Library resets connections now and then; one retry, once.
    local unreachable = not ok or (type(code) ~= "number" and code ~= socketutil.TIMEOUT_CODE and code ~= socketutil.SINK_TIMEOUT_CODE)
    if (unreachable or code == socketutil.TIMEOUT_CODE or code == socketutil.SINK_TIMEOUT_CODE) and attempt == 1 then
        require("ffi/util").sleep(1)
        return fetchJsonUrl(url, log_prefix, 2)
    end
    if unreachable then return nil, "unreachable" end
    if code == socketutil.TIMEOUT_CODE or code == socketutil.SINK_TIMEOUT_CODE then return nil, "timeout" end
    if code ~= 200 then return nil, "HTTP " .. tostring(code) end
    local dok, obj = pcall(JSON.decode, table.concat(sink_table))
    if not dok or type(obj) ~= "table" then
        -- an empty 200 body is another of Open Library's moods
        if attempt == 1 then require("ffi/util").sleep(1); return fetchJsonUrl(url, log_prefix, 2) end
        return nil, "unreadable response"
    end
    return stripJsonNull(obj)
end

-- Searches by title (query_type "Book"), takes the top-ranked id from the
-- plain `ids` array, then a separate simple lookup for a clean title/author
-- to show in the confirmation dialog -- see the section note above for why
-- the raw Typesense `results` blob is avoided entirely.
-- author is optional (an embedded EPUB author, when the caller has one --
-- never user-typed) and used only to pick among several same-titled
-- candidates, never as part of the search query itself.
--
-- per_page was 1 here -- confirmed live this is a real problem, not a
-- theoretical one: Hardcover's own title search for "Run" ranks John
-- Lewis & Andrew Aydin's graphic novel first, ahead of Blake Crouch's
-- same-titled thriller, despite Crouch's edition having more Hardcover
-- users (368 vs 53) -- title relevance there evidently isn't popularity-
-- ordered. Long-press "Mark as Read" on a Crouch book named exactly "Run"
-- would silently log the wrong book (the confirmation dialog does show
-- the found author first, but that's a safety net, not a fix). Widening
-- to 5 and checking each candidate's actual contributors against the
-- given author closes that gap; falls back to the plain #1 result when no
-- author is available or none of the candidates match it.
-- ONE round trip. Hardcover's search returns the full Typesense documents
-- inline (id, title, author_names) next to the plain id list, so the five
-- follow-up books_by_pk queries this used to make -- six sequential TLS
-- round trips from a Kindle, and the whole reason the progress-sync confirm
-- took several seconds to appear -- collapse into this single request.
--
-- `results.hits` arrives in relevance order (same order as `ids`). Don't
-- reorder it: hits[1] is the fallback pick when no author matches.
-- HARDCOVER MATCH BLOCK -- tests/hardcover-match extracts from here to END.
-- Identifiers the file carries, in the newline-separated "scheme:value"
-- form KOReader hands over (getProps().identifiers): ISBN-13, labelled
-- ISBN-10, ASIN, and a hardcover-id written by Calibre's Hardcover plugin.
local function parseBookIdentifiers(text)
    local ids = { isbn13 = {}, isbn10 = {}, asin = {}, hardcover_id = nil }
    if type(text) ~= "string" or text == "" then return ids end
    local seen = {}
    local function add(list, v) if v and not seen[v] then seen[v] = true; list[#list + 1] = v end end
    ids.hardcover_id = tonumber(text:match("[Hh]ardcover%-?[Ii][Dd]%s*[:=]%s*(%d+)"))
    local flat = text:gsub("%-", "")                    -- 978-0-7653-8203-0 -> 9780765382030
    for v in flat:gmatch("97[89]%d%d%d%d%d%d%d%d%d%d") do add(ids.isbn13, v) end
    for v in flat:gmatch("[Ii][Ss][Bb][Nn][^%d]*(%d%d%d%d%d%d%d%d%d[%dXx])%f[^%dXx]") do
        if not v:match("^97[89]") then add(ids.isbn10, v:upper()) end
    end
    for v in text:gmatch("%f[%w](B0[0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z])%f[^%w]") do add(ids.asin, v) end
    return ids
end

-- Authors from a book's contributions, "Author" entries first (an
-- audiobook's narrator is listed among them too).
local function contributionNames(contribs)
    local names = {}
    for _, c in ipairs(contribs or {}) do
        if c.author and c.author.name then
            if c.contribution == nil or c.contribution == "Author" then table.insert(names, 1, c.author.name)
            else names[#names + 1] = c.author.name end
        end
    end
    return names
end

-- Exact lookups: one query carrying every identifier the file has. An
-- identifier hit is certain by construction, so it never goes through the
-- title scoring, and the edition it names is the file's own -- its page
-- count is what progress is recorded against.
-- Returns book_id, title, author, err, ranked, confident, unreachable, edition{id,pages}
local function doHardcoverFindByIdentifiers(token, ids, lang)
    if not (ids.hardcover_id or ids.isbn13[1] or ids.isbn10[1] or ids.asin[1]) then return nil end
    -- Only the identifier kinds actually present go into the query: the JSON
    -- encoder turns an empty Lua table into {} (an object), which Hardcover
    -- rejects where a string list is expected -- seen live.
    local decls, clauses, vars = {}, {}, {}
    if ids.isbn13[1] then decls[#decls + 1] = "$isbn13: [String!]!"; clauses[#clauses + 1] = "{ isbn_13: { _in: $isbn13 } }"; vars.isbn13 = ids.isbn13 end
    if ids.isbn10[1] then decls[#decls + 1] = "$isbn10: [String!]!"; clauses[#clauses + 1] = "{ isbn_10: { _in: $isbn10 } }"; vars.isbn10 = ids.isbn10 end
    if ids.asin[1] then decls[#decls + 1] = "$asin: [String!]!"; clauses[#clauses + 1] = "{ asin: { _in: $asin } }"; vars.asin = ids.asin end
    local parts = {}
    if #clauses > 0 then
        parts[#parts + 1] = "editions(where: { _or: [ " .. table.concat(clauses, ", ") .. " ] }, limit: 10) { id book_id pages title language { code2 } book { id title users_count contributions { contribution author { name } } } }"
    end
    if ids.hardcover_id then
        decls[#decls + 1] = "$hcid: Int!"; vars.hcid = ids.hardcover_id
        parts[#parts + 1] = "books_by_pk(id: $hcid) { id title users_count contributions { contribution author { name } } }"
    end
    local query = "query ByIdentifiers(" .. table.concat(decls, ", ") .. ") { " .. table.concat(parts, " ") .. " }"
    local data, err = doHardcoverGraphQL(token, query, vars)
    if not data then return nil, nil, nil, err, nil, false, true end
    local best
    for _, e in ipairs(data.editions or {}) do
        if e.book_id and e.book then
            local score = math.log10((tonumber(e.book.users_count) or 0) + 1)
            if lang and lang ~= "" and e.language and e.language.code2 == lang then score = score + 10 end
            if tonumber(e.pages) and tonumber(e.pages) > 0 then score = score + 1 end
            if not best or score > best.score then best = { score = score, e = e } end
        end
    end
    if best then
        local e = best.e
        local names = contributionNames(e.book.contributions)
        local edition = { id = e.id, pages = tonumber(e.pages) }
        return e.book_id, e.book.title or e.title, names[1], nil,
            { { id = e.book_id, title = e.book.title or e.title, author = names[1] } }, true, false, edition
    end
    local b = data.books_by_pk
    if b and b.id then
        local names = contributionNames(b.contributions)
        return b.id, b.title, names[1], nil, { { id = b.id, title = b.title, author = names[1] } }, true, false, nil
    end
    return nil
end

-- Open Library as a second opinion when the title search isn't sure: the
-- work's ISBN-13s, which Hardcover then answers exactly. No key needed.
local function doOpenLibraryIsbns(title, author)
    local function esc(t) return (tostring(t or ""):gsub("[^%w%-%._~ ]", function(c) return string.format("%%%02X", c:byte()) end):gsub(" ", "+")) end
    local url = "https://openlibrary.org/search.json?title=" .. esc(title)
        .. ((author and author ~= "") and ("&author=" .. esc(author)) or "")
        .. "&fields=key,title,author_name,author_alternative_name,isbn,edition_count&limit=3"
    local data = fetchJsonUrl(url, "[openlibrary]")
    return data and data.docs or nil
end

local function doHardcoverFindBook(token, title, author, lang, identifiers)
    -- 1. The file's own identifiers: an exact answer, no scoring.
    local ids = parseBookIdentifiers(identifiers)
    if ids.hardcover_id or ids.isbn13[1] or ids.isbn10[1] or ids.asin[1] then
        local bid, bt, ba, berr, branked, _bc, bunreach, bed = doHardcoverFindByIdentifiers(token, ids, lang)
        if bunreach then return nil, nil, nil, berr, nil, false, true end
        if bid then
            debugLog(string.format("[hc] identifier match: %s -> %s by %s (edition %s, %s pages)", tostring(title), tostring(bt),
                tostring(ba), tostring(bed and bed.id), tostring(bed and bed.pages)))
            return bid, bt, ba, nil, branked, true, false, bed
        end
        debugLog("[hc] identifiers not on Hardcover; trying the title search")
    end
    -- 2. Title search.
    local data, err = doHardcoverGraphQL(token, [[
        query Search($q: String!) {
            search(query: $q, query_type: "Book", per_page: 5) { ids results }
        }
    ]], { q = title })
    -- Seventh value: true when Hardcover could not be reached at all (offline,
    -- DNS, timeout) as opposed to answering with nothing. Callers keep the
    -- book queued on the former and only park it for review on the latter.
    if not data then return nil, nil, nil, err, nil, false, true end
    local search = data.search
    local ids = search and search.ids

    -- Normalized candidate: { id = number, title = string, names = {string,...} }
    local candidates = {}
    local hits = search and search.results and search.results.hits
    if type(hits) == "table" then
        for i = 1, math.min(#hits, 5) do
            local doc = hits[i] and hits[i].document
            -- document.id is a STRING ("427473") in the search index; every
            -- mutation downstream takes an Int.
            local id = doc and tonumber(doc.id)
            if id and doc.title then
                local names = {}
                for _, n in ipairs(doc.author_names or {}) do
                    if type(n) == "string" then names[#names + 1] = n end
                end
                candidates[#candidates + 1] = { id = id, title = doc.title, names = names,
                    -- Both decide confidence below: an omnibus is flagged
                    -- compilation, and Hardcover's near-empty duplicate entries
                    -- have a handful of readers where the real one has thousands.
                    compilation = (doc.compilation == true), users = tonumber(doc.users_count) or 0 }
            end
        end
    end

    -- Fallback if the search index ever stops returning usable documents:
    -- one batched query for every id, not the old one-at-a-time loop.
    if #candidates == 0 and ids and ids[1] then
        local want = {}
        for i = 1, math.min(#ids, 5) do want[i] = ids[i] end
        local bd = doHardcoverGraphQL(token, [[
            query Books($ids: [Int!]!) {
                books(where: { id: { _in: $ids } }) {
                    id title contributions { contribution author { name } }
                }
            }
        ]], { ids = want })
        local by_id = {}
        for _, b in ipairs((bd and bd.books) or {}) do by_id[b.id] = b end
        -- books() comes back ordered by id, NOT by relevance -- walk `want`
        -- so the search's own ranking survives.
        for i = 1, #want do
            local b = by_id[want[i]]
            if b then
                local names = {}
                for _, c in ipairs(b.contributions or {}) do
                    -- Contributors tagged "Author" go first: this same "Run"
                    -- audiobook lists its narrator (Phil Gigante) among the
                    -- contributions, so taking the listed order as-is would
                    -- report the wrong author. Untyped entries count as
                    -- authors, matching entries that were never tagged.
                    if c.author and c.author.name then
                        if c.contribution == nil or c.contribution == "Author" then
                            table.insert(names, 1, c.author.name)
                        else
                            names[#names + 1] = c.author.name
                        end
                    end
                end
                candidates[#candidates + 1] = { id = b.id, title = b.title, names = names, compilation = false, users = 0 }
            end
        end
    end

    if #candidates == 0 then
        return nil, nil, nil, _("No matching book found on Hardcover."), {}, false, false
    end

    -- Language preference. The search index carries no language at all; it
    -- lives on editions. One batched query asks, for every candidate, whether
    -- ANY edition exists in the preferred language, and candidates without
    -- one are dropped -- but only when at least one candidate has one, so a
    -- book Hardcover only knows in another language is never lost. Measured:
    -- for "The Three-Body Problem" the real entry has 101 editions with
    -- English; the four near-empty duplicates ahead of it have none.
    if lang and lang ~= "" and #candidates > 1 then
        local ids = {}
        for i, c in ipairs(candidates) do ids[i] = c.id end
        local ld = doHardcoverGraphQL(token, [[
            query Lang($ids: [Int!]!, $lang: String!) {
                books(where: { id: { _in: $ids } }) {
                    id
                    editions(where: { language: { code2: { _eq: $lang } } }, limit: 1) { id }
                }
            }
        ]], { ids = ids, lang = lang })
        if ld and type(ld.books) == "table" then
            local has = {}
            for _, b in ipairs(ld.books) do
                if type(b.editions) == "table" and b.editions[1] then has[b.id] = true end
            end
            local kept = {}
            for _, c in ipairs(candidates) do if has[c.id] then kept[#kept + 1] = c end end
            if #kept > 0 and #kept < #candidates then
                debugLog(string.format("[hardcover] language %s: kept %d of %d candidates", lang, #kept, #candidates))
                candidates = kept
            end
        end
    end

    -- Score every candidate and pick the best; report whether that pick is
    -- confident enough to sync silently. Confident means: the author matches
    -- (when the file has one), the title matches after normalisation
    -- (case, punctuation, a subtitle after ":", a leading article), and the
    -- candidate is not an omnibus unless the file's own title says it is
    -- one. Anything less goes to the review list instead of Hardcover.
    local function norm(t)
        t = (t or ""):lower():gsub("\u{2019}", "'"):gsub("\u{2018}", "'"):gsub("`", "'")
        t = t:gsub("%s*:.*$", "")
        -- "(Forward collection)", "[Kindle Edition]": tags, not title.
        t = t:gsub("%b()", " "):gsub("%b[]", " ")
        t = t:gsub("[^%w%s']", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
        t = t:gsub("^the ", ""):gsub("^an ", ""):gsub("^a ", "")
        return t
    end
    -- "The Expanse: Leviathan Wakes" and "The Expanse: Caliban's War" are the
    -- same title once the part after the colon is dropped, and the more-read
    -- sibling then won silently. So that part counts when both sides have
    -- one: equal, or one a shortened form of the other ("A Brief History" /
    -- "A Brief History of Humankind"). A subtitle on one side only still
    -- matches, as before.
    local function tail(t)
        local rest = (t or ""):match(":(.*)$")
        if not rest then return "" end
        return norm((rest:gsub(":", " ")))
    end
    local function sameTitle(a, b)
        local ha, hb = norm(a), norm(b)
        if ha == "" or ha ~= hb then return false end
        local ta, tb = tail(a), tail(b)
        if ta == "" or tb == "" or ta == tb then return true end
        if #ta > #tb then ta, tb = tb, ta end
        return tb:sub(1, #ta + 1) == ta .. " "
    end
    local want = norm(title)
    local want_tail = tail(title)
    local lt = (title or ""):lower()
    local local_omnibus = lt:find("omnibus", 1, true) or lt:find("complete", 1, true) or lt:find("collection", 1, true)
        or lt:find("novels", 1, true) or lt:find("trilogy", 1, true) or lt:find("box set", 1, true) or lt:find("books 1", 1, true)
    -- The file may credit several people -- KOReader joins them with newlines,
    -- other tools with ";", "&" or "and" -- and 1984 on the Kindle credits
    -- its editor after Orwell. Taking the last word of the whole field gave
    -- the editor's surname, which matched nothing, and a plainly right book
    -- went to review. So: every credited person's surname counts, and a
    -- candidate that carries any of them is an author hit. Surname only,
    -- matching releaseRelevanceScore's convention elsewhere in this file --
    -- robust to "Blake Crouch" vs "Crouch, Blake".
    local surnames = {}
    for person in ((author or "") .. "\n"):gmatch("([^\n;&]+)") do
        person = person:gsub("%s+and%s+", "\n")
        for one in (person .. "\n"):gmatch("([^\n]+)") do
            local sn = one:match("(%S+)%s*$")
            if sn then
                sn = sn:lower():gsub("[%.,]+$", "")
                -- "unknown author", "Anonymous", "Various": not surnames. The
                -- Kindle's 1984 credits "George Orwell\nunknown author".
                local generic = { jr = true, sr = true, phd = true, md = true, author = true, unknown = true,
                                  anonymous = true, various = true, editor = true, translator = true, illustrator = true }
                if #sn > 1 and not generic[sn] then surnames[#surnames + 1] = sn end
            end
        end
    end
    local surname = surnames[1]
    for i2, c in ipairs(candidates) do
        local score = -0.01 * i2                       -- search order breaks ties
        c.author_hit = nil
        if surname then
            for _, n in ipairs(c.names) do
                local nl = n:lower()
                for _, sn in ipairs(surnames) do
                    if nl:find(sn, 1, true) then c.author_hit = n; break end
                end
                if c.author_hit then break end
            end
        end
        if c.author_hit then score = score + 3 end
        local have = norm(c.title)
        c.title_exact = sameTitle(title, c.title)
        c.title_tail = tail(c.title)
        if c.title_exact then score = score + 3
        elseif want ~= "" and have ~= "" and (have:find(want, 1, true) or want:find(have, 1, true)) then score = score + 1 end
        if c.compilation then score = score + (local_omnibus and 1 or -2) end
        score = score + math.log10((c.users or 0) + 1) * 0.5
        c.score = score
    end
    table.sort(candidates, function(a, b) return a.score > b.score end)
    local chosen = candidates[1]
    local confident = chosen.title_exact and not (chosen.compilation and not local_omnibus)
        and ((surname and chosen.author_hit ~= nil) or (not surname and (chosen.users or 0) >= 50))
    -- A bare series name ("The Expanse") fits every "The Expanse: ..." book
    -- equally: when the file's title has nothing after a colon and the
    -- matching candidates disagree there, nothing says which one it is.
    if confident and want_tail == "" then
        for _, c in ipairs(candidates) do
            -- (only a rival by the same author counts: a study guide or a
            -- summary by someone else is no reason to ask)
            if c ~= chosen and c.title_exact and c.title_tail ~= chosen.title_tail
                and c.title_tail ~= "" and chosen.title_tail ~= ""
                and (c.author_hit ~= nil) == (chosen.author_hit ~= nil) then
                confident = false
                break
            end
        end
    end

    -- The full ranked list travels along so the review list can offer the
    -- alternatives; confidence is the sixth value. users (readers/shelved
    -- count) rides along too -- not read by the manual review picker, only
    -- by the "no confident match yet, but link somewhere useful anyway"
    -- fallback in registerFileDialogButtons, which re-sorts purely by this
    -- rather than the blended title/author/compilation score above: a good
    -- proxy for "which of these is actually the real book" even when the
    -- match isn't firm enough to trust for automatic progress/rating sync.
    local ranked = {}
    for i2, c in ipairs(candidates) do
        ranked[i2] = { id = c.id, title = c.title, author = c.author_hit or c.names[1], users = c.users or 0 }
    end

    -- 3. Not sure? Ask Open Library for the work by title+author and let its
    -- ISBNs settle it on Hardcover. Only its own exact-title, author-matching
    -- work counts; anything else keeps the review verdict.
    if not confident then
        local docs = doOpenLibraryIsbns(title, author)
        for _, d in ipairs(docs or {}) do
            local ok_title = sameTitle(title, d.title)
            -- Open Library's primary author name may be the native script
            -- ("Όμηρος"); its alternative names carry the Latin forms ("Homer").
            local ok_author = (#surnames == 0)
            local function author_hit(list)
                for _, n in ipairs(list or {}) do
                    for _, sn in ipairs(surnames) do if type(n) == "string" and n:lower():find(sn, 1, true) then return true end end
                end
                return false
            end
            if author_hit(d.author_name) or author_hit(d.author_alternative_name) then ok_author = true end
            if ok_title and ok_author and type(d.isbn) == "table" then
                local list = {}
                for _, v in ipairs(d.isbn) do if #list < 20 and type(v) == "string" and #v == 13 then list[#list + 1] = v end end
                if #list > 0 then
                    local bid, bt, ba, _berr, branked, _bc, bunreach, bed = doHardcoverFindByIdentifiers(token, { isbn13 = list, isbn10 = {}, asin = {} }, lang)
                    if bid and not bunreach then
                        debugLog(string.format("[hc] Open Library confirmed %s -> %s by %s via ISBN", tostring(title), tostring(bt), tostring(ba)))
                        return bid, bt, ba, nil, branked, true, false, bed
                    end
                end
                break
            end
        end
    end
    return chosen.id, chosen.title, chosen.author_hit or chosen.names[1], nil, ranked, confident and true or false
end
-- END HARDCOVER MATCH BLOCK

-- How many author matches to offer the reader to choose from. Hardcover's
-- search ranks by relevance, so the real author is usually first, but the
-- top hit is often a study-guide/"summary of" account instead -- letting the
-- reader pick (with a book count to tell a 102-book author from a 1-book
-- imitator) is far more forgiving than blindly following hit #1.
HC.HARDCOVER_AUTHOR_MATCH_LIMIT = 12

-- Returns an ordered list of { id, name, books_count } candidates (relevance
-- order preserved), an empty list when nothing matched, or nil + an error.
function HC.doHardcoverFindAuthors(token, name, limit)
    limit = limit or HC.HARDCOVER_AUTHOR_MATCH_LIMIT
    local search_data, err = doHardcoverGraphQL(token, [[
        query Search($q: String!, $n: Int!) {
            search(query: $q, query_type: "Author", per_page: $n) { ids }
        }
    ]], { q = name, n = limit })
    if not search_data then return nil, err end
    local ids = search_data.search and search_data.search.ids
    if not ids or not ids[1] then
        return {}, nil
    end
    -- Search may hand ids back as strings or numbers; the authors query wants
    -- Ints. Coerce and cap to the limit, keeping the relevance order.
    local id_list = {}
    for _, v in ipairs(ids) do
        local n = tonumber(v)
        if n then
            id_list[#id_list + 1] = n
            if #id_list >= limit then break end
        end
    end
    if not id_list[1] then return {}, nil end

    -- One round trip for display names plus a disambiguating book count.
    local detail, lookup_err = doHardcoverGraphQL(token, [[
        query AuthorsByIds($ids: [Int!]!) {
            authors(where: { id: { _in: $ids } }) { id name books_count }
        }
    ]], { ids = id_list })
    if not detail or not detail.authors then
        return nil, lookup_err or _("Found matches but couldn't fetch their details.")
    end
    local by_id = {}
    for _, a in ipairs(detail.authors) do by_id[a.id] = a end

    local results = {}
    for _, id in ipairs(id_list) do
        local a = by_id[id]
        if a and a.name and a.name ~= "" then
            results[#results + 1] = { id = id, name = a.name, books_count = a.books_count or 0 }
        end
    end
    return results, nil
end

local function doHardcoverSetStatus(token, book_id, status_id, edition_id)
    -- edition_id: the file's own edition when an identifier named it, so the
    -- page count progress is recorded against is the file's. Only on first
    -- add -- a book the user already shelved keeps their edition.
    local data, err = doHardcoverGraphQL(token, [[
        mutation SetStatus($book_id: Int!, $status_id: Int!, $edition_id: Int) {
            insert_user_book(object: { book_id: $book_id, status_id: $status_id, edition_id: $edition_id }) {
                id
                error
            }
        }
    ]], { book_id = book_id, status_id = status_id, edition_id = edition_id })
    if not data then return false, err end
    local result = data.insert_user_book
    if not result or result.error then
        return false, (result and result.error) or _("Hardcover didn't confirm the update.")
    end
    return true
end

-- The user's relationship to a Hardcover book: the user_book row with its
-- edition and latest read, or nil if the book isn't on their shelf yet.
local function doHardcoverGetUserBook(token, book_id)
    local data, err = doHardcoverGraphQL(token, [[
        query UB($id: Int!) {
            me {
                user_books(where: { book_id: { _eq: $id } }, limit: 1) {
                    id
                    status_id
                    edition { id pages }
                    user_book_reads(order_by: { id: desc }, limit: 1) {
                        id progress_pages edition_id finished_at
                    }
                }
            }
        }
    ]], { id = book_id })
    if not data then return nil, err end
    local me = data.me
    return me and me[1] and me[1].user_books and me[1].user_books[1]  -- may be nil
end

-- Pushes reading progress (percent, 0..1) to Hardcover for a resolved book_id.
-- Converts to the edition's page count so KOReader's own pagination doesn't
-- matter -- 42% of a 352-page edition is recorded as page 148, matching what
-- Hardcover shows. Auto-marks the book currently-reading if it isn't already,
-- and never downgrades a book already marked read.
local function doHardcoverPushProgress(token, book_id, percent, edition_id)
    local ub, err = doHardcoverGetUserBook(token, book_id)
    if err then return false, err end
    if not ub or (ub.status_id ~= 2 and ub.status_id ~= 3) then
        local ok, serr = doHardcoverSetStatus(token, book_id, 2, edition_id)  -- 2 = currently reading
        if not ok then return false, serr end
        -- Hardcover's read-after-write lags: on the phone the re-read 300 ms
        -- after a successful insert still came back empty and the push was
        -- retried 40 s later. Give it a moment, twice, before giving up.
        -- Only ever runs on a book's first sync.
        local util = require("ffi/util")
        for attempt = 1, 3 do
            ub = doHardcoverGetUserBook(token, book_id)
            if ub then break end
            if attempt < 3 then util.sleep(1) end
        end
        if not ub then return false, _("Couldn't mark the book currently reading on Hardcover.") end
    end
    local edition = ub.edition
    local pages = edition and tonumber(edition.pages)
    if not edition or not pages or pages <= 0 then
        -- Third value is a reason code, not text: callers use it to tell this
        -- PERMANENT failure (nothing the device can fix) from a transient one,
        -- without matching on a translated message.
        return false, _("Hardcover has no page count for this edition -- can't record progress."), "no_pages"
    end
    local progress_pages = math.floor(percent * pages + 0.5)
    if progress_pages < 1 then progress_pages = 1 end
    if progress_pages > pages then progress_pages = pages end
    local read = ub.user_book_reads and ub.user_book_reads[1]
    if read and not read.finished_at then
        local data, uerr = doHardcoverGraphQL(token, [[
            mutation UpdRead($id: Int!, $p: Int!) {
                update_user_book_read(id: $id, object: { progress_pages: $p }) { id error }
            }
        ]], { id = read.id, p = progress_pages })
        local r = data and data.update_user_book_read
        if not r or r.error then return false, (r and r.error) or uerr or _("Hardcover didn't confirm the progress update.") end
    else
        local data, ierr = doHardcoverGraphQL(token, [[
            mutation InsRead($ubid: Int!, $eid: Int!, $p: Int!, $d: date!) {
                insert_user_book_read(user_book_id: $ubid, user_book_read: { edition_id: $eid, progress_pages: $p, started_at: $d }) { id error }
            }
        ]], { ubid = ub.id, eid = edition.id, p = progress_pages, d = os.date("!%Y-%m-%d") })
        local r = data and data.insert_user_book_read
        if not r or r.error then return false, (r and r.error) or ierr or _("Hardcover didn't confirm the new reading record.") end
    end
    return true, progress_pages, pages
end

-- Marks a book Read and records when -- and optionally how -- it was rated,
-- in one call. Deliberately separate from doHardcoverPushProgress: that
-- function only ever ratchets forward (never downgrades, never touches
-- finished_at) and is reached on every ordinary sync. This one is reached
-- only after KOReader's own "Book status: Finished" action (see
-- captureReadingProgress), which is a real statement of intent the plugin
-- should not try to infer from a percent threshold.
--
-- A genuine re-read is handled for free: Hardcover models each read-through
-- as its own user_book_read row, and the one already on file has its own
-- finished_at set from the PREVIOUS completion, so this falls through to
-- inserting a new row rather than overwriting it -- the caller only needs to
-- avoid calling this twice for the SAME completion (see finished_date /
-- finished_synced_date at the call site).
--
-- rating: 1-5 or nil, matching KOReader's own summary.rating scale.
-- review: a string or nil.
--
-- NEEDS LIVE VERIFICATION (device was offline this session): neither the
-- update_user_book/rating mutation nor the review field below has been
-- round-tripped against api.hardcover.app -- the review field name in
-- particular is a plain guess, with zero prior schema signal, unlike
-- rating (at least inferable from the app's own UI). Every other mutation
-- in this file was shaped by live introspection or trial against the real
-- schema first; these two were not. Kept as two SEPARATE calls rather than
-- one combined mutation on purpose: if one field name is wrong, the other
-- can still succeed and say so independently, which is more useful signal
-- from a live test than an all-or-nothing failure.
local function doHardcoverMarkFinished(token, book_id, edition_id, finished_date, rating, review)
    local ub, err = doHardcoverGetUserBook(token, book_id)
    if err then return false, err end
    if not ub or ub.status_id ~= 3 then
        local ok, serr = doHardcoverSetStatus(token, book_id, 3, edition_id)
        if not ok then return false, serr end
        -- Same read-after-write lag as doHardcoverPushProgress's first-sync
        -- path -- see its comment for the measured numbers.
        local util = require("ffi/util")
        for attempt = 1, 3 do
            ub = doHardcoverGetUserBook(token, book_id)
            if ub then break end
            if attempt < 3 then util.sleep(1) end
        end
        if not ub then return false, _("Couldn't mark the book Read on Hardcover.") end
    end
    local edition = ub.edition
    local pages = edition and tonumber(edition.pages)
    local d = (type(finished_date) == "string" and finished_date ~= "") and finished_date or os.date("!%Y-%m-%d")
    local read = ub.user_book_reads and ub.user_book_reads[1]
    if read and not read.finished_at then
        local data, uerr = doHardcoverGraphQL(token, [[
            mutation FinishRead($id: Int!, $p: Int, $d: date!) {
                update_user_book_read(id: $id, object: { progress_pages: $p, finished_at: $d }) { id error }
            }
        ]], { id = read.id, p = pages, d = d })
        local r = data and data.update_user_book_read
        if not r or r.error then return false, (r and r.error) or uerr or _("Hardcover didn't confirm the finish date.") end
    elseif edition then
        local data, ierr = doHardcoverGraphQL(token, [[
            mutation FinishNewRead($ubid: Int!, $eid: Int!, $p: Int, $d1: date!, $d2: date!) {
                insert_user_book_read(user_book_id: $ubid, user_book_read: { edition_id: $eid, progress_pages: $p, started_at: $d1, finished_at: $d2 }) { id error }
            }
        ]], { ubid = ub.id, eid = edition.id, p = pages, d1 = d, d2 = d })
        local r = data and data.insert_user_book_read
        if not r or r.error then return false, (r and r.error) or ierr or _("Hardcover didn't confirm the finish date.") end
    end
    -- Neither of these undoes the Read status/date above -- that part is
    -- already confirmed good -- so a failure here is reported back, not
    -- returned as an overall failure. Both are attempted even if one fails.
    local soft_err
    if rating then
        local data, rerr = doHardcoverGraphQL(token, [[
            mutation RateBook($id: Int!, $r: numeric!) {
                update_user_book(id: $id, object: { rating: $r }) { id error }
            }
        ]], { id = ub.id, r = rating })
        local r = data and data.update_user_book
        if not r or r.error then soft_err = (r and r.error) or rerr or _("the rating didn't save") end
    end
    if review then
        local data, verr = doHardcoverGraphQL(token, [[
            mutation ReviewBook($id: Int!, $rev: String!) {
                update_user_book(id: $id, object: { review: $rev }) { id error }
            }
        ]], { id = ub.id, rev = review })
        local r = data and data.update_user_book
        if not r or r.error then
            local msg = (r and r.error) or verr or _("the review didn't save")
            soft_err = soft_err and (soft_err .. "; " .. msg) or msg
        end
    end
    if soft_err then return true, T(_("Marked Read, but %1."), soft_err) end
    return true
end

-- One-field lookup for the public book page's URL, used only to build the
-- "scan to review" QR code shown after a book is marked Read. Kept separate
-- from doHardcoverFindBook: the search index results it scores candidates
-- from carry no slug at all, and no other caller of book_id has ever needed
-- one before this.
local function doHardcoverGetBookSlug(token, book_id)
    local data, err = doHardcoverGraphQL(token, [[
        query BookSlug($id: Int!) {
            books(where: { id: { _eq: $id } }, limit: 1) { slug }
        }
    ]], { id = book_id })
    if not data then return nil, err end
    local b = data.books and data.books[1]
    return b and b.slug, nil
end

function HC.doHardcoverFollowAuthor(token, author_id)
    local data, err = doHardcoverGraphQL(token, [[
        mutation FollowAuthor($id: Int!) {
            insert_follow(followable_id: $id, followable_type: "Author") { id }
        }
    ]], { id = author_id })
    if not data then return false, err end
    if not data.insert_follow or not data.insert_follow.id then
        return false, _("Hardcover didn't confirm the follow.")
    end
    return true
end

-- Lists authors currently followed on Hardcover -- read fresh every time
-- rather than mirrored locally, so a follow made on hardcover.app's own
-- website (or via the long-press action below) shows up immediately with
-- nothing to keep in sync. `me`/`authors` are array-returning root fields on
-- this schema (confirmed live: a plain `{me{id}}` query returned
-- `{"me":[{"id":...}]}`), not single objects -- indexing [1] is required.
function HC.doHardcoverListFollowedAuthors(token)
    local data, err = doHardcoverGraphQL(token, [[
        query FollowedAuthors {
            me {
                follows(where: {followable_type: {_eq: "Author"}}, order_by: {author: {name: asc}}) {
                    author { id name books_count cached_image }
                }
            }
        }
    ]], {})
    if not data then return nil, err end
    local me = data.me and data.me[1]
    local follows = me and me.follows
    if not follows then return {} end
    local authors = {}
    for _, f in ipairs(follows) do
        if f.author then
            table.insert(authors, {
                id = f.author.id,
                name = f.author.name,
                books_count = f.author.books_count,
                cover_url = type(f.author.cached_image) == "table" and f.author.cached_image.url or nil,
            })
        end
    end
    return authors
end

-- Thousands-comma grouping for Hardcover's raw GraphQL numbers (unlike the
-- Shelfmark-server-side Hardcover provider, which pre-formats these as
-- strings before this plugin ever sees them via /api/metadata/search).
local function formatCount(n)
    if type(n) ~= "number" then return tostring(n) end
    local out = tostring(math.floor(n)):reverse():gsub("(%d%d%d)", "%1,"):reverse()
    if out:sub(1, 1) == "," then out = out:sub(2) end
    return out
end

-- An author's full bibliography, paginated. Query shape (the
-- canonical_id/state filters and the nested book-scoped order_by) copied
-- verbatim from calibrain/shelfmark's own production Hardcover provider
-- (shelfmark/metadata_providers/hardcover.py) rather than guessed, since
-- that's the same account/API this plugin's own annas_download_key-style
-- server integration already relies on for "Most popular". Returns each
-- book already shaped the way describeBook/describeMetrics/browseReleases
-- expect from any other source (title/authors/publish_year/display_fields/
-- provider/provider_id) -- see the note above doSearch's book_data shape.
function HC.doHardcoverAuthorBibliography(token, author_id, limit, offset)
    local data, err = doHardcoverGraphQL(token, [[
        query AuthorBooks($authorId: Int!, $limit: Int!, $offset: Int!) {
            authors(where: {id: {_eq: $authorId}}, limit: 1) {
                name
                contributions(
                    where: {
                        contributable_type: {_eq: "Book"}
                        book: { canonical_id: {_is_null: true}, state: {_in: ["normalized", "normalizing"]}, compilation: {_eq: false} }
                    }
                    order_by: [
                        {book: {users_count: desc_nulls_last}},
                        {book: {ratings_count: desc_nulls_last}},
                        {book: {id: asc}}
                    ]
                    limit: $limit
                    offset: $offset
                ) {
                    book {
                        id
                        title
                        release_year
                        release_date
                        rating
                        ratings_count
                        users_count
                        cached_image
                        contributions(where: {contribution: {_eq: "Author"}}) { author { name } }
                    }
                }
                contributions_aggregate(
                    where: {
                        contributable_type: {_eq: "Book"}
                        book: { canonical_id: {_is_null: true}, state: {_in: ["normalized", "normalizing"]}, compilation: {_eq: false} }
                    }
                ) { aggregate { count } }
            }
        }
    ]], { authorId = author_id, limit = limit, offset = offset })
    if not data then return nil, nil, nil, err end
    local author = data.authors and data.authors[1]
    if not author then return nil, nil, nil, _("Author not found on Hardcover.") end

    -- Safety net alongside the compilation:false filter above -- cheap
    -- insurance against any other duplicate source (a book credited to this
    -- author under more than one contribution row, translated editions that
    -- slip past canonical_id, etc.) rather than a fix for a specific known
    -- cause.
    local seen_ids = {}
    local books = {}
    for _, c in ipairs(author.contributions or {}) do
        local b = c.book
        if b and not seen_ids[b.id] then
            seen_ids[b.id] = true
            local authors = {}
            for _, bc in ipairs(b.contributions or {}) do
                if bc.author and bc.author.name then table.insert(authors, bc.author.name) end
            end
            if #authors == 0 then authors = { author.name } end

            -- Same type-checked pattern doSearch's describeYear already uses:
            -- a missing value decodes as KOReader's JSON-null sentinel, which
            -- is truthy but not a number.
            local publish_year = nil
            if type(b.release_year) == "number" then
                publish_year = b.release_year
            elseif type(b.release_date) == "string" then
                local y = b.release_date:match("^(%d%d%d%d)")
                if y then publish_year = tonumber(y) end
            end

            local display_fields = {}
            if type(b.rating) == "number" then
                local rating_str = string.format("%.1f", b.rating)
                if type(b.ratings_count) == "number" and b.ratings_count > 0 then
                    rating_str = rating_str .. " (" .. formatCount(b.ratings_count) .. ")"
                end
                table.insert(display_fields, { label = "Rating", value = rating_str })
            end
            if type(b.users_count) == "number" and b.users_count > 0 then
                table.insert(display_fields, { label = "Readers", value = formatCount(b.users_count) })
            end

            table.insert(books, {
                title = b.title,
                authors = authors,
                publish_year = publish_year,
                display_fields = display_fields,
                cover_url = type(b.cached_image) == "table" and b.cached_image.url or nil,
                provider = "hardcover",
                provider_id = tostring(b.id),
            })
        end
    end

    local total = author.contributions_aggregate
        and author.contributions_aggregate.aggregate
        and author.contributions_aggregate.aggregate.count
        or #books
    return books, total, author.name
end

-- The lists the DEVICE's Hardcover account owns or follows -- read with the
-- device's own token, never the Shelfmark server's connection.
--
-- The previous browseHardcoverLists went through the server
-- (/api/metadata/field-options?provider=hardcover&field=hardcover_list), which
-- resolves with whatever account the server is connected to. On a shared
-- server that means every Kindle saw the SERVER OWNER's lists, not its own
-- owner's. Lists are personal in a way "Most Popular" is not, so they follow
-- the same rule as followed authors: the token in this device's Settings.
--
-- Returns { {id, name, books_count, group}, ... } -- group is "Mine" for the
-- account's own lists and the owner's username for followed ones -- an empty
-- table when the account owns and follows nothing, or nil + error.
-- The four Hardcover status shelves, in Hardcover's own status_id order.
-- 4 is unused upstream; 5 is "Did Not Finish".
HC.HARDCOVER_SHELVES = {
    { status_id = 1, name = "Want to Read" },
    { status_id = 2, name = "Currently Reading" },
    { status_id = 3, name = "Read" },
    { status_id = 5, name = "Did Not Finish" },
}

-- Shelves first (they are what people actually mean by "my lists"), then own
-- lists, then followed. Entries carry kind="status" or kind="list" so the
-- renderer can dispatch without a second lookup.
function HC.doHardcoverListLists(token)
    local data, err = doHardcoverGraphQL(token, [[
        query MyLists {
            me {
                want_to_read: user_books_aggregate(where: {status_id: {_eq: 1}}) { aggregate { count(columns: [book_id], distinct: true) } }
                currently_reading: user_books_aggregate(where: {status_id: {_eq: 2}}) { aggregate { count(columns: [book_id], distinct: true) } }
                read: user_books_aggregate(where: {status_id: {_eq: 3}}) { aggregate { count(columns: [book_id], distinct: true) } }
                did_not_finish: user_books_aggregate(where: {status_id: {_eq: 5}}) { aggregate { count(columns: [book_id], distinct: true) } }
                lists(order_by: {name: asc}) { id name books_count }
                followed_lists {
                    list { id name books_count user { username } }
                }
            }
        }
    ]], {})
    if not data then return nil, err end
    local me = data.me and data.me[1]
    if not me then return {} end
    local out = {}
    local counts = { [1] = me.want_to_read, [2] = me.currently_reading, [3] = me.read, [5] = me.did_not_finish }
    for _idx, shelf in ipairs(HC.HARDCOVER_SHELVES) do
        local agg = counts[shelf.status_id]
        local n = agg and agg.aggregate and agg.aggregate.count
        out[#out + 1] = {
            kind = "status", status_id = shelf.status_id, name = _(shelf.name),
            books_count = type(n) == "number" and n or nil, group = _("Shelves"),
        }
    end
    local seen = {}
    for _idx, l in ipairs(me.lists or {}) do
        if l and l.id and not seen[l.id] then
            seen[l.id] = true
            out[#out + 1] = { kind = "list", id = l.id, name = l.name, books_count = l.books_count, group = _("Mine") }
        end
    end
    for _idx, f in ipairs(me.followed_lists or {}) do
        local l = f and f.list
        if l and l.id and not seen[l.id] then
            seen[l.id] = true
            out[#out + 1] = {
                kind = "list", id = l.id, name = l.name, books_count = l.books_count,
                group = (type(l.user) == "table" and l.user.username) or nil,
            }
        end
    end
    return out
end

-- One page of a list's books, in the list's own order. Same record shape as
-- HC.doHardcoverAuthorBibliography so the same renderer and release lookup work
-- unchanged. Returns books, total, list_name, or nil x3 + error.
function HC.doHardcoverListBooks(token, list_id, limit, offset)
    local data, err = doHardcoverGraphQL(token, [[
        query ListBooks($id: Int!, $limit: Int!, $offset: Int!) {
            lists_by_pk(id: $id) {
                name
                list_books(order_by: {position: asc}, limit: $limit, offset: $offset) {
                    book {
                        id
                        title
                        release_year
                        release_date
                        rating
                        ratings_count
                        users_count
                        cached_image
                        contributions(where: {contribution: {_eq: "Author"}}) { author { name } }
                    }
                }
                list_books_aggregate { aggregate { count } }
            }
        }
    ]], { id = list_id, limit = limit, offset = offset })
    if not data then return nil, nil, nil, err end
    local list = data.lists_by_pk
    if not list then return nil, nil, nil, _("List not found on Hardcover.") end

    local seen_ids, books = {}, {}
    for _idx, lb in ipairs(list.list_books or {}) do
        local b = lb and lb.book
        if b and b.id and not seen_ids[b.id] then
            seen_ids[b.id] = true
            local authors = {}
            for _idx, bc in ipairs(b.contributions or {}) do
                if bc.author and bc.author.name then table.insert(authors, bc.author.name) end
            end

            local publish_year = nil
            if type(b.release_year) == "number" then
                publish_year = b.release_year
            elseif type(b.release_date) == "string" then
                local y = b.release_date:match("^(%d%d%d%d)")
                if y then publish_year = tonumber(y) end
            end

            local display_fields = {}
            if type(b.rating) == "number" then
                local rating_str = string.format("%.1f", b.rating)
                if type(b.ratings_count) == "number" and b.ratings_count > 0 then
                    rating_str = rating_str .. " (" .. formatCount(b.ratings_count) .. ")"
                end
                table.insert(display_fields, { label = "Rating", value = rating_str })
            end
            if type(b.users_count) == "number" and b.users_count > 0 then
                table.insert(display_fields, { label = "Readers", value = formatCount(b.users_count) })
            end

            table.insert(books, {
                title = b.title,
                authors = authors,
                publish_year = publish_year,
                display_fields = display_fields,
                cover_url = type(b.cached_image) == "table" and b.cached_image.url or nil,
                provider = "hardcover",
                provider_id = tostring(b.id),
            })
        end
    end

    local total = list.list_books_aggregate
        and list.list_books_aggregate.aggregate
        and list.list_books_aggregate.aggregate.count
        or #books
    return books, total, list.name
end

-- Finds, for each given Hardcover book id, whichever sibling edition
-- (grouped by canonical_id) actually has the most readers -- some
-- editions logged as "Currently Reading"/"Read" carry no cover at all or
-- a negligible reader count next to a far more popular edition of the
-- exact same book (confirmed live: Blake Crouch's "Run" alone has 369
-- users; three other editions of the same book have 0, none of them
-- logged). Two batched queries regardless of how many ids are given --
-- this runs once over a whole status list, not once per book, from
-- doSearch's prefer_popular_edition path.
--
-- Returns a map of id (number) -> {title=, cover_url=} for entries whose
-- winning edition differs from the one passed in; an id that's already
-- the most popular in its own group is simply absent from the result, for
-- the caller to leave untouched.
function HC.doHardcoverBestEditions(token, provider_ids)
    if #provider_ids == 0 then return {} end
    local canon_data = doHardcoverGraphQL(token, [[
        query CanonIds($ids: [Int!]) {
            books(where: {id: {_in: $ids}}) { id canonical_id }
        }
    ]], { ids = provider_ids })
    if not canon_data or not canon_data.books then return {} end

    -- canonical_id is Hardcover's null sentinel (already normalized to
    -- `false` by doHardcoverGraphQL's own stripJsonNull) when a book
    -- already is the canonical record -- its own id is then the group to
    -- search for siblings.
    local group_ids_set = {}
    local id_to_group = {}
    for _, b in ipairs(canon_data.books) do
        local group_id = (type(b.canonical_id) == "number") and b.canonical_id or b.id
        id_to_group[b.id] = group_id
        group_ids_set[group_id] = true
    end
    local group_ids = {}
    for id in pairs(group_ids_set) do table.insert(group_ids, id) end
    if #group_ids == 0 then return {} end

    local sib_data = doHardcoverGraphQL(token, [[
        query Siblings($ids: [Int!]) {
            books(where: {_or: [{id: {_in: $ids}}, {canonical_id: {_in: $ids}}]}) {
                id
                canonical_id
                title
                users_count
                cached_image
            }
        }
    ]], { ids = group_ids })
    if not sib_data or not sib_data.books then return {} end

    -- Best (highest users_count) book per group.
    local best_by_group = {}
    for _, b in ipairs(sib_data.books) do
        local group_id = (type(b.canonical_id) == "number") and b.canonical_id or b.id
        local users_count = type(b.users_count) == "number" and b.users_count or 0
        local current = best_by_group[group_id]
        if not current or users_count > current.users_count then
            best_by_group[group_id] = {
                id = b.id,
                title = b.title,
                users_count = users_count,
                cover_url = type(b.cached_image) == "table" and b.cached_image.url or nil,
            }
        end
    end

    local result = {}
    for _, original_id in ipairs(provider_ids) do
        local group_id = id_to_group[original_id]
        local best = group_id and best_by_group[group_id]
        if best and best.id ~= original_id then
            result[original_id] = { title = best.title, cover_url = best.cover_url }
        end
    end
    return result
end

-- ===== long-press-on-cover Hardcover actions (FileManager extension) =====
--
-- FileManager:addFileDialogButtons is a real, first-class KOReader
-- extension point -- confirmed live against this device's own installed
-- files: coverbrowser.koplugin (the only real first-party consumer of this
-- API) uses exactly this pattern to add its own "Ignore cover"/"Refresh
-- cached info" rows to the same long-press dialog. Four separate calls are
-- required, one per FileManager-family class table -- confirmed via
-- coverbrowser.koplugin's own `_modified_widgets` table, which maps
-- "filemanager"/"history"/"collections"/"filesearcher" directly to the four
-- required()'d class tables themselves (not instances) -- the "long-press
-- file_dialog in FileManager, History, Collections, FileSearcher" comment in
-- KOReader's own source only documents that all four *read* the same kind
-- of registered-buttons table, not that one registration reaches all of
-- them.

-- book_props is nil for any file that's never been opened and has no
-- CoverBrowser cache -- confirmed live by reading filemanager.lua's own
-- showFileDialog: it's only populated via CoverBrowser's cache or a book's
-- saved doc_settings, neither of which exist for a freshly downloaded,
-- never-opened book. Falls back to a metadata-only document open (no
-- render, no page count -- the same fallback FileManagerBookInfo's own
-- getDocProps uses) and finally to the filename itself. Deliberately only
-- ever called from a long-press button's own tap callback, never from
-- row_func below -- row_func runs on every single long-press on every book,
-- so opening a document there would add real cost to an action that
-- doesn't need it.
local function deriveFileDialogMetadata(file, book_props)
    if book_props and book_props.title then
        return book_props.title, book_props.authors
    end

    local title, authors
    local DocumentRegistry = require("document/documentregistry")
    if DocumentRegistry:hasProvider(file) then
        local open_ok, document = pcall(function() return DocumentRegistry:openDocument(file) end)
        if open_ok and document then
            if document.loadDocument then
                pcall(function() document:loadDocument(false) end)
            end
            local props_ok, props = pcall(function() return document:getProps() end)
            if props_ok and props then
                title = props.title
                authors = props.authors
            end
            DocumentRegistry:closeDocument(file)
        end
    end

    if not title or title == "" then
        title = require("apps/filemanager/filemanagerutil").splitFileNameType(file)
    end
    return title, authors
end

function Bookbridge:registerFileDialogButtons()
    local FileManager = require("apps/filemanager/filemanager")
    local FileManagerHistory = require("apps/filemanager/filemanagerhistory")
    local FileManagerCollection = require("apps/filemanager/filemanagercollection")
    local FileManagerFileSearcher = require("apps/filemanager/filemanagerfilesearcher")
    local DocumentRegistry = require("document/documentregistry")
    local self_ref = self

    local function row_func(file, is_file, book_props)
        if not is_file or not DocumentRegistry:hasProvider(file) then return nil end

        local function logCallback(status_id, status_label)
            return function()
                local title, author = deriveFileDialogMetadata(file, book_props)
                local Trapper = require("ui/trapper")
                Trapper:wrap(function()
                    self_ref:promptHardcoverLogBookForFile(title, author, status_id, status_label)
                end)
            end
        end

        local row = {
            { text = _("Currently Reading"), callback = logCallback(HC.HARDCOVER_STATUS_CURRENTLY_READING, _("Currently Reading")) },
            { text = _("Read"), callback = logCallback(HC.HARDCOVER_STATUS_READ, _("Read")) },
        }

        -- Right after the other Hardcover-native actions above, ahead of
        -- the Calibre-Web-specific ones below -- grouped with what it's
        -- actually related to, and high enough in a 6+ item menu to
        -- actually get used. Manual entry point into the same "finished a
        -- book -> QR to review it" flow (showHardcoverReviewQR) -- Matt
        -- asked for a way to pull this up any time by long-pressing a
        -- cover, not only the moment Bookbridge itself notices a book is
        -- finished.
        if self_ref.hardcover_token and self_ref.hardcover_token ~= "" then
            table.insert(row, {
                text = _("Review on Hardcover"),
                callback = function()
                    local title, author = deriveFileDialogMetadata(file, book_props)
                    local md5, identifiers
                    local ok_ds, DocSettings = pcall(require, "docsettings")
                    if ok_ds then
                        local ok_open, doc_settings = pcall(function() return DocSettings:open(file) end)
                        if ok_open and doc_settings then
                            md5 = doc_settings:readSetting("partial_md5_checksum")
                            -- The raw doc_props (ISBN/ASIN, via getProps()),
                            -- not book_props -- FileManagerBookInfo.extendProps
                            -- (what actually builds book_props) only copies a
                            -- fixed whitelist of display fields and drops
                            -- identifiers entirely, confirmed by reading it
                            -- directly. Matt's own point: this is metadata
                            -- Bookbridge already captures for progress-tracked
                            -- books (captureReadingProgress reads the exact
                            -- same field, props.identifiers), so an exact
                            -- identifier match beats a fuzzy title/author
                            -- search whenever it's actually on hand.
                            local doc_props = doc_settings:readSetting("doc_props")
                            identifiers = doc_props and doc_props.identifiers
                        end
                    end
                    -- Falls back to the download-time ISBN hint (see
                    -- downloadFromAnnasArchive/doAnnasFetchIsbn) when the
                    -- file has no identifier of its own -- the only source
                    -- at all for a book that's never been opened in
                    -- KOReader yet, which has no doc_props to read from.
                    if (not identifiers or identifiers == "") then
                        local hint = loadDownloadIsbnHints()[file]
                        if hint then identifiers = hint end
                    end
                    local map = md5 and loadHardcoverMap()
                    local entry = map and map[md5]
                    if entry and entry.title then title = entry.title end

                    if entry and entry.slug then
                        self_ref:showHardcoverReviewQR(entry.slug, title, author)
                        return
                    end

                    -- A book matched to Hardcover before this plugin started
                    -- caching a slug at match time has book_id but no slug
                    -- yet -- confirmed live: Matt's already-matched books
                    -- were all falling through to the search fallback for
                    -- exactly this reason. Unlike the automatic finish path
                    -- (deliberately offline-safe, no network of its own),
                    -- this is a one-off tap the user is sitting there
                    -- waiting on, so a live lookup here is worth doing --
                    -- and worth caching back onto the map so it's instant
                    -- next time, same as a freshly-matched book already is.
                    if entry and entry.book_id then
                        local Trapper = require("ui/trapper")
                        Trapper:wrap(function()
                            local completed, fetched_slug = Trapper:dismissableRunInSubprocess(function()
                                return doHardcoverGetBookSlug(self_ref.hardcover_token, entry.book_id)
                            end, _("Looking up the review page..."))
                            if completed and fetched_slug then
                                entry.slug = fetched_slug; map[md5] = entry; saveHardcoverMap(map)
                            end
                            self_ref:showHardcoverReviewQR(completed and fetched_slug or nil, title, author)
                        end)
                        return
                    end

                    -- No recorded Hardcover match at all -- never matched,
                    -- or sitting in "review" because the auto-matcher wasn't
                    -- confident. bestGuessHardcoverReviewLink searches live
                    -- and ranks candidates by readers/reviews rather than
                    -- trusting the auto-matcher's own confidence score --
                    -- see its own comment for why. Deliberately does NOT
                    -- record anything onto the Hardcover map or touch
                    -- sync/decision state -- only which page this one tap
                    -- opens, and is_guess flags the result as unconfirmed
                    -- in the dialog rather than presenting it as certain.
                    local Trapper = require("ui/trapper")
                    Trapper:wrap(function()
                        local slug, best_title, is_guess = self_ref:bestGuessHardcoverReviewLink(md5, title, author, identifiers)
                        self_ref:showHardcoverReviewQR(slug, best_title, author, is_guess)
                    end)
                end,
            })
        end

        -- Manual, on-demand counterpart to the automatic progress push
        -- (2026-09-18): closing a book stopped showing a toast -- it fired
        -- on every close, right as the reader tears down into FileManager,
        -- which turned out to be exactly the moment this Kindle's display
        -- updates unreliably (sometimes instant, sometimes 20-40s later,
        -- confirmed not fixable from anything running on the device -- see
        -- the note above the removed call in processHardcoverPending). The
        -- sync itself was never the problem; only narrating it right at
        -- that moment was. This is purely local/instant -- reads the map
        -- and pending files already on disk, no network call -- so tapping
        -- it, which only happens while actively touching the device, isn't
        -- vulnerable to the same display issue in the first place.
        if self_ref.hardcover_token and self_ref.hardcover_token ~= "" then
            table.insert(row, {
                text = _("Hardcover sync status"),
                callback = function()
                    local title = deriveFileDialogMetadata(file, book_props)
                    local md5
                    local ok_ds, DocSettings = pcall(require, "docsettings")
                    if ok_ds then
                        local ok_open, doc_settings = pcall(function() return DocSettings:open(file) end)
                        if ok_open and doc_settings then
                            md5 = doc_settings:readSetting("partial_md5_checksum")
                        end
                    end
                    local entry = md5 and loadHardcoverMap()[md5]
                    if entry and entry.title then title = entry.title end
                    local text
                    if not entry then
                        text = T(_("Hardcover: \"%1\" hasn't been matched to a book yet -- close it once to start."), title)
                    elseif entry.decision == "skip" then
                        text = T(_("Hardcover: sync is turned off for \"%1\"."), title)
                    elseif entry.decision == "review" then
                        text = T(_("Hardcover: \"%1\" is waiting in Review matches -- pick a match to start syncing."), title)
                    else
                        local pending_rec = md5 and loadHardcoverPending()[md5]
                        local still_pending = pending_rec and pending_rec.percent
                            and (not entry.last_percent or math.abs(entry.last_percent - pending_rec.percent) >= 0.0005)
                        if still_pending then
                            text = T(_("Hardcover: \"%1\" has a newer close not synced yet -- try again in a moment."), title)
                        elseif entry.last_percent then
                            text = T(_("Hardcover: \"%1\" last synced at %2%."), title, math.floor(entry.last_percent * 100 + 0.5))
                        else
                            text = T(_("Hardcover: \"%1\" is matched but hasn't synced any progress yet."), title)
                        end
                    end
                    UIManager:show(InfoMessage:new{ text = text })
                end,
            })
        end

        -- Cheap check (no document open) when book_props is already known;
        -- otherwise show the button anyway and let the tap-time fallback
        -- (which does open the document) decide -- see
        -- deriveFileDialogMetadata's own note on why that lookup only ever
        -- happens lazily, at tap time, never here.
        local known_author = book_props and book_props.authors and book_props.authors ~= ""
        if known_author or not book_props then
            table.insert(row, {
                text = _("Follow Author"),
                callback = function()
                    local _title, author = deriveFileDialogMetadata(file, book_props)
                    if not author or author == "" then
                        UIManager:show(InfoMessage:new{ text = _("Couldn't determine this book's author.") })
                        return
                    end
                    local Trapper = require("ui/trapper")
                    Trapper:wrap(function()
                        self_ref:promptHardcoverFollowAuthorForFile(author)
                    end)
                end,
            })
        end

        -- Only when a CWA server is actually configured -- matches the same
        -- guard doSyncLibrary itself uses, and there's nothing to check
        -- against otherwise.
        if self_ref.cwa_url and self_ref.cwa_url ~= "" then
            table.insert(row, {
                text = _("Refresh from Calibre-Web"),
                callback = function()
                    self_ref:refreshBookMetadata(file)
                end,
            })
        end

        -- Push counterpart to "Refresh from CWA" above: get THIS book into
        -- the library without running a whole-library sync.
        if self_ref.cwa_url and self_ref.cwa_url ~= "" then
            table.insert(row, {
                text = _("Send to Calibre-Web"),
                callback = function()
                    local Trapper = require("ui/trapper")
                    Trapper:wrap(function()
                        self_ref:sendBookToCwa(file)
                    end)
                end,
            })
        end

        -- One-off counterpart to the batch review offered after a sync: same
        -- suggest-then-confirm path, for when a single book is bothering you
        -- rather than waiting for the next sync to surface it.
        if self_ref.cwa_url and self_ref.cwa_url ~= ""
                and self_ref.ai_relay_url and self_ref.ai_relay_url ~= "" then
            table.insert(row, {
                text = _("Suggest match"),
                callback = function()
                    local Trapper = require("ui/trapper")
                    Trapper:wrap(function()
                        self_ref:suggestMatchForFile(file)
                    end)
                end,
            })
        end

        return row
    end

    -- Idempotent (addFileDialogButtons dedups on row_id per target table),
    -- safe to call unconditionally every time any Shelfmark instance inits.
    FileManager.addFileDialogButtons(FileManager, "shelfmark_hardcover", row_func)
    FileManager.addFileDialogButtons(FileManagerHistory, "shelfmark_hardcover", row_func)
    FileManager.addFileDialogButtons(FileManagerCollection, "shelfmark_hardcover", row_func)
    FileManager.addFileDialogButtons(FileManagerFileSearcher, "shelfmark_hardcover", row_func)
end

-- ===== self-update check (GitHub releases) =====

local function isNewerVersion(remote_version, local_version)
    local function parts(v)
        local t = {}
        for n in tostring(v):gsub("^v", ""):gmatch("%d+") do t[#t + 1] = tonumber(n) end
        return t
    end
    local r, l = parts(remote_version), parts(local_version)
    for i = 1, math.max(#r, #l) do
        local rv, lv = r[i] or 0, l[i] or 0
        if rv ~= lv then return rv > lv end
    end
    return false
end

-- The files the updater ever touches. Everything else in the plugin
-- directory (settings, caches) is left alone.
local UPDATE_FILES = { "main.lua", "_meta.lua" }

-- KOReader ships a pure-Lua SHA-256; measured on the Kindle at 0.03s for
-- this file's ~350KB, so hashing on every check is free. Returns nil if the
-- library or file is missing, and every caller treats nil as "can't tell"
-- rather than "differs", so a missing library degrades to a version-number
-- comparison instead of offering a pointless update.
local function sha256OfFile(path)
    local lib_ok, sha = pcall(require, "ffi/sha2")
    if not lib_ok or type(sha) ~= "table" or type(sha.sha256) ~= "function" then return nil end
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    if not data then return nil end
    local ok, digest = pcall(sha.sha256, data)
    if not ok or type(digest) ~= "string" then return nil end
    return digest:lower()
end

-- A SOCKS5 proxy set for Tailscale userspace mode can only reach tailnet
-- peers, never the public internet -- so routing a github.com fetch through
-- it would break the very path it's meant to help. Only private/tailnet
-- destinations get proxied; anything public goes direct. Both Kindles
-- currently have a real tailscale0 and reach the homeserver without the
-- proxy at all, so this is a fallback for if userspace mode ever returns.
local function proxyForUrl(url, socks5_proxy)
    if not socks5_proxy or socks5_proxy == "" then return nil end
    local host = tostring(url):match("^%a+://([^/:]+)")
    if not host then return nil end
    if host == "localhost" or host:match("^127%.") or host:match("^10%.")
            or host:match("^192%.168%.") then
        return socks5_proxy
    end
    local a, b = host:match("^(%d+)%.(%d+)%.")
    a, b = tonumber(a), tonumber(b)
    if a and b then
        if a == 100 and b >= 64 and b <= 127 then return socks5_proxy end   -- tailnet CGNAT
        if a == 172 and b >= 16 and b <= 31 then return socks5_proxy end
    end
    return nil
end

local function doHttpGetString(url, socks5_proxy, log_prefix, block_timeout, total_timeout)
    debugLog(log_prefix .. " -> GET " .. url)
    socketutil:set_timeout(block_timeout or 10, total_timeout or 25)
    local sink, sink_table = socketutil.table_sink()
    local requester = url:match("^https:") and https or http
    local request = {
        method = "GET",
        url = url,
        sink = sink,
        headers = { ["User-Agent"] = "bookbridge.koplugin" },
    }
    local proxy = proxyForUrl(url, socks5_proxy)
    if proxy then
        local proxy_host, proxy_port = proxy:match("^([^:]+):(%d+)$")
        if proxy_host then
            request.create = function() return makeSocks5Socket(proxy_host, tonumber(proxy_port)) end
        end
    end
    requester = Bookbridge.verifiedTls(request) or requester
    local ok, code = pcall(function() return socket.skip(1, requester.request(request)) end)
    socketutil:reset_timeout()
    if not ok then
        debugLog(log_prefix .. " <- connection error: " .. tostring(code))
        return nil, nil, tostring(code)
    end
    if Bookbridge.tlsRefused(code) then
        debugLog(log_prefix .. " <- certificate refused: " .. tostring(code))
        return nil, nil, _("The site's security certificate couldn't be checked. Check this reader's date and time, then try again.")
    end
    -- luasocket reports a connection-level failure as a non-numeric second
    -- return ("connection refused", "host unreachable"), not as a status.
    -- Folding that into the HTTP branch produced "Update server returned
    -- HTTP connection refused" -- which is the message a Kindle away from
    -- home would show every time, since the update server is LAN/Tailscale
    -- only. Keep the two apart so the error names the real problem.
    if type(code) ~= "number" then
        debugLog(log_prefix .. " <- request failed: " .. tostring(code))
        return nil, nil, tostring(code)
    end
    if code >= 400 then
        debugLog(log_prefix .. " <- HTTP " .. tostring(code))
        return nil, code
    end
    return table.concat(sink_table), code
end

-- Self-hosted path: fetch <base>/manifest.json and compare its per-file
-- checksums against what's actually installed on disk.
--
-- Comparing CONTENT, not version numbers, is the point: while the repo is
-- private and every build is a test build, PLUGIN_VERSION doesn't move, so a
-- version comparison would report "up to date" for a file that changed
-- minutes ago. Hashing the installed file is also honest about a copy
-- scp'd on by hand, which no stored "last installed" marker would be.
local function doCheckManifest(update_url, socks5_proxy)
    local base = update_url:gsub("/*$", "")
    local body, code, err = doHttpGetString(base .. "/manifest.json", socks5_proxy, "[update]")
    if not body then
        return nil, code, err
            and T(_("Couldn't reach the update server at %1. It's only reachable on your home network or over Tailscale."), base)
            or T(_("Update server returned HTTP %1."), tostring(code))
    end
    local decode_ok, manifest = pcall(JSON.decode, body)
    manifest = decode_ok and stripJsonNull(manifest)
    if type(manifest) ~= "table" or type(manifest.files) ~= "table" then
        return nil, code, _("Update server's manifest.json couldn't be parsed.")
    end

    local plugin_dir = getPluginDir()
    local changed, unverifiable = {}, false
    -- Rebuilt as plain strings/numbers rather than handing back the decoded
    -- JSON object as-is. This table is returned across a Trapper subprocess
    -- boundary, and that pipe serializes with LuaJIT's string.buffer, which
    -- refuses functions, coroutines and userdata -- so anything a JSON
    -- decoder might hang off a table (sentinels, metatables) would turn a
    -- routine update check into a failure at the worst moment. Copying the
    -- two fields actually used removes that whole class of risk.
    local files = {}
    for idx = 1, #UPDATE_FILES do
        local fname = UPDATE_FILES[idx]
        local entry = manifest.files[fname]
        if type(entry) == "table" and type(entry.sha256) == "string" then
            files[fname] = { sha256 = entry.sha256:lower(), size = tonumber(entry.size) }
            local local_digest = sha256OfFile(plugin_dir .. "/" .. fname)
            if not local_digest then
                unverifiable = true
            elseif local_digest ~= entry.sha256:lower() then
                changed[#changed + 1] = fname
            end
        end
    end

    return {
        manifest = true,
        base = base,
        version = tostring(manifest.version or "?"),
        build = manifest.build and tostring(manifest.build) or nil,
        files = files,
        changed = changed,
        -- Couldn't hash locally (no sha2 library): fall back to the version
        -- number, the only other signal available.
        unverifiable = unverifiable,
    }, code
end

local function doCheckForUpdate(update_url, socks5_proxy)
    if update_url and update_url ~= "" then
        return doCheckManifest(update_url, socks5_proxy)
    end
    local url = "https://api.github.com/repos/" .. UPDATE_REPO .. "/releases/latest"
    debugLog("[update] -> GET " .. url)

    socketutil:set_timeout(15, 30)
    local sink, sink_table = socketutil.table_sink()
    local request = {
        method = "GET",
        url = url,
        headers = {
            ["User-Agent"] = "bookbridge.koplugin",
            ["Accept"] = "application/vnd.github+json",
        },
        sink = sink,
    }
    local requester = Bookbridge.verifiedTls(request) or https
    local ok, code = pcall(function()
        return socket.skip(1, requester.request(request))
    end)
    socketutil:reset_timeout()

    if not ok then
        debugLog("[update] <- connection error: " .. tostring(code))
        return nil, nil, _("Couldn't reach GitHub to check for updates.")
    end
    if Bookbridge.tlsRefused(code) then
        debugLog("[update] <- certificate refused: " .. tostring(code))
        return nil, nil, _("GitHub's security certificate couldn't be checked, so no update was looked for. Check this reader's date and time, then try again.")
    end
    local content = table.concat(sink_table)
    -- (LuaSocket says "no answer" -- DNS, refused, no route -- as a string
    -- where the status goes, without raising)
    if type(code) ~= "number" then
        debugLog("[update] <- connection error: " .. tostring(code))
        return nil, nil, _("Couldn't reach GitHub to check for updates.")
    end
    if code >= 400 then
        debugLog("[update] <- HTTP " .. tostring(code))
        return nil, code, T(_("GitHub returned HTTP %1."), tostring(code))
    end
    local decode_ok, decoded = pcall(JSON.decode, content)
    if not decode_ok or type(decoded) ~= "table" or type(decoded.tag_name) ~= "string" then
        debugLog("[update] <- couldn't parse response")
        return nil, code, _("Couldn't parse GitHub's response.")
    end
    decoded = stripJsonNull(decoded)
    -- The release's own manifest.json, when it has one: then a GitHub install
    -- goes through the same checksum-verified path as a self-hosted source,
    -- and "is there anything new" is decided by content, not version text.
    -- No proxy -- GitHub is on the internet, not the tailnet.
    local minfo = doCheckManifest("https://raw.githubusercontent.com/" .. UPDATE_REPO .. "/"
        .. decoded.tag_name .. "/bookbridge.koplugin", nil)
    if minfo then
        minfo.release = decoded.tag_name
        -- Never backwards: a build newer than the latest release (one
        -- installed by hand from the repository, or a release still being
        -- prepared) stays as it is. (A self-hosted source is followed
        -- build for build; it has no versions to compare.)
        if isNewerVersion(PLUGIN_VERSION, minfo.version or decoded.tag_name) then
            debugLog("[update] latest release " .. decoded.tag_name .. " is older than this v"
                .. PLUGIN_VERSION .. "; staying")
            minfo.changed = {}
            minfo.newer_here = true
        end
        return minfo, code
    end
    return decoded, code
end

-- Downloads the tagged release's main.lua/_meta.lua to temp files first,
-- sanity-checks that main.lua actually parses (loadfile compiles without
-- executing), and only then swaps them over the live files -- a bad
-- download or a truncated file this way can never leave the plugin
-- unable to load on next start, worst case the update is just silently
-- not applied.
-- `target` is either a release tag string (GitHub path) or the manifest
-- table from doCheckManifest (self-hosted path). Both download to temp
-- files, verify, and only then swap -- the manifest path additionally
-- checks each file's SHA-256, so a truncated or stale-manifest download is
-- refused outright rather than parse-checked and hoped for.

-- ---- Connecting to a book server (bookbridge-server's pairing relay) -------
-- Device first, nothing typed: find the server on the home network, say
-- hello (it hands back a 6-character code), show the code, and wait while
-- the person approves it on the server's page with the server password; the
-- server then hands over every address and login in one go.
-- (BOOKBRIDGE_CONNECT_PORT: another port, for testing beside a running server)
local CONNECT_PORT = tonumber(os.getenv("BOOKBRIDGE_CONNECT_PORT")) or 8086

-- This reader's own address on the network (no packet is sent: connecting a
-- UDP socket only picks the route).
local function localAddress()
    local u = socket.udp()
    local ok = pcall(function() u:setpeername("192.168.0.1", 9) end)
    local ip = ok and u:getsockname() or nil
    u:close()
    if type(ip) ~= "string" or ip == "0.0.0.0" or ip:match("^127%.") then return nil end
    return ip
end

-- Every address on this reader's network (/24) that answers on the
-- connect port and says it's a Bookbridge server. All connections are tried
-- at once, so a whole home network takes about a second. Outgoing TCP only:
-- no firewall on either end has to change.
local function doDiscoverServers(port)
    port = port or CONNECT_PORT
    local me = localAddress()
    local prefix = me and me:match("^(%d+%.%d+%.%d+)%.%d+$")
    if not prefix then return {}, _("This reader doesn't seem to be on a home network.") end
    local pending = {}
    for i = 1, 254 do
        -- (this reader's own address too: the server can be the same machine)
        local host = prefix .. "." .. i
        local c = socket.tcp()
        c:settimeout(0)
        c:connect(host, port)
        pending[#pending + 1] = { sock = c, host = host }
    end
    local open = {}
    local deadline = socket.gettime() + 1.5
    while #pending > 0 and socket.gettime() < deadline do
        local list = {}
        for _, p in ipairs(pending) do list[#list + 1] = p.sock end
        local _, writable = socket.select(nil, list, 0.2)
        local still = {}
        for _, p in ipairs(pending) do
            if writable and writable[p.sock] then
                if p.sock:getpeername() then open[#open + 1] = p.host end
                p.sock:close()
            else
                still[#still + 1] = p
            end
        end
        pending = still
    end
    for _, p in ipairs(pending) do p.sock:close() end
    local found = {}
    for _, host in ipairs(open) do
        local body = doHttpGetString("http://" .. host .. ":" .. port .. "/api/hello", nil, "[connect]", 2, 3)
        local ok, d = pcall(JSON.decode, body or "")
        if ok and type(d) == "table" and d.bookbridge then
            found[#found + 1] = { host = host, port = port, name = type(d.name) == "string" and d.name or host,
                connect = d.connect ~= false }
        end
    end
    return found
end

local function doConnectHello(host, port, device, socks5_proxy)
    local body = JSON.encode({ device = device, host = host })
    local sink, sink_table = socketutil.table_sink()
    local url = "http://" .. host .. ":" .. port .. "/api/connect/hello"
    local request = {
        method = "POST", url = url,
        headers = { ["Content-Type"] = "application/json", ["Content-Length"] = tostring(#body),
                    ["User-Agent"] = "bookbridge.koplugin" },
        source = ltn12.source.string(body), sink = sink,
    }
    -- (a Kindle reaches a Tailscale address only through Tailscale's proxy)
    local proxy = proxyForUrl(url, socks5_proxy)
    local proxy_host, proxy_port = (proxy or ""):match("^([^:]+):(%d+)$")
    if proxy_host then
        request.create = function() return makeSocks5Socket(proxy_host, tonumber(proxy_port)) end
    end
    socketutil:set_timeout(5, 10)
    local ok, code = pcall(function() return socket.skip(1, http.request(request)) end)
    socketutil:reset_timeout()
    if not ok or code ~= 200 then
        return nil, T(_("The server at %1 didn't answer (%2). Is it a Bookbridge server, and up to date?"), host, tostring(code))
    end
    local dok, d = pcall(JSON.decode, table.concat(sink_table))
    if not dok or type(d) ~= "table" or not d.code or not d.token then return nil, _("The server's reply couldn't be read.") end
    return d
end

-- Waits (up to the code's ten minutes) for the person to approve on the
-- server's page. Runs in a dismissable subprocess: a tap cancels.
local function doConnectWait(host, port, token, socks5_proxy)
    local deadline = os.time() + 600
    while os.time() < deadline do
        local body, code = doHttpGetString("http://" .. host .. ":" .. port .. "/api/connect/claim/" .. token, socks5_proxy, "[connect]", 5, 8)
        if code == 200 and body then
            local ok, d = pcall(JSON.decode, body)
            if ok and type(d) == "table" and type(d.shelfmark) == "table" then return d.shelfmark end
            return nil, _("The server's reply couldn't be read.")
        elseif code == 404 then
            return nil, _("The code expired. Start again.")
        end
        socket.sleep(2)
    end
    return nil, _("The code expired. Start again.")
end

-- Reachability probe for the connection-status screen: does this base URL
-- answer HTTP at all? Any status -- even 401/403 -- counts as "up"; we're
-- testing that the service is reachable, not that credentials are right.
local function doTestService(base_url, socks5_proxy)
    local base = (base_url or ""):gsub("%s", ""):gsub("/*$", "")
    if base == "" then return false end
    if not base:match("^https?://") then base = "http://" .. base end
    local body, http_code = doHttpGetString(base .. "/", socks5_proxy, "[status]", 5, 10)
    if body ~= nil then return true, http_code end          -- 2xx/3xx
    if type(http_code) == "number" then return true, http_code end  -- 4xx/5xx, still reachable
    return false                                            -- no connection
end

local function doApplyUpdate(target, socks5_proxy)
    local plugin_dir = getPluginDir()
    local is_manifest = type(target) == "table" and target.manifest
    local base, label
    if is_manifest then
        base = target.base .. "/"
        label = "v" .. tostring(target.version) .. (target.build and (" build " .. target.build) or "")
    else
        base = "https://raw.githubusercontent.com/" .. UPDATE_REPO .. "/" .. tostring(target) .. "/bookbridge.koplugin/"
        label = tostring(target)
    end
    local tmp_paths = {}
    local function cleanup()
        for j = 1, #tmp_paths do os.remove(tmp_paths[j]) end
    end

    for idx = 1, #UPDATE_FILES do
        local fname = UPDATE_FILES[idx]
        local tmp_path = plugin_dir .. "/" .. fname .. ".update-tmp"
        local ok, _dl_code, dl_err = doHttpDownloadToFile(base .. fname, tmp_path, "[update]", 15, 45,
            nil, is_manifest and proxyForUrl(base, socks5_proxy) or nil)
        if not ok then
            cleanup()
            return nil, dl_err or T(_("Couldn't download %1."), fname)
        end
        tmp_paths[#tmp_paths + 1] = tmp_path

        if is_manifest then
            local entry = target.files and target.files[fname]
            local want = type(entry) == "table" and type(entry.sha256) == "string" and entry.sha256:lower() or nil
            if want then
                local got = sha256OfFile(tmp_path)
                -- No local hashing available: the parse check below is the
                -- remaining guard, same as the GitHub path has always had.
                if got and got ~= want then
                    debugLog("[update] <- checksum mismatch for " .. fname .. ": got " .. got .. ", want " .. want)
                    cleanup()
                    return nil, T(_("%1 didn't match the manifest's checksum -- not installed. The update server's manifest is probably stale; regenerate it with tools/make-manifest.sh."), fname)
                end
            end
        end
    end

    -- loadfile compiles without executing, so a truncated or corrupt file
    -- can never leave the plugin unable to load on next start.
    for idx = 1, #UPDATE_FILES do
        local chunk, load_err = loadfile(plugin_dir .. "/" .. UPDATE_FILES[idx] .. ".update-tmp")
        if not chunk then
            cleanup()
            return nil, _("Downloaded update failed to parse, not installed: ") .. tostring(load_err)
        end
    end

    for idx = 1, #UPDATE_FILES do
        local fname = UPDATE_FILES[idx]
        local moved, why = os.rename(plugin_dir .. "/" .. fname .. ".update-tmp", plugin_dir .. "/" .. fname)
        if not moved then
            -- (a full or read-only disk: said, not reported as installed)
            debugLog("[update] <- couldn't put " .. fname .. " in place: " .. tostring(why))
            cleanup()
            return nil, T(_("The update was downloaded but %1 couldn't be replaced (%2) -- not installed."), fname, tostring(why))
        end
    end
    -- Leave a marker saying what was just installed. manifest.json is not
    -- one of the updated files, so on an updated device it still describes
    -- the build the plugin was originally zipped with -- which is what the
    -- debug-log header reported from a phone, months of updates later.
    local marker = io.open(plugin_dir .. "/installed-build", "w")
    if marker then marker:write(label, "\n"); marker:close() end
    debugLog("[update] <- installed " .. label .. " to " .. plugin_dir)
    return true
end

-- ===== CWA library sync (device -> CWA, no SSH/homeserver script) =====
--
-- Everything above (doCwaRequest/doCwaFileDownload) authenticates to CWA
-- with plain HTTP Basic Auth, which is all OPDS and /ajax/book/<uuid>
-- accept -- confirmed live, a valid session cookie is actually *rejected*
-- (401) on /ajax/book/<uuid> specifically. The routes below (/login,
-- /upload) are the opposite: they're CWA's own web-app routes, protected
-- by Flask-Login's session cookie plus a CSRF token, and reject Basic
-- Auth. So this is a second, separate auth flow, not a variant of the
-- first.
--
-- CWA (crocodilestick/calibre-web-automated) also diverges from the
-- upstream calibre-web project it's forked from in ways that matter here
-- -- confirmed live while building fix_description.py (the homeserver
-- script this mirrors): the /ajax/editbooks/<param> edit endpoint takes
-- form-encoded data with a bare numeric pk, not upstream's JSON with a
-- list-valued pk. /upload hasn't been checked against upstream at all;
-- this was built directly from CWA's own fork source.

-- ===== CO begin: companion plugins =====
-- Bookbridge is one download: it installs and keeps up to date the two
-- plugins it builds on -- the Readest KOReader plugin (your library in
-- Readest's cloud, and your place in sync) and the Z-Library plugin (a book
-- source) -- from their own GitHub releases, and shows their features under
-- its own menu. Their code stays theirs: Bookbridge never copies it, only
-- calls it, and both are credited in the README.
--
-- A release asset is verified against the SHA-256 digest and size GitHub's
-- API reports for it, unpacked beside the live folder, every Lua file
-- parse-checked, then swapped in; the previous folder stays as .prev. One
-- new top-level local (CO) for all of it: LuaJIT allows 200 in this file.
CO = {}
CO.DEF = {
    zlibrary = {
        label = "Z-Library", folder = "zlibrary.koplugin", menu_key = "zlibrary_main",
        repo = "ZlibraryKO/zlibrary.koplugin", credit = "zlibrary.koplugin by ZlibraryKO (AGPL-3.0)",
        asset = "^zlibrary_plugin_v[%d%.]+%.zip$", ver_pat = "_v([%d%.]+)%.zip$",
        strip = "plugins/zlibrary.koplugin/", keep = { "zlibrary_credentials.lua" },
        what = "a book source: search and download from Z-Library",
    },
    readest = {
        label = "Readest", folder = "readest.koplugin", menu_key = "readest_sync",
        repo = "readest/readest", credit = "the Readest KOReader plugin by Readest (AGPL-3.0)",
        asset = "^Readest%-[%d%.]+%-%d+%.koplugin%.zip$", ver_pat = "^Readest%-([%d%.]+)%-",
        strip = "readest.koplugin/", keep = {},
        what = "your library and your reading in step on every device (a free Readest account)",
    },
    -- the Reading Ledger: a home screen that wraps Bookbridge (it keeps its
    -- own KOReader menu entry, so it is never tucked). No longer offered
    -- (v0.9.9): not in CO.ORDER, so Bookbridge neither lists, installs nor
    -- updates it; kept here only so a Ledger already installed can still
    -- update itself from its own About screen.
    ledger = {
        label = "Reading Ledger", folder = "ledger.koplugin", menu_key = "reading_ledger", tuck = false,
        repo = "TheFactor1/koreader-reading-ledger", credit = "the Reading Ledger (AGPL-3.0; CC0 sprites, credited inside)",
        asset = "^reading%-ledger%-[%d%.]+%.koplugin%.zip$", ver_pat = "^reading%-ledger%-([%d%.]+)%.koplugin%.zip$",
        strip = "ledger.koplugin/", keep = {},
        what = "a home screen for KOReader: your books as a race against a pixel rival, with Bookbridge inside",
    },
}
CO.ORDER = { "zlibrary", "readest" }
-- (the ones Bookbridge offers, installs and keeps up to date)
function CO.offered(id)
    for _unused, o in ipairs(CO.ORDER) do if o == id then return true end end
    return false
end

-- The folder KOReader loads plugins from: Bookbridge's own parent, as an
-- absolute path (a desktop KOReader reports its own plugins folder
-- relative to where it runs).
function CO.pluginsDir()
    local dir = getPluginDir():match("^(.*)/[^/]+$") or "."
    if dir:sub(1, 1) ~= "/" then
        local cwd = lfs.currentdir and lfs.currentdir() or nil
        if cwd then dir = cwd .. "/" .. dir end
    end
    dir = dir:gsub("//+", "/"):gsub("/+$", "")
    return dir ~= "" and dir or "/"
end

-- Where the companion lives: the folder KOReader found it in (another
-- plugins folder, or one of its "extra plugin paths", on a desktop or
-- Android), else beside Bookbridge, where Bookbridge installs it.
function CO.folder(id)
    local want = CO.DEF[id].folder
    local ok, PluginLoader = pcall(require, "pluginloader")
    if ok and type(PluginLoader) == "table" then
        for _, list in ipairs({ PluginLoader.enabled_plugins or {}, PluginLoader.disabled_plugins or {} }) do
            for _, plugin in pairs(list) do
                local path = type(plugin) == "table" and type(plugin.path) == "string" and plugin.path:gsub("/+$", "")
                if path and path:match("([^/]+)$") == want then return path end
            end
        end
    end
    return CO.pluginsDir() .. "/" .. want
end

-- The version a plugin folder carries (its _meta.lua), read as text: no
-- need to run the file.
function CO.installedVersion(id)
    local f = io.open(CO.folder(id) .. "/_meta.lua", "r")
    if not f then return nil end
    local text = f:read("*a") or ""
    f:close()
    return text:match("version%s*=%s*[\"']([^\"']+)[\"']")
end

-- Instances only exist while KOReader runs with the plugin enabled; their
-- modules stay in package.loaded, which is how Bookbridge reaches them
-- (a plugin's folder is on package.path only while it loads).
function CO.module(name)
    local m = package.loaded[name]
    return type(m) == "table" and m or nil
end

-- The newest release: {tag, version, url, size, digest} or nil, err.
function CO.latest(id)
    local def = CO.DEF[id]
    local body, code, err = doHttpGetString("https://api.github.com/repos/" .. def.repo .. "/releases/latest",
        nil, "[companion]", 15, 30)
    if not body then
        -- (doHttpGetString hands back the raw socket message, e.g. "temporary
        -- failure in name resolution", when nothing answered)
        if code == nil then return nil, T(_("Couldn't reach GitHub to look up %1 -- is this reader online?"), def.label) end
        return nil, err or T(_("Couldn't reach GitHub (HTTP %1)."), tostring(code))
    end
    local ok, rel = pcall(JSON.decode, body)
    if not ok or type(rel) ~= "table" or type(rel.assets) ~= "table" then
        return nil, _("GitHub's answer couldn't be read.")
    end
    rel = stripJsonNull(rel)
    local best, best_n
    for _unused, a in ipairs(rel.assets) do
        local name = type(a.name) == "string" and a.name or ""
        if name:match(def.asset) then
            -- (Readest re-uploads as -2, -3 ... -10: the highest number wins,
            -- compared as a number so -10 beats -9)
            local n = tonumber(name:match("%-(%d+)%.koplugin%.zip$")) or 0
            if not best or n > best_n then best, best_n = a, n end
        end
    end
    if not best then
        return nil, T(_("%1's latest release has no plugin zip."), def.label)
    end
    local version = best.name:match(def.ver_pat)
    local digest = type(best.digest) == "string" and best.digest:match("^sha256:(%x+)$")
    if not version or not digest or type(best.size) ~= "number" or type(best.browser_download_url) ~= "string" then
        return nil, T(_("%1's release listing is missing what's needed to verify it."), def.label)
    end
    return { tag = rel.tag_name, version = version, url = best.browser_download_url,
             size = best.size, digest = digest:lower(), name = best.name }
end

function CO.mkdirp(path)
    local built = path:sub(1, 1) == "/" and "" or "."
    for seg in path:gmatch("[^/]+") do
        built = built .. "/" .. seg
        if lfs.attributes(built, "mode") ~= "directory" then lfs.mkdir(built) end
    end
    return lfs.attributes(path, "mode") == "directory"
end

-- A symlink is removed as a link, never followed: a development checkout
-- linked into the plugins folder must survive a botched install.
function CO.isLink(path)
    return lfs.symlinkattributes and lfs.symlinkattributes(path, "mode") == "link"
end

function CO.rmrf(path)
    if CO.isLink(path) then
        os.remove(path)
        return
    end
    local mode = lfs.attributes(path, "mode")
    if mode == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then CO.rmrf(path .. "/" .. name) end
        end
        lfs.rmdir(path)
    elseif mode then
        os.remove(path)
    end
end

function CO.copyFile(from, to)
    local f = io.open(from, "rb")
    if not f then return false end
    local data = f:read("*a")
    f:close()
    local g = io.open(to, "wb")
    if not g then return false end
    g:write(data or "")
    g:close()
    return true
end

-- Every .lua under a folder must parse: a half-written download never
-- replaces a working plugin.
function CO.parseCheck(dir)
    for name in lfs.dir(dir) do
        if name ~= "." and name ~= ".." then
            local p = dir .. "/" .. name
            local mode = lfs.attributes(p, "mode")
            if mode == "directory" then
                local ok, err = CO.parseCheck(p)
                if not ok then return nil, err end
            elseif name:match("%.lua$") then
                local chunk, err = loadfile(p)
                if not chunk then return nil, tostring(err) end
            end
        end
    end
    return true
end

-- Downloads, verifies, unpacks and swaps one companion in. Runs in a
-- subprocess (nothing here touches the UI). -> true, info | nil, err
function CO.install(id, info)
    local def = CO.DEF[id]
    local base = CO.pluginsDir()
    local live, new, prev = CO.folder(id), CO.folder(id) .. ".new", CO.folder(id) .. ".prev"
    local zip = base .. "/.companion-" .. id .. ".zip"
    pcall(os.remove, zip)
    CO.rmrf(new)

    local ok, _code, dl_err = doHttpDownloadToFile(info.url, zip, "[companion]", 30, 900)
    if not ok then
        pcall(os.remove, zip)
        return nil, dl_err or T(_("Couldn't download %1."), def.label)
    end
    local size = lfs.attributes(zip, "size")
    if size ~= info.size then
        pcall(os.remove, zip)
        return nil, T(_("%1's download is the wrong size (%2 of %3 bytes) -- not installed."), def.label, tostring(size), tostring(info.size))
    end
    local got = sha256OfFile(zip)
    if not got then
        pcall(os.remove, zip)
        return nil, _("This device can't checksum downloads, so companions can't be verified here.")
    end
    if got ~= info.digest then
        pcall(os.remove, zip)
        debugLog("[companion] digest mismatch for " .. id .. ": got " .. got .. ", want " .. info.digest)
        return nil, T(_("%1's download didn't match GitHub's checksum -- not installed."), def.label)
    end
    debugLog("[companion] " .. id .. " " .. info.name .. ": size and sha256 match GitHub's (" .. got:sub(1, 12) .. "...)")

    local ok_arc, Archiver = pcall(require, "ffi/archiver")
    if not ok_arc or not Archiver or not Archiver.Reader then
        pcall(os.remove, zip)
        return nil, _("This KOReader can't unpack zip files (no archiver).")
    end
    local reader = Archiver.Reader:new()
    if not reader:open(zip) then
        pcall(os.remove, zip)
        return nil, T(_("%1's zip couldn't be opened: %2"), def.label, tostring(reader.err))
    end
    CO.mkdirp(new)
    local files = 0
    for entry in reader:iterate() do
        -- (a zip made on Windows can carry backslashes; one with a ".."
        -- component anywhere is skipped, not resolved)
        local path = (entry.path or ""):gsub("\\", "/")
        if path:sub(1, #def.strip) == def.strip then
            local rel = path:sub(#def.strip + 1)
            if rel ~= "" and not ("/" .. rel .. "/"):find("/%.%./") and rel:sub(1, 1) ~= "/" then
                if entry.mode == "directory" or rel:sub(-1) == "/" then
                    CO.mkdirp(new .. "/" .. rel:gsub("/$", ""))
                elseif entry.mode == "file" then
                    local dest = new .. "/" .. rel
                    CO.mkdirp(dest:match("^(.*)/[^/]+$") or new)
                    if not reader:extractToPath(entry.path, dest) then
                        reader:close()
                        pcall(os.remove, zip)
                        CO.rmrf(new)
                        return nil, T(_("Couldn't unpack %1: %2"), rel, tostring(reader.err))
                    end
                    files = files + 1
                end
            end
        end
    end
    reader:close()
    pcall(os.remove, zip)
    if files == 0 or lfs.attributes(new .. "/main.lua", "mode") ~= "file" then
        CO.rmrf(new)
        return nil, T(_("%1's zip didn't contain the plugin (expected a %2 folder)."), def.label, def.strip)
    end
    local parsed, perr = CO.parseCheck(new)
    if not parsed then
        CO.rmrf(new)
        return nil, T(_("%1's files didn't parse -- not installed: %2"), def.label, perr)
    end
    local meta_f = io.open(new .. "/_meta.lua", "r")
    local meta = meta_f and meta_f:read("*a") or ""
    if meta_f then meta_f:close() end
    local meta_version = meta:match("version%s*=%s*[\"']([^\"']+)[\"']")
    if meta_version and meta_version ~= info.version then
        debugLog("[companion] " .. id .. ": _meta says " .. meta_version .. ", release says " .. info.version)
    end

    -- the user's own files survive an update
    for _unused, name in ipairs(def.keep) do
        if lfs.attributes(live .. "/" .. name, "mode") == "file" then
            CO.copyFile(live .. "/" .. name, new .. "/" .. name)
        end
    end
    debugLog("[companion] " .. id .. " " .. info.version .. " (" .. info.name .. ") unpacked and checked")
    return true, { version = meta_version or info.version, tag = info.tag, digest = info.digest, at = os.time() }
end

-- The verified .new folder becomes the live one (the old one kept as
-- .prev for CO.rollback). Runs in the parent, after the subprocess is
-- done: a "tap to cancel" can't land between the two renames.
function CO.swapIn(id)
    local def = CO.DEF[id]
    local live, new, prev = CO.folder(id), CO.folder(id) .. ".new", CO.folder(id) .. ".prev"
    if lfs.attributes(new .. "/main.lua", "mode") ~= "file" then
        return nil, T(_("%1's new folder went missing before it could be put in place."), def.label)
    end
    CO.rmrf(prev)
    if lfs.attributes(live, "mode") == "directory" then
        if not os.rename(live, prev) then
            CO.rmrf(new)
            return nil, T(_("Couldn't move the old %1 folder aside."), def.label)
        end
    end
    if not os.rename(new, live) then
        os.rename(prev, live)
        CO.rmrf(new)
        return nil, T(_("Couldn't put the new %1 folder in place."), def.label)
    end
    return true
end

-- The previous folder back in place (after a bad update).
function CO.rollback(id)
    local live, prev = CO.folder(id), CO.folder(id) .. ".prev"
    if lfs.attributes(prev, "mode") ~= "directory" then return nil, _("There is no previous version to go back to.") end
    local gone = live .. ".broken"
    CO.rmrf(gone)
    if lfs.attributes(live, "mode") == "directory" and not os.rename(live, gone) then
        return nil, _("Couldn't move the current folder aside.")
    end
    if not os.rename(prev, live) then
        os.rename(gone, live)
        return nil, _("Couldn't restore the previous version.")
    end
    CO.rmrf(gone)
    return true
end
-- ===== CO end =====

local function doCwaRawFormRequest(cwa_url, cookie, method, path, form_fields, extra_headers, socks5_proxy)
    local headers = {}
    for k, v in pairs(extra_headers or {}) do headers[k] = v end
    if cookie then headers["Cookie"] = cookie end

    local body
    if form_fields then
        local parts = {}
        for k, v in pairs(form_fields) do
            table.insert(parts, socketurl.escape(k) .. "=" .. socketurl.escape(v))
        end
        body = table.concat(parts, "&")
        headers["Content-Type"] = "application/x-www-form-urlencoded"
        headers["Content-Length"] = tostring(#body)
    end

    local url = cwa_url .. path
    debugLog("[cwa] -> " .. method .. " " .. url)

    socketutil:set_timeout(15, 45)
    local sink, sink_table = socketutil.table_sink()
    local request = { method = method, url = url, headers = headers, sink = sink }
    if body then request.source = ltn12.source.string(body) end
    if socks5_proxy and socks5_proxy ~= "" then
        local proxy_host, proxy_port = socks5_proxy:match("^([^:]+):(%d+)$")
        if proxy_host then
            request.create = function() return makeSocks5Socket(proxy_host, tonumber(proxy_port)) end
        end
    end

    local ok, code, resp_headers = pcall(function()
        return socket.skip(1, http.request(request))
    end)
    socketutil:reset_timeout()

    if not ok then
        debugLog("[cwa] <- connection error: " .. tostring(code))
        return nil, nil, nil, _("Couldn't reach Calibre-Web -- check the Calibre-Web URL in Settings.")
    end
    local content = table.concat(sink_table)
    debugLog("[cwa] <- HTTP " .. tostring(code) .. ", body length " .. tostring(#content))
    return content, code, resp_headers
end

local function extractCsrfToken(html_body)
    return html_body and html_body:match('csrf_token"%s+value="([^"]+)"')
end

-- Returns (cookie, err). The cookie carries the authenticated session for
-- every subsequent doCwaRawFormRequest/upload call in this same process.
local function doCwaLogin(cwa_url, username, password, socks5_proxy)
    local login_page, code1, headers1 = doCwaRawFormRequest(cwa_url, nil, "GET", "/login", nil, nil, socks5_proxy)
    if not login_page then return nil, _("Couldn't reach Calibre-Web's login page.") end
    -- Flask-WTF ties the csrf_token to the specific pre-login session it
    -- was issued under -- confirmed live: posting the token back without
    -- also carrying this cookie forward gets a 400, not an auth failure.
    local pre_login_cookie = extractSessionCookie(headers1)
    local csrf_token = extractCsrfToken(login_page)
    if not csrf_token then
        return nil, _("Couldn't find Calibre-Web's login form -- its page layout may have changed.")
    end

    local body, code2, headers2 = doCwaRawFormRequest(cwa_url, pre_login_cookie, "POST", "/login", {
        csrf_token = csrf_token,
        username = username or "",
        password = password or "",
        submit = "Login",
    }, nil, socks5_proxy)
    if not body then return nil, _("Couldn't reach Calibre-Web's login page.") end
    local cookie = extractSessionCookie(headers2)
    if not cookie or (code2 ~= 200 and code2 ~= 302) then
        return nil, _("Calibre-Web login failed -- check the Calibre-Web username/password in Settings.")
    end
    return cookie
end

local function doCwaMultipartUpload(cwa_url, cookie, filename, file_bytes, socks5_proxy)
    -- A fresh csrf_token from an authenticated page -- the one from the
    -- login form above is single-use/tied to the pre-login session,
    -- confirmed while building fix_description.py: reusing it against an
    -- authenticated POST elsewhere failed until a token was re-pulled
    -- from a page fetched *with* the session cookie attached.
    local home_body = doCwaRawFormRequest(cwa_url, cookie, "GET", "/", nil, nil, socks5_proxy)
    local csrf_token = home_body and extractCsrfToken(home_body)
    if not csrf_token then
        return nil, nil, _("Couldn't get a fresh CSRF token from Calibre-Web.")
    end

    local boundary = "----shelfmarkkoplugin" .. tostring(os.time())
    local parts = {
        "--" .. boundary .. "\r\n",
        'Content-Disposition: form-data; name="btn-upload"; filename="' .. filename .. '"\r\n',
        "Content-Type: application/epub+zip\r\n\r\n",
        file_bytes,
        "\r\n--" .. boundary .. "--\r\n",
    }
    local body = table.concat(parts)

    local headers = {
        Cookie = cookie,
        ["X-CSRFToken"] = csrf_token,
        ["Content-Type"] = "multipart/form-data; boundary=" .. boundary,
        ["Content-Length"] = tostring(#body),
    }

    local url = cwa_url .. "/upload"
    debugLog("[cwa] -> POST " .. url .. " (uploading " .. filename .. ", " .. #file_bytes .. " bytes)")
    socketutil:set_timeout(20, 90)
    local sink, sink_table = socketutil.table_sink()
    local request = { method = "POST", url = url, headers = headers, sink = sink, source = ltn12.source.string(body) }
    if socks5_proxy and socks5_proxy ~= "" then
        local proxy_host, proxy_port = socks5_proxy:match("^([^:]+):(%d+)$")
        if proxy_host then
            request.create = function() return makeSocks5Socket(proxy_host, tonumber(proxy_port)) end
        end
    end
    local ok, code = pcall(function() return socket.skip(1, http.request(request)) end)
    socketutil:reset_timeout()
    if not ok then
        debugLog("[cwa] <- connection error: " .. tostring(code))
        return nil, nil, _("Upload to Calibre-Web failed -- connection error.")
    end
    debugLog("[cwa] <- HTTP " .. tostring(code) .. ", body length " .. tostring(#table.concat(sink_table)))
    return true, code
end

-- ===== device-to-device settings transfer (QR code / paste) =====
--
-- (The one-time pad described here is the ORIGINAL scheme, kept so codes
-- from an older Bookbridge still import. New codes use PAIR below: a
-- 32-byte key in the QR, a sha256 keystream and an HMAC, with the
-- ciphertext fetched from the other reader over the Wi-Fi or, between
-- networks, from the pairing relay.)
--
-- No crypto library exists anywhere in KOReader's Lua environment
-- (confirmed by a full search of its frontend/ffi/common trees for
-- anything sha/aes/crypt/cipher/hmac-shaped) -- hand-rolling a real
-- cipher like AES from scratch was the alternative, and that's a real
-- bug-surface risk to get subtly wrong for something claiming to be
-- secure. A one-time pad sidesteps that entirely: XOR the plaintext with
-- a key that is (a) truly random, (b) exactly as long as the message,
-- and (c) never reused -- all three genuinely guaranteed here, since a
-- fresh key is generated from scratch for every single use of this
-- feature -- and it is information-theoretically unbreakable, not just
-- "good enough". The pairing relay (homeserver-configs/
-- shelfmark-pairing-relay) only ever sees the ciphertext; the key travels
-- separately, folded into the same QR code/pairing text, and never
-- touches that service at all.

-- /dev/urandom, not math.random -- math.random is a plain PRNG (seeded
-- from time in KOReader), predictable enough that it must never be used
-- for anything claiming real secrecy. /dev/urandom is a real CSPRNG
-- backed by the kernel, present and world-readable on both Linux-based
-- platforms this plugin runs on (the Kindle and Android).
local function randomBytes(n)
    local f = io.open("/dev/urandom", "rb")
    if not f then return nil, _("Couldn't open /dev/urandom for randomness.") end
    local bytes = f:read(n)
    f:close()
    if not bytes or #bytes ~= n then
        return nil, _("Couldn't read enough randomness from /dev/urandom.")
    end
    return bytes
end

-- Symmetric: the same function encrypts and decrypts, since XOR is its
-- own inverse. Both arguments must be the same length.
local function xorBytes(a, b)
    if #a ~= #b then return nil, "xorBytes: length mismatch" end
    local out = {}
    for i = 1, #a do
        out[i] = string.char(bit.bxor(a:byte(i), b:byte(i)))
    end
    return table.concat(out)
end

local function doPairingUpload(relay_url, ciphertext_b64, socks5_proxy)
    local headers = { ["Content-Type"] = "application/json" }
    local body = JSON.encode({ ciphertext = ciphertext_b64 })
    headers["Content-Length"] = tostring(#body)

    local url = relay_url .. "/pair"
    debugLog("[pair] -> POST " .. url)
    socketutil:set_timeout(10, 20)
    local sink, sink_table = socketutil.table_sink()
    local request = { method = "POST", url = url, headers = headers, sink = sink, source = ltn12.source.string(body) }
    if socks5_proxy and socks5_proxy ~= "" then
        local proxy_host, proxy_port = socks5_proxy:match("^([^:]+):(%d+)$")
        if proxy_host then
            request.create = function() return makeSocks5Socket(proxy_host, tonumber(proxy_port)) end
        end
    end
    local ok, code = pcall(function() return socket.skip(1, http.request(request)) end)
    socketutil:reset_timeout()
    -- (a refused connection comes back as nil, "refused" -- a string where
    -- the status code would be, not an error)
    if not ok or type(code) ~= "number" then
        debugLog("[pair] <- connection error: " .. tostring(code))
        return nil, nil, _("Couldn't reach the pairing relay -- check its URL.")
    end
    local content = table.concat(sink_table)
    debugLog("[pair] <- HTTP " .. tostring(code))
    if code ~= 200 then
        return nil, code, _("Pairing relay rejected the request.")
    end
    local decode_ok, decoded = pcall(JSON.decode, content)
    if not decode_ok or type(decoded) ~= "table" or type(decoded.code) ~= "string" then
        return nil, code, _("Pairing relay gave an unexpected response.")
    end
    return decoded.code, code
end

-- Ships the debug log to the pairing relay's POST /log, so a problem seen on
-- a phone or Kindle can be read on the homeserver without adb, screenshots of
-- the log viewer, or remoting into the device. Plain text; the relay files it
-- under a timestamped name and never serves it back.
local CLIPBOARD_RECEIVER_PORT = tonumber(os.getenv("BOOKBRIDGE_CLIPBOARD_PORT")) or 8090
-- One receiver per KOReader, not per plugin instance: KOReader makes a new
-- Bookbridge each time the file browser or a book opens, and the port can
-- only be bound once. `owner` is the newest instance, which answers.
-- (Kept in package.loaded so two installed copies share it too.)
local CLIP = package.loaded["bookbridge.clipboard_receiver"] or { server = nil, mq = nil, owner = nil, qr = nil, session = nil, fw = nil }

-- ===== PAIR begin =====
-- Settings from one reader to another with nothing hosted. The reader
-- showing the code encrypts its settings with a fresh 32-byte key and
-- serves the ciphertext ONCE, for five minutes, from the HTTP receiver it
-- already runs for "Type on your phone" (CLIP, port 8090). The code the
-- other reader gets -- scanned from the QR with a phone and sent over with
-- Type on your phone, or typed -- is ~90 characters: its address, a short
-- selector and the key. The key never leaves the code; the receiver only
-- ever hands out ciphertext plus its MAC, so photographing the ciphertext
-- or guessing the selector gives nothing without the key. Between two
-- networks the same blob goes through the server's pairing relay instead.
--
-- Cipher: XOR with a keystream of sha256(key .. counter) blocks (ffi/sha2,
-- part of KOReader), authenticated by HMAC-SHA256(key, ciphertext)
-- truncated to 16 bytes. The key is used once, for one blob.
local PAIR = {}
PAIR.TTL = 300          -- seconds an offer stays fetchable (the QR's own timeout)
PAIR.MAX_TRIES = 10     -- wrong selectors before the offer is dropped
PAIR.VERSION = 2
-- Everything another reader of yours needs; never the download folder (a
-- device's own), the Anna's session/mirror cache (renewed on its own), the
-- companion install records or the update source.
PAIR.FIELDS = {
    "server_url", "username", "password", "socks5_proxy",
    "cwa_url", "cwa_username", "cwa_password",
    "annas_url", "annas_download_key", "annas_tld",
    "hardcover_token", "hardcover_language", "hardcover_progress_sync", "hardcover_review_qr_enabled",
    "sources_order", "sources_enabled", "sources_stop_first", "sources_stop_exact",
    "companions_in_ko_menu", "ai_relay_url", "ai_relay_token", "pairing_relay_url",
}

function PAIR.b64url(s)
    return (mime.b64(s):gsub("+", "-"):gsub("/", "_"):gsub("=+$", ""))
end

function PAIR.unb64url(s)
    if type(s) ~= "string" or s == "" or s:find("[^%w%-_]") then return nil end
    s = s:gsub("-", "+"):gsub("_", "/")
    s = s .. string.rep("=", (4 - #s % 4) % 4)
    local ok, out = pcall(mime.unb64, s)
    return ok and out or nil
end

function PAIR.sha2()
    local ok, sha2 = pcall(require, "ffi/sha2")
    if ok and type(sha2) == "table" and sha2.sha256 and sha2.hmac and sha2.hex_to_bin then return sha2 end
    return nil
end

-- n bytes of keystream for this key: sha256(key .. block number) blocks
function PAIR.keystream(key, n)
    local sha2 = PAIR.sha2()
    if not sha2 then return nil end
    local parts, have, i = {}, 0, 0
    while have < n do
        local ctr = string.char(bit.band(bit.rshift(i, 24), 255), bit.band(bit.rshift(i, 16), 255),
            bit.band(bit.rshift(i, 8), 255), bit.band(i, 255))
        local block = sha2.hex_to_bin(sha2.sha256(key .. ctr))
        parts[#parts + 1] = block
        have = have + #block
        i = i + 1
    end
    return table.concat(parts):sub(1, n)
end

function PAIR.mac(key, data)
    local sha2 = PAIR.sha2()
    if not sha2 then return nil end
    return sha2.hex_to_bin(sha2.hmac(sha2.sha256, key, data)):sub(1, 16)
end

-- -> blob (ciphertext .. 16-byte mac) | nil, err
function PAIR.seal(plaintext, key)
    local stream = PAIR.keystream(key, #plaintext)
    if not stream then return nil, _("This KOReader has no sha2 library, so settings can't be encrypted here.") end
    local ciphertext = xorBytes(plaintext, stream)
    return ciphertext .. PAIR.mac(key, ciphertext)
end

-- -> plaintext | nil, err
function PAIR.open(blob, key)
    if type(blob) ~= "string" or #blob < 17 or type(key) ~= "string" or #key ~= 32 then
        return nil, _("Pairing data looked corrupted (bad encoding or length).")
    end
    local ciphertext, mac = blob:sub(1, -17), blob:sub(-16)
    local want = PAIR.mac(key, ciphertext)
    if not want then return nil, _("This KOReader has no sha2 library, so settings can't be decrypted here.") end
    if want ~= mac then return nil, _("The code and the settings don't match -- a mistyped code, or settings shown for another code.") end
    return xorBytes(ciphertext, PAIR.keystream(key, #ciphertext))
end

-- The three shapes a pairing text can have.
-- -> { kind = "lan", host, port, code, key } | { kind = "relay", code, key }
--    | { kind = "legacy", code, key_b64 } | nil
function PAIR.parse(text)
    local t = (text or ""):gsub("^%s+", ""):gsub("%s+$", "")
    local host, port, code, key = t:match("^bookbridge%-pair:(%d+%.%d+%.%d+%.%d+):(%d+):(%x+):([%w%-_]+)$")
    if host then
        local k = PAIR.unb64url(key)
        if k and #k == 32 then return { kind = "lan", host = host, port = tonumber(port), code = code:lower(), key = k } end
        return nil
    end
    code, key = t:match("^bookbridge%-pair:relay:(%x+):([%w%-_]+)$")
    if code then
        local k = PAIR.unb64url(key)
        if k and #k == 32 then return { kind = "relay", code = code:lower(), key = k } end
        return nil
    end
    local lcode, key_b64 = t:match("^shelfmark%-pair:([0-9a-f]+):(%S+)$")
    if lcode then return { kind = "legacy", code = lcode, key_b64 = key_b64 } end
    return nil
end

-- What this reader sends: its settings (FIELDS) and which companions it
-- has. (Before v0.9.9 the Reading Ledger's choices came too; a reader that
-- still sends them is simply not listened to.)
function PAIR.collect(bb)
    local out = { v = PAIR.VERSION, wants = {} }
    for _unused, k in ipairs(PAIR.FIELDS) do out[k] = bb[k] end
    for _unused, id in ipairs(CO.ORDER) do
        local st = bb:companionState(id)
        if st.installed then out.wants[#out.wants + 1] = id end
    end
    return out
end

-- The other reader's settings onto this one: a copy, so a field it has
-- cleared is cleared here too. Sessions start afresh; a Kindle's Tailscale
-- proxy must not land on a desktop or a phone (autoTailscaleProxy's rule).
function PAIR.apply(bb, tbl)
    local n = 0
    for _unused, k in ipairs(PAIR.FIELDS) do
        local v = tbl[k]
        -- (A blank Hardcover language means "any language", and is stored as
        -- "": turned into nil it came back as the default "en" at the next
        -- start, and non-English releases then scored as wrong-language.)
        if v == "" and k ~= "hardcover_language" then v = nil end
        if v ~= nil then n = n + 1 end
        bb[k] = v
    end
    local ok_dev, Device = pcall(require, "device")
    if ok_dev and Device and ((Device.isDesktop and Device:isDesktop()) or (Device.isAndroid and Device:isAndroid())) then
        bb.socks5_proxy = nil
    end
    bb.annas_session, bb.annas_mirrors, bb.session_cookie, bb._status_checks = nil, nil, nil, nil
    return n
end

-- After an import: the companions the other reader has and this one lacks.
function PAIR.offerCompanions(bb, wants)
    local missing = {}
    for _unused, id in ipairs(type(wants) == "table" and wants or {}) do
        local def = CO.DEF[id]
        if def and CO.offered(id) then
            local st = bb:companionState(id)
            if not st.installed and not st.linked then missing[#missing + 1] = id end
        end
    end
    if #missing == 0 then return false end
    local labels = {}
    for _unused, id in ipairs(missing) do labels[#labels + 1] = CO.DEF[id].label end
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = T(_("The other reader uses %1. Install %2 here too? (Downloaded from their GitHub releases and checked; KOReader restarts afterwards.)"),
            table.concat(labels, _(" and ")), #missing == 1 and _("it") or _("them")),
        ok_text = _("Install"),
        cancel_text = _("Not now"),
        ok_callback = function()
            local Trapper = require("ui/trapper")
            Trapper:wrap(function()
                local changes = {}
                for _u2, id in ipairs(missing) do
                    local what = bb:installCompanion(id, { auto = true })
                    if what == "installed" or what == "updated" then
                        changes[#changes + 1] = { def = CO.DEF[id], version = bb:companionState(id).version or "?", what = what }
                    end
                end
                if #changes > 0 then bb:askCompanionRestart(changes) end
            end)
        end,
    })
    return true
end
-- ===== PAIR end =====

local function doDebugLogUpload(relay_url, text, socks5_proxy)
    local headers = {
        ["Content-Type"] = "text/plain; charset=utf-8",
        ["Content-Length"] = tostring(#text),
    }
    local url = relay_url .. "/log"
    debugLog("[log] -> POST " .. url .. " (" .. #text .. " bytes)")
    socketutil:set_timeout(15, 60)
    local sink, sink_table = socketutil.table_sink()
    local request = { method = "POST", url = url, headers = headers, sink = sink, source = ltn12.source.string(text) }
    if socks5_proxy and socks5_proxy ~= "" then
        local proxy_host, proxy_port = socks5_proxy:match("^([^:]+):(%d+)$")
        if proxy_host then
            request.create = function() return makeSocks5Socket(proxy_host, tonumber(proxy_port)) end
        end
    end
    local ok, code = pcall(function() return socket.skip(1, http.request(request)) end)
    socketutil:reset_timeout()
    if not ok then
        debugLog("[log] <- connection error: " .. tostring(code))
        return nil, nil, _("Couldn't reach the server -- check the pairing relay URL under Settings > Connections > Server settings.")
    end
    local content = table.concat(sink_table)
    debugLog("[log] <- HTTP " .. tostring(code))
    if code == 404 then
        return nil, code, _("The server doesn't accept debug logs (its relay needs LOG_DIR set).")
    elseif code ~= 200 then
        return nil, code, T(_("Server refused the log (HTTP %1)."), tostring(code))
    end
    local decode_ok, decoded = pcall(JSON.decode, content)
    if not decode_ok or type(decoded) ~= "table" or type(decoded.id) ~= "string" then
        return nil, code, _("Server gave an unexpected response.")
    end
    return decoded.id, code
end

local function doPairingDownload(relay_url, pair_code, socks5_proxy)
    local url = relay_url .. "/pair/" .. pair_code
    debugLog("[pair] -> GET " .. url)
    socketutil:set_timeout(10, 20)
    local sink, sink_table = socketutil.table_sink()
    local request = { method = "GET", url = url, headers = {}, sink = sink }
    if socks5_proxy and socks5_proxy ~= "" then
        local proxy_host, proxy_port = socks5_proxy:match("^([^:]+):(%d+)$")
        if proxy_host then
            request.create = function() return makeSocks5Socket(proxy_host, tonumber(proxy_port)) end
        end
    end
    local ok, code = pcall(function() return socket.skip(1, http.request(request)) end)
    socketutil:reset_timeout()
    -- (a refused connection comes back as nil, "refused" -- a string where
    -- the status code would be, not an error)
    if not ok or type(code) ~= "number" then
        debugLog("[pair] <- connection error: " .. tostring(code))
        return nil, nil, _("Couldn't reach the pairing relay -- check its URL.")
    end
    local content = table.concat(sink_table)
    debugLog("[pair] <- HTTP " .. tostring(code))
    if code == 404 then
        return nil, code, _("That code has already been used or has expired.")
    end
    if code ~= 200 then
        return nil, code, _("Pairing relay rejected the request.")
    end
    local decode_ok, decoded = pcall(JSON.decode, content)
    if not decode_ok or type(decoded) ~= "table" or type(decoded.ciphertext) ~= "string" then
        return nil, code, _("Pairing relay gave an unexpected response.")
    end
    return decoded.ciphertext, code
end

-- Lightweight, deliberately non-general OPDS/Atom parsing -- plain string
-- patterns rather than a real XML parser, since this only ever has to
-- understand feeds from one specific, already-inspected server (CWA), not
-- arbitrary OPDS catalogs. Pulls just title/author/the acquisition
-- download link out of each <entry>, preferring an epub acquisition link
-- when an entry happens to have more than one format available.
-- Not just for OPDS/XML despite the name's origin -- confirmed live that
-- Shelfmark's own JSON /api/releases response passes indexer release
-- titles through with raw HTML entities still in them too (e.g. "&amp;"
-- showing up literally on-screen instead of "&"), so this gets reused for
-- release titles as well, not just CWA's Atom feed.
local function decodeHtmlEntities(s)
    if not s then return s end
    return (s:gsub("&#34;", '"'):gsub("&#39;", "'"):gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&amp;", "&"))
end

local function parseOpdsEntries(xml)
    local entries = {}
    for entry_xml in xml:gmatch("<entry>(.-)</entry>") do
        local title = decodeHtmlEntities(entry_xml:match("<title>(.-)</title>"))
        local author = decodeHtmlEntities(entry_xml:match("<author>%s*<name>(.-)</name>"))
        -- CWA's own stable per-book identifier (independent of title/href,
        -- which can both change) -- kept so a redownload can be tracked
        -- for auto-sync even across a metadata edit that changes the
        -- title. Matches what CWA's /ajax/book/<uuid> endpoint expects.
        local uuid = entry_xml:match("<id>urn:uuid:(.-)</id>")
        local best_href, best_type
        for link_tag in entry_xml:gmatch("<link[^>]->") do
            if link_tag:find('rel="http://opds%-spec%.org/acquisition"') then
                local href = link_tag:match('href="([^"]+)"')
                local ltype = link_tag:match('type="([^"]+)"')
                if href and (not best_href or (ltype and ltype:find("epub", 1, true))) then
                    best_href, best_type = href, ltype
                end
            end
        end
        -- the series (CWA's feed carries it as calibre:series since #1361),
        -- the year and the summary: what applyServerMetadata puts in
        -- KOReader's record of a downloaded book
        local series = entry_xml:match("<calibre:series>(.-)</calibre:series>") or entry_xml:match("<dcterms:isPartOf>(.-)</dcterms:isPartOf>")
        local series_index = tonumber(entry_xml:match("<calibre:series_index>(.-)</calibre:series_index>") or "")
        local summary = entry_xml:match('<summary[^>]*>(.-)</summary>')
        local year = entry_xml:match("<published>(%d%d%d%d)")
        if title and best_href then
            table.insert(entries, { title = title, author = author, href = best_href, type = best_type, uuid = uuid,
                series = series and decodeHtmlEntities(series) or nil, series_index = series_index,
                description = summary and summary ~= "" and decodeHtmlEntities(summary) or nil,
                year = year and year ~= "0101" and year or nil })
        end
    end
    return entries
end

-- ===== library sync (device <-> CWA, no SSH/homeserver script needed) =====
--
-- Mirrors homeserver-configs/scripts/shelfmark-kindle-sync/sync.py, but
-- runs entirely on-device over plain HTTP -- built for platforms (Android
-- KOReader, notably) that don't have an SSH server the way the jailbroken
-- Kindle does, so that script has no way to reach in. Same registry file,
-- same idea in both directions: books that appear locally by any means
-- (this plugin's own downloads, a different KOReader plugin, a file
-- copied on manually) get matched against CWA or uploaded as new: books
-- already tracked get checked against CWA for changes and re-pulled.

-- "by": a "Title by Author" filename would otherwise carry one word no
-- candidate's title or author could ever explain, and fail to match itself.
local SYNC_STOPWORDS = { the = true, a = true, an = true, of = true, ["and"] = true, novel = true, by = true }

-- Structural scaffolding that shows up around a series volume number in a
-- filename ("Red Rising Book 2", "Vol. 2", "Part 3"). Deliberately NOT added
-- to SYNC_STOPWORDS: several of these are legitimate title words on their own
-- ("The Book Thief", "The Final Empire"), and dropping them globally would
-- weaken every strict comparison. They're only ever forgiven inside the
-- series-relaxation block, where title, author and series name have already
-- established the match.
local SERIES_STRUCTURE_WORDS = {
    book = true, books = true,
    vol = true, vols = true, volume = true,
    part = true, no = true, num = true,
}

-- The generic noun a filename attaches to a series name ("of the Red Rising
-- Saga", "The Wayward Pines Trilogy"). Like SERIES_STRUCTURE_WORDS, forgiven
-- only inside the series-relaxation block, never in strict matching.
local SERIES_SUFFIX_WORDS = {
    saga = true, series = true, trilogy = true, cycle = true,
    chronicles = true, sequence = true, collection = true,
}

-- "IV" -> 4. Returns nil for anything that isn't a well-formed roman numeral,
-- so ordinary words made of these letters ("civil", "lix") are never numbers.
local ROMAN_VALUES = { i = 1, v = 5, x = 10, l = 50, c = 100 }
local function romanToNumber(s)
    if type(s) ~= "string" or s == "" or s:find("[^ivxlc]") then return nil end
    local total, prev = 0, 0
    for k = #s, 1, -1 do
        local v = ROMAN_VALUES[s:sub(k, k)]
        if v < prev then total = total - v else total = total + v end
        prev = v
    end
    -- Reject malformed forms ("iiii", "vv", "ic") by round-tripping.
    local check, n = "", total
    for _, pair in ipairs({ {100, "c"}, {90, "xc"}, {50, "l"}, {40, "xl"}, {10, "x"}, {9, "ix"}, {5, "v"}, {4, "iv"}, {1, "i"} }) do
        while n >= pair[1] do check = check .. pair[2]; n = n - pair[1] end
    end
    if check ~= s then return nil end
    return total
end

-- The volume numbers a title or filename carries -- "Book 2", "(1)", "02",
-- "Vol. IV", "The Dark Tower I" -- as a set of numbers plus a token->number
-- map. Word matching can't see these: a single digit is shorter than the
-- two-character minimum for a word, a roman "I" is a single letter, and
-- "(Book 2)" is a parenthetical the normalizer strips, so "Dungeon Crawler
-- Carl Book 2" and book 1 compared equal and a "Book 2" file registered as
-- book 1 (caught by the negative-control sweep). Volume numbers are handled
-- explicitly instead, by the compatibility gate in doSyncLibrary.
--
-- Digits count from 1 to 999: a 4-digit number is a year or a title ("1984",
-- "2001"), never a volume. Roman numerals count when two or more letters
-- long ("II", "IV"); a lone "I"/"V"/"X" is also an English word or an
-- initial, so it counts only directly after a series label ("Book I") or at
-- the end of a segment ("The Dark Tower I: ...", "... Tower I - King").
local function volumeNumbersOf(text)
    local nums, by_token = {}, {}
    if type(text) ~= "string" then return nums, by_token end
    local lower = text:lower()
    local prev = nil
    for token, after in lower:gmatch("%f[%w](%w+)%f[%W]()") do
        local n = tonumber(token)
        if n then
            if n >= 1 and n <= 999 and token:find("^%d+$") then
                nums[n] = true; by_token[token] = n
            end
        else
            local r = romanToNumber(token)
            if r then
                local next_char = lower:sub(after):match("^%s*(.?)")
                local segment_end = (next_char == "" or next_char:find("[:_%(%)%[%]%-,]") ~= nil)
                if #token >= 2 or SERIES_STRUCTURE_WORDS[prev] or segment_end then
                    nums[r] = true; by_token[token] = r
                end
            end
        end
        prev = token
    end
    return nums, by_token
end

-- Repeatedly strips a *trailing* "(...)" group -- never content in the
-- middle of a title, which is far more likely to be meaningfully
-- title-distinguishing rather than noise. Two independent, confirmed-live
-- reasons this exists: (1) CWA's own metadata enrichment routinely appends
-- a trailing parenthetical -- "(Red Rising Series Book 2)", "(Book 3)",
-- etc -- that the original, pre-import filename never had and never could
-- have predicted, which broke titleWordsSubsetOf's match and caused
-- doSyncLibrary to silently re-upload a genuine duplicate on every
-- subsequent run (caught via CWA's own ingest logs: three separate "Golden
-- Son" uploads over two days). (2) Some sources -- confirmed live for
-- zlibrary.koplugin -- save files as "Title (Author) (mirror domains
-- tried).epub"; searching CWA with that trailing domain-list junk left in
-- returns zero results even when the book is already in the catalog under
-- a clean title, which is a different failure mode with the same
-- symptom -- caught the same way, "Fourth Wing" uploaded twice.
local function stripTrailingParenGroups(text)
    while true do
        local stripped = text:gsub("%s*%b()%s*$", " ")
        if stripped == text then break end
        text = stripped
    end
    return text
end

-- Folds accented Latin characters to their ASCII base so a title written
-- both ways compares equal.
--
-- Without this, "Les Miserables" in CWA and "Les Misérables" on disk produce
-- entirely different words, the matcher finds nothing, and the book is
-- UPLOADED AGAIN -- a silent duplicate, which is the costliest failure this
-- matcher has. Real risk here, not theoretical: this library already holds
-- titles with curly apostrophes and names like "Joandomènec Ros i Aragonès",
-- and sources disagree constantly about whether to keep the accents.
--
-- Keyed by UTF-8 byte sequence because LuaJIT has no unicode support; covers
-- Latin-1 Supplement and the common Latin Extended-A letters, which is what
-- Western-language book metadata actually uses.
local DIACRITIC_FOLD = {
    ["\xC3\xA0"]="a",["\xC3\xA1"]="a",["\xC3\xA2"]="a",["\xC3\xA3"]="a",["\xC3\xA4"]="a",["\xC3\xA5"]="a",
    ["\xC3\xA8"]="e",["\xC3\xA9"]="e",["\xC3\xAA"]="e",["\xC3\xAB"]="e",
    ["\xC3\xAC"]="i",["\xC3\xAD"]="i",["\xC3\xAE"]="i",["\xC3\xAF"]="i",
    ["\xC3\xB2"]="o",["\xC3\xB3"]="o",["\xC3\xB4"]="o",["\xC3\xB5"]="o",["\xC3\xB6"]="o",["\xC3\xB8"]="o",
    ["\xC3\xB9"]="u",["\xC3\xBA"]="u",["\xC3\xBB"]="u",["\xC3\xBC"]="u",
    ["\xC3\xA7"]="c",["\xC3\xB1"]="n",["\xC3\xBD"]="y",["\xC3\xBF"]="y",
    ["\xC3\x9F"]="ss",["\xC3\xA6"]="ae",["\xC5\x93"]="oe",
    ["\xC4\x81"]="a",["\xC4\x93"]="e",["\xC4\xAB"]="i",["\xC5\x8D"]="o",["\xC5\xAB"]="u",
    ["\xC5\x82"]="l",["\xC5\xA1"]="s",["\xC5\xBE"]="z",["\xC4\x8D"]="c",["\xC5\x99"]="r",
}
local function foldDiacritics(text)
    -- Lowercased first by the caller, so only the lowercase forms are needed.
    return (text:gsub("[\xC3\xC4\xC5][\x80-\xBF]", function(seq)
        return DIACRITIC_FOLD[seq] or seq
    end))
end

local function normalizeTitleWords(text)
    if not text then return {} end
    -- Square brackets are tags in every source seen -- "[Series 02]",
    -- "[Crouch, Blake]", "[Kindle Edition]", "[2013]" -- never title
    -- content, so they get exactly the parenthesis treatment below (marker
    -- groups dropped, trailing groups stripped). Left alone, "[Kindle
    -- Edition]" was two unexplainable words and a permanent non-match.
    text = text:gsub("%[", "("):gsub("%]", ")")
    -- A spaced en/em dash is the " - " separator (doSyncLibrary normalises
    -- it the same way), and must be before the rule below sees it.
    text = text:gsub("%s+\xE2\x80[\x93\x94]%s+", " - ")
    -- A "(...)" group directly before the " - author" separator is trailing
    -- on the TITLE, even though it isn't at the end of the whole filename.
    -- stripTrailingParenGroups only looks at the very end, so
    -- "The Dark Forest (The Three-Body Problem Series Book 2) - Cixin Liu"
    -- kept "problem/series/three/book/body" while CWA's own title -- where
    -- the same group IS at the end -- had them stripped. The words could
    -- never be explained, so the book never matched itself and was uploaded
    -- again on every sync. Found by generating filename shapes for every
    -- book in the library and checking each still matches itself.
    -- " by " is the same separator in a "Title by Author" name ("Pines
    -- (Wayward Pines) by Blake Crouch" -- found by the dry-run sweep).
    text = text:gsub("%s*%b()%s*(%s%-%s)", "%1")
    text = text:gsub("%s*%b()%s*(%s[Bb]y%s)", "%1")
    -- A parenthetical that names a series, volume or edition is annotation
    -- wherever it sits, not title content -- "(The Three-Body Problem Series
    -- Book 2)", "(Harry Potter, Book 6)", "(Royal Elite Special Edition)".
    -- Only stripped when it actually contains one of those markers, so a
    -- meaningful mid-title parenthetical (a year, a disambiguator) is left
    -- alone -- which is why stripTrailingParenGroups stays end-anchored.
    text = text:gsub("%s*(%b())", function(group)
        local inner = group:lower()
        if inner:find("book") or inner:find("series") or inner:find("edition")
                or inner:find("volume") or inner:find("trilogy") or inner:find("saga") then
            return " "
        end
        return group
    end)
    -- Parens optional: the tag shows up both as "(Z-Library)" and bare,
    -- as in "Recursion Blake Crouch Z-Library.epub". Only the
    -- parenthesized form used to be stripped, which left a stray
    -- "library" word behind for the bare form -- and since the matcher
    -- below requires every filename word to be explained by the
    -- candidate's own title+author, that one leftover word made a book
    -- fail to match *itself* (confirmed by a regression test: CWA title
    -- "Recursion" + author "Blake Crouch" vs. this exact filename).
    text = text:lower()
    -- Strip domain-like tokens ("z-library.sk", "1lib.sk", "z-lib.sk")
    -- before the bare-tag strip below, so a tag written as a domain is
    -- consumed whole rather than leaving its TLD behind. Confirmed live,
    -- and the cause of five books sitting in "returned results but none
    -- matched confidently -- skipped" on every single sync forever: these
    -- filenames end in a LIST of mirror domains, and stripping only the
    -- literal word "z-library" left "sk", "1lib" and "lib" as filename
    -- words. The matcher requires every filename word to be explained by
    -- the candidate's title+author, so those leftovers made each book fail
    -- to match ITSELF -- never a duplicate upload (the skip rule caught
    -- that), just permanently stuck.
    --
    -- Matched generically rather than by listing known mirrors: the domain
    -- list changes over time, and any "word.tld" token is junk for title
    -- matching regardless of which source added it. Safe against real
    -- titles -- a book title containing a bare domain is vanishingly rare,
    -- and the file extension is already stripped off before this is called.
    text = text:gsub("[%w%-]+%.%a%a+", " ")
    text = text:gsub("%(?z%-library%)?", "")
    text = stripTrailingParenGroups(text)
    text = foldDiacritics(text)
    -- Underscore first: Lua's %w counts "_" as a word character, so
    -- "Red Rising 4_ Iron Gold" tokenized to "4_" -- a word that appears in
    -- no CWA title, leaving it permanently unexplained and the book
    -- permanently unmatched (i.e. re-uploaded every sync). The underscore is
    -- only ever a stand-in for a colon in these filenames, never content.
    -- Typographic punctuation -> plain space, BEFORE the high-byte-preserving
    -- pass below. Keeping high bytes is what lets Cyrillic/CJK titles work at
    -- all, but it also means a curly apostrophe or en dash would count as a
    -- word character and fuse words together: "Handmaid\xE2\x80\x99s" became one
    -- token that no straight-quoted copy could ever equal. This library holds
    -- titles punctuated exactly that way ("The Handmaid's Tale", "Ender's
    -- Game"), so this is a live case, not a hypothetical.
    text = text:gsub("\xE2\x80[\x80-\xBF]", " ")   -- quotes, en/em dash, ellipsis
    text = text:gsub("\xC2[\xA0\xAD]", " ")        -- non-breaking space, soft hyphen
    text = text:gsub("\xEF\xAC\x81", "fi")          -- fi ligature
    text = text:gsub("\xEF\xAC\x82", "fl")          -- fl ligature
    -- Combining marks (NFD): "e" + U+0301 must equal the precomposed "e".
    -- foldDiacritics above only handles the precomposed forms.
    text = text:gsub("\xCC[\x80-\xBF]", "")
    text = text:gsub("\xCD[\x80-\xAF]", "")
    text = text:gsub("_", " ")
    -- A series label directly followed by a number -- "Book 2", "Vol. 3",
    -- "Part 1" -- is scaffolding around that number, not title content, and
    -- sources disagree about whether to parenthesize it. Confirmed live on
    -- this device, and it was a duplicate upload waiting to happen: the
    -- file "Carl's Doomsday Scenario_ Dungeon Crawler Carl (Book 2) - Matt
    -- Dinniman" lost its whole "(Book 2)" group to the paren strip above,
    -- while CWA's own title "Carl's Doomsday Scenario: Dungeon Crawler
    -- Carl Book 2" kept the bare word "book". One side had a word the
    -- other could never explain, so every matching tier rejected the
    -- book's own entry and the file fell through to upload. Dropping the
    -- label on BOTH sides (the number stays, so "Book 12" and "Book 13"
    -- remain distinct) makes the comparison symmetric again. Only the
    -- label-plus-number pair is touched: "The Book Thief" keeps its
    -- "book", exactly as the SERIES_STRUCTURE_WORDS note above requires.
    for label in pairs(SERIES_STRUCTURE_WORDS) do
        text = text:gsub("%f[%a]" .. label .. "%.?%s+(%d+)", "%1")
    end
    -- \128-\255 alongside %w: Lua patterns are byte-oriented and %w matches
    -- ASCII alphanumerics ONLY, so every non-Latin script -- Cyrillic, Greek,
    -- CJK, Arabic -- was treated as punctuation and erased. A Russian or
    -- Japanese title normalized to an EMPTY word set, which can never satisfy
    -- titleWordsSubsetOf, so such a book could never match itself and would
    -- be re-uploaded on every single sync. Keeping the high bytes lets those
    -- titles compare byte-for-byte, which is all that's needed here (both
    -- sides come from the same UTF-8 sources).
    text = text:gsub("[^%w\128-\255]+", " ")
    local words = {}
    local any_token = false
    for w in text:gmatch("%S+") do
        any_token = true
        if not SYNC_STOPWORDS[w] and #w > 1 then
            words[w] = true
        end
    end
    -- Degenerate titles: "S." (J.J. Abrams), "A", "It" written as "I.T."
    -- normalize to nothing, because every token is a single character. An
    -- empty word set can never satisfy titleWordsSubsetOf, so such a book
    -- could never match itself -- and a book that never matches is uploaded
    -- again on every single sync. Falling back to the short tokens keeps
    -- them comparable. Only ever runs when the normal pass found nothing,
    -- so it cannot loosen matching for any ordinary title.
    if next(words) == nil and any_token then
        for w in text:gmatch("%S+") do
            if not SYNC_STOPWORDS[w] then words[w] = true end
        end
    end
    return words
end

-- True only when title_words is a subset of filename_words AND filename_words
-- is fully explained by title_words plus author_words -- deliberately exact,
-- no fuzzy scoring. A looser "closest match" approach already mixed up
-- "Pines" and "Wayward Pines - 02 Wayward" for two different files during
-- the first (manual) pass at this same kind of matching for the
-- homeserver-side script -- better to flag ambiguity than guess wrong
-- silently.
--
-- The author-bound check (added after the subset-only version let a real
-- book get bounced) exists because a short series title is naturally a
-- word-subset of a longer sibling's filename: "Mistborn" is fully contained
-- in "Mistborn - The Well of Ascension - Brandon Sanderson.epub", so a
-- subset-only check matched book 2's file to book 1's already-registered
-- CWA entry and silently skipped a genuinely new book as a "duplicate".
-- Requiring every leftover filename word to be explained by the candidate's
-- own title or author rejects that case ("well"/"ascension" are neither)
-- without reintroducing the fuzzy scoring this function's history already
-- shows doesn't work here.
-- normalizeTitleWords returns a SET, whose iteration order is undefined --
-- so two identical titles could stringify differently. Sorting makes the
-- result a stable key, which the subtitle-uniqueness grouping below relies
-- on to decide whether two CWA rows really share a main title.
local function sortedWordList(word_set)
    local list = {}
    for w in pairs(word_set) do list[#list + 1] = w end
    table.sort(list)
    return list
end

local function titleWordsSubsetOf(title_words, author_words, filename_words)
    local any = false
    for w in pairs(title_words) do
        any = true
        if not filename_words[w] then return false end
    end
    if not any then return false end
    for w in pairs(filename_words) do
        if not title_words[w] and not author_words[w] then return false end
    end
    return true
end

-- Asks shelfmark-ai-relay which of CWA's own candidates is the same book as
-- a local file the deterministic matcher could not resolve.
--
-- Suggestion only: this returns a uuid for the UI to offer, and NOTHING here
-- registers, downloads or uploads anything. The relay is likewise incapable
-- of returning a book that wasn't in the candidate list this function sent
-- (it validates the model's answer against that list server-side), so the
-- worst case for a bad answer is a wrong suggestion the user declines --
-- never a duplicate upload or an overwritten file.
--
-- Generous timeouts: a locally-hosted model on CPU takes a few seconds per
-- book, which is fine for an explicitly-invoked review step but would be far
-- too slow to sit inside the sync loop itself -- which is exactly why this is
-- never called from there.
local function doAiSuggest(relay_url, relay_token, filename, candidates, socks5_proxy)
    if not relay_url or relay_url == "" or not relay_token or relay_token == "" then
        return nil, _("Match suggestions aren't set up -- add a relay URL under Settings.")
    end
    if type(candidates) ~= "table" or #candidates == 0 then
        return nil, _("No Calibre-Web candidates to compare against.")
    end

    -- The relay caps this at 10; trim here too so an oversized request is
    -- never sent in the first place.
    local trimmed = {}
    for i = 1, math.min(#candidates, 10) do
        local c = candidates[i]
        if c and c.uuid and c.title then
            trimmed[#trimmed + 1] = {
                uuid = tostring(c.uuid),
                title = tostring(c.title),
                author = c.author and tostring(c.author) or nil,
            }
        end
    end
    if #trimmed == 0 then
        return nil, _("No usable Calibre-Web candidates to compare against.")
    end

    local body_json = JSON.encode({ filename = filename, candidates = trimmed })
    local headers = {
        ["Content-Type"] = "application/json",
        ["Content-Length"] = tostring(#body_json),
        ["X-Relay-Token"] = relay_token,
    }
    local url = relay_url .. "/suggest"
    debugLog("[ai] -> POST " .. url .. " (" .. #trimmed .. " candidate(s))")

    socketutil:set_timeout(20, 120)
    local sink, sink_table = socketutil.table_sink()
    local request = {
        method = "POST", url = url, headers = headers,
        source = ltn12.source.string(body_json), sink = sink,
    }
    if socks5_proxy and socks5_proxy ~= "" then
        local proxy_host, proxy_port = socks5_proxy:match("^([^:]+):(%d+)$")
        if proxy_host then
            request.create = function() return makeSocks5Socket(proxy_host, tonumber(proxy_port)) end
        end
    end
    local ok, code = pcall(function()
        return socket.skip(1, http.request(request))
    end)
    socketutil:reset_timeout()

    if not ok then
        debugLog("[ai] <- connection error: " .. tostring(code))
        return nil, _("Couldn't reach the suggestion relay.")
    end
    if code == socketutil.TIMEOUT_CODE or code == socketutil.SINK_TIMEOUT_CODE then
        return nil, _("The suggestion relay timed out.")
    end
    local raw = table.concat(sink_table)
    debugLog("[ai] <- HTTP " .. tostring(code) .. ", body length " .. #raw)
    if code ~= 200 then
        if code == 401 then return nil, _("Relay rejected the token -- check Settings.") end
        if code == 429 then return nil, _("Relay is rate limited -- try again later.") end
        if code == 503 then return nil, _("Relay isn't configured on the server yet.") end
        return nil, T(_("Relay error (HTTP %1)."), tostring(code))
    end

    local decode_ok, decoded = pcall(JSON.decode, raw)
    if not decode_ok or type(decoded) ~= "table" then
        return nil, _("Couldn't understand the relay's reply.")
    end
    decoded = stripJsonNull(decoded)
    local choice = decoded.choice
    if type(choice) ~= "string" or choice == "" then
        return nil, decoded.reason and tostring(decoded.reason) or _("No confident match.")
    end

    -- Re-check the returned uuid against what we actually sent. The relay
    -- already does this, but it costs nothing to refuse to act on a uuid
    -- this device never offered.
    for _, c in ipairs(trimmed) do
        if c.uuid == choice then
            -- title/author come from OUR candidate list, not from the
            -- relay's echo of them. The relay does echo the values it was
            -- sent, so today they're identical -- but the title is what gets
            -- written into the sync registry on confirmation, and there's no
            -- reason for any of that to originate anywhere but here. Only
            -- confidence/reason (display-only) come from upstream.
            return {
                uuid = c.uuid,
                title = c.title,
                author = c.author,
                confidence = tonumber(decoded.confidence) or 0,
                reason = decoded.reason and tostring(decoded.reason) or "",
            }
        end
    end
    return nil, _("Relay returned an unknown book -- ignored.")
end

-- Fetches CWA's whole catalog as a uuid -> {updated=...} map, paginated.
--
-- Exists purely as a fast pre-filter for the tracked-book check below: that
-- check otherwise costs one /ajax/book request PER tracked book (measured on
-- device: ~0.40s each, so ~6.5s for 16 books, and it grows linearly with the
-- library). One catalog fetch covers all of them.
--
-- PAGINATION IS NOT OPTIONAL. CWA caps an OPDS feed at config_books_per_page
-- (60 here) and this library currently holds exactly 60 books, so a single
-- unpaginated request happens to look complete right now and would silently
-- start missing books the moment a 61st is added. Confirmed live:
-- ?offset=60 returns an empty feed, which is the loop's terminator.
--
-- Returns nil on any failure, and the caller then falls back to the
-- per-book check -- this is an optimization, never a source of truth.
-- (CATALOG_PAGE is Calibre-Web's default page size, kept only as a name for
-- it: the loop steps by what each page actually held, because "books per
-- page" is a setting -- at 25 a page, stepping 60 skipped 35 of every 60
-- books, silently.)
local CATALOG_PAGE = 60
local CATALOG_MAX_PAGES = 600 -- a runaway loop guard, not a real limit
local function fetchCwaCatalog(cwa_url, cwa_username, cwa_password, socks5_proxy)
    local catalog, offset = { __authors = {} }, 0
    for _page = 1, CATALOG_MAX_PAGES do
        local body, code = doCwaRequest(cwa_url, cwa_username, cwa_password,
            "/opds/new?offset=" .. offset, socks5_proxy)
        if not body or code ~= 200 then
            return nil
        end
        local found = 0
        for entry_xml in body:gmatch("<entry>(.-)</entry>") do
            local uuid = entry_xml:match("<id>urn:uuid:(.-)</id>")
            local updated = entry_xml:match("<updated>(.-)</updated>")
            local author = decodeHtmlEntities(entry_xml:match("<author>%s*<name>(.-)</name>"))
            -- The title was being parsed for the author set and then thrown
            -- away, even though these pages already carry every book in the
            -- library. Keeping it turns the catalog into a local index the
            -- untracked-file check can consult before spending a request --
            -- see the catalog-first pass in checkUntrackedPath.
            local title = decodeHtmlEntities(entry_xml:match("<title>(.-)</title>"))
            if uuid then
                found = found + 1
                catalog[uuid] = { updated = updated, title = title, author = author }
                -- Author names are collected into a normalized set on the
                -- side, used by the query builder to tell "Author - Title"
                -- from "Title - Author" -- see its note.
                if type(author) == "string" and author ~= "" then
                    local key = table.concat(sortedWordList(normalizeTitleWords(author)), " ")
                    if key ~= "" then catalog.__authors[key] = true end
                end
            end
        end
        if found == 0 then break end
        offset = offset + found
    end
    return catalog
end

-- Checks one already-tracked registry entry against CWA's current
-- last_modified for its uuid, re-downloading the file if it changed.
-- Shared by doSyncLibrary's own "already tracked" loop below and
-- Bookbridge:refreshBookMetadata's single-book action, so the (already
-- fiddly -- see the 404 case) logic for what counts as "changed" vs "gone"
-- only exists once. Mutates entry.last_modified in place on success but
-- never touches the registry table itself -- the 404 case in particular
-- means "drop this row", which only the caller can actually do since it's
-- the one holding the uuid key.
-- Returns one of: "synced" (re-downloaded), "unchanged", "gone" (the uuid
-- no longer resolves in CWA at all -- caller should drop the row), "failed"
-- (found a change but the re-download itself failed), or "unreachable"
-- (couldn't get a usable response at all -- CWA down, network error, etc,
-- deliberately NOT treated the same as "gone": a transient failure is not
-- evidence the book was ever reassigned, and dropping tracking on one would
-- risk re-uploading a book that's still there under the same id).
local function checkTrackedBookAgainstCwa(cwa_url, cwa_username, cwa_password, socks5_proxy, uuid, entry)
    local body, code = doCwaRequest(cwa_url, cwa_username, cwa_password, "/ajax/book/" .. uuid, socks5_proxy)
    if code == 200 and body and body ~= "" then
        local decode_ok, decoded = pcall(JSON.decode, body)
        local book = decode_ok and stripJsonNull(decoded)
        local last_modified = book and book.last_modified
        if type(last_modified) == "string" then
            if not entry.last_modified then
                entry.last_modified = last_modified
                return "unchanged"
            elseif entry.last_modified ~= last_modified then
                local epub_path = book.main_format and book.main_format.epub
                if type(epub_path) == "string" then
                    local dl_ok = doCwaFileDownload(cwa_url, cwa_username, cwa_password, epub_path, socks5_proxy, entry.path)
                    if dl_ok then
                        entry.last_modified = last_modified
                        return "synced"
                    end
                    return "failed"
                end
            end
            return "unchanged"
        end
    end
    -- A deleted book's uuid doesn't necessarily 404 here -- confirmed live,
    -- the hard way: this CWA instance answers a deleted book's own
    -- /ajax/book/<uuid> with a plain HTTP 200 and a completely empty body,
    -- not a 404. That's indistinguishable from "reachable but nothing
    -- useful in it" by code alone, so an empty 200 body counts as "gone"
    -- here too -- silently falling through to "unreachable" (or worse,
    -- "unchanged", which this same case used to hit before body was
    -- checked at all) left "The Road" checked and reported as fine, sync
    -- after sync, for a book CWA had already deleted outright.
    if code == 404 or (code == 200 and (not body or body == "")) then
        return "gone"
    end
    return "unreachable"
end

-- Runs entirely inside a Trapper subprocess (see Bookbridge:syncLibrary
-- below) -- a real fork, so file writes it makes (downloaded books, the
-- registry itself) land on the real filesystem same as if done in the
-- parent; only in-memory Lua state doesn't cross back. Returns a list of
-- plain report-line strings for the parent to display -- deliberately
-- not the registry itself, avoiding the rapidjson-null string.buffer
-- serialization trap documented on stripJsonNull above.
-- only_path, when given, scopes the whole run to that single local file --
-- used by the per-book "Send to CWA" action. Deliberately implemented as a
-- filter on this function rather than as a separate single-book routine:
-- everything that makes the match decision safe (the query-candidate ladder,
-- the relevance filter, subtitle and series relaxation, the never-upload-on-
-- an-unreachable-CWA rule, the post-upload registration wait) lives here and
-- has the regression tests behind it. A parallel implementation would be a
-- second place for all of that to drift.
-- A book's own title out of its metadata (no render, no page count -- the
-- same metadata-only open deriveFileDialogMetadata uses). The sync matcher
-- takes one look at it before uploading a file whose NAME said nothing
-- Calibre-Web recognised ("9780141439686.epub", "book(1).epub"): the
-- library may well hold the book under its real title. -> title, authors;
-- nil when the format has no provider or the file carries no title.
local function readEmbeddedTitle(path)
    local ok, title, authors = pcall(function()
        local DocumentRegistry = require("document/documentregistry")
        if not DocumentRegistry:hasProvider(path) then return nil end
        local document = DocumentRegistry:openDocument(path)
        if not document then return nil end
        if document.loadDocument then pcall(function() document:loadDocument(false) end) end
        local props_ok, props = pcall(function() return document:getProps() end)
        DocumentRegistry:closeDocument(path)
        local t = props_ok and props and props.title
        local a = props_ok and props and props.authors
        if type(t) ~= "string" or not t:match("%S") then return nil end
        return t, (type(a) == "string" and a:match("%S")) and a or nil
    end)
    if not ok then return nil end
    return title, authors
end

local function doSyncLibrary(cwa_url, cwa_username, cwa_password, socks5_proxy, download_dir, only_path, progress_path)
    local report = {}
    local function addLine(s) table.insert(report, s) end

    -- Progress is published by writing a percentage to a file the PARENT
    -- polls, which is the only channel available: this whole function runs
    -- in a forked subprocess, so it can't touch the parent's widgets, and
    -- its return value doesn't arrive until it's already finished. Exactly
    -- the trick the Anna's Archive download path uses to drive its progress
    -- bar (see the poll note there) -- the parent watches a file the child
    -- keeps updating.
    --
    -- A percentage rather than done/total counts because the total isn't
    -- knowable up front: how many books need uploading is only decided by
    -- the untracked pass, halfway through the run. Percent lets each phase
    -- own a slice of the bar and fill it at whatever granularity it has.
    -- nil progress_path (the regression harness, and any caller that just
    -- doesn't want progress) makes every one of these a no-op.
    local last_reported_pct
    local function reportProgress(pct)
        if not progress_path then return end
        -- One write per whole percent, not per book: a 1500-book library was
        -- 1500 open/write/close cycles on the reader's flash every sync.
        if math.floor(pct) == last_reported_pct then return end
        last_reported_pct = math.floor(pct)
        local f = io.open(progress_path, "w")
        if not f then return end
        f:write(tostring(math.floor(pct)), "\n")
        f:close()
    end
    -- Phase slices, in the order the run executes them. Tracked checks get
    -- the largest share because on an established library that IS the sync
    -- -- most files are already tracked and the untracked pass has nothing
    -- to do.
    local PCT_TRACKED_START, PCT_TRACKED_END = 0, 45
    local PCT_UNTRACKED_START, PCT_UNTRACKED_END = 45, 85
    local PCT_UPLOAD_START, PCT_UPLOAD_END = 85, 100
    local function phasePct(from, to, done, total)
        if not total or total <= 0 then return to end
        return from + (to - from) * (done / total)
    end
    -- Paths this run actually overwrote, handed back to the caller so it
    -- can drop KOReader's cached metadata for them -- see
    -- invalidateBookInfoCache on why that can't happen here (this whole
    -- function runs inside a forked subprocess).
    local replaced_paths = {}
    -- Files the strict matcher could not resolve, together with the CWA rows
    -- it actually saw. Handed back so the caller can offer AI-assisted review
    -- -- collected unconditionally (it costs nothing) and simply unused when
    -- no relay is configured.
    local unmatched = {}

    if not cwa_url or cwa_url == "" then
        return { _("Calibre-Web URL isn't set -- add it under Bookbridge settings > Connections.") }
    end

    if lfs.attributes(download_dir, "mode") ~= "directory" then
        -- A real, reachable case, not just defensiveness: on a fresh
        -- install nothing has downloaded a book yet, so the configured
        -- (or default) download folder may not exist at all the first
        -- time this runs.
        return { T(_("Download folder doesn't exist yet: %1"), download_dir) }
    end

    local local_files = {}
    local ok, iter, dir_obj = pcall(lfs.dir, download_dir)
    if not ok or type(iter) ~= "function" then
        return { T(_("Couldn't list %1: %2"), download_dir, tostring(iter)) }
    end
    for name in iter, dir_obj do
        if name:lower():match("%.epub$") then
            local full = download_dir .. "/" .. name
            if not only_path or full == only_path then
                table.insert(local_files, full)
            end
        end
    end
    if only_path and #local_files == 0 then
        return { T(_("%1 isn't in the sync folder (%2)."),
            only_path:match("([^/]+)$") or only_path, download_dir) }
    end

    local registry = loadSyncRegistry()
    -- Files pushed on an earlier run that CWA hasn't matched back yet -- never
    -- re-uploaded, only re-matched (see loadPendingUploads).
    local pending_uploads = loadPendingUploads()

    -- Order matters here: prune, then check tracked books against CWA, and
    -- only THEN work out what's untracked. The tracked check is what
    -- discovers a book whose CWA-side entry is gone (deleted, or replaced
    -- under a new id by a metadata edit -- see checkTrackedBookAgainstCwa),
    -- and dropping its row makes its local file untracked. Running that
    -- first means the very same sync then picks the file up in the
    -- untracked pass below and re-matches or re-uploads it immediately.
    --
    -- This used to run the other way around -- untracked pass first,
    -- tracked check second -- which meant a book discovered "gone" couldn't
    -- be re-evaluated until the NEXT sync, and (because a re-upload only
    -- registers once CWA has imported it) a third after that. Three manual
    -- syncs to recover from one CWA-side deletion, for no reason other than
    -- phase ordering.

    -- Drop rows whose local file is gone before checking anything against
    -- CWA. Two reasons, one cosmetic and one not: stale rows otherwise
    -- accumulate forever (confirmed live -- a book re-downloaded under a
    -- cleaner filename left its old row pointing at a path that no longer
    -- existed), and more importantly the CWA-side check below re-downloads
    -- to entry.path without ever confirming the file is still there, so a
    -- book deliberately deleted off the device would silently reappear the
    -- next time its metadata changed in CWA.
    --
    -- Safe against a mass-prune: doSyncLibrary already returned early at
    -- the top if download_dir itself doesn't exist, so an unmounted or
    -- renamed books folder can't wipe the whole registry here. Setting an
    -- existing key to nil mid-pairs() is explicitly allowed in Lua (adding
    -- keys is not).
    -- Skipped entirely for a single-book run: pruning walks the WHOLE
    -- registry and drops rows whose file is missing, which is right for a
    -- full sync but has no business firing as a side effect of "send this
    -- one book" -- a books folder that happened to be unmounted would quietly
    -- untrack the entire library.
    local pruned = 0
    for uuid, entry in pairs(registry) do
        if not only_path and type(entry) == "table" and entry.path
                and not lfs.attributes(entry.path, "mode") then
            registry[uuid] = nil
            pruned = pruned + 1
            addLine(T(_("  [%1] no longer on this device -- stopped tracking."), entry.title or uuid))
        end
    end
    if pruned > 0 then saveSyncRegistry(registry) end
    -- Drop pending-upload rows whose local file is gone (same only_path guard
    -- as the registry prune above: a single-book run must not sweep the list).
    if not only_path then
        local pu_pruned = false
        for pu_path in pairs(pending_uploads) do
            if not lfs.attributes(pu_path, "mode") then pending_uploads[pu_path] = nil; pu_pruned = true end
        end
        if pu_pruned then savePendingUploads(pending_uploads) end
    end

    local tracked_count = 0
    for _uuid, _e in pairs(registry) do
        if not only_path or (type(_e) == "table" and _e.path == only_path) then
            tracked_count = tracked_count + 1
        end
    end
    if tracked_count > 0 then
        addLine(T(_("Checking %1 tracked book(s) for Calibre-Web-side changes..."), tracked_count))
    end
    -- Pre-filter: one paginated catalog fetch replaces a per-book request for
    -- every book that hasn't changed. Deliberately SKIP-ONLY -- a uuid absent
    -- from the catalog is NOT treated as deleted here, because a partial
    -- fetch would then look identical to a real deletion. Those still go
    -- through the per-book check, which distinguishes them properly.
    -- nil (fetch failed) simply disables the optimization for this run.
    --
    -- The catalog is also the first request of the run, so it is where a
    -- wrong password or an active lockout shows up: armed here, the guard
    -- stops the run after that ONE request (see cwa_run_guard).
    cwa_run_guard = {}
    local function finishStopped()
        local code = cwa_run_guard and cwa_run_guard.stopped
        cwa_run_guard = nil
        -- Same saves as a normal finish: anything the run already did (a
        -- tracked book re-downloaded before a lockout began mid-run) is kept,
        -- so the next sync doesn't redo it.
        saveSyncRegistry(registry)
        savePendingUploads(pending_uploads)
        if code == 429 then
            addLine(_("Sync stopped: Calibre-Web is refusing requests after too many failed logins (HTTP 429). Wait a minute, check the Calibre-Web password under Bookbridge settings > Connections, then sync again."))
        elseif code == 403 then
            addLine(_("Sync stopped: Calibre-Web refused access (HTTP 403). Check that this Calibre-Web account is allowed to use OPDS, then sync again."))
        else
            addLine(T(_("Sync stopped: Calibre-Web rejected the login (HTTP %1). Check the Calibre-Web username and password under Bookbridge settings > Connections, then sync again."), tostring(code)))
        end
        reportProgress(100)
        return report, replaced_paths, unmatched
    end
    local catalog = fetchCwaCatalog(cwa_url, cwa_username, cwa_password, socks5_proxy)
    if cwa_run_guard.stopped then return finishStopped() end
    local skipped_unchanged = 0

    local tracked_done = 0
    for uuid, entry in pairs(registry) do
        if type(entry) == "table" and entry.path
                and (not only_path or entry.path == only_path) then
            tracked_done = tracked_done + 1
            reportProgress(phasePct(PCT_TRACKED_START, PCT_TRACKED_END, tracked_done, tracked_count))
            local cat = catalog and catalog[uuid]
            if cat and cat.updated and entry.opds_updated == cat.updated then
                -- Unchanged since the last sync saw it: no request needed.
                skipped_unchanged = skipped_unchanged + 1
                goto continue_tracked
            end
            local status = checkTrackedBookAgainstCwa(cwa_url, cwa_username, cwa_password, socks5_proxy, uuid, entry)
            -- Record the catalog stamp only after a real check, so the next
            -- run can skip it. Stored separately from last_modified rather
            -- than replacing it: the two use different formats/precision
            -- (OPDS "2026-09-05T23:50:17+00:00" vs ajax
            -- "2026-09-05 23:50:17.226593+00:00"), and conflating them would
            -- make every book look changed once and re-download the library.
            -- Only a check that ended with this book current: stamped after a
            -- "failed" re-download, the next sync saw matching stamps, skipped
            -- the book and never fetched the changed copy again.
            if cat and cat.updated and (status == "unchanged" or status == "synced") then
                entry.opds_updated = cat.updated
            end
            if status == "synced" then
                replaced_paths[#replaced_paths + 1] = entry.path
                addLine(T(_("  [%1] changed in Calibre-Web -- re-downloaded."), entry.title or uuid))
            elseif status == "failed" then
                addLine(T(_("  [%1] changed in Calibre-Web but re-download failed."), entry.title or uuid))
            elseif status == "gone" then
                -- Dropping the row here deliberately hands this book's local
                -- file to the untracked pass below, in this same run: it
                -- gets searched for under whatever CWA calls it now and
                -- either re-registered (a metadata edit that moved it to a
                -- new id) or re-uploaded (genuinely deleted from CWA).
                registry[uuid] = nil
                addLine(T(_("  [%1] no longer in Calibre-Web under its tracked ID -- re-checking it below."), entry.title or uuid))
            end
            -- "unchanged" and "unreachable" both report nothing here -- the
            -- per-tracked-book loop is meant to be quiet unless something
            -- actually happened, and a transient CWA failure isn't worth a
            -- line per book on every single sync.
            ::continue_tracked::
        end
    end
    if skipped_unchanged > 0 then
        addLine(T(_("  (%1 unchanged in Calibre-Web -- checked in one request)"), skipped_unchanged))
    end
    if cwa_run_guard and cwa_run_guard.stopped then return finishStopped() end

    local known_paths = {}
    for _, entry in pairs(registry) do
        if type(entry) == "table" and entry.path then known_paths[entry.path] = true end
    end
    local unregistered = {}
    for _, path in ipairs(local_files) do
        if not known_paths[path] then table.insert(unregistered, path) end
    end

    addLine(T(_("Found %1 book(s) locally, %2 already tracked."), #local_files, #local_files - #unregistered))

    local to_upload = {}

    -- Series metadata, fetched lazily and at most once per sync -- see the
    -- series-relaxation block inside checkUntrackedPath for why it exists.
    -- CWA exposes series in an awkward split: /ajax/book/<uuid> carries
    -- series_index but reports the series NAME as null (confirmed live), and
    -- OPDS entries carry neither. The name only comes from the OPDS series
    -- feed -- one listing request for all series, then one request per
    -- series to learn which books belong to it. That's why this is lazy: it
    -- costs a handful of requests, and only a sync that actually hits an
    -- otherwise-unmatchable book ever pays for it.
    local series_map_cache = nil
    local function getSeriesMap()
        if series_map_cache then return series_map_cache end
        series_map_cache = {}
        -- "letter/00" is CWA's own all-series bucket, not a real letter --
        -- avoids walking A-Z separately.
        local list_body, list_code = doCwaRequest(cwa_url, cwa_username, cwa_password,
            "/opds/series/letter/00", socks5_proxy)
        if not list_body or list_code ~= 200 then return series_map_cache end
        for entry_xml in list_body:gmatch("<entry>(.-)</entry>") do
            local name = decodeHtmlEntities(entry_xml:match("<title>(.-)</title>"))
            local series_id = entry_xml:match('href="/opds/series/(%d+)"')
            if name and series_id then
                local books_body, books_code = doCwaRequest(cwa_url, cwa_username, cwa_password,
                    "/opds/series/" .. series_id, socks5_proxy)
                if books_body and books_code == 200 then
                    for book_xml in books_body:gmatch("<entry>(.-)</entry>") do
                        local uuid = book_xml:match("<id>urn:uuid:(.-)</id>")
                        if uuid then series_map_cache[uuid] = name end
                    end
                end
            end
        end
        return series_map_cache
    end

    -- One OPDS search per distinct query string per run, not per (file,
    -- query) pair. The candidate ladder derives its queries from the
    -- filename by progressive truncation, so files that share a prefix ask
    -- CWA the exact same question: every volume of a series shortens through
    -- the series name ("Wayward Pines - 01/02/03" all reach "Wayward
    -- Pines"), and on a first sync of a fresh library -- the run where
    -- nothing is tracked yet and every file walks its full ladder -- that
    -- repetition is most of the traffic.
    --
    -- Strictly response-preserving: the same query returns the same body, so
    -- every match decision is made on identical evidence, just without
    -- re-asking. Same run-snapshot assumption as fetchCwaCatalog.
    --
    -- SUCCESSES ONLY. Caching failures here would be a real change to what
    -- this matcher decides, not just to how it fetches: the uncached code
    -- re-issued a failed query for every file that derived it, so a
    -- transient CWA failure on one file's query cost that file its
    -- candidates and nothing more. Remembering the failure would spread one
    -- flaky response across every later file whose ladder reaches the same
    -- query, and a file that then matched nothing while OTHER queries did
    -- answer (so the never-upload-on-an-unreachable-CWA rule stays
    -- satisfied) would upload a duplicate of a book CWA actually holds --
    -- exactly the failure this matcher exists to prevent. A retried failure
    -- is cheap; a duplicate upload is not.
    local search_cache = {}
    local function searchCwa(q)
        local hit = search_cache[q]
        if hit then return hit, 200 end
        local resp_body, code = doCwaRequest(cwa_url, cwa_username, cwa_password,
            "/opds/search/" .. socketurl.escape(q), socks5_proxy)
        if resp_body and code == 200 then
            search_cache[q] = resp_body
        end
        return resp_body, code
    end

    -- One memoized fetch of /ajax/book/<uuid> for the whole run, shared by
    -- every caller that needs anything out of that response.
    --
    -- There used to be two independent readers of this exact URL: the
    -- series_index lookup below, memoized in its own cache, and the
    -- registration step further down (last_modified + main_format.epub),
    -- memoized nowhere at all. A candidate that went through series
    -- relaxation and then matched therefore fetched the same document
    -- twice, and a uuid registered twice in one run fetched it twice again.
    -- Same URL, same run, same immutable-for-this-run answer -- there was
    -- never a reason for more than one request.
    --
    -- Caching across the run is safe for the same reason fetchCwaCatalog's
    -- snapshot is: a sync already assumes CWA isn't being edited underneath
    -- it, and every decision here is made against that one snapshot.
    -- false is the negative cache (fetch failed / empty body) so a book that
    -- doesn't answer isn't re-requested once per candidate query.
    local book_ajax_cache = {}
    local function getBookAjax(uuid)
        if not uuid then return nil end
        local hit = book_ajax_cache[uuid]
        if hit ~= nil then
            if hit == false then return nil end
            return hit
        end
        book_ajax_cache[uuid] = false
        local body, code = doCwaRequest(cwa_url, cwa_username, cwa_password,
            "/ajax/book/" .. uuid, socks5_proxy)
        if body and body ~= "" and code == 200 then
            local decode_ok, decoded = pcall(JSON.decode, body)
            local book = decode_ok and stripJsonNull(decoded)
            if type(book) == "table" then
                book_ajax_cache[uuid] = book
                return book
            end
        end
        return nil
    end

    -- series_index comes from /ajax/book (the one place it IS populated).
    local function getSeriesIndex(uuid)
        local book = getBookAjax(uuid)
        return book and tonumber(book.series_index) or nil
    end

    -- The whole "is this local file already in CWA?" check, as a function so
    -- it can run a second time after an upload (see the post-upload pass
    -- below) without duplicating any of this carefully-tuned matching. Closes
    -- over registry/to_upload/addLine and the cwa_* connection details, so
    -- nothing had to be threaded through as arguments.
    --
    -- allow_upload=false is the post-upload call: the file was JUST uploaded,
    -- so if it still doesn't match, the right answer is "CWA hasn't imported
    -- it yet", never "upload it again" -- that would be the duplicate-upload
    -- bug this file has been fighting all along, just triggered by our own
    -- retry instead of a bad query.
    local function checkUntrackedPath(path, allow_upload)
            local fname = path:match("([^/]+)%.[Ee][Pp][Uu][Bb]$") or path
            -- Trailing paren groups stripped first, on the real fname
            -- (with real parens still intact) -- see stripTrailingParenGroups's
            -- note above on why: zlibrary.koplugin-style filenames end in
            -- "(mirror domains tried)", and searching CWA with that left in
            -- returns zero results even when the book is already in the
            -- catalog, which is what actually caused the fresh "Fourth
            -- Wing" duplicate this fixes.
            local cleaned_fname = stripTrailingParenGroups(fname)
            -- A spaced en/em dash is the same separator typed fancier
            -- ("Frank Herbert – Dune Messiah"). It used to reach the right
            -- book only by luck: the prefix ladder eventually searched the
            -- bare author name and CWA's search happens to match its author
            -- field -- four wasted requests, and a sibling-blocking miss for
            -- a new book of a known author.
            cleaned_fname = cleaned_fname:gsub("%s+\xE2\x80[\x93\x94]%s+", " - ")
            -- Bracket groups are tags wherever they sit ("[Series 02]",
            -- "[2013]"), and a leading one broke everything: the query
            -- truncation at "[" matched nothing, the whole name went to CWA
            -- verbatim, found nothing, and the book was uploaded again. The
            -- volume number a tag carries still counts -- fname_vols below
            -- reads the untouched filename.
            cleaned_fname = cleaned_fname:gsub("%s*%b[]%s*", " ")
            cleaned_fname = cleaned_fname:gsub("(%s+%-%s+)%-%s+", "%1")   -- "a -  - b" left by a removed middle tag
            cleaned_fname = cleaned_fname:gsub("^%s*%-%s+", ""):gsub("%s+%-%s*$", ""):gsub("^%s+", ""):gsub("%s+$", "")
            if cleaned_fname == "" then cleaned_fname = fname end
            -- Search on the title alone, not "Title - Author" combined --
            -- CWA's own OPDS search does an exact substring/phrase match
            -- against its stored title (confirmed live -- see the note
            -- below on the Dungeon Anarchist's Cookbook bug -- this
            -- comment used to say "AND across every word", which happened
            -- to predict the same outcome for the case that followed but
            -- was the wrong mental model). "Dune Messiah   Frank Herbert"
            -- (title+author combined, this file's own convention for
            -- z-library-sourced filenames) returned zero entries even
            -- though "Dune Messiah" alone finds the book immediately,
            -- simply because the real stored title doesn't contain "Frank
            -- Herbert" as literal title text -- caught the same way as the
            -- two fixes above, a genuine "Dune Messiah" duplicate. The
            -- word-matching step below still checks the FULL fname (title
            -- and author both) for precision, so this only broadens the
            -- initial CWA search, not the actual match decision -- a real
            -- different-book match still needs the author to show up in
            -- its own title too, same as before.
            -- Only splits on a *spaced* " - " (an author separator in
            -- this convention); a hyphen with no surrounding spaces, as in
            -- an actual hyphenated title word, is left alone.
            -- Confirmed live: Anna's Archive's OWN download filenames (see
            -- doAnnasFileDownload/the annasarchive.koplugin download path)
            -- use "Lastname, Firstname - Title", the opposite order from
            -- this file's other "Title - Author" convention -- e.g. "Liu,
            -- Cixin - The Dark Forest (The Three-Body Problem)". Blindly
            -- taking the pre-separator segment as the title searched CWA
            -- for the AUTHOR NAME ("Liu, Cixin"), which real-world found a
            -- different Liu Cixin book already in CWA by author-match, that
            -- correctly failed the word-subset check (its title shares no
            -- words with the actual local file) -- so the genuinely new
            -- book got "none matched confidently, skipped" for a query that
            -- was never actually looking for it in the first place. A comma
            -- in the pre-separator segment is a reliable signal it's a
            -- "Last, First" author, not a title -- use the other side then.
            -- (A natural-order "Author - Title" filename with no comma,
            -- e.g. "Cixin Liu - The Three-Body Problem", isn't caught by
            -- this and falls through to the "Title - Author" branch below,
            -- searching CWA for the author name instead of the title --
            -- no comma-independent way to tell the two conventions apart
            -- exists. Confirmed live this doesn't currently break anything:
            -- CWA's search also matches against the author field, so an
            -- accidentally-author-shaped query still usually finds the
            -- right book by author instead of title.)
            local before_sep, after_sep = cleaned_fname:match("^(.-)%s+%-%s+(.+)$")
            local search_title
            -- A comma ("Lastname, Firstname - Title") is a reliable marker
            -- that the pre-separator segment is an author. A natural-order
            -- "Author - Title" has no comma and used to be indistinguishable
            -- from "Title - Author", so it fell through to the wrong branch
            -- and searched CWA for the AUTHOR'S NAME.
            --
            -- That wasn't harmless. Confirmed live with "Pierce Brown - Iron
            -- Gold_ Book IV of the Red Rising Saga": the query became "Pierce
            -- Brown", CWA matched its author field and returned his OTHER
            -- books, and one of them ("Red Rising") shares words with the
            -- filename because the filename names the series -- so the
            -- relevance filter counted a different book as evidence this one
            -- already existed, and refused to upload a book CWA did not have.
            --
            -- The catalog fetched above knows every author in the library, so
            -- the ambiguity is now resolved with data instead of a guess: if
            -- the pre-separator segment IS a known CWA author, the title is
            -- on the other side.
            local function authorKeyOf(text)
                if not text or text == "" or not catalog or not catalog.__authors then return nil end
                local k = table.concat(sortedWordList(normalizeTitleWords(text)), " ")
                if k ~= "" and catalog.__authors[k] then return k end
                return nil
            end
            -- Does this segment CONTAIN a known author plus a little extra?
            -- Covers multi-author filenames ("Brian Herbert & Kevin J.
            -- Anderson - Dune"), where the combined string is no single
            -- catalog author. Bounded to a few leftover words so a title
            -- that merely mentions an author's name doesn't get mistaken
            -- for the author side.
            local function containsKnownAuthor(text)
                if not text or text == "" or not catalog or not catalog.__authors then return false end
                local words = normalizeTitleWords(text)
                local n_words = 0
                for _ in pairs(words) do n_words = n_words + 1 end
                for author_key in pairs(catalog.__authors) do
                    local all_in, n_author = true, 0
                    for w in author_key:gmatch("%S+") do
                        n_author = n_author + 1
                        if not words[w] then all_in = false break end
                    end
                    if all_in and n_author > 0 and n_words - n_author <= 3 then return true end
                end
                return false
            end

            -- "Title by Author", no dash separator at all. Only trusted when
            -- the catalog recognises what follows the "by", so "Death by
            -- Chocolate" stays a title. ("by" is a stopword, so the word-level
            -- match is unaffected either way; this just saves the ladder.)
            if not before_sep then
                -- Greedy: split at the LAST " by ", since a title can contain
                -- one ("Death by Chocolate by Some Author") and an author can't.
                local by_title, by_author = cleaned_fname:match("^(.+)%s+[Bb]y%s+(.-)$")
                if by_title and by_title ~= "" and by_author
                        and (authorKeyOf(by_author) or containsKnownAuthor(by_author)) then
                    before_sep, after_sep = by_title, by_author
                end
            end

            -- Does this segment end in a series volume marker -- "Red Rising
            -- 2", "Mistborn #2", "Dune Chronicles III", "Wool Book 12"? Bare
            -- digits are only trusted up to 99: "Fahrenheit 451" is a title.
            -- A lone roman letter needs a structure word in front of it
            -- ("Book I"); "The Dark Tower I" is left to the existing paths,
            -- which handle it. Shared by the three-part parse and the "N_ "
            -- rule below.
            local function endsInVolumeNumber(text)
                if type(text) ~= "string" then return false end
                if text:match("#%d+$") then return true end
                local bare = text:match("%s(%d+)$")
                if bare then
                    local label = text:match("(%a+)%.?%s+%d+$")
                    if label and SERIES_STRUCTURE_WORDS[label:lower()] then return true end
                    return tonumber(bare) <= 99
                end
                local prev, tok = text:match("(%a*)%.?%s+(%a+)$")
                if tok and romanToNumber(tok:lower()) then
                    return #tok >= 2 or SERIES_STRUCTURE_WORDS[(prev or ""):lower()] == true
                end
                return false
            end

            -- Three-part names carry the series tag as its own segment:
            -- "Author - Series N - Title", "Series N - Title - Author",
            -- "Author - Title - Series N". The two-part split below hands
            -- "Series N - Title" (or "Series N") to the search as the title,
            -- and the prefix ladder then finds book 1 of the series -- which
            -- blocks a NEW volume as a maybe-duplicate. Found by probing: a
            -- "Red Rising 6 - Light Bringer" file could never be uploaded.
            -- The segment ending in a volume number is the series; of the
            -- other two, the one the catalog does NOT know as an author is
            -- the title. With the author unknown, the title is taken to sit
            -- next to the series tag (author-first is the common order).
            local three_part_title, three_part_series
            do
                local parts, rest = {}, cleaned_fname
                while true do
                    local head, tail = rest:match("^(.-)%s+%-%s+(.+)$")
                    if not head then parts[#parts + 1] = rest break end
                    parts[#parts + 1] = head
                    rest = tail
                end
                if #parts == 3 then
                    local function isAuthorPart(p)
                        return authorKeyOf(p) ~= nil or containsKnownAuthor(p) or p:find(",") ~= nil
                    end
                    local series_i
                    for i = 1, 3 do
                        if endsInVolumeNumber(parts[i]) and not isAuthorPart(parts[i]) then series_i = i break end
                    end
                    if series_i then
                        local a, b = (series_i == 1) and 2 or 1, (series_i == 3) and 2 or 3
                        local title_i
                        if isAuthorPart(parts[a]) and not isAuthorPart(parts[b]) then title_i = b
                        elseif isAuthorPart(parts[b]) and not isAuthorPart(parts[a]) then title_i = a
                        elseif series_i == 2 then title_i = 3
                        else title_i = 2 end
                        three_part_title, three_part_series = parts[title_i], parts[series_i]
                    end
                end
            end

            local before_is_author = before_sep and authorKeyOf(before_sep) ~= nil
            local after_is_author = after_sep and authorKeyOf(after_sep) ~= nil

            if three_part_title then
                search_title = three_part_title
            elseif before_sep and after_sep and after_sep ~= "" and after_is_author and not before_is_author then
                -- "Title - Author". Checked FIRST, and it is what makes
                -- calibre's own default export work: its title_sort moves
                -- leading articles to the end, producing "Road, The - Cormac
                -- McCarthy". That comma used to look like a "Lastname,
                -- Firstname" author, so the title was taken from the other
                -- side and CWA was searched for "Cormac McCarthy". Asking
                -- whether the segment after the dash is a known author
                -- settles it directly.
                search_title = before_sep
            elseif before_sep and after_sep and after_sep ~= ""
                    and (before_is_author or containsKnownAuthor(before_sep) or before_sep:find(",")) then
                search_title = after_sep
            elseif before_sep and before_sep ~= "" then
                search_title = before_sep
            else
                search_title = cleaned_fname
            end

            -- Series-volume mangling: an "<Author> - <Series> <N>_ <Title>"
            -- download name (a "Book N" collapsed to "N_") leaves the SERIES
            -- name where the title should be. Searching or matching on it
            -- collides book N with book 1 of the same series -- they share the
            -- series name, and the number is the only thing telling them apart
            -- (found live: an ACOTAR book-2 file skipped as a maybe-duplicate
            -- of book 1). So take the title from AFTER the number, and drop the
            -- series+number from the relevance basis too. The digit right
            -- before the "_" is what separates this from the colon mangling
            -- ("Cookbook_ subtitle"), where the real title is BEFORE the "_".
            local series_volume_mangle = false
            -- The series-tag segment when one was recognised, kept for one
            -- last full-string search (see the queries list below).
            local series_side = nil
            do
                -- Whichever side carries the "<number>_ " marker IS the title
                -- side -- an author name never does -- so this deliberately
                -- does not trust the author-side detection above, which picks
                -- the AUTHOR as the search title whenever the CWA author
                -- catalog fails to recognise the name. After-separator side
                -- first (the usual "Author - Series N_ Title" shape), then
                -- the other, for "Series N_ Title - Author".
                --
                -- Only the FIRST "_ " counts. In Calibre's colon mangling the
                -- real title is everything before the first underscore, and
                -- anything after a LATER one is a subtitle or suffix -- so
                -- "Carl's Doomsday Scenario_ Dungeon Crawler Carl Book 2_ Book
                -- II of the ... Saga" must keep "Carl's Doomsday Scenario",
                -- even though a digit sits before its second underscore.
                -- (Found by the full dry-run: a scan for "digit before ANY _"
                -- took the wrong side there and would have uploaded a
                -- duplicate.) So split at the first "_ " and require the head
                -- to END in a volume number (digits, "#N", or a roman "III" --
                -- "Dune Chronicles III_ Children of Dune" was blocked as a
                -- maybe-duplicate of "Dune" until roman counted too).
                --
                -- A tail with no real words ("Fahrenheit 451_ A Novel" -- "a"
                -- and "novel" are stopwords) is a subtitle, not a title: the
                -- flip is skipped and the head stays the title. A head that
                -- ends in a number can still be a plain title ("Apollo 13_
                -- The Untold Story"), which is what the series_side fallback
                -- query below exists for.
                local function afterVolumeMarker(side)
                    if type(side) ~= "string" then return nil end
                    local head, tail = side:match("^(.-)_%s+(.+)$")
                    if head and tail and tail ~= "" and endsInVolumeNumber(head)
                            and next(normalizeTitleWords(tail)) ~= nil then
                        return tail, head
                    end
                    return nil
                end
                if three_part_title then
                    series_volume_mangle = true
                    series_side = three_part_series
                else
                    local real_title, head = afterVolumeMarker(after_sep)
                    if not real_title then real_title, head = afterVolumeMarker(before_sep) end
                    if real_title then
                        search_title = real_title
                        series_volume_mangle = true
                        series_side = head
                    end
                end
            end
            -- Anna's Archive (and similar sources) can't put a literal
            -- colon in a filename, so it substitutes an underscore, and
            -- can't put a bracket-qualified annotation inline either
            -- without it looking like part of the title -- but CWA's OPDS
            -- search does an exact substring/phrase match against its
            -- stored title, not a tokenized word-AND match. Confirmed
            -- live, the hard way: CWA's catalog already had 3 duplicate
            -- copies of "The Dungeon Anarchist's Cookbook: Dungeon Crawler
            -- Carl Book 3" -- this exact bug re-uploading it every single
            -- sync run, because searching the exact stored title (colon
            -- intact) finds all 3 real entries, but searching anything
            -- else -- even just one extra or substituted word after
            -- "Cookbook" -- finds none at all, no matter how it's spelled
            -- or how many words overlap.
            --
            -- Truncating the query at the first underscore/bracket/paren,
            -- rather than turning those into spaces and continuing into
            -- whatever the real title said past that point, keeps the
            -- query to the one substring guaranteed unmangled: everything
            -- before wherever a colon or annotation most likely used to
            -- be. Deliberately does NOT touch "-": unlike those, a plain
            -- hyphen is routinely real title content once the spaced " - "
            -- separator has already been split off above (e.g.
            -- "Spider-Man", "The Three-Body Problem") -- blanking it here
            -- would silently reintroduce the exact same class of bug this
            -- whole fix exists to close, just via a different character.
            -- No currently-broken title in this library hits this
            -- specifically (every hyphenated filename found either has its
            -- hyphen removed by stripTrailingParenGroups first or falls on
            -- the author side of the split above), but it's a live,
            -- waiting failure for the next title where it doesn't.
            local query = search_title:match("^([^_%[%(]+)") or search_title

            -- A filename with no " - " separator at all (e.g. "Recursion
            -- Blake Crouch Z-Library.epub") leaves the whole thing --
            -- title, author and any source tag -- as the query, and since
            -- CWA matches an exact substring of the stored title, that
            -- finds nothing no matter how much of it is genuinely the
            -- title. Found by sweeping every book in the real library
            -- through this exact code path against live CWA: 39/40 found
            -- themselves, this shape was the lone holdout.
            --
            -- So: if the first query comes back empty, retry with
            -- progressively shorter leading word-prefixes. Only ever runs
            -- when the full query already failed, so it can't change the
            -- outcome for anything that currently works. Broadening the
            -- *search* is safe here in a way that loosening the *match*
            -- would not be -- titleWordsSubsetOf below still decides what
            -- actually counts as the same book, and it requires the
            -- candidate's whole title to appear in the filename AND every
            -- filename word to be explained by that candidate's own
            -- title+author. Unbounded -- narrows all the way to a single
            -- word when needed, however many prefixes that takes. A
            -- one-word title was the case that originally motivated this
            -- (confirmed live: "Recursion Blake Crouch" and "Recursion
            -- Blake" both return nothing, while "Recursion" returns that one
            -- book and nothing else); a since-fixed 3-attempt cap on this
            -- same loop later turned out to cut it off short for a filename
            -- with enough extra words (a multi-mirror source tag -- see the
            -- note at the loop itself), so titles that needed a 4th or 5th
            -- reduction to reach their working single word silently
            -- uploaded as duplicates instead. Each longer prefix is tried
            -- first, so a generic single word is only ever reached once
            -- everything more specific has already come back empty. Even
            -- then the worst case is
            -- "returned results but none matched confidently -- skipped,
            -- check manually" below, which is reported, not silent, and
            -- never a duplicate upload.
            local queries = { query }

            -- An apostrophe is another place the same title gets written
            -- two different ways, and an exact-substring search can't
            -- bridge that. Confirmed live: CWA stores this library's copy
            -- as "The Hitchhiker`s Guide to the Galaxy" -- a BACKTICK --
            -- while the local filename has a proper apostrophe, so
            -- searching the full title found only an unrelated "...Further
            -- Radio Scripts" edition and never the actual novel sitting
            -- right there in the catalog. Truncating at the apostrophe
            -- ("The hitchhiker") matches either spelling, same reasoning
            -- as the underscore/bracket/paren truncation above.
            local apos = query:find("['\148\145\146`]")
            if apos and apos > 1 then
                local trimmed = query:sub(1, apos - 1):gsub("%s+$", "")
                if trimmed ~= "" and trimmed ~= query then
                    queries[#queries + 1] = trimmed
                end
            end

            -- The series-tag segment, whole and never shortened, as the last
            -- resort. It is what the volume-marker rules above may have
            -- misread: a title that merely ends in a number ("Slaughterhouse
            -- 5_ A Novel", "Apollo 13_ The Untold Story") looks exactly like
            -- "Series N_ Title", and its real title is then the HEAD -- so
            -- the probe found "Fahrenheit 451_ A Novel" uploading a
            -- duplicate. One extra request finds such a book. For a real
            -- series tag ("Court of Thorns and Roses 2") the exact substring
            -- matches nothing but this very volume, so unlike the prefix
            -- ladder it can't drag a sibling in.
            if series_side then
                local s = (series_side:match("^([^_%[%(]+)") or series_side):gsub("%s+$", "")
                if s ~= "" and s ~= query and next(normalizeTitleWords(s)) ~= nil then
                    queries[#queries + 1] = s
                end
            end

            -- No attempt cap here (there used to be one, capped at 3): a
            -- source that appends a long multi-mirror tag -- confirmed live,
            -- "z-library.sk, 1lib.sk, z-lib.sk" splits into 3 extra words on
            -- its own -- pushed titles like "Pines"/"Upgrade"/"Come as You
            -- Are" past a 3-attempt budget before ever reaching the single
            -- short word that actually matches, so they silently re-uploaded
            -- as duplicates every run instead of ever reaching the query
            -- that would have found them. Uncapped is still safe: this loop
            -- only ever narrows the *search*, and titleWordsSubsetOf below
            -- is what actually decides a match either way, so trying every
            -- remaining prefix length just gives a long filename more
            -- chances to reach the one query that works, not more chances to
            -- false-positive.
            local words = {}
            for w in query:gmatch("%S+") do words[#words + 1] = w end
            -- A confidently-parsed "Series N_ Title" name (above) needs no
            -- prefix ladder: if the full real title isn't in CWA, the book
            -- genuinely isn't there. Shortening it only reaches a generic
            -- prefix that collides with a sibling volume (the series name
            -- book 1 shares) and blocks the upload as a maybe-duplicate. A
            -- 0..1 range with a -1 step is an empty loop.
            local shorten_from = series_volume_mangle and 0 or (#words - 1)
            for count = shorten_from, 1, -1 do
                local prefix = table.concat(words, " ", 1, count)
                -- Skip a prefix that is nothing but stopwords. "The Road"
                -- shortens to "The", which CWA happily answers with 28
                -- entries (65KB) -- and "A" returns 57, essentially the whole
                -- library. Those rows can never match or even count as
                -- relevant, because the matcher drops these words entirely,
                -- so such a query is pure transfer cost and pure noise: it
                -- can only ever drag unrelated books into the candidate set
                -- that later stages have to reject.
                if next(normalizeTitleWords(prefix)) ~= nil then
                    queries[#queries + 1] = prefix
                end
            end

            -- Try candidates until one actually yields a confident match,
            -- not merely until one yields any rows at all. The old
            -- stop-on-first-rows rule meant a query that surfaced only a
            -- *different* book (the Radio Scripts case above) ended the
            -- search, so the real book was never looked for. Matches are
            -- collected across candidates and de-duplicated by uuid, and
            -- relevant-row counts accumulate, so the skip/upload decision
            -- below sees everything that was actually found. Short-circuits
            -- as soon as a match exists, so the common case still costs a
            -- single request.
            local matches = {}
            local seen_uuids = {}
            local raw_entry_count = 0
            local any_response = false
            local fname_words = normalizeTitleWords(fname)
            -- Volume gate: a filename that names a volume ("Book 2", "02",
            -- "IV", "(1)") can only ever match a candidate that carries the
            -- same number, in its title or as its CWA series index. Applied
            -- to every matching tier below. It never adds a match, only
            -- refuses one, so a volume-numbered file that finds only the
            -- wrong volume lands in "check manually" instead of registering
            -- as its sibling (the "Dungeon Crawler Carl Book 2" -> book 1
            -- case). A filename with no volume number is unaffected.
            -- A browser's re-download suffix -- "Dune - Frank Herbert (1)" --
            -- is not volume 1. Read as one, the gate refused every candidate
            -- that isn't series index 1, and the file sat in "check manually"
            -- on every sync (found by probing; "1984 - George Orwell (1)").
            -- Only a bare trailing "(digits)" is dropped; "(Book 2)" counts.
            local fname_vols, fname_vol_tokens = volumeNumbersOf((fname:gsub("%s*%(%d+%)%s*$", "")))
            local function volumeCompatible(e)
                if next(fname_vols) == nil then return true end
                local cand_vols = volumeNumbersOf(e.title)
                for n in pairs(cand_vols) do
                    if fname_vols[n] then return true end
                end
                local idx = getSeriesIndex(e.uuid)
                return idx ~= nil and fname_vols[idx] == true
            end

            -- Drop EXTRA CONTRIBUTOR names from the words the matcher demands
            -- an explanation for.
            --
            -- A comma before the separator means one of two different things:
            -- "Orwell, George - 1984" is one person written surname-first,
            -- while "Cormac McCarthy, Tom Stechschulte - The Road" is the
            -- author plus a narrator. The catalog tells them apart -- the
            -- first resolves to a known CWA author, the second doesn't.
            --
            -- In the second shape the title is extracted correctly, the right
            -- book is found, and the strict matcher then refuses it anyway
            -- because "tom" and "stechschulte" aren't in CWA's title or
            -- author. Measured across every filename this plugin has handled,
            -- that shape is the ONLY one that fails: every other shape (and
            -- every modifier -- source tags, colon-underscores, brackets,
            -- series parentheticals) resolves cleanly.
            --
            -- So: when the author side contains a known CWA author plus extra
            -- words, those extras are contributor names and stop being
            -- required. Deliberately limited to the AUTHOR side -- extra
            -- words on the TITLE side still have to be explained, which is
            -- what keeps "Mistborn_ The Well of Ascension" from matching a
            -- bare "Mistborn".
            if catalog and catalog.__authors and before_sep and before_sep:find(",") then
                local before_words = normalizeTitleWords(before_sep)
                local matched_author = nil
                for author_key in pairs(catalog.__authors) do
                    local all_in, any = true, false
                    for w in author_key:gmatch("%S+") do
                        any = true
                        if not before_words[w] then all_in = false break end
                    end
                    -- A known author fully contained in, but shorter than,
                    -- the author-side text: the remainder is the extra
                    -- contributor.
                    if any and all_in then
                        local n_author, n_before = 0, 0
                        for _ in author_key:gmatch("%S+") do n_author = n_author + 1 end
                        for _ in pairs(before_words) do n_before = n_before + 1 end
                        if n_before > n_author then matched_author = author_key break end
                    end
                end
                if matched_author then
                    local keep = {}
                    for w in matched_author:gmatch("%S+") do keep[w] = true end
                    for w in pairs(before_words) do
                        if not keep[w] then fname_words[w] = nil end
                    end
                end
            end
            local candidates = {}

            -- Catalog-first fast path.
            --
            -- /opds/search is where a cold sync spends nearly all of its time:
            -- measured over the full dry-run suite, 414 of 515 requests were
            -- searches, and on the device each one pays CWA's per-request
            -- scrypt check (~80 ms) rather than the 2 ms the LAN costs. The
            -- catalog pages fetched at the start of every sync already contain
            -- every book in the library, so for the common case -- a local file
            -- that IS in CWA under a recognisable title -- the answer is
            -- already in memory and the searches are pure round-trip cost.
            --
            -- Deliberately narrow, because the ladder below does much more than
            -- find matches: it accumulates raw_entry_count, which decides
            -- "skipped, check manually" vs upload, and CWA's search also
            -- matches on tags, series, publisher and custom columns -- fields
            -- OPDS never exposes, so a local scan can NOT reproduce its result
            -- set. Short-circuiting on anything less than certainty could
            -- therefore turn a maybe-duplicate into a duplicate upload.
            --
            -- So this only ever takes the one case where the outcome is not in
            -- doubt: EXACTLY ONE catalog entry passes the very same gates the
            -- search loop applies (titleWordsSubsetOf + volumeCompatible). That
            -- is precisely the case where the loop below would have stopped at
            -- its first match and registered it. Anything else -- no match, or
            -- more than one -- falls through with nothing recorded, and the
            -- ladder runs exactly as it always has.
            --
            -- titleWordsSubsetOf is evaluated first so volumeCompatible (which
            -- can fetch /ajax/book) only ever runs for an entry that already
            -- matched on words, as in the loop below.
            if catalog then
                local catalog_matches = {}
                for uuid, meta in pairs(catalog) do
                    if uuid ~= "__authors" and type(meta) == "table" and meta.title then
                        local e = { uuid = uuid, title = meta.title, author = meta.author or "" }
                        if titleWordsSubsetOf(normalizeTitleWords(e.title),
                                normalizeTitleWords(e.author), fname_words)
                                and volumeCompatible(e) then
                            catalog_matches[#catalog_matches + 1] = e
                            if #catalog_matches > 1 then break end
                        end
                    end
                end
                if #catalog_matches == 1 then
                    matches[1] = catalog_matches[1]
                    seen_uuids[catalog_matches[1].uuid] = true
                    candidates[1] = catalog_matches[1]
                    any_response = true
                end
            end

            -- seen_uuids tracks every row already examined, NOT just the
            -- ones that matched. The same book legitimately comes back from
            -- several of the candidate queries above, and counting it once
            -- per appearance would both inflate raw_entry_count and, worse,
            -- make the subtitle-uniqueness test below think one book was
            -- several -- silently disabling the relaxation it guards.
            for _, q in ipairs(queries) do
                if #matches > 0 then break end   -- catalog already answered this file
                local resp_body, code = searchCwa(q)
                if resp_body and code == 200 then
                    any_response = true
                    for _, e in ipairs(parseOpdsEntries(resp_body)) do
                        if e.uuid and not seen_uuids[e.uuid] then
                            seen_uuids[e.uuid] = true
                            local entry_words = normalizeTitleWords(e.title)
                            -- Relevance: a CWA row only counts as evidence
                            -- that this book might already exist if ALL of
                            -- its title words appear in the filename -- not
                            -- merely one of them.
                            --
                            -- "Shares at least one word" was far too weak.
                            -- Confirmed live with "Pierce Brown - Dark Age
                            -- (Red Rising Series Book 5)": that title isn't
                            -- in CWA, the query correctly became "Dark Age"
                            -- and returned nothing, then the prefix ladder
                            -- shortened it to "Dark" -- which returned The
                            -- Dark Forest, Dark Matter, The Dark Tower and A
                            -- Dark College Hockey Romance. Every one shares
                            -- the word "dark", so all four were counted as
                            -- evidence and a book CWA did not have was
                            -- refused upload.
                            --
                            -- Requiring full containment keeps the
                            -- protection this exists for: in the "Dune
                            -- Messiah" case that motivated it, CWA's row IS
                            -- "Dune Messiah", whose words are all present in
                            -- the filename, so it still counts and still
                            -- blocks a duplicate. It only stops a
                            -- coincidental single-word overlap from doing so.
                            local all_words_present = true
                            local any_entry_word = false
                            for w in pairs(entry_words) do
                                any_entry_word = true
                                if not fname_words[w] then
                                    all_words_present = false
                                    break
                                end
                            end
                            if any_entry_word and all_words_present then
                                raw_entry_count = raw_entry_count + 1
                            else
                                -- The other direction: a filename that is a
                                -- truncated form of this candidate's title
                                -- ("Hail Mary - Andy Weir" vs "Project Hail
                                -- Mary: A Novel", "The Dark Tower" vs "The
                                -- Dark Tower I: The Gunslinger") is at least
                                -- as likely to BE this book as to be a new
                                -- one, so it must not fall through to
                                -- upload. Counting it as relevant routes it
                                -- to "check manually", which is reported and
                                -- reversible; an upload is neither. Author
                                -- words are set aside first so a bare
                                -- "Title - Author" file compares title to
                                -- title. Found by the negative-control
                                -- sweep; only ever turns an upload into a
                                -- report, never into a match.
                                local author_words = normalizeTitleWords(e.author)
                                local any_fname_word, all_in_title = false, true
                                for w in pairs(fname_words) do
                                    if not author_words[w] then
                                        any_fname_word = true
                                        if not entry_words[w] then all_in_title = false break end
                                    end
                                end
                                if any_fname_word and all_in_title then
                                    raw_entry_count = raw_entry_count + 1
                                end
                            end
                            candidates[#candidates + 1] = e
                            if titleWordsSubsetOf(entry_words, normalizeTitleWords(e.author), fname_words)
                                    and volumeCompatible(e) then
                                table.insert(matches, e)
                            end
                        end
                    end
                end
                if #matches > 0 then break end
            end

            -- Second pass, only when nothing matched outright: allow a CWA
            -- title's subtitle (everything after a colon) to be absent from
            -- the local filename. That is the remaining common shape --
            -- CWA holds "Dungeon Crawler Carl: A LitRPG/Gamelit Adventure"
            -- while the file is just "Dungeon Crawler Carl - Matt
            -- Dinniman.epub", so the strict check fails on "litrpg" alone.
            --
            -- Blanket subtitle-stripping would be unsafe: for a series
            -- sharing one main title ("Mistborn: The Final Empire" vs
            -- "Mistborn: The Well of Ascension") the subtitle is the ONLY
            -- thing telling the volumes apart, and dropping it would
            -- recreate exactly the false-positive this matcher was
            -- tightened to prevent. So relax it only for a candidate whose
            -- pre-colon title is UNIQUE among everything this search
            -- returned -- if two candidates share a main title, the
            -- subtitle is carrying the distinction and stays required.
            --
            -- The reverse half of titleWordsSubsetOf is untouched: every
            -- filename word must still be explained by the candidate's own
            -- title+author, which is what keeps "Wayward Pines - 02
            -- Wayward" from matching a bare "Wayward" (the filename's
            -- extra series words are unexplained). That case is genuinely
            -- ambiguous -- structurally identical to the Mistborn
            -- false-positive -- and deliberately still skips.
            if #matches == 0 and #candidates > 0 then
                local function preColon(title)
                    if type(title) ~= "string" then return "" end
                    return (title:match("^([^:]+)") or title)
                end
                local stem_counts = {}
                for _, e in ipairs(candidates) do
                    local stem = table.concat(sortedWordList(normalizeTitleWords(preColon(e.title))), " ")
                    stem_counts[stem] = (stem_counts[stem] or 0) + 1
                end
                -- A volume marker inside the pre-colon stem itself ("The Dark
                -- Tower I: The Gunslinger") is the one part of the stem that
                -- says WHICH book, and a roman "I" is a single letter that
                -- normalizeTitleWords drops. Caught by the negative-control
                -- sweep: a file named just "The Dark Tower - Stephen King"
                -- registered as volume I. So: lift any volume token out of
                -- the stem, and if there is one, insist the filename carries
                -- the same number (as digits or roman) before the stem may
                -- match at all. The two sides are then compared with their
                -- volume tokens set aside, since "ii" and "2" have already
                -- been checked as numbers and could never match as words.
                for _, e in ipairs(candidates) do
                    local stem_text = preColon(e.title)
                    local stem_words = normalizeTitleWords(stem_text)
                    local stem = table.concat(sortedWordList(stem_words), " ")
                    if stem ~= "" and stem_counts[stem] == 1 and volumeCompatible(e) then
                        local stem_vols, stem_vol_tokens = volumeNumbersOf(stem_text)
                        local vol_ok = true
                        if next(stem_vols) ~= nil then
                            vol_ok = false
                            for n in pairs(stem_vols) do
                                if fname_vols[n] then vol_ok = true break end
                            end
                        end
                        if vol_ok then
                            local stem_cmp, fname_cmp = {}, {}
                            for w in pairs(stem_words) do
                                if not stem_vol_tokens[w] then stem_cmp[w] = true end
                            end
                            for w in pairs(fname_words) do
                                local n = fname_vol_tokens[w]
                                if not (n and stem_vols[n]) then fname_cmp[w] = true end
                            end
                            if next(stem_cmp) ~= nil
                                    and titleWordsSubsetOf(stem_cmp, normalizeTitleWords(e.author), fname_cmp) then
                                table.insert(matches, e)
                            end
                        end
                    end
                end
            end

            -- Last resort: explain the filename's leftover words using the
            -- candidate's SERIES name and volume number. A series-organized
            -- filename ("Wayward Pines - 02 Wayward - Blake Crouch") carries
            -- the series name and index that CWA keeps as separate metadata
            -- fields rather than in the title, so the strict check sees
            -- "pines" and "02" as unexplained words and refuses -- correctly,
            -- given what it knew, but the information to resolve it exists,
            -- just not in the title.
            --
            -- This is genuinely stricter than the subtitle relaxation above,
            -- not looser: it never drops a requirement, it only lets series
            -- metadata SATISFY one. Every filename word must still be
            -- accounted for -- now by title, author, series name, or the
            -- series index as a number. The Mistborn false-positive stays
            -- blocked for exactly that reason: matching "Mistborn_ The Well
            -- of Ascension" against CWA's "Mistborn" (series Mistborn #1)
            -- leaves "well" and "ascension" unexplained by ANY of those
            -- fields, so it still refuses. What it does resolve is the case
            -- where the leftovers ARE the series name and volume number.
            --
            -- Costs nothing on the common path: the series map is fetched
            -- lazily (and once per sync) only if execution ever reaches
            -- here, which needs both a failed strict match and a failed
            -- subtitle relaxation.
            if #matches == 0 and #candidates > 0 then
                local series_by_uuid = getSeriesMap()
                for _, e in ipairs(candidates) do
                    local series_name = e.uuid and series_by_uuid[e.uuid]
                    if series_name and volumeCompatible(e) then
                        local entry_words = normalizeTitleWords(e.title)
                        local author_words = normalizeTitleWords(e.author)
                        local series_words = normalizeTitleWords(series_name)
                        -- Forward half unchanged: the candidate's own title
                        -- must still appear in the filename.
                        local title_present = true
                        local any_title_word = false
                        for w in pairs(entry_words) do
                            any_title_word = true
                            if not fname_words[w] then title_present = false break end
                        end
                        if any_title_word and title_present then
                            local series_index = getSeriesIndex(e.uuid)

                            -- When the candidate's whole title is contained
                            -- in its own series name -- "Wayward" inside "The
                            -- Wayward Pines Trilogy" -- the forward check
                            -- above proves nothing: the series name appearing
                            -- in the filename satisfies it on its own, so
                            -- EVERY volume of that series looks equally
                            -- plausible. In that case the volume number is
                            -- the only real discriminator, so demand it: the
                            -- filename must carry a number and it must equal
                            -- this book's series_index. Without that,
                            -- "Wayward Pines - 01 Pines" would match the #2
                            -- volume just as happily as the #1 it names.
                            --
                            -- A title that contributes a word of its own
                            -- ("Golden Son" in "Red Rising Trilogy") is
                            -- already distinguishing, so it doesn't need one.
                            local title_is_subset_of_series = true
                            for w in pairs(entry_words) do
                                if not series_words[w] then
                                    title_is_subset_of_series = false
                                    break
                                end
                            end

                            -- Volume number is read off the RAW filename, not
                            -- the normalized word set: normalizeTitleWords
                            -- drops any token shorter than two characters, so
                            -- a single-digit volume ("Wayward Pines 2
                            -- Wayward", "#2") disappeared entirely before it
                            -- could be compared -- only zero-padded "02"
                            -- happened to survive. Scanning the filename
                            -- directly handles every numbering style.
                            local index_confirmed = false
                            if series_index then
                                for digits in fname:gmatch("%d+") do
                                    if tonumber(digits) == series_index then
                                        index_confirmed = true
                                        break
                                    end
                                end
                                -- "Book IV of the Red Rising Saga": the
                                -- volume number written as a roman numeral.
                                -- Only a standalone token counts, so a
                                -- title word like "vivid" can't be misread.
                                if not index_confirmed then
                                    for token in fname:lower():gmatch("%f[%a][ivxlc]+%f[%A]") do
                                        if romanToNumber(token) == series_index then
                                            index_confirmed = true
                                            break
                                        end
                                    end
                                end
                            end

                            local all_explained = true
                            for w in pairs(fname_words) do
                                local as_number = tonumber(w)
                                if as_number and series_index and as_number == series_index then
                                    -- The volume number itself, already
                                    -- confirmed above.
                                elseif SERIES_STRUCTURE_WORDS[w] then
                                    -- Structural scaffolding around a volume
                                    -- number -- "Book 2", "Vol. 2", "Part 2".
                                    -- Forgiven only here, inside a match
                                    -- that's already established by title,
                                    -- author and series name; strict matching
                                    -- elsewhere still treats these as real
                                    -- words, so this can't loosen anything
                                    -- outside the series path.
                                elseif series_index and romanToNumber(w) == series_index then
                                    -- The volume number as a roman numeral
                                    -- ("IV"), already confirmed above.
                                elseif SERIES_SUFFIX_WORDS[w] then
                                    -- "...of the Red Rising SAGA": the generic
                                    -- word a filename hangs on a series name.
                                    -- CWA's own series field says "Red Rising
                                    -- Series", so the noun never lines up.
                                    -- Same guard as above: series path only.
                                elseif not entry_words[w] and not author_words[w] and not series_words[w] then
                                    all_explained = false
                                    break
                                end
                            end

                            if all_explained and (index_confirmed or not title_is_subset_of_series) then
                                table.insert(matches, e)
                            end
                        end
                    end
                end
            end
            -- Embedded-title pass: ONE more search, and only for a file that
            -- is otherwise about to be uploaded (nothing matched, no row
            -- counted as evidence, first pass). The filename is the only
            -- thing the ladder above knows; a sideloaded "bbtest-lighthouse
            -- .epub" whose own metadata says "The Quiet Lighthouse" sailed
            -- through to a duplicate upload of a book CWA already held
            -- (found by the server-side pipeline run, 2026-10-06). The book's
            -- embedded title is asked for exactly as the ladder would ask
            -- for a filename -- same word gate, same volume gate, against
            -- the embedded title's own words -- so it can only ever turn an
            -- upload into a match or into "check manually", never the
            -- reverse. The embedded AUTHOR is required and joins the words:
            -- a bare title can't tell "Dark Matter" by Michelle Paver from
            -- the one by Blake Crouch that CWA holds (probed: three such
            -- negatives registered without it). Skipped when the metadata
            -- adds no words the filename didn't have (the ladder already
            -- asked those).
            if #matches == 0 and raw_entry_count == 0 and allow_upload then
                local et, ea = readEmbeddedTitle(path)
                local et_words
                if et and ea then
                    -- (normalised apart, so a trailing "(Series)" on the
                    -- title is dropped as it is for a filename's title half)
                    et_words = normalizeTitleWords(et)
                    for w in pairs(normalizeTitleWords(ea)) do et_words[w] = true end
                end
                local adds_words = false
                if et_words then
                    for w in pairs(et_words) do
                        if not fname_words[w] then adds_words = true break end
                    end
                end
                if adds_words then
                    local resp_body, code = searchCwa(et)
                    if resp_body and code == 200 then
                        any_response = true
                        local et_vols = volumeNumbersOf(et)
                        local function etVolumeCompatible(e)
                            if next(et_vols) == nil then return true end
                            for n in pairs(volumeNumbersOf(e.title)) do
                                if et_vols[n] then return true end
                            end
                            local idx = getSeriesIndex(e.uuid)
                            return idx ~= nil and et_vols[idx] == true
                        end
                        local found = {}
                        for _, e in ipairs(parseOpdsEntries(resp_body)) do
                            if e.uuid and not seen_uuids[e.uuid] then
                                seen_uuids[e.uuid] = true
                                local entry_words = normalizeTitleWords(e.title)
                                local any_w, all_present = false, true
                                for w in pairs(entry_words) do
                                    any_w = true
                                    if not et_words[w] then all_present = false break end
                                end
                                if any_w and all_present then raw_entry_count = raw_entry_count + 1 end
                                candidates[#candidates + 1] = e
                                if titleWordsSubsetOf(entry_words, normalizeTitleWords(e.author), et_words)
                                        and etVolumeCompatible(e) then
                                    found[#found + 1] = e
                                end
                            end
                        end
                        for _, e in ipairs(found) do matches[#matches + 1] = e end
                        if #found == 1 then
                            addLine(T(_("  [%1] is \"%2\" by its own metadata -- found in Calibre-Web under that title."), fname, et))
                        end
                    end
                end
            end
            -- raw_entry_count is deliberately separate from #matches. CWA
            -- genuinely returning nothing is the only case safe to treat
            -- as "not in CWA yet"; a search that DID return a plausible
            -- row, just none the strict word-matcher trusted, is a
            -- different situation and used to fall into the same "upload
            -- it" branch as a real zero-result search -- confirmed live as
            -- the cause of a genuine "Dune Messiah" duplicate.
            --
            -- Only rows plausibly ABOUT this book count toward it: a row
            -- sharing not one title word with the local filename cannot be
            -- the same book, so it is no evidence either way. That matters
            -- because the query is often the author's name rather than the
            -- title -- an "Author - Title" filename with no comma (e.g.
            -- "Stephen King - The Dark Tower 1_ The Gunslinger.epub") is
            -- indistinguishable from "Title - Author" by structure alone,
            -- so CWA searches the author field and returns that author's
            -- OTHER books. Counting those unfiltered kept a genuinely new
            -- book from ever uploading (confirmed live: The Gunslinger sat
            -- through five consecutive syncs). The protection itself is
            -- unchanged -- in the "Dune Messiah" case, CWA's response does
            -- contain the real same-titled book, which shares title words,
            -- still counts, and still forces a skip over a duplicate.
            if #matches == 1 then
                local m = matches[1]
                if registry[m.uuid] then
                    addLine(T(_("  [%1] matches already-tracked \"%2\" -- possible duplicate file, skipped."), fname, m.title))
                else
                    -- Force a real download here rather than just recording
                    -- CWA's current last_modified as an assumed-fresh
                    -- baseline -- confirmed live: matching an untracked
                    -- local file to an EXISTING CWA book says nothing about
                    -- whether that local copy is actually current. "The
                    -- Road" matched cleanly against CWA's entry here while
                    -- the local file still carried an old cover from before
                    -- a CWA-side edit; registering it as-is (the old
                    -- behavior) meant the outdated copy showed as
                    -- "unchanged" on every check from then on, since
                    -- last_modified was being baselined off whatever CWA
                    -- said *right now*, not off anything the local file had
                    -- ever actually reflected.
                    -- getBookAjax, not a fresh request: series relaxation may
                    -- already have fetched this exact uuid while deciding the
                    -- match that got us here (see its note above).
                    local book = getBookAjax(m.uuid)
                    local last_modified = book and book.last_modified
                    local epub_path = book and book.main_format and book.main_format.epub
                    if type(last_modified) == "string" and type(epub_path) == "string"
                            and doCwaFileDownload(cwa_url, cwa_username, cwa_password, epub_path, socks5_proxy, path) then
                        registry[m.uuid] = { path = path, title = m.title, last_modified = last_modified }
                        pending_uploads[path] = nil
                        replaced_paths[#replaced_paths + 1] = path
                        addLine(T(_("  [%1] matched existing Calibre-Web book \"%2\" -- downloaded current copy, registered."), fname, m.title))
                    else
                        -- Couldn't confirm/pull a fresh copy (CWA unreachable
                        -- just for this one extra request, etc) -- still
                        -- register the match itself, since title/author
                        -- already established it's the same book, just
                        -- without a last_modified baseline. Matches the old
                        -- behavior exactly, as a fallback rather than
                        -- leaving a confirmed match unregistered.
                        registry[m.uuid] = { path = path, title = m.title }
                        pending_uploads[path] = nil
                        addLine(T(_("  [%1] matched existing Calibre-Web book \"%2\" -- registered (couldn't confirm it's the current copy)."), fname, m.title))
                    end
                end
            elseif #matches > 1 then
                local titles = {}
                for _, m in ipairs(matches) do table.insert(titles, m.title) end
                addLine(T(_("  [%1] matched more than one Calibre-Web book (%2) -- ambiguous, skipped."), fname, table.concat(titles, ", ")))
            elseif raw_entry_count > 0 then
                -- CWA's search found something for this query, just nothing
                -- the strict word-matcher trusted as the same book -- safer
                -- to leave it for a human to check than to risk a duplicate
                -- upload. Not registered either, so it's re-checked (and
                -- can self-resolve once a future fix improves the matcher)
                -- on every subsequent sync rather than being silently
                -- dropped forever.
                -- Both the report line and the review entry are gated on
                -- allow_upload, i.e. on this being the FIRST pass over this
                -- file. The post-upload pass re-runs this same function up
                -- to three times per uploaded book while waiting for CWA to
                -- import it; without this gate a book that didn't match
                -- immediately got its "check manually" line printed three
                -- times AND was queued for review three times, so the AI
                -- review then asked about the identical title three times in
                -- a row. Confirmed live.
                if allow_upload then
                    addLine(T(_("  [%1] Calibre-Web search returned %2 result(s) for this query but none matched confidently -- skipped, check manually."), fname, tostring(raw_entry_count)))
                    -- Keep only plain strings: this table crosses the fork
                    -- boundary back to the parent, and anything else (notably
                    -- a rapidjson null sentinel) does not survive
                    -- serialization -- see stripJsonNull's note.
                    local slim = {}
                    for _ci = 1, math.min(#candidates, 10) do
                        local c = candidates[_ci]
                        if c and c.uuid and c.title then
                            slim[#slim + 1] = {
                                uuid = tostring(c.uuid),
                                title = tostring(c.title),
                                author = c.author and tostring(c.author) or "",
                            }
                        end
                    end
                    -- Defence in depth: never queue the same path twice even
                    -- if some future caller re-enters this branch.
                    local already = false
                    for _ui = 1, #unmatched do
                        if unmatched[_ui].path == path then already = true break end
                    end
                    if #slim > 0 and not already then
                        unmatched[#unmatched + 1] = { path = path, fname = fname, candidates = slim }
                    end
                end
            elseif not any_response then
                -- Every search failed outright (CWA unreachable, auth
                -- rejected, 5xx...). "No results" and "couldn't ask" look
                -- identical from raw_entry_count alone, and treating the
                -- second as "not in CWA yet" would upload a book that may
                -- well already be there -- exactly the duplicate this
                -- whole path exists to avoid. Left untracked so the next
                -- sync retries it normally.
                addLine(T(_("  [%1] couldn't reach Calibre-Web to check -- skipped, will retry next sync."), fname))
            elseif allow_upload then
                if pending_uploads[path] then
                    -- Pushed on an earlier run and still not matched back --
                    -- async import, or embedded metadata that disagrees with
                    -- the filename. Re-uploading would just make a duplicate,
                    -- the exact failure this guards; keep retrying the match
                    -- instead, and never upload a second copy.
                    addLine(T(_("  [%1] already uploaded earlier -- Calibre-Web hasn't matched it back yet (its embedded author may differ from the filename); not re-uploading. If it never arrived, use \"Send to Calibre-Web\" on the book to send it again."), fname))
                else
                    table.insert(to_upload, path)
                end
            end
            -- allow_upload=false and no match: stay silent. This is the
            -- post-upload retry pass, which runs up to three times -- a line
            -- per attempt per book would bury the report in noise. The
            -- caller reports once, at the end, for whatever is still
            -- unregistered.
    end

    if #unregistered > 0 then
        addLine(T(_("Checking %1 untracked book(s) against Calibre-Web..."), #unregistered))
        -- Not "for _, path" -- that shadows gettext's _() for the rest of
        -- this loop body, which does call it (confirmed live: "attempt to
        -- call local '_' (a number value)" the first time this ran for
        -- real, thrown from the addLine(_(...)) calls below).
        for _idx, path in ipairs(unregistered) do
            reportProgress(phasePct(PCT_UNTRACKED_START, PCT_UNTRACKED_END, _idx - 1, #unregistered))
            checkUntrackedPath(path, true)
        end
        reportProgress(PCT_UNTRACKED_END)
        -- Cancelling this (a "dismissable" subprocess -- the user can
        -- back out mid-run) kills the child immediately
        -- (ffiutil.terminateSubProcess), and the only save was at the
        -- very end -- so any matches already found this run would be
        -- silently lost and have to be re-searched from scratch next
        -- time. Saving after each phase means a cancelled run only
        -- redoes what it hadn't finished yet, not everything.
        saveSyncRegistry(registry)
    end
    -- Before the upload phase: its login is a separate POST that would count
    -- as one more failed login against a lockout already in progress.
    if cwa_run_guard and cwa_run_guard.stopped then return finishStopped() end

    local uploaded = {}
    if #to_upload > 0 then
        addLine(T(_("Uploading %1 new book(s) to Calibre-Web..."), #to_upload))
        local cookie, login_err = doCwaLogin(cwa_url, cwa_username, cwa_password, socks5_proxy)
        if not cookie then
            addLine(T(_("  couldn't log in to Calibre-Web to upload: %1"), tostring(login_err)))
        else
            for _idx, path in ipairs(to_upload) do -- see note above on why not "_"
                reportProgress(phasePct(PCT_UPLOAD_START, PCT_UPLOAD_END, _idx - 1, #to_upload))
                local fname = path:match("([^/]+)$") or path
                -- Confirmed live: CWA's ingest watcher silently ignores an
                -- uppercase .EPUB extension (no error, no log line at all)
                -- -- normalized here since this plugin has no control over
                -- how other sources (e.g. a Z-Library plugin) name files.
                local upload_name = fname:gsub("%.[Ee][Pp][Uu][Bb]$", ".epub")
                local f = io.open(path, "rb")
                if not f then
                    addLine(T(_("  [%1] couldn't open local file to upload."), fname))
                else
                    local file_bytes = f:read("*a")
                    f:close()
                    local up_ok, up_code, up_err = doCwaMultipartUpload(cwa_url, cookie, upload_name, file_bytes, socks5_proxy)
                    if up_ok and up_code == 200 then
                        uploaded[#uploaded + 1] = path
                        -- Remember it so a slow/mismatched import never leads
                        -- to a re-upload on the next run.
                        pending_uploads[path] = { title = fname, at = os.time() }
                        -- Written now, not at the end of the run: a sync
                        -- runs in a subprocess a tap can stop at any moment,
                        -- and an upload nothing remembered was uploaded
                        -- again by the next sync -- a duplicate in the
                        -- library, the very thing this list prevents.
                        savePendingUploads(pending_uploads)
                        addLine(T(_("  [%1] uploaded."), fname))
                    elseif up_err then
                        addLine(T(_("  [%1] upload failed: %2"), fname, up_err))
                    else
                        addLine(T(_("  [%1] upload failed (HTTP %2)."), fname, tostring(up_code)))
                    end
                end
            end
        end
    end

    -- Register what we just uploaded, in this same run. CWA's ingest is
    -- asynchronous -- the upload returns as soon as the file lands in the
    -- watched folder, and a separate watcher imports it a moment later --
    -- so a search fired immediately after the POST finds nothing. That
    -- timing is the only reason an upload used to need a whole second sync
    -- to register; waiting a few seconds and re-checking collapses it into
    -- one. Confirmed live from CWA's own ingest logs: an import completes
    -- roughly 2-4s after upload for a normal-sized epub (longer for a big
    -- one, hence more than one attempt).
    --
    -- Deliberately bounded and quiet: if CWA is slower than this, the book
    -- simply registers on the next sync exactly as it always did -- this is
    -- an optimization on top of the old behavior, never a new requirement.
    if #uploaded > 0 then
        addLine(T(_("Waiting for Calibre-Web to import %1 upload(s)..."), #uploaded))
        local still_pending = uploaded
        for attempt = 1, 3 do
            ffiUtil.sleep(attempt == 1 and 4 or 5)
            -- Forget everything the per-run caches learned about CWA before
            -- re-checking. Those caches (searchCwa, getBookAjax) exist on the
            -- assumption that CWA doesn't change during a run -- and the
            -- upload loop above just changed it. Without this, every query
            -- the re-check derives is one the first pass already asked, so
            -- it answers from cache, makes no request at all, never sees the
            -- book CWA has since imported, and every upload is reported as
            -- "CWA hadn't imported it yet" no matter how long the wait.
            -- Found live on KOReader Linux against a sandbox CWA: both
            -- uploads accepted, both present in CWA, registry still empty,
            -- not one HTTP request after the second upload. Invisible to the
            -- dry-run suite, where uploads can never happen. Reset per
            -- attempt, not once: attempt 2 has to see what attempt 1 didn't.
            search_cache, book_ajax_cache = {}, {}
            local pending_after = {}
            for _idx, path in ipairs(still_pending) do
                checkUntrackedPath(path, false)
                -- checkUntrackedPath registers into `registry` on a match;
                -- anything still absent from it needs another attempt.
                local registered = false
                for _uuid, entry in pairs(registry) do
                    if type(entry) == "table" and entry.path == path then
                        registered = true
                        break
                    end
                end
                if not registered then pending_after[#pending_after + 1] = path end
            end
            still_pending = pending_after
            if #still_pending == 0 then break end
        end
        for _idx, path in ipairs(still_pending) do
            local fname = path:match("([^/]+)$") or path
            addLine(T(_("  [%1] uploaded, but Calibre-Web hadn't imported it yet -- it'll register on the next sync."), fname))
        end
        saveSyncRegistry(registry)
        savePendingUploads(pending_uploads)
    end

    saveSyncRegistry(registry)
    savePendingUploads(pending_uploads)
    cwa_run_guard = nil
    addLine(_("Done."))
    reportProgress(100)
    return report, replaced_paths, unmatched
end

-- Single-book counterpart to doSyncLibrary's "already tracked" loop above,
-- for Bookbridge:refreshBookMetadata -- added because a full syncLibrary()
-- run checks every tracked book's last_modified one at a time (one request
-- per book, plus a full local-folder scan for anything new), which is real
-- wall-clock cost on a library of any size just to see whether the ONE book
-- you just edited in CWA changed. Runs inside the same kind of Trapper
-- subprocess as syncLibrary -- see Bookbridge:refreshBookMetadata below --
-- so file/registry writes land the same way.
--
-- Only ever acts on a book this device has already synced at least once:
-- with no tracked uuid there's nothing to check yet, and replicating
-- doSyncLibrary's untracked search-and-match-or-upload logic here for a
-- single file would duplicate a large, carefully-hardened block of matching
-- logic for a case a single ordinary sync already covers -- run one full
-- sync to register a new book, then this works for it from then on.
local function doRefreshOneBook(cwa_url, cwa_username, cwa_password, socks5_proxy, file)
    local registry = loadSyncRegistry()
    local uuid, entry
    for u, e in pairs(registry) do
        if type(e) == "table" and e.path == file then
            uuid, entry = u, e
            break
        end
    end
    if not uuid then
        return "untracked", nil
    end

    local status = checkTrackedBookAgainstCwa(cwa_url, cwa_username, cwa_password, socks5_proxy, uuid, entry)
    if status == "gone" then
        registry[uuid] = nil
    end
    saveSyncRegistry(registry)
    return status, entry.title
end

-- KOReader's own equivalent list (readersearch.lua's find-results Menu)
-- uses the same covers_fullscreen/is_borderless/is_popout/title_bar_fm_style
-- combination we do, so that's not the differentiator -- but it also sets
-- multilines_forced/items_max_lines and only ever feeds it short text.
-- Our "mandatory" field (author lists) and release titles (full torrent/
-- usenet filenames) can run well past what that field is normally used
-- for (confirmed: a 4-author book, and scene-release-style filenames with
-- quality/codec tags, both 80+ chars). Truncating defensively here even
-- though the exact crash mechanism (a native SIGABRT with no Lua
-- traceback) isn't confirmed -- this narrows a real, concrete difference
-- from the working reference case.
--
-- Defined here (ahead of downloadFromCwa/apiRequest) rather than down by
-- its other original callers (describeBook et al.) -- it was defined too
-- late in the file to be in scope for downloadFromCwa's item_table build,
-- a real bug confirmed via crash.log: "attempt to call global 'truncate'
-- (a nil value)" on every single tap-to-download attempt, thrown before
-- the CWA-matches menu ever got shown. Trapper:wrap swallows the error
-- with no UI feedback at all (frontend/ui/trapper.lua just logger.warns
-- it), which is exactly why this looked like a silent no-op rather than a
-- crash -- there was no dialog, no error message, nothing on-screen.
local function truncate(text, maxlen)
    if type(text) ~= "string" or #text <= maxlen then return text end
    -- Byte position, not character position -- back off while the byte
    -- right after the cut is a UTF-8 continuation byte (0x80-0xBF) so a
    -- multi-byte character never gets sliced in half. A cut mid-character
    -- leaves a malformed trailing byte sequence right before the appended
    -- "…", which is exactly the kind of malformed UTF-8 that has already
    -- been confirmed (see the ConfirmBox note below) to cause a native,
    -- untraceable crash rather than a catchable Lua error -- and explains
    -- why this only ever showed up on Hardcover-sourced Discover results
    -- (real bibliographic titles/author names, full of diacritics and
    -- non-ASCII) and never on Prowlarr release titles (plain-ASCII scene
    -- filenames).
    local cut = maxlen - 1
    while cut > 0 do
        local b = text:byte(cut + 1)
        if not b or b < 0x80 or b >= 0xC0 then break end
        cut = cut - 1
    end
    return text:sub(1, cut) .. "…" -- raw UTF-8, not \u{} -- see bullet note above
end

-- Runs the whole request off the main UI thread via Trapper's subprocess
-- execution, showing a cancelable progress dialog. The releases search in
-- particular can take real time (it's actively querying Prowlarr/other
-- indexers live), and a synchronous call on the main thread was a real,
-- reproducible cause of the app freezing during it -- and plausibly of the
-- earlier native crashes too, if Android's watchdog decided the
-- unresponsive app needed to be force-killed. Must be called from within a
-- Trapper:wrap()'d coroutine (every entry point below is).
-- Identifies one set of Shelfmark credentials (see shelfmarkLoginKnownBad).
-- In memory only; never written to disk or logged.
local function shelfmarkCredentialKey(server_url, username, password)
    return tostring(server_url) .. "\0" .. tostring(username) .. "\0" .. tostring(password)
end

function Bookbridge:apiRequest(method, path, body, progress_text, block_timeout, total_timeout)
    local Trapper = require("ui/trapper")
    local server_url, username, password, cookie, socks5_proxy =
        self.server_url, self.username, self.password, self.session_cookie, self.socks5_proxy

    -- `== nil`, not `or`: false is a meaningful value to pass through here
    -- (it selects Trapper's invisible trap widget -- run dismissably but
    -- show nothing, as the download path already relies on), and
    -- `progress_text or default` would quietly turn a deliberate false back
    -- into the visible dialog. Only an omitted argument gets the default.
    if progress_text == nil then progress_text = _("Talking to Shelfmark...") end

    local completed, resp, code, new_cookie, err, login_code = Trapper:dismissableRunInSubprocess(function()
        return doApiRequest(server_url, username, password, cookie, method, path, body, socks5_proxy, block_timeout, total_timeout)
    end, progress_text)

    if not completed then
        return nil, nil, _("Cancelled.")
    end
    if new_cookie then
        self.session_cookie = new_cookie
    end
    if login_code == 401 or login_code == 429 then
        -- Shelfmark refused THESE credentials (or locked the account). See
        -- shelfmarkLoginKnownBad: background checks stop re-sending them.
        self._shelfmark_login_rejected = shelfmarkCredentialKey(server_url, username, password)
        debugLog("[auth] Shelfmark rejected the login (HTTP " .. tostring(login_code) .. "); background checks paused until it succeeds or the credentials change")
    elseif not err then
        self._shelfmark_login_rejected = nil
    end
    return resp, code, err
end

-- Shelfmark locks a username for 30 minutes after 10 failed logins -- per
-- username, so every device on that account. Before 2026-09-23 a wrong saved
-- password was re-sent by every action AND silently by the "ready to read"
-- check on each wake, so an account could lock without anyone touching the
-- Kindle. A refusal is now remembered for exactly the server/username/password
-- that got it (in memory only, never written anywhere): background work skips
-- Shelfmark until a login succeeds or Settings holds different credentials.
-- Anything the user does still tries, so the reason stays on screen and a
-- password fixed on the server side works straight away.
function Bookbridge:shelfmarkLoginKnownBad()
    return self._shelfmark_login_rejected ~= nil
        and self._shelfmark_login_rejected == shelfmarkCredentialKey(self.server_url, self.username, self.password)
end

-- Mirrors apiRequest's Trapper-subprocess wrapping above, but for CWA's
-- simpler basic-auth (there's no session cookie to carry back across the
-- fork boundary the way Shelfmark's login needs).
function Bookbridge:cwaRequest(path, progress_text)
    local Trapper = require("ui/trapper")
    local cwa_url, cwa_username, cwa_password, socks5_proxy =
        self.cwa_url, self.cwa_username, self.cwa_password, self.socks5_proxy

    local completed, body, code, err = Trapper:dismissableRunInSubprocess(function()
        return doCwaRequest(cwa_url, cwa_username, cwa_password, path, socks5_proxy)
    end, progress_text or _("Searching Calibre-Web..."))

    if not completed then return nil, nil, _("Cancelled.") end
    return body, code, err
end

function Bookbridge:cwaFileDownload(path, save_path, progress_text)
    local Trapper = require("ui/trapper")
    local cwa_url, cwa_username, cwa_password, socks5_proxy =
        self.cwa_url, self.cwa_username, self.cwa_password, self.socks5_proxy

    local completed, ok, code, err = Trapper:dismissableRunInSubprocess(function()
        return doCwaFileDownload(cwa_url, cwa_username, cwa_password, path, socks5_proxy, save_path)
    end, progress_text or _("Downloading book..."))

    if not completed then return nil, nil, _("Cancelled.") end
    return ok, code, err
end

-- Mirrors apiRequest/cwaRequest's Trapper-subprocess wrapping above.
function Bookbridge:annasSearch(query, progress_text)
    local Trapper = require("ui/trapper")
    local annas_url, download_key, tld, socks5_proxy =
        self.annas_url, self.annas_download_key, self.annas_tld, self.socks5_proxy

    local opts = { session = self.annas_session, mirrors = self.annas_mirrors }
    local completed, results, code, err, err_code, extra = Trapper:dismissableRunInSubprocess(function()
        return doAnnasSearch(annas_url, download_key, tld, query, socks5_proxy, opts)
    end, progress_text or _("Searching Anna's Archive..."))

    if not completed then return nil, nil, _("Cancelled.") end
    self:applyAnnasExtra(extra)
    return results, code, err, err_code
end

-- What the direct client learned (its session, the domain that answers,
-- the domain list): kept for next time, saved only when something changed.
function Bookbridge:applyAnnasExtra(extra)
    if type(extra) ~= "table" then return end
    local changed = false
    if type(extra.session) == "table" and extra.session.cookie and
            not (type(self.annas_session) == "table" and self.annas_session.cookie == extra.session.cookie) then
        self.annas_session = extra.session; changed = true
    end
    if type(extra.mirrors) == "table" and extra.mirrors.at and extra.mirrors.at ~= (type(self.annas_mirrors) == "table" and self.annas_mirrors.at) then
        self.annas_mirrors = extra.mirrors; changed = true
    end
    if type(extra.tld) == "string" and extra.switched and extra.tld ~= self.annas_tld then
        debugLog("[annas] now using annas-archive." .. extra.tld)
        self.annas_tld = extra.tld; changed = true
    end
    if changed then self:saveAllSettings() end
end

-- See doAnnasMirrorRefresh above for when this actually gets called.
function Bookbridge:annasMirrorRefresh()
    local Trapper = require("ui/trapper")
    local annas_url, socks5_proxy = self.annas_url, self.socks5_proxy

    local opts = { tld = self.annas_tld, key = self.annas_download_key, mirrors = self.annas_mirrors }
    local completed, result, code, err = Trapper:dismissableRunInSubprocess(function()
        return doAnnasMirrorRefresh(annas_url, socks5_proxy, opts)
    end, _("Looking for a working Anna's Archive mirror..."))

    if not completed then return nil, nil, _("Cancelled.") end
    if type(result) == "table" and (not annas_url or annas_url == "") then
        self:applyAnnasExtra({ tld = result.activeTld, switched = result.switched, mirrors = result.mirrors })
    end
    return result, code, err
end

function Bookbridge:hardcoverFindBook(title, author)
    local Trapper = require("ui/trapper")
    local token, lang = self.hardcover_token, self.hardcover_language
    local completed, id, found_title, found_author, err = Trapper:dismissableRunInSubprocess(function()
        return doHardcoverFindBook(token, title, author, lang)
    end, _("Searching Hardcover..."))
    if not completed then return nil, nil, nil, _("Cancelled.") end
    return id, found_title, found_author, err
end

-- Best-guess a review link for a book with no confident Hardcover match --
-- never matched, or parked in "review" because the auto-matcher wasn't
-- sure. Shared by the manual "Review on Hardcover" long-press action and
-- the automatic finish-time popup, so both pick the same candidate the
-- same way: searches live (identifiers first, an exact hit skips scoring
-- entirely -- see doHardcoverFindBook), then re-ranks whatever candidates
-- come back purely by readers/reviews rather than doHardcoverFindBook's
-- own blended matching-confidence score -- Hardcover's near-empty
-- duplicate entries have a handful where the real one has thousands, a
-- good tiebreak among plausible candidates even when nothing is confident
-- enough to trust for automatic progress/rating sync.
--
-- Must be called from inside an existing Trapper:wrap (same convention as
-- hardcoverFindBook above) -- it does its own dismissableRunInSubprocess
-- calls rather than opening a fresh coroutine.
--
-- Returns slug (nil if nothing usable was found), title (the best
-- candidate's own title when one was found, otherwise whatever was
-- passed in), is_guess (true whenever the returned slug came from this
-- popularity tiebreak rather than an exact identifier hit -- callers use
-- this to flag the result as unconfirmed rather than presenting a guess
-- as certain), and -- ONLY when is_guess is false, i.e. this genuinely IS
-- a confident match -- book_id and edition_id, so a caller that wants to
-- (checkHardcoverFinishedBook's automatic pass does; the manual
-- long-press action doesn't) can complete a REAL match instead of only
-- linking to one. Without this, a book Hardcover was actually sure about
-- would get the exact same "just a guess, parked, never retried" fate as
-- one it genuinely couldn't place -- confirmed live this was happening:
-- books that used to auto-resolve moments after finishing (the search
-- behind the guess is often exactly what would have confirmed the real
-- match too) stopped doing that entirely once a parked "review" entry
-- stopped being automatically retried.
--
-- Cached in memory per md5 (self._hc_review_guess_cache, cleared on
-- restart) so asking twice for the same still-unmatched book -- another
-- long-press, or the automatic check running again on a later close --
-- doesn't repeat the live search. A "found nothing" result is cached too,
-- to stop hammering Hardcover's search for a book it doesn't have; a
-- cancelled search is deliberately NOT cached, so it's retried later
-- rather than remembered as a dead end.
function Bookbridge:bestGuessHardcoverReviewLink(md5, title, author, identifiers)
    local cache = self._hc_review_guess_cache
    if not cache then cache = {}; self._hc_review_guess_cache = cache end
    if md5 and cache[md5] then
        local c = cache[md5]
        return c.slug, c.title, c.is_guess, c.book_id, c.edition_id
    end

    local Trapper = require("ui/trapper")
    local completed, top_id, ft, _fa, _err, ranked, confident, _unreachable, edition = Trapper:dismissableRunInSubprocess(function()
        return doHardcoverFindBook(self.hardcover_token, title, author, self.hardcover_language, identifiers)
    end, {})
    if not completed then return nil, title, true end

    local best_id, best_title, best_edition, is_guess = top_id, ft, edition, not confident
    if type(ranked) == "table" and ranked[1] then
        table.sort(ranked, function(a, b) return (a.users or 0) > (b.users or 0) end)
        if ranked[1].id ~= top_id then
            -- A DIFFERENT candidate winning on readers alone is exactly
            -- what is_guess=true means -- doHardcoverFindBook never
            -- vouched for this one, so its edition (needed for a real
            -- sync's page-count progress) isn't trustworthy either.
            best_id, best_title, best_edition, is_guess = ranked[1].id, ranked[1].title, nil, true
        end
    end

    if not best_id then
        if md5 then cache[md5] = { slug = nil, title = title, is_guess = true } end
        return nil, title, true
    end

    local slug_completed, fetched_slug = Trapper:dismissableRunInSubprocess(function()
        return doHardcoverGetBookSlug(self.hardcover_token, best_id)
    end, {})
    local slug = slug_completed and fetched_slug or nil
    local final_title = best_title or title
    -- book_id/edition_id only travel back out when is_guess is false --
    -- gated here, not left to every caller to remember to check, so a
    -- guessed candidate can never accidentally be mistaken for one safe
    -- to complete a real sync from.
    local out_book_id = (not is_guess) and best_id or nil
    local out_edition_id = (not is_guess) and best_edition and best_edition.id or nil
    if md5 then
        cache[md5] = { slug = slug, title = final_title, is_guess = is_guess, book_id = out_book_id, edition_id = out_edition_id }
    end
    return slug, final_title, is_guess, out_book_id, out_edition_id
end

function Bookbridge:hardcoverSetStatus(book_id, status_id)
    local Trapper = require("ui/trapper")
    local token = self.hardcover_token
    local completed, ok, err = Trapper:dismissableRunInSubprocess(function()
        return doHardcoverSetStatus(token, book_id, status_id)
    end, _("Updating Hardcover..."))
    if not completed then return false, _("Cancelled.") end
    return ok, err
end

function Bookbridge:hardcoverFindAuthors(name)
    local Trapper = require("ui/trapper")
    local token = self.hardcover_token
    local completed, list, err = Trapper:dismissableRunInSubprocess(function()
        return HC.doHardcoverFindAuthors(token, name)
    end, _("Searching Hardcover..."))
    if not completed then return nil, _("Cancelled.") end
    return list, err
end

function Bookbridge:hardcoverFollowAuthor(author_id)
    local Trapper = require("ui/trapper")
    local token = self.hardcover_token
    local completed, ok, err = Trapper:dismissableRunInSubprocess(function()
        return HC.doHardcoverFollowAuthor(token, author_id)
    end, _("Following on Hardcover..."))
    if not completed then return false, _("Cancelled.") end
    return ok, err
end

function Bookbridge:hardcoverListFollowedAuthors()
    local Trapper = require("ui/trapper")
    local token = self.hardcover_token
    local completed, authors, err = Trapper:dismissableRunInSubprocess(function()
        return HC.doHardcoverListFollowedAuthors(token)
    end, _("Loading followed authors..."))
    if not completed then return nil, _("Cancelled.") end
    return authors, err
end

function Bookbridge:hardcoverAuthorBibliography(author_id, limit, offset)
    local Trapper = require("ui/trapper")
    local token = self.hardcover_token
    local completed, books, total, author_name, err = Trapper:dismissableRunInSubprocess(function()
        return HC.doHardcoverAuthorBibliography(token, author_id, limit, offset)
    end, _("Loading author's books..."))
    if not completed then return nil, nil, nil, _("Cancelled.") end
    return books, total, author_name, err
end

-- Shared: turn a Hardcover book node into the record the renderer expects.
-- Identical to the inline block in HC.doHardcoverListBooks / the bibliography.
function HC.hardcoverBookRecord(b)
    local authors = {}
    for _idx, bc in ipairs(b.contributions or {}) do
        if bc.author and bc.author.name then table.insert(authors, bc.author.name) end
    end
    local publish_year = nil
    if type(b.release_year) == "number" then
        publish_year = b.release_year
    elseif type(b.release_date) == "string" then
        local y = b.release_date:match("^(%d%d%d%d)")
        if y then publish_year = tonumber(y) end
    end
    local display_fields = {}
    if type(b.rating) == "number" then
        local rating_str = string.format("%.1f", b.rating)
        if type(b.ratings_count) == "number" and b.ratings_count > 0 then
            rating_str = rating_str .. " (" .. formatCount(b.ratings_count) .. ")"
        end
        table.insert(display_fields, { label = "Rating", value = rating_str })
    end
    if type(b.users_count) == "number" and b.users_count > 0 then
        table.insert(display_fields, { label = "Readers", value = formatCount(b.users_count) })
    end
    return {
        title = b.title, authors = authors, publish_year = publish_year,
        display_fields = display_fields,
        cover_url = type(b.cached_image) == "table" and b.cached_image.url or nil,
        provider = "hardcover", provider_id = tostring(b.id),
    }
end

-- One page of the device account's own status shelf, most recently updated
-- first. Returns books, total, shelf_name, or nil x3 + error.
function HC.doHardcoverShelfBooks(token, status_id, limit, offset)
    local data, err = doHardcoverGraphQL(token, [[
        query ShelfBooks($status: Int!, $limit: Int!, $offset: Int!) {
            me {
                user_books(where: {status_id: {_eq: $status}}, order_by: {updated_at: desc}, limit: $limit, offset: $offset) {
                    book {
                        id
                        title
                        release_year
                        release_date
                        rating
                        ratings_count
                        users_count
                        cached_image
                        contributions(where: {contribution: {_eq: "Author"}}) { author { name } }
                    }
                }
                user_books_aggregate(where: {status_id: {_eq: $status}}) { aggregate { count(columns: [book_id], distinct: true) } }
            }
        }
    ]], { status = status_id, limit = limit, offset = offset })
    if not data then return nil, nil, nil, err end
    local me = data.me and data.me[1]
    if not me then return nil, nil, nil, _("Hardcover didn't return your shelf.") end
    local seen_ids, books = {}, {}
    for _idx, ub in ipairs(me.user_books or {}) do
        local b = ub and ub.book
        if b and b.id and not seen_ids[b.id] then
            seen_ids[b.id] = true
            books[#books + 1] = HC.hardcoverBookRecord(b)
        end
    end
    local total = me.user_books_aggregate and me.user_books_aggregate.aggregate
        and me.user_books_aggregate.aggregate.count or #books
    local shelf_name = nil
    for _idx, s in ipairs(HC.HARDCOVER_SHELVES) do
        if s.status_id == status_id then shelf_name = _(s.name) end
    end
    return books, total, shelf_name
end

function Bookbridge:hardcoverListLists()
    local Trapper = require("ui/trapper")
    local token = self.hardcover_token
    local completed, lists, err = Trapper:dismissableRunInSubprocess(function()
        return HC.doHardcoverListLists(token)
    end, _("Loading your Hardcover lists..."))
    if not completed then return nil, _("Cancelled.") end
    return lists, err
end

function Bookbridge:hardcoverShelfBooks(status_id, limit, offset)
    local Trapper = require("ui/trapper")
    local token = self.hardcover_token
    local completed, books, total, shelf_name, err = Trapper:dismissableRunInSubprocess(function()
        return HC.doHardcoverShelfBooks(token, status_id, limit, offset)
    end, _("Loading shelf..."))
    if not completed then return nil, nil, nil, _("Cancelled.") end
    return books, total, shelf_name, err
end

function Bookbridge:hardcoverListBooks(list_id, limit, offset)
    local Trapper = require("ui/trapper")
    local token = self.hardcover_token
    local completed, books, total, list_name, err = Trapper:dismissableRunInSubprocess(function()
        return HC.doHardcoverListBooks(token, list_id, limit, offset)
    end, _("Loading list..."))
    if not completed then return nil, nil, nil, _("Cancelled.") end
    return books, total, list_name, err
end

function Bookbridge:hardcoverBestEditions(provider_ids)
    local Trapper = require("ui/trapper")
    local token = self.hardcover_token
    local completed, result = Trapper:dismissableRunInSubprocess(function()
        return HC.doHardcoverBestEditions(token, provider_ids)
    end, _("Checking for a more popular edition..."))
    if not completed then return {} end
    return result or {}
end

function Bookbridge:annasFetchDownloadUrl(md5, progress_text)
    local Trapper = require("ui/trapper")
    local annas_url, download_key, tld, socks5_proxy =
        self.annas_url, self.annas_download_key, self.annas_tld, self.socks5_proxy

    local completed, dl_url, code, err = Trapper:dismissableRunInSubprocess(function()
        return doAnnasFetchDownloadUrl(annas_url, download_key, tld, md5, socks5_proxy)
    end, progress_text or _("Fetching download link..."))

    if not completed then return nil, nil, _("Cancelled.") end
    return dl_url, code, err
end

-- Runs doSyncLibrary in a Trapper subprocess with a live progress bar.
--
-- Shared by both sync entry points ("Sync library" and the per-book "Send to
-- CWA") so the fork/poll/teardown plumbing exists once. Returns exactly what
-- the subprocess returned, plus the completed flag, leaving each caller to
-- do its own reporting.
--
-- The mechanism is the Anna's Archive download path's, for the same reason:
-- the child can't reach the parent's widgets, so it writes a percentage to a
-- file and the parent watches that file from out here. progress_text false
-- (not nil) suppresses Trapper's own static info message -- otherwise it
-- would sit on top of the progress bar saying the same thing less usefully.
--
-- Poll interval and the bar's own refresh_time_seconds are both 1s
-- deliberately: this runs on e-ink, where every repaint costs real power, and
-- the bar only actually redraws when the percentage it holds has changed.
local function runSyncWithProgress(title, subtitle, sync_args)
    local Trapper = require("ui/trapper")
    local progress_path = DataStorage:getSettingsDir() .. "/shelfmark-sync-progress"
    -- A killed run (cancelled, or a crash) leaves its last percentage behind;
    -- clearing first means the new run's bar can't start at the old one's
    -- high-water mark.
    pcall(os.remove, progress_path)

    local ProgressbarDialog = require("ui/widget/progressbardialog")
    local progress_dialog = ProgressbarDialog:new{
        title = title,
        subtitle = subtitle,
        progress_max = 100,
        refresh_time_seconds = 1,
    }
    progress_dialog:show()

    local stopped = false
    local last_pct = -1
    local function poll()
        if stopped then return end
        local f = io.open(progress_path, "r")
        if f then
            local pct = tonumber(f:read("*l"))
            f:close()
            -- Only report an actual change: reportProgress on an unchanged
            -- value is a wasted e-ink refresh, and this polls once a second
            -- through a sync that can run for minutes.
            if pct and pct ~= last_pct then
                last_pct = pct
                progress_dialog:reportProgress(math.min(math.max(pct, 0), 100))
            end
        end
        UIManager:scheduleIn(1, poll)
    end
    UIManager:scheduleIn(1, poll)

    local cwa_url, cwa_username, cwa_password, socks5_proxy, download_dir, only_path =
        sync_args[1], sync_args[2], sync_args[3], sync_args[4], sync_args[5], sync_args[6]
    local completed, report, replaced_paths, unmatched = Trapper:dismissableRunInSubprocess(function()
        -- Always drop the per-run CWA guard afterwards, even if the run
        -- throws: Trapper falls back to running this IN-PROCESS when it can't
        -- fork, and a guard left "stopped" there would silently skip every
        -- later Calibre-Web request (downloads, suggest-match) until the next
        -- sync. The error itself still propagates exactly as before.
        local ok, r, rp, um = pcall(doSyncLibrary, cwa_url, cwa_username, cwa_password, socks5_proxy,
            download_dir, only_path, progress_path)
        cwa_run_guard = nil
        if not ok then error(r, 0) end
        return r, rp, um
    end, false)

    stopped = true
    UIManager:unschedule(poll)
    progress_dialog:close()
    pcall(os.remove, progress_path)

    return completed, report, replaced_paths, unmatched
end

-- Manual trigger for doSyncLibrary above -- runs in a Trapper subprocess
-- since it can involve several network round-trips in sequence (OPDS
-- searches, a login, one or more uploads, then a check per tracked book),
-- same reasoning as every other network entry point in this file.
-- The sync report is only ever shown on screen, which made auditing what a
-- device's sync actually did (from the uploaded debug log) a matter of
-- inferring it from HTTP lines. Write the report into the log too, plus one
-- summary line with counts derived from the report's own lines.
local function logSyncReport(label, report, unmatched)
    if type(report) ~= "table" then return end
    local c = { found = "?", tracked = "?", matched = 0, uploaded = 0, importing = 0,
                failed = 0, ambiguous = 0, redownloaded = 0, unmatched = type(unmatched) == "table" and #unmatched or 0 }
    for _unused, line in ipairs(report) do
        debugLog("[sync] " .. tostring(line))
        local f, t = tostring(line):match("Found (%d+) book%(s%) locally, (%d+) already tracked")
        if f then c.found, c.tracked = f, t end
        if line:find("] matched existing Calibre-Web book", 1, true) or line:find("] matches already%-tracked") then c.matched = c.matched + 1 end
        if line:find("] uploaded.", 1, true) then c.uploaded = c.uploaded + 1 end
        if line:find("hadn't imported it yet", 1, true) then c.importing = c.importing + 1 end
        if line:find("upload failed", 1, true) or line:find("couldn't", 1, true) then c.failed = c.failed + 1 end
        if line:find("ambiguous", 1, true) then c.ambiguous = c.ambiguous + 1 end
        if line:find("re%-downloaded") then c.redownloaded = c.redownloaded + 1 end
    end
    debugLog(string.format("[sync] summary (%s): found=%s tracked=%s matched=%d uploaded=%d importing=%d unmatched=%d ambiguous=%d redownloaded=%d failed=%d",
        label, tostring(c.found), tostring(c.tracked), c.matched, c.uploaded, c.importing, c.unmatched, c.ambiguous, c.redownloaded, c.failed))
end

function Bookbridge:syncLibrary()
    local cwa_url, cwa_username, cwa_password, socks5_proxy =
        self.cwa_url, self.cwa_username, self.cwa_password, self.socks5_proxy
    local download_dir = self:libraryDir()

    local completed, report, replaced_paths, unmatched = runSyncWithProgress(
        _("Syncing library with Calibre-Web..."), _("Checking books against Calibre-Web"),
        { cwa_url, cwa_username, cwa_password, socks5_proxy, download_dir, nil })

    if not completed then return end
    logSyncReport("library sync", report, unmatched)

    -- Back on the main process now that the fork has exited -- the only
    -- safe place to touch KOReader's own cache DB. See
    -- invalidateBookInfoCache for why this is needed at all.
    if type(replaced_paths) == "table" and #replaced_paths > 0 then
        for i = 1, #replaced_paths do
            invalidateBookInfoCache(replaced_paths[i])
        end

        -- Dropping the caches makes the NEXT render correct, but whatever
        -- is already on screen was painted before that and won't redraw on
        -- its own -- which is why a synced cover only appeared after
        -- navigating away and back. Both the file browser and the
        -- bookshelf look their covers up cache-first at paint time
        -- (bookshelf_spine_widget.lua's ScaledCoverCache:get in the paint
        -- path), so simply forcing a repaint is enough: the lookup misses
        -- the caches just cleared above and re-decodes from the freshly
        -- re-extracted data.
        --
        -- setDirty("all", ...) rather than reaching into the bookshelf
        -- plugin's own widget: its live-widget handle is a module-local
        -- with no public accessor, and its refresh helpers are private
        -- methods -- fine for it to call on itself, not something another
        -- plugin should bind to. This is a documented UIManager API that
        -- flags the whole window stack, so it works for whichever view
        -- happens to be showing.
        --
        -- The FileManager re-list stays as well: setDirty only repaints
        -- what the view already knows about, and the file browser needs to
        -- be told to re-read the folder if a sync added a file rather than
        -- replacing one.
        local FileManager = require("apps/filemanager/filemanager")
        if FileManager.instance then
            pcall(function() FileManager.instance:onRefresh() end)
        end
        UIManager:setDirty("all", "full")
        debugLog("[cache] forced a full repaint after " .. #replaced_paths .. " replaced file(s)")
    end
    if type(report) ~= "table" or #report == 0 then
        UIManager:show(InfoMessage:new{ text = _("Sync finished with no output.") })
        return
    end

    local TextViewer = require("ui/widget/textviewer")
    UIManager:show(TextViewer:new{
        title = _("Library sync report"),
        text = table.concat(report, "\n"),
        justified = false,
    })

    -- Offer AI-assisted review of whatever the strict matcher gave up on.
    -- Deliberately a ConfirmBox layered over the report rather than a button
    -- inside it: it keeps the report itself readable while the prompt sits
    -- on top. (An earlier version of this comment claimed TextViewer's
    -- buttons_table was unused in this plugin -- that was wrong;
    -- showDebugLog and showResilientTextViewer both use it.)
    --
    -- The list is also stashed on self so declining here doesn't throw it
    -- away -- the same review is reachable afterwards from the Shelfmark
    -- menu until the next sync replaces it.
    if type(unmatched) == "table" and #unmatched > 0
            and self.ai_relay_url and self.ai_relay_url ~= "" then
        self.pending_unmatched = unmatched
        local self_ref = self
        local ConfirmBox = require("ui/widget/confirmbox")
        UIManager:show(ConfirmBox:new{
            text = T(_("%1 book(s) couldn't be matched automatically.\n\nReview suggestions now?"), #unmatched),
            ok_text = _("Review"),
            ok_callback = function()
                local Trapper2 = require("ui/trapper")
                Trapper2:wrap(function()
                    self_ref:reviewUnmatched(self_ref.pending_unmatched, 1)
                end)
            end,
            cancel_text = _("Later"),
        })
    end
end

-- Per-book "Send to CWA": the push counterpart to "Refresh from CWA".
--
-- Runs the ordinary sync, scoped to this one file (see doSyncLibrary's
-- only_path note on why it reuses that function rather than reimplementing
-- the matching). So it behaves exactly as a full sync would for this book --
-- matches it against CWA and registers it if it's already there, uploads it
-- if it genuinely isn't, waits for CWA's import and registers it, and
-- refuses to upload at all if CWA can't be reached -- just without walking
-- the rest of the library.
function Bookbridge:sendBookToCwa(file, confirmed_resend)
    -- A book pushed on an earlier run and never matched back is deliberately
    -- NOT re-uploaded by a sync (see loadPendingUploads: re-sending a book CWA
    -- did import, under metadata that disagrees with the filename, makes a
    -- duplicate every run). But if CWA really dropped the upload, the book was
    -- stuck with no way to send it again -- this action refused too. Now it
    -- asks: the user knows what they want, the plugin can't tell those cases
    -- apart. Only a yes clears the mark.
    if not confirmed_resend then
        local pu = loadPendingUploads()[file]
        if pu then
            local fname = file:match("([^/]+)$") or file
            local ConfirmBox = require("ui/widget/confirmbox")
            UIManager:show(ConfirmBox:new{
                text = T(_("\"%1\" was already uploaded to Calibre-Web (%2) and hasn't been matched back yet.\n\nIf Calibre-Web did import it -- under a different title or author than the filename -- sending it again makes a duplicate. Worth a look in Calibre-Web first.\n\nSend it again anyway?"),
                    fname, pu.at and os.date("%b %d", pu.at) or _("earlier")),
                ok_text = _("Send again"),
                ok_callback = function()
                    local t = loadPendingUploads(); t[file] = nil; savePendingUploads(t)
                    local Trapper = require("ui/trapper")
                    Trapper:wrap(function() self:sendBookToCwa(file, true) end)
                end,
            })
            return
        end
    end
    local cwa_url, cwa_username, cwa_password, socks5_proxy =
        self.cwa_url, self.cwa_username, self.cwa_password, self.socks5_proxy
    local download_dir = self:libraryDir()

    local completed, report, replaced_paths = runSyncWithProgress(
        _("Sending to Calibre-Web..."), file:match("([^/]+)$") or file,
        { cwa_url, cwa_username, cwa_password, socks5_proxy, download_dir, file })

    if not completed then return end
    logSyncReport("send to CWA", report, nil)

    if type(replaced_paths) == "table" and #replaced_paths > 0 then
        for i = 1, #replaced_paths do
            invalidateBookInfoCache(replaced_paths[i])
        end
        local FileManager = require("apps/filemanager/filemanager")
        if FileManager.instance then
            pcall(function() FileManager.instance:onRefresh() end)
        end
        UIManager:setDirty("all", "full")
    end

    local TextViewer = require("ui/widget/textviewer")
    UIManager:show(TextViewer:new{
        title = _("Send to Calibre-Web"),
        text = (type(report) == "table" and #report > 0)
            and table.concat(report, "\n") or _("Nothing to report."),
        justified = false,
    })
end

-- Per-file entry point for the long-press "Suggest match" button. Runs the
-- same CWA search doSyncLibrary would have run for this filename, then hands
-- whatever it finds to the same suggest-and-confirm flow used by the batch
-- review -- so a one-off gets identical treatment, including the requirement
-- that you confirm before anything is written.
function Bookbridge:suggestMatchForFile(file)
    local Trapper = require("ui/trapper")
    local cwa_url, cwa_username, cwa_password, socks5_proxy =
        self.cwa_url, self.cwa_username, self.cwa_password, self.socks5_proxy
    local fname = file:match("([^/]+)%.[Ee][Pp][Uu][Bb]$") or file:match("([^/]+)$") or file

    local completed, candidates, failure = Trapper:dismissableRunInSubprocess(function()
        local seen, out = {}, {}
        local cleaned = stripTrailingParenGroups(fname)
        local before_sep, after_sep = cleaned:match("^(.-)%s+%-%s+(.+)$")
        local search_title
        if before_sep and before_sep:find(",") and after_sep and after_sep ~= "" then
            search_title = after_sep
        elseif before_sep and before_sep ~= "" then
            search_title = before_sep
        else
            search_title = cleaned
        end
        local query = search_title:match("^([^_%[%(]+)") or search_title
        local words = {}
        for w in query:gmatch("%S+") do words[#words + 1] = w end
        local queries = { query }
        for count = #words - 1, 1, -1 do
            queries[#queries + 1] = table.concat(words, " ", 1, count)
        end
        for _, q in ipairs(queries) do
            local body, code = doCwaRequest(cwa_url, cwa_username, cwa_password,
                "/opds/search/" .. socketurl.escape(q), socks5_proxy)
            -- Anything but a 200 ends the ladder: a shorter query can't fix a
            -- wrong password or a dead server. It used to carry on -- one
            -- failed CWA login per word of the filename (CWA locks after 3 a
            -- minute), or a 15-45 s timeout per word when unreachable -- and
            -- then report "no candidates", hiding the real reason.
            if code ~= 200 then return out, code or "unreachable" end
            if body and code == 200 then
                for _, e in ipairs(parseOpdsEntries(body)) do
                    if e.uuid and not seen[e.uuid] and #out < 10 then
                        seen[e.uuid] = true
                        out[#out + 1] = {
                            uuid = tostring(e.uuid),
                            title = tostring(e.title or ""),
                            author = e.author and tostring(e.author) or "",
                        }
                    end
                end
            end
            if #out > 0 then break end
        end
        return out
    end, _("Searching Calibre-Web for candidates..."))

    if not completed then return end
    if (type(candidates) ~= "table" or #candidates == 0) and failure then
        local text
        if failure == 401 or failure == 403 then
            text = T(_("Calibre-Web rejected the login (HTTP %1). Check the Calibre-Web username and password under Bookbridge settings > Connections."), tostring(failure))
        elseif failure == 429 then
            text = _("Calibre-Web is refusing requests after too many failed logins (HTTP 429). Wait a minute, check the Calibre-Web password under Bookbridge settings > Connections, then try again.")
        elseif failure == "unreachable" then
            text = _("Couldn't reach Calibre-Web -- check the Calibre-Web URL in Settings and your connection.")
        else
            text = T(_("Calibre-Web answered with an error (HTTP %1) -- try again later."), tostring(failure))
        end
        UIManager:show(InfoMessage:new{ text = text })
        return
    end
    if type(candidates) ~= "table" or #candidates == 0 then
        UIManager:show(InfoMessage:new{ text = _("Calibre-Web returned no candidates for this book.") })
        return
    end

    self:reviewUnmatched({ { path = file, fname = fname, candidates = candidates } }, 1)
end

-- Registers a book the user has explicitly confirmed, and pulls CWA's
-- current copy so the local file actually reflects what CWA holds -- the
-- same thing a normal first-time match does (see the note there on why a
-- match alone is not evidence the local copy is current).
--
-- Deliberately separate from the suggestion step: nothing in the AI path
-- writes anything until this is called, and this is only ever called from a
-- confirmation callback.
function Bookbridge:applyConfirmedMatch(path, uuid, title)
    local Trapper = require("ui/trapper")
    local cwa_url, cwa_username, cwa_password, socks5_proxy =
        self.cwa_url, self.cwa_username, self.cwa_password, self.socks5_proxy

    local completed, ok_result, refused_path = Trapper:dismissableRunInSubprocess(function()
        local registry = loadSyncRegistry()
        -- One CWA book maps to exactly one local file. If this uuid already
        -- tracks a DIFFERENT path, confirming here would silently reassign
        -- it and orphan that other file -- it would stop being checked for
        -- CWA-side changes, with nothing reported. The full-sync path
        -- already refuses this case ("matches already-tracked ... possible
        -- duplicate file, skipped"); this one used to overwrite it.
        local existing = registry[uuid]
        if type(existing) == "table" and existing.path and existing.path ~= path then
            return false, existing.path
        end
        local body, code = doCwaRequest(cwa_url, cwa_username, cwa_password,
            "/ajax/book/" .. uuid, socks5_proxy)
        local last_modified, epub_path
        if body and body ~= "" and code == 200 then
            local decode_ok, decoded = pcall(JSON.decode, body)
            local book = decode_ok and stripJsonNull(decoded)
            last_modified = book and book.last_modified
            epub_path = book and book.main_format and book.main_format.epub
        end
        if type(epub_path) == "string" and type(last_modified) == "string"
                and doCwaFileDownload(cwa_url, cwa_username, cwa_password, epub_path, socks5_proxy, path) then
            registry[uuid] = { path = path, title = title, last_modified = last_modified }
            saveSyncRegistry(registry)
            return true
        end
        return false
    end, _("Registering and downloading..."))

    if not completed then return false end
    if refused_path then
        UIManager:show(InfoMessage:new{
            text = T(_("That Calibre-Web book is already tracked for a different local file:\n%1\n\nNot changing it."),
                refused_path:match("([^/]+)$") or refused_path),
        })
        return false
    end
    if ok_result then
        invalidateBookInfoCache(path)
        local FileManager = require("apps/filemanager/filemanager")
        if FileManager.instance then
            pcall(function() FileManager.instance:onRefresh() end)
        end
        UIManager:setDirty("all", "full")
        return true
    end
    return false
end

-- Walks the unmatched list one book at a time, asking the relay for a
-- suggestion and presenting it for confirmation.
--
-- Nothing is written without an explicit "Yes" per book. The suggestion is
-- shown with the model's own reason and confidence so the decision is yours
-- on visible evidence, not on trust -- and "No" simply moves on, leaving the
-- book exactly as the sync left it.
function Bookbridge:reviewUnmatched(list, index)
    if type(list) ~= "table" or index > #list then
        UIManager:show(InfoMessage:new{ text = _("Review finished."), timeout = 2 })
        return
    end

    local item = list[index]
    local Trapper = require("ui/trapper")
    local relay_url, relay_token, socks5_proxy =
        self.ai_relay_url, self.ai_relay_token, self.socks5_proxy
    local fname, candidates = item.fname, item.candidates

    local completed, suggestion, err = Trapper:dismissableRunInSubprocess(function()
        return doAiSuggest(relay_url, relay_token, fname, candidates, socks5_proxy)
    end, T(_("Asking for a suggestion (%1 of %2)..."), index, #list))

    if not completed then return end

    local self_ref = self

    local function nextBook()
        Trapper:wrap(function() self_ref:reviewUnmatched(list, index + 1) end)
    end

    if not suggestion then
        -- No suggestion is a normal outcome, not an error: the model is told
        -- to prefer "none" when unsure, and that is the safe answer.
        local ConfirmBox = require("ui/widget/confirmbox")
        UIManager:show(ConfirmBox:new{
            text = T(_("%1\n\nNo confident match: %2"), fname, tostring(err or _("none"))),
            ok_text = index < #list and _("Next") or _("Done"),
            ok_callback = nextBook,
            cancel_text = _("Stop"),
        })
        return
    end

    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = T(_("%1\n\nSuggested match:\n%2%3\n\nConfidence: %4\n%5\n\nRegister this as the same book and download Calibre-Web's copy?"),
            fname,
            suggestion.title or "?",
            (suggestion.author and suggestion.author ~= "") and ("\n" .. suggestion.author) or "",
            string.format("%.0f%%", (suggestion.confidence or 0) * 100),
            suggestion.reason or ""),
        ok_text = _("Yes"),
        -- Wrapped, like every other entry into a forking call. A ConfirmBox
        -- callback fires from the UI loop, NOT from the coroutine that showed
        -- the box -- that one has long since returned -- so
        -- applyConfirmedMatch's Trapper:dismissableRunInSubprocess had nothing
        -- to yield to and blocked the UI outright until it finished. Same
        -- defect the sync menu entry had, just with a freeze instead of a
        -- missing progress bar as the symptom.
        --
        -- reviewUnmatched is called directly rather than through nextBook()
        -- because we are already inside a wrap by then: nextBook exists for
        -- the callbacks below, which are still reached unwrapped from the UI
        -- loop and so have to open a coroutine of their own.
        ok_callback = function()
            Trapper:wrap(function()
                local applied = self_ref:applyConfirmedMatch(item.path, suggestion.uuid, suggestion.title)
                UIManager:show(InfoMessage:new{
                    text = applied and T(_("Registered \"%1\"."), suggestion.title or fname)
                        or _("Couldn't download Calibre-Web's copy -- left unregistered."),
                    timeout = 2,
                })
                self_ref:reviewUnmatched(list, index + 1)
            end)
        end,
        cancel_text = _("No"),
        cancel_callback = nextBook,
    })
end

-- Single-book counterpart to syncLibrary above -- see doRefreshOneBook's own
-- note on why this exists: checking one book against CWA shouldn't cost a
-- request per *other* tracked book too. Hooked up as a per-file long-press
-- button in registerFileDialogButtons below, so "refresh this book" is
-- reachable without opening the sync menu at all.
function Bookbridge:refreshBookMetadata(file)
    local Trapper = require("ui/trapper")
    local cwa_url, cwa_username, cwa_password, socks5_proxy =
        self.cwa_url, self.cwa_username, self.cwa_password, self.socks5_proxy

    local completed, status, title = Trapper:dismissableRunInSubprocess(function()
        return doRefreshOneBook(cwa_url, cwa_username, cwa_password, socks5_proxy, file)
    end, _("Checking Calibre-Web for changes..."))

    if not completed then return end

    local label = title or require("apps/filemanager/filemanagerutil").splitFileNameType(file)
    -- (and the series, which a file from the server doesn't carry: see
    -- applyServerMetadata)
    local series_added
    if status == "synced" or status == "unchanged" or status == "untracked" then
        series_added = self:serverMetadataFor(file, title)
    end

    if series_added and status ~= "synced" then
        UIManager:show(InfoMessage:new{ text = T(_("Added from Calibre-Web to \"%1\": %2"), label, series_added) })
    elseif status == "synced" then
        -- Same cache-invalidate-then-repaint pattern as syncLibrary above,
        -- just for the one file instead of a replaced_paths list.
        invalidateBookInfoCache(file)
        local FileManager = require("apps/filemanager/filemanager")
        if FileManager.instance then
            pcall(function() FileManager.instance:onRefresh() end)
        end
        UIManager:setDirty("all", "full")
        UIManager:show(InfoMessage:new{ text = T(_("Updated \"%1\" from Calibre-Web."), label) })
    elseif status == "unchanged" then
        UIManager:show(InfoMessage:new{ text = T(_("No changes in Calibre-Web for \"%1\"."), label) })
    elseif status == "failed" then
        UIManager:show(InfoMessage:new{ text = T(_("\"%1\" changed in Calibre-Web but the re-download failed."), label) })
    elseif status == "gone" then
        UIManager:show(InfoMessage:new{ text = T(_("\"%1\" is no longer found in Calibre-Web under its tracked ID -- run a full sync to re-link it."), label) })
    elseif status == "untracked" then
        UIManager:show(InfoMessage:new{ text = T(_("\"%1\" isn't tracked yet -- run a full library sync once to register it, then Refresh works for it here."), label) })
    else
        UIManager:show(InfoMessage:new{ text = _("Couldn't reach Calibre-Web to check.") })
    end
end

-- Calibre-Web's entry for a book on this device, found by its title (and
-- author when the book has one), and its series and summary applied to the
-- book. -> what was added ("Series #n" or "summary") | nil
function Bookbridge:serverMetadataFor(file, title)
    if not self.cwa_url or self.cwa_url == "" then return nil end
    local DocSettings = require("docsettings")
    local cf = DocSettings:findCustomMetadataFile(file)
    local custom = cf and DocSettings.openSettingsFile(cf):readSetting("custom_props") or {}
    if custom.series and custom.series ~= "" then return nil end   -- (already there)
    title = title or require("apps/filemanager/filemanagerutil").splitFileNameType(file)
    local body, code = self:cwaRequest("/opds/search/" .. socketurl.escape(title), false)
    if code ~= 200 or not body then return nil end
    local function norm(v) return (tostring(v or ""):lower():gsub("[%p%s]+", " "):gsub("^ ", ""):gsub(" $", "")) end
    local want = norm(title)
    for _unused, e in ipairs(parseOpdsEntries(body)) do
        if norm(e.title) == want and (e.series or e.description) then
            if self:applyServerMetadata(file, e) then
                return e.series and (e.series .. (e.series_index and (" #" .. tostring(e.series_index):gsub("%.0+$", "")) or "")) or _("summary")
            end
            return nil
        end
    end
    return nil
end

-- Mirrors syncLibrary's Trapper-subprocess wrapping above.

-- (for tests: the discovery step on its own, on any port)
Bookbridge._discoverServers = function(port) return doDiscoverServers(port) end

-- Connect to a book server: find it, show a code, wait for the approval on
-- the server's page, take every address and login it hands over.
-- (call it inside Trapper:wrap, like every other method that forks)
function Bookbridge:connectServer()
    local Trapper = require("ui/trapper")
    local completed, found, err = Trapper:dismissableRunInSubprocess(function()
        return doDiscoverServers(CONNECT_PORT)
    end, _("Looking for your book server on this network..."))
    if not completed then return end
    found = found or {}
    if #found == 0 then
        -- not on the same network (or a server too old to answer): ask
        return self:connectServerByAddress(err)
    end
    -- (one tap even with one server found: the other button is how a
    -- reader gets the server's Tailscale address, for away from home)
    local ButtonDialog = require("ui/widget/buttondialog")
    local dlg
    local buttons = {}
    for _, f in ipairs(found) do
        buttons[#buttons + 1] = { { text = f.name .. "  (" .. f.host .. ")", callback = function()
            UIManager:close(dlg)
            if not f.connect then
                UIManager:show(InfoMessage:new{ text = T(_("%1 can't connect readers yet: it has no server password. Run its install command again (it keeps everything) to set one."), f.name) })
                return
            end
            Trapper:wrap(function() self:connectServerAt(f.host, f.port, f.name) end)
        end } }
    end
    buttons[#buttons + 1] = { { text = _("Type an address instead"), callback = function()
        UIManager:close(dlg)
        self:connectServerByAddress(_("Away from home over Tailscale? Use the server's Tailscale address (it starts with 100.)."))
    end } }
    dlg = ButtonDialog:new{
        title = #found == 1 and _("Found your book server") or _("Which book server?"),
        buttons = buttons,
    }
    UIManager:show(dlg)
end

-- No server found nearby: type its address (a Tailscale address works too).
function Bookbridge:connectServerByAddress(why)
    local InputDialog = require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new{
        title = _("Your book server's address"),
        description = (why and (why .. "\n\n") or (_("No book server answered on this network.") .. "\n\n"))
            .. _("Type its address instead, e.g. 192.168.1.20 or a Tailscale address. The server's install shows it."),
        input = "",
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Connect"), is_enter_default = true, callback = function()
                local addr = dialog:getInputText():gsub("%s", ""):gsub("^https?://", ""):gsub("/.*$", "")
                UIManager:close(dialog)
                if addr == "" then return end
                local host, port = addr:match("^([^:]+):(%d+)$")
                local Trapper = require("ui/trapper")
                Trapper:wrap(function() self:connectServerAt(host or addr, tonumber(port) or CONNECT_PORT, host or addr) end)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- The screen a reader shows while it waits for its code to be approved:
-- the code, large; a QR code that opens the approval page with the code
-- already filled in; the address for typing by hand. Tapping anywhere
-- cancels (Trapper hands it a dismiss_callback, as it does its own
-- TrapWidget).
local ConnectCodeWidget = require("ui/widget/container/inputcontainer"):extend{
    modal = true,
    code = nil,     -- "YJ8 7JD"
    url = nil,      -- the server's page
    qr_text = nil,  -- that page with the code filled in
    dismiss_callback = nil,
}

function ConnectCodeWidget:init()
    local Device = require("device")
    local Screen = Device.screen
    local TextWidget = require("ui/widget/textwidget")
    local VerticalGroup = require("ui/widget/verticalgroup")
    local VerticalSpan = require("ui/widget/verticalspan")
    local W, H = Screen:getWidth(), Screen:getHeight()
    local w = math.floor(W * 0.84)
    local function para(text, face)
        return TextBoxWidget:new{ text = text, face = face, width = w, alignment = "center" }
    end
    local function gap(n) return VerticalSpan:new{ width = Screen:scaleBySize(n) } end
    local side = math.floor(math.min(W, H) * 0.42)
    self[1] = require("ui/widget/container/centercontainer"):new{
        dimen = Screen:getSize(),
        FrameContainer:new{
            background = Blitbuffer.COLOR_WHITE,
            bordersize = Size.border.window,
            radius = 0,
            padding = Size.padding.large,
            VerticalGroup:new{
                align = "center",
                para(_("Connect this reader"), Font:getFace("tfont", 22)),
                gap(10),
                para(_("Point your phone's camera at the square. Or open the address below on a phone or computer and type in the code."), Font:getFace("x_smallinfofont")),
                gap(14),
                require("ui/widget/qrwidget"):new{ text = self.qr_text, width = side, height = side },
                gap(14),
                TextWidget:new{ text = self.code, face = Font:getFace("cfont", 40), bold = true },
                gap(6),
                para(self.url, Font:getFace("x_smallinfofont")),
                gap(14),
                para(_("Then type your server password there (the install printed it). Tap here to cancel."), Font:getFace("x_smallinfofont")),
            },
        },
    }
    if Device:isTouchDevice() then
        self.ges_events.TapClose = {
            require("ui/gesturerange"):new{ ges = "tap", range = Geom:new{ x = 0, y = 0, w = W, h = H } },
        }
    end
    if Device:hasKeys() then
        self.key_events.AnyKeyPressed = { { Device.input.group.Any } }
    end
end

function ConnectCodeWidget:onShow()
    -- (one full e-ink refresh: no ghost of the page underneath, and a clean
    -- QR code for the phone's camera)
    UIManager:setDirty(self, function() return "full", self[1][1].dimen end)
    return true
end

function ConnectCodeWidget:onCloseWidget()
    UIManager:setDirty(nil, function() return "ui", self[1][1].dimen end)
end

function ConnectCodeWidget:onTapClose()
    if self.dismiss_callback then self.dismiss_callback() end
    return true
end
ConnectCodeWidget.onAnyKeyPressed = ConnectCodeWidget.onTapClose

function Bookbridge:connectServerAt(host, port, name)
    self:autoTailscaleProxy(host)
    local proxy = self.socks5_proxy
    local Trapper = require("ui/trapper")
    local device = require("device").model or "Reader"
    local completed, hello, err = Trapper:dismissableRunInSubprocess(function()
        return doConnectHello(host, port, device, proxy)
    end, T(_("Contacting %1..."), name or host))
    if not completed then return end
    if not hello then
        UIManager:show(InfoMessage:new{ text = err or _("Couldn't connect.") })
        return
    end
    local code = hello.code:sub(1, 3) .. " " .. hello.code:sub(4)
    local url = "http://" .. host .. ":" .. port
    -- (in the log too, for whoever is helping: single use, ten minutes, and
    -- useless without the server password)
    logger.info("Bookbridge: connect code", hello.code, "waiting for approval at", url)
    local screen = ConnectCodeWidget:new{
        code = code, url = url,
        qr_text = url .. "/connect?code=" .. hello.code,
    }
    UIManager:show(screen)
    UIManager:forceRePaint()
    local waited, settings, werr = Trapper:dismissableRunInSubprocess(function()
        return doConnectWait(host, port, hello.token, proxy)
    end, screen)
    UIManager:close(screen)
    if not waited then return end
    if not settings then
        UIManager:show(InfoMessage:new{ text = werr or _("Couldn't connect.") })
        return
    end
    self:applyClaimSettings(settings, T(_("Connected to %1."), hello.name or name or host))
end

-- Writes what a server handed over (an approved connect, or a wizard code):
-- only the keys it carries; anything else already set stays.
function Bookbridge:applyClaimSettings(settings, done_msg)
    local fields = { "server_url", "username", "password", "cwa_url", "cwa_username", "cwa_password",
                     "annas_url", "ai_relay_url", "ai_relay_token", "pairing_relay_url" }
    local applied = 0
    for _, k in ipairs(fields) do
        if type(settings[k]) == "string" and settings[k] ~= "" then
            self[k] = settings[k]
            applied = applied + 1
        end
    end
    if applied == 0 then
        UIManager:show(InfoMessage:new{ text = _("The server sent nothing to import.") })
        return false
    end
    if type(settings.annas_url) == "string" and settings.annas_url ~= "" then
        -- Anna's Archive now goes through the server's helper: the
        -- reader's own session is for the direct path and is dropped
        self.annas_session = nil
        if self.annas_download_key and self.annas_download_key ~= "" then
            done_msg = (done_msg or "") .. "\n" .. _("Anna's Archive searches now go through the server's helper.")
        end
    end
    self:saveAllSettings()
    self.session_cookie = nil     -- (a new login: sign in afresh)
    debugLog("[setup] imported " .. applied .. " setting(s) from the server")
    if done_msg then UIManager:show(InfoMessage:new{ text = done_msg, timeout = 3 }) end
    self._status_checks = nil
    self:showStatus()
    return true
end



function Bookbridge:checkForUpdate()
    local Trapper = require("ui/trapper")
    local update_url, socks5_proxy = self.update_url, self.socks5_proxy
    local completed, info, code, err = Trapper:dismissableRunInSubprocess(function()
        return doCheckForUpdate(update_url, socks5_proxy)
    end, _("Checking for updates..."))

    if not completed then return end
    if not info then
        UIManager:show(InfoMessage:new{ text = err or T(_("Couldn't check for updates (HTTP %1)."), tostring(code)) })
        return
    end

    local ConfirmBox = require("ui/widget/confirmbox")

    -- Self-hosted manifest: content decides, not the version number. While
    -- the repo is private every build carries the same PLUGIN_VERSION, so a
    -- version comparison would say "up to date" for a file that changed
    -- minutes ago -- which is exactly the case this whole path exists for.
    if info.manifest then
        -- Phrased per case rather than by pasting a version and a build id
        -- together: "A different build of v0.3.0 build 8b58ef5 is
        -- available (you have v0.3.0)" says the version twice and reads
        -- like two different things are on offer.
        local build = info.build and tostring(info.build) or nil

        -- Nothing differs by checksum. That's a real "up to date" only when
        -- the checksums could actually be computed; if they couldn't, fall
        -- back to the version number, which is the only signal left.
        if #info.changed == 0
                and not (info.unverifiable and isNewerVersion(info.version, PLUGIN_VERSION)) then
            local text
            if info.newer_here then
                text = T(_("You have v%1, newer than the latest release (v%2)."), PLUGIN_VERSION, info.version)
            elseif info.unverifiable then
                text = T(_("No newer version offered (v%1). This device couldn't checksum its own files, so a same-version rebuild can't be detected."), info.version)
            elseif build then
                text = T(_("You're up to date (v%1, build %2)."), info.version, build)
            else
                text = T(_("You're up to date (v%1)."), info.version)
            end
            UIManager:show(InfoMessage:new{ text = text })
            return
        end

        local msg
        if isNewerVersion(info.version, PLUGIN_VERSION) then
            msg = build
                and T(_("v%1 (build %2) is available -- you have v%3."), info.version, build, PLUGIN_VERSION)
                or T(_("v%1 is available -- you have v%2."), info.version, PLUGIN_VERSION)
        else
            msg = build
                and T(_("A different build of v%1 is available (build %2)."), info.version, build)
                or T(_("A different build of v%1 is available."), info.version)
        end
        if #info.changed > 0 then
            msg = msg .. "\n\n" .. T(_("Changed: %1"), table.concat(info.changed, ", "))
        end
        msg = msg .. "\n\n" .. T(_("From %1"), info.base)
        UIManager:show(ConfirmBox:new{
            text = msg,
            ok_text = _("Install"),
            ok_callback = function()
                local Trapper2 = require("ui/trapper")
                Trapper2:wrap(function() self:applyUpdate(info) end)
            end,
        })
        return
    end

    local remote_version = info.tag_name
    if not isNewerVersion(remote_version, PLUGIN_VERSION) then
        UIManager:show(InfoMessage:new{ text = T(_("You're up to date (v%1)."), PLUGIN_VERSION) })
        return
    end

    local notes = truncate((info.body or ""):gsub("\r\n", "\n"), 500)
    local msg = T(_("%1 is available (you have v%2).\n\n%3"), tostring(info.name or remote_version), PLUGIN_VERSION, notes)
    UIManager:show(ConfirmBox:new{
        text = msg,
        ok_text = _("Update"),
        ok_callback = function()
            local Trapper2 = require("ui/trapper")
            Trapper2:wrap(function() self:applyUpdate(remote_version) end)
        end,
    })
end

-- opts.auto: an unattended install (autoCheckForUpdate) -- no progress
-- dialog, failures go to the debug log instead of a popup, and the restart
-- offer says the update happened by itself.
function Bookbridge:applyUpdate(target, opts)
    opts = opts or {}
    local Trapper = require("ui/trapper")
    local socks5_proxy = self.socks5_proxy
    local completed, ok, err = Trapper:dismissableRunInSubprocess(function()
        return doApplyUpdate(target, socks5_proxy)
    end, not opts.auto and _("Downloading update...") or nil)

    if not completed then return end
    if not ok then
        if opts.auto then
            debugLog("[update] auto: install failed: " .. tostring(err or "?"))
        else
            UIManager:show(InfoMessage:new{ text = err or _("Update failed.") })
        end
        return false
    end
    -- (a release tag from the no-manifest GitHub path is a plain string,
    -- "v0.9.8": indexing it gave nil, and the restart offer said "vnil")
    local label = type(target) == "table"
        and ("v" .. tostring(target.version) .. (target.build and (" build " .. target.build) or ""))
        or tostring(target)
    if opts.auto then debugLog("[update] auto: installed " .. label) end
    -- Offer the restart right here: UIManager:restartKOReader() exits with
    -- code 85, which koreader.sh treats as "start again" on every platform.
    -- A clean quit, so settings and the reading position are saved first.
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = opts.auto
            and T(_("Bookbridge updated itself to %1. The new version takes effect when KOReader restarts.\n\nRestart now?"), label)
            or T(_("Updated to %1. The new version takes effect when KOReader restarts.\n\nRestart now?"), label),
        ok_text = _("Restart now"),
        cancel_text = _("Later"),
        ok_callback = function() UIManager:restartKOReader() end,
    })
    return true
end

-- ===== companions: Bookbridge methods =====
-- What a companion is up to on this device.
function Bookbridge:companionState(id)
    local def = CO.DEF[id]
    local dir = CO.folder(id)
    local installed = lfs.attributes(dir, "mode") == "directory"
    local disabled = G_reader_settings and G_reader_settings:readSetting("plugins_disabled")
    disabled = type(disabled) == "table" and disabled[id] == true
    return {
        def = def,
        installed = installed,
        version = installed and CO.installedVersion(id) or nil,
        disabled = disabled,
        loaded = self.ui ~= nil and self.ui[id] ~= nil,
        record = self.companions and self.companions[id] or nil,
        has_prev = lfs.attributes(dir .. ".prev", "mode") == "directory",
        -- a development checkout linked in: never replaced from GitHub
        linked = CO.isLink(dir),
    }
end

-- Installed or updated from its GitHub release, verified. Call inside
-- Trapper:wrap. opts.auto: quiet, no restart prompt (the caller batches
-- one); opts.force: reinstall the latest even when up to date.
-- -> "installed" | "updated" | "current" | nil
function Bookbridge:installCompanion(id, opts)
    opts = opts or {}
    local def = CO.DEF[id]
    local state = self:companionState(id)
    if state.linked then
        if not opts.auto then
            UIManager:show(InfoMessage:new{ text = T(_("%1's folder is a link (a development copy?), so Bookbridge leaves it alone."), def.label) })
        end
        return nil
    end
    -- one at a time: a manual install while the automatic check is on the
    -- same companion would race over the same .new folder
    if self._companion_busy then
        if not opts.auto then
            UIManager:show(InfoMessage:new{ text = T(_("%1 is already being installed -- give it a moment."), CO.DEF[self._companion_busy].label), timeout = 3 })
        end
        return nil
    end
    self._companion_busy = id
    local what
    local ok_run, run_err = pcall(function() what = self:installCompanionNow(id, opts, state) end)
    self._companion_busy = nil
    if not ok_run then error(run_err, 0) end
    return what
end

function Bookbridge:installCompanionNow(id, opts, state)
    local def = CO.DEF[id]
    local Trapper = require("ui/trapper")
    local completed, info, err = Trapper:dismissableRunInSubprocess(function()
        return CO.latest(id)
    end, not opts.auto and T(_("Looking up %1's latest release..."), def.label) or nil)
    if not completed then return nil end
    if not info then
        if opts.auto then debugLog("[companion] " .. id .. ": " .. tostring(err))
        else UIManager:show(InfoMessage:new{ text = err or T(_("Couldn't look up %1."), def.label) }) end
        return nil
    end
    if state.installed and state.version and not opts.force and not isNewerVersion(info.version, state.version) then
        if not opts.auto then
            UIManager:show(InfoMessage:new{ text = T(_("%1 is up to date (v%2)."), def.label, state.version), timeout = 3 })
        end
        return "current"
    end
    local mb = string.format("%.1f", info.size / 1048576)
    local done, ok, ierr = Trapper:dismissableRunInSubprocess(function()
        return CO.install(id, info)
    end, not opts.auto and T(_("Installing %1 v%2 (%3 MB)... tap to cancel"), def.label, info.version, mb) or nil)
    if not done then
        CO.rmrf(CO.folder(id) .. ".new")   -- (cancelled mid-download: nothing half-made stays)
        return nil
    end
    if not ok then
        if opts.auto then debugLog("[companion] " .. id .. ": install failed: " .. tostring(ierr))
        else UIManager:show(InfoMessage:new{ text = ierr or T(_("Couldn't install %1."), def.label) }) end
        return nil
    end
    local swapped, serr = CO.swapIn(id)
    if not swapped then
        if opts.auto then debugLog("[companion] " .. id .. ": " .. tostring(serr))
        else UIManager:show(InfoMessage:new{ text = serr }) end
        return nil
    end
    self.companions = self.companions or {}
    self.companions[id] = ierr   -- (the record CO.install returns as its 2nd value)
    self:saveAllSettings()
    -- a plugin the user once disabled is wanted again if they install it here
    if state.disabled and G_reader_settings then
        local disabled = G_reader_settings:readSetting("plugins_disabled") or {}
        disabled[id] = nil
        G_reader_settings:saveSetting("plugins_disabled", disabled)
    end
    local what = state.installed and "updated" or "installed"
    if id == "readest" and what == "installed" then
        -- (after the restart: straight on to signing in, Bookbridge:readestOnboard)
        self.readest_welcome_pending = true
        self:saveAllSettings()
    end
    debugLog("[companion] " .. what .. " " .. id .. " v" .. tostring(info.version))
    if not opts.auto then
        self:askCompanionRestart({ { def = def, version = info.version, what = what } })
    end
    return what
end

-- Companions ride along with Bookbridge's own automatic updates: same
-- setting, same cadence, same single restart question. Only ones already
-- installed here are updated; nothing is installed unasked.
function Bookbridge:autoUpdateCompanions()
    local changes = {}
    for _unused, id in ipairs(CO.ORDER) do
        local state = self:companionState(id)
        if state.installed and not state.disabled then
            local what = self:installCompanion(id, { auto = true })
            if what == "updated" or what == "installed" then
                changes[#changes + 1] = { def = state.def, version = self:companionState(id).version or "?", what = what }
            end
        end
    end
    if #changes > 0 then self:askCompanionRestart(changes) end
end

function Bookbridge:askCompanionRestart(changes)
    local ConfirmBox = require("ui/widget/confirmbox")
    local lines = {}
    for _unused, c in ipairs(changes) do
        lines[#lines + 1] = T(c.what == "updated" and _("%1 updated to v%2")
            or (c.what == "restored" and _("%1 v%2 is back") or _("%1 v%2 installed")), c.def.label, c.version)
    end
    UIManager:show(ConfirmBox:new{
        text = table.concat(lines, "\n") .. "\n\n" .. _("It takes effect when KOReader restarts.\n\nRestart now?"),
        ok_text = _("Restart now"),
        cancel_text = _("Later"),
        ok_callback = function() UIManager:restartKOReader() end,
    })
end

function Bookbridge:enableCompanion(id)
    if not G_reader_settings then return end
    local disabled = G_reader_settings:readSetting("plugins_disabled") or {}
    disabled[id] = nil
    G_reader_settings:saveSetting("plugins_disabled", disabled)
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = T(_("%1 is enabled again. It loads when KOReader restarts.\n\nRestart now?"), CO.DEF[id].label),
        ok_text = _("Restart now"), cancel_text = _("Later"),
        ok_callback = function() UIManager:restartKOReader() end,
    })
end

-- The companions' own entries leave KOReader's menu; their menus live under
-- Bookbridge's instead (companionItems). Called a tick after init, when
-- the other plugin instances exist (KOReader creates them in path order,
-- Bookbridge first), and KOReader builds its menu lazily on first open, so
-- this is in time.
function Bookbridge:tuckCompanions()
    if not self.ui then return end
    for id, def in pairs(CO.DEF) do
        local inst = self.ui[id]
        if def.tuck ~= false and type(inst) == "table" and type(inst.addToMainMenu) == "function" and not inst._bb_menu then
            inst._bb_menu = inst.addToMainMenu
            local bb = self
            inst.addToMainMenu = function(c, menu_items)
                if bb.companions_in_ko_menu then return c._bb_menu(c, menu_items) end
            end
        end
    end
end

-- A companion's whole menu (its own items, untouched), or what to do when
-- it isn't here yet. Built when the Bookbridge menu is opened.
function Bookbridge:companionItems(id)
    local def = CO.DEF[id]
    local state = self:companionState(id)
    local items = {}
    local function install_item(text)
        return { text = text, keep_menu_open = true, callback = function()
            local Trapper = require("ui/trapper")
            Trapper:wrap(function() self:installCompanion(id) end)
        end }
    end
    if state.loaded then
        local inst = self.ui[id]
        local collected = {}
        local ok, err = pcall(inst._bb_menu or inst.addToMainMenu, inst, collected)
        local m = ok and collected[def.menu_key]
        local sub = m and (m.sub_item_table or (m.sub_item_table_func and m.sub_item_table_func()))
        if type(sub) == "table" then
            for _unused, it in ipairs(sub) do items[#items + 1] = it end
        else
            debugLog("[companion] " .. id .. " menu: " .. tostring(err))
        end
        items[#items + 1] = { text = T(_("About: %1"), def.credit), separator = true, keep_menu_open = true,
            callback = function()
                UIManager:show(InfoMessage:new{ text = T(_("%1 -- %2.\n\nInstalled v%3. Bookbridge installs and updates it from github.com/%4 and shows it here; the code is theirs."),
                    def.label, def.what, state.version or "?", def.repo) })
            end }
        items[#items + 1] = install_item(_("Check for a newer version"))
        if id == "readest" then
            -- Bookbridge's additions: keeping your devices in step (SYNC)
            items[#items + 1] = { text = _("Sync now with my other devices"), keep_menu_open = true,
                callback = function() self:syncNow("manual", true) end }
            local function pick(mode, label)
                return { text = label, radio = true, keep_menu_open = true,
                    checked_func = function() return self.readest_library_upload == mode end,
                    callback = function()
                        self.readest_library_upload = mode
                        self.readest_upload = mode ~= "off"
                        self:saveAllSettings()
                    end }
            end
            items[#items + 1] = { text_func = function()
                    local which = ({ all = _("every book"), opened = _("books I open"), off = _("off") })[self.readest_library_upload] or "?"
                    return T(_("Put my books in Readest's cloud: %1"), which)
                end,
                help_text = _("Every book: anything in your library folder goes up on Wi-Fi, a few at a time, so your other devices can have it. Books I open: after a few pages. Readest's free plan holds 500 MB; when it's full, books stay on this device and it tries again a day later."),
                sub_item_table = {
                    pick("all", _("Every book in my library folder")),
                    pick("opened", _("Only books I open")),
                    pick("off", _("Off")),
                } }
            items[#items + 1] = { text = _("Get books I'm reading on another device"),
                help_text = _("A book you're partway through on another device (opened in the last month) is downloaded to this one's library folder on Wi-Fi. Everything else stays in Readest's cloud: Cloud library shows it."),
                checked_func = function() return self.readest_download ~= "off" end, keep_menu_open = true,
                callback = function()
                    self.readest_download = self.readest_download == "off" and "reading" or "off"
                    self:saveAllSettings()
                end }
            items[#items + 1] = { text = _("Cloud library (every book in Readest)"),
                callback = function() UIManager:broadcastEvent(require("ui/event"):new("ReadestOpenLibrary")) end }
        end
    elseif state.installed and state.disabled then
        items[#items + 1] = { text = T(_("%1 is installed but disabled"), def.label), enabled = false }
        items[#items + 1] = { text = _("Enable it"), callback = function() self:enableCompanion(id) end }
    elseif state.installed then
        items[#items + 1] = { text = T(_("%1 v%2 is installed -- restart KOReader to use it"), def.label, state.version or "?"),
            callback = function() UIManager:restartKOReader() end }
    else
        items[#items + 1] = { text = T(_("Not installed yet: %1"), def.what), enabled = false }
        items[#items + 1] = install_item(T(_("Install %1 (%2)"), def.label, def.credit))
    end
    if state.has_prev and not state.linked then
        -- (the folder an update replaced is kept until the next one)
        items[#items + 1] = { text = _("Go back to the previous version"), keep_menu_open = true, callback = function()
            local ConfirmBox = require("ui/widget/confirmbox")
            UIManager:show(ConfirmBox:new{
                text = T(_("Put %1's previous version back? The current one is removed."), def.label),
                ok_text = _("Go back"), cancel_text = _("Cancel"),
                ok_callback = function()
                    local ok, err = CO.rollback(id)
                    if not ok then
                        UIManager:show(InfoMessage:new{ text = err })
                        return
                    end
                    if self.companions then self.companions[id] = nil end
                    self:saveAllSettings()
                    self:askCompanionRestart({ { def = def, version = CO.installedVersion(id) or "?", what = "restored" } })
                end,
            })
        end }
    end
    return items
end

-- (declared here, above everything that reads it: a top-level local is
-- only in scope below its line)
-- ===== Status & setup =====
-- One screen for the whole plugin: every part Bookbridge connects to, what
-- state it is in, and what tapping it does to fix that. Opening it is instant
-- and offline -- it only reads settings and local state. The network checks
-- (logins, token) run only from "Check connections now", once each, so this
-- screen never re-sends a refused password in the background.
local STATUS_CHECK_MAX_AGE = 10 * 60

-- The two book sources as one state each, for a home screen (the Reading
-- Ledger) that wants to show and set them up without opening Bookbridge.
-- -> { installed, disabled, loaded, signed_in, label }
function Bookbridge:zlibraryState()
    local st = self:companionState("zlibrary")
    local signed_in = false
    if st.loaded then
        local Config = CO.module("zlibrary.config")
        local ok, has = pcall(function() return Config and Config.hasCredentials and Config.hasCredentials() end)
        signed_in = ok and has == true
    end
    local label
    if not st.installed then label = _("Not installed")
    elseif st.disabled then label = _("Disabled")
    elseif not st.loaded then label = _("Restart needed")
    elseif signed_in then label = _("Signed in")
    else label = _("Not signed in") end
    return { installed = st.installed, disabled = st.disabled, loaded = st.loaded, signed_in = signed_in, label = label }
end

-- One tap does whatever Z-Library needs next: install its plugin, restart,
-- enable it, or open its own sign-in dialog (the plugin's credentials
-- broker, so there is never a second dialog of ours). on_done(signed_in)
-- is called after the dialog, when there was one.
function Bookbridge:zlibrarySignIn(on_done)
    local st = self:companionState("zlibrary")
    if not st.installed then
        local Trapper = require("ui/trapper")
        Trapper:wrap(function() self:installCompanion("zlibrary") end)
        return
    end
    if st.disabled then return self:enableCompanion("zlibrary") end
    if not st.loaded then return self:askCompanionRestart({ { def = CO.DEF.zlibrary, version = st.version or "?", what = "installed" } }) end
    local inst = self.ui and self.ui.zlibrary
    if type(inst) == "table" and type(inst._promptForCredentials) == "function" then
        local ok, err = pcall(function()
            inst:_promptForCredentials(function(did_save, did_verify)
                if did_save and not did_verify and type(inst.login) == "function" then
                    pcall(function() inst:login(function() if on_done then on_done(self:zlibraryState().signed_in) end end, { no_prompt = true }) end)
                    return
                end
                if on_done then on_done(self:zlibraryState().signed_in) end
            end)
        end)
        if ok then return end
        debugLog("[companion] zlibrary sign-in dialog: " .. tostring(err))
    end
    -- (a Z-Library plugin without the broker: its whole menu instead)
    self:showCompanionMenu("zlibrary")
end

-- -> { set, state = "ok"|"token"|"mirror"|"challenge"|"down"|nil, label }
function Bookbridge:annasState()
    local set = (self.annas_download_key ~= nil and self.annas_download_key ~= "") or (self.annas_url ~= nil and self.annas_url ~= "")
    local checks = self._status_checks
    if checks and os.time() - (checks.at or 0) > STATUS_CHECK_MAX_AGE then checks = nil end
    local state = checks and checks.annas and checks.annas.state or nil
    local label
    if not set then label = _("No key")
    elseif state == "ok" then label = _("Key works")
    elseif state == "token" then label = _("Key refused")
    elseif state == "mirror" or state == "down" then label = _("Can't reach")
    elseif state == "challenge" then label = _("Bot check -- retry")
    else label = _("Key set") end
    return { set = set, state = state, label = label }
end

-- One line per companion for the status screen.
function Bookbridge:companionStatusRows(add)
    for _unused, id in ipairs({ "zlibrary" }) do   -- (Readest's row is with the sync ones)
        local def = CO.DEF[id]
        local state = self:companionState(id)
        local label, action
        if state.loaded then
            label = "v" .. tostring(state.version or "?")
            action = function() self:showCompanionMenu(id) end
        elseif state.installed and state.disabled then
            label = _("Disabled"); action = function() self:enableCompanion(id) end
        elseif state.installed then
            label = _("Restart needed"); action = function() UIManager:restartKOReader() end
        else
            label = _("Not installed")
            action = function()
                local Trapper = require("ui/trapper")
                Trapper:wrap(function() self:installCompanion(id) end)
            end
        end
        add({ text = T(_("%1 -- book source"), def.label),
              mandatory = label, action = action })
    end
end

function Bookbridge:showCompanionMenu(id)
    local Device = require("device")
    local CenterContainer = require("ui/widget/container/centercontainer")
    local TouchMenu = require("ui/widget/touchmenu")
    local container = CenterContainer:new{ ignore = "height", dimen = Device.screen:getSize() }
    local menu = TouchMenu:new{
        width = Device.screen:getWidth(),
        tab_item_table = { { text = CO.DEF[id].label, icon = "appbar.menu", sub_item_table = self:companionItems(id) } },
        show_parent = container,
    }
    menu.close_callback = function() UIManager:close(container) end
    container[1] = menu
    UIManager:show(container)
end
-- ===== companions end =====

-- ===== automatic updates =====
-- Shared across plugin instances (FileManager and Reader each get one) so
-- two instances can't double-check, and persisted so a reboot doesn't reset
-- the six-hour clock.

local auto_update_state = { last = nil, running = false, not_before = nil }
local AUTO_UPDATE_INTERVAL = 6 * 3600
local AUTO_UPDATE_RETRY = 10 * 60   -- after a check that couldn't reach the server

-- Quiet check-and-install from the self-hosted update source. Called with a
-- reason ("wake", "network", "startup") from the hooks below; safe to call
-- often -- the interval and the running flag make it a no-op almost always.
-- True when an automatic check could do anything at all: the switch is on.
-- With a self-hosted "Update source" that's where it looks; without one (a
-- new install) it follows this plugin's published GitHub releases, so only
-- versions deliberately released reach other people's devices.
-- Never in a source checkout (a plugin folder linked from a git clone, as on
-- a development desktop): an install would overwrite the working copy with
-- the released build -- test runs with no Update source did exactly that.
function Bookbridge:autoUpdateWanted()
    if not self.auto_update then return false end
    if self.path and lfs.attributes(self.path .. "/../.git") then return false end
    return true
end

function Bookbridge:autoCheckForUpdate(reason)
    reason = reason or "?"
    if not self:autoUpdateWanted() then return end
    if auto_update_state.running then return end
    local now = os.time()
    -- Only a check that actually reached the server starts the six-hour
    -- clock. A wake without Wi-Fi (or before Tailscale is back) fails fast
    -- and just holds off for ten minutes, so the next wake or network
    -- event inside the window gets another try instead of waiting hours.
    local last = auto_update_state.last or tonumber(self.last_auto_update_check) or 0
    -- A saved time in the FUTURE means the clock was ahead when it was
    -- recorded (no RTC sync yet after a battery drain, a bad NTP answer) and
    -- has since been corrected. now - last is then negative, so this would
    -- have skipped every check until real time caught up -- months, if the
    -- clock had been far off -- silently turning automatic updates off. Same
    -- for a retry wait: it is never legitimately longer than AUTO_UPDATE_RETRY.
    if last > now then
        debugLog("[update] auto: last check time is in the future (clock was ahead?); ignoring it")
        last = 0
        auto_update_state.last = nil
    end
    if auto_update_state.not_before and auto_update_state.not_before - now > AUTO_UPDATE_RETRY then
        auto_update_state.not_before = nil
    end
    if now - last < AUTO_UPDATE_INTERVAL then return end
    if auto_update_state.not_before and now < auto_update_state.not_before then return end
    auto_update_state.running = true
    debugLog("[update] auto (" .. reason .. "): checking " .. ((self.update_url and self.update_url ~= "") and self.update_url or "GitHub releases"))
    local Trapper = require("ui/trapper")
    Trapper:wrap(function()
        local update_url, socks5_proxy = self.update_url, self.socks5_proxy
        local completed, info, code, err = Trapper:dismissableRunInSubprocess(function()
            return doCheckForUpdate(update_url, socks5_proxy)
        end)  -- no widget: nothing on screen while it looks
        if not completed then auto_update_state.running = false; return end
        if not info then
            debugLog("[update] auto (" .. reason .. "): couldn't check: " .. tostring(err or code))
            auto_update_state.not_before = os.time() + AUTO_UPDATE_RETRY
            auto_update_state.running = false
            return
        end
        auto_update_state.last = now
        auto_update_state.not_before = nil
        self.last_auto_update_check = now
        self:saveAllSettings()
        if not info.manifest or #info.changed == 0 then
            debugLog("[update] auto (" .. reason .. "): up to date (build " .. tostring(info.build or info.version or "?") .. ")")
            self:autoUpdateCompanions()
            auto_update_state.running = false
            return
        end
        -- From GitHub, only a strictly newer version installs on its own: a
        -- copy of the same version whose files differ is a local or
        -- rebuilt one (a checkout, a release being prepared), and
        -- replacing it quietly with the published files would be a
        -- downgrade in all but the number. "Check for updates" still
        -- offers it. (A self-hosted source is followed build for build.)
        if not (update_url and update_url ~= "") and not isNewerVersion(info.version, PLUGIN_VERSION) then
            debugLog("[update] auto (" .. reason .. "): the latest release is v" .. tostring(info.version)
                .. ", not newer than this v" .. PLUGIN_VERSION .. " (files differ) -- not installed on its own")
            self:autoUpdateCompanions()
            auto_update_state.running = false
            return
        end
        debugLog("[update] auto (" .. reason .. "): build " .. tostring(info.build or "?")
            .. " available (" .. table.concat(info.changed, ", ") .. ") -- installing")
        self:applyUpdate(info, { auto = true })
        self:autoUpdateCompanions()
        auto_update_state.running = false
    end)
end

-- ===== device-to-device settings transfer (QR code / paste) =====

-- Shared by showSetupQrCode/importSettingsFromText -- both need the
-- relay URL first and do the same "ask once, save it, then continue"
-- dance if it isn't set yet.
function Bookbridge:promptPairingRelayUrl(on_success)
    local InputDialog = require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new{
        title = _("Pairing relay URL"),
        description = _("The pairing relay from the Bookbridge server (port 8086). Filled in by itself when you import settings from the server; only asked once."),
        input = "",
        input_hint = _("e.g. http://homeserver:8086"),
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("Continue"),
                    is_enter_default = true,
                    callback = function()
                        local url = dialog:getInputText()
                        UIManager:close(dialog)
                        if url and url:gsub("%s", "") ~= "" then
                            self.pairing_relay_url = url:gsub("/*$", "")
                            self:saveAllSettings(_("Saved."))
                            on_success()
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Bookbridge:showSetupQrCode()
    -- Over the Wi-Fi straight from this reader when it has an address;
    -- through the server's pairing relay when one is set (readers on
    -- different networks); a choice when both are possible.
    self:startClipboardReceiver()
    -- (up for two minutes of choosing; an offer made keeps it up longer, and
    -- a cancel or the relay lets it go when they're up)
    CLIP.grace = { expires = os.time() + 120 }
    self:stopReceiverWhenIdle()
    local ip = localAddress()
    local lan_ok = ip ~= nil and CLIP.server ~= nil
    local relay_ok = self.pairing_relay_url ~= nil and self.pairing_relay_url ~= ""
    if not lan_ok and not relay_ok then
        UIManager:show(InfoMessage:new{ text = _("Connect this reader to Wi-Fi first -- the other reader fetches the settings from it directly.") })
        return
    end
    local function confirm(via)
        local ConfirmBox = require("ui/widget/confirmbox")
        UIManager:show(ConfirmBox:new{
            text = _("This shows a code with everything another reader needs: your logins and keys (Shelfmark, Calibre-Web, Anna's Archive, Hardcover), your sources and the AI relay. It is encrypted, but anyone who photographs the screen while it's open could use it. It works once and expires in 5 minutes.\n\nOn the other reader: Bookbridge > Settings > Set up another device > Import settings from another reader (on a new reader: Start here > Copy another reader's settings), then scan this code with your phone and send it there with Type on your phone."),
            ok_text = _("Show it"),
            ok_callback = function()
                local Trapper = require("ui/trapper")
                Trapper:wrap(function() self:generateAndShowPairingQr(via) end)
            end,
        })
    end
    if lan_ok and relay_ok then
        local ButtonDialog = require("ui/widget/buttondialog")
        local dlg
        dlg = ButtonDialog:new{
            title = _("How does the other reader reach this one?"),
            buttons = {
                { { text = _("Same Wi-Fi: straight from this reader"), callback = function() UIManager:close(dlg); confirm("lan") end } },
                { { text = _("Another network: through the server's pairing relay"), callback = function() UIManager:close(dlg); confirm("relay") end } },
                { { text = _("Cancel"), callback = function() UIManager:close(dlg) end } },
            },
        }
        UIManager:show(dlg)
        return
    end
    confirm(lan_ok and "lan" or "relay")
end

-- via = "lan" (served by this reader's receiver) or "relay" (the server's
-- pairing relay). The key is only ever in the text shown on screen.
function Bookbridge:generateAndShowPairingQr(via)
    local tbl = PAIR.collect(self)
    local key, rand_err = randomBytes(32)
    if not key then
        UIManager:show(InfoMessage:new{ text = rand_err })
        return
    end
    local blob, seal_err = PAIR.seal(JSON.encode(tbl), key)
    if not blob then
        UIManager:show(InfoMessage:new{ text = seal_err })
        return
    end
    local blob_b64 = mime.b64(blob)
    local pairing_text
    if via == "relay" then
        local relay_url, socks5_proxy = self.pairing_relay_url, self.socks5_proxy
        local Trapper = require("ui/trapper")
        local completed, pair_code, code, err = Trapper:dismissableRunInSubprocess(function()
            return doPairingUpload(relay_url, blob_b64, socks5_proxy)
        end, _("Uploading encrypted settings..."))
        if not completed then return end
        if not pair_code then
            UIManager:show(InfoMessage:new{ text = err or T(_("Pairing relay error (HTTP %1)."), tostring(code)) })
            return
        end
        pairing_text = "bookbridge-pair:relay:" .. pair_code .. ":" .. PAIR.b64url(key)
    else
        -- (up again if the choosing took longer than its two minutes)
        self:startClipboardReceiver()
        local ip = localAddress()
        if not ip or not CLIP.server then
            self:stopReceiverWhenIdle()
            UIManager:show(InfoMessage:new{ text = _("Connect this reader to Wi-Fi first -- the other reader fetches the settings from it directly.") })
            return
        end
        local raw = randomBytes(4) or (tostring(os.time()) .. tostring(math.random())):sub(1, 4)
        local code = raw:gsub(".", function(c) return string.format("%02x", c:byte()) end)
        -- (a new offer replaces the old; nothing is written to disk)
        CLIP.pair = { code = code, blob_b64 = blob_b64, expires = os.time() + PAIR.TTL, tries = 0 }
        self:stopReceiverWhenIdle()
        pairing_text = "bookbridge-pair:" .. ip .. ":" .. CLIPBOARD_RECEIVER_PORT .. ":" .. code .. ":" .. PAIR.b64url(key)
    end
    debugLog("[pair] offer shown (" .. tostring(via) .. ")")

    -- the text itself under the QR code, for a reader that is typed on
    local Screen = require("device").screen
    UIManager:show(InfoMessage:new{
        text = T(_("Or type it on the other reader:\n\n%1"), pairing_text),
        timeout = PAIR.TTL,
    })
    UIManager:show(QRMessage:new{
        text = pairing_text,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        timeout = PAIR.TTL,
    })
end

function Bookbridge:importSettingsFromText()
    local InputDialog = require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new{
        title = _("Import settings from another reader"),
        description = _("Scan the other reader's code with your phone, then send it here with Type on your phone (or paste it)."),
        input = "",
        allow_newline = true,
        buttons = {
            self:phoneButtonRow(),
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("Import"),
                    is_enter_default = true,
                    callback = function()
                        local pairing_text = dialog:getInputText()
                        if not pairing_text or pairing_text:gsub("%s", "") == "" then
                            -- (left open: nothing to import yet)
                            UIManager:show(InfoMessage:new{ text = _("Paste or type the other reader's code first."), timeout = 3 })
                            return
                        end
                        UIManager:close(dialog)
                        local Trapper = require("ui/trapper")
                        Trapper:wrap(function() self:applyPairingText(pairing_text) end)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Bookbridge:applyPairingText(pairing_text)
    local p = PAIR.parse(pairing_text)
    if not p then
        UIManager:show(InfoMessage:new{ text = _("That doesn't look like a Bookbridge pairing code.") })
        return
    end
    -- the relay kinds need the relay's address; the Wi-Fi kind never asks
    if p.kind ~= "lan" and (not self.pairing_relay_url or self.pairing_relay_url == "") then
        self:promptPairingRelayUrl(function()
            local Trapper = require("ui/trapper")
            Trapper:wrap(function() self:applyPairingText(pairing_text) end)
        end)
        return
    end
    local base, socks5_proxy
    if p.kind == "lan" then
        base, socks5_proxy = "http://" .. p.host .. ":" .. tostring(p.port), nil
    else
        base, socks5_proxy = self.pairing_relay_url, self.socks5_proxy
    end
    local pair_code = p.code
    local Trapper = require("ui/trapper")
    local completed, ciphertext_b64, code, err = Trapper:dismissableRunInSubprocess(function()
        return doPairingDownload(base, pair_code, socks5_proxy)
    end, _("Fetching encrypted settings..."))

    if not completed then return end
    if not ciphertext_b64 then
        if p.kind == "lan" and not code then
            err = T(_("Couldn't reach the other reader at %1. Are both readers on the same Wi-Fi? Guest networks often keep devices apart."), p.host)
        end
        UIManager:show(InfoMessage:new{ text = err or T(_("Pairing relay error (HTTP %1)."), tostring(code)) })
        return
    end

    local blob = ciphertext_b64 and mime.unb64(ciphertext_b64)
    local plaintext, open_err
    if p.kind == "legacy" then
        local key_ok, key = pcall(mime.unb64, p.key_b64)
        if not key_ok or not key or not blob or #blob ~= #key then
            UIManager:show(InfoMessage:new{ text = _("Pairing data looked corrupted (bad encoding or length mismatch).") })
            return
        end
        plaintext, open_err = xorBytes(blob, key)
    else
        plaintext, open_err = PAIR.open(blob, p.key)
    end
    if not plaintext then
        UIManager:show(InfoMessage:new{ text = tostring(open_err) })
        return
    end
    local decode_ok, settings_tbl = pcall(JSON.decode, plaintext)
    if not decode_ok or type(settings_tbl) ~= "table" then
        UIManager:show(InfoMessage:new{ text = _("Decrypted data wasn't valid settings.") })
        return
    end
    settings_tbl = stripJsonNull(settings_tbl)
    if p.kind ~= "legacy" and settings_tbl.v ~= PAIR.VERSION then
        UIManager:show(InfoMessage:new{ text = _("The other reader's Bookbridge is newer than this one -- update this one first.") })
        return
    end

    local ConfirmBox = require("ui/widget/confirmbox")
    local function has(k) return (settings_tbl[k] ~= nil and settings_tbl[k] ~= "") and _("yes") or "--" end
    local text
    if p.kind == "legacy" then
        text = T(_("Import these settings?\n\nServer: %1\nCalibre-Web: %2\n\nThis overwrites your current Server settings and Calibre-Web settings on this device. Your download folder is left alone."),
            tostring(settings_tbl.server_url), tostring(settings_tbl.cwa_url))
    else
        -- (the sources by name, in the other reader's order; none saved
        -- there means it never changed the default)
        local names = {}
        for _unused, id in ipairs(type(settings_tbl.sources_order) == "table" and settings_tbl.sources_order or {}) do
            local def = type(SRC) == "table" and SRC.DEF and SRC.DEF[id]
            names[#names + 1] = def and def.label or tostring(id)
        end
        local srcs = #names > 0 and table.concat(names, ", ") or _("default order")
        text = T(_("Import these settings?\n\nShelfmark: %1\nCalibre-Web: %2\nAnna's Archive key: %3\nHardcover token: %4\nSources: %5"),
            settings_tbl.server_url and tostring(settings_tbl.server_url) or "--", settings_tbl.cwa_url and tostring(settings_tbl.cwa_url) or "--",
            has("annas_download_key"), has("hardcover_token"), srcs)
        text = text .. "\n\n" .. _("This replaces this reader's connection settings with the other reader's. Your download folder stays as it is; plugins the other reader has and this one lacks are offered next.")
    end
    UIManager:show(ConfirmBox:new{
        text = text,
        ok_text = _("Import"),
        ok_callback = function()
            if p.kind == "legacy" then
                self.server_url = settings_tbl.server_url or nil
                self.username = settings_tbl.username or nil
                self.password = settings_tbl.password or nil
                self.socks5_proxy = settings_tbl.socks5_proxy or nil
                self.cwa_url = settings_tbl.cwa_url or nil
                self.cwa_username = settings_tbl.cwa_username or nil
                self.cwa_password = settings_tbl.cwa_password or nil
                self:saveAllSettings(_("Settings imported."))
                return
            end
            local n = PAIR.apply(self, settings_tbl)
            -- A phone or desktop sender has no proxy, so the import just
            -- cleared this reader's: a Kindle that reaches these servers over
            -- Tailscale gets its own back now, not at the next "Check
            -- connections".
            pcall(function() self:autoTailscaleProxy() end)
            self:saveAllSettings(_("Settings imported."))
            debugLog("[pair] imported " .. n .. " field(s) over " .. p.kind)
            if not PAIR.offerCompanions(self, settings_tbl.wants) then self:showStatus() end
        end,
    })
end

-- Shelfmark itself has no record of where a delivered file ends up -- it
-- hands the file off to CWA's ingest folder and doesn't track it past
-- that point (confirmed against the request_routes.py/user_db.py schema:
-- no file-path or download-URL column exists on a request at all). So
-- "tap a delivered request to get the file" has to mean something
-- different in practice: search CWA's own OPDS catalog by title (the book
-- should already be imported there by the time a request shows
-- delivery_state "complete") and let you download straight from there.
-- caller_menu, when given, is closed here rather than by the caller before
-- invoking this -- see the identical note on doSearch's own caller_menu.
function Bookbridge:downloadFromCwa(title, caller_menu)
    if caller_menu then UIManager:close(caller_menu) end

    if not self.cwa_url or self.cwa_url == "" then
        UIManager:show(InfoMessage:new{
            text = _("Add a Calibre-Web URL under Shelfmark Settings to enable downloading from here."),
        })
        return
    end

    local body, code, err = self:cwaRequest("/opds/search/" .. socketurl.escape(title))
    if err then
        self:showServiceError(err)
        return
    end
    if code ~= 200 or not body then
        UIManager:show(InfoMessage:new{ text = T(_("Calibre-Web search failed (HTTP %1)"), tostring(code)) })
        return
    end

    local entries = parseOpdsEntries(body)
    if #entries == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No matching book found in Calibre-Web yet -- it may still be importing."),
            timeout = 3,
        })
        return
    end

    local item_table = {}
    for i, e in ipairs(entries) do
        item_table[i] = {
            text = truncate(e.title, 70) or e.title,
            mandatory = truncate(e.author or "", 30),
            entry = e,
        }
    end

    local results_menu
    results_menu = Menu:new{
        title = _("In your library -- tap to download"),
        item_table = item_table,
        multilines_forced = true,
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        onMenuSelect = function(_menu_self, item)
            local Trapper = require("ui/trapper")
            Trapper:wrap(function() self:saveCwaEntry(item.entry, results_menu) end)
        end,
    }
    UIManager:show(results_menu)
end

-- caller_menu, when given, is closed here rather than by the caller before
-- invoking this -- see the identical note on doSearch's own caller_menu.
-- Calibre-Web's series (and summary) for a book that came from it, put in
-- KOReader's own record of the book -- custom_metadata.lua beside it, what
-- Book information > edit writes -- so KOReader, its cover browser and the
-- Reading Ledger all see it. The file itself is left alone: Calibre-Web's
-- "embed metadata" is off on purpose (Readest knows a book by its bytes), so
-- a downloaded book arrived without its series (Matt's Heir to the Empire,
-- 2026-10-07: "Star Wars: The Thrawn Trilogy" #1 on the server, "N/A" on
-- the Kindle). Only what the book doesn't say itself, and never over what
-- was set by hand. -> true when something was added
function Bookbridge:applyServerMetadata(file, meta)
    if type(meta) ~= "table" or type(file) ~= "string" then return false end
    if not (meta.series or meta.description) then return false end
    local ok, res = pcall(function()
        local DocSettings = require("docsettings")
        local cs = DocSettings.openSettingsFile(DocSettings:findCustomMetadataFile(file))
        local orig = cs:readSetting("doc_props")
        if not orig then
            -- (the book's own details, kept for "reset to original": read
            -- the way Book information does, metadata only)
            local DocumentRegistry = require("document/documentregistry")
            local doc = DocumentRegistry:hasProvider(file) and DocumentRegistry:openDocument(file)
            if not doc then return false end
            local loaded = not doc.loadDocument or doc:loadDocument(false)
            orig = loaded and doc:getProps() or nil
            doc:close()
            if type(orig) ~= "table" then return false end
            orig.display_title = nil
            cs:saveSetting("doc_props", orig)
        end
        local custom = cs:readSetting("custom_props") or {}
        local function blank(v) return v == nil or v == "" or v == "N/A" end
        local added = false
        if not blank(meta.series) and blank(custom.series) and blank(orig.series) then
            custom.series = meta.series
            if meta.series_index and blank(custom.series_index) then custom.series_index = meta.series_index end
            added = true
        end
        if not blank(meta.description) and blank(custom.description) and blank(orig.description) then
            custom.description = meta.description
            added = true
        end
        if not added then return false end
        cs:saveSetting("custom_props", custom)
        cs:flushCustomMetadata(file)
        return true
    end)
    if not ok then debugLog("[cwa] metadata for " .. tostring(file) .. " failed: " .. tostring(res)) return false end
    if res then
        debugLog("[cwa] metadata added to " .. tostring(file) .. (meta.series and (": " .. meta.series .. " #" .. tostring(meta.series_index)) or ""))
        invalidateBookInfoCache(file)
        local Event = require("ui/event")
        UIManager:broadcastEvent(Event:new("InvalidateMetadataCache", file))
        UIManager:broadcastEvent(Event:new("BookMetadataChanged"))
    end
    return res
end

function Bookbridge:saveCwaEntry(entry, caller_menu)
    if caller_menu then UIManager:close(caller_menu) end

    local dir = self:libraryDir()
    if lfs.attributes(dir, "mode") ~= "directory" then
        -- One level at a time -- lfs.mkdir isn't recursive (no "mkdir -p"),
        -- so a configured path several levels below an existing root (e.g.
        -- a fresh "/mnt/us/documents/shelfmark") needs each segment created
        -- in order or the final mkdir fails on a missing parent.
        local built = ""
        for segment in dir:gmatch("[^/]+") do
            built = built .. "/" .. segment
            if lfs.attributes(built, "mode") ~= "directory" then
                lfs.mkdir(built)
            end
        end
        if lfs.attributes(dir, "mode") ~= "directory" then
            UIManager:show(InfoMessage:new{
                text = T(_("Couldn't create download folder: %1"), dir),
            })
            return
        end
    end
    local ext = entry.href:match("([^/]+)/?$") or "epub"
    local safe_title = (entry.title or "book"):gsub('[/\\:%*%?"<>|]', "_")
    local save_path = dir .. "/" .. safe_title .. "." .. ext

    local ok, code, err = self:cwaFileDownload(entry.href, save_path)
    if err then
        self:showServiceError(err)
        return
    end
    if not ok or code ~= 200 then
        UIManager:show(InfoMessage:new{ text = T(_("Download failed (HTTP %1)"), tostring(code)) })
        return
    end
    -- In case this overwrote an existing copy of the same book -- see
    -- invalidateBookInfoCache. Runs on the main process (cwaFileDownload
    -- did its own forking internally and has already returned).
    invalidateBookInfoCache(save_path)
    -- (the server's series and summary into KOReader's record of it)
    self:applyServerMetadata(save_path, entry)

    registerSyncedBook(entry.uuid, save_path, entry.title)
    -- (straight into it is what you want most of the time; the path is
    -- there for when it isn't)
    UIManager:show(require("ui/widget/confirmbox"):new{
        text = T(_("%1 is on your reader, in %2.\n\nOpen it now?"), entry.title or _("The book"),
            save_path:match("([^/]+)/[^/]+$") or dir),
        ok_text = _("Open"),
        cancel_text = _("Later"),
        ok_callback = function()
            require("apps/reader/readerui"):showReader(save_path)
        end,
    })

    -- The file manager (if it's the screen this was opened from, which it
    -- usually is -- Shelfmark's menu lives in the file browser's menu, not
    -- the reader's) only re-lists a folder when it navigates into it; it
    -- has no way to know a background download just dropped a new file
    -- into whatever folder it's already sitting on, so without this the
    -- new book is genuinely invisible there until you leave and come back.
    -- Confirmed as the actual cause live: the file existed on disk (SSH
    -- ls) the whole time the file manager claimed otherwise.
    local FileManager = require("apps/filemanager/filemanager")
    if FileManager.instance then
        FileManager.instance:onRefresh()
    end
end

-- ===== menu =====

function Bookbridge:addToMainMenu(menu_items)
    menu_items.bookbridge = {
        text = _("Bookbridge"),
        sub_item_table = {
            {
                text = _("Status & setup"),
                callback = function() self:showStatus() end,
            },
            {
                -- the folder books land in, in KOReader's own file browser
                text = _("Library"),
                callback = function() self:openLibraryFolder() end,
            },
            {
                -- find the server, show a code, approve it there: no typing
                text = _("Connect a book server"),
                callback = function()
                    local Trapper = require("ui/trapper")
                    Trapper:wrap(function() self:connectServer() end)
                end,
                separator = true,
            },
            {
                -- the companions' own menus, under this one (see CO)
                text = _("Z-Library"),
                sub_item_table_func = function() return self:companionItems("zlibrary") end,
            },
            {
                text = _("Readest sync"),
                sub_item_table_func = function() return self:companionItems("readest") end,
                separator = true,
            },
            {
                text_func = function()
                    return (self.server_url and self.server_url ~= "") and _("Search & request a book") or _("Find a book")
                end,
                keep_menu_open = true,
                callback = function() self:startSearch() end,
            },
            -- Two direct entries instead of a "Discover" submenu that just
            -- led to these same two choices -- cuts one menu hop (open,
            -- render, close) off every Discover-originated flow. This
            -- matters because of a confirmed live bug: the confirmation
            -- dialog after tapping an NZB release can get silently stomped
            -- by a third-party home-screen plugin's own periodic UI
            -- refresh, and how often that race is actually lost tracks with
            -- how much wall-clock time/menu traffic elapses before the
            -- dialog tries to show -- Discover's extra submenu hop plus its
            -- much larger default result list (see the limit=30 below) gave
            -- it meaningfully more exposure than typed search ever had.
            {
                text = _("Most popular"),
                enabled_func = function() return self.server_url ~= nil and self.server_url ~= "" end,
                keep_menu_open = true,
                callback = function()
                    local Trapper = require("ui/trapper")
                    Trapper:wrap(function()
                        self:doSearch({ query = "*", page = 1, limit = 30, title_override = _("Most Popular") })
                    end)
                end,
            },
            {
                text = _("My requests"),
                enabled_func = function() return self.server_url ~= nil and self.server_url ~= "" end,
                keep_menu_open = true,
                callback = function()
                    local Trapper = require("ui/trapper")
                    Trapper:wrap(function() self:showMyRequests() end)
                end,
            },
            {
                text = _("Sync library with Calibre-Web"),
                enabled_func = function() return self.cwa_url ~= nil and self.cwa_url ~= "" end,
                keep_menu_open = true,
                -- Trapper:wrap, like every other network entry point in this
                -- menu. This one was missing it, which meant syncLibrary ran
                -- on the main thread instead of in a coroutine, and
                -- Trapper:dismissableRunInSubprocess had nothing to yield to:
                -- the whole sync blocked the UI loop rather than running
                -- alongside it. Invisible while the sync only ever showed a
                -- static message -- a blocked loop still paints that once --
                -- but it meant the progress bar's poll was never serviced and
                -- its dialog never repainted until the run was already over,
                -- i.e. no bar at all. Cancelling was equally dead for the
                -- same reason.
                callback = function()
                    local Trapper = require("ui/trapper")
                    Trapper:wrap(function() self:syncLibrary() end)
                end,
            },
            {
                -- Only appears when a sync actually left something
                -- unresolved and a relay is configured, so it stays out of
                -- the way the rest of the time.
                text_func = function()
                    local n = self.pending_unmatched and #self.pending_unmatched or 0
                    if n == 0 then return _("Review unmatched books") end
                    return T(_("Review %1 unmatched book(s)"), n)
                end,
                enabled_func = function()
                    return self.pending_unmatched ~= nil and #self.pending_unmatched > 0
                        and self.ai_relay_url ~= nil and self.ai_relay_url ~= ""
                end,
                keep_menu_open = true,
                callback = function()
                    local Trapper = require("ui/trapper")
                    Trapper:wrap(function()
                        self:reviewUnmatched(self.pending_unmatched, 1)
                    end)
                end,
            },
            -- Every action here is manual/explicit -- see the section note
            -- above doHardcoverGraphQL for why there's no automatic
            -- "detect when I've finished a book" step.
            {
                text = _("Hardcover"),
                separator = true,
                sub_item_table = {
                    {
                        text = _("Follow an author..."),
                        keep_menu_open = true,
                        callback = function() self:promptHardcoverFollowAuthor() end,
                    },
                    {
                        text = _("Followed authors..."),
                        keep_menu_open = true,
                        callback = function()
                            local Trapper = require("ui/trapper")
                            Trapper:wrap(function() self:browseFollowedAuthors() end)
                        end,
                    },
                    {
                        text = _("Browse a Hardcover list..."),
                        keep_menu_open = true,
                        separator = true,
                        callback = function()
                            local Trapper = require("ui/trapper")
                            Trapper:wrap(function() self:browseHardcoverLists() end)
                        end,
                    },
                    {
                        text = _("Hardcover settings"),
                        keep_menu_open = true,
                        callback = function() self:editHardcoverSettings() end,
                    },
                    {
                        text = _("Sync reading progress to Hardcover"),
                        keep_menu_open = true,
                        checked_func = function() return self.hardcover_progress_sync == true end,
                        callback = function()
                            self.hardcover_progress_sync = not self.hardcover_progress_sync
                            self:saveAllSettings(self.hardcover_progress_sync
                                and _("On. Progress syncs silently when you close a book or the device sleeps; anything Hardcover can't be sure of waits under Review matches.")
                                or _("Off."))
                        end,
                    },
                    {
                        text = _("Show a review reminder when a book finishes"),
                        keep_menu_open = true,
                        checked_func = function() return self.hardcover_review_qr_enabled == true end,
                        callback = function()
                            self.hardcover_review_qr_enabled = not self.hardcover_review_qr_enabled
                            self:saveAllSettings(self.hardcover_review_qr_enabled
                                and _("On. Finishing a book shows a congratulations message with a link to review it on Hardcover.")
                                or _("Off. \"Review on Hardcover\" is still available any time from a book's long-press menu."))
                        end,
                    },
                    {
                        text_func = function()
                            local n = 0
                            for _unused, e in pairs(self:hardcoverMapForMenu()) do if e.decision == "review" then n = n + 1 end end
                            return n > 0 and T(_("Review Hardcover matches (%1)"), n) or _("Review Hardcover matches")
                        end,
                        keep_menu_open = true,
                        callback = function()
                            local Trapper = require("ui/trapper")
                            Trapper:wrap(function() self:reviewHardcoverMatches() end)
                        end,
                    },
                    {
                        -- Answering "No" -- or, before build 9b45e72, a stray
                        -- tap that dismissed the dialog and fired its cancel
                        -- callback -- records a book as never-sync for good.
                        -- Without this there is no way back short of deleting
                        -- the map file by hand over USB.
                        text_func = function()
                            local n = 0
                            for _unused in pairs(self:hardcoverMapForMenu()) do n = n + 1 end
                            return n > 0 and T(_("Forget Hardcover book choices (%1)"), n)
                                or _("Forget Hardcover book choices")
                        end,
                        keep_menu_open = true,
                        enabled_func = function() return next(self:hardcoverMapForMenu()) ~= nil end,
                        callback = function()
                            local ConfirmBox = require("ui/widget/confirmbox")
                            local skipped, synced = 0, 0
                            for _unused, e in pairs(loadHardcoverMap()) do
                                if e.decision == "skip" then skipped = skipped + 1
                                elseif e.decision == "sync" then synced = synced + 1 end
                            end
                            UIManager:show(ConfirmBox:new{
                                text = T(_("Forget every remembered Hardcover choice?\n\n%1 set to never sync\n%2 matched to a book\n\nEach book asks again the next time you close it."),
                                    skipped, synced),
                                ok_text = _("Forget"),
                                ok_callback = function()
                                    saveHardcoverMap({})
                                    UIManager:show(InfoMessage:new{
                                        text = _("Hardcover choices cleared. Close a book to be asked again."),
                                    })
                                end,
                            })
                        end,
                    },
                },
            },
            -- Everything below is either one-time setup or rarely touched
            -- day to day -- folded into one submenu so the top level stays
            -- to the things actually used every session.
            {
                text = _("Settings"),
                sub_item_table = {
                    {
                        text = _("Show companions in KOReader's menu too"),
                        help_text = _("Z-Library and Readest live under Bookbridge. Switch this on to also have their own entries in KOReader's menu."),
                        checked_func = function() return self.companions_in_ko_menu == true end,
                        callback = function()
                            self.companions_in_ko_menu = not self.companions_in_ko_menu
                            self:saveAllSettings()
                            -- KOReader builds its menu once per session and can't
                            -- rebuild it (MenuSorter consumes the item table), so
                            -- this takes a restart.
                            UIManager:askForRestart()
                        end,
                    },
                    {
                        text = _("Sources (Z-Library, Anna's Archive, Shelfmark)..."),
                        keep_menu_open = true,
                        callback = function() self:showSourcesDialog() end,
                    },
                    {
                        text = _("Connections"),
                        sub_item_table = {
                            {
                                text = _("Shelfmark server settings"),
                                keep_menu_open = true,
                                callback = function() self:editServerSettings() end,
                            },
                            {
                                text = _("Calibre-Web settings"),
                                keep_menu_open = true,
                                callback = function() self:editCwaSettings() end,
                            },
                            {
                                text = _("Anna's Archive settings"),
                                keep_menu_open = true,
                                callback = function() self:editAnnasSettings() end,
                            },
                            {
                                text = _("Advanced (proxy, pairing relay)"),
                                keep_menu_open = true,
                                callback = function() self:editAdvancedConnectionSettings() end,
                            },
                            {
                                text = _("Match suggestions (AI)"),
                                keep_menu_open = true,
                                callback = function() self:editAiSettings() end,
                            },
                            {
                                text = _("Connection status"),
                                keep_menu_open = true,
                                callback = function()
                                    local Trapper = require("ui/trapper")
                                    Trapper:wrap(function() self:showStatus() end)
                                end,
                            },
                        },
                    },
                    {
                        text = _("Set up another device"),
                        separator = true,
                        sub_item_table = {
                            {
                                text = _("Show setup code"),
                                keep_menu_open = true,
                                callback = function() self:showSetupQrCode() end,
                            },
                            {
                                text = _("Import settings from another reader"),
                                keep_menu_open = true,
                                                        callback = function() self:importSettingsFromText() end,
                            },
                        },
                    },
                    {
                        text_func = function()
                            return T(_("Download folder: %1"), self:libraryDir())
                        end,
                        keep_menu_open = true,
                        callback = function() self:chooseDownloadDir() end,
                    },
                    {
                        text_func = function()
                            return T(_("Update source: %1"),
                                (self.update_url and self.update_url ~= "") and _("self-hosted") or _("GitHub"))
                        end,
                        keep_menu_open = true,
                        callback = function() self:editUpdateSettings() end,
                    },
                    {
                        text_func = function()
                            return T(_("Check for updates (v%1)"), PLUGIN_VERSION)
                        end,
                        keep_menu_open = true,
                        callback = function()
                            local Trapper = require("ui/trapper")
                            Trapper:wrap(function() self:checkForUpdate() end)
                        end,
                    },
                    {
                        text = _("Install updates automatically"),
                        help_text = _("Checks for a new version quietly when the device wakes, reconnects, or starts (at most every six hours) and installs what it finds -- from your own update source if one is set, otherwise from the published GitHub releases. Only the restart is asked about."),
                        checked_func = function() return self.auto_update and true or false end,

                        keep_menu_open = true,
                        callback = function()
                            self.auto_update = not self.auto_update
                            self:saveAllSettings()
                        end,
                    },
                    {
                        text = _("View debug log"),
                        keep_menu_open = true,
                        callback = function() self:showDebugLog() end,
                    },
                    {
                        text = _("Send debug log to server"),
                        enabled_func = function() return self.pairing_relay_url ~= nil and self.pairing_relay_url ~= "" end,
                        keep_menu_open = true,
                        callback = function()
                            local Trapper = require("ui/trapper")
                            Trapper:wrap(function() self:sendDebugLog() end)
                        end,
                    },
                },
            },
        },
    }
end

-- "Send debug log to server". Must run inside a Trapper:wrap (the menu
-- callback provides one): the upload runs in a subprocess behind a
-- dismissable progress box, so a slow link never freezes the UI.
function Bookbridge:sendDebugLog()
    if not self.pairing_relay_url or self.pairing_relay_url == "" then
        -- The relay URL is only ever asked for on first use of pairing, so a
        -- device that never paired has none. Ask with the same prompt, then
        -- come back here -- inside a fresh wrap, since the prompt's button
        -- callback runs outside this one.
        self:promptPairingRelayUrl(function()
            local Trapper = require("ui/trapper")
            Trapper:wrap(function() self:sendDebugLog() end)
        end)
        return
    end
    -- A header the reader of the file will want before anything else: what
    -- device, what KOReader, which plugin build.
    local Device = require("device")
    local ok_v, Version = pcall(require, "version")
    local rev = (ok_v and type(Version) == "table" and Version.getCurrentRevision and Version:getCurrentRevision()) or "?"
    -- What the updater last installed, if it ever ran here; otherwise the
    -- manifest the plugin was originally zipped with.
    local build = "?"
    local marker = io.open(tostring(self.path or "") .. "/installed-build", "r")
    if marker then
        build = (marker:read("*l") or ""):gsub("^%s+", ""):gsub("%s+$", "")
        marker:close()
        if build == "" then build = "?" end
    else
        local mf = io.open(tostring(self.path or "") .. "/manifest.json", "r")
        if mf then
            local m = mf:read("*a"); mf:close()
            build = (m:match('"build"%s*:%s*"([^"]+)"') or build) .. " (original install)"
        end
    end
    local parts = { string.format(
        "# shelfmark debug log\n# sent: %s\n# device: %s (android=%s, eink=%s)\n# koreader: %s\n# plugin build: %s\n\n",
        os.date("%Y-%m-%d %H:%M:%S"), tostring(Device.model), tostring(Device:isAndroid()),
        tostring(Device:hasEinkScreen()), tostring(rev), build) }
    for _unused, path in ipairs({ DEBUG_LOG_PREV_PATH, DEBUG_LOG_PATH }) do
        local f = io.open(path, "r")
        if f then parts[#parts + 1] = f:read("*a"); f:close() end
    end
    local text = table.concat(parts)
    local max_bytes = 480 * 1024   -- the relay refuses over 512 KB
    if #text > max_bytes then text = parts[1] .. "...\n" .. text:sub(-max_bytes) end
    local relay_url, socks5_proxy = self.pairing_relay_url, self.socks5_proxy
    local Trapper = require("ui/trapper")
    local completed, id, _code, err = Trapper:dismissableRunInSubprocess(function()
        return doDebugLogUpload(relay_url, text, socks5_proxy)
    end, _("Sending debug log..."))
    if not completed then return end
    if id then
        UIManager:show(InfoMessage:new{ text = T(_("Debug log sent. It's filed on the server as %1"), id) })
    else
        UIManager:show(InfoMessage:new{ text = err or _("Couldn't send the debug log.") })
    end
end

function Bookbridge:showDebugLog()
    local TextViewer = require("ui/widget/textviewer")
    -- Reads the rotated .1 ahead of the live file (see debugLog's rotation
    -- note) and concatenates: right after a rotation the live file holds
    -- only a line or two, and a viewer that went nearly empty the moment the
    -- log filled up would be useless at exactly the wrong time. Reading both
    -- means the tail-trim below always has the real recent history to cut
    -- from, whichever side of a rotation we happen to be on.
    local parts = {}
    for _, path in ipairs({ DEBUG_LOG_PREV_PATH, DEBUG_LOG_PATH }) do
        local f = io.open(path, "r")
        if f then
            parts[#parts + 1] = f:read("*a")
            f:close()
        end
    end
    local content = table.concat(parts)
    if not content or content == "" then
        content = _("No debug log yet -- try a search first.")
    else
        -- Keep only the tail: this file appends across every session, and
        -- TextViewer isn't meant for huge bodies of text.
        local max_chars = 6000
        if #content > max_chars then
            content = "...\n" .. content:sub(-max_chars)
        end
    end
    local viewer
    viewer = TextViewer:new{
        title = _("Shelfmark debug log"),
        text = content,
        justified = false,
        add_default_buttons = true, -- keep the built-in "Close" alongside ours
        buttons_table = {
            {
                {
                    text = _("Clear log"),
                    callback = function()
                        local ConfirmBox = require("ui/widget/confirmbox")
                        UIManager:show(ConfirmBox:new{
                            text = _("Clear the debug log?"),
                            ok_text = _("Clear"),
                            ok_callback = function()
                                local cf = io.open(DEBUG_LOG_PATH, "w")
                                if cf then cf:close() end
                                -- The rotated half too, or "clear" would
                                -- leave up to DEBUG_LOG_MAX_BYTES on disk
                                -- and the viewer would still show it.
                                pcall(os.remove, DEBUG_LOG_PREV_PATH)
                                UIManager:close(viewer)
                            end,
                        })
                    end,
                },
            },
        },
    }
    UIManager:show(viewer)
end

-- ===== search + request flow =====

function Bookbridge:startSearch()
    local via_server = self.server_url ~= nil and self.server_url ~= ""
    -- Two fields rather than one free-text box: Hardcover (the configured
    -- metadata provider) exposes a dedicated "author" search field,
    -- separate from its generic title/keyword search -- using it actually
    -- surfaces an author's other books, instead of relying on relevance
    -- ranking of a plain-text query to happen to turn them up.
    self.search_dialog = MultiInputDialog:new{
        title = _("Find a book"),
        fields = {
            { hint = _("Title or keywords") },
            { hint = _("Author (optional)") },
        },
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function() UIManager:close(self.search_dialog) end,
                },
                {
                    text = _("Search"),
                    is_enter_default = true,
                    callback = function()
                        local fields = self.search_dialog:getFields()
                        local query = fields[1] or ""
                        local author = fields[2] or ""
                        UIManager:close(self.search_dialog)
                        if query ~= "" or author ~= "" then
                            local Trapper = require("ui/trapper")
                            Trapper:wrap(function()
                                if via_server then
                                    self:doSearch({ query = query, author = author, page = 1 })
                                else
                                    self:getBook(query, author)
                                end
                            end)
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(self.search_dialog)
    self.search_dialog:onShowKeyboard()
end

-- ===== discovery =====

-- Hardcover's "Most Popular" isn't its own endpoint -- it's sort=
-- popularity (users_count:desc) applied to a wildcard query. A genuinely
-- empty query is rejected server-side ("Either 'query' or search field
-- values are required", confirmed live), but query="*" isn't empty and
-- Hardcover/Typesense treats it as match-everything -- confirmed live
-- against the real server: query=*&sort=popularity returns exactly the
-- global top-users_count books (1984, Project Hail Mary, Harry Potter,
-- Dune, ...), not an error. ("Most popular" is a direct entry in the main
-- menu -- see addToMainMenu -- rather than living behind a separate
-- "Discover" submenu. There used to be a "My Hardcover lists" entry here
-- too, browsing the connected account's own curated lists -- dropped by
-- explicit request, since Shelfmark's connected Hardcover account is the
-- device owner's personal one, shared as the metadata source for both
-- Kindles.)

local function describeAuthor(book)
    if book.authors and #book.authors > 0 then
        return table.concat(book.authors, ", ")
    end
    return ""
end

-- Title + author, used as the manual_query sent straight to browseReleases
-- as soon as a book is picked -- an explicit choice to accept the
-- AND-indexer risk Shelfmark's own devs backed out of (see the note on
-- browseReleases) in exchange for not needing a second tap into "Custom
-- search query..." just to get the same qualified query every time.
local function defaultReleaseQuery(book)
    local author = describeAuthor(book)
    return table.concat({ book.title or "", author }, " "):gsub("^%s+", ""):gsub("%s+$", "")
end

-- Hardcover's search results carry a display_fields list -- Rating (e.g.
-- "4.5 (3,764)") and Readers, when available -- which is exactly the
-- popularity signal the sort=popularity ordering is already using;
-- surfacing the actual numbers makes that ranking legible instead of
-- just trusting it blindly.
local function describeMetrics(book)
    if type(book.display_fields) ~= "table" then return "" end
    local parts = {}
    for _, f in ipairs(book.display_fields) do
        if f.label and f.value then
            table.insert(parts, f.label .. " " .. f.value)
        end
    end
    return table.concat(parts, " \xC2\xB7 ") -- " · ", raw UTF-8 bytes
end

-- type-checked rather than a truthy check: a missing publish_year decodes
-- as KOReader's JSON-null sentinel, which is truthy but not a number --
-- tostring()-ing it printed literal "function: 0x..." in the list
-- (confirmed on-device) instead of just omitting the year.
local function describeYear(book)
    if type(book.publish_year) == "number" then
        return " (" .. tostring(book.publish_year) .. ")"
    end
    return ""
end

-- KOReader's TextBoxWidget "Pango Text Format" bold-span markup: a leading
-- PTF_HEADER unlocks PTF_BOLD_START..PTF_BOLD_END spans later in the same
-- string (confirmed in frontend/ui/widget/textboxwidget.lua -- a real,
-- general widget feature, not something zlibrary.koplugin invented, though
-- reading its own row-building code is what surfaced it here). Raw UTF-8
-- bytes for U+FFF1/FFF2/FFF3, not \u{} escapes -- LuaJIT/Lua 5.1 doesn't
-- support that escape form (see the note on describeMetrics' bullet char).
local PTF_HEADER = "\xEF\xBF\xB1"
local PTF_BOLD_START = "\xEF\xBF\xB2"
local PTF_BOLD_END = "\xEF\xBF\xB3"

-- One flowing line -- bold title, "by Author (Year)", then metrics joined
-- with " | " -- that wraps naturally across as many lines as it actually
-- needs, rather than forcing title/byline/metrics onto three fixed lines
-- regardless of how short any one of them is. Matches zlibrary.koplugin's
-- own row format (read directly from its ui.lua: `"%s by %s%s"` plus
-- " | "-joined extras) -- the previous three-line layout looked visibly
-- choppier and wasted a full line on short titles/authors by comparison.
local function formatBookRowText(book, maxlen)
    local title = truncate(book.title, maxlen or 300) or _("Untitled")
    local text = PTF_HEADER .. PTF_BOLD_START .. title .. PTF_BOLD_END
    local author = describeAuthor(book)
    if author ~= "" then
        text = text .. " " .. T(_("by %1"), author) .. describeYear(book)
    else
        text = text .. describeYear(book)
    end
    local metrics = describeMetrics(book)
    if metrics ~= "" then
        text = text .. " | " .. metrics
    end
    return text
end

local function describeBook(book)
    local text = truncate(book.title, 90) or _("Untitled")
    local author = describeAuthor(book)
    if author ~= "" then
        text = text .. "\n" .. author
    end
    text = text .. describeYear(book)
    local metrics = describeMetrics(book)
    if metrics ~= "" then
        text = text .. "\n" .. metrics
    end
    return text
end

-- params: {query=, author=, page=, limit=, fields=, title_override=}. fields
-- is an optional {key=value} table of Hardcover's own advanced search
-- fields (e.g. hardcover_list) sent alongside/instead of query -- currently
-- unused by any caller in this file, kept as general-purpose plumbing.
-- limit defaults to 100; the Discover-originated "Most popular" caller in
-- addToMainMenu passes 30 instead, to cut down how much there is to scroll
-- through before reaching a release -- see the note there on why that
-- exposure window matters. existing_books, when given, is the accumulated
-- result list so far (used by "Load more" to append rather than replace).
-- caller_menu, when given, is closed here rather than by the caller before
-- invoking this -- keeps whatever menu the reader is coming from on screen
-- through this function's own synchronous setup, so the screen doesn't go
-- blank (revealing whatever's underneath) before apiRequest's own Trapper
-- progress dialog appears. The standalone "Searching..." toast that used to
-- be here was removed for the same reason: apiRequest already shows its own
-- "Talking to Shelfmark..." dialog for this exact wait, so it was a second,
-- redundant refresh announcing the same thing.
function Bookbridge:doSearch(params, existing_books, caller_menu)
    if caller_menu then UIManager:close(caller_menu) end

    local qs = { "limit=" .. tostring(params.limit or 100), "sort=popularity", "page=" .. tostring(params.page or 1) }
    if params.query and params.query ~= "" then
        table.insert(qs, "query=" .. socketurl.escape(params.query))
    end
    if params.author and params.author ~= "" then
        table.insert(qs, "author=" .. socketurl.escape(params.author))
    end
    if params.fields then
        for key, value in pairs(params.fields) do
            table.insert(qs, socketurl.escape(key) .. "=" .. socketurl.escape(value))
        end
    end

    local resp, code, err = self:apiRequest("GET", "/api/metadata/search?" .. table.concat(qs, "&"))
    if err then
        self:showServiceError(err)
        return
    end
    if code ~= 200 or not resp or not resp.books then
        local msg = (resp and (resp.message or resp.error)) or _("Search failed.")
        UIManager:show(InfoMessage:new{ text = msg })
        return
    end

    local books = existing_books or {}
    for _, book in ipairs(resp.books) do
        table.insert(books, book)
    end

    if #books == 0 then
        -- Shelfmark's catalogue is one source among several: with nothing
        -- there, the others (Z-Library, Anna's Archive) are asked directly
        -- for files, the way "Find a book" works without a server.
        local others = false
        for _unused, id in ipairs(self:sourcesInOrder()) do
            if id ~= "shelfmark" and SRC.DEF[id].configured(self) then others = true end
        end
        if others and params.query and params.query ~= "" and params.query ~= "*" then
            UIManager:show(InfoMessage:new{ text = _("Nothing in Shelfmark's catalogue -- asking your other sources for files..."), timeout = 2 })
            return self:getBook(params.query, params.author)
        end
        UIManager:show(InfoMessage:new{ text = _("No results.") })
        return
    end

    -- Per explicit request: status lists (Currently Reading/Read/etc, via
    -- browseHardcoverLists) show whichever specific edition happens to be
    -- logged on Hardcover -- some of those carry no cover or a negligible
    -- reader count next to a far more popular edition of the exact same
    -- book (confirmed live: Blake Crouch's "Run" has three duplicate,
    -- unlogged editions with 0 readers each, while the one actually logged
    -- has 369). Substitutes the most-popular edition's title/cover for
    -- *display* only -- book.provider_id is left untouched, so
    -- browseReleases/downloading still act on the edition that's actually
    -- logged, not the one just being shown. Only ever set from
    -- browseHardcoverLists's own call, never for a plain keyword search.
    if params.prefer_popular_edition and self.hardcover_token and self.hardcover_token ~= "" then
        local ids = {}
        for _, book in ipairs(resp.books) do
            if book.provider == "hardcover" and book.provider_id then
                local id = tonumber(book.provider_id)
                if id then table.insert(ids, id) end
            end
        end
        if #ids > 0 then
            local substitutions = self:hardcoverBestEditions(ids)
            for _, book in ipairs(resp.books) do
                local id = tonumber(book.provider_id)
                local sub = id and substitutions[id]
                if sub then
                    book.title = sub.title
                    if sub.cover_url then book.cover_url = sub.cover_url end
                end
            end
        end
    end

    -- Only prefetch enough covers for the page actually shown first --
    -- books carried over via existing_books already have cover_path set on
    -- the same table (mutated in place, not copied) from their own
    -- original prefetch; the rest of this batch loads lazily as the reader
    -- pages to it (see attachCoverSupport).
    local first_page_books = {}
    for i = 1, math.min(#resp.books, COVER_ITEMS_PER_PAGE) do
        first_page_books[i] = resp.books[i]
    end
    self:prefetchCovers(first_page_books)

    local item_table = {}
    -- the other sources (Z-Library, Anna's Archive) hold files, not a
    -- catalogue: one row asks them with the typed words, without picking a
    -- Shelfmark edition first
    local sources_row = false
    if params.query and params.query ~= "" and params.query ~= "*" and not params.title_override then
        for _unused, id in ipairs(self:sourcesInOrder()) do
            if id ~= "shelfmark" and SRC.DEF[id].configured(self) then sources_row = true end
        end
    end
    if sources_row then
        item_table[1] = { text = T(_("\xE2\x8C\x95 Files for \"%1\" from your sources..."), truncate(params.query, 40)), is_sources = true } -- "⌕ ..."
    end
    for _unused, book in ipairs(books) do
        item_table[#item_table + 1] = {
            text = formatBookRowText(book),
            book_data = book,
            cover_path = book.cover_path,
            cover_url = book.cover_url,
        }
    end
    if resp.has_more then
        item_table[#item_table + 1] = { text = _("-- Load more results --"), is_load_more = true }
    end

    -- Hardcover's own list labels already end in a count of their own
    -- (e.g. "Read (5)") -- confirmed live, appending another unconditionally
    -- produced "Read (5) (5)" on the browseHardcoverLists screen. Only add
    -- one when title_override doesn't already end with "(<number>)".
    local menu_title
    if params.title_override then
        if params.title_override:match("%(%d+%)%s*$") then
            menu_title = params.title_override
        else
            menu_title = T(_("%1 (%2)"), params.title_override, #books)
        end
    else
        menu_title = T(_("Search results (%1)"), #books)
    end

    local results_menu
    results_menu = Menu:new{
        title = menu_title,
        item_table = item_table,
        multilines_forced = true,
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        onMenuSelect = function(_menu_self, item)
            if item.is_load_more then
                local Trapper = require("ui/trapper")
                Trapper:wrap(function()
                    self:doSearch({
                        query = params.query,
                        author = params.author,
                        fields = params.fields,
                        limit = params.limit,
                        title_override = params.title_override,
                        prefer_popular_edition = params.prefer_popular_edition,
                        page = (params.page or 1) + 1,
                    }, books, results_menu)
                end)
            elseif item.is_sources then
                local Trapper = require("ui/trapper")
                UIManager:close(results_menu)
                Trapper:wrap(function() self:getBook(params.query, params.author) end)
            else
                local Trapper = require("ui/trapper")
                Trapper:wrap(function()
                    self:browseReleases(item.book_data, defaultReleaseQuery(item.book_data), results_menu)
                end)
            end
        end,
    }
    attachCoverSupport(results_menu, self)
    UIManager:show(results_menu)
end

local function describeRelease(release)
    local bits = {}
    if release.format then table.insert(bits, release.format) end
    if release.size then table.insert(bits, release.size) end
    if release.indexer then table.insert(bits, release.indexer) end
    if release.peers then
        table.insert(bits, release.peers)
    elseif release.seeders then
        table.insert(bits, tostring(release.seeders) .. "S")
    end
    -- Prowlarr's own historical grab count (Torznab's "grabs" attribute) --
    -- confirmed live in release.extra.grabs on real search results. This
    -- is the one popularity/reliability signal usenet releases actually
    -- have: NZB releases never carry peers/seeders (there's no live swarm
    -- to count), so without this the field above is always empty for them.
    local grabs = release.extra and release.extra.grabs
    if grabs then
        table.insert(bits, tostring(grabs) .. "G")
    end
    return table.concat(bits, " • ") -- bullet-separated (raw UTF-8, not \u{} -- LuaJIT/Lua 5.1 doesn't support that escape form)
end

-- Full, scrollable rendering of one release for the confirm dialog -- the
-- list row above has to stay a single line, so it can only ever show a few
-- bullet-joined bits. This exists so a release can actually be judged before
-- committing to it (is this the copy with a real author and a sane format,
-- or the mangled one?).
--
-- Two rules that are easy to get wrong here:
--
--  * stripJsonNull turns JSON null into `false`, NOT nil (see its own note).
--    So a plain truthiness test would happily print the literal string
--    "false" as a field value. Everything below is type-gated to string or
--    number instead.
--  * Values are interpolated into a PTF (bold-markup) string, so a value
--    containing PTF bytes itself could corrupt the bold spans for the rest
--    of the dialog. They're stripped per value.

-- Compact rendering of one release for the confirm dialog. Deliberately
-- short: this is a decision aid, not a record dump. Everything that helps
-- you choose between two copies of the same book is here; everything that
-- doesn't (md5, the raw AA url, internal ids) is not.
--
-- Layout is one bold title, then the author, then a single bullet-joined
-- specs line, then the source line, then the book's description -- rather
-- than a label-per-line list, which ran to a dozen mostly-empty rows.
--
-- book is optional and carries the Hardcover-sourced metadata Shelfmark
-- already fetched for the search results (description, publisher, series,
-- genres). It costs nothing extra -- it's in memory by the time a release
-- list exists -- and it's the only place a description is available at all:
-- Anna's Archive's search results genuinely don't carry one.
--
-- Two rules that are easy to get wrong:
--  * stripJsonNull turns JSON null into `false`, NOT nil, so a plain
--    truthiness test would print the literal "false". Everything is
--    type-gated to string/number instead.
--  * Values are interpolated into a PTF (bold-markup) string, so PTF bytes
--    inside a value would corrupt the bold spans for everything after it.
--    They're stripped per value.
local function describeReleaseDetail(release, book)
    local function clean(v, limit)
        if type(v) == "number" then v = tostring(v) end
        if type(v) ~= "string" then return nil end
        v = v:gsub("\xEF\xBF\xB1", ""):gsub("\xEF\xBF\xB2", ""):gsub("\xEF\xBF\xB3", "")
        v = v:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
        if v == "" then return nil end
        -- truncate(), never sub() -- a mid-character cut on a multi-byte
        -- title caused native, untraceable crashes before.
        return truncate(v, limit or 300)
    end

    local lines = {}
    local function addLineRaw(text) lines[#lines + 1] = text end

    local title = clean(release.title, 200)
    if title then
        addLineRaw(PTF_BOLD_START .. title .. PTF_BOLD_END)
    end

    -- Author: the release's own (AA folds it into the title, so this is the
    -- only separated copy) falling back to the book's.
    local author = clean(release.annas_author, 120)
        or (book and clean(describeAuthor(book), 120))
    if author and author ~= "" then addLineRaw(author) end

    -- One specs line: the things you actually compare copies on.
    local specs = {}
    local function spec(v, suffix)
        local c = clean(v, 60)
        if c then specs[#specs + 1] = c .. (suffix or "") end
    end
    spec(release.format and tostring(release.format):upper())
    spec(release.size)
    spec(release.year or (book and book.publish_year))
    spec(release.language)
    spec(release.seeders, "S")
    spec(release.peers)
    spec(release.extra and release.extra.grabs, "G")
    if #specs > 0 then
        addLineRaw("")
        addLineRaw(table.concat(specs, " • "))
    end

    -- Provenance line.
    local src = {}
    local ind = clean(release.indexer, 60)
    if ind then src[#src + 1] = ind end
    local pub = book and clean(book.publisher, 60)
    if pub then src[#src + 1] = pub end
    if #src > 0 then addLineRaw(table.concat(src, " • ")) end

    -- Series, when the book is part of one.
    if book then
        local sname = clean(book.series_name, 80)
        if sname then
            local pos = clean(book.series_position, 10)
            addLineRaw(pos and (sname .. " #" .. pos) or sname)
        end
    end

    -- The description, last and longest. Kept to a readable excerpt rather
    -- than a full blurb -- the widget scrolls, but this dialog is meant to
    -- be skimmed before committing, not read.
    local desc = book and clean(book.description, 700)
    if desc then
        addLineRaw("")
        addLineRaw(desc)
    end

    if #lines == 0 then
        return PTF_HEADER .. _("No details available for this release.")
    end
    -- PTF_HEADER must be the literal first bytes of the string for
    -- TextBoxWidget to parse the bold markup at all.
    return PTF_HEADER .. table.concat(lines, "\n")
end

-- Searches release sources (Prowlarr, direct download, etc.) for this one
-- specific book -- deliberately not run during the metadata search above,
-- so indexers only get queried for a book you've actually committed to.
-- manual_query, when given, is passed straight through to Shelfmark's
-- manual_query param -- the only lever that actually changes what gets
-- sent to Prowlarr/indexers as the search term. Shelfmark's own Prowlarr
-- source deliberately searches title-only otherwise: its source code
-- (release_sources/prowlarr/source.py) used to append the author to every
-- indexer query and reverted that (their issue #1293) because AND-based
-- indexers like MyAnonamouse return nothing when the metadata provider's
-- author spelling doesn't exactly match the tracker's ("Timothy Ferriss"
-- vs "Tim Ferriss") -- confirmed by reading that file directly. Author
-- there only affects result *ordering* (affinity sort), never which query
-- string reaches the indexer, and there's no per-request way to opt back
-- into an author-qualified query except manual_query. So "the Prowlarr
-- query itself doesn't include the author" is Shelfmark's own intentional
-- design, not something this plugin's title=/author= params control.
-- Shapes an Anna's Archive search result into the same {title, format,
-- indexer, source, extra={grabs=}} structure Prowlarr/direct_download
-- releases already carry, so describeRelease/releaseRelevanceScore/the
-- menu-building code below all work unchanged regardless of which source a
-- given release actually came from. "Author - Title" (not "Title -
-- Author") specifically to match the scene-release convention
-- releaseRelevanceScore's author bonus already looks for -- Anna's
-- Archive's title/author fields are clean and reliably separated, unlike a
-- scraped release filename, but formatting them this way means a genuine
-- primary-work match still earns the full relevance score, and a
-- companion/adaptation result credited to a different author still gets
-- caught by the same adaptation-keyword penalty.
local function annasResultToRelease(result)
    local title = result.title or "?"
    if type(result.author) == "string" and result.author ~= "" then
        title = result.author .. " - " .. title
    end
    return {
        title = title,
        book_title = type(result.title) == "string" and result.title or nil,
        format = result.format,
        indexer = "Anna's Archive",
        source = "annasarchive",
        md5 = result.md5,
        extra = { grabs = result.downloads },
        -- Carried through purely for the detail view (describeReleaseDetail).
        -- The API returns exactly seven keys -- title, author, format,
        -- downloads, cover_url, url, md5 (confirmed live) -- and three of
        -- them used to be dropped here. author especially: it gets folded
        -- into `title` above for the list row, so without this there was no
        -- way to show it as its own field. Nothing else reads these, and AA
        -- releases never reach submitRequest (confirmReleaseRequest branches
        -- to downloadFromAnnasArchive first), so nothing new is sent
        -- anywhere.
        annas_author = (type(result.author) == "string" and result.author ~= "") and result.author or nil,
        -- size/year/language/content_type were being scraped by
        -- annas-archive-api and thrown away; it now keeps them (see
        -- parseMetaLine in lib/annas.js). All optional -- AA records are
        -- routinely missing a year or a language -- so each stays nil rather
        -- than becoming a guess, and describeReleaseDetail simply omits an
        -- absent field.
        size = (type(result.size) == "string" and result.size ~= "") and result.size or nil,
        year = (type(result.year) == "string" and result.year ~= "") and result.year or nil,
        language = (type(result.language) == "string" and result.language ~= "") and result.language or nil,
        content_type = (type(result.content_type) == "string" and result.content_type ~= "") and result.content_type or nil,
        annas_url = (type(result.url) == "string" and result.url ~= "") and result.url or nil,
        cover_url = (type(result.cover_url) == "string" and result.cover_url ~= "") and result.cover_url or nil,
    }
end

-- ===== SRC begin: book sources =====
-- Where a book's file is looked for, in the order the reader chooses
-- (Settings > Sources): Z-Library (through its own plugin, a companion --
-- see CO), Anna's Archive, and a Shelfmark server's release search when
-- one is connected. Each source answers the same questions, so
-- browseReleases needs to know nothing about any of them.
--   configured(self)           is there anything to ask?
--   search(self, query, book)  -> releases | nil, err | nil, nil, true (cancelled)
--   fetchUrl(self, release)    -> url | nil, err | nil, nil, true (cancelled)   (sources that download)
--   download(self, url, path)  -> ok, err   (optional: a source that must fetch its own way)
--   tempPath(path)             -> the file to watch grow while download runs (optional)
SRC = {}
SRC.ALL = { "zlibrary", "annasarchive", "shelfmark" }
SRC.DEF = {}

function SRC.releaseTitle(author, title)
    title = title or "?"
    if type(author) == "string" and author ~= "" and author ~= "Unknown Author" then
        return author .. " - " .. title
    end
    return title
end

-- ===== How well a release matches the book asked for =====
-- Seen on Matt's Kindle (2026-10-07, Z-Library's real answer for "The
-- Kaiju Preservation Society John Scalzi"): its first result was the
-- English book titled "Kaiju Preservation Society" -- no "The", so a plain
-- "title is in it" test gave it nothing, while two Italian editions ("The
-- Kaiju Preservation Society. Gli ultimi di una razza") got full marks and
-- went above it. "Dust" scored "The Silo Series Collection: Wool, Shift,
-- Dust..." the same as Dust. So titles are compared as words, without a
-- leading article, a subtitle, brackets ("(9780765389138)", "(Wool 3)") or a
-- series prefix ("Silo 03 - Dust"); the author is looked for in the
-- release's own author field; the reader's language (the one Hardcover
-- matches use) counts; collections, summaries and PDFs go down.
SRC.LANG_NAMES = {
    en = "english", de = "german", fr = "french", es = "spanish", it = "italian",
    pt = "portuguese", nl = "dutch", ru = "russian", pl = "polish", sv = "swedish",
    da = "danish", no = "norwegian", fi = "finnish", cs = "czech", hu = "hungarian",
    tr = "turkish", ja = "japanese", zh = "chinese", ko = "korean", uk = "ukrainian",
}
-- about the book, not the book (the searched title is in them all)
SRC.NOT_THE_BOOK = {
    "summary", "analysis of", "workbook", "study guide", "conversation starters", "trivia",
    "quicklet", "sparknotes", "cliffsnotes", "book club guide", "companion", "making of",
    "radio script", "radio drama", "screenplay", "teleplay", "unauthorized biography",
}
-- more than the book
SRC.MORE_THAN_THE_BOOK = {
    "collection", "omnibus", "box set", "boxed set", "boxset", "bundle", "anthology",
    "trilogy", "duology", "complete series", "books 1",
}
-- words a release name carries that the book's title doesn't
SRC.RELEASE_NOISE = { epub = true, mobi = true, azw3 = true, azw = true, pdf = true, fb2 = true,
    kepub = true, retail = true, ebook = true, ["e-book"] = true }

-- lower case, words only ("Don't" = "dont", "&" = "and"); other scripts kept
function SRC.words(s)
    if type(s) ~= "string" then return "" end
    s = s:lower():gsub("\226\128\153", ""):gsub("'", ""):gsub("&", " and ")
    s = s:gsub("[%p%c]", " "):gsub("%s+", " ")
    return (s:gsub("^ ", ""):gsub(" $", ""))
end

-- a title's core: no brackets, no subtitle, no leading article
function SRC.core(title)
    if type(title) ~= "string" then return "" end
    local s = title:gsub("%b()", " "):gsub("%b[]", " ")
    s = s:match("^([^:]*)") or s
    s = SRC.words(s)
    for _unused, a in ipairs({ "the ", "a ", "an " }) do
        if s:sub(1, #a) == a and #s > #a then s = s:sub(#a + 1); break end
    end
    return s
end

function SRC.has(hay, needle)
    return needle ~= "" and (" " .. hay .. " "):find(" " .. needle .. " ", 1, true) ~= nil
end

-- "yes" / "no" / nil (the release doesn't say, or no language is preferred)
function SRC.langMatch(lang, want)
    if type(lang) ~= "string" or lang == "" or type(want) ~= "string" or want == "" then return nil end
    local l = lang:lower()
    if l == want or l:find("[" .. want .. "]", 1, true) or l:find("^" .. want .. "[%-_]") then return "yes" end
    local name = SRC.LANG_NAMES[want]
    if name and l:find(name, 1, true) then return "yes" end
    -- (a language Bookbridge has no name for: only its code can say yes)
    return "no"
end

-- Scores a release against the book: { score =, exact = }. exact = the
-- book itself (title and author), in the reader's language (or unsaid), as
-- an EPUB -- what lets a search stop at that source.
function SRC.match(release, book, lang)
    local want_full = SRC.words(book and book.title)
    local want = SRC.core(book and book.title)
    local raw = type(release.book_title) == "string" and release.book_title or release.title or ""
    local full = SRC.words(raw)
    local score, title_exact = 0, false
    if want ~= "" then
        -- the core, then the last " - " part ("Howey, Hugh - Silo 03 - Dust"),
        -- without release-name words the title itself doesn't have
        local function clean(core)
            local out = {}
            for w in core:gmatch("%S+") do
                local year = w:match("^%d%d%d%d$") and (w:sub(1, 2) == "19" or w:sub(1, 2) == "20")
                if not ((SRC.RELEASE_NOISE[w] or year) and not SRC.has(want, w)) then out[#out + 1] = w end
            end
            return table.concat(out, " ")
        end
        local last = raw:match(".* %- (.-)$")
        if clean(SRC.core(raw)) == want or (last and clean(SRC.core(last)) == want) then
            title_exact = true
            score = score + 1000
            -- (the plain title, nothing around it, before the same book with extras)
            if full == want_full or full == want then score = score + 20 end
        elseif SRC.has(full, want_full) or clean(SRC.core(raw)):sub(1, #want + 1) == want .. " " then
            score = score + 400
        end
    end
    -- the author: in the release's own author field; in a "Author - Title"
    -- name, before the first " - " (so "Don't Panic" by Neil Gaiman, about
    -- Douglas Adams, isn't credited to Adams)
    local author_hay
    if type(release.annas_author) == "string" and release.annas_author ~= "" then
        author_hay = SRC.words(release.annas_author)
    else
        local before = (release.title or ""):match("^(.-) %- ")
        author_hay = SRC.words(before or release.title)
        if release.book_title and not before then author_hay = SRC.words(release.book_title) end
    end
    local surnames = {}
    for _unused, a in ipairs(book and type(book.authors) == "table" and book.authors or {}) do
        local words = {}
        for w in SRC.words(a):gmatch("%S+") do words[#words + 1] = w end
        for i = #words, 1, -1 do
            local w = words[i]
            if #w > 2 and w ~= "jr" and w ~= "sr" and w ~= "iii" then surnames[#surnames + 1] = w; break end
        end
    end
    local author_ok = false
    for _unused, s in ipairs(surnames) do
        if SRC.has(author_hay, s) then author_ok = true; break end
    end
    if author_ok then score = score + 300 end
    local lang_ok = SRC.langMatch(release.language, lang)
    if lang_ok == "yes" then score = score + 150 elseif lang_ok == "no" then score = score - 700 end
    local about = false
    for _unused, kw in ipairs(SRC.NOT_THE_BOOK) do
        if SRC.has(full, kw) and not SRC.has(want_full, kw) then about = true; score = score - 900; break end
    end
    local more = false
    for _unused, kw in ipairs(SRC.MORE_THAN_THE_BOOK) do
        if SRC.has(full, kw) and not SRC.has(want_full, kw) then more = true; score = score - 350; break end
    end
    local fmt = type(release.format) == "string" and release.format:lower() or ""
    local FORMAT = { epub = 60, kepub = 40, azw3 = 40, mobi = 30, fb2 = 30, pdf = -150, djvu = -150, cbz = -150, cbr = -150 }
    score = score + (FORMAT[fmt] or 0)
    local exact = title_exact and (author_ok or #surnames == 0) and lang_ok ~= "no"
        and not about and not more and fmt == "epub"
    return { score = score, exact = exact }
end

-- Z-Library, through zlibrary.koplugin (ZlibraryKO, AGPL-3.0): its own code
-- does the talking -- mirrors, bot checks, logins are its business. Reached
-- through package.loaded, which is where a loaded plugin's modules live;
-- every call is guarded, so a changed plugin means "unavailable", never a
-- crash. Searching needs no account; downloading does (signed in under
-- Bookbridge > Z-Library).
SRC.DEF.zlibrary = {
    label = "Z-Library",
    credit = "zlibrary.koplugin by ZlibraryKO (AGPL-3.0)",
    configured = function(self)
        return CO.module("zlibrary.api") ~= nil and CO.module("zlibrary.config") ~= nil
    end,
    missing = function(self)
        local state = self:companionState("zlibrary")
        if state.installed and state.disabled then return _("Z-Library is installed but disabled (Bookbridge > Z-Library > Enable).") end
        if state.installed then return _("Z-Library is installed -- restart KOReader to use it.") end
        return _("Install the Z-Library plugin first (Bookbridge > Z-Library > Install).")
    end,
    -- the two words after the name in Settings > Sources
    short_missing = function(self)
        local state = self:companionState("zlibrary")
        if state.installed and state.disabled then return _("disabled") end
        if state.installed then return _("restart needed") end
        return _("not installed")
    end,
    -- installed, waiting for KOReader's restart: worth saying even when
    -- another source found files (it was just set up and is expected)
    pending = function(self)
        local state = self:companionState("zlibrary")
        return state.installed and not state.disabled
    end,
    session = function()
        local Config = CO.module("zlibrary.config")
        local ok, s = pcall(function() return Config.getUserSession() end)
        if ok and type(s) == "table" and s.user_id and s.user_id ~= "" and s.user_key and s.user_key ~= "" then
            return s.user_id, s.user_key
        end
        return nil
    end,
    search = function(self, query)
        local Api = CO.module("zlibrary.api")
        local src = SRC.DEF.zlibrary
        local uid, key = src.session()
        local Trapper = require("ui/trapper")
        local completed, res = Trapper:dismissableRunInSubprocess(function()
            local ok, r = pcall(Api.search, query, uid, key, nil, nil, nil, 1)
            if not ok then return { error = "plugin: " .. tostring(r) } end
            if type(r) ~= "table" then return { error = "plugin: no answer" } end
            -- only plain values cross back from the subprocess
            local out = { error = r.error and tostring(r.error) or nil, results = {} }
            for _unused, b in ipairs(type(r.results) == "table" and r.results or {}) do
                out.results[#out.results + 1] = {
                    id = tostring(b.id or ""), hash = tostring(b.hash or ""),
                    title = type(b.title) == "string" and b.title or nil,
                    author = type(b.author) == "string" and b.author or nil,
                    format = type(b.format) == "string" and b.format or nil,
                    size = type(b.size) == "string" and b.size or (type(b.size) == "number" and tostring(b.size)) or nil,
                    year = (type(b.year) == "string" or type(b.year) == "number") and tostring(b.year) or nil,
                    lang = type(b.lang) == "string" and b.lang or nil,
                    cover = type(b.cover) == "string" and b.cover or nil,
                    href = type(b.href) == "string" and b.href or nil,
                }
            end
            return out
        end, T(_("Searching Z-Library for %1..."), query))
        if not completed then return nil, nil, true end
        if type(res) ~= "table" then return nil, _("Z-Library unavailable -- its plugin may have changed; update both.") end
        res.results = type(res.results) == "table" and res.results or {}
        if res.error and #res.results == 0 then
            if res.error:match("^plugin:") then
                debugLog("[zlibrary] " .. res.error)
                return nil, _("Z-Library unavailable -- its plugin may have changed; update both.")
            end
            return nil, res.error
        end
        local releases = {}
        for _unused, b in ipairs(res.results) do
            if b.id ~= "" and b.hash ~= "" then
                local fmt = b.format and b.format:lower()
                if fmt == "n/a" then fmt = nil end
                releases[#releases + 1] = {
                    title = SRC.releaseTitle(b.author, b.title),
                    book_title = b.title,
                    format = fmt,
                    indexer = "Z-Library",
                    source = "zlibrary",
                    zl_id = b.id, zl_hash = b.hash,
                    annas_author = (b.author and b.author ~= "Unknown Author") and b.author or nil,
                    size = (b.size and b.size ~= "N/A") and b.size or nil,
                    year = (b.year and b.year ~= "N/A") and b.year or nil,
                    language = (b.lang and b.lang ~= "N/A") and b.lang or nil,
                    cover_url = b.cover,
                    extra = {},
                }
            end
        end
        return releases
    end,
    fetchUrl = function(self, release)
        local Api = CO.module("zlibrary.api")
        local src = SRC.DEF.zlibrary
        local uid, key = src.session()
        if not uid then
            return nil, _("Downloading from Z-Library needs your account: sign in under Bookbridge > Z-Library > Settings > Set credentials.")
        end
        local Trapper = require("ui/trapper")
        local completed, res = Trapper:dismissableRunInSubprocess(function()
            local ok, r = pcall(Api.getDownloadLink, uid, key, release.zl_id, release.zl_hash)
            if not ok then return { error = "plugin: " .. tostring(r) } end
            if type(r) ~= "table" then return { error = "plugin: no answer" } end
            return { error = r.error and tostring(r.error) or nil, url = type(r.download_link) == "string" and r.download_link or nil }
        end, _("Asking Z-Library for the file..."))
        if not completed then return nil, nil, true end
        if type(res) ~= "table" or (res.error and res.error:match("^plugin:")) then
            debugLog("[zlibrary] " .. tostring(res and res.error))
            return nil, _("Z-Library unavailable -- its plugin may have changed; update both.")
        end
        if not res.url then return nil, res.error or _("Z-Library gave no download link.") end
        return res.url
    end,
    -- its own downloader: it sends the session cookie and a referer the
    -- mirror expects, writes to its own temp file and renames when done
    tempPath = function(save_path)
        local Api = CO.module("zlibrary.api")
        local ok, p = pcall(function() return Api.getDownloadTempPath(save_path) end)
        return (ok and type(p) == "string") and p or (save_path .. ".downloading")
    end,
    download = function(self, url, save_path)
        local Api = CO.module("zlibrary.api")
        local Config = CO.module("zlibrary.config")
        local src = SRC.DEF.zlibrary
        local uid, key = src.session()
        local ok_base, base = pcall(function() return Config.getBaseUrl() end)
        local ok, r = pcall(Api.downloadBook, url, save_path, uid, key, ok_base and base or nil, nil)
        if not ok then return nil, "plugin: " .. tostring(r) end
        if type(r) ~= "table" then return nil, "plugin: no answer" end
        if r.success then return true end
        return nil, r.error and tostring(r.error) or _("Download failed.")
    end,
}

-- Anna's Archive (today through the annas-archive-api helper; a member key
-- alone comes next). Dead-mirror recovery lives here: see mirror-watch.js
-- in annas-archive-api for why it's on demand, not in the background.
SRC.DEF.annasarchive = {
    label = "Anna's Archive",
    credit = "Anna's Archive, with your own member key (no server needed)",
    configured = function(self)
        return (self.annas_url ~= nil and self.annas_url ~= "") or (self.annas_download_key ~= nil and self.annas_download_key ~= "")
    end,
    missing = function(self) return _("Anna's Archive isn't set up: add your key under Settings > Connections > Anna's Archive.") end,
    search = function(self, query)
        local attempt = 0
        while true do
            local results, _code, err, err_code = self:annasSearch(query)
            if err == _("Cancelled.") then return nil, nil, true end
            -- (direct from the reader, AA.search has already tried every
            -- domain: no second round; the helper reports one domain)
            local via_helper = self.annas_url ~= nil and self.annas_url ~= ""
            if err_code == "MIRROR_DOWN" and not via_helper then
                return nil, _("Anna's Archive isn't answering on any of its domains right now.")
            end
            if err_code == "MIRROR_DOWN" and attempt < 3 then
                attempt = attempt + 1
                local r = self:annasMirrorRefresh()
                if r and r.switched then
                    UIManager:show(InfoMessage:new{
                        text = T(_("Anna's Archive mirror was down -- switched to annas-archive.%1, searching again..."), r.activeTld),
                        timeout = 2,
                    })
                elseif not (r and not r.allDead) then
                    return nil, _("Anna's Archive is unreachable right now.")
                end
            elseif results then
                local releases = {}
                for _unused, r in ipairs(results) do releases[#releases + 1] = annasResultToRelease(r) end
                return releases
            else
                return nil, err or _("Anna's Archive search failed.")
            end
        end
    end,
    fetchUrl = function(self, release)
        local url, _code, err = self:annasFetchDownloadUrl(release.md5)
        if err == _("Cancelled.") then return nil, nil, true end
        if not url then return nil, err or _("No download URL returned.") end
        return url
    end,
    isbn = true,   -- (an ISBN hint is fetched after the download)
}

-- A connected Shelfmark server's own release search (Prowlarr and the
-- rest). What it finds is requested, not downloaded here.
SRC.DEF.shelfmark = {
    label = "Shelfmark",
    credit = "your Shelfmark server",
    configured = function(self)
        return self.server_url ~= nil and self.server_url ~= ""
    end,
    missing = function(self) return _("No Shelfmark server is connected.") end,
    -- (words only: see search below)
    sitsOut = function(self, book)
        return not (book and book.provider and book.provider ~= "" and book.provider_id and book.provider_id ~= "")
    end,
    search = function(self, query, book, manual_query)
        -- Shelfmark finds files for a book picked in its catalogue (provider
        -- + id); typed words alone it refuses ("Parameters 'provider' and
        -- 'book_id' are required"). "Files from your sources" and the
        -- Ledger's "Get it" come with words only: the other sources take
        -- those, and Shelfmark's catalogue is the search that came before.
        if not (book and book.provider and book.provider ~= "" and book.provider_id and book.provider_id ~= "") then
            return nil, nil, nil, true
        end
        local qs = {
            "provider=" .. socketurl.escape(book.provider or ""),
            "book_id=" .. socketurl.escape(book.provider_id or ""),
            "content_type=ebook",
        }
        if book.title then table.insert(qs, "title=" .. socketurl.escape(book.title)) end
        local author = describeAuthor(book)
        if author ~= "" then table.insert(qs, "author=" .. socketurl.escape(author)) end
        if manual_query and manual_query ~= "" then
            table.insert(qs, "manual_query=" .. socketurl.escape(manual_query))
        end
        -- Anna's Archive, when Bookbridge asks it itself (its own source):
        -- not again through Shelfmark, whose route to it starts a headless
        -- browser for a bot check -- 25 of the 29 s a search took on Matt's
        -- Kindle, for results already in the list. Shelfmark's other
        -- release sources (Prowlarr, IRC, ...) are asked one by one instead.
        local only
        if SRC.enabled(self, "annasarchive") and SRC.DEF.annasarchive.configured(self) then
            only = self:shelfmarkOtherSources()
            if only and #only == 0 then return nil, nil, nil, true end   -- (nothing else to ask)
        end
        local all, errors = {}, {}
        for _unused, src in ipairs(only or { false }) do
            local path = "/api/releases?" .. table.concat(qs, "&") .. (src and ("&source=" .. socketurl.escape(src)) or "")
            -- Longer than apiRequest's default: a release search that needs
            -- a fresh bot-challenge solve on the server can take a couple of
            -- minutes (Shelfmark's own budget is 300 s). The dialog is
            -- dismissable, so nobody is trapped.
            local resp, code, err = self:apiRequest("GET", path, nil,
                only and _("Asking Shelfmark's release sources...") or _("Asking Shelfmark's release sources (can take a couple of minutes)..."), 30, 150)
            if err == _("Cancelled.") then return nil, nil, true end
            if err then
                errors[#errors + 1] = err
            elseif code ~= 200 or not resp or not resp.releases then
                errors[#errors + 1] = (resp and (resp.message or resp.error)) or _("Release search failed.")
            else
                for _u2, r in ipairs(resp.releases) do all[#all + 1] = r end
            end
        end
        if #all == 0 and #errors > 0 then return nil, table.concat(errors, "; ") end
        return all
    end,
}

-- What a source's search may learn that the reader keeps: logins, Anna's
-- Archive's session and working domain, Shelfmark's source list.
SRC.STATE = { "session_cookie", "_shelfmark_login_rejected", "annas_session", "annas_mirrors", "annas_tld", "_sm_sources" }

-- Several sources at once, each in its own process: the list waits for the
-- slowest, not for the sum (Matt's Kindle, 2026-10-07: Anna's Archive 5 s
-- then Shelfmark 5 s, one after the other, when Z-Library didn't have the
-- book). In a process of its own a source's search runs as it would in the
-- reader -- Trapper, unwrapped there, simply runs the request -- and sends
-- back its results and what it learned (SRC.STATE), which only the reader
-- saves. Returns { { got =, err =, skipped = }, ... } in the order of ids,
-- or nil, true when dismissed.
function SRC.searchTogether(self, ids, query, book, manual_query)
    local ffiutil = require("ffi/util")
    local buffer = require("string.buffer")
    local Trapper = require("ui/trapper")
    local labels = {}
    for _unused, id in ipairs(ids) do labels[#labels + 1] = SRC.DEF[id].label end
    local completed, answers = Trapper:dismissableRunInSubprocess(function()
        local kids = {}
        for i, id in ipairs(ids) do
            local pid, fd = ffiutil.runInSubProcess(function(_pid, write_fd)
                local before = {}
                for _u, k in ipairs(SRC.STATE) do before[k] = buffer.encode({ v = self[k] }) end
                self.saveAllSettings = function() end   -- (the reader saves, once it has the answer)
                local ok, got, err, _cancelled, skipped = pcall(SRC.DEF[id].search, self, query, book, manual_query)
                local out = { got = ok and got or nil, skipped = ok and skipped and true or nil,
                    err = (not ok and ("failed: " .. tostring(got))) or (err and tostring(err)) or nil, state = {} }
                for _u, k in ipairs(SRC.STATE) do
                    if buffer.encode({ v = self[k] }) ~= before[k] then out.state[#out.state + 1] = { k = k, v = self[k] } end
                end
                local okE, s = pcall(buffer.encode, out)
                if not okE then s = buffer.encode({ err = "unreadable answer: " .. tostring(s) }) end
                ffiutil.writeToFD(write_fd, s, true)
            end, true)
            kids[i] = { pid = pid, fd = fd }
        end
        local out = {}
        for i, kid in ipairs(kids) do
            local data = kid.pid and kid.fd and ffiutil.readAllFromFD(kid.fd) or ""
            if kid.pid then
                for _u = 1, 100 do
                    if ffiutil.isSubProcessDone(kid.pid) then break end
                    ffiutil.usleep(20000)
                end
            end
            local ok, t = pcall(buffer.decode, data)
            out[i] = (ok and type(t) == "table") and t or { err = kid.pid and "no answer" or "couldn't start" }
        end
        return out
    end, T(_("Searching %1..."), table.concat(labels, ", ")))
    if not completed then return nil, true end
    answers = type(answers) == "table" and answers or {}
    local save = false
    for _unused, a in ipairs(answers) do
        for _u, s in ipairs(type(a.state) == "table" and a.state or {}) do
            self[s.k] = s.v
            if s.k:match("^annas_") then save = true end
        end
        a.state = nil
    end
    if save then self:saveAllSettings() end
    return answers
end

-- Shelfmark's enabled release sources other than its direct downloads
-- (Anna's Archive and the like), for ebooks: { "prowlarr", ... }. Asked
-- once a session; nil when Shelfmark doesn't say (then all are searched).
function Bookbridge:shelfmarkOtherSources()
    if self._sm_sources ~= nil then return self._sm_sources or nil end
    local resp, code = self:apiRequest("GET", "/api/release-sources", nil, _("Asking Shelfmark..."), 10, 20)
    local out
    if code == 200 and type(resp) == "table" then
        out = {}
        for _unused, s in ipairs(resp) do
            local types = type(s) == "table" and type(s.supported_content_types) == "table" and s.supported_content_types or { "ebook" }
            local ebooks = false
            for _u2, t in ipairs(types) do if t == "ebook" then ebooks = true end end
            if type(s) == "table" and s.enabled == true and type(s.name) == "string" and s.name ~= "direct_download" and ebooks then
                out[#out + 1] = s.name
            end
        end
    end
    -- Remembered for the session only when Shelfmark answered: a cancel or a
    -- timeout stored as "doesn't say" sent every later search down the
    -- ask-everything path (direct_download's ~25 s bot check) until restart.
    if out or (type(code) == "number" and code ~= 200) then self._sm_sources = out or false end
    return out
end

-- Enabled sources, in the chosen order (unknown ids dropped, new ones
-- appended, so an old setting keeps working after a source is added).
function SRC.order(self)
    local seen, out = {}, {}
    for _unused, id in ipairs(type(self.sources_order) == "table" and self.sources_order or {}) do
        if SRC.DEF[id] and not seen[id] then seen[id] = true; out[#out + 1] = id end
    end
    for _unused, id in ipairs(SRC.ALL) do
        if not seen[id] then seen[id] = true; out[#out + 1] = id end
    end
    return out
end

function SRC.enabled(self, id)
    if type(self.sources_enabled) ~= "table" then return true end
    return self.sources_enabled[id] ~= false
end
-- ===== SRC end =====

-- Straight to the sources with a title and author (no Shelfmark in
-- between): what "Find a book" does without a server, and what the Reading
-- Ledger's "Get it" calls. Inside Trapper:wrap.
function Bookbridge:getBook(title, author)
    local book = { title = title ~= "" and title or nil, authors = (author and author ~= "") and { author } or nil }
    self:browseReleases(book, nil)
end

function Bookbridge:sourcesInOrder()
    local out = {}
    for _unused, id in ipairs(SRC.order(self)) do
        if SRC.enabled(self, id) then out[#out + 1] = id end
    end
    return out
end

-- Is any enabled source ready to answer? (The Ledger asks.)
function Bookbridge:sourcesConfigured()
    for _unused, id in ipairs(self:sourcesInOrder()) do
        if SRC.DEF[id].configured(self) then return true end
    end
    return false
end

function Bookbridge:sourcesSummary()
    local names = {}
    for _unused, id in ipairs(self:sourcesInOrder()) do
        if SRC.DEF[id].configured(self) then names[#names + 1] = SRC.DEF[id].label end
    end
    return #names > 0 and table.concat(names, " · ") or _("None set up")
end

-- Settings > Sources: on/off and order per source, and whether to stop at
-- the first one that has results.
function Bookbridge:showSourcesDialog()
    local ButtonDialog = require("ui/widget/buttondialog")
    local dlg
    local order = SRC.order(self)
    local buttons = {}
    local function reopen() UIManager:close(dlg); self:saveAllSettings(); self:showSourcesDialog() end
    -- what the last connection check found (Status & setup's cache), so a
    -- key that was refused doesn't read as ready here
    local checks = self._status_checks
    if checks and os.time() - (checks.at or 0) > STATUS_CHECK_MAX_AGE then checks = nil end
    local refused = { annasarchive = checks and checks.annas and checks.annas.state == "token" and _("key rejected") }
    for i, id in ipairs(order) do
        local src = SRC.DEF[id]
        local on = SRC.enabled(self, id)
        local ready = src.configured(self)
        local note = not ready and (src.short_missing and src.short_missing(self) or _("not set up")) or refused[id]
        buttons[#buttons + 1] = {
            { text = (on and "\u{2611} " or "\u{2610} ") .. src.label .. (note and ("  (" .. note .. ")") or ""),
              align = "left",
              callback = function()
                  self.sources_enabled = type(self.sources_enabled) == "table" and self.sources_enabled or {}
                  self.sources_enabled[id] = not on
                  reopen()
              end },
            -- (no arrow where it can't move: a blank keeps the columns in line)
            { text = i > 1 and "\u{25B2}" or " ", enabled = i > 1, callback = function()
                  order[i], order[i - 1] = order[i - 1], order[i]
                  self.sources_order = order
                  reopen()
              end },
            { text = i < #order and "\u{25BC}" or " ", enabled = i < #order, callback = function()
                  order[i], order[i + 1] = order[i + 1], order[i]
                  self.sources_order = order
                  reopen()
              end },
        }
    end
    buttons[#buttons + 1] = { { text = (self.sources_stop_exact and "\u{2611} " or "\u{2610} ") .. _("Stop at the first source that has the exact book"),
        align = "left",
        callback = function() self.sources_stop_exact = not self.sources_stop_exact; reopen() end } }
    buttons[#buttons + 1] = { { text = (self.sources_stop_first and "\u{2611} " or "\u{2610} ") .. _("Stop at the first source that has results"),
        align = "left",
        callback = function() self.sources_stop_first = not self.sources_stop_first; reopen() end } }
    buttons[#buttons + 1] = { { text = _("Close"), callback = function() UIManager:close(dlg) end } }
    dlg = ButtonDialog:new{
        title = _("Sources, in the order they're asked") .. "\n" .. _("Z-Library: zlibrary.koplugin by ZlibraryKO. Anna's Archive: your own key. Shelfmark: your server, if any."),
        buttons = buttons,
    }
    UIManager:show(dlg)
end


-- Entry point for finding a book's file: the enabled sources in the
-- reader's order (Settings > Sources), results merged and sorted below.
-- A source that has the book itself (SRC.match's exact: title, author,
-- language, EPUB) ends the search there -- Matt, 2026-10-07: "If it finds
-- the exact book needed, it stops at that engine"; the list then offers the
-- rest. opts.all asks every source regardless.
-- caller_menu, when given, is closed here rather than by the caller --
-- see the identical note on doSearch's own caller_menu.
function Bookbridge:browseReleases(book, manual_query, caller_menu, opts)
    if caller_menu then UIManager:close(caller_menu) end
    opts = opts or {}
    local query = (manual_query and manual_query ~= "") and manual_query or defaultReleaseQuery(book)
    local releases, tried, errors, notes, rest = {}, {}, {}, {}, {}
    local shelfmark_sat_out, stopped = false, nil
    -- the sources that can answer, in order; the others explained
    local ready = {}
    for _unused, id in ipairs(self:sourcesInOrder()) do
        local src = SRC.DEF[id]
        if src.configured(self) and src.sitsOut and src.sitsOut(self, book) then
            -- (Shelfmark, given words only: not asked, so not named as searched)
            shelfmark_sat_out = shelfmark_sat_out or id == "shelfmark"
        elseif src.configured(self) then
            ready[#ready + 1] = id
        elseif src.missing then
            -- switched on but not ready. Awaiting a restart: always said.
            -- Not set up at all (no key, never installed): said only when
            -- nothing came back, where it explains the empty list -- not on
            -- every search that found files elsewhere.
            -- (most of these already start with the source's name)
            local msg = tostring(src.missing(self))
            local line = msg:sub(1, #src.label) == src.label and msg or (src.label .. ": " .. msg)
            if src.pending and src.pending(self) then errors[#errors + 1] = line else notes[#notes + 1] = line end
        end
    end
    -- "Also ask <the rest>": the sources already asked keep their answers and
    -- are not asked again (it used to start over -- the first source's search
    -- repeated, and Shelfmark's can take minutes).
    local asked = {}
    local carry = opts.carry
    if carry and carry.query == query then
        for _u5, r in ipairs(carry.releases) do releases[#releases + 1] = r end
        for _u5, label in ipairs(carry.tried) do tried[#tried + 1] = label end
        local left = {}
        for _u5, id in ipairs(ready) do
            if carry.asked[id] then asked[id] = true else left[#left + 1] = id end
        end
        ready = left
    end
    local function take(id, got, err, skipped)
        local src = SRC.DEF[id]
        asked[id] = true
        if skipped then
            -- (Shelfmark, given words only: not asked, so not named as searched)
            shelfmark_sat_out = shelfmark_sat_out or id == "shelfmark"
            return
        end
        tried[#tried + 1] = src.label
        if type(got) == "table" then
            for _u2, r in ipairs(got) do releases[#releases + 1] = r end
        elseif err then
            errors[#errors + 1] = src.label .. ": " .. tostring(err)
        end
        if opts.all or stopped then return end
        if #releases > 0 and self.sources_stop_first then stopped = src.label end
        if not stopped and self.sources_stop_exact and type(got) == "table" then
            for _u4, r in ipairs(got) do
                if SRC.match(r, book, self.hardcover_language).exact then stopped = src.label; break end
            end
        end
    end
    -- The first source alone (Z-Library answers in a second and usually
    -- has the book); without the book, the rest at once.
    local i = 1
    while i <= #ready and not stopped do
        if i > 1 and #ready - i >= 1 then
            local together = {}
            for j = i, #ready do together[#together + 1] = ready[j] end
            local answers, cancelled = SRC.searchTogether(self, together, query, book, manual_query)
            if cancelled then return end
            for j, id in ipairs(together) do
                local a = answers[j] or {}
                take(id, a.got, a.err, a.skipped)
            end
            i = #ready + 1
        else
            local got, err, cancelled, skipped = SRC.DEF[ready[i]].search(self, query, book, manual_query)
            if cancelled then return end
            take(ready[i], got, err, skipped)
            i = i + 1
        end
    end
    for j = i, #ready do rest[#rest + 1] = SRC.DEF[ready[j]].label end
    self._releases_carry = #rest > 0 and { query = query, releases = releases, tried = tried, asked = asked } or nil
    if #releases == 0 then
        for _u3, n in ipairs(notes) do errors[#errors + 1] = n end
    end
    if #tried == 0 and shelfmark_sat_out then
        UIManager:show(InfoMessage:new{
            text = _("Shelfmark finds files for a book picked in its catalogue: use Search & request a book, then tap the book."),
        })
        return
    end
    if #tried == 0 then
        -- (a source that is ready but switched off is the likelier reason)
        local off = {}
        for _unused, id in ipairs(SRC.order(self)) do
            if not SRC.enabled(self, id) and SRC.DEF[id].configured(self) then off[#off + 1] = SRC.DEF[id].label end
        end
        self:showResilientConfirmBox{
            text = #off > 0 and T(_("%1 is turned off in Settings > Sources, and no other source is set up."), table.concat(off, ", "))
                or _("No book source is set up yet.\n\nInstall the Z-Library plugin, add an Anna's Archive key, or connect a Shelfmark server -- Settings > Sources shows what's on."),
            ok_text = _("Sources"),
            ok_callback = function() self:showSourcesDialog() end,
        }
        return
    end
    if #rest > 0 then debugLog("[sources] stopped at " .. tostring(stopped) .. "; not asked: " .. table.concat(rest, ", ")) end
    self:browseReleasesContinue(book, manual_query, releases, errors, tried, rest)
end

-- Best match first (SRC.match: title, author, language, format), then the
-- reader's source order (Settings > Sources), then download counts, then
-- the order they arrived in (a plain table.sort isn't stable, so the
-- original index is the final tiebreaker).
function Bookbridge:sortReleases(releases, book)
    -- (how a release is scored: SRC.match, with the reasons)
    for _, r in ipairs(releases) do
        r.title = decodeHtmlEntities(r.title)
        if r.book_title then r.book_title = decodeHtmlEntities(r.book_title) end
    end
    -- the reader's source order breaks ties (Settings > Sources): with the
    -- same match, the preferred source's copy comes first
    local source_rank = {}
    for i, id in ipairs(self:sourcesInOrder()) do source_rank[id] = i end
    for i, r in ipairs(releases) do
        r._orig_index = i
        local m = SRC.match(r, book, self.hardcover_language)
        r._relevance = m.score
        r.exact_match = m.exact or nil
        r._source_rank = source_rank[r.source] or source_rank.shelfmark or 99
    end
    table.sort(releases, function(a, b)
        if a._relevance ~= b._relevance then return a._relevance > b._relevance end
        if a._source_rank ~= b._source_rank then return a._source_rank < b._source_rank end
        -- Grabs as the last tiebreaker before falling back to the server's
        -- own ordering -- among otherwise-equal candidates, the one more
        -- people have actually grabbed is the better bet, and it's the only
        -- volume/reliability signal usenet releases carry at all (see the
        -- note on describeRelease).
        local a_grabs = (a.extra and tonumber(a.extra.grabs)) or 0
        local b_grabs = (b.extra and tonumber(b.extra.grabs)) or 0
        if a_grabs ~= b_grabs then return a_grabs > b_grabs end
        return a._orig_index < b._orig_index
    end)
    local top = {}
    for i, r in ipairs(releases) do
        if i <= 5 then top[#top + 1] = string.format("%d %s%s [%s %s %s]", r._relevance, r.exact_match and "= " or "",
            tostring(r.title), tostring(r.source), tostring(r.format), tostring(r.language)) end
        r._orig_index = nil
        r._relevance = nil
        r._source_rank = nil
    end
    debugLog("[sources] top: " .. table.concat(top, " | "))
end

function Bookbridge:browseReleasesContinue(book, manual_query, releases, errors, tried, rest)
    releases = releases or {}
    if #releases == 0 then
        local where = table.concat(tried or {}, ", ")
        local detail = (errors and #errors > 0) and ("\n\n" .. table.concat(errors, "\n")) or ""
        local shelfmark_on = SRC.DEF.shelfmark.configured(self) and SRC.enabled(self, "shelfmark")
        -- (a plain request names a book from Shelfmark's catalogue: provider
        -- + id. Words only -- "Files from your sources", the Ledger's "Get
        -- it" -- it refuses: "book_data missing required field(s): author,
        -- provider, provider_id")
        local picked = book and book.provider and book.provider ~= "" and book.provider_id and book.provider_id ~= ""
        if shelfmark_on and picked then
            -- the server can keep looking: a plain request
            UIManager:show(InfoMessage:new{
                text = T(_("Nothing found on %1. You can still submit a plain request and let Shelfmark keep looking."), where) .. detail,
                timeout = 4,
            })
            self:confirmBookLevelRequest(book)
            return
        end
        local hint = shelfmark_on and ("\n\n" .. _("To have Shelfmark look for it, use Search & request a book and tap the book.")) or ""
        UIManager:show(InfoMessage:new{
            text = T(_("Nothing found on %1 for \"%2\"."), where, truncate(defaultReleaseQuery(book), 80) or "?") .. hint .. detail,
        })
        return
    end

    self:sortReleases(releases, book)

    -- A source that couldn't answer is named above the list (a couple of
    -- seconds, no tap): "Z-Library: restart KOReader to use it" explains a
    -- list that is Anna's Archive only.
    if errors and #errors > 0 then
        UIManager:show(InfoMessage:new{ text = table.concat(errors, "\n"), timeout = 4 })
    end

    -- Prowlarr/indexer search is title-only by Shelfmark's own design (see
    -- the comment above browseReleases()) -- it never gets an author or
    -- format term, no matter what this plugin sends. Client-side relevance
    -- sort is the mitigation for that, but for a common/ambiguous title
    -- (many books literally called "The Stand") it can't distinguish a
    -- same-titled unrelated book. manual_query is the one real override,
    -- so it's offered here as an explicit opt-in action rather than done
    -- automatically -- automatically qualifying every search this way
    -- would reintroduce the exact AND-indexer breakage Shelfmark reverted.
    local item_table = {
        { text = _("\xE2\x9C\x8E Custom search query..."), is_custom_query = true }, -- "✎ ..."
    }
    -- found at an earlier source: the ones not asked, a tap away
    if rest and #rest > 0 then
        table.insert(item_table, { text = "\u{2026} " .. T(_("Also ask %1"), table.concat(rest, ", ")), is_ask_rest = true })
    end
    -- Not "for _, release" -- that shadows gettext's _() for the rest of
    -- this loop body, which calls it in the fallback branch below (found
    -- by an audit for this exact pattern, not hit by any release seen so
    -- far in practice: every real Prowlarr release title has been
    -- truthy, so the or _("Untitled release") fallback never fired
    -- during testing -- but a release genuinely missing a title would
    -- have crashed with "attempt to call a number value").
    -- mandatory (a right-aligned secondary column) forces the row into a
    -- single fixed-height line regardless of multilines_forced -- confirmed
    -- live, long titles were truncating to "..." even with that flag set.
    -- Folding the format/source/size line into text itself, bold title
    -- plus " | "-joined metrics flowing naturally, matches
    -- formatBookRowText's own style (see the note there) -- multilines
    -- applies cleanly once nothing else shares the row.
    for _idx, release in ipairs(releases) do
        local title_text = PTF_HEADER .. PTF_BOLD_START
            .. (truncate(release.title, 300) or _("Untitled release")) .. PTF_BOLD_END
        local meta = describeRelease(release)
        if meta ~= "" then title_text = title_text .. " | " .. meta end
        table.insert(item_table, {
            text = title_text,
            release_data = release,
            cover_path = book.cover_path,
        })
    end

    -- book.cover_path may already be set (e.g. arriving here from a search
    -- result whose page was already prefetched) -- only fetch if it isn't,
    -- so re-opening this same book's releases doesn't redownload its cover.
    if not book.cover_path then
        self:prefetchCovers({ book })
        for _, item in ipairs(item_table) do
            item.cover_path = book.cover_path
        end
    end

    -- The default query (title + author, sent automatically -- see
    -- defaultReleaseQuery) isn't flagged as "custom"; only a query that's
    -- actually been hand-edited via "Custom search query..." is.
    local menu_title = T(_("Releases for: %1"), truncate(book.title, 40) or _("this book"))
    if manual_query and manual_query ~= "" and manual_query ~= defaultReleaseQuery(book) then
        menu_title = menu_title .. _(" (custom query)")
    end

    local releases_menu
    releases_menu = Menu:new{
        title = menu_title,
        item_table = item_table,
        multilines_forced = true,
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        onMenuSelect = function(_menu_self, item)
            -- releases_menu is deliberately NOT closed here any more. The
            -- detail dialog opens on top of it, so "Back" is just closing
            -- that dialog -- the list underneath keeps its scroll position,
            -- page and already-downloaded covers, because nothing re-runs
            -- updateItems (which is also what stops attachCoverSupport from
            -- re-fetching every cover on the way back). The commit paths
            -- close it themselves, via the caller_menu passed below.
            --
            -- This callback runs synchronously on the main UI thread,
            -- outside any Trapper:wrap, so an error here isn't even
            -- reaching Trapper's own swallow-and-warn -- xpcall +
            -- debug.traceback is what actually gets a real traceback into
            -- shelfmark-debug.log if something ever does throw here,
            -- instead of a silent drop back to the previous screen with
            -- nothing in any log. (The actual root cause behind the
            -- disappearing-UI reports turned out to be external -- see
            -- showResilientConfirmBox -- but this stays as a genuine safety
            -- net for anything that does throw a real Lua error here.)
            local ok, err = xpcall(function()
                if item.is_custom_query then
                    self:promptCustomReleaseQuery(book, manual_query, releases_menu)
                elseif item.is_ask_rest then
                    local Trapper = require("ui/trapper")
                    Trapper:wrap(function() self:browseReleases(book, manual_query, releases_menu, { all = true, carry = self._releases_carry }) end)
                else
                    self:confirmReleaseRequest(book, item.release_data, releases_menu)
                end
            end, debug.traceback)
            if not ok then
                debugLog("onMenuSelect (release) ERROR: " .. tostring(err))
                UIManager:show(InfoMessage:new{
                    text = _("Something went wrong opening that release. Details were logged."),
                })
            end
        end,
    }
    attachCoverSupport(releases_menu, self)
    UIManager:show(releases_menu)
end

-- Opens an editable query box (pre-filled with title + author) and re-runs
-- browseReleases with it as Shelfmark's manual_query -- the raw string is
-- sent to indexers verbatim instead of Shelfmark's default title-only
-- search, so this is the way to actually get an author (or anything else,
-- e.g. "epub") into what Prowlarr searches for.
-- Shared shape for all four Hardcover actions below: ask for a title/name,
-- search, show exactly what matched, and only write on explicit
-- confirmation -- see the section note above doHardcoverGraphQL for why
-- nothing here happens without that confirmation step.
function HC.promptHardcoverText(title, hint, on_confirm)
    local InputDialog = require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new{
        title = title,
        input_hint = hint,
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("Search"),
                    is_enter_default = true,
                    callback = function()
                        local text = dialog:getInputText()
                        UIManager:close(dialog)
                        if text and text:gsub("%s", "") ~= "" then
                            -- Without this wrap, on_confirm's own network calls
                            -- (hardcoverFindBook/FindAuthor, which use
                            -- Trapper:dismissableRunInSubprocess) run outside any
                            -- coroutine -- confirmed by reading ui/trapper.lua:
                            -- that silently degrades to a blocking, non-
                            -- cancelable synchronous call instead of the normal
                            -- dismissable progress dialog.
                            local Trapper = require("ui/trapper")
                            Trapper:wrap(function() on_confirm(text) end)
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Shared by the manual "Log a book..." menu flow and the long-press-on-cover
-- action below -- search, show exactly what matched, write only on explicit
-- confirmation. Must already be running inside a Trapper-wrapped coroutine
-- (both call sites ensure this).
function HC.confirmAndLogBookOnHardcover(self, title, author, status_id, status_label)
    local id, found_title, found_author, err = self:hardcoverFindBook(title, author)
    if not id then
        self:showServiceError(err or _("Search failed."))
        return
    end
    local ConfirmBox = require("ui/widget/confirmbox")
    local desc = found_author and T(_("\"%1\" by %2"), found_title, found_author) or found_title
    UIManager:show(ConfirmBox:new{
        text = T(_("Found %1 on Hardcover. Mark as %2?"), desc, status_label),
        ok_text = _("Mark as ") .. status_label,
        -- Wrapped even though this function's own body already runs inside a
        -- coroutine: the note above ("both call sites ensure this") holds for
        -- the body, not for this callback. A ConfirmBox callback fires from
        -- the UI loop later, by which point that coroutine has returned, so
        -- hardcoverSetStatus's fork had nothing to yield to and froze the UI
        -- for the length of the write.
        ok_callback = function()
            local Trapper = require("ui/trapper")
            Trapper:wrap(function()
                local ok, set_err = self:hardcoverSetStatus(id, status_id)
                UIManager:show(InfoMessage:new{
                    text = ok and T(_("Marked as %1 on Hardcover."), status_label) or (set_err or _("Failed to update Hardcover.")),
                    timeout = ok and 2 or nil,
                })
            end)
        end,
    })
end

-- Shared by the manual "Follow an author..." menu flow and the long-press
-- action below -- same search/confirm/write shape as the function above.
function HC.confirmAndFollowAuthorOnHardcover(self, author_name)
    local candidates, err = self:hardcoverFindAuthors(author_name)
    if not candidates then
        self:showServiceError(err or _("Search failed."))
        return
    end
    if #candidates == 0 then
        UIManager:show(InfoMessage:new{ text = _("No matching author found on Hardcover.") })
        return
    end

    local function followById(id, name)
        local Trapper = require("ui/trapper")
        Trapper:wrap(function()
            local ok, follow_err = self:hardcoverFollowAuthor(id)
            UIManager:show(InfoMessage:new{
                text = ok and T(_("Now following %1 on Hardcover."), name) or (follow_err or _("Failed to follow.")),
                timeout = ok and 2 or nil,
            })
        end)
    end

    -- A lone match keeps the old one-tap confirm; no point showing a
    -- single-row picker.
    if #candidates == 1 then
        local a = candidates[1]
        local ConfirmBox = require("ui/widget/confirmbox")
        UIManager:show(ConfirmBox:new{
            text = T(_("Found \"%1\" on Hardcover. Follow this author?"), a.name),
            ok_text = _("Follow"),
            ok_callback = function() followById(a.id, a.name) end,
        })
        return
    end

    -- Several matches: let the reader choose instead of guessing. The book
    -- count disambiguates the real author from summary/study-guide accounts
    -- that Hardcover's search ranks alongside them.
    local item_table = {}
    -- Not `for _, a` -- `_` is gettext, and shadowing it with the loop index
    -- would turn the _("...") calls just below into "call a number" errors.
    for _idx, a in ipairs(candidates) do
        local label = a.name
        if a.books_count and a.books_count > 0 then
            local count = a.books_count == 1
                and T(_("%1 book"), tostring(a.books_count))
                or T(_("%1 books"), tostring(a.books_count))
            label = T(_("%1  (%2)"), a.name, count)
        end
        item_table[#item_table + 1] = { text = label, author_id = a.id, author_name = a.name }
    end

    local menu
    menu = Menu:new{
        title = T(_("Authors matching \"%1\""), author_name),
        item_table = item_table,
        onMenuSelect = function(_menu_self, item)
            UIManager:close(menu)
            followById(item.author_id, item.author_name)
        end,
    }
    UIManager:show(menu)
end

-- Long-press-on-cover entry point (see registerFileDialogButtons below) --
-- the title is already known from the file itself, so this skips straight
-- to search+confirm with no typing at all.
function Bookbridge:promptHardcoverLogBookForFile(title, author, status_id, status_label)
    if not self.hardcover_token or self.hardcover_token == "" then
        UIManager:show(InfoMessage:new{ text = _("Set your Hardcover API token in Settings first.") })
        return
    end
    HC.confirmAndLogBookOnHardcover(self, title, author, status_id, status_label)
end

function Bookbridge:promptHardcoverFollowAuthor()
    if not self.hardcover_token or self.hardcover_token == "" then
        UIManager:show(InfoMessage:new{ text = _("Set your Hardcover API token in Settings first.") })
        return
    end
    HC.promptHardcoverText(_("Follow an author on Hardcover"), _("Author name"), function(name)
        HC.confirmAndFollowAuthorOnHardcover(self, name)
    end)
end

-- Long-press-on-cover entry point -- see promptHardcoverLogBookForFile above.
function Bookbridge:promptHardcoverFollowAuthorForFile(author_name)
    if not self.hardcover_token or self.hardcover_token == "" then
        UIManager:show(InfoMessage:new{ text = _("Set your Hardcover API token in Settings first.") })
        return
    end
    HC.confirmAndFollowAuthorOnHardcover(self, author_name)
end

-- Browses the lists the DEVICE OWNER's Hardcover account owns or follows,
-- read with the device's own hardcover_token from Settings -- the same
-- credential the author flows use. It deliberately does NOT go through the
-- Shelfmark server's Hardcover connection: on a shared server that connection
-- belongs to one person, so every Kindle was seeing the server owner's lists
-- instead of its own owner's. "Most popular" is the one intentionally global
-- view and still uses the server path (see the query="*" search above).
function Bookbridge:browseHardcoverLists()
    if not self.hardcover_token or self.hardcover_token == "" then
        UIManager:show(InfoMessage:new{ text = _("Set your Hardcover API token in Settings first.") })
        return
    end
    local lists, err = self:hardcoverListLists()
    if not lists then
        self:showServiceError(err or _("Couldn't load Hardcover lists."))
        return
    end
    if #lists == 0 then
        UIManager:show(InfoMessage:new{ text = _("No lists found -- create or follow some on hardcover.app first.") })
        return
    end

    local item_table = {}
    for i, l in ipairs(lists) do
        local label = l.name or _("Untitled list")
        if type(l.books_count) == "number" then
            label = T(_("%1 (%2)"), label, formatCount(l.books_count))
        end
        item_table[i] = {
            text = l.group and T(_("%1  [%2]"), label, l.group) or label,
            list_id = l.id,
            label = l.name,
            -- "status" (a shelf: Want to Read / Currently Reading / ...) or
            -- "list"; the renderer fetches each through its own query.
            kind = l.kind,
            status_id = l.status_id,
        }
    end

    local lists_menu
    lists_menu = Menu:new{
        title = _("Browse a Hardcover list"),
        item_table = item_table,
        multilines_forced = true,
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        onMenuSelect = function(_menu_self, item)
            local Trapper = require("ui/trapper")
            Trapper:wrap(function()
                self:browseHardcoverListBooks(item.list_id, item.label, 0, nil, lists_menu, item.kind, item.status_id)
            end)
        end,
    }
    UIManager:show(lists_menu)
end

-- Page size for browseHardcoverListBooks' "Load more" pagination.
HC.HARDCOVER_LIST_PAGE_SIZE = 25

-- Renders one list's books straight from Hardcover, mirroring
-- browseAuthorBibliography: same paginated menu, same cover prefetch, and a
-- tap hands the book to browseReleases exactly as an author's bibliography
-- does, so downloading from a list is unchanged from before.
function Bookbridge:browseHardcoverListBooks(list_id, list_name, offset, existing_books, caller_menu, kind, status_id)
    if caller_menu then UIManager:close(caller_menu) end

    -- A status shelf (Want to Read / Currently Reading / Read / DNF) is the
    -- device owner's user_books, not a list -- different query, same record
    -- shape, so everything below renders it identically.
    local new_books, total, resolved_name, err
    if kind == "status" and status_id then
        new_books, total, resolved_name, err = self:hardcoverShelfBooks(
            status_id, HC.HARDCOVER_LIST_PAGE_SIZE, offset or 0)
    else
        new_books, total, resolved_name, err = self:hardcoverListBooks(
            list_id, HC.HARDCOVER_LIST_PAGE_SIZE, offset or 0)
    end
    if not new_books then
        self:showServiceError(err or _("Couldn't load this list."))
        return
    end

    local books = existing_books or {}
    for _idx, book in ipairs(new_books) do
        table.insert(books, book)
    end

    if #books == 0 then
        UIManager:show(InfoMessage:new{ text = _("This list is empty.") })
        return
    end

    local first_page_books = {}
    for i = 1, math.min(#new_books, COVER_ITEMS_PER_PAGE) do
        first_page_books[i] = new_books[i]
    end
    self:prefetchCovers(first_page_books)

    local item_table = {}
    for i, book in ipairs(books) do
        item_table[i] = {
            text = formatBookRowText(book),
            book_data = book,
            cover_path = book.cover_path,
            cover_url = book.cover_url,
        }
    end
    if total and #books < total then
        item_table[#item_table + 1] = { text = _("-- Load more results --"), is_load_more = true }
    end

    local menu_title = T(_("%1 (%2)"), list_name or resolved_name or _("List"), #books)

    local list_menu
    list_menu = Menu:new{
        title = menu_title,
        item_table = item_table,
        multilines_forced = true,
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        onMenuSelect = function(_menu_self, item)
            local Trapper = require("ui/trapper")
            if item.is_load_more then
                Trapper:wrap(function()
                    self:browseHardcoverListBooks(list_id, list_name or resolved_name, #books, books, list_menu, kind, status_id)
                end)
            else
                Trapper:wrap(function()
                    self:browseReleases(item.book_data, defaultReleaseQuery(item.book_data), list_menu)
                end)
            end
        end,
    }
    attachCoverSupport(list_menu, self)
    UIManager:show(list_menu)
end

-- Fixed page size for browseAuthorBibliography's "Load more" pagination --
-- matches Hardcover's own documented per-page convention.
HC.HARDCOVER_BIBLIOGRAPHY_PAGE_SIZE = 25

-- Reads "who do I follow" fresh from Hardcover every time (see the note
-- above HC.doHardcoverListFollowedAuthors) -- no local list to keep in sync,
-- so a follow made here, on hardcover.app's own website, or via the
-- long-press "Follow Author" action all show up the same way.
function Bookbridge:browseFollowedAuthors()
    if not self.hardcover_token or self.hardcover_token == "" then
        UIManager:show(InfoMessage:new{ text = _("Set your Hardcover API token in Settings first.") })
        return
    end
    local authors, err = self:hardcoverListFollowedAuthors()
    if not authors then
        self:showServiceError(err or _("Couldn't load followed authors."))
        return
    end
    if #authors == 0 then
        UIManager:show(InfoMessage:new{ text = _("You're not following any authors yet -- use \"Follow an author...\" first.") })
        return
    end

    local item_table = {}
    for i, author in ipairs(authors) do
        item_table[i] = {
            text = author.books_count and T(_("%1  (%2 books)"), author.name, author.books_count) or author.name,
            author_id = author.id,
            author_name = author.name,
        }
    end

    local authors_menu
    authors_menu = Menu:new{
        title = _("Followed authors"),
        item_table = item_table,
        multilines_forced = true,
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        onMenuSelect = function(_menu_self, item)
            local Trapper = require("ui/trapper")
            Trapper:wrap(function()
                self:browseAuthorBibliography(item.author_id, item.author_name, 0, nil, authors_menu)
            end)
        end,
    }
    UIManager:show(authors_menu)
end

-- Mirrors doSearch's own accumulate-and-"Load more" idiom exactly (see
-- that function) so tapping a book here reaches browseReleases with the
-- exact same book_data shape a normal search result already carries --
-- title/authors/publish_year/display_fields/provider/provider_id, all
-- built by HC.doHardcoverAuthorBibliography to match what
-- describeBook/describeMetrics already expect.
-- caller_menu, when given, is closed here rather than by the caller before
-- invoking this -- see the identical note on doSearch's own caller_menu.
function Bookbridge:browseAuthorBibliography(author_id, author_name, offset, existing_books, caller_menu)
    if caller_menu then UIManager:close(caller_menu) end

    local new_books, total, resolved_name, err = self:hardcoverAuthorBibliography(
        author_id, HC.HARDCOVER_BIBLIOGRAPHY_PAGE_SIZE, offset or 0)
    if not new_books then
        self:showServiceError(err or _("Couldn't load this author's books."))
        return
    end

    local books = existing_books or {}
    for _, book in ipairs(new_books) do
        table.insert(books, book)
    end

    if #books == 0 then
        UIManager:show(InfoMessage:new{ text = _("No books found for this author.") })
        return
    end

    -- Only prefetch enough covers for the page shown first -- see the
    -- identical note in doSearch above.
    local first_page_books = {}
    for i = 1, math.min(#new_books, COVER_ITEMS_PER_PAGE) do
        first_page_books[i] = new_books[i]
    end
    self:prefetchCovers(first_page_books)

    local item_table = {}
    for i, book in ipairs(books) do
        item_table[i] = {
            text = formatBookRowText(book),
            book_data = book,
            cover_path = book.cover_path,
            cover_url = book.cover_url,
        }
    end
    if total and #books < total then
        item_table[#item_table + 1] = { text = _("-- Load more results --"), is_load_more = true }
    end

    local menu_title = T(_("%1 (%2)"), author_name or resolved_name or _("Author"), #books)

    local bibliography_menu
    bibliography_menu = Menu:new{
        title = menu_title,
        item_table = item_table,
        multilines_forced = true,
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        onMenuSelect = function(_menu_self, item)
            local Trapper = require("ui/trapper")
            if item.is_load_more then
                Trapper:wrap(function()
                    self:browseAuthorBibliography(author_id, author_name or resolved_name, #books, books, bibliography_menu)
                end)
            else
                Trapper:wrap(function()
                    self:browseReleases(item.book_data, defaultReleaseQuery(item.book_data), bibliography_menu)
                end)
            end
        end,
    }
    attachCoverSupport(bibliography_menu, self)
    UIManager:show(bibliography_menu)
end

-- caller_menu is the releases_menu this was opened from, now left open
-- underneath (see onMenuSelect). Cancelling therefore just reveals the list
-- again, and a submitted query hands it to browseReleases, which closes it
-- itself -- the same caller_menu contract used throughout this file.
function Bookbridge:promptCustomReleaseQuery(book, prefill, caller_menu)
    local InputDialog = require("ui/widget/inputdialog")
    local default_query = prefill or defaultReleaseQuery(book)

    local dialog
    dialog = InputDialog:new{
        title = _("Custom search query"),
        description = _("Sent to every source as-is. Edit freely -- e.g. drop the author if this comes back empty, or add a format like \"epub\"."),
        input = default_query,
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("Search"),
                    is_enter_default = true,
                    callback = function()
                        local query = dialog:getInputText()
                        UIManager:close(dialog)
                        if query and query:gsub("%s", "") ~= "" then
                            local Trapper = require("ui/trapper")
                            Trapper:wrap(function() self:browseReleases(book, query, caller_menu) end)
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- The search endpoint returns "authors" (a list), but request validation
-- requires a singular "author" string it never provides itself --
-- confirmed against requests_service.py's required_fields. Shelfmark's own
-- web UI must derive this before submitting; do the same here.
local function withAuthorField(book)
    if not book.author then
        local author = describeAuthor(book)
        if author ~= "" then book.author = author end
    end
    return book
end

-- Confirmed live: something else on the device (a third-party home-screen
-- plugin's own periodic UI refresh -- see the Discover exposure-window note
-- above) can silently call UIManager:close() on Shelfmark's own confirmation
-- dialog, with no Lua error and no crash.log entry anywhere -- the tap just
-- appears to do nothing. UIManager:close() always fires onCloseWidget on
-- whatever it's closing, no matter who called it, which is the one hook
-- available to detect this: ok_callback/cancel_callback are wrapped to flag
-- a legitimate dismissal first (ConfirmBox's own onClose/onTapClose --
-- tap-outside-to-dismiss -- also call cancel_callback before closing, so
-- those count as legitimate too), and an onCloseWidget firing *without*
-- that flag set can only mean something else closed it directly. Re-shows
-- the same dialog automatically (bounded, so this can't turn into an
-- endless fight with whatever keeps closing it), and tells the user plainly
-- if it still loses the race after that.
function Bookbridge:showResilientConfirmBox(opts)
    local ConfirmBox = require("ui/widget/confirmbox")
    local dismissed = false
    local retries = 0
    local MAX_RETRIES = 2
    local user_ok = opts.ok_callback or function() end
    local user_cancel = opts.cancel_callback or function() end

    -- A retry MUST build a brand new ConfirmBox, never re-UIManager:show()
    -- the one that just got closed -- confirmed live, the hard way:
    -- onCloseWidget tears the widget down for real (TextBoxWidget:free()
    -- nils out its internal render buffer), and re-showing that same
    -- now-freed instance crashed the entire app on the next repaint
    -- ("attempt to index field '_bb' (a nil value)" in paintTo, escaping
    -- uncaught from UIManager's own repaint loop -- outside anything a
    -- pcall in this file could ever have caught). show_box is a self-
    -- referencing local specifically so each retry gets a fresh instance.
    local show_box
    show_box = function()
        local confirm_box
        confirm_box = ConfirmBox:new{
            text = opts.text,
            ok_text = opts.ok_text,
            ok_callback = function()
                dismissed = true
                user_ok()
            end,
            cancel_callback = function()
                dismissed = true
                user_cancel()
            end,
        }
        local base_on_close_widget = confirm_box.onCloseWidget
        confirm_box.onCloseWidget = function(self_box)
            base_on_close_widget(self_box)
            if dismissed then return end
            debugLog("showResilientConfirmBox: force-closed externally (retries=" .. retries .. "): "
                .. tostring(opts.text):sub(1, 60))
            if retries < MAX_RETRIES then
                retries = retries + 1
                UIManager:scheduleIn(0.2, show_box)
            else
                UIManager:show(InfoMessage:new{
                    text = _("This dialog kept getting closed by something else on this device. Try again, or use Search instead of Discover."),
                })
            end
        end
        UIManager:show(confirm_box)
    end
    show_box()
end

-- TextViewer counterpart to showResilientConfirmBox above, for dialogs that
-- need a scrollable multi-field body and more than two buttons (the release
-- detail view). Same external-close protection, same "always build a fresh
-- instance on retry" rule -- see that function's note on why re-showing a
-- torn-down widget crashes the app outright.
--
-- One difference that matters, and is easy to get wrong: TextViewer's own
-- onClose does UIManager:close(self) FIRST and only then calls
-- close_callback, so a close_callback-based dismissed flag would be set too
-- late -- onCloseWidget has already run and would read it as an external
-- close, re-showing a dialog the user deliberately dismissed. The flag is
-- therefore set by overriding the instance's onClose, which every legitimate
-- dismissal routes through (Close button, titlebar X, tap-outside,
-- multiswipe, and the Kindle's physical Back key).
--
-- opts.buttons is a list of { text = ..., callback = ... }; each callback is
-- wrapped to mark the dialog dismissed and close it before running, so a
-- button never has to remember to do either.
function Bookbridge:showResilientTextViewer(opts)
    local TextViewer = require("ui/widget/textviewer")
    local dismissed = false
    local retries = 0
    local MAX_RETRIES = 2

    local show_viewer
    show_viewer = function()
        local viewer
        -- Rebuilt per attempt: TextViewer mutates the buttons table it's
        -- given (it appends its own default row when asked to), so a shared
        -- table would accumulate rows across retries.
        local rows = {}
        for _, b in ipairs(opts.buttons or {}) do
            rows[#rows + 1] = {
                text = b.text,
                callback = function()
                    dismissed = true
                    UIManager:close(viewer)
                    if b.callback then b.callback() end
                end,
            }
        end

        viewer = TextViewer:new{
            title = opts.title,
            text = opts.text,
            justified = false,
            add_default_buttons = false,
            buttons_table = { rows },
        }

        local base_on_close = viewer.onClose
        viewer.onClose = function(self_v)
            dismissed = true
            return base_on_close(self_v)
        end

        local base_on_close_widget = viewer.onCloseWidget
        viewer.onCloseWidget = function(self_v)
            base_on_close_widget(self_v)
            if dismissed then return end
            debugLog("showResilientTextViewer: force-closed externally (retries=" .. retries .. "): "
                .. tostring(opts.title):sub(1, 60))
            if retries < MAX_RETRIES then
                retries = retries + 1
                UIManager:scheduleIn(0.2, show_viewer)
            else
                UIManager:show(InfoMessage:new{
                    text = _("This dialog kept getting closed by something else on this device."),
                })
            end
        end
        UIManager:show(viewer)
    end
    show_viewer()
end

-- release.source == "annasarchive" releases skip Shelfmark's own
-- request/fulfillment queue entirely -- there's nothing to wait for, the
-- file is fetched and saved right here, same as the standalone
-- annasarchive.koplugin's own download flow (see doAnnasFileDownload's
-- note on why). Landing in the same download_dir Shelfmark itself uses
-- means "Sync library with CWA" picks it up naturally on its next run,
-- same as any other externally-acquired book (Z-Library, the standalone
-- plugin, etc).
-- A release's file onto the reader, from whichever source it came from
-- (src = SRC.DEF[release.source]). Sources that must fetch their own way
-- (Z-Library sends its session) provide download/tempPath; the rest go
-- through a plain HTTPS download into a sibling temp file, renamed only on
-- full success, with the file's growth polled for the progress bar (the
-- download runs in a fork, which can't reach this process's widgets).
function Bookbridge:downloadReleaseFile(release, src, caller_menu)
    src = src or SRC.DEF[release.source]
    if not src or not src.fetchUrl then
        UIManager:show(InfoMessage:new{ text = _("This release can only be requested, not downloaded here.") })
        return
    end
    local dl_url, err, cancelled = src.fetchUrl(self, release)
    if cancelled then return end
    if not dl_url then
        UIManager:show(InfoMessage:new{ text = err or _("No download URL returned.") })
        return
    end
    if caller_menu then UIManager:close(caller_menu) end

    local dir = self:libraryDir()
    if lfs.attributes(dir, "mode") ~= "directory" then
        CO.mkdirp(dir)
        if lfs.attributes(dir, "mode") ~= "directory" then
            UIManager:show(InfoMessage:new{ text = T(_("Couldn't create download folder: %1"), dir) })
            return
        end
    end

    local ext = (type(release.format) == "string" and release.format ~= "") and release.format:lower() or "epub"
    -- truncate(), not a raw :sub(): "Author - Title" has multi-byte names
    local safe_title = truncate((release.title or "book"):gsub('[/\\:%*%?"<>|]', "_"), 120)
    local save_path = dir .. "/" .. safe_title .. "." .. ext
    local temp_path = src.tempPath and src.tempPath(save_path) or (save_path .. ".downloading")
    pcall(os.remove, temp_path)

    -- a real progress bar when the mirror says how big the file is
    local content_length = (not src.download) and doHttpHeadContentLength(dl_url) or nil
    local ProgressbarDialog = require("ui/widget/progressbardialog")
    local progress_dialog = ProgressbarDialog:new{
        title = _("Downloading... (tap to cancel)"),
        subtitle = safe_title,
        progress_max = content_length,
        refresh_time_seconds = 1,
    }
    progress_dialog:show()
    local stopped = false
    local function poll()
        if stopped then return end
        local size = lfs.attributes(temp_path, "size")
        if size and content_length then
            progress_dialog:reportProgress(math.min(size, content_length))
        end
        UIManager:scheduleIn(1, poll)
    end
    UIManager:scheduleIn(1, poll)

    local Trapper = require("ui/trapper")
    local completed, ok, dl_code, dl_err = Trapper:dismissableRunInSubprocess(function()
        if src.download then return src.download(self, dl_url, save_path) end
        return doAnnasFileDownload(dl_url, temp_path)
    end, false)
    stopped = true
    UIManager:unschedule(poll)
    progress_dialog:close()

    if not completed then
        pcall(os.remove, temp_path)
        return
    end
    if not ok then
        pcall(os.remove, temp_path)
        local msg = src.download and dl_code or dl_err   -- (download() returns ok, err)
        if type(msg) == "string" and msg:match("^plugin:") then
            debugLog("[source] " .. msg)
            msg = T(_("%1 unavailable -- its plugin may have changed; update both."), src.label)
        end
        UIManager:show(InfoMessage:new{ text = msg or _("Download failed.") })
        return
    end
    -- (a source's own downloader renames for itself; ours does it here. Over
    -- an existing copy too: skipped when save_path was already a file, a
    -- re-download left the new book behind as ".downloading" and "Open it
    -- now?" opened the old one.)
    if not src.download or lfs.attributes(save_path, "mode") ~= "file" then
        if lfs.attributes(temp_path, "mode") ~= "file" or not os.rename(temp_path, save_path) then
            pcall(os.remove, temp_path)
            UIManager:show(InfoMessage:new{ text = _("Download succeeded but couldn't be saved.") })
            return
        end
    end
    invalidateBookInfoCache(save_path)
    local FileManager = require("apps/filemanager/filemanager")
    if FileManager.instance then FileManager.instance:onRefresh() end
    UIManager:show(require("ui/widget/confirmbox"):new{
        text = T(_("%1 is on your reader, in %2.\n\nOpen it now?"), release.title or _("The book"),
            save_path:match("([^/]+)/[^/]+$") or dir),
        ok_text = _("Open"),
        cancel_text = _("Later"),
        ok_callback = function()
            require("apps/reader/readerui"):showReader(save_path)
        end,
    })

    -- Best-effort ISBN capture for later Hardcover matching (Anna's
    -- Archive's record is often the cleanest ISBN the book will carry).
    if src.isbn and release.md5 and ((self.annas_url and self.annas_url ~= "") or (self.annas_download_key and self.annas_download_key ~= "")) then
        local annas_url, download_key, tld, socks5_proxy =
            self.annas_url, self.annas_download_key, self.annas_tld, self.socks5_proxy
        local md5, path = release.md5, save_path
        local session = self.annas_session
        UIManager:scheduleIn(0.1, function()
            local Trapper2 = require("ui/trapper")
            Trapper2:wrap(function()
                -- (a real HTTPS round trip: off the UI thread, no dialog)
                local completed, got = Trapper2:dismissableRunInSubprocess(function()
                    local isbn13, sess = doAnnasFetchIsbn(annas_url, download_key, tld, md5, socks5_proxy, session)
                    return { isbn13 = isbn13, session = sess }
                end, nil)
                if not completed or type(got) ~= "table" then return end
                local isbn13, sess = got.isbn13, got.session
                if sess then self:applyAnnasExtra({ session = sess }) end
                if isbn13 then
                    addDownloadIsbnHint(path, isbn13)
                    debugLog("[annas] captured isbn13 " .. isbn13 .. " for " .. path)
                end
            end)
        end)
    end
end

-- (kept for callers that know only Anna's Archive)
function Bookbridge:downloadFromAnnasArchive(release)
    return self:downloadReleaseFile(release, SRC.DEF.annasarchive)
end

-- caller_menu, when given, is the releases_menu this was opened from. It is
-- deliberately left OPEN underneath this dialog so "Back to list" can simply
-- close the dialog and reveal it again -- with its scroll position, page and
-- already-fetched covers intact, because nothing re-runs the menu's item
-- builder. It is closed only on the paths that actually commit (download or
-- request), which is what preserves the previous end state.
function Bookbridge:confirmReleaseRequest(book, release, caller_menu)
    local src = SRC.DEF[release.source]
    local can_download = src ~= nil and src.fetchUrl ~= nil
    local buttons = {}
    if caller_menu then
        buttons[#buttons + 1] = {
            text = _("Back"),
            callback = function() end, -- the wrapper already closed the dialog
        }
    end
    buttons[#buttons + 1] = {
        text = can_download and _("Download") or _("Request"),
        callback = function()
            local Trapper = require("ui/trapper")
            if can_download then
                -- (the list stays until the source hands over a link: a
                -- "sign in first" answer shouldn't cost the search)
                Trapper:wrap(function() self:downloadReleaseFile(release, src, caller_menu) end)
            else
                if caller_menu then UIManager:close(caller_menu) end
                Trapper:wrap(function() self:submitRequest(withAuthorField(book), release) end)
            end
        end,
    }

    self:showResilientTextViewer{
        title = can_download and _("Download this release?") or _("Request this release?"),
        text = describeReleaseDetail(release, book),
        buttons = buttons,
    }
end

function Bookbridge:confirmBookLevelRequest(book)
    self:showResilientConfirmBox{
        text = describeBook(book) .. "\n\n" .. _("Submit a plain request for this book (no specific release found)?"),
        ok_text = _("Request"),
        ok_callback = function()
            local Trapper = require("ui/trapper")
            Trapper:wrap(function() self:submitRequest(withAuthorField(book), nil) end)
        end,
    }
end

-- release is optional: nil submits a book-level request (Shelfmark finds a
-- release later), given submits a release-level request (this exact file).
function Bookbridge:submitRequest(book, release)
    local body = {
        book_data = book,
        context = { content_type = "ebook" },
    }
    if release then
        body.release_data = release
        body.context.source = release.source
    end

    local resp, code, err = self:apiRequest("POST", "/api/requests", body)
    if err then
        self:showServiceError(err)
        return
    end
    if code == 200 or code == 201 then
        -- Watch this one so a completion notification can actually fire on
        -- this device -- see checkPendingRequestNotifications -- rather than
        -- the message below being an empty promise like it was before that
        -- existed. resp.id is Shelfmark's own request id (confirmed live on
        -- a real POST /api/requests: 201 responses return the full created
        -- request object, id included) -- silently skips watching if it's
        -- somehow missing rather than erroring, since the request itself
        -- still succeeded either way.
        if resp and resp.id then
            local pending = loadPendingNotifyList()
            -- truncate() here, same as every other title that reaches a
            -- widget in this file (see confirmReleaseRequest/describeBook's
            -- own notes on why) -- this one reaches checkPendingRequestNotifications's
            -- InfoMessage completely unguarded otherwise, on a delay (device
            -- resume, possibly much later) that makes it easy to miss this
            -- gap testing the request flow itself.
            pending[tostring(resp.id)] = truncate((resp.book_data and resp.book_data.title) or book.title, 90) or _("Untitled")
            savePendingNotifyList(pending)
        end
        UIManager:show(InfoMessage:new{
            text = _("Requested. You'll get a notification on this device once it's ready."),
            timeout = 4,
        })
    else
        local msg = (resp and (resp.message or resp.error)) or (_("Request failed (HTTP ") .. tostring(code) .. ")")
        -- (Shelfmark starts with requests off; its own wording is cryptic)
        if resp and resp.code == "requests_unavailable" then
            msg = _("Shelfmark has requests turned off. An admin can turn them on in Shelfmark: Settings > Users & Requests.")
        end
        UIManager:show(InfoMessage:new{ text = msg })
    end
end

-- ===== my requests =====

-- Reconciles the pending-notification watch list (see submitRequest) against
-- an already-fetched /api/requests list: drops entries that reached a
-- terminal state -- delivered, or cancelled/rejected/declined -- or vanished
-- from the list entirely, and returns the titles that just became delivered
-- (empty if none) so the caller can decide whether to show anything. Takes
-- the list rather than fetching its own, since showMyRequests already has
-- one on hand -- checkPendingRequestNotifications below (used from onResume,
-- where nothing's been fetched yet) is the one place that calls the API.
local TERMINAL_NON_DELIVERED_STATUSES = { cancelled = true, rejected = true, declined = true }
-- Shelfmark's own terminal download states (core/models.py
-- TERMINAL_QUEUE_STATUSES = complete, error, cancelled). An APPROVED request
-- whose download then failed or was cancelled used to stay on the watch list
-- forever -- one background query on every wake -- and nobody was ever told
-- it wasn't coming (found 2026-09-23).
local TERMINAL_FAILED_DELIVERY_STATES = { error = true, cancelled = true }
local function reconcilePendingNotifications(requests)
    local pending = loadPendingNotifyList()
    if next(pending) == nil then return {}, {} end   -- (ready, failed): callers take the length of both

    local by_id = {}
    for _, r in ipairs(requests or {}) do
        if r.id then by_id[tostring(r.id)] = r end
    end

    local newly_ready, failed = {}, {}
    local changed = false
    for id_str, title in pairs(pending) do
        local r = by_id[id_str]
        if not r then
            -- Vanished from the list entirely (removed some other way) --
            -- nothing more to learn about it here, stop watching.
            pending[id_str] = nil
            changed = true
        elseif r.delivery_state == "complete" then
            table.insert(newly_ready, title)
            pending[id_str] = nil
            changed = true
        elseif TERMINAL_NON_DELIVERED_STATUSES[r.status] then
            pending[id_str] = nil
            changed = true
        elseif TERMINAL_FAILED_DELIVERY_STATES[r.delivery_state] then
            table.insert(failed, title)
            pending[id_str] = nil
            changed = true
        end
    end
    if changed then savePendingNotifyList(pending) end
    return newly_ready, failed
end

-- Checks whether anything this device requested (see submitRequest) has
-- since been delivered, and shows an on-device notification naming it if
-- so. Called from onResume (waking the device is the natural "might want to
-- know now" moment) and once from showMyRequests below. Skips the API call
-- entirely when nothing's being watched, and fails silent on a network
-- error -- this runs unprompted, most often right after waking when
-- Tailscale may not have reconnected yet (see the note on
-- onNetworkConnected-style reconnection delay elsewhere in this session's
-- work), so surfacing an error the user didn't ask for would be worse than
-- just quietly retrying next time something triggers a check.
function Bookbridge:checkPendingRequestNotifications()
    local pending = loadPendingNotifyList()
    if next(pending) == nil then return end
    if self:shelfmarkLoginKnownBad() then
        debugLog("[notify] skipped: Shelfmark refused the saved login; not re-sending it in the background")
        return
    end

    -- Explicit short timeouts, rather than apiRequest's 15s-block/45s-total
    -- defaults. Those defaults are sized for a search the user is sitting
    -- there waiting on; this call is unprompted background work nobody asked
    -- for, and the common failure is exactly the slow one -- woken on a
    -- Kindle with Wi-Fi still down or Tailscale not yet reconnected, where
    -- the connect just hangs until it times out. At the defaults that parks
    -- a forked subprocess on a dead socket for up to 45 seconds per wake,
    -- keeping the CPU out of deep idle for no benefit: there is nothing to
    -- salvage by waiting longer, since a failure here is silent and simply
    -- retried on the next wake anyway.
    -- progress_text false, not nil: nil takes apiRequest's default
    -- "Talking to Shelfmark..." dialog, which on this path would flash a
    -- popup -- and cost a full e-ink refresh -- on every single wake with a
    -- request outstanding, for a check the user never asked for. false is
    -- the invisible trap widget (same as the download path's own use of it),
    -- so the check stays completely silent unless it actually has news.
    local resp, code, err = self:apiRequest("GET", "/api/requests", nil, false, 8, 12)
    if err or code ~= 200 or not resp then return end
    local requests = resp.requests or resp
    if type(requests) ~= "table" then return end

    local newly_ready, failed = reconcilePendingNotifications(requests)
    if #newly_ready == 0 and #failed == 0 then return end

    local parts = {}
    if #newly_ready == 1 then
        parts[#parts + 1] = T(_("Ready to read: %1"), newly_ready[1])
    elseif #newly_ready > 1 then
        parts[#parts + 1] = T(_("%1 books are ready to read:"), tostring(#newly_ready))
            .. "\n\n" .. table.concat(newly_ready, "\n")
    end
    -- Said once: the request leaves the watch list in the same step.
    if #failed > 0 then
        parts[#parts + 1] = _("Couldn't be delivered (see My requests):")
            .. "\n\n" .. table.concat(failed, "\n")
    end
    local text = table.concat(parts, "\n\n")
    -- No timeout -- stays on screen until dismissed rather than flashing by,
    -- since this can appear unprompted right as the screen wakes up.
    UIManager:show(InfoMessage:new{ text = text })
end

-- ===== Hardcover reading-progress sync =====
-- Captured on close/suspend (instant, local), pushed from a calm context
-- (FileManager after close, or on resume). See doHardcoverPushProgress and the
-- map/pending stores above.

-- Reads the just-closed (or suspending) document's progress into the pending
-- file. Guarded so it is a no-op unless progress sync is on, a token is set,
-- and we are actually in the reader with a document.
-- on_sleep: the device is going to sleep with the book still open (see
-- finished_by_percent below).
function Bookbridge:captureReadingProgress(on_sleep)
    if not self.hardcover_progress_sync then debugLog("[hc] capture: progress sync off"); return end
    if not self.hardcover_token or self.hardcover_token == "" then debugLog("[hc] capture: no token"); return end
    local ui = self.ui
    if not ui or not ui.document or not ui.doc_settings then debugLog("[hc] capture: not in reader (no document)"); return end
    local md5 = ui.doc_settings:readSetting("partial_md5_checksum")
    if not md5 or md5 == "" then debugLog("[hc] capture: no partial_md5"); return end
    -- The number the footer shows is the one to record: ReaderFooter's
    -- percent_finished is page/pages for the book EXCLUDING hidden flows
    -- (front/back matter some EPUBs mark non-linear), it is what gets saved
    -- to the sidecar and what the home screen shows. The raw page ratio can
    -- read higher on such books. Fall back to the ratio when there is no
    -- footer value, and log whenever the two disagree.
    local ratio
    if ui.document.info and ui.document.info.has_pages then
        ratio = ui.paging and ui.paging:getLastPercent()
    else
        ratio = ui.rolling and ui.rolling:getLastPercent()
    end
    local footer = ui.view and ui.view.footer
    local shown = footer and footer.percent_finished
    local percent = (type(shown) == "number" and shown > 0) and shown or ratio
    if type(percent) ~= "number" then debugLog("[hc] capture: no percent"); return end
    if type(shown) == "number" and type(ratio) == "number" and math.abs(shown - ratio) >= 0.005 then
        debugLog(string.format("[hc] capture: footer shows %.1f%%, raw page ratio %.1f%% -- recording the footer's",
            shown * 100, ratio * 100))
    end
    local props = (ui.document.getProps and ui.document:getProps()) or {}
    -- KOReader's own "Book status" (long-press a book -> Book status, or the
    -- end-of-document prompt) is a real, deliberate statement that this book
    -- is finished, and the strong signal when it's there: it is what lets a
    -- re-read be told apart from a normal resync (status flips back to
    -- "reading" and later "complete" again, with a newer summary.modified
    -- each time). But it is NOT set just by reading to the end and closing
    -- -- confirmed live, the hard way: two books reached 100% and pushed
    -- through the ordinary silent path, summary.status stayed "reading" both
    -- times, and the rating prompt never fired. Setting it needs either the
    -- end-of-document dialog answered a specific way or a KOReader setting
    -- (end_document_auto_mark) most people don't have on -- reaching the end
    -- of a book is not that. So percent >= 99% is ALSO treated as finished,
    -- with the flag as the strong signal when present, the percent as the
    -- fallback: this is the actually-common case; the flag stays worth
    -- checking first because it is the only one of the two that identifies a
    -- re-read (see checkHardcoverFinishedBook -- without it, a re-read of an
    -- already-marked-finished book will not automatically re-prompt; rate it
    -- again via Hardcover > Log a book if that ever comes up).
    local summary = ui.doc_settings:readSetting("summary") or {}
    local finished_by_status = (summary.status == "complete")
    -- Asleep with the book open is not a close: at 99% the last pages may
    -- still be unread (ten of them in a 1000-page book), and waking up to
    -- the book marked Read and a review code over the page was wrong. So a
    -- sleeping book counts as finished only on its last page; a real close
    -- (or a Bookshelf park) keeps the 99% rule.
    local finished_by_percent = (type(percent) == "number" and percent >= (on_sleep and 0.9995 or 0.99))
    -- Falls back to whatever doAnnasFetchIsbn captured at download time
    -- (see downloadFromAnnasArchive) when the file's own metadata carries
    -- no identifier at all -- common after DeDRM/format conversion, which
    -- routinely strips or mangles an EPUB's own ISBN tag even when Anna's
    -- Archive's own listing had a clean one. Keyed by the file's path,
    -- the only stable key available before this device has ever computed
    -- a partial_md5_checksum for it.
    local identifiers = props.identifiers
    if (not identifiers or identifiers == "") and ui.document.file then
        local hint = loadDownloadIsbnHints()[ui.document.file]
        if hint then identifiers = hint end
    end
    local pending = loadHardcoverPending()
    pending[md5] = {
        title = props.title, author = props.authors, identifiers = identifiers,
        percent = percent, at = os.time(),
        finished = finished_by_status or finished_by_percent,
        finished_date = summary.modified,
        koreader_rating = summary.rating,
        -- KOReader's OWN "Book status" screen already has a free-text
        -- review field (summary.note, written via its own openReviewDialog)
        -- right next to the star rating -- confirmed by reading
        -- bookstatuswidget.lua directly, not assumed. Reusing it instead of
        -- Bookbridge showing its own separate prompt for the same two
        -- pieces of information: no new UI to learn, no new dialog to get
        -- wrong, and it works whether or not this device has network at
        -- the moment the book is actually marked finished.
        koreader_review = (type(summary.note) == "string" and summary.note ~= "") and summary.note or nil,
    }
    saveHardcoverPending(pending)
    debugLog(string.format("[hc] captured %d%% for %s%s", math.floor((percent or 0) * 100 + 0.5), tostring(props.title),
        finished_by_status and " (KOReader: finished)" or (finished_by_percent and " (finished: reached 100%)" or "")))
end

function Bookbridge:clearHardcoverPending(md5)
    local pending = loadHardcoverPending()
    if pending[md5] ~= nil then pending[md5] = nil; saveHardcoverPending(pending) end
end

-- Finds ONE pending book KOReader has marked Finished that this hasn't told
-- Hardcover about yet, and syncs it as Read using whatever rating/review
-- KOReader's own Book Status screen already holds. No separate prompt: Matt
-- asked to reuse KOReader's native rating (summary.rating, the star row on
-- Book Status) and review (summary.note, via "Add review") instead of a
-- custom dialog built for this plugin -- both are already captured onto
-- rec.koreader_rating/rec.koreader_review in captureReadingProgress. If he
-- never sets either, Hardcover just gets the Read status with no rating,
-- same as any other book synced with none entered.
--
-- entry.finished_synced + entry.finished_synced_date together decide
-- "already handled": no flag at all means never synced; the flag set but
-- the date different from rec.finished_date means status flipped
-- reading -> complete AGAIN with a newer summary.modified -- a genuine
-- re-read, which Hardcover models as its own user_book_read row (see
-- doHardcoverMarkFinished) -- so this syncs again; the flag set with a
-- missing rec.finished_date (summary.modified absent, unlikely but not
-- guaranteed) falls back to trusting the flag alone rather than re-syncing
-- forever over a date it can never match.

-- A push or write that failed because the device simply had no network is
-- not worth a dialog: the record stays pending and the next close/resume
-- retries it. Only an error Hardcover itself reported (a missing edition
-- page count, a rejected token) means something a person has to act on.
-- Without this split, the "tell me when it can't sync" behaviour turns
-- into one popup per book every time Wi-Fi is asleep -- which is most of
-- the time on a Kindle mid-book.
--
-- Placement matters here in a way it doesn't for most helpers in this
-- file: this must sit before its first caller (writeHardcoverFinish,
-- right below), not just anywhere in the file. It used to live much
-- further down, past several functions that call it -- a `local function`
-- is only visible to code that comes AFTER it in the same chunk, so every
-- call site above its old position was silently resolving to an undefined
-- global instead, meaning any real Hardcover failure (a genuinely offline
-- Kindle, say -- exactly the case that surfaced this) crashed the
-- Trapper:wrap coroutine outright instead of retrying quietly. Confirmed
-- by reproducing the exact shape in isolation: a function defined after
-- the code that calls it throws "attempt to call a nil value", not a
-- forward-reference.
local function hardcoverErrorIsTransient(err)
    if type(err) ~= "string" then return true end
    local e = err:lower()
    -- A refused token is never a network blip, whatever else the message
    -- says: its "update it under Bookbridge settings > Connections" holds
    -- "connection", which the network test below would otherwise match.
    if e:find("rejected the api token", 1, true) then return false end
    return e:find("request failed", 1, true) ~= nil
        or e:find("unreachable", 1, true) ~= nil
        or e:find("resolution", 1, true) ~= nil
        or e:find("timed out", 1, true) ~= nil
        or e:find("timeout", 1, true) ~= nil
        -- (socket wording -- "connection refused", "...reset by peer",
        -- "...closed" -- not the bare word: a settings path such as
        -- "> Connections" in a message isn't a network condition)
        or e:find("connection refused", 1, true) ~= nil
        or e:find("connection reset", 1, true) ~= nil
        or e:find("connection closed", 1, true) ~= nil
        or e:find("connection error", 1, true) ~= nil
        or e:find("no route", 1, true) ~= nil
        or e:find("closed", 1, true) == 1
        -- The request layer's own wording for a thrown socket/SSL error
        -- ("Couldn't reach Hardcover.") and for a non-JSON body such as a
        -- captive portal's login page. Both are network conditions, not
        -- anything wrong with the book; before 2026-09-23 they fell through
        -- as permanent and were announced after every close on flaky Wi-Fi.
        or e:find("couldn't reach", 1, true) ~= nil
        or e:find("unreadable response", 1, true) ~= nil
end

-- The actual Hardcover write, given an answer already recorded in
-- entry.finish_answer. Shared by the moment right after syncHardcoverFinish
-- records that answer and by a later silent retry -- confirmed live this
-- split was missing entirely: a transient failure (an SSL "wantread" --
-- a mid-handshake network blip, not anything Hardcover said) left NOTHING
-- recorded, so the book stayed permanently eligible and the whole write
-- was reattempted from scratch on every single subsequent close, for
-- whatever book happened to be closed next -- not just the finished one.
--
-- Only notifies for a NON-transient error (hardcoverErrorIsTransient),
-- matching the exact rule the ordinary progress-push path already uses,
-- and only once per distinct error message (finish_notified_error) -- a
-- retry that keeps failing the same way stays silent after the first
-- notice; a DIFFERENT error is still worth surfacing. Never gives up
-- retrying, transient or not -- same philosophy as every other sync retry
-- in this file; it just stops repeating itself about it.
function Bookbridge:writeHardcoverFinish(md5, rec, entry, map)
    local token = self.hardcover_token
    local title = entry.title or rec.title or _("this book")
    local answer = entry.finish_answer or {}
    local Trapper = require("ui/trapper")
    Trapper:wrap(function()
        local ok, err = doHardcoverMarkFinished(token, entry.book_id, entry.edition_id, rec.finished_date, answer.rating, answer.review)
        if ok then
            entry.finished_synced = true
            entry.finished_synced_date = rec.finished_date
            entry.finish_notified_error = nil
            map[md5] = entry; saveHardcoverMap(map)
            self:clearHardcoverPending(md5)
            debugLog(string.format("[hc] marked finished: %s (rating=%s, review=%s)",
                tostring(title), tostring(answer.rating), answer.review and "yes" or "no"))
            -- Silent on success, like every other Hardcover sync: on a Kindle
            -- the toast's repaint is a screen flash.
        else
            debugLog("[hc] mark-finished failed for " .. tostring(title) .. ": " .. tostring(err) ..
                " (transient=" .. tostring(hardcoverErrorIsTransient(err)) .. ")")
            if not hardcoverErrorIsTransient(err) and entry.finish_notified_error ~= err then
                entry.finish_notified_error = err
                map[md5] = entry; saveHardcoverMap(map)
                self:showAfterCloseNotice(T(_("Hardcover: couldn't mark \"%1\" Read -- %2"), title, tostring(err)))
            end
        end
    end)
end

-- Same widget as KOReader's own QRMessage (ui/widget/qrwidget's popup
-- wrapper) -- same tap-anywhere/any-key/timeout dismissal, same modal
-- fullscreen frame -- with one TextBoxWidget added above the QR code.
-- QRMessage itself has no field for a caption at all, confirmed by reading
-- its source: it only ever draws the code, nothing else, so getting a
-- congratulatory line onto the same dialog meant copying its actual
-- init/dismiss logic rather than guessing at an option that isn't there.
local HardcoverReviewQR = require("ui/widget/container/inputcontainer"):extend{
    modal = true,
    timeout = nil,
    _timeout_func = nil,
    message = nil,  -- the congratulatory line, above the code
    qr_text = nil,  -- the URL to encode
    qr_side = nil,  -- the code's width and height (square)
}

function HardcoverReviewQR:init()
    local Device = require("device")
    local Screen = Device.screen
    if Device:hasKeys() then
        self.key_events.AnyKeyPressed = { { Device.input.group.Any } }
    end
    local VerticalGroup = require("ui/widget/verticalgroup")
    local VerticalSpan = require("ui/widget/verticalspan")
    local message_widget = TextBoxWidget:new{
        text = self.message,
        face = Font:getFace("x_smallinfofont"),
        width = math.floor(Screen:getWidth() * 0.6),
        alignment = "center",
    }
    local qr_widget = require("ui/widget/qrwidget"):new{ text = self.qr_text, width = self.qr_side, height = self.qr_side }
    -- The whole-screen tap-close zone is now registered unconditionally,
    -- buttons or not -- confirmed safe by reading WidgetContainer's actual
    -- propagateEvent/handleEvent (frontend/ui/widget/container/
    -- widgetcontainer.lua): a container tries EVERY child's own
    -- handleEvent first, depth-first, and only falls back to its OWN
    -- onGesture (where this zone lives) if none of them consumed the tap.
    -- A Button is itself an InputContainer with its own tap zone, so a tap
    -- landing on one is claimed by the button before this zone ever sees
    -- it; a tap anywhere else on screen falls through and closes the
    -- dialog. The two were kept mutually exclusive in the first build
    -- because this dispatch order hadn't actually been checked yet --
    -- Matt asked for tap-anywhere back on the Android/button version too,
    -- which is what prompted checking it properly instead of guessing.
    if Device:isTouchDevice() then
        self.ges_events.TapClose = {
            require("ui/gesturerange"):new{
                ges = "tap",
                range = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() },
            },
        }
    end
    local body
    -- A device that can open a link in its own browser (Android, chiefly --
    -- this is meant for Matt's phone as much as his Kindles) ALSO gets a
    -- real "Open in browser" button: scanning a QR shown on the very
    -- screen you're already holding makes no sense there, so the actual
    -- point of the dialog on that device is the button, not the code
    -- (still shown too, in case the screen gets handed to someone else).
    if Device:canOpenLink() then
        local Button = require("ui/widget/button")
        local HorizontalGroup = require("ui/widget/horizontalgroup")
        local HorizontalSpan = require("ui/widget/horizontalspan")
        local url = self.qr_text
        body = VerticalGroup:new{
            align = "center",
            message_widget,
            VerticalSpan:new{ width = Size.padding.large },
            qr_widget,
            VerticalSpan:new{ width = Size.padding.large },
            HorizontalGroup:new{
                align = "center",
                Button:new{
                    text = _("Open in browser"),
                    callback = function() Device:openLink(url); UIManager:close(self) end,
                },
                HorizontalSpan:new{ width = Size.padding.default },
                Button:new{ text = _("Close"), callback = function() UIManager:close(self) end },
            },
        }
    else
        body = VerticalGroup:new{
            align = "center",
            message_widget,
            VerticalSpan:new{ width = Size.padding.large },
            qr_widget,
        }
    end
    local frame = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        bordersize = Size.border.window,
        radius = 0,
        padding = Size.padding.large,
        body,
    }
    self[1] = require("ui/widget/container/centercontainer"):new{ dimen = Screen:getSize(), frame }
end

-- Onward: verbatim from QRMessage (frontend/ui/widget/qrmessage.lua).
function HardcoverReviewQR:onCloseWidget()
    UIManager:setDirty(nil, function() return "ui", self[1][1].dimen end)
    if self._timeout_func then
        UIManager:unschedule(self._timeout_func)
        self._timeout_func = nil
    end
end

function HardcoverReviewQR:onShow()
    -- (full: a QR code scans badly through e-ink ghosting)
    UIManager:setDirty(self, function() return "full", self[1][1].dimen end)
    if self.timeout then
        self._timeout_func = function()
            self._timeout_func = nil
            UIManager:close(self)
        end
        UIManager:scheduleIn(self.timeout, self._timeout_func)
    end
    return true
end

function HardcoverReviewQR:onTapClose()
    UIManager:close(self)
    return true
end
HardcoverReviewQR.onAnyKeyPressed = HardcoverReviewQR.onTapClose
HardcoverReviewQR.onClose = HardcoverReviewQR.onTapClose

-- A one-tap-to-dismiss "congrats, go review it" dialog pointing at a way to
-- review this book on Hardcover -- Matt's idea, so a fuller review
-- (written on Hardcover's own page, not KOReader's Book Status field) is
-- one phone-camera scan away instead of typing the title into the
-- Hardcover app by hand.
--
-- Deliberately does NO network work of its own and never waits on whether
-- the Read status has actually made it to Hardcover yet: Matt's own
-- Kindles routinely finish a book with no signal at all, and the write
-- that would confirm the sync can take anywhere from instant to "whenever
-- it next reaches wifi." Reviewing a book on Hardcover never required it
-- to be marked Read first anyway, so there was nothing to actually wait on.
--
-- slug is whatever resolveHardcoverMatch already cached on the map entry
-- the FIRST time this book was ever matched (best-effort, may be nil --
-- offline at match time too, or matched through the manual review-list
-- picker, which doesn't fetch one). With it: a direct link to the book's
-- own page. Without it: hardcover.app's search page, which needs no
-- Hardcover API call at all -- confirmed live, `/search?q=...` renders
-- results straight from the URL -- so this always has something to show,
-- entirely from data already sitting on the device.
--
-- A timeout rather than none at all: this is a modal (tap anywhere, any
-- key, or a button dismisses it) fired right as a book closes, so with no
-- timeout at all it would sit blocking whatever Matt does next -- opening
-- another book, say -- for as long as he doesn't happen to notice it.
-- 30s (was 15s) per Matt's own follow-up: worth actually reading the
-- quote and finding a phone before it vanishes, not racing it.
--
-- 0.4 of the shorter screen side, not the 0.7 the plain-QRMessage version
-- used: Matt's own read on the first build was that it was too big.
-- KOReader's QRWidget always draws its own quiet-zone border regardless of
-- pixel size, so this stays comfortably scannable at arm's length.
--
-- Public domain only, deliberately -- Matt's own example was Tolkien, but
-- The Lord of the Rings is still under copyright, and this text ships in
-- a public GitHub repo forever, not just a single on-screen popup, so
-- "quoted once for a friend" fair-use reasoning doesn't cover it the same
-- way. Every line below is pre-1929 (safely public domain in the US) and
-- checked against the source for exact wording -- misquoting a real book
-- is its own kind of wrong.
HC.HARDCOVER_FINISH_QUOTES = {
    { text = _("Why, sometimes I've believed as many as six impossible things before breakfast."),
      attribution = "Lewis Carroll, Through the Looking-Glass" },
    { text = _("It is a truth universally acknowledged, that a single man in possession of a good fortune must be in want of a wife."),
      attribution = "Jane Austen, Pride and Prejudice" },
    { text = _("I am not afraid of storms, for I am learning how to sail my ship."),
      attribution = "Louisa May Alcott, Little Women" },
    { text = _("Tomorrow is a new day with no mistakes in it yet."),
      attribution = "L. M. Montgomery, Anne of Green Gables" },
    { text = _("I am the master of my fate: I am the captain of my soul."),
      attribution = "William Ernest Henley, Invictus" },
    { text = _("It is a far, far better thing that I do, than I have ever done."),
      attribution = "Charles Dickens, A Tale of Two Cities" },
}

HC.hc_finish_quotes_seeded = false
function HC.pickHardcoverFinishQuote()
    if not HC.hc_finish_quotes_seeded then
        math.randomseed(os.time())
        HC.hc_finish_quotes_seeded = true
    end
    local q = HC.HARDCOVER_FINISH_QUOTES[math.random(#HC.HARDCOVER_FINISH_QUOTES)]
    return T(_("\"%1\"\n-- %2"), q.text, q.attribution)
end

-- is_guess: true when slug came from bestGuessHardcoverReviewLink's
-- popularity tiebreak rather than a confident/identifier match -- adds a
-- one-line caveat to the message instead of presenting a guess as
-- certain. Deliberately just a visible caveat, not a blocking confirm
-- step in front of the QR: this whole feature spent several builds
-- removing exactly that kind of extra tap (the old star/review dialog),
-- and the guess is easy to ignore (scan/tap something else, or just
-- don't leave a review) if it's wrong -- so the cost of being wrong here
-- doesn't justify reintroducing a gate.
function Bookbridge:showHardcoverReviewQR(slug, title, author, is_guess)
    local book_title = title or _("this book")
    -- /reviews/edit over the plain book page: Matt's own example, and one
    -- tap/scan further along than the page a reviewer would otherwise have
    -- to navigate from by hand. Only for a known slug -- the title-search
    -- fallback has no book page to append it to yet.
    --
    -- The fallback includes the author now, not just the title -- a
    -- title-only search is exactly the "which of these twelve books
    -- called Dune is it" confusion Matt hit, and this plugin already has
    -- the author on hand at every call site (rec.author from the reading
    -- record, or the file's own metadata for the manual long-press action)
    -- even when it doesn't yet have a Hardcover slug for the book.
    local search_terms = (author and author ~= "") and (book_title .. " " .. author) or book_title
    local url = slug and ("https://hardcover.app/books/" .. slug .. "/reviews/edit")
        or ("https://hardcover.app/search?q=" .. socketurl.escape(search_terms))
    debugLog("[hc] review-QR: " .. url .. (is_guess and " (best guess)" or ""))
    local Screen = require("device").screen
    local side = math.floor(math.min(Screen:getWidth(), Screen:getHeight()) * 0.4)
    local body = T(_("Congratulations, you've finished \"%1\"!\n\n%2\n\nConsider reviewing it on Hardcover."),
        book_title, HC.pickHardcoverFinishQuote())
    if slug and is_guess then
        body = body .. "\n\n" .. _("(Best guess -- not a confirmed match. Wrong book? Search for it on Hardcover instead.)")
    end
    UIManager:show(HardcoverReviewQR:new{
        message = body,
        qr_text = url,
        qr_side = side,
        timeout = 30,
    })
end

-- Shared by checkHardcoverFinishedBook (an ALREADY-mapped book reaching
-- Finished on some later sync) and resolveHardcoverMatch (a book that gets
-- auto-matched to Hardcover for the first time on the SAME sync that also
-- finished it -- a short book read start to finish before this device ever
-- talked to Hardcover about it at all, which turned out to be common, not
-- an edge case: two of the first three real books hit exactly this. The
-- finish-check used to run once, before either caller creates the map
-- entry, so a book matched-and-finished in one pass had no entry yet at
-- that point and was silently skipped -- confirmed live from the debug log,
-- "decision=nil has_book_id=nil" on the very sync that needed it.
--
-- Requires md5/rec/entry/map already resolved -- entry.book_id in
-- particular MUST be set already; neither caller may call this before it is.
function Bookbridge:syncHardcoverFinish(md5, rec, entry, map)
    entry.finish_answer = { rating = rec.koreader_rating, review = rec.koreader_review }
    entry.finish_answer_date = rec.finished_date
    -- The QR is shown here, before the write below even starts, not from
    -- writeHardcoverFinish on success -- see showHardcoverReviewQR's own
    -- comment for why. Guarded by its own date-stamped flag, separate from
    -- finish_answer_date: writeHardcoverFinish gets retried on every close
    -- until it succeeds (offline, a Hardcover hiccup, whatever), and
    -- without this the QR would pop up again on every one of those retries
    -- -- exactly the repeated-popup bug already fixed once for the old
    -- interactive dialog.
    local already_shown = entry.finish_qr_shown_date == rec.finished_date
    if not already_shown then
        entry.finish_qr_shown_date = rec.finished_date
    end
    map[md5] = entry; saveHardcoverMap(map)
    if not already_shown and self.hardcover_review_qr_enabled then
        self:showHardcoverReviewQR(entry.slug, entry.title or rec.title, rec.author)
    end
    self:writeHardcoverFinish(md5, rec, entry, map)
end

function Bookbridge:checkHardcoverFinishedBook(pending, map)
    for md5, rec in pairs(pending) do
        local entry = map[md5]
        local already_synced = entry and entry.finished_synced
            and (entry.finished_synced_date == rec.finished_date or not rec.finished_date)
        -- One line per candidate, always -- silence here is exactly what
        -- made the first miss (percent-only completions never setting
        -- summary.status) unreadable from the debug log alone.
        if rec.finished then
            debugLog(string.format("[hc] finish-check: %s finished=true already_synced=%s decision=%s has_book_id=%s",
                tostring(entry and (entry.title or rec.title) or rec.title),
                tostring(already_synced), tostring(entry and entry.decision), tostring(entry and entry.book_id ~= nil)))
        end
        if entry and entry.decision == "sync" and entry.book_id and rec.finished and not already_synced then
            self:syncHardcoverFinish(md5, rec, entry, map)
            -- The md5, not true: the caller carries on with every OTHER book
            -- (see processHardcoverPending). Returning true here used to end
            -- the whole run, so one finished book whose mark-Read kept
            -- failing blocked every other book's progress sync indefinitely.
            return md5
        end
    end

    -- Second pass: a finished book with no confident match at all --
    -- never matched, or parked in "review" -- used to go completely
    -- silent here, even though the manual long-press action already had
    -- a best-guess fallback for exactly this case. Kept as its own pass,
    -- run only after every confidently-matched book above already had
    -- its turn, so a book Bookbridge IS sure about is never delayed
    -- behind a guess for one it isn't. Off by default toggle
    -- (hardcover_review_qr_enabled) applies here too -- a guess is less
    -- certain than the confident-match popup above, so it should be at
    -- least as easy to turn off, never harder.
    --
    -- Uses the SAME finish_qr_shown_date field syncHardcoverFinish checks
    -- (not a separate one) -- confirmed live this book gets auto-matched
    -- for real moments after showing the guess (the search that produced
    -- the guess is often exactly what resolves the real match too), and
    -- resolveHardcoverMatch/pickHardcoverCandidate carry this field
    -- forward across their own map[md5] overwrite for exactly this
    -- reason: a separate field wouldn't have been seen by
    -- syncHardcoverFinish's own already-shown check, and the popup
    -- fired twice for the same finish -- once as a guess, again
    -- moments later as the confirmed match.
    if self.hardcover_review_qr_enabled then
        for md5, rec in pairs(pending) do
            if rec.finished then
                local entry = map[md5]
                local already_shown = entry and entry.finish_qr_shown_date == rec.finished_date
                -- decision == "skip" (the user explicitly said never-sync
                -- for this book) is excluded here too -- confirmed this
                -- was missing: the guess popup would otherwise fire for a
                -- book Bookbridge was told to leave alone entirely.
                if not already_shown and (not entry or (entry.decision ~= "sync" and entry.decision ~= "skip")) then
                    entry = entry or {}
                    entry.title = entry.title or rec.title
                    entry.finish_qr_shown_date = rec.finished_date
                    -- Parked as "review" -- the exact same terminal state
                    -- resolveHardcoverMatch already gives any ordinary
                    -- ambiguous match -- rather than left with no decision
                    -- at all. Confirmed live this was a real, battery-
                    -- draining bug: a book with no PRIOR entry kept
                    -- re-qualifying as processHardcoverPending's own "one
                    -- unmapped book" on every subsequent close, forever,
                    -- for as long as it never happened to resolve to
                    -- something confident -- a fresh live Hardcover
                    -- search, and the WiFi radio wake that comes with it
                    -- on a Kindle otherwise mostly asleep, on every single
                    -- book close, not just this one's. Only defaults it
                    -- when there's genuinely no decision yet -- an entry
                    -- already parked as "review" (an ordinary ambiguous
                    -- match) is left exactly as it was.
                    entry.decision = entry.decision or "review"
                    map[md5] = entry; saveHardcoverMap(map)
                    local Trapper = require("ui/trapper")
                    Trapper:wrap(function()
                        local slug, best_title, is_guess, best_book_id, best_edition_id =
                            self:bestGuessHardcoverReviewLink(md5, entry.title or rec.title, rec.author, rec.identifiers)
                        if best_book_id then
                            -- bestGuessHardcoverReviewLink only ever hands
                            -- back a book_id when the search was genuinely
                            -- confident (is_guess false) -- Hardcover WAS
                            -- sure about this book, so complete a REAL
                            -- match (progress + rating/review sync)
                            -- instead of leaving it as only a guess link.
                            -- Without this, a book Hardcover is confident
                            -- about would get stuck in Review matches
                            -- forever right alongside one it genuinely
                            -- couldn't place -- confirmed live this
                            -- regressed the "auto-resolves moments after
                            -- finishing" behavior several books showed
                            -- before the parked-as-review fix above, since
                            -- a parked "review" entry is never
                            -- automatically retried again.
                            entry.book_id = best_book_id
                            entry.edition_id = best_edition_id
                            entry.push_failed_at, entry.push_failed_wait = nil, nil   -- a different edition: ask now
                            entry.slug = slug
                            entry.decision = "sync"
                            entry.finish_answer = { rating = rec.koreader_rating, review = rec.koreader_review }
                            entry.finish_answer_date = rec.finished_date
                            map[md5] = entry; saveHardcoverMap(map)
                            self:writeHardcoverFinish(md5, rec, entry, map)
                        end
                        self:showHardcoverReviewQR(slug, best_title, rec.author, is_guess)
                    end)
                    return true
                end
            end
        end
    end
    return false
end

-- Pushes every pending record it can: known books silently, and the FIRST
-- unmatched book through a one-time confirm (the rest wait for the next pass).
-- Must run inside a Trapper:wrap (both callers provide one).
-- Runs are serialised. Several triggers can land together -- a wake fires
-- onResume and onNetworkConnected, a Bookshelf park is followed by the real
-- close -- and each push yields while its subprocess runs, so a second run
-- could start mid-way through the first: both working from their own copies
-- of the queue and the map, double-pushing and double-notifying, and the last
-- save overwriting whatever the other had recorded (a Review choice, say).
-- A trigger that arrives during a run is not dropped: it gets one follow-up
-- run afterwards, which sees anything captured in the meantime. The stale
-- limit means a run that never came back can't disable syncing for good.
local HC_PERMANENT_RETRY = 6 * 3600   -- a push refused for "no page count" is retried this often, not on every close
local HC_PROCESS_STALE = 600   -- seconds
function Bookbridge:processHardcoverPending()
    local now = os.time()
    if self._hc_processing and now - self._hc_processing < HC_PROCESS_STALE then
        self._hc_process_again = true
        debugLog("[hc] process: a run is already in progress; queued one more after it")
        return
    end
    self._hc_processing = now
    self._hc_process_again = nil
    -- Called on Bookbridge explicitly (not self:), so the body is found even
    -- when this runs on a bare table; on the plugin instance it's the same.
    local ok, err = pcall(Bookbridge.drainHardcoverPending, self)
    self._hc_processing = nil
    if self._hc_process_again then
        self._hc_process_again = nil
        UIManager:scheduleIn(1, function()
            local Trapper = require("ui/trapper")
            Trapper:wrap(function() self:processHardcoverPending() end)
        end)
    end
    if not ok then error(err, 0) end
end

-- Marks a push failure caused by the token itself (see the request layer).
local HC_TOKEN_REJECTED = "rejected the API token"
-- The token Hardcover last refused, for this whole KOReader run: every book
-- open/close builds a new plugin instance, so a per-instance flag was forgotten
-- on the next close and each one retried the dead token. Cleared by a new token.
local hc_rejected_token = nil
-- The match file and the queue are files, and a push or a lookup yields
-- for seconds while it is on the wire: a book closed meanwhile is captured
-- into the queue, a match picked under Review matches is saved into the
-- match file. Writing a copy loaded BEFORE the wait back over them dropped
-- that capture or that pick. So every write after a wait goes into the
-- file as it is at that moment, one book at a time.
-- This book's entry, unless the book was re-decided meanwhile (another
-- pick, "don't sync"): then that newer choice stands. Returns the file's
-- current contents either way.
function Bookbridge.hcMapPut(md5, entry)
    local m = loadHardcoverMap()
    local cur = m[md5]
    if cur and cur ~= entry and (cur.decision ~= entry.decision or cur.book_id ~= entry.book_id) then
        return m
    end
    m[md5] = entry
    saveHardcoverMap(m)
    return m
end
-- This record out of the queue, unless the book was captured again
-- meanwhile (read further, or finished): the newer record stays queued.
function Bookbridge.hcPendingDrop(md5, rec)
    local p = loadHardcoverPending()
    local cur = p[md5]
    if cur and cur.at == rec.at and cur.percent == rec.percent and (cur.finished or false) == (rec.finished or false) then
        p[md5] = nil
        saveHardcoverPending(p)
    end
end

function Bookbridge:drainHardcoverPending()
    if not self.hardcover_progress_sync or not self.hardcover_token or self.hardcover_token == "" then return end
    -- A token Hardcover has refused would fail for every book, so after the
    -- one notice (below) nothing is sent with it again this session. In memory
    -- only: a new token in Settings resumes at once; a restart tries once more.
    if hc_rejected_token and hc_rejected_token == self.hardcover_token then
        debugLog("[hc] process: skipped -- Hardcover rejected this API token; waiting for a new one")
        return
    end
    local pending = loadHardcoverPending()
    if next(pending) == nil then
        self._hc_wait_tries = nil   -- queue drained; don't carry a count into the next book
        debugLog("[hc] process: nothing pending"); return
    end
    local map = loadHardcoverMap()
    -- Checked first, before the main loop below: a finished book sitting at
    -- an unchanged percent (it would be, once it hits 100%) is exactly what
    -- that loop's "same position as last push, nothing to tell Hardcover"
    -- shortcut is designed to drop silently -- which is correct for an
    -- ordinary resync, but would mean a finished book never gets marked Read
    -- if this ran after it instead of before.
    local finished_md5 = self:checkHardcoverFinishedBook(pending, map)
    -- true = the finish review QR for an unmatched book is up: that path owns
    -- this run (unchanged). An md5 = a matched finished book's mark-Read was
    -- just attempted. That write ran to completion synchronously (direct
    -- requests, no subprocess) and saved the map and the queue itself, so
    -- reload both before going on -- carrying on with the copies loaded above
    -- would save stale state back over it -- and leave that one book alone
    -- below: it stays queued and its mark-Read is retried next time.
    if finished_md5 == true then return end
    local skip_md5
    if finished_md5 then
        skip_md5 = finished_md5
        pending = loadHardcoverPending()
        map = loadHardcoverMap()
        if next(pending) == nil then debugLog("[hc] process: nothing else pending"); return end
    end
    -- Offline, every push below would fork a process and then wait out a
    -- connect timeout, on each close and wake of an offline sitting. The
    -- records stay queued; onNetworkConnected runs this again when Wi-Fi is up.
    -- (The finished-book check above stays ahead of this: its review QR for an
    -- unmatched book needs no network.)
    do
        local ok_nm, NetworkMgr = pcall(require, "ui/network/manager")
        -- isWifiOn, not isOnline: isOnline resolves a hostname, which on a
        -- reader with Wi-Fi up but no route blocks with no timeout -- on the
        -- UI thread, at every close and wake. Wi-Fi switched off is the cheap,
        -- certain case, and the common one on a Kindle.
        if ok_nm and type(NetworkMgr) == "table" and NetworkMgr.isWifiOn and NetworkMgr:isWifiOn() == false then
            debugLog("[hc] process: Wi-Fi is off -- leaving the queue for the next connection")
            return
        end
    end
    local token = self.hardcover_token
    local Trapper = require("ui/trapper")
    local n = 0; for _ in pairs(pending) do n = n + 1 end
    debugLog("[hc] process: " .. n .. " pending")
    local unmapped
    for md5, rec in pairs(pending) do
        local entry = map[md5]
        if md5 == skip_md5 then
            -- Its mark-Read was attempted above this run; see the note there.
            debugLog("[hc] process: " .. tostring(entry and entry.title or rec.title) .. " handled by the finish sync; not pushing progress")
        elseif entry and entry.decision == "skip" then
            -- Dropping it silently is how "nothing happens, no dialog, no log"
            -- looked on-device: say which book, and how to undo it.
            debugLog(string.format(
                "[hc] skip: %s is marked never-sync; dropping. Undo with Bookbridge > Hardcover > Forget Hardcover book choices.",
                tostring(entry.title or rec.title)))
            Bookbridge.hcPendingDrop(md5, rec)
        elseif entry and entry.decision == "review" then
            -- Waiting in Hardcover > Review matches: never pushed, never
            -- prompted, and the record keeps its progress for later.
        elseif entry and entry.decision == "sync" and entry.book_id
                and entry.last_percent and rec.percent and math.abs(entry.last_percent - rec.percent) < 0.0005 then
            -- Same position as the last successful push: a suspend/resume or
            -- a second close re-captured it. Nothing to tell Hardcover; the
            -- phone log showed every book pushed twice at the same page.
            Bookbridge.hcPendingDrop(md5, rec)
        elseif entry and entry.decision == "sync" and entry.book_id
                and entry.push_failed_at and os.time() >= entry.push_failed_at
                and os.time() - entry.push_failed_at < (entry.push_failed_wait or HC_PERMANENT_RETRY) then
            -- A push Hardcover refused for a reason that isn't the network
            -- ("no page count for this edition", a deleted book) failed the
            -- same way on every close, wake and Wi-Fi connect -- a forked
            -- process and a request each time, for days (device logs,
            -- 2026-09-18..10-02). It still heals by itself if the cause
            -- clears, but is asked again only every few hours. The record
            -- stays queued.
        elseif entry and entry.decision == "sync" and entry.book_id then
            -- {} trap, not false/a string: a TrapWidget (visible or invisible)
            -- is dismissed by ANY queued gesture/keypress, and the reader ->
            -- FileManager close transition delivers exactly that -- which
            -- cancelled the call every time (see the debug log). A bare table
            -- is used as an already-shown trap that is never shown and never
            -- dismissed, so the subprocess runs to completion, non-blocking,
            -- with no widget to cancel.
            local completed, ok, a, b = Trapper:dismissableRunInSubprocess(function()
                return doHardcoverPushProgress(token, entry.book_id, rec.percent, entry.edition_id)
            end, {})
            if completed and ok then
                Bookbridge.hcPendingDrop(md5, rec)
                entry.last_percent = rec.percent
                entry.push_notified_error = nil; entry.no_pages_noticed = nil  -- re-arm the failure notice
                entry.push_failed_at = nil; entry.push_failed_wait = nil
                map = Bookbridge.hcMapPut(md5, entry)
                debugLog(string.format("[hc] pushed %s: page %s of %s", tostring(entry.title), tostring(a), tostring(b)))
                -- No toast here any more (2026-09-18): this fires on every
                -- ordinary close, right as the reader tears down into
                -- FileManager -- exactly the moment this Kindle's display
                -- layer turned out to update unreliably, sometimes
                -- instantly and sometimes 20-40s later, confirmed not
                -- fixable from anything running on the device (tried
                -- KOReader's own display APIs and a direct kernel-driver
                -- call that bypasses them entirely -- both showed the
                -- identical pattern). Comparing against Billiam's
                -- hardcoverapp.koplugin (the most popular community
                -- integration) showed it doesn't attempt this either: it
                -- pushes progress silently on every close and only shows a
                -- notification from a separate, manually-triggered action
                -- -- see onHardcoverCheckSyncStatus -- where the user is
                -- already looking at and touching the device, which is
                -- exactly the condition that made this reliably fast
                -- rather than the condition that made it unreliable. The
                -- push itself is untouched: still happens every close,
                -- still confirmed by Hardcover, just not narrated.
                -- Opportunistic slug backfill, piggybacked on network access
                -- this push JUST confirmed is working. A book matched before
                -- this plugin started caching a slug at match time has
                -- book_id but no slug, and previously never got one at all
                -- unless someone manually long-pressed its cover -- confirmed
                -- live this left the automatic "finished a book" QR stuck on
                -- the search fallback forever for any such book, since the
                -- finish-time QR deliberately never does its own network
                -- work. Doing it here instead costs nothing when offline
                -- (never runs) and nothing once it lands.
                --
                -- Capped at 3 tries, not unconditional -- "once it lands"
                -- only covers the success case. A book whose slug fetch
                -- keeps failing (the book got deleted on Hardcover, say)
                -- would otherwise retry on literally every single push for
                -- as long as it's being read, which can be weeks -- never
                -- an extra radio wake by itself (it's piggybacked on a push
                -- that was already happening), but still a real, avoidable
                -- extra request every close for something that's only ever
                -- cosmetic. The manual "Review on Hardcover" long-press
                -- action still retries independently any time, uncapped,
                -- same as it always has -- this cap is only for the
                -- automatic, unattended path.
                if not entry.slug and (entry.slug_backfill_tries or 0) < 3 then
                    local slug_completed, fetched_slug = Trapper:dismissableRunInSubprocess(function()
                        return doHardcoverGetBookSlug(token, entry.book_id)
                    end, {})
                    if slug_completed and fetched_slug then
                        entry.slug = fetched_slug; entry.slug_backfill_tries = nil
                        map = Bookbridge.hcMapPut(md5, entry)
                        debugLog("[hc] backfilled slug for " .. tostring(entry.title) .. ": " .. fetched_slug)
                    else
                        entry.slug_backfill_tries = (entry.slug_backfill_tries or 0) + 1
                        map = Bookbridge.hcMapPut(md5, entry)
                    end
                end
            else
                debugLog("[hc] push failed for " .. tostring(entry.title) .. ": " .. tostring(a))
                -- A permanent error leaves the record queued, so without a memory
                -- it was re-announced on EVERY close -- first reported 2026-09-23
                -- for "no page count", and equally true of a book deleted or
                -- merged on Hardcover, or a GraphQL rejection. Say each distinct
                -- error once per book (as writeHardcoverFinish already does for
                -- mark-Read) and keep retrying silently, so it syncs by itself if
                -- the cause clears. no_pages_noticed is build 761a652's flag for
                -- the same thing, honoured so an upgraded device doesn't repeat it.
                local already_said = entry.push_notified_error == a
                    or (b == "no_pages" and entry.no_pages_noticed)
                if completed and not hardcoverErrorIsTransient(a)
                        and not tostring(a):find(HC_TOKEN_REJECTED, 1, true) then
                    entry.push_failed_at = os.time()
                    -- "No page count" can only change when someone edits the
                    -- book on Hardcover: the long wait. Anything else that
                    -- isn't plainly the network (an unreadable answer behind a
                    -- hotel login page, a throttling message, a deleted book)
                    -- might clear sooner: half an hour.
                    entry.push_failed_wait = b ~= "no_pages" and 1800 or nil
                    map = Bookbridge.hcMapPut(md5, entry)
                end
                if completed and not hardcoverErrorIsTransient(a) and not already_said then
                    entry.push_notified_error = a; entry.no_pages_noticed = nil
                    map = Bookbridge.hcMapPut(md5, entry)
                    self:showAfterCloseNotice(T(_("Hardcover couldn't record \"%1\": %2"),
                        tostring(entry.title), tostring(a)))
                end
                -- A rejected token fails every other book the same way: stop
                -- here (one notice, not one per queued book) and pause
                -- Hardcover until the token changes. The records stay queued.
                if completed and tostring(a):find(HC_TOKEN_REJECTED, 1, true) then
                    hc_rejected_token = token
                    break
                end
            end
        elseif not unmapped then
            unmapped = { md5 = md5, rec = rec }
        end
    end
    -- (nothing to save here: each record left the queue by itself, above)
    -- A token rejected in the loop above would fail this lookup too.
    if hc_rejected_token and hc_rejected_token == token then unmapped = nil end
    if unmapped then
        -- If the open-time lookup for this book is STILL running, wait for it
        -- instead of starting a competing second search. Hardcover throttles
        -- rapid requests by hanging the connection rather than answering 429
        -- (measured: two quick queries answer in ~0.2s, a third can hang past
        -- 30s), so racing ourselves is the slowest possible thing to do -- and
        -- it was: closing a book before the prefetch landed put two queries in
        -- flight and the dialog then took tens of seconds to appear.
        if self._hc_prefetch_inflight and self._hc_prefetch_inflight[unmapped.md5] then
            self._hc_wait_tries = (self._hc_wait_tries or 0) + 1
            if self._hc_wait_tries <= 20 then
                debugLog("[hc] process: open-time lookup still running, waiting for it")
                UIManager:scheduleIn(1, function()
                    local Trapper2 = require("ui/trapper")
                    Trapper2:wrap(function() self:processHardcoverPending() end)
                end)
                return
            end
            debugLog("[hc] process: lookup never landed; searching now")
        end
        self._hc_wait_tries = nil
        self:resolveHardcoverMatch(unmapped.md5, unmapped.rec)
    end
end

-- A brief note over whatever the close left on screen (the home screen,
-- usually). Shown the tick after the close, then -- the part that makes it
-- actually appear under Bookshelf -- the whole stack is repainted at +1 s
-- and +3 s after waiting for the panel's own refresh to finish: a widget
-- painted on top and refreshed alone did not reach either device's panel,
-- while a repaint from the home screen up always did.
-- Shared across every corner notice shown below, so a burst of them (several
-- pending pushes resolving right after resume, say) stacks upward from the
-- bottom-left corner instead of each one replacing the last -- otherwise an
-- earlier book's result was gone before it could be read. Each entry is
-- {height, gap, open}; a new notice is always appended PAST whatever is
-- still in the stack, never into a gap left by one that already closed, so
-- an already-shown widget never has to move once it's on screen. Only the
-- tail (the most recently added, farthest from the corner) is ever trimmed,
-- and only once everything in it has closed -- the same rule KOReader's own
-- Notification widget uses for its own top-of-screen stack, for the same
-- reason: no reflow of anything already on screen.
local hc_notice_stack = {}

function Bookbridge:showAfterCloseNotice(text)
    local ok_dev, Device = pcall(require, "device")
    -- Android: the OS's own toast. It is drawn by Android's window manager on
    -- top of every app surface, so it is on screen the moment it is posted --
    -- unlike anything painted into KOReader's framebuffer after a close,
    -- which the phone kept holding back until a touch no matter how it was
    -- refreshed. A long toast is ~3.5 s; falls through to the in-app notice
    -- if the launcher has no toast.
    if ok_dev and Device and Device.isAndroid and Device:isAndroid() then
        local ok_t, terr = pcall(function()
            local ok_a, android = pcall(require, "android")
            if not ok_a or type(android) ~= "table" then android = rawget(_G, "android") end
            assert(type(android.notification) == "function", "no android.notification")
            android.notification(text, true)
        end)
        if ok_t then debugLog("[hc] notice: system toast"); return end
        debugLog("[hc] notice: system toast failed (" .. tostring(terr) .. "); in-app notice instead")
    end
    -- A small toast pinned to the bottom-left corner, not a centred
    -- full-width InfoMessage: this fires on every book close, so a box
    -- parked mid-screen for 6 seconds became the thing you noticed about
    -- closing a book, not the sync itself. Requires Device.screen, which the
    -- pcall above already resolved for the Android branch; fall back to the
    -- old centred message if that require ever fails (kept working exactly
    -- as before rather than showing nothing).
    local Screen = ok_dev and Device and Device.screen
    if not Screen then
        local msg = InfoMessage:new{ text = text, timeout = 6 }
        UIManager:show(msg, "ui")
        return
    end
    -- TextBoxWidget, not TextWidget: TextWidget is single-line and TRUNCATES
    -- anything past max_width, which is exactly why longer messages ("synced
    -- as ... by ... -- page N of M (P%).") were losing their tail end.
    -- TextBoxWidget wraps instead, and with no explicit height it grows to
    -- fit however many lines that takes rather than scrolling or cutting off
    -- -- the whole point is that all the info is visible, not that the box
    -- stays a fixed size.
    local frame = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        bordersize = Size.border.default,
        radius = 0,
        margin = 0,
        padding = Size.padding.small,
        TextBoxWidget:new{
            text = text,
            face = Font:getFace("x_smallinfofont"),
            width = math.floor(Screen:getWidth() * 0.55),
        },
    }
    local fsize = frame:getSize()
    local gap = Size.margin.small
    -- Trim closed entries off the tail only (see the note above the stack
    -- declaration for why not from the middle), then this notice takes the
    -- next slot past whatever's left.
    for i = #hc_notice_stack, 1, -1 do
        if hc_notice_stack[i].open then break end
        table.remove(hc_notice_stack, i)
    end
    local slot = { height = fsize.h, gap = gap, open = true }
    table.insert(hc_notice_stack, slot)
    local stacked_below = 0
    for i = 1, #hc_notice_stack - 1 do
        stacked_below = stacked_below + hc_notice_stack[i].height + hc_notice_stack[i].gap
    end
    local x = Size.margin.default
    local y = Screen:getHeight() - Size.margin.default - fsize.h - stacked_below
    local region = Geom:new{ x = x, y = y, w = fsize.w, h = fsize.h }
    -- toast = true is KOReader's own mechanism for exactly what was asked:
    -- click-through (a tap still reaches the page/reader underneath -- see
    -- UIManager:sendEvent, which dispatches every event to every toast
    -- widget on its way down the stack but never lets one stop the event
    -- there) plus dismiss-on-any-input (any gesture or key closes it). This
    -- is copied from how KOReader's own Notification widget implements its
    -- toast mode, not reinvented -- onIgnoreTouchInput in particular exists
    -- because leaving it to InputContainer's default caused real problems
    -- for a widget that must never claim the input focus a normal (modal)
    -- dialog would.
    frame.toast = true
    frame.onIgnoreTouchInput = function() return true end
    -- Both a dismissing tap and the scheduled timeout below can reach this,
    -- and it must only ever actually close the frame once: closing calls
    -- CloseWidget down through the frame's children, and the TextBoxWidget
    -- inside frees its render buffer on that (confirmed live elsewhere in
    -- this file, in showResilientConfirmBox -- re-showing or re-closing an
    -- already-freed TextBoxWidget is what crashed the whole app there,
    -- "attempt to index field '_bb' (a nil value)", uncatchable by any
    -- pcall in this file since it escapes from inside UIManager's own
    -- repaint loop). slot.open is already the correct single source of
    -- truth for "has this actually been closed", so gate on it here too.
    --
    -- Also gated on a short grace period after showing: the SAME mechanism
    -- documented in processHardcoverPending's own Trapper call ("the reader
    -- -> FileManager close transition delivers [a queued gesture/keypress],
    -- which cancelled the call every time") reaches onGesture/onKeyPress/
    -- onKeyRepeat here too, since onIgnoreTouchInput only stops this widget
    -- from CLAIMING touch focus, not from having a queued gesture/key
    -- dispatched to it. Confirmed live 2026-09-18: the Kindle's own debug
    -- log showed still_up already false by the +1s repaint check -- this
    -- widget was being closed within a second of being shown, well before
    -- the user could have tapped anything, which is exactly what left the
    -- +1s/+3s flashui retries with nothing to do (they correctly skip a
    -- widget that's already gone) and the notice invisible until something
    -- else forced a real repaint.
    local Time = require("ui/time")
    local shown_time = Time.now()
    local DISMISS_GRACE = Time.s(1)
    local function dismissNotice()
        if not slot.open then return false end
        if Time.now() - shown_time < DISMISS_GRACE then return false end
        UIManager:close(frame, "ui", region)
        return false
    end
    frame.onGesture = dismissNotice
    frame.onKeyPress = dismissNotice
    frame.onKeyRepeat = dismissNotice
    -- The authoritative close signal, regardless of what triggers it -- so
    -- the stack can never get stuck thinking a widget is still up after
    -- it's gone.
    frame.onCloseWidget = function() slot.open = false end
    UIManager:show(frame, "ui", region, x, y)
    UIManager:scheduleIn(6, dismissNotice)
    local msg = frame
    if not ok_dev or not Device or (Device.isDesktop and Device:isDesktop()) then return end
    local function still_up()
        return type(UIManager.isWidgetShown) ~= "function" or UIManager:isWidgetShown(msg)
    end
    -- Draw the note now: setDirty only queues its "ui" refresh, and with
    -- nothing else due the device can sit in waitEvent without draining it.
    -- Only the note's own region repaints -- no whole-screen flashui, no
    -- eips. Those forced a full-screen flash for a corner note, and the
    -- 20-40 s late flash they chased happens with no notice at all (a
    -- system refresh, not this code; confirmed 2026-09-22).
    local up = still_up()
    if up then
        local ok_f, ferr = pcall(function() UIManager:forceRePaint() end)
        debugLog("[hc] notice: repainted" .. (ok_f and "" or (" -- forceRePaint failed: " .. tostring(ferr))))
    else
        debugLog("[hc] notice: already closed before the repaint")
    end
    -- Android: the frame carrying the notice is posted (the blits lock and
    -- post fine) but not composited until a touch or a window event. The
    -- phone logs showed re-applying the current screen brightness -- a Java
    -- window-attribute change -- draws a WINDOW_RESIZED straight away, and
    -- the notice was on screen within a second; without it nothing shows
    -- until the menu is opened. Nothing visible changes. Then post the
    -- buffer again after the relayout has had its moment.
    if Device.isAndroid and Device:isAndroid() then
        for _unused, delay in ipairs({ 0.3, 2.0 }) do
            UIManager:scheduleIn(delay, function()
                if not still_up() then return end
                local ok_n, nerr = pcall(function()
                    local ok_a, android = pcall(require, "android")
                    if not ok_a or type(android) ~= "table" then android = rawget(_G, "android") end
                    local cur = android.getScreenBrightness()
                    android.setScreenBrightness(cur)
                    return cur
                end)
                debugLog("[hc] notice: window nudge at +" .. tostring(delay) .. "s "
                    .. (ok_n and ("ok (" .. tostring(nerr) .. ")") or ("failed: " .. tostring(nerr))))
            end)
        end
        for _unused, delay in ipairs({ 0.7, 2.3 }) do
            UIManager:scheduleIn(delay, function()
                if not still_up() then return end
                local ok_p, perr = pcall(function() Device.screen:_updateWindow() end)
                debugLog("[hc] notice: explicit post at +" .. tostring(delay) .. "s " .. (ok_p and "ok" or ("failed: " .. tostring(perr))))
            end)
        end
    end
end

-- Decides a book not yet mapped, with no UI beyond the after-close note. A confident match (see
-- doHardcoverFindBook) is recorded and pushed on the spot; anything else is
-- parked as "review" -- never synced, never prompted -- keeping its progress
-- so it pushes once picked in Hardcover > Review matches. Runs inside a
-- Trapper:wrap (both callers provide one).
function Bookbridge:resolveHardcoverMatch(md5, rec)
    local token = self.hardcover_token
    local Trapper = require("ui/trapper")
    local book_id, ft, fa, ranked, confident, edition
    local warm = self._hc_prefetch and self._hc_prefetch[md5]
    if warm and (warm.book_id or (warm.ranked and #warm.ranked > 0)) then
        book_id, ft, fa, ranked, confident, edition = warm.book_id, warm.title, warm.author, warm.ranked, warm.confident, warm.edition
    else
        local completed, _err, unreachable
        completed, book_id, ft, fa, _err, ranked, confident, unreachable, edition = Trapper:dismissableRunInSubprocess(function()
            return doHardcoverFindBook(token, rec.title or "", rec.author, self.hardcover_language, rec.identifiers)
        end, {})
        if not completed then return end
        if unreachable then
            -- A refused token is not "unreachable": say so once and pause
            -- Hardcover until it changes, as a matched book's push does --
            -- otherwise a new book retried the dead token silently forever.
            if tostring(_err):find(HC_TOKEN_REJECTED, 1, true) then
                debugLog("[hc] lookup: " .. tostring(_err) .. "; pausing Hardcover until the token changes")
                if hc_rejected_token ~= token then
                    hc_rejected_token = token
                    self:showAfterCloseNotice(tostring(_err))
                end
                return
            end
            -- Not a verdict: the book stays queued and is looked up again on
            -- the next reconnect/wake, like a queued progress push.
            debugLog("[hc] Hardcover unreachable (" .. tostring(_err) .. "); keeping " .. tostring(rec.title) .. " queued")
            return
        end
    end
    local map = loadHardcoverMap()
    if book_id and confident then
        -- Carried forward across the overwrite below, not dropped: a book
        -- that already showed the "best guess" review popup (checkHardcover
        -- FinishedBook's second pass, before this match existed) must not
        -- show it AGAIN once it resolves to a real match moments later --
        -- confirmed live this was happening, since a plain table literal
        -- here replaces map[md5] wholesale rather than merging into it.
        local prev_shown_date = map[md5] and map[md5].finish_qr_shown_date
        map[md5] = { book_id = book_id, title = ft, decision = "sync", edition_id = edition and edition.id, finish_qr_shown_date = prev_shown_date }
        saveHardcoverMap(map)
        -- Fetched once, right here, rather than at finish time: this runs
        -- the FIRST time this book is ever matched, whether or not it's
        -- finished yet, so by the time it eventually IS finished (maybe
        -- days later, maybe with no network at all at that moment) the
        -- direct review link is already sitting in the map, not something
        -- that still needs asking Hardcover for. Best-effort: a failure
        -- here just means the finish-time QR falls back to a search link
        -- instead of the exact one -- never worth its own error notice.
        map[md5].slug = doHardcoverGetBookSlug(token, book_id); saveHardcoverMap(map)
        debugLog(string.format("[hc] auto-matched %s -> %s by %s", tostring(rec.title), tostring(ft), tostring(fa)))
        -- A book matched for the first time on the SAME sync that finished
        -- it (a short book read start to finish, say) must go through the
        -- same mark-Read sync as any other finished book -- confirmed
        -- live this was missing entirely: this used to fall straight
        -- through to the ordinary progress push below every time, because
        -- the finish-check that runs elsewhere only ever sees books that
        -- were ALREADY mapped before this sync started, and map[md5] is
        -- created right above, this call, too late for that check to have
        -- found it.
        if rec.finished then
            self:syncHardcoverFinish(md5, rec, map[md5], map)
            return
        end
        local edition_id = edition and edition.id
        local completed, ok, a, b = Trapper:dismissableRunInSubprocess(function()
            return doHardcoverPushProgress(token, book_id, rec.percent, edition_id)
        end, {})
        if completed and ok then
            Bookbridge.hcPendingDrop(md5, rec)
            map[md5].last_percent = rec.percent
            map[md5].push_notified_error = nil; map[md5].no_pages_noticed = nil
            map = Bookbridge.hcMapPut(md5, map[md5])
            debugLog(string.format("[hc] pushed %s: page %s of %s", tostring(ft), tostring(a), tostring(b)))
            -- Silent, like the ordinary push in processHardcoverPending: the
            -- success toast's repaint is what flashes the Kindle screen. The
            -- long-press "Hardcover sync status" action shows the result.
        else
            debugLog("[hc] push failed for " .. tostring(ft) .. ": " .. tostring(a))   -- stays pending; retried later
            -- Once per distinct error per book; see drainHardcoverPending.
            if completed and not hardcoverErrorIsTransient(a) and map[md5].push_notified_error ~= a then
                map[md5].push_notified_error = a
                map = Bookbridge.hcMapPut(md5, map[md5])
                self:showAfterCloseNotice(T(_("Hardcover couldn't record \"%1\": %2"), ft, tostring(a)))
            end
        end
        return
    end
    map[md5] = { decision = "review", title = rec.title, author = rec.author, ranked = ranked or {}, book_id = book_id, found = ft }
    saveHardcoverMap(map)
    debugLog(string.format("[hc] needs review: %s (%s)", tostring(rec.title),
        book_id and ("best guess " .. tostring(ft)) or "no candidates"))
    self:showAfterCloseNotice(book_id
        and T(_("Hardcover isn't sure this is \"%1\" -- waiting under Hardcover > Review matches."), ft)
        or _("Hardcover has no match for this book -- waiting under Hardcover > Review matches."))
end

-- Hardcover > Review matches: the books parked as "review", one button each.
function Bookbridge:reviewHardcoverMatches()
    local ButtonDialog = require("ui/widget/buttondialog")
    local map = loadHardcoverMap()
    local items = {}
    for md5, e in pairs(map) do
        if e.decision == "review" then items[#items + 1] = { md5 = md5, e = e } end
    end
    table.sort(items, function(a, b) return tostring(a.e.title) < tostring(b.e.title) end)
    if #items == 0 then
        UIManager:show(InfoMessage:new{ text = _("Nothing to review -- every book has a Hardcover decision.") })
        return
    end
    local dialog
    local rows = {}
    for _unused, it in ipairs(items) do
        local e = it.e
        rows[#rows + 1] = {{
            text = (e.author and e.author ~= "") and T(_("%1 by %2"), e.title, e.author) or tostring(e.title),
            callback = function()
                UIManager:close(dialog)
                local pending = loadHardcoverPending()
                local rec = pending[it.md5] or { title = e.title, author = e.author }
                local Trapper = require("ui/trapper")
                Trapper:wrap(function()
                    local candidates = e.ranked or {}
                    if #candidates == 0 then
                        -- Parked with nothing to choose from (looked up while
                        -- offline, or a genuine miss): ask Hardcover again now.
                        local token = self.hardcover_token
                        local completed, _id, _t, _a, err, ranked, _c, unreachable = Trapper:dismissableRunInSubprocess(function()
                            return doHardcoverFindBook(token, rec.title or "", rec.author, self.hardcover_language, rec.identifiers)
                        end, _("Asking Hardcover again..."))
                        if not completed then return end
                        if unreachable then
                            UIManager:show(InfoMessage:new{ text = T(_("Hardcover can't be reached right now (%1). Try again when online."), tostring(err)) })
                            return
                        end
                        if ranked and #ranked > 0 then
                            candidates = ranked
                            local m = loadHardcoverMap(); if m[it.md5] then m[it.md5].ranked = ranked; saveHardcoverMap(m) end
                            debugLog("[hc] review: fresh lookup found " .. #ranked .. " candidate(s) for " .. tostring(rec.title))
                        end
                    end
                    self:pickHardcoverCandidate(it.md5, rec, candidates, self.hardcover_token)
                end)
            end,
        }}
    end
    dialog = ButtonDialog:new{
        title = T(_("Books waiting for a Hardcover match (%1)"), #items),
        title_align = "left",
        buttons = rows,
    }
    UIManager:show(dialog, "ui")
end

-- The picker for one reviewed book: one button per candidate (best guess
-- first), then "None of these" (recorded as never-sync) and "Not now"
-- (stays in the review list). Choosing a book records it as the match and,
-- if progress is waiting, pushes it at once.
function Bookbridge:pickHardcoverCandidate(md5, rec, candidates, token)
    local ButtonDialog = require("ui/widget/buttondialog")
    local map = loadHardcoverMap()
    local dialog
    local rows = {}
    for i = 1, math.min(#candidates, 5) do
        local c = candidates[i]
        rows[#rows + 1] = {{
            text = (c.author and c.author ~= "") and T(_("%1 by %2"), c.title, c.author) or c.title,
            callback = function()
                UIManager:close(dialog)
                debugLog("[hc] picked " .. tostring(c.id) .. " (" .. tostring(c.title) .. ") for " .. tostring(rec.title))
                -- Carried forward across the overwrite, same reason and same
                -- fix as resolveHardcoverMatch's own: this book may already
                -- have shown the "best guess" review popup while parked in
                -- Review matches -- see checkHardcoverFinishedBook's second
                -- pass and its own comment.
                -- (the file as it is at the tap, not as it was when this
                -- list opened: a sync may have finished behind it)
                map = loadHardcoverMap()
                local prev_shown_date = map[md5] and map[md5].finish_qr_shown_date
                map[md5] = { book_id = c.id, title = c.title, decision = "sync", finish_qr_shown_date = prev_shown_date }
                saveHardcoverMap(map)
                -- Same gap as resolveHardcoverMatch and for the same reason:
                -- this is the first time map[md5] exists, so a book that was
                -- ALSO already finished when it landed in Review matches
                -- needs the same mark-Read sync, not the ordinary push.
                if rec.finished then
                    self:syncHardcoverFinish(md5, rec, map[md5], map)
                elseif rec.percent then
                    local Trapper = require("ui/trapper")
                    Trapper:wrap(function()
                        local completed, ok = Trapper:dismissableRunInSubprocess(function()
                            return doHardcoverPushProgress(token, c.id, rec.percent)
                        end, {})
                        -- Only a push that landed empties the queue. Cleared
                        -- unconditionally, a pick made offline threw the
                        -- waiting progress away; left queued, the drain below
                        -- (and every later one) sends it.
                        if completed and ok then
                            local m = loadHardcoverMap()
                            if m[md5] and m[md5].book_id == c.id then m[md5].last_percent = rec.percent; saveHardcoverMap(m) end
                            Bookbridge.hcPendingDrop(md5, rec)
                        end
                        UIManager:scheduleIn(1, function() Trapper:wrap(function() self:processHardcoverPending() end) end)
                    end)
                end
            end,
        }}
    end
    rows[#rows + 1] = {{
        text = _("None of these -- don't sync this book"),
        callback = function()
            UIManager:close(dialog)
            map = loadHardcoverMap()
            map[md5] = { decision = "skip", title = rec.title }; saveHardcoverMap(map); self:clearHardcoverPending(md5)
        end,
    }}
    rows[#rows + 1] = {{ text = _("Not now"), callback = function() UIManager:close(dialog) end }}
    dialog = ButtonDialog:new{
        title = T(_("Which Hardcover book is\n%1?"), rec.title or _("this book")),
        title_align = "left",
        buttons = rows,
    }
    UIManager:show(dialog, "ui")
end

-- Looks this book up on Hardcover while it is being OPENED, and keeps the
-- answer in memory for the close-time confirm.
--
-- The confirm dialog used to run the search itself, so it could not appear
-- until a network round trip finished -- at the exact moment the reader is
-- tearing down and (on a Kindle) the radio may still be waking. Doing it here
-- instead costs the same one request, but spends it while the book is opening,
-- the network is already up, and nobody is waiting on a dialog.
--
-- In-memory on purpose: a book is always opened before it is closed in the
-- same session, and nothing here is worth persisting or going stale.
function Bookbridge:prefetchHardcoverMatch()
    if not self.hardcover_progress_sync then return end
    if not self.hardcover_token or self.hardcover_token == "" then return end
    if hc_rejected_token and hc_rejected_token == self.hardcover_token then return end
    local ui = self.ui
    if not ui or not ui.document or not ui.doc_settings then return end
    local md5 = ui.doc_settings:readSetting("partial_md5_checksum")
    if not md5 or md5 == "" then return end

    self._hc_prefetch = self._hc_prefetch or {}
    self._hc_prefetch_inflight = self._hc_prefetch_inflight or {}
    if self._hc_prefetch[md5] then return end          -- already looked up this session
    if self._hc_prefetch_inflight[md5] then return end -- already looking
    local entry = loadHardcoverMap()[md5]
    if entry and entry.decision then return end        -- already decided; nothing to ask

    local props = (ui.document.getProps and ui.document:getProps()) or {}
    local title, author = props.title, props.authors
    if not title or title == "" then debugLog("[hc] prefetch: no title, skipping"); return end
    local token, lang = self.hardcover_token, self.hardcover_language
    local identifiers = props.identifiers
    debugLog("[hc] prefetch: looking up " .. tostring(title))
    local Trapper = require("ui/trapper")
    self._hc_prefetch_inflight[md5] = true
    Trapper:wrap(function()
        local completed, book_id, ft, fa, _err, ranked, confident, unreachable, edition = Trapper:dismissableRunInSubprocess(function()
            return doHardcoverFindBook(token, title, author, lang, identifiers)
        end, {})   -- invisible and non-dismissable; see the note in processHardcoverPending
        self._hc_prefetch_inflight[md5] = nil
        if not completed then debugLog("[hc] prefetch: interrupted"); return end
        -- A miss is cached too, so the close costs no network either way.
        if unreachable then
            -- Offline (or Hardcover down): cache nothing, so the close looks
            -- again -- a cached "nothing" here once sent a book straight to
            -- the review list with no candidates.
            debugLog("[hc] prefetch: Hardcover unreachable (" .. tostring(_err) .. "); will look up at close")
            return
        end
        self._hc_prefetch[md5] = { book_id = book_id, title = ft, author = fa, ranked = ranked, confident = confident, edition = edition }
        debugLog("[hc] prefetch: " .. (book_id
            and ((confident and "confident match " or "uncertain match ") .. tostring(ft) .. " by " .. tostring(fa))
            or "no match"))
    end)
end

-- Wi-Fi came back: push anything that piled up while offline.
--
-- The queue itself already exists and needs no network: closing a book writes
-- the percentage to the pending file locally, and a push that fails leaves the
-- record in place to retry. What was missing was a trigger -- until now
-- pending work only moved on the next close or resume, so progress read on a
-- plane sat there until you happened to close another book.
function Bookbridge:onNetworkConnected()
    self:pullReadestPositionWhenOnline()
    -- (a moment for the connection to settle; throttled inside; only when
    -- Readest can sync at all)
    if self.readestSyncReady and self:readestSyncReady() then
        UIManager:scheduleIn(6, function() self:syncNow("network") end)
    end
    if self.auto_update then
        UIManager:scheduleIn(5, function() self:autoCheckForUpdate("network") end)
    end
    if not self.hardcover_progress_sync then return end
    if not self.hardcover_token or self.hardcover_token == "" then return end
    if next(loadHardcoverPending()) == nil then return end
    debugLog("[hc] network back: flushing queued reading progress")
    -- A moment for the connection to actually settle before using it.
    UIManager:scheduleIn(2, function()
        local Trapper = require("ui/trapper")
        Trapper:wrap(function() self:processHardcoverPending() end)
    end)
end

-- Book opened: warm the Hardcover match in the background. Delayed so it never
-- competes with rendering the first page.
function Bookbridge:onReaderReady()
    -- Bookshelf loads its parking module lazily; by reader-ready it has
    -- (the shelf opened this book), and if not there is nothing to park.
    if self:hookBookshelfPark() then debugLog("[hc] bookshelf parking hooked") end
    if not self.hardcover_progress_sync then return end
    UIManager:scheduleIn(3, function() self:prefetchHardcoverMatch() end)
end

-- Bookshelf's "hot parking" (on by default): closing a book from the shelf
-- does not close it. The shelf is lifted over the still-open reader, and the
-- real close -- the CloseDocument event above -- runs only after 30-40 s of
-- no input, or the moment the menu is opened. On both devices that was the
-- whole "the notice only shows when I open the menu / after 15 s" story:
-- nothing was hidden, the plugin had not been told the book was closed. So
-- the park IS the close here: capture and sync at that instant. The later
-- real close captures the same position and pushes nothing (see
-- processHardcoverPending's same-position branch).
--
-- Two ways to hear about it: wrap Park.park itself once Bookshelf has loaded
-- that module (precise), and the CloseConfigMenu event Park.park sends
-- just before it raises the shelf (reaches plugins; CloseReaderMenu does
-- not), checked a tick later against Park.isParked().
local function bookshelfPark()
    local Park = package.loaded["lib/bookshelf_reader_park"]
    return type(Park) == "table" and Park or nil
end

function Bookbridge:hookBookshelfPark()
    local Park = bookshelfPark()
    if not Park or type(Park.park) ~= "function" or Park._shelfmark_hooked then return Park ~= nil end
    local orig = Park.park
    Park.park = function(...)
        local parked = orig(...)
        if parked then
            local ok, rui = pcall(function() return require("apps/reader/readerui").instance end)
            -- ui.bookbridge since the 2026-09-08 rename; ui.shelfmark was never
            -- set after it, so this wrap caught nothing and every park after
            -- the first (the CloseConfigMenu fallback stops once hooked)
            -- waited for the real close.
            local sm = ok and rui and (rui.bookbridge or rui.shelfmark)
            if sm and sm.onBookshelfParked then pcall(function() sm:onBookshelfParked() end) end
        end
        return parked
    end
    Park._shelfmark_hooked = true
    return true
end

function Bookbridge:onCloseConfigMenu()
    UIManager:nextTick(function()
        -- The module may not have existed at reader-ready (Bookshelf loads it
        -- on first use, and on the desktop that first use WAS this park); hook
        -- it now so the next park is caught by the wrap rather than this path.
        local Park = bookshelfPark()
        local already_hooked = Park and Park._shelfmark_hooked
        self:hookBookshelfPark()
        if already_hooked then return end
        -- CloseConfigMenu fires on ordinary reader-menu navigation (opening
        -- the font/page settings, reloading, switching documents), not just
        -- a genuine bookshelf park -- so once the direct hook above is
        -- active, a real park is always caught through it and this
        -- isParked() poll must stop running. Left active it produced
        -- several false "parked under the shelf" triggers per minute of
        -- normal reading (2026-09-15), each one wrongly treated as the book
        -- closing and kicking off a live Hardcover/CWA sync attempt --
        -- visible to the reader as a disruptive "connection failed" popup
        -- every time the font/margin panel closed.
        Park = bookshelfPark()
        if Park and type(Park.isParked) == "function" and Park.isParked() then self:onBookshelfParked() end
    end)
end

function Bookbridge:onBookshelfParked()
    local now = os.time()
    if self._hc_park_at and now - self._hc_park_at < 5 then return end
    self._hc_park_at = now
    debugLog("[hc] parked under the shelf: treating it as the close")
    self:onCloseDocument()
end

-- Fires in the reader when a document closes (and, via onBookshelfParked,
-- when Bookshelf parks it): capture now, sync a moment later off the
-- teardown path.
function Bookbridge:onCloseDocument()
    self:captureReadingProgress()
    if self.hardcover_progress_sync and self.hardcover_token and self.hardcover_token ~= "" then
        -- A match prefetched at open costs no network: decide and push on the
        -- next tick, once the shelf/file manager is on the stack beneath the
        -- notice. Without one, wait for the file manager to finish painting.
        local ui = self.ui
        local md5 = ui and ui.doc_settings and ui.doc_settings:readSetting("partial_md5_checksum")
        -- An earlier build (2026-09-18) added a synchronous placeholder
        -- notice right here, to give instant feedback during what was then
        -- a genuine 25-40s wait for the real one. That wait turned out to
        -- be a missing UIManager:forceRePaint() call in showAfterCloseNotice
        -- (see its own comment) -- with that actually fixed, the real
        -- notice now lands within a few seconds of closing, same as any
        -- ordinary network round trip, and the placeholder was removed:
        -- confirmed live it was adding its own extra flash on top of the
        -- real notice's, for no benefit once the wait it was covering for
        -- no longer exists.
        local warm = md5 and self._hc_prefetch and self._hc_prefetch[md5]
        if warm then
            debugLog("[hc] close: prefetched match on hand, deciding next tick")
            UIManager:nextTick(function()
                local Trapper = require("ui/trapper")
                Trapper:wrap(function() self:processHardcoverPending() end)
            end)
            return
        end
        -- Just long enough for the FileManager to finish painting; the dialog
        -- no longer cares about stray input, so this needn't be generous.
        UIManager:scheduleIn(0.4, function()
            local Trapper = require("ui/trapper")
            Trapper:wrap(function() self:processHardcoverPending() end)
        end)
    end
end

-- Device sleeping: capture now, push on the next resume (a scheduled push
-- wouldn't survive the sleep). No-op in FileManager (no document).
-- ===== Phone receiver (port 8090) =====
-- A tiny HTTP listener for two things a phone does for the reader: the page
-- behind "Type on your phone" (POST /type puts what's typed into the open
-- box), and "Set up another device", whose encrypted settings it serves once
-- (GET /pair/<code>). It runs only while one of those is open: started by
-- typeOnPhone / showSetupQrCode, stopped when their session or offer runs
-- out (stopReceiverWhenIdle) and when the device sleeps. It used to run all
-- the time for a share-text-from-the-phone shortcut (GET /clip); stopping
-- and starting it with every book opened and closed cost ~90 ms each way
-- on a Kindle, and the shortcut is gone (v0.9.8).
-- (BOOKBRIDGE_CLIPBOARD_PORT: another port, for a desktop where 8090 is taken)
-- (CLIPBOARD_RECEIVER_PORT and CLIP are declared above the PAIR block: the
-- pairing code, earlier in this file, serves its offer through them)
package.loaded["bookbridge.clipboard_receiver"] = CLIP

-- The page a phone gets at http://<reader>:8090. Plain HTML, no scripts
-- needed; {{msg}} is replaced with "Sent" (or nothing).
local PHONE_PAGE = [==[<!doctype html>
<html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Type for your reader</title>
<style>
:root{color-scheme:light dark;--ink:#1d1b18;--soft:#6b665f;--bg:#f7f5f0;--card:#fff;--line:#d9d4ca;--ok:#2e6b3a;--bad:#9a2f22}
@media (prefers-color-scheme:dark){:root{--ink:#ece8e1;--soft:#a39e95;--bg:#191816;--card:#22211e;--line:#3a3833;--ok:#7cc48a;--bad:#e58b7d}}
body{margin:0;background:var(--bg);color:var(--ink);font:17px/1.5 system-ui,sans-serif}
main{max-width:28rem;margin:0 auto;padding:2.5rem 1rem}
h1{font-size:1.5rem;margin:0 0 .25rem}
p{color:var(--soft);margin:.25rem 0 1.5rem}
form{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:1.25rem}
textarea{width:100%;box-sizing:border-box;min-height:7rem;font:1.05rem/1.4 ui-monospace,monospace;padding:.6rem .7rem;border:1px solid var(--line);border-radius:6px;background:var(--bg);color:var(--ink)}
button{margin-top:1rem;width:100%;font:600 1rem system-ui,sans-serif;padding:.75rem;border:0;border-radius:6px;background:var(--ink);color:var(--bg)}
.msg{padding:.8rem 1rem;border-radius:8px;margin:0 0 1rem;border:1px solid var(--line);background:var(--card)}
.ok{color:var(--ok)}.bad{color:var(--bad)}
</style></head><body><main>
<h1>Type for your reader</h1>
<p>What you send goes into the box that's open on the reader. Paste a key, a password or a long address here instead of typing it there.</p>
{{msg}}
<form method="post" action="/type"{{hide}}>
<input type="hidden" name="t" value="{{t}}">
<textarea name="text" autofocus autocapitalize="off" autocorrect="off" spellcheck="false" placeholder="Type or paste here"></textarea>
<button type="submit">Send to the reader</button>
</form>
</main></body></html>]==]

function Bookbridge:_clipboardSend(client, code, body, content_type)
    if not CLIP.server then return end
    local status = ({ [200] = "200 OK", [400] = "400 Bad Request", [404] = "404 Not Found" })[code] or "200 OK"
    body = body or ""
    local response = table.concat({
        "HTTP/1.1 " .. status,
        "Content-Type: " .. (content_type or "text/plain") .. "; charset=utf-8",
        "Cache-Control: no-store",
        "Content-Length: " .. tostring(#body),
        "Access-Control-Allow-Origin: *",
        "Connection: close",
        "",
        body,
    }, "\r\n")
    pcall(function() CLIP.server:send(response, client) end)
end

-- The text box phone text may go into: the top window's own field (the
-- on-screen keyboard's box, or a dialog's focused field) -- never one buried
-- under another window, and never KOReader's Terminal, whose box runs what
-- it is given as shell commands. Skips the "type on your phone" code itself.
-- Duck-typed on addChars, so it doesn't depend on a specific class. nil
-- when there is none, and the clipboard is the fallback.
local function findFocusedInputText()
    local stack = UIManager._window_stack
    if type(stack) ~= "table" then return nil end
    for i = #stack, 1, -1 do
        local win = stack[i]
        local w = type(win) == "table" and (win.widget or win) or nil
        if type(w) == "table" and w ~= CLIP.qr then
            local box = w.inputbox
            if not (type(box) == "table" and type(box.addChars) == "function") then
                box = w._input_widget
                if not (type(box) == "table" and type(box.addChars) == "function") then
                    box = (type(w.addChars) == "function" and w.focused) and w or nil
                end
            end
            if box and box.strike_callback then return nil end
            return box
        end
    end
    return nil
end

-- GET /pair/<code>: the encrypted settings offered by showSetupQrCode,
-- served once. A wrong selector counts; ten of them end the offer.
function Bookbridge:_onPairRequest(path, method, client)
    local offer = CLIP.pair
    if offer and os.time() > offer.expires then CLIP.pair, offer = nil, nil end
    local code = method == "GET" and path:match("^/pair/(%x+)$") or nil
    if not offer or not code then return self:_clipboardSend(client, 404, "gone") end
    if code:lower() ~= offer.code then
        offer.tries = (offer.tries or 0) + 1
        if offer.tries >= PAIR.MAX_TRIES then
            CLIP.pair = nil
            debugLog("[pair] offer dropped after " .. offer.tries .. " wrong codes")
        end
        return self:_clipboardSend(client, 404, "gone")
    end
    CLIP.pair = nil
    debugLog("[pair] settings handed to the other reader")
    self:_clipboardSend(client, 200, JSON.encode({ ciphertext = offer.blob_b64 }), "application/json")
    -- (done: the receiver goes once nothing else is waiting)
    UIManager:nextTick(function() self:stopReceiverWhenIdle() end)
end

function Bookbridge:_onClipboardRequest(data, client)
    local util = require("util")
    local uri = data and data:match("^%u+%s+([^%s]+)%s+HTTP/%d%.%d")
    if not uri then
        return self:_clipboardSend(client, 400, "Bad request")
    end
    local path, query = uri:match("^([^?]*)%??(.*)$")
    local method = data:match("^(%u+)")
    if path:match("^/pair/") then return self:_onPairRequest(path, method, client) end
    local function param(q, name)
        for pair in ((q or "") .. "&"):gmatch("([^&]*)&") do
            local k, v = pair:match("^([^=]*)=(.*)$")
            -- application/x-www-form-urlencoded: '+' is a space, then %XX
            if k == name then return util.urlDecode((v:gsub("%+", " "))) or "" end
        end
    end
    -- The typing page (a phone on the same Wi-Fi types a key, a password or
    -- a long address there instead of on the reader's keyboard) only works
    -- with the token in the code the reader showed: other devices on the
    -- network, and other web pages the phone has open, can't use it.
    local session = CLIP.session
    if session and os.time() > session.expires then
        CLIP.session, session = nil, nil
    end
    local function page(msg, token)
        local html = PHONE_PAGE:gsub("{{msg}}", msg or ""):gsub("{{t}}", token or "")
            :gsub("{{hide}}", token and "" or " hidden")
        return self:_clipboardSend(client, 200, html, "text/html")
    end
    local no_session = '<div class="msg bad">This page works from the code on your reader: open a box there, tap <b>Type on your phone</b> and scan its code again.</div>'
    if (path == "/" or path == "") and method == "GET" then
        local t = param(query, "t")
        if session and t == session.token then return page(nil, t) end
        return page(no_session)
    end
    if not (path == "/type" and method == "POST") then
        return self:_clipboardSend(client, 404, "Not found")
    end
    -- the body follows the headers the server already read
    local len = tonumber(data:lower():match("\ncontent%-length:%s*(%d+)")) or 0
    if len > 64 * 1024 then
        return page('<div class="msg bad">That is too long to send.</div>', session and session.token)
    end
    local body = ""
    if len > 0 then
        local got, _err, partial = client:receive(len)
        body = got or partial or ""
    end
    if not (session and param(body, "t") == session.token) then return page(no_session) end
    local text = param(body, "text") or ""
    -- Phone line endings, and no control characters: a newline in a one-line
    -- box would press its Enter.
    text = text:gsub("\r\n?", "\n"):gsub("[%z\1-\9\11-\31\127]", "")
    -- (a phone's text box adds a trailing newline or space to a pasted key)
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
    local target = findFocusedInputText()
    -- one-line box: a key that wrapped on the phone arrives in one piece
    if target and not target.allow_newline then text = text:gsub("\n", "") end
    if text == "" then
        return page('<div class="msg bad">Nothing to send -- type something first.</div>', session.token)
    end
    -- The link has done its job once something arrived, and it used to stay
    -- good for the rest of its ten minutes -- for anyone who saw the code or
    -- the phone's history. Now it ends here. Only a dialog with several
    -- boxes (a login: name, then password) keeps it, for two more minutes
    -- after each send, so the next box doesn't need a second scan.
    local again = session.several and session.token or nil
    if again then
        session.until_at = session.until_at or session.expires   -- (the ten minutes it was given)
        session.expires = math.min(session.until_at, os.time() + 120)
    else
        CLIP.session = nil
    end
    local more = again and ' For the next box, tap it on the reader, then send again here (within two minutes).'
        or ' To send something else, tap <b>Type on your phone</b> on the reader again.'
    page(target and '<div class="msg ok">Sent. It\'s in the box on your reader.' .. more .. '</div>'
        or '<div class="msg ok">Sent -- but no box is open on the reader, so it\'s on its clipboard: hold a box there and choose Paste.' .. more .. '</div>',
        again)
    -- Into the open box; the clipboard only when there is none (typed keys
    -- and passwords don't linger on the clipboard).
    local Device = require("device")
    if not target and Device.input and Device.input.setClipboardText then
        Device.input.setClipboardText(text)
    end
    debugLog("[clipboard] received " .. tostring(#text) .. " chars")
    -- (often a key or a password, so it isn't shown)
    local preview = T(_("%1 characters from your phone"), #text)
    UIManager:nextTick(function()
        -- the "type on your phone" code has done its job
        if CLIP.qr and UIManager:isWidgetShown(CLIP.qr) then
            UIManager:close(CLIP.qr)
        end
        CLIP.qr = nil
        -- (the reply is out: the receiver stops now, or when the two minutes are up)
        self:stopReceiverWhenIdle()
        local box = findFocusedInputText()
        local pasted = false
        if box then
            pasted = pcall(function() box:addChars(text) end)
        end
        local msg = pasted and T(_("Pasted: %1"), preview) or T(_("Clipboard: %1"), preview)
        local ok = pcall(function()
            require("ui/widget/notification"):notify(msg)
        end)
        if not ok then
            UIManager:show(InfoMessage:new{ text = msg, timeout = 2 })
        end
    end)
end

-- "Type on your phone": shows a code for http://<this reader>:8090 over
-- whatever text box is open. The phone's page sends what's typed straight
-- into that box (and this code closes itself when it arrives).
function Bookbridge:typeOnPhone()
    self:startClipboardReceiver()
    local ip = localAddress()
    if not ip or not CLIP.server then
        self:stopReceiverWhenIdle()
        UIManager:show(InfoMessage:new{
            text = not ip and _("Typing on your phone needs this reader on Wi-Fi. Connect it, then try again.")
                or T(_("Couldn't open port %1 on this reader for the phone (something else is using it)."), CLIPBOARD_RECEIVER_PORT),
            timeout = 4,
        })
        return
    end
    -- a fresh token for the page, good for ten minutes
    local f = io.open("/dev/urandom", "rb")
    local bytes = f and f:read(8)
    if f then f:close() end
    if not bytes or #bytes < 8 then bytes = tostring(math.random()) .. tostring(os.time()) end
    local token = (bytes:gsub(".", function(c) return string.format("%02x", c:byte()) end)):sub(1, 16)
    local session = { token = token, expires = os.time() + 600 }
    CLIP.session = session
    self:stopReceiverWhenIdle()
    local url = "http://" .. ip .. ":" .. CLIPBOARD_RECEIVER_PORT .. "/?t=" .. token
    -- say which box it fills (in a dialog with several, the focused one;
    -- a box without a hint goes by its dialog's title)
    local box = findFocusedInputText()
    local where = box and type(box.hint) == "string" and box.hint ~= "" and box.hint
    local several = false
    if box then
        local stack = UIManager._window_stack
        for i = #stack, 1, -1 do
            local w = stack[i].widget
            if w and w._input_widget == box then
                if not where and type(w.title) == "string" and w.title ~= "" then where = w.title end
                several = type(w.input_fields) == "table" and #w.input_fields > 1
                session.several = several or nil
                break
            end
        end
    end
    local Screen = require("device").screen
    CLIP.qr = HardcoverReviewQR:new{
        message = (where and T(_("Fills: %1"), where) .. "\n\n" or "")
            .. _("Scan this with your phone's camera (on the same Wi-Fi) and type or paste there.")
            .. (several and "\n" .. _("To fill a different box, tap it first.") or ""),
        qr_text = url,
        qr_side = math.floor(math.min(Screen:getWidth(), Screen:getHeight()) * 0.45),
        timeout = 600,
    }
    UIManager:show(CLIP.qr)
end

-- A dialog button row for it (dialogs add it under their own buttons).
function Bookbridge:phoneButtonRow()
    return { { text = _("Type on your phone"), callback = function() self:typeOnPhone() end } }
end

-- The receiver stays up only while a typing code or a settings offer is
-- still good: stopped now when neither is, else checked again when the
-- later of them runs out.
function Bookbridge:stopReceiverWhenIdle()
    if CLIP.idle then UIManager:unschedule(CLIP.idle); CLIP.idle = nil end
    local now, untl = os.time(), nil
    for _unused, held in ipairs({ CLIP.session or false, CLIP.pair or false, CLIP.grace or false }) do
        if held and held.expires and held.expires > now then untl = math.max(untl or 0, held.expires) end
    end
    if not untl then
        if CLIP.server or CLIP.retry then
            debugLog("[clipboard] nothing waiting for the phone: receiver stopped")
            self:stopClipboardReceiver()
        end
        return
    end
    CLIP.idle = function()
        CLIP.idle = nil
        self:stopReceiverWhenIdle()
    end
    UIManager:scheduleIn(untl - now + 1, CLIP.idle)
end

function Bookbridge:startClipboardReceiver()
    -- (a closed instance -- e.g. a wake's delayed start after a book opened
    -- -- must not take the receiver back from the live one)
    if self._closed then return end
    CLIP.owner = self
    if CLIP.server then return end
    local ok_srv, SimpleTCPServer = pcall(require, "ui/message/simpletcpserver")
    if not ok_srv then
        debugLog("[clipboard] no simpletcpserver: " .. tostring(SimpleTCPServer))
        return
    end
    local server = SimpleTCPServer:new{
        host = "*",
        port = CLIPBOARD_RECEIVER_PORT,
        receiveCallback = function(d, c) return CLIP.owner:_onClipboardRequest(d, c) end,
    }
    -- Reading a request: a second at most and a few lines, then it's dropped.
    -- SimpleTCPServer's own loop waits as long as lines keep trickling in,
    -- on the UI thread, so a slow sender could freeze the reader.
    server.waitEvent = function(srv)
        local client = srv.server:accept()
        if not client then return end
        client:settimeout(0.1, "t")
        local lines, size, deadline = {}, 0, socket.gettime() + 1
        while true do
            local line = client:receive("*l")
            size = size + #(line or "")
            if not line or #lines >= 40 or size > 16384 or socket.gettime() > deadline then
                client:close()
                return
            end
            lines[#lines + 1] = line
            if line == "" then
                client:settimeout(0.5, "t")
                return srv.receiveCallback(table.concat(lines, "\r\n"), client)
            end
        end
    end
    local ok, err = server:start()
    if not ok then
        -- The port is still held a moment after it was let go: a background
        -- task forked while the receiver was up (a Readest upload, a source
        -- search) keeps a copy of the socket until it exits. Seen on Matt's
        -- Kindle 2026-10-07: closing a book stopped the receiver, the restart
        -- found the port taken, and nothing listened again until the next
        -- wake. So it tries again, every 3 s for a minute.
        CLIP.retries = (CLIP.retries or 0) + 1
        debugLog("[clipboard] failed to start: " .. tostring(err)
            .. (CLIP.retries <= 20 and (" -- again in 3 s (" .. CLIP.retries .. ")") or " -- giving up"))
        if CLIP.retries <= 20 then
            if CLIP.retry then UIManager:unschedule(CLIP.retry) end
            CLIP.retry = function()
                CLIP.retry = nil
                if CLIP.owner and not CLIP.owner._closed then CLIP.owner:startClipboardReceiver() end
            end
            UIManager:scheduleIn(3, CLIP.retry)
        end
        return
    end
    CLIP.retries = nil
    if CLIP.retry then UIManager:unschedule(CLIP.retry); CLIP.retry = nil end
    CLIP.server = server
    CLIP.mq = UIManager:insertZMQ(server)
    -- (the firewall opens only once the port is ours, and once)
    local Device = require("device")
    -- (-C first: the rules outlive KOReader until the Kindle reboots, so a
    -- restart would otherwise add another pair every time)
    if Device:isKindle() and not CLIP.fw then
        local rin = "INPUT -p tcp --dport " .. CLIPBOARD_RECEIVER_PORT .. " -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT"
        local rout = "OUTPUT -p tcp --sport " .. CLIPBOARD_RECEIVER_PORT .. " -m conntrack --ctstate ESTABLISHED -j ACCEPT"
        os.execute("iptables -C " .. rin .. " 2>/dev/null || iptables -A " .. rin .. " 2>/dev/null")
        os.execute("iptables -C " .. rout .. " 2>/dev/null || iptables -A " .. rout .. " 2>/dev/null")
        CLIP.fw = true
    end
    debugLog("[clipboard] receiver listening on " .. CLIPBOARD_RECEIVER_PORT)
end

function Bookbridge:stopClipboardReceiver()
    -- (whichever instance started it: it's one receiver per KOReader, and
    -- since v0.9.8 a book closing no longer stops it)
    -- (no retry or idle check left waiting: nobody should be listening)
    if CLIP.retry then UIManager:unschedule(CLIP.retry); CLIP.retry = nil end
    if CLIP.idle then UIManager:unschedule(CLIP.idle); CLIP.idle = nil end
    CLIP.retries = nil
    CLIP.grace = nil
    if CLIP.fw then
        os.execute("iptables -D INPUT -p tcp --dport " .. CLIPBOARD_RECEIVER_PORT ..
            " -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT 2>/dev/null")
        os.execute("iptables -D OUTPUT -p tcp --sport " .. CLIPBOARD_RECEIVER_PORT ..
            " -m conntrack --ctstate ESTABLISHED -j ACCEPT 2>/dev/null")
        CLIP.fw = nil
    end
    if CLIP.mq then
        UIManager:removeZMQ(CLIP.mq)
        CLIP.mq = nil
    end
    if CLIP.server then
        pcall(function() CLIP.server:stop() end)
        CLIP.server = nil
    end
    CLIP.session = nil
    CLIP.pair = nil
end

function Bookbridge:onCloseWidget()
    -- (the phone receiver, when a code is open, carries on into the next file
    -- browser or book and stops on its own -- see stopReceiverWhenIdle)
    self._closed = true
end

function Bookbridge:onSuspend()
    self:stopClipboardReceiver()
    self:captureReadingProgress(true)
    self:pushReadestPositionBeforeSleep()
    -- today's page turns out to your other devices while Wi-Fi is still up
    pcall(self.syncNow, self, "sleep")
end

-- On a Kindle wake the Readest plugin pulls the open book's position 1 s in,
-- before Wi-Fi is back, and hands the retry to KOReader -- which is already
-- restoring Wi-Fi itself and drops it ("A previous connection attempt is
-- still ongoing!"). Readest only re-pulls on NetworkConnected when Wi-Fi's
-- action is "prompt", so with "turn on" a position read further on another
-- device never arrived (confirmed live 2026-09-25). Run Readest's own
-- background pull once the network is actually up. Not straight away:
-- NetworkConnected can fire while the Kindle is still renewing its DHCP lease
-- ("stale DHCP lease detected, forcing re-DHCP"), and a pull 1 s later failed
-- silently while a manual pull a minute later worked (confirmed live). So pull
-- at +5 s and again at +15 s; a pull that finds nothing newer changes nothing.
-- Same guards as the sleep push, re-checked when each pull fires.
local READEST_PULL_DELAYS = { 5, 15 }
function Bookbridge:pullReadestPositionWhenOnline()
    local ui = self.ui
    local rs = ui and ui.document and ui.readest
    if type(rs) ~= "table" or type(rs.scheduleBackgroundPull) ~= "function" then return end
    local s = rs.settings
    if type(s) ~= "table" or not s.auto_sync or not s.access_token then return end
    for _unused, delay in ipairs(READEST_PULL_DELAYS) do
        UIManager:scheduleIn(delay, function()
            if not ui.document or ui.readest ~= rs then return end   -- book closed meanwhile
            local ok, err = pcall(function() rs:scheduleBackgroundPull(0) end)
            debugLog("[readest] network back: position pull at +" .. delay .. "s "
                .. (ok and "started" or ("failed: " .. tostring(err))))
        end)
    end
    debugLog("[readest] network back: position pulls scheduled (+5s, +15s)")
end

-- Reading a book on the Kindle puts it in Readest: after a few page turns in
-- one sitting (a peek doesn't count), the Kindle's exact file is uploaded the
-- way Readest's own "Upload to Cloud" does it, so the phone/iPad open the same
-- bytes and progress syncs. Quiet (no popups); skipped when the book is
-- already uploaded, Readest auto-sync is off, or the device is offline (the
-- next sitting tries again). Uses the Readest plugin's own store and upload
-- code; everything is duck-typed and pcall'd, so a Readest update that moves
-- these internals turns this off rather than breaking anything.
local READEST_AUTO_UPLOAD_PAGES = 5
function Bookbridge:onPageUpdate()
    if not self.readest_upload then return end   -- (opt-in: Bookbridge > Readest sync)
    local ui = self.ui
    if not (ui and ui.document) or self._rd_upload_done then return end
    self._rd_pages = (self._rd_pages or 0) + 1
    if self._rd_pages < READEST_AUTO_UPLOAD_PAGES then return end
    self._rd_upload_done = true   -- once per sitting, whatever happens
    -- (not here: this runs before the page is drawn, and the upload stops
    -- the screen -- Readest renders the cover and sends the file without
    -- letting go, ~3 s on a Kindle, which made that page turn take 1.6 s.
    -- A moment after the page is up, while it's being read; the cover and
    -- the upload apart.)
    local doc = ui.document
    UIManager:scheduleIn(2, function()
        if not (self.ui and self.ui.document == doc) then return end
        self:readestCoverFromOpenBook()
        UIManager:scheduleIn(2, function()
            if self.ui and self.ui.document == doc then self:autoUploadToReadest() end
        end)
    end)
end

-- Readest sends a cover with the book, and without one on hand it opens a
-- second copy of the book to get it (a second of frozen screen on a
-- Kindle): leave it one from the book that's already open, where it looks.
function Bookbridge:readestCoverFromOpenBook()
    local ui = self.ui
    local hash = ui and ui.doc_settings and ui.doc_settings:readSetting("partial_md5_checksum")
    if not (ui and ui.document and hash and hash ~= "") then return end
    local dir = DataStorage:getSettingsDir() .. "/readest_covers"
    local path = dir .. "/" .. hash .. ".png"
    if lfs.attributes(path, "mode") == "file" then return end
    local ok, err = pcall(function()
        local bb = require("apps/filemanager/filemanagerbookinfo"):getCoverImage(ui.document)
        if not bb then return end
        if lfs.attributes(dir, "mode") ~= "directory" then lfs.mkdir(dir) end
        local tmp = path .. ".part"
        local wrote = bb:writeToFile(tmp, "png")
        bb:free()
        if wrote == true then os.rename(tmp, path) else os.remove(tmp) end
    end)
    if not ok then debugLog("[readest] cover from the open book failed: " .. tostring(err)) end
end

function Bookbridge:autoUploadToReadest()
    if not self.readest_upload then return end
    local ui = self.ui
    local rs = ui and ui.document and ui.readest
    if type(rs) ~= "table" or type(rs.getLibraryStore) ~= "function" then return end
    local s = rs.settings
    if type(s) ~= "table" or not s.auto_sync or not s.access_token or not s.user_id then return end
    local ok, err = pcall(function()
        local file = ui.document.file
        local hash = ui.doc_settings and ui.doc_settings:readSetting("partial_md5_checksum")
        if not file or not hash or hash == "" then return end
        local ext = file:match("%.([^./\\]+)$")
        local format
        for fmt, e in pairs(require("library.exts")) do
            if ext and e == ext:lower() then format = fmt end
        end
        if not format then return end
        local store = rs:getLibraryStore()
        if not store then return end
        local existing = store:_getRowRaw(hash)
        if existing and existing.uploaded_at and not existing.deleted_at then
            debugLog("[readest] auto-upload: already in Readest -- " .. tostring(existing.title))
            return
        end
        -- (Readest's upload holds the screen until the file is sent: not a
        -- very big one in the middle of reading, and nothing to a full account)
        local allowed, why = self:readestUploadAllowed(file)
        if not allowed then
            debugLog("[readest] auto-upload: " .. tostring(why))
            return
        end
        local NetworkMgr = require("ui/network/manager")
        if not NetworkMgr:isOnline() then
            debugLog("[readest] auto-upload: offline -- next sitting will try again")
            self._rd_upload_done = nil; self._rd_pages = 0
            return
        end
        local title = existing and existing.title
        if not title or title == "" then
            local props = ui.doc_settings:readSetting("doc_props") or {}
            title = (props.title and props.title ~= "") and props.title
                or (file:match("([^/]+)$") or file):gsub("%.[^.]+$", "")
        end
        local meta_hash
        pcall(function() meta_hash = require("readest_syncconfig"):getMetaHash(ui, store) end)
        local now = math.floor(os.time() * 1000)
        store:upsertBook({
            hash = hash, title = title, format = format, meta_hash = meta_hash,
            file_path = file, local_present = 1,
            created_at = (existing and existing.created_at) or now, updated_at = now,
            _clear_fields = { "deleted_at" },
        })
        local row = store:_getRowRaw(hash)
        debugLog("[readest] auto-upload: uploading " .. tostring(title))
        require("library.syncbooks").uploadAndRecord(row, {
            sync_auth  = require("readest_syncauth"),
            sync_path  = rs.path,
            settings   = s,
            store      = store,
            covers_dir = DataStorage:getSettingsDir() .. "/readest_covers",
        }, function(success, msg, status)
            debugLog("[readest] auto-upload: " .. tostring(title) .. " "
                .. (success and "uploaded" or ("failed: " .. tostring(msg or status))))
        end)
    end)
    if not ok then debugLog("[readest] auto-upload failed: " .. tostring(err)) end
end


-- ===== SYNC begin =====
-- Your devices in step, through the Readest cloud: reading statistics both
-- ways (Readest's plugin merges other devices' page turns into this one's
-- statistics), the
-- library (books in the library folder go up; books being read on another
-- device come down) and the cloud book list. Readest's plugin only does
-- this around an open book (it pushes when a book closes, pulls when one
-- opens), so a device that lives on the home screen, or sleeps with Wi-Fi
-- off, never caught up; Bookbridge runs it on wake, on Wi-Fi coming back,
-- and just before sleep (statistics only). It never
-- turns Wi-Fi on.
local SYNC = {
    MIN_GAP = 10 * 60,              -- between automatic runs
    UPLOAD_BATCH = 5,               -- books per run (a big library trickles up)
    UPLOAD_MAX_BYTES = 40 * 1024 * 1024,
    QUOTA_BACKOFF = 24 * 3600,      -- after "storage full", try again a day later
    READING_WINDOW = 30 * 86400,    -- "being read": touched within this
    last = 0,                       -- the last automatic run (any instance)
    hashes = {},                    -- path -> { size, mtime, hash }
    uploading = false,
}

-- The Readest plugin, when it can sync: loaded, signed in, auto sync on.
-- -> rs | nil, why
function SYNC.readest(bb)
    local rs = bb.ui and bb.ui.readest
    if type(rs) ~= "table" or type(rs.settings) ~= "table" then return nil, _("The Readest plugin isn't installed or loaded.") end
    local st = rs.settings
    if not st.access_token or not st.user_id then return nil, _("Sign in to Readest first (Bookbridge > Readest sync).") end
    if not st.auto_sync then return nil, _("Readest's auto sync is off (Bookbridge > Readest sync).") end
    return rs
end

function SYNC.online()
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    return ok and NetworkMgr and NetworkMgr:isOnline() or false
end

-- What Bookbridge calls inside Readest's plugin. Readest updates itself, and
-- a function it renamed used to cost one step of the sync with nothing to
-- show for it but a line in the debug log. Names only: a function that kept
-- its name and changed what it takes is not seen here.
SYNC.NEEDS = {
    plugin = { "pushBookStats", "pullBookStats", "pushBookConfig", "scheduleBackgroundPull", "getLibraryStore" },
    modules = {
        { "library.syncbooks", "syncBooks", "uploadAndRecord" },
        { "library.downloadqueue", "start" },
        { "library.librarystore", "_getRowRaw", "upsertBook", "listCloudOnlyBooks" },
        { "library.exts" },
        { "readest_syncauth", "login" },
        { "readest_syncconfig", "getMetaHash" },
    },
}

-- -> the names this Readest no longer has ({} when all is there). It only
-- reports: nothing is refused on its word, each step still runs and fails
-- by itself. A module that is there on disk and won't load yet is not
-- "gone" (Readest can arrive seconds after Bookbridge), and the answer is
-- kept only once every module could be looked at.
function SYNC.missing(rs)
    if type(rs) ~= "table" then return {} end
    if SYNC.missing_for == rs and SYNC.missing_list then return SYNC.missing_list end
    local gone, sure = {}, true
    for _unused, name in ipairs(SYNC.NEEDS.plugin) do
        if type(rs[name]) ~= "function" then gone[#gone + 1] = name end
    end
    for _unused, need in ipairs(SYNC.NEEDS.modules) do
        local ok, mod = pcall(require, need[1])
        if ok and type(mod) == "table" then
            for i = 2, #need do
                if type(mod[need[i]]) ~= "function" then gone[#gone + 1] = need[1] .. "." .. need[i] end
            end
        else
            local file = type(rs.path) == "string" and rs.path .. "/" .. need[1]:gsub("%.", "/") .. ".lua"
            if file and lfs.attributes(file, "mode") == "file" then sure = false
            elseif file then gone[#gone + 1] = need[1] end
        end
    end
    if sure then
        SYNC.missing_for, SYNC.missing_list = rs, gone
        if #gone > 0 then
            debugLog("[sync] this Readest (" .. tostring(CO.installedVersion("readest") or "?")
                .. ") no longer has: " .. table.concat(gone, ", "))
        end
    end
    return gone
end

-- Book files under a folder (four levels down, like the Ledger's library),
-- skipping KOReader's .sdr folders, partial downloads and hidden files.
function SYNC.scan(dir, out, depth)
    out = out or {}
    depth = depth or 0
    if depth > 4 or lfs.attributes(dir, "mode") ~= "directory" then return out end
    local ok_exts, exts = pcall(require, "library.exts")
    if not ok_exts or type(exts) ~= "table" then return out end
    local by_ext = {}
    for fmt, e in pairs(exts) do by_ext[tostring(e):lower()] = fmt end
    for name in lfs.dir(dir) do
        if name ~= "." and name ~= ".." and name:sub(1, 1) ~= "." then
            local path = dir .. "/" .. name
            local mode = lfs.attributes(path, "mode")
            if mode == "directory" then
                -- (a Kindle's dictionaries are no book of yours)
                if not name:match("%.sdr$") and not SYNC.SKIP_DIRS[name:lower()] then SYNC.scan(path, out, depth + 1) end
            elseif mode == "file" and not name:match("%.downloading$") and not name:match("%.part$")
                    -- Amazon purchases and personal documents: DRM, no use anywhere else
                    and not name:match("_EBOK[%.%-_]") and not name:match("_EBSP[%.%-_]") and not name:match("_PDOC[%.%-_]")
                    and not name:match("_EBDOC[%.%-_]") then
                local fmt = by_ext[(name:match("%.([^.]+)$") or ""):lower()]
                if fmt then out[#out + 1] = { path = path, format = fmt } end
            end
        end
    end
    return out
end

-- A file's partial MD5 (the key Readest and KOReader's statistics use),
-- remembered while the file is unchanged.
function SYNC.hashOf(path)
    local attr = lfs.attributes(path)
    if not attr then return nil end
    local c = SYNC.hashes[path]
    if c and c.size == attr.size and c.mtime == attr.modification then return c.hash, attr.size end
    local ok, h = pcall(function() return require("util").partialMD5(path) end)
    if not ok or not h then return nil end
    SYNC.hashes[path] = { size = attr.size, mtime = attr.modification, hash = h }
    return h, attr.size
end

SYNC.SKIP_DIRS = { dictionaries = true, dictionary = true, dicts = true, fonts = true }

-- Is a book open on this device? (Any Bookbridge instance can ask: the
-- file browser's stays alive in callbacks after a book opens.)
function SYNC.reading()
    local ok, ReaderUI = pcall(require, "apps/reader/readerui")
    return ok and ReaderUI and ReaderUI.instance ~= nil or false
end

-- A few settings written straight into the shared settings, not the whole
-- set from whichever instance a callback captured (that would put back
-- older values another instance has since changed).
function SYNC.save(bb, keys)
    for k, v in pairs(keys) do bb[k] = v end
    local ok = pcall(function()
        local data = bb.sm_settings and bb.sm_settings.data and bb.sm_settings.data.shelfmark
        assert(data, "no settings table")
        for k, v in pairs(keys) do data[k] = v end
        bb.sm_settings:flush()
    end)
    if not ok then pcall(bb.saveAllSettings, bb) end
end

-- Is this cloud book being read on another device? Started, not finished,
-- and touched within the last month.
function SYNC.readingElsewhere(row, now)
    if type(row) ~= "table" or row.reading_status == "finished" or row.reading_status == "abandoned" then return false end
    local cur, total
    if type(row.progress_lib) == "string" and row.progress_lib ~= "" then
        local ok, p = pcall(JSON.decode, row.progress_lib)
        if ok and type(p) == "table" then cur, total = tonumber(p[1]), tonumber(p[2]) end
    end
    if not cur or not total or total <= 0 or cur <= 1 or cur >= total then return false end
    local touched = tonumber(row.updated_at) or tonumber(row.last_read_at) or 0
    return touched / 1000 >= (now or os.time()) - SYNC.READING_WINDOW
end
-- ===== SYNC end =====

-- Readest at a glance, for the status screen and the Reading Ledger:
-- { installed, loaded, signed_in, auto_sync, label } -- label one of
-- "Not installed", "Restart needed", "Disabled", "Not signed in",
-- "Auto sync off", "Update Bookbridge" (Readest renamed something
-- Bookbridge calls), "Storage full", "Synced 5 min ago", "Ready".
function Bookbridge:readestState()
    local st = self:companionState("readest")
    local rs = self.ui and self.ui.readest
    local s = type(rs) == "table" and type(rs.settings) == "table" and rs.settings or nil
    local out = { installed = st.installed or s ~= nil, loaded = s ~= nil, disabled = st.disabled,
        signed_in = s ~= nil and s.access_token ~= nil and s.user_id ~= nil, auto_sync = s ~= nil and s.auto_sync == true }
    -- (a Readest that renamed something Bookbridge calls: said here, not only in the log)
    out.missing = s ~= nil and SYNC.missing(rs) or {}
    local ago = self.readest_last_sync and os.time() - self.readest_last_sync
    if not out.installed then out.label = _("Not installed")
    elseif st.disabled then out.label = _("Disabled")
    elseif not out.loaded then out.label = _("Restart needed")
    elseif not out.signed_in then out.label = _("Not signed in")
    elseif not out.auto_sync then out.label = _("Auto sync off")
    elseif #out.missing > 0 then out.label = _("Update Bookbridge")
    elseif self.readest_quota_full_at and os.time() - self.readest_quota_full_at < SYNC.QUOTA_BACKOFF then out.label = _("Storage full")
    elseif ago and ago < 3600 then out.label = T(_("Synced %1 min ago"), math.max(1, math.floor(ago / 60)))
    elseif ago and ago < 86400 then out.label = T(_("Synced %1 h ago"), math.floor(ago / 3600))
    else out.label = _("Ready") end
    return out
end

-- One tap for whatever Readest needs next: install it, enable it, restart,
-- sign in, switch auto sync on -- or, when all is set, sync now.
function Bookbridge:readestNext()
    local st = self:readestState()
    if not st.installed then
        local Trapper = require("ui/trapper")
        return Trapper:wrap(function() self:installCompanion("readest") end)
    end
    if st.disabled then return self:enableCompanion("readest") end
    if not st.loaded then return self:askCompanionRestart({ { def = CO.DEF.readest, version = CO.installedVersion("readest") or "?", what = "installed" } }) end
    if not st.signed_in then return self:readestSignIn() end
    if not st.auto_sync then return self:readestWelcome() end
    return self:syncNow("manual", true)
end

-- Readest's own sign-in box, with the offer to type it on a phone (an
-- e-reader keyboard and a password are a poor match). Watches for the
-- sign-in to land, then switches auto sync on and says what happens now.
function Bookbridge:readestSignIn()
    local rs = self.ui and self.ui.readest
    local ok_auth, SyncAuth = pcall(require, "readest_syncauth")
    if type(rs) ~= "table" or type(rs.settings) ~= "table" or not ok_auth or type(SyncAuth) ~= "table" or not SyncAuth.login then
        -- (a Readest plugin without that entry point: its own menu)
        if self.showCompanionMenu then return self:showCompanionMenu("readest") end
        return
    end
    local function open(phone)
        SyncAuth:login(rs.settings, rs.path, _("Sign in to Readest (free account at readest.com)"), nil)
        if phone then UIManager:scheduleIn(0.3, function() self:typeOnPhone() end) end
        -- watch for it (Readest has no callback): every 3 s for 5 minutes
        local tries = 0
        local function watch()
            tries = tries + 1
            if rs.settings.access_token and rs.settings.user_id then return self:readestWelcome() end
            if tries < 100 then UIManager:scheduleIn(3, watch) end
        end
        UIManager:scheduleIn(3, watch)
    end
    local ButtonDialog = require("ui/widget/buttondialog")
    local dlg
    dlg = ButtonDialog:new{
        title = _("Sign in to Readest: your library and your reading, on every device.\n\nNo account yet? Make one free at readest.com (on your phone is easiest)."),
        buttons = {
            { { text = _("Type it on my phone"), callback = function() UIManager:close(dlg); open(true) end } },
            { { text = _("Type it here"), callback = function() UIManager:close(dlg); open(false) end } },
            { { text = _("Later"), callback = function() UIManager:close(dlg) end } },
        },
    }
    UIManager:show(dlg)
end

-- Signed in: auto sync on (everything here hangs on it), the first sync,
-- and once, what that means -- including the free plan's 500 MB.
function Bookbridge:readestWelcome()
    local rs = self.ui and self.ui.readest
    if type(rs) ~= "table" or type(rs.settings) ~= "table" then return end
    if not rs.settings.auto_sync then
        if rs.onReadestSyncToggleAutoSync then pcall(rs.onReadestSyncToggleAutoSync, rs, true)
        else rs.settings.auto_sync = true; G_reader_settings:saveSetting("readest_sync", rs.settings) end
    end
    self.readest_welcome_pending = nil
    self:saveAllSettings()
    if not self.readest_welcomed then
        self.readest_welcomed = true
        self:saveAllSettings()
        UIManager:show(InfoMessage:new{
            text = _("You're in. Readest now keeps this device in step with your others:\n\n- your library: books you get go to Readest's cloud, and a book you're reading elsewhere comes here\n- your place in every book\n- your reading statistics\n\nReadest's free plan holds 500 MB of books (a few hundred). Readest sync has the choices, and Cloud library shows everything."),
        })
    end
    UIManager:scheduleIn(1, function() self:syncNow("manual", false) end)
end

-- After Bookbridge installed Readest and KOReader restarted: straight on
-- to signing in (once; Later leaves it to the status screen).
function Bookbridge:readestOnboard(tries)
    if not self.readest_welcome_pending then return end
    local st = self:readestState()
    if not st.loaded then
        -- (on its first start after the install Readest can take a few
        -- seconds to be there; seen once in a fresh sandbox)
        tries = (tries or 0) + 1
        if tries < 10 then UIManager:scheduleIn(2, function() self:readestOnboard(tries) end) end
        return
    end
    -- (not over a book, and not twice: the next start won't ask again)
    if self.ui and self.ui.document then return end
    if st.signed_in then return self:readestWelcome() end
    self.readest_welcome_pending = nil
    self:saveAllSettings()
    self:readestSignIn()
end

-- Can this device sync through Readest at all (installed, signed in, auto
-- sync on)? For the event handlers, which come before SYNC in this file.
function Bookbridge:readestSyncReady()
    return SYNC.readest(self) ~= nil
end

-- May this file go up to Readest now? Not one over the size limit (the
-- upload holds the screen), and not while the account is full.
-- -> true | false, why (for the debug log)
function Bookbridge:readestUploadAllowed(file)
    local size = lfs.attributes(file, "size")
    if size and size > SYNC.UPLOAD_MAX_BYTES then
        return false, "too big to send while reading (" .. tostring(math.floor(size / 1048576)) .. " MB)"
    end
    if self.readest_quota_full_at and os.time() - self.readest_quota_full_at < SYNC.QUOTA_BACKOFF then
        return false, "Readest storage was full less than a day ago"
    end
    return true
end

-- Bring this device in step with the others (see SYNC above). reason:
-- "ledger", "wake", "network", "sleep" (statistics up only) or "manual"
-- (interactive: says what happened, or why it can't).
function Bookbridge:syncNow(reason, interactive)
    local rs, why = SYNC.readest(self)
    if not rs then
        if interactive then UIManager:show(InfoMessage:new{ text = why }) end
        return false
    end
    if not SYNC.online() then
        if interactive then UIManager:show(InfoMessage:new{ text = _("Connect to Wi-Fi to sync with your other devices.") }) end
        return false
    end
    if interactive then
        local gone = SYNC.missing(rs)
        if #gone > 0 then
            UIManager:show(InfoMessage:new{ text = T(_("This version of Readest has changed something Bookbridge uses (%1), so part of the sync may not happen. Check for a Bookbridge update."), table.concat(gone, ", ")) })
        end
    end
    -- (the sleep push doesn't count: a wake right after it must still pull)
    if not interactive and reason ~= "sleep" and os.time() - SYNC.last < SYNC.MIN_GAP then return false end
    debugLog("[sync] " .. tostring(reason) .. ": statistics up")
    -- the open book's page turns are still in memory: out to the database first
    local reader = self.ui and self.ui.document and self.ui.statistics
    if reader and reader.insertDB and reader.settings and reader.settings.is_enabled then
        pcall(reader.insertDB, reader)
    end
    local ok, err = pcall(rs.pushBookStats, rs, false)
    if not ok then debugLog("[sync] statistics push failed: " .. tostring(err)) end
    if reason == "sleep" then return true end
    SYNC.last = os.time()
    debugLog("[sync] " .. tostring(reason) .. ": statistics and library down")
    ok, err = pcall(rs.pullBookStats, rs, false)
    if not ok then debugLog("[sync] statistics pull failed: " .. tostring(err)) end
    SYNC.save(self, { readest_last_sync = os.time() })
    -- the cloud book list first (Readest fetches it in the background); the
    -- book files once it has landed, so nothing in the cloud is uploaded or
    -- downloaded twice
    local function passes()
        local okp, perr = pcall(self.readestLibraryPasses, self, rs, interactive)
        if not okp then
            SYNC.uploading = false
            debugLog("[sync] library pass failed: " .. tostring(perr))
        end
    end
    local store = rs.getLibraryStore and rs:getLibraryStore()
    local okb, books = pcall(require, "library.syncbooks")
    if store and okb and type(books) == "table" and books.syncBooks then
        local okl, lerr = pcall(books.syncBooks, { sync_auth = require("readest_syncauth"), sync_path = rs.path,
            settings = rs.settings, store = store }, "both", function(success, msg)
                -- (without Readest's list, this device can't tell which of its
                -- books are already in the cloud, or were removed from it:
                -- sending them now would upload them again and bring removed
                -- ones back. Next run.)
                if not success then
                    debugLog("[sync] library list: " .. tostring(msg) .. " -- no books up or down this run")
                    if interactive then
                        UIManager:show(InfoMessage:new{ text = _("Reading statistics were sent, but Readest's book list couldn't be fetched, so no books went up or down. Try again in a moment."), timeout = 6 })
                    end
                    return
                end
                UIManager:scheduleIn(0.5, passes)
            end)
        if not okl then debugLog("[sync] library list failed: " .. tostring(lerr) .. " -- no books up or down this run") end
    else
        pcall(rs.syncBooksLibrary, rs, "both", false)
        UIManager:scheduleIn(5, passes)
    end
    return true
end

function Bookbridge:readestLibraryPasses(rs, interactive)
    local function tell(text)
        if interactive then UIManager:show(InfoMessage:new{ text = text, timeout = 4 }) end
    end
    if SYNC.reading() then
        -- (an upload holds the screen for a moment: not while you read)
        return tell(_("In step with your other devices. Books go up and down once you're back on the home screen."))
    end
    local store = rs.getLibraryStore and rs:getLibraryStore()
    if not store then return end
    local now = os.time()
    local up, down = 0, 0

    -- this device's books, by checksum (also tells Readest which cloud
    -- books are already here, so they aren't downloaded again)
    local files = SYNC.scan(self:libraryDir())
    local here = {}
    for _unused, f in ipairs(files) do
        local hash, size = SYNC.hashOf(f.path)
        if hash then
            f.hash, f.size = hash, size
            here[hash] = f
            local row = store:_getRowRaw(hash)
            if row and row.cloud_present == 1 and row.local_present ~= 1 and not row.deleted_at then
                pcall(function() store:upsertBook({ hash = hash, title = row.title, local_present = 1, file_path = f.path }) end)
            end
        end
    end

    -- down: books being read on another device, into the library folder
    if self.readest_download ~= "off" then
        local okq, queue = pcall(require, "library.downloadqueue")
        if okq and queue and not (queue.isRunning and queue.isRunning()) then
            local picks = {}
            local okl, rows = pcall(function() return store:listCloudOnlyBooks() end)
            for _unused, row in ipairs(okl and rows or {}) do
                if not here[row.hash] and SYNC.readingElsewhere(row, now) then picks[#picks + 1] = row end
            end
            if #picks > 0 then
                -- into Bookbridge's folder for this run only; Readest's own
                -- download folder setting is put back as it was
                local before = rs.settings.library_download_dir
                rs.settings.library_download_dir = self:libraryDir()
                debugLog("[sync] downloading " .. #picks .. " book(s) being read elsewhere")
                pcall(queue.start, picks, { settings = rs.settings, sync_auth = require("readest_syncauth"),
                    sync_path = rs.path, store = store })
                rs.settings.library_download_dir = before
                down = #picks
            end
        end
    end

    -- up: every book in the library folder that isn't in the cloud (and
    -- never one deleted from it: that would bring it back everywhere)
    if self.readest_library_upload ~= "all" or SYNC.uploading then
        return tell(T(_("In step with your other devices. %1 book(s) uploaded, %2 downloading."), up, down))
    end
    if self.readest_quota_full_at and now - self.readest_quota_full_at < SYNC.QUOTA_BACKOFF then
        debugLog("[sync] Readest storage was full; next try after a day")
        return tell(T(_("In step with your other devices. %1 book(s) uploaded, %2 downloading."), up, down))
    end
    local todo = {}
    for _unused, f in ipairs(files) do
        if #todo >= SYNC.UPLOAD_BATCH then break end
        if f.hash and f.size and f.size <= SYNC.UPLOAD_MAX_BYTES then
            local row = store:_getRowRaw(f.hash)
            if not row or (not row.uploaded_at and not row.deleted_at) then
                todo[#todo + 1] = { path = f.path, format = f.format, hash = f.hash, existing = row }
            end
        end
    end
    if #todo == 0 then
        return tell(T(_("In step with your other devices. %1 book(s) uploaded, %2 downloading."), up, down))
    end
    SYNC.uploading = true
    local i = 0
    local nextOne
    local function step()
        i = i + 1
        local f = todo[i]
        -- (stop when a book opens, Wi-Fi goes, or the batch is done)
        if not f or SYNC.reading() or not SYNC.online() then
            SYNC.uploading = false
            if up > 0 then debugLog("[sync] uploaded " .. tostring(up) .. " book(s)") end
            return tell(T(_("In step with your other devices. %1 book(s) uploaded, %2 downloading."), up, down))
        end
        local title = (f.existing and f.existing.title and f.existing.title ~= "" and f.existing.title)
            or (f.path:match("([^/]+)$") or f.path):gsub("%.[^.]+$", "")
        local t_ms = math.floor(os.time() * 1000)
        store:upsertBook({
            hash = f.hash, title = title, format = f.format, file_path = f.path, local_present = 1,
            created_at = (f.existing and f.existing.created_at) or t_ms, updated_at = t_ms,
        })
        local row = store:_getRowRaw(f.hash)
        if not row then return UIManager:scheduleIn(0.5, nextOne) end
        require("library.syncbooks").uploadAndRecord(row, {
            sync_auth = require("readest_syncauth"), sync_path = rs.path, settings = rs.settings, store = store,
            covers_dir = DataStorage:getSettingsDir() .. "/readest_covers",
        }, function(success, msg, status)
            if success then
                up = up + 1
                debugLog("[sync] uploaded " .. tostring(title))
                return UIManager:scheduleIn(0.5, nextOne)
            end
            debugLog("[sync] upload of " .. tostring(title) .. " failed: " .. tostring(msg or status))
            -- (Readest's quota answer; a refused upload link is something else)
            if tostring(msg):lower():find("quota", 1, true) then
                SYNC.save(self, { readest_quota_full_at = os.time() })
                SYNC.uploading = false
                UIManager:show(InfoMessage:new{
                    text = _("Readest's cloud storage is full (the free plan holds 500 MB), so the rest of your books stay on this device. Bookbridge tries again tomorrow.\n\nReading progress and statistics keep syncing."),
                })
                return
            end
            return UIManager:scheduleIn(0.5, nextOne)
        end)
    end
    -- every step guarded: a scheduled task that throws takes KOReader down,
    -- and a stuck "uploading" would stop uploads until a restart
    nextOne = function()
        local ok, err = pcall(step)
        if not ok then
            SYNC.uploading = false
            debugLog("[sync] upload error: " .. tostring(err))
        end
    end
    UIManager:scheduleIn(0.5, nextOne)
end

-- The Readest plugin saves the reading position 5 s after a page turn (at
-- most once per 30 s) and on close, never on sleep -- so the last pages read
-- before pressing power stayed on the Kindle until it woke. Push it now,
-- quietly (non-interactive: no popups), only when Readest auto-sync is on and
-- the device is online. Its 30 s throttle is reset first or this final push
-- would usually be swallowed. Everything is duck-typed and pcall'd: a Readest
-- update that changes these internals makes this a no-op, never an error.
function Bookbridge:pushReadestPositionBeforeSleep()
    local ui = self.ui
    local rs = ui and ui.document and ui.readest
    if type(rs) ~= "table" or type(rs.pushBookConfig) ~= "function" then return end
    local s = rs.settings
    if type(s) ~= "table" or not s.auto_sync or not s.access_token then return end
    local ok_nm, NetworkMgr = pcall(require, "ui/network/manager")
    if not ok_nm or not NetworkMgr.isOnline or not NetworkMgr:isOnline() then
        debugLog("[readest] sleep: offline -- position left for the next sync")
        return
    end
    local ok, err = pcall(function()
        rs.last_sync_timestamp = 0
        rs:pushBookConfig(false)
    end)
    debugLog("[readest] sleep: position push " .. (ok and "started" or ("failed: " .. tostring(err))))
end

function Bookbridge:onResume()
    -- in step with your other devices once Wi-Fi is back (a no-op without it;
    -- NetworkConnected catches a later connection)
    if self.readestSyncReady and self:readestSyncReady() then
        UIManager:scheduleIn(12, function() self:syncNow("wake") end)
    end
    -- Updates: a quiet look at the self-hosted source once the network has
    -- had a moment to come back (throttled inside).
    if self.auto_update then
        UIManager:scheduleIn(10, function() self:autoCheckForUpdate("wake") end)
    end
    -- Push any progress captured on suspend/close. No throttle needed -- at
    -- most one record per book, and processHardcoverPending is a cheap no-op
    -- when nothing is pending.
    if self.hardcover_progress_sync and self.hardcover_token and self.hardcover_token ~= "" then
        UIManager:scheduleIn(3, function()
            local Trapper = require("ui/trapper")
            Trapper:wrap(function() self:processHardcoverPending() end)
        end)
    end
    -- Delivered-request notifications. scheduleIn rather than checking
    -- immediately -- Tailscale's userspace daemon isn't necessarily reconnected
    -- the instant the device wakes. Throttled (self._last_notify_check) so a
    -- quick series of wake/sleep cycles doesn't spam requests.
    local now = os.time()
    if self._last_notify_check and (now - self._last_notify_check) < 300 then
        return
    end
    self._last_notify_check = now
    UIManager:scheduleIn(5, function()
        local Trapper = require("ui/trapper")
        Trapper:wrap(function() self:checkPendingRequestNotifications() end)
    end)
end

function Bookbridge:showMyRequests()
    local resp, code, err = self:apiRequest("GET", "/api/requests")
    if err then
        self:showServiceError(err)
        return
    end
    if code ~= 200 or not resp then
        UIManager:show(InfoMessage:new{ text = _("Couldn't load requests.") })
        return
    end

    -- The endpoint may return either a bare list or {requests: [...]} --
    -- handle both rather than guessing which.
    local requests = resp.requests or resp
    -- Silent reconcile (no popup -- the list about to be shown already
    -- makes delivered status visible) so the watch list doesn't grow stale
    -- just because the user checked here instead of waiting for onResume.
    if type(requests) == "table" then reconcilePendingNotifications(requests) end
    if type(requests) ~= "table" or #requests == 0 then
        UIManager:show(InfoMessage:new{ text = _("No requests yet.") })
        return
    end

    local item_table = {}
    for i, r in ipairs(requests) do
        local title = r.title or (r.book_data and r.book_data.title) or _("Untitled")
        local status = r.status or "?"
        -- delivery_state (per Shelfmark's own QueueStatus enum) is
        -- separate from the request-approval status field above -- this
        -- is the one that actually means "the file exists somewhere now".
        local delivery = r.delivery_state or "none"
        local is_delivered = delivery == "complete"
        item_table[i] = {
            text = truncate(title, 80) .. "\n" .. status,
            mandatory = is_delivered and _("Ready - tap to download") or delivery,
            title = title,
            is_delivered = is_delivered,
        }
    end

    local requests_menu
    requests_menu = Menu:new{
        title = _("My Shelfmark requests"),
        item_table = item_table,
        multilines_forced = true,
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        onMenuSelect = function(_menu_self, item)
            if not item.is_delivered then
                UIManager:show(InfoMessage:new{ text = _("Not delivered yet."), timeout = 2 })
                return
            end
            local Trapper = require("ui/trapper")
            Trapper:wrap(function() self:downloadFromCwa(item.title, requests_menu) end)
        end,
        -- Explicit, separate from tap: tapping a delivered request already
        -- searches CWA and re-downloads, so this is functionally the same
        -- action -- but as a hold-triggered "Redownload" it's discoverable
        -- as its own deliberate command (e.g. if you deleted the file
        -- off-device, or the earlier download landed with a mangled
        -- filename) rather than something that just happens to be what tap
        -- does.
        onMenuHold = function(_menu_self, item)
            if not item.is_delivered then
                UIManager:show(InfoMessage:new{ text = _("Not delivered yet."), timeout = 2 })
                return
            end
            local ButtonDialog = require("ui/widget/buttondialog")
            local hold_dialog
            hold_dialog = ButtonDialog:new{
                title = item.title,
                buttons = {
                    {
                        {
                            text = _("Redownload"),
                            callback = function()
                                UIManager:close(hold_dialog)
                                local Trapper = require("ui/trapper")
                                Trapper:wrap(function() self:downloadFromCwa(item.title, requests_menu) end)
                            end,
                        },
                    },
                    {
                        {
                            text = _("Cancel"),
                            callback = function() UIManager:close(hold_dialog) end,
                        },
                    },
                },
            }
            UIManager:show(hold_dialog)
        end,
    }
    UIManager:show(requests_menu)
end


local function statusCheckedLabel(check, ok_text)
    if not check then return nil end
    if check.state == "ok" then return ok_text end
    if check.state == "refused" then return _("Wrong login") end
    if check.state == "locked" then return _("Locked -- try later") end
    if check.state == "token" then return _("Token refused") end
    return _("Can't reach")
end

-- The right-hand status must stay short: a long one (a download path) left
-- the row's label no width at all, and KOReader's text layout crashes on a
-- zero-width line (found on the desktop before release). Keep the end of a
-- path, where the useful part is.
local STATUS_MAX = 22
local function statusShort(t, keep_end)
    t = tostring(t or "")
    if #t <= STATUS_MAX then return t end
    if keep_end then return "..." .. t:sub(-(STATUS_MAX - 3)) end
    return t:sub(1, STATUS_MAX - 3) .. "..."
end

function Bookbridge:collectStatusRows()
    local rows = {}
    local checks = self._status_checks
    if checks and os.time() - (checks.at or 0) > STATUS_CHECK_MAX_AGE then checks = nil end
    checks = checks or {}
    local function add(t) rows[#rows + 1] = t end
    -- The pieces that need nothing hosted come first; a server of your own
    -- is the optional add-on further down.
    local no_server = (not self.server_url or self.server_url == "")
    local nothing_set = no_server and (not self.cwa_url or self.cwa_url == "") and not self:sourcesConfigured()
    if nothing_set then
        add({ text = _("Start here: no server needed"), mandatory = _("Tap"),
            action = function() self:showStartHere() end })
    end

    -- Readest: your library and your reading on every device (first: the
    -- rest leans on it)
    do
        local st = self:readestState()
        add({ text = _("Readest -- your library & sync, every device"), mandatory = st.label,
            action = function() self:readestNext() end })
    end

    -- Sources
    self:companionStatusRows(add)
    add({ text = _("Sources -- where books come from"), mandatory = self:sourcesSummary(),
        action = function() self:showSourcesDialog() end })
    add({ text = _("Anna's Archive -- search & downloads"),
        mandatory = ((self.annas_url and self.annas_url ~= "") or (self.annas_download_key and self.annas_download_key ~= "")) and (checks.annas and ({
                ok = _("Key works"), token = _("Key refused"), mirror = _("Mirror down"),
                challenge = _("Bot check -- retry"), nokey = _("No key yet"), down = _("Can't reach"),
            })[checks.annas.state] or _("Saved")) or _("Not set up"),
        action = function() self:editAnnasSettings() end })

    -- Hardcover
    local hc, hc_act = nil, function() self:editHardcoverSettings() end
    if not self.hardcover_token or self.hardcover_token == "" then hc = _("Not set up")
    elseif hc_rejected_token == self.hardcover_token then hc = _("Token refused")
    elseif not self.hardcover_progress_sync then hc = _("Sync off")
    else
        local review = 0
        for _unused, e in pairs(loadHardcoverMap()) do if e.decision == "review" then review = review + 1 end end
        if review > 0 then
            hc = T(_("%1 to review"), review)
            hc_act = function()
                local Trapper = require("ui/trapper")
                Trapper:wrap(function() self:reviewHardcoverMatches() end)
            end
        else
            hc = statusCheckedLabel(checks.hardcover, _("Syncing")) or _("Syncing")
        end
    end
    add({ text = _("Hardcover -- reading progress"), mandatory = hc, action = hc_act })


    -- A server of your own (optional): requests through Shelfmark, a
    -- library on Calibre-Web
    if no_server then
        add({ text = _("Optional: connect a book server"), mandatory = _("Tap"),
            action = function()
                local Trapper = require("ui/trapper")
                Trapper:wrap(function() self:connectServer() end)
            end })
    end
    local sm, sm_act = nil, function() self:editServerSettings() end
    if no_server then sm = _("Not set up")
    elseif not self.username or self.username == "" then sm = _("Needs login")
    else
        sm = statusCheckedLabel(checks.shelfmark, _("Signed in"))
            or (self:shelfmarkLoginKnownBad() and _("Wrong login")) or _("Saved")
    end
    add({ text = _("Shelfmark server -- requests (optional)"), mandatory = sm, action = sm_act })

    local cw
    if not self.cwa_url or self.cwa_url == "" then cw = _("Not set up")
    elseif not self.cwa_username or self.cwa_username == "" then cw = _("Needs login")
    else
        local n = 0
        for _unused in pairs(loadSyncRegistry() or {}) do n = n + 1 end
        cw = statusCheckedLabel(checks.cwa, T(_("Signed in, %1 books"), n)) or T(_("%1 books synced"), n)
    end
    add({ text = _("Calibre-Web server -- library sync (optional)"), mandatory = cw, action = function() self:editCwaSettings() end })
    -- (right after what it checks: on a Kindle-size screen, last in the
    -- list put it alone on a second page)
    add({ text = _("Check connections now"), mandatory = checks.at and os.date("%H:%M", checks.at) or "",
        action = function() self:runStatusChecks() end })

    -- Updates
    local build
    local marker = io.open(tostring(self.path or "") .. "/installed-build", "r")
    if marker then build = (marker:read("*l") or ""):gsub("%s", ""); marker:close() end
    add({ text = _("Updates"),
        mandatory = (self.auto_update and _("Automatic") or _("Manual"))
            .. ((not self.update_url or self.update_url == "") and (" -- " .. _("GitHub"))
                or ((build and build ~= "") and (" -- " .. build) or "")),
        action = function()
            local Trapper = require("ui/trapper")
            Trapper:wrap(function() self:checkForUpdate() end)
        end })

    -- Download folder
    local dir = self:libraryDir()
    add({ text = _("Download folder"),
        mandatory = (lfs.attributes(dir, "mode") == "directory") and statusShort(dir, true)
            or (not self.download_dir and _("Made on first download")) or _("Missing"),
        action = function() self:chooseDownloadDir() end })

    add({ text = _("What you need to host"), mandatory = _("Read"),
        action = function() self:showHostingGuide() end })
    for _unused, r in ipairs(rows) do r.mandatory = statusShort(r.mandatory) end
    return rows
end

function Bookbridge:showStatus(opts)
    opts = opts or {}
    if self._status_menu then UIManager:close(self._status_menu); self._status_menu = nil end
    -- Opening the screen checks the logins when there's no recent result, so
    -- it can say "Signed in" rather than just "Saved".
    local checks = self._status_checks
    local stale = not checks or os.time() - (checks.at or 0) > STATUS_CHECK_MAX_AGE
    local anything = (self.server_url and self.server_url ~= "") or (self.cwa_url and self.cwa_url ~= "")
        or (self.hardcover_token and self.hardcover_token ~= "") or (self.annas_download_key and self.annas_download_key ~= "")
    if stale and anything and not opts.no_auto_check then
        local ok_nm, NetworkMgr = pcall(require, "ui/network/manager")
        if ok_nm and NetworkMgr:isOnline() then
            self:runStatusChecks()
            return
        end
    end
    local menu
    menu = Menu:new{
        title = _("Bookbridge status"),
        item_table = self:collectStatusRows(),
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        onMenuSelect = function(_m, item)
            if item.action then
                UIManager:close(menu); self._status_menu = nil
                item.action()
            end
        end,
        close_callback = function() self._status_menu = nil end,
    }
    self._status_menu = menu
    UIManager:show(menu)
end

-- The network part of the status screen: one login per service, in a
-- subprocess with a dismissable note. `which` limits it to some services (the
-- settings dialogs check just the one that was saved); nil = all configured.
-- Merges into the cached results and keeps the background-login guards in
-- step with what it learned. Must run inside a Trapper:wrap. Returns the
-- results table, or nil if cancelled.
function Bookbridge:checkConnections(which, progress_text)
    self:autoTailscaleProxy()
    local Trapper = require("ui/trapper")
    local want = function(k) return which == nil or which[k] end
    local cfg = {
        server_url = want("shelfmark") and self.server_url, username = self.username, password = self.password,
        cwa_url = want("cwa") and self.cwa_url, cwa_username = self.cwa_username, cwa_password = self.cwa_password,
        token = want("hardcover") and self.hardcover_token, annas_url = want("annas") and self.annas_url,
        annas_key = want("annas") and self.annas_download_key, annas_tld = self.annas_tld, proxy = self.socks5_proxy,
        annas_session = self.annas_session, annas_mirrors = self.annas_mirrors,
    }
    local completed, res = Trapper:dismissableRunInSubprocess(function()
        local out = {}
        if cfg.server_url and cfg.server_url ~= "" and cfg.username and cfg.username ~= "" then
            local ok, _cookie, _err, code = doLogin(cfg.server_url, cfg.username, cfg.password, cfg.proxy)
            out.shelfmark = { state = ok and "ok" or (code == 401 and "refused" or (code == 429 and "locked" or "down")), code = code }
        end
        if cfg.cwa_url and cfg.cwa_url ~= "" and cfg.cwa_username and cfg.cwa_username ~= "" then
            local _body, code = doCwaRequest(cfg.cwa_url, cfg.cwa_username, cfg.cwa_password, "/opds", cfg.proxy)
            out.cwa = { state = code == 200 and "ok" or ((code == 401 or code == 403) and "refused" or (code == 429 and "locked" or "down")), code = code }
        end
        if cfg.token and cfg.token ~= "" then
            local data, err = doHardcoverGraphQL(cfg.token, "query { me { id } }")
            out.hardcover = { state = data and "ok" or (tostring(err):find(HC_TOKEN_REJECTED, 1, true) and "token" or "down") }
        end
        if (cfg.annas_url and cfg.annas_url ~= "") or (cfg.annas_key and cfg.annas_key ~= "") then
            if cfg.annas_key and cfg.annas_key ~= "" then
                -- Signing in to Anna's Archive with the key for a one-result
                -- search tests the key without spending a download (the
                -- helper server does the same when one is set).
                local results, code, err, err_code, extra = doAnnasSearch(cfg.annas_url, cfg.annas_key, cfg.annas_tld, "the", cfg.proxy,
                    { probe = true, session = cfg.annas_session, mirrors = cfg.annas_mirrors })
                local state
                if results then state = "ok"
                elseif err_code == "MIRROR_DOWN" then state = "mirror"
                elseif err_code == "KEY" or (code == 401 and tostring(err):find("rejected the download key", 1, true)) then state = "token"
                elseif code == 401 then state = "challenge"
                else state = "down" end
                out.annas = { state = state, code = code, extra = extra }
            else
                out.annas = { state = doTestService(cfg.annas_url, cfg.proxy) and "nokey" or "down" }
            end
        end
        return out
    end, progress_text or _("Checking connections..."))
    if not completed or type(res) ~= "table" then return nil end
    local cache = self._status_checks
    if which == nil or not cache or os.time() - (cache.at or 0) > STATUS_CHECK_MAX_AGE then cache = {} end
    for k, v in pairs(res) do cache[k] = v end
    if which ~= nil then
        -- A service whose settings were just emptied has nothing to report.
        for k in pairs(which) do if not res[k] then cache[k] = nil end end
    end
    cache.at = os.time()
    self._status_checks = cache
    if res.shelfmark then
        if res.shelfmark.state == "refused" or res.shelfmark.state == "locked" then
            self._shelfmark_login_rejected = shelfmarkCredentialKey(self.server_url, self.username, self.password)
        elseif res.shelfmark.state == "ok" then
            self._shelfmark_login_rejected = nil
        end
    end
    -- (what the direct Anna's Archive client learned during the probe:
    -- its session, the domain that answered)
    if res.annas and res.annas.extra then self:applyAnnasExtra(res.annas.extra) end
    if res.hardcover then
        if res.hardcover.state == "token" then hc_rejected_token = self.hardcover_token
        elseif res.hardcover.state == "ok" and hc_rejected_token == self.hardcover_token then hc_rejected_token = nil end
    end
    debugLog(string.format("[status] checked: shelfmark=%s cwa=%s hardcover=%s annas=%s",
        res.shelfmark and res.shelfmark.state or "-", res.cwa and res.cwa.state or "-",
        res.hardcover and res.hardcover.state or "-", res.annas and res.annas.state or "-"))
    return res
end

function Bookbridge:runStatusChecks()
    local Trapper = require("ui/trapper")
    Trapper:wrap(function()
        if self:checkConnections() then self:showStatus({ no_auto_check = true }) end
    end)
end

-- After Apply in a connection's settings: test that one login straight away
-- and say what happened, instead of a bare "Saved." (the old wording also
-- promised a login "on your next search" that nobody had tried yet).
function Bookbridge:saveAndVerify(key)
    self:saveAllSettings()
    local name = ({ shelfmark = "Shelfmark", cwa = "Calibre-Web", hardcover = "Hardcover", annas = "Anna's Archive" })[key]
    local configured = ({
        shelfmark = self.server_url and self.server_url ~= "" and self.username and self.username ~= "",
        cwa = self.cwa_url and self.cwa_url ~= "" and self.cwa_username and self.cwa_username ~= "",
        hardcover = self.hardcover_token and self.hardcover_token ~= "",
        annas = (self.annas_url and self.annas_url ~= "") or (self.annas_download_key and self.annas_download_key ~= ""),
    })[key]
    if not configured then
        UIManager:show(InfoMessage:new{ text = _("Saved."), timeout = 2 })
        return
    end
    local NetworkMgr = require("ui/network/manager")
    if not NetworkMgr:isOnline() then
        UIManager:show(InfoMessage:new{ text = T(_("Saved. Connect to Wi-Fi, then use Status & setup > Check connections now to test %1."), name) })
        return
    end
    local Trapper = require("ui/trapper")
    Trapper:wrap(function()
        local res = self:checkConnections({ [key] = true }, T(_("Checking %1..."), name))
        local r = res and res[key]
        if not r then return end
        local text
        if r.state == "ok" then
            text = ({
                shelfmark = T(_("Saved -- signed in to Shelfmark as %1."), tostring(self.username)),
                cwa = T(_("Saved -- signed in to Calibre-Web as %1."), tostring(self.cwa_username)),
                hardcover = _("Saved -- Hardcover accepted the token."),
                annas = _("Saved -- Anna's Archive accepted your download key."),
            })[key]
        elseif r.state == "nokey" then
            text = _("Saved -- the Anna's Archive service is reachable. Add your download key to search and download.")
        elseif r.state == "mirror" then
            text = T(_("Saved, but Anna's Archive isn't answering on any domain right now (tried .%1 and the others). Try again later."), tostring(self.annas_tld or "gd"))
        elseif r.state == "challenge" then
            text = _("Saved, but Anna's Archive asked for a bot check, so the key couldn't be tested right now. Try again in a few minutes.")
        elseif r.state == "refused" then
            text = T(_("Saved, but %1 refused this username or password."), name)
        elseif r.state == "token" and key == "annas" then
            text = _("Saved, but Anna's Archive rejected this download key. Copy it again from your account page on Anna's Archive.")
        elseif r.state == "token" then
            text = _("Saved, but Hardcover refused this token. Copy it again from hardcover.app > Settings > API.")
        elseif r.state == "locked" then
            text = key == "shelfmark"
                and _("Saved, but Shelfmark has locked this account after too many wrong passwords. Try again in 30 minutes.")
                or T(_("Saved, but %1 is limiting logins right now. Wait a minute, then check again from Status & setup."), name)
        else
            text = T(_("Saved, but couldn't reach %1. Check the address, and that this device is online."), name)
        end
        UIManager:show(InfoMessage:new{ text = text, timeout = r.state == "ok" and 3 or nil })
    end)
end

-- On a Kindle/Kobo reaching the server over Tailscale's userspace mode, every
-- request has to go through its local SOCKS5 proxy (127.0.0.1:1055, from the
-- Tailscale plugin) -- a field new users had to fill in by hand with nothing
-- to tell them so. Fill it in when the proxy is listening and a configured
-- server is a Tailscale address (100.64.0.0/10 or *.ts.net). Not on desktop
-- or Android (they route the tailnet themselves), and not after the user
-- emptied the field on purpose (Advanced settings) this session.
function Bookbridge:autoTailscaleProxy(extra_url)
    if self.socks5_proxy and self.socks5_proxy ~= "" then return false end
    if self._proxy_autoset_off then return false end
    local ok_dev, Device = pcall(require, "device")
    if not ok_dev or (Device.isDesktop and Device:isDesktop()) or (Device.isAndroid and Device:isAndroid()) then return false end
    local function tailnet(url)
        local host = type(url) == "string" and url:match("^%a+://([^/:]+)") or (type(url) == "string" and url:match("^([^/:]+)"))
        if not host then return false end
        if host:match("%.ts%.net$") then return true end
        local a, b = host:match("^(%d+)%.(%d+)%.%d+%.%d+$")
        return a == "100" and tonumber(b) >= 64 and tonumber(b) <= 127
    end
    if not (tailnet(self.server_url) or tailnet(self.cwa_url) or tailnet(self.annas_url) or tailnet(extra_url)) then return false end
    local listening = false
    pcall(function()
        local sock = socket.tcp()
        sock:settimeout(0.5)
        listening = sock:connect("127.0.0.1", 1055) == 1
        sock:close()
    end)
    if not listening then return false end
    self.socks5_proxy = "127.0.0.1:1055"
    self:saveAllSettings()
    debugLog("[setup] Tailscale proxy found on 127.0.0.1:1055; using it")
    return true
end

-- A failure from something the user just asked for (a search, a request, a
-- download, a Hardcover list): same message, plus a way straight to the screen
-- that says what's wrong and fixes it.
function Bookbridge:showServiceError(text)
    local ok, ConfirmBox = pcall(require, "ui/widget/confirmbox")
    if not ok or type(ConfirmBox) ~= "table" or not ConfirmBox.new then
        UIManager:show(InfoMessage:new{ text = text })
        return
    end
    UIManager:show(ConfirmBox:new{
        text = text,
        ok_text = _("Status & setup"),
        cancel_text = _("Close"),
        ok_callback = function() self:showStatus() end,
    })
end

-- First start with nothing configured: open Status & setup once, so a new
-- user lands on "Start here" instead of hunting through menus.
-- The first screen of a new install: where books come from, with nothing
-- hosted; a server of your own is the last, optional, button.
function Bookbridge:showStartHere()
    local ButtonDialog = require("ui/widget/buttondialog")
    local dlg
    local function pick(fn)
        return function() UIManager:close(dlg); fn() end
    end
    local function install(id)
        return pick(function()
            local Trapper = require("ui/trapper")
            Trapper:wrap(function() self:installCompanion(id) end)
        end)
    end
    dlg = ButtonDialog:new{
        title = _("Bookbridge finds books, and Readest keeps your library and your reading in step on every device -- nothing to host.\n\nStart with Readest, then where books come from. A server of your own is optional."),
        buttons = {
            { { text = _("1. Readest -- your library and sync on every device (free account)"), callback = pick(function() self:readestNext() end) } },
            { { text = _("2. Z-Library -- find books (search free, download with an account)"), callback = install("zlibrary") } },
            { { text = _("Or an Anna's Archive member key"), callback = pick(function() self:editAnnasSettings() end) } },
            { { text = _("Copy another reader's settings"), callback = pick(function() self:importSettingsFromText() end) } },
            { { text = _("Or connect a book server (optional)"), callback = pick(function()
                local Trapper = require("ui/trapper")
                Trapper:wrap(function() self:connectServer() end)
            end) } },
            { { text = _("Later"), callback = function() UIManager:close(dlg) end } },
        },
    }
    UIManager:show(dlg)
end

function Bookbridge:maybeShowFirstRunSetup()
    if self.ui and self.ui.document then return end          -- file browser only
    if (self.server_url and self.server_url ~= "") or (self.cwa_url and self.cwa_url ~= "") then return end
    if self:sourcesConfigured() then return end               -- (a source already works: not a first run)
    if G_reader_settings:isTrue("bookbridge_first_run_shown") then return end
    G_reader_settings:saveSetting("bookbridge_first_run_shown", true)
    UIManager:scheduleIn(1, function()
        -- the Reading Ledger (no longer offered, but still installed on some
        -- readers), when it's here and not set up yet, introduces itself
        -- with a setup that covers ours (Readest, Z-Library, Anna's);
        -- one welcome, not two on top of each other. (Asked a second later:
        -- plugins start in folder order, Bookbridge before the Ledger.)
        local ledger = self.ui and self.ui.ledger
        if ledger and ledger.settings and not ledger.settings:readSetting("onboarded") then return end
        self:showStatus({ no_auto_check = true })
    end)
end

-- The same "what runs where" the README opens with, on the device, so a new
-- user isn't left guessing what the servers in these settings are.
function Bookbridge:showHostingGuide()
    local TextViewer = require("ui/widget/textviewer")
    UIManager:show(TextViewer:new{
        title = _("What you need to host"),
        justified = false,
        text = _([[Nothing, to start. Bookbridge is only the reader side; books come from accounts you already have, and a server of your own is optional.

NOTHING TO HOST
Readest -- your library and your reading on every device: a free account at readest.com and its KOReader plugin, which Bookbridge installs (Bookbridge > Readest sync). Books, your place in each, and your reading statistics stay in step on your Kindle, phone and computer. The free plan holds 500 MB of books.
Z-Library -- its KOReader plugin, which Bookbridge installs (Bookbridge > Z-Library > Install). Searching needs no account; downloads use your own Z-Library account.
Anna's Archive -- your own member key, entered under Settings > Connections > Anna's Archive. The reader signs in and downloads directly.
Hardcover -- an API token from hardcover.app/account/api: reading progress, lists, followed authors.

OPTIONAL SERVERS -- a computer that runs Docker and stays on
Shelfmark (github.com/calibrain/shelfmark), port 8084 -- request books and have them fetched for you. Settings > Connections > Shelfmark.
Calibre-Web -- Calibre-Web-Automated or Calibre-Web-NextGen, port 8083 -- a library on the server: sync and downloads. Give it the same ingest folder Shelfmark downloads into.
annas-archive-api (github.com/bitesized/annas-archive-api) -- Anna's Archive through the server instead of the reader's own key.
An update source -- any web server serving the plugin's bookbridge.koplugin folder -- automatic updates from your own builds.

REACHING A SERVER AWAY FROM HOME
Tailscale on the server, and the Tailscale VPN KOReader plugin on a Kindle or Kobo. Bookbridge fills in its proxy by itself.

EASIEST SERVER: ONE COMMAND
github.com/TheFactor1/bookbridge-server installs all of the servers above with one command and sets their logins up. Then "Connect a book server" here finds it, shows a code, and you approve it on your phone with the password the install printed -- nothing typed on the reader.

ANOTHER READER
Settings > Set up another device > Show setup code on this one, and Import settings from another reader on the other -- same Wi-Fi, no server needed.

Full guide: github.com/TheFactor1/koreader-bookbridge-plugin]]),
    })
end

return Bookbridge
