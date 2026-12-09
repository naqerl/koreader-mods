--[[--
Auto-refresh the KOReader file browser when the contents of the directory
currently on screen change (books dropped in over USB networking, Syncthing,
Calibre, scp, a mounted share, ...).

Core KOReader only re-reads a directory when something explicitly asks it to
(navigating, closing a book, after its own file operations), so a listing that
stays on screen never notices outside changes. There is no filesystem watcher
in core; this patch polls the visible directory instead.

Install: copy to koreader/patches/2-filemanager-auto-refresh.lua and restart
KOReader. The "2" prefix makes it a late patch (applied after UIManager is up).

Tuning: the poll interval defaults to 5 seconds. Override it (2-60 seconds) by
adding to settings.reader.lua:

    fm_auto_refresh_interval = 10,

Behaviour:
  * only the directory shown in the file browser is watched (no recursion, no
    flat-view support), which keeps the cost to one directory listing per poll;
  * the refresh is a normal refreshPath(), so scroll position and focus are
    preserved by KOReader itself;
  * it is skipped while select mode is active, so a selection is never pulled
    out from under the user;
  * each refresh is logged once ("AutoRefresh: ...") to crash.log / stdout.
]]

local FileManager = require("apps/filemanager/filemanager")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")

local DEFAULT_INTERVAL = 5
local MIN_INTERVAL = 2
local MAX_INTERVAL = 60

local function getInterval()
    local interval = tonumber(G_reader_settings and G_reader_settings:readSetting("fm_auto_refresh_interval"))
        or DEFAULT_INTERVAL
    if interval < MIN_INTERVAL then
        interval = MIN_INTERVAL
    elseif interval > MAX_INTERVAL then
        interval = MAX_INTERVAL
    end
    return interval
end

-- A cheap, order-independent fingerprint of a directory's entries: names only,
-- because the file browser listing only shows names (plus cached metadata).
local function directoryFingerprint(path)
    local ok, iter, dir_obj = pcall(lfs.dir, path)
    if not ok or not iter then
        return nil
    end
    local names = {}
    for name in iter, dir_obj do
        if name ~= "." and name ~= ".." then
            names[#names + 1] = name
        end
    end
    table.sort(names)
    return table.concat(names, "\n")
end

local function scheduleNextCheck(file_manager)
    UIManager:scheduleIn(getInterval(), function()
        -- The instance is gone (closed for a book, replaced by a new one): stop.
        if FileManager.instance ~= file_manager then
            return
        end
        local file_chooser = file_manager.file_chooser
        if not file_chooser or not file_chooser.path then
            scheduleNextCheck(file_manager)
            return
        end

        local path = file_chooser.path
        local fingerprint = directoryFingerprint(path)
        if fingerprint == nil then -- unreadable for now, retry later
            scheduleNextCheck(file_manager)
            return
        end

        -- Navigation already refreshed the listing: just take a new baseline.
        if path ~= file_manager._auto_refresh_path
            or file_chooser ~= file_manager._auto_refresh_chooser then
            file_manager._auto_refresh_path = path
            file_manager._auto_refresh_chooser = file_chooser
            file_manager._auto_refresh_fingerprint = fingerprint
        elseif fingerprint ~= file_manager._auto_refresh_fingerprint then
            file_manager._auto_refresh_fingerprint = fingerprint
            if not file_manager.selected_files then
                file_chooser:refreshPath()
                logger.info(string.format("AutoRefresh: %s changed, refreshed", path))
            end
        end

        scheduleNextCheck(file_manager)
    end)
end

local orig_init = FileManager.init
function FileManager:init()
    orig_init(self)
    if not self._auto_refresh_started then
        self._auto_refresh_started = true
        scheduleNextCheck(self)
    end
end
