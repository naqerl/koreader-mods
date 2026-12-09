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
setting fm_auto_refresh_interval in settings.reader.lua:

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

-- Set to true to log every poll (noisy, for debugging); refresh events are
-- always logged.
local DEBUG = false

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

-- Cheap, order-independent fingerprint of a directory's entries: names only,
-- because that is what the file browser listing shows.
local function directoryFingerprint(path)
    local ok, iter, dir_obj = pcall(lfs.dir, path)
    if not ok or type(iter) ~= "function" then
        return nil
    end
    local names = {}
    for name in iter, dir_obj do
        if name ~= "." and name ~= ".." then
            names[#names + 1] = name
        end
    end
    table.sort(names)
    return #names .. ":" .. table.concat(names, "\n")
end

local state = {
    path = nil,
    file_chooser = nil,
    fingerprint = nil,
}

local function tick()
    local file_manager = FileManager.instance
    if file_manager and file_manager.file_chooser then
        local file_chooser = file_manager.file_chooser
        local path = file_chooser.path
        if path then
            local fingerprint = directoryFingerprint(path)
            if DEBUG then
                logger.info(string.format("AutoRefresh: tick path=%s fp=%s state=%s",
                    path, fingerprint and "ok" or "nil", state.path or "-"))
            end
            if fingerprint == nil then
                -- Unreadable for now; retry on the next tick.
            elseif path ~= state.path or file_chooser ~= state.file_chooser then
                -- Navigation refreshed the listing already: just take a baseline.
                state.path = path
                state.file_chooser = file_chooser
                state.fingerprint = fingerprint
            elseif fingerprint ~= state.fingerprint then
                state.fingerprint = fingerprint
                if not file_manager.selected_files then
                    file_chooser:refreshPath()
                    logger.info(string.format("AutoRefresh: %s changed, refreshed", path))
                else
                    logger.info(string.format("AutoRefresh: %s changed, deferred (select mode)", path))
                end
            end
        end
    end
    UIManager:scheduleIn(getInterval(), tick)
end

logger.info(string.format("AutoRefresh: installed, polling every %ds", getInterval()))
UIManager:scheduleIn(getInterval(), tick)
