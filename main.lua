--[[--
rclone sync: runs rclone in the background to keep a local folder in step with an rclone remote.
Runs when Wi-Fi connects, on startup (if online) and from the menu.

Two modes:
  copy  download new and changed files, never delete anything locally (default)
  sync  mirror: also delete local files that are gone from the remote
Excluded files (by default KOReader's "*.sdr" metadata folders) are never touched in either mode.

Settings, rclone.conf and logs live in <KOReader settings>/rclonesync/.
--]]--
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ffiUtil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local _ = require("gettext")
local T = ffiUtil.template

local STATE_DIR = DataStorage:getSettingsDir() .. "/rclonesync"
local CONFIG = STATE_DIR .. "/rclone.conf"
local MIN_INTERVAL = 300 -- seconds between automatic syncs
local SETTLE_DELAY = 10 -- seconds a connection must have lasted before an automatic sync starts
local DEFAULT_EXCLUDES = { "*.sdr/**" }

-- Shared by every instance (FileManager and ReaderUI each load the plugin).
local state = { running = false, last_auto = 0, last_result = nil, suspending = false }
local settings

local function S()
    if not settings then
        util.makePath(STATE_DIR)
        settings = LuaSettings:open(STATE_DIR .. "/settings.lua")
    end
    return settings
end

local function save(key, value)
    if value == nil then S():delSetting(key) else S():saveSetting(key, value) end
    S():flush()
end

local function readFile(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local function abs(path)
    return ffiUtil.realpath(path) or path
end

local function shellQuote(s)
    return "'" .. (tostring(s):gsub("'", "'\\''")) .. "'"
end

local function isInside(path, dir)
    path, dir = abs(path) .. "/", abs(dir)
    if dir == "/" then return true end
    dir = dir .. "/"
    return path:sub(1, #dir) == dir
end

local function listRemotes()
    local conf = "\n" .. (readFile(CONFIG) or "")
    local remotes = {}
    for name in conf:gmatch("\n%s*%[([^%]\n]+)%]") do
        table.insert(remotes, name)
    end
    return remotes
end

local function show(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout })
end

local RcloneSync = WidgetContainer:extend{
    name = "rclonesync",
    is_doc_only = false,
}

function RcloneSync:init()
    self.plugin_dir = abs(self.path)
    self.ui.menu:registerToMainMenu(self)
    if self.ui.file_chooser and self:autoEnabled() then
        self:scheduleAuto(5)
    end
end

-- Settings ------------------------------------------------------------------

function RcloneSync:source() return S():readSetting("source") end
function RcloneSync:mode() return S():readSetting("mode") or "copy" end
function RcloneSync:autoEnabled() return S():nilOrTrue("auto") end
function RcloneSync:excludes() return S():readSetting("excludes") or DEFAULT_EXCLUDES end
function RcloneSync:flags() return S():readSetting("flags") or "" end

function RcloneSync:destination()
    return S():readSetting("dest") or G_reader_settings:readSetting("home_dir")
end

-- rclone is looked for in the settings folder first (where "Download rclone" puts it, and where
-- it survives plugin updates), then in the plugin's bin/ folder, then on the PATH.
function RcloneSync:rclone()
    for _i, path in ipairs{ STATE_DIR .. "/rclone", self.plugin_dir .. "/bin/rclone" } do
        if lfs.attributes(path, "mode") == "file" then return abs(path) end
    end
    local p = io.popen("command -v rclone 2>/dev/null")
    if not p then return nil end
    local found = p:read("*l")
    p:close()
    if found and found ~= "" then return found end
end

-- Returns a message saying why a sync can't run, or nil if it can.
function RcloneSync:problem()
    if not self:rclone() then
        return _("rclone not found. Use rclone sync → Settings → Download rclone.")
    end
    if lfs.attributes(CONFIG, "mode") ~= "file" then
        return T(_("rclone.conf not found. Create it with 'rclone config' and copy it to:\n%1"), abs(STATE_DIR) .. "/rclone.conf")
    end
    if not self:source() then return _("No source set. See rclone sync → Settings → Source.") end
    local dest = self:destination()
    if not dest then return _("No destination folder set. See rclone sync → Settings → Destination.") end
    if self:mode() == "sync" then
        -- Mirror mode deletes everything in dest that the remote doesn't have.
        -- Never let it near KOReader itself or its settings.
        if isInside(lfs.currentdir(), dest) or isInside(STATE_DIR, dest) then
            return T(_("Mirror mode refuses to sync into %1, because KOReader or its settings are inside it. Choose a subfolder."), dest)
        end
    end
end

-- KOReader's own CA bundle; many e-readers have an outdated system certificate store.
function RcloneSync:caBundle()
    local ca = abs(lfs.currentdir() .. "/data/ca-bundle.crt")
    if lfs.attributes(ca, "mode") == "file" then return ca end
end

-- Running -------------------------------------------------------------------

function RcloneSync:run(manual, dry_run)
    if state.running or state.installing then
        if manual then show(_("rclone sync is already running."), 2) end
        return
    end
    local err = self:problem()
    if err then
        if manual then show(err) else logger.info("RcloneSync: not run:", err) end
        return
    end
    state.running = true
    if not manual then state.last_auto = os.time() end

    local state_dir = abs(STATE_DIR)
    os.remove(state_dir .. "/result")
    local filters = state_dir .. "/filters.txt"
    local f = io.open(filters, "w")
    if f then
        for _i, pattern in ipairs(self:excludes()) do f:write("- ", pattern, "\n") end
        f:close()
    end
    local ca = self:caBundle()

    local env = {
        RS_RCLONE = self:rclone(),
        RS_CONFIG = state_dir .. "/rclone.conf",
        RS_STATE = state_dir,
        RS_MODE = self:mode(),
        RS_SOURCE = self:source(),
        RS_DEST = abs(self:destination()),
        RS_FILTERS = f and filters or "",
        RS_FLAGS = self:flags(),
        RS_DRYRUN = dry_run and "1" or "0",
        RS_CA = ca or "",
    }
    local parts = {}
    for k, v in pairs(env) do table.insert(parts, k .. "=" .. shellQuote(v)) end
    local cmd = table.concat(parts, " ") .. " sh " .. shellQuote(self.plugin_dir .. "/sync.sh")
        .. " >/dev/null 2>&1 &"
    logger.info("RcloneSync: starting", cmd)
    os.execute(cmd)
    if manual then
        show(dry_run and _("Checking what would change…") or _("Syncing…"), 2)
    end
    self:poll(manual, dry_run, 0)
end

function RcloneSync:poll(manual, dry_run, waited)
    local result = readFile(STATE_DIR .. "/result")
    if not result then
        if waited > 6 * 3600 then
            state.running = false
            logger.warn("RcloneSync: gave up waiting for sync result")
            return
        end
        local delay = waited < 60 and 2 or 10
        UIManager:scheduleIn(delay, function() self:poll(manual, dry_run, waited + delay) end)
        return
    end
    state.running = false
    local rc, copied, deleted = result:match("(%d+)%s+(%d+)%s+(%d+)")
    rc, copied, deleted = tonumber(rc), tonumber(copied) or 0, tonumber(deleted) or 0
    logger.info("RcloneSync: done", dry_run and "(dry run)" or "", rc, copied, deleted)

    if dry_run then
        local summary
        if rc ~= 0 then
            summary = T(_("Preview failed (rclone exit %1)."), rc)
        else
            summary = T(_("A sync would download %1 file(s) and delete %2."), copied, deleted)
        end
        self:showLog(_("rclone sync preview"), STATE_DIR .. "/preview.log", summary)
        return
    end

    state.last_result = { time = os.time(), rc = rc, copied = copied, deleted = deleted }
    if copied + deleted > 0 then
        local FileManager = require("apps/filemanager/filemanager")
        if FileManager.instance and FileManager.instance.file_chooser then
            FileManager.instance.file_chooser:refreshPath()
        end
    end
    local text
    if rc ~= 0 and not manual and not NetworkMgr:isOnline() then
        -- The network went away under an automatic sync (the device went to sleep, or something
        -- else switched Wi-Fi off). Nothing the user can act on: stay quiet and let the next
        -- connection try again instead of waiting out MIN_INTERVAL.
        logger.info("RcloneSync: automatic sync failed while offline, rclone exit", rc)
        state.last_auto = 0
    elseif rc ~= 0 then
        text = T(_("rclone sync failed (rclone exit %1). See rclone sync → Last sync."), rc)
    elseif copied + deleted > 0 then
        text = T(_("rclone sync: %1 new/updated, %2 removed."), copied, deleted)
    elseif manual then
        text = _("Everything is up to date.")
    end
    if text then show(text, rc ~= 0 and 5 or 3) end
end

-- Starts an automatic sync after `delay` seconds, if it still makes sense by then.
-- Wi-Fi can come up for only a few seconds: other plugins switch it on to push something
-- when the device goes to sleep and off again when they are done, and a restored connection
-- may be dropped right after wake. A sync started in that window fails with "rclone exit 1".
function RcloneSync:scheduleAuto(delay)
    UIManager:scheduleIn(delay, function()
        if state.suspending or state.running then return end
        if os.time() - state.last_auto < MIN_INTERVAL then return end
        if not NetworkMgr:isOnline() then
            logger.info("RcloneSync: automatic sync skipped, no longer online")
            return
        end
        self:run(false)
    end)
end

function RcloneSync:onNetworkConnected()
    if not self:autoEnabled() then return end
    if os.time() - state.last_auto < MIN_INTERVAL then return end
    -- Give the connection time to settle (DNS, captive checks) and to prove it is staying.
    self:scheduleAuto(SETTLE_DELAY)
end

function RcloneSync:onSuspend()
    state.suspending = true
end

function RcloneSync:onResume()
    state.suspending = false
end

function RcloneSync:showLog(title, path, header)
    local text = readFile(path) or _("No log yet.")
    if header then text = header .. "\n\n" .. text end
    local TextViewer = require("ui/widget/textviewer")
    UIManager:show(TextViewer:new{ title = title, text = text })
end

-- Settings dialogs ----------------------------------------------------------

function RcloneSync:editText(args)
    local dialog
    local function done(action)
        return function()
            action(dialog:getInputText())
            UIManager:close(dialog)
            if args.touchmenu then args.touchmenu:updateItems() end
        end
    end
    local row = {
        { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
    }
    if args.on_delete then
        table.insert(row, { text = _("Delete"), callback = done(args.on_delete) })
    end
    table.insert(row, { text = _("Save"), is_enter_default = true, callback = done(args.on_save) })
    dialog = InputDialog:new{
        title = args.title,
        description = args.description,
        input = args.input or "",
        buttons = { row },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function RcloneSync:editSource(touchmenu)
    local remotes = listRemotes()
    local description
    if #remotes > 0 then
        description = T(_("Remotes in rclone.conf: %1\nExamples: %2:   %2:Books"),
            table.concat(remotes, ", "), remotes[1])
    else
        description = T(_("No remotes found in %1."), abs(STATE_DIR) .. "/rclone.conf")
    end
    self:editText{
        title = _("Source (remote:path)"),
        description = description,
        input = self:source() or (remotes[1] and remotes[1] .. ":"),
        touchmenu = touchmenu,
        on_save = function(text)
            text = util.trim(text)
            save("source", text ~= "" and text or nil)
        end,
    }
end

function RcloneSync:editDestination(touchmenu)
    local PathChooser = require("ui/widget/pathchooser")
    UIManager:show(PathChooser:new{
        select_directory = true,
        select_file = false,
        path = self:destination() or lfs.currentdir(),
        onConfirm = function(path)
            save("dest", abs(path))
            if touchmenu then touchmenu:updateItems() end
        end,
    })
end

-- Exclude patterns are edited as a list of menu items (one per pattern), because typing several
-- lines into one input box is awkward with an e-reader keyboard.
function RcloneSync:excludesMenu()
    local items = {}
    -- TouchMenu keeps showing this same table, so it is refilled in place after every change.
    local function refill()
        for i = #items, 1, -1 do items[i] = nil end
        local excludes = self:excludes()
        table.insert(items, {
            text = _("Add pattern…"),
            keep_menu_open = true,
            help_text = _("rclone filter patterns. Matching files are never downloaded or deleted. Examples: *.sdr/**   *.pdf   Comics/**"),
            callback = function(touchmenu) self:editExclude(nil, refill, touchmenu) end,
            separator = true,
        })
        for i, pattern in ipairs(excludes) do
            table.insert(items, {
                text = pattern,
                keep_menu_open = true,
                callback = function(touchmenu) self:editExclude(i, refill, touchmenu) end,
                separator = i == #excludes,
            })
        end
        table.insert(items, {
            text = T(_("Reset to default (%1)"), table.concat(DEFAULT_EXCLUDES, " ")),
            keep_menu_open = true,
            callback = function(touchmenu)
                save("excludes", nil)
                refill()
                touchmenu:updateItems()
            end,
        })
    end
    refill()
    return items
end

-- Edits pattern number `index`, or adds a new one if `index` is nil.
function RcloneSync:editExclude(index, refill, touchmenu)
    local list = {}
    for i, pattern in ipairs(self:excludes()) do list[i] = pattern end
    self:editText{
        title = index and _("Edit exclude pattern") or _("Add exclude pattern"),
        description = _("An rclone filter pattern, for example *.pdf or Comics/**\n*.sdr/** keeps KOReader's reading progress and highlights safe."),
        input = index and list[index] or "",
        touchmenu = touchmenu,
        on_delete = index and function()
            table.remove(list, index)
            save("excludes", list)
            refill()
        end,
        on_save = function(text)
            text = util.trim(text)
            if text == "" then return end
            if index then list[index] = text else table.insert(list, text) end
            save("excludes", list)
            refill()
        end,
    }
end

function RcloneSync:editFlags(touchmenu)
    self:editText{
        title = _("Extra rclone flags"),
        description = _("Added to the rclone command line, split on spaces. Example: --transfers 2 --bwlimit 1M"),
        input = self:flags(),
        touchmenu = touchmenu,
        on_save = function(text)
            text = util.trim(text)
            save("flags", text ~= "" and text or nil)
        end,
    }
end

function RcloneSync:installRclone()
    if state.installing or state.running then
        show(_("Please wait until the current rclone sync task has finished."), 2)
        return
    end
    state.installing = true
    local state_dir = abs(STATE_DIR)
    os.remove(state_dir .. "/install.result")
    local cmd = "sh " .. shellQuote(self.plugin_dir .. "/install-rclone.sh") .. " "
        .. shellQuote(state_dir) .. " " .. shellQuote(self:caBundle() or "") .. " >/dev/null 2>&1 &"
    logger.info("RcloneSync: installing rclone", cmd)
    os.execute(cmd)
    show(_("Downloading rclone (about 25 MB)…"), 3)
    local waited = 0
    local function poll()
        local result = readFile(STATE_DIR .. "/install.result")
        if not result then
            waited = waited + 2
            if waited > 1800 then state.installing = false return end
            UIManager:scheduleIn(2, poll)
            return
        end
        state.installing = false
        local rc, message = result:match("^(%d+)%s*(.-)%s*$")
        if tonumber(rc) == 0 then
            show(T(_("Done: %1."), message), 4)
        else
            self:showLog(_("rclone download failed"), STATE_DIR .. "/install.log",
                T(_("Download failed: %1."), message or result))
        end
    end
    UIManager:scheduleIn(2, poll)
end

function RcloneSync:setupCheck()
    local rclone = self:rclone() or _("not found")

    local config = _("not found")
    if lfs.attributes(CONFIG, "mode") == "file" then
        config = T(_("found, %1 remote(s)"), #listRemotes())
    end

    local status = self:problem() or _("Ready to sync.")

    -- Label on its own line, value indented below it: paths are long and wrap on small screens.
    local entries = {
        { _("rclone"), rclone },
        { _("rclone.conf"), config },
        { _("Settings folder"), abs(STATE_DIR) },
    }
    local lines = {}
    for _i, entry in ipairs(entries) do
        table.insert(lines, entry[1] .. ":")
        table.insert(lines, "    " .. entry[2])
    end
    table.insert(lines, "")
    table.insert(lines, status)
    show(table.concat(lines, "\n"))
end

-- Menu ----------------------------------------------------------------------

function RcloneSync:addToMainMenu(menu_items)
    menu_items.rclonesync = {
        text = _("rclone sync"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Sync now"),
                keep_menu_open = true,
                callback = function()
                    NetworkMgr:runWhenOnline(function() self:run(true) end)
                end,
            },
            {
                text = _("Preview changes (dry run)"),
                keep_menu_open = true,
                callback = function()
                    NetworkMgr:runWhenOnline(function() self:run(true, true) end)
                end,
            },
            {
                text_func = function()
                    local r = state.last_result
                    if not r then return _("Last sync: not this session") end
                    return T(_("Last sync: %1 (%2)"), os.date("%H:%M", r.time),
                        r.rc == 0 and T(_("%1 new, %2 removed"), r.copied, r.deleted) or _("failed"))
                end,
                keep_menu_open = true,
                callback = function()
                    self:showLog(_("rclone sync log"), STATE_DIR .. "/last.log")
                end,
                separator = true,
            },
            {
                text = _("Settings"),
                sub_item_table = self:settingsMenu(),
            },
        },
    }
end

function RcloneSync:settingsMenu()
    return {
        {
            text_func = function() return T(_("Source: %1"), self:source() or _("not set")) end,
            keep_menu_open = true,
            callback = function(touchmenu) self:editSource(touchmenu) end,
        },
        {
            text_func = function() return T(_("Destination: %1"), self:destination() or _("not set")) end,
            keep_menu_open = true,
            callback = function(touchmenu) self:editDestination(touchmenu) end,
        },
        {
            text_func = function()
                return T(_("Mode: %1"), self:mode() == "sync" and _("mirror") or _("copy"))
            end,
            sub_item_table = {
                {
                    text = _("Copy: download new and changed files, never delete"),
                    radio = true,
                    checked_func = function() return self:mode() == "copy" end,
                    callback = function() save("mode", "copy") end,
                },
                {
                    text = _("Mirror: also delete local files that are gone from the remote"),
                    radio = true,
                    checked_func = function() return self:mode() == "sync" end,
                    callback = function(touchmenu)
                        if self:mode() == "sync" then return end
                        UIManager:show(ConfirmBox:new{
                            text = T(_("Mirror mode deletes every file in\n%1\nthat isn't on the remote (except excluded files).\n\nRun 'Preview changes' first to see what would be deleted."),
                                self:destination() or _("the destination folder")),
                            ok_text = _("Use mirror"),
                            ok_callback = function()
                                save("mode", "sync")
                                if touchmenu then touchmenu:updateItems() end
                            end,
                        })
                    end,
                },
            },
        },
        {
            text = _("Sync automatically when Wi-Fi connects"),
            checked_func = function() return self:autoEnabled() end,
            callback = function() save("auto", not self:autoEnabled()) end,
            separator = true,
        },
        {
            text_func = function() return T(_("Exclude patterns (%1)"), #self:excludes()) end,
            sub_item_table_func = function() return self:excludesMenu() end,
        },
        {
            text_func = function()
                local flags = self:flags()
                return flags ~= "" and T(_("Extra rclone flags: %1"), flags) or _("Extra rclone flags")
            end,
            keep_menu_open = true,
            callback = function(touchmenu) self:editFlags(touchmenu) end,
            separator = true,
        },
        {
            text = _("Check setup"),
            keep_menu_open = true,
            callback = function() self:setupCheck() end,
        },
        {
            text_func = function()
                return self:rclone() and _("Download rclone again") or _("Download rclone")
            end,
            keep_menu_open = true,
            callback = function()
                NetworkMgr:runWhenOnline(function() self:installRclone() end)
            end,
        },
    }
end

return RcloneSync
