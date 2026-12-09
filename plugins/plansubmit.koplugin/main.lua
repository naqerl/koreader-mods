--[[--
Plan submit (KOReader plugin, runs on the Kindle).

The host pushes plan documents into `PLANS_DIR`; the human reads them, writes an
Ink Away note over the parts that need work, and then wants the host to know
right away. Instead of waiting for the host to poll the device over SSH — which
only works while the Kindle is awake and reachable — this plugin pushes the open
plan plus its Ink Away note to the `plans-kindle` host plugin:

    POST <url>            -> /plans-kindle/api/submit on the DSH host
    Authorization: Bearer <token from the config file>

Submissions that cannot be delivered (no Wi-Fi, host asleep, wrong token) stay
queued on the device in `QUEUE_DIR` and are retried by "Submit all queued" or by
the next successful submit. On failure the plugin also writes the old
`<plans>/.review/<plan>.ready` sentinel, so a host that can still reach the
device over SSH learns about the review even when the push never landed. A
successful push writes no sentinel: one tap, one signal.

Config lives in `CONFIG_FILE` and is written by `install.sh`:

    return {
        url = "https://dsh.naqerl.com/plans-kindle/api/submit",
        token = "…",
        device = "kindle-pw3",
    }
--]]

local DataStorage = require("datastorage")
local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ltn12 = require("ltn12")
local socket_http = require("socket.http")
local socket_https = require("ssl.https")
local _ = require("gettext")
local T = require("ffi/util").template

local PLANS_DIR = "/mnt/us/documents/plans"

local Plansubmit = WidgetContainer:extend{
    name = "plansubmit",
    is_doc_only = false,
}

--- Paths are resolved lazily: `datastorage` may be initialised after this module loads.
local function settingsDir()
    return DataStorage:getSettingsDir()
end

local function configFile()
    return settingsDir() .. "/plansubmit.lua"
end

local function queueDir()
    return settingsDir() .. "/plansubmit-queue"
end

local function readFile(path)
    local file = io.open(path, "rb")
    if not file then
        return nil
    end
    local data = file:read("*a")
    file:close()
    return data
end

local function writeFile(path, data)
    local file = io.open(path, "wb")
    if not file then
        return false
    end
    file:write(data)
    file:close()
    return true
end

local function loadConfig()
    local chunk = loadfile(configFile())
    if not chunk then
        return nil
    end
    local ok, config = pcall(chunk)
    if not ok or type(config) ~= "table" then
        return nil
    end
    if type(config.url) ~= "string" or config.url == "" then
        return nil
    end
    if type(config.token) ~= "string" or config.token == "" then
        return nil
    end
    return config
end

local B64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

--- Standard base64 so the JSON body stays text-safe; LuaSocket has no encoder bundled.
--- @param data raw bytes
--- @return base64 text
local function base64(data)
    local out = {}
    local length = #data
    local index = 1
    while index <= length do
        local a = data:byte(index) or 0
        local b = data:byte(index + 1)
        local c = data:byte(index + 2)
        local n1 = math.floor(a / 4)
        local n2 = (a % 4) * 16 + (b and math.floor(b / 16) or 0)
        local n3 = 64
        local n4 = 64
        if b then
            n3 = (b % 16) * 4 + (c and math.floor(c / 64) or 0)
        end
        if c then
            n4 = c % 64
        end
        local chars = {}
        for _, n in ipairs({ n1, n2, n3, n4 }) do
            if n >= 64 then
                chars[#chars + 1] = "="
            else
                chars[#chars + 1] = B64_ALPHABET:sub(n + 1, n + 1)
            end
        end
        out[#out + 1] = table.concat(chars)
        index = index + 3
    end
    return table.concat(out)
end

local function jsonEscape(text)
    local escaped = text:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("[\n\r\t]", " ")
    return escaped:gsub("[%z\1-\31]", " ")
end

--- The Ink Away note for a document, following the pointer file KOReader writes next to it.
--- The pointer stores a path relative to KOReader's data directory (`/mnt/us/koreader`), but
--- notes written by older versions sit next to the document; try both layouts.
local function notePathFor(doc_path)
    -- KOReader keeps sidecar data in `<file-without-extension>.sdr/`.
    local pointer = readFile((doc_path:gsub("%.md$", "")) .. ".sdr/inkaway.lua")
    if not pointer then
        return nil
    end
    local target = pointer:match('%[%s*"notes"%s*%]%s*=%s*"([^"]+)"')
    if not target then
        return nil
    end
    if target:sub(1, 1) == "/" then
        return readFile(target) and target or nil
    end
    target = target:gsub("^%./", "")
    local candidates = {
        DataStorage:getDataDir() .. "/" .. target,
        (doc_path:match("^(.*)/") or "/mnt/us/documents") .. "/" .. target,
        "/mnt/us/documents/" .. target,
    }
    for _, candidate in ipairs(candidates) do
        if readFile(candidate) then
            return candidate
        end
    end
    return nil
end

local function planName(doc_path)
    return doc_path and doc_path:match("([^/]+)%.md$")
end

--- Build the JSON body the host endpoint accepts.
local function payloadFor(doc_path, config)
    local plan = planName(doc_path)
    if not plan then
        return nil, _("The open document is not a .md plan.")
    end
    local markdown = readFile(doc_path)
    if not markdown then
        return nil, _("Could not read the plan file.")
    end
    local note_path = notePathFor(doc_path)
    local note = note_path and readFile(note_path) or nil
    local fields = {
        string.format('"plan":"%s"', jsonEscape(plan)),
        string.format('"at":%d', os.time()),
        string.format('"device":"%s"', jsonEscape(config.device or "kindle")),
        string.format('"doc":"%s"', jsonEscape(doc_path)),
        string.format('"md":"%s"', base64(markdown)),
    }
    if note then
        fields[#fields + 1] = string.format('"note":"%s"', base64(note))
    end
    return "{" .. table.concat(fields, ",") .. "}", nil, note ~= nil
end

local function postJson(config, body)
    local target = config.url:match("^https://") and socket_https or socket_http
    local sink = {}
    local ok, code = target.request{
        url = config.url,
        method = "POST",
        headers = {
            ["Content-Type"] = "application/json",
            ["Content-Length"] = tostring(#body),
            ["Authorization"] = "Bearer " .. config.token,
        },
        source = ltn12.source.string(body),
        sink = ltn12.sink.table(sink),
    }
    return ok ~= nil, tonumber(code) or 0, table.concat(sink)
end

local function enqueue(plan, body)
    os.execute(string.format("mkdir -p %q", queueDir()))
    local target = string.format("%s/%s-%d.json", queueDir(), plan, os.time())
    return writeFile(target, body)
end

--- Legacy handshake: `<plans>/.review/<plan>.ready`, the marker the host's
--- `plans_kindle_reviews` sweep polls over SSH. Written only when the push
--- failed, so one tap never produces two signals.
--- @param plan plan stem
--- @param doc_path absolute path of the plan document
--- @return true when the marker was written
local function writeReviewMarker(plan, doc_path)
    if not plan or not doc_path then
        return false
    end
    local dir = PLANS_DIR .. "/.review"
    os.execute(string.format("mkdir -p %q", dir))
    local body = string.format(
        '{"plan":"%s","at":%d,"doc":"%s","note":"review-request"}',
        jsonEscape(plan),
        os.time(),
        jsonEscape(doc_path)
    )
    return writeFile(dir .. "/" .. plan .. ".ready", body)
end

function Plansubmit:showMessage(text, timeout)
    UIManager:show(InfoMessage:new{
        text = text,
        timeout = timeout or 4,
    })
end

--- Push one prepared body, falling back to the device queue when delivery fails.
--- @param plan plan stem
--- @param body JSON payload
--- @param notify whether to report success
function Plansubmit:deliver(plan, body, notify)
    local config = loadConfig()
    local doc_path = body:match('"doc":"([^"]*)"')
    if not config then
        writeReviewMarker(plan, doc_path)
        if enqueue(plan, body) then
            self:showMessage(T(_("No host configured, so %1 is queued."), plan), 5)
        else
            self:showMessage(_("No host configured and the plan could not be queued."), 5)
        end
        return false
    end
    local ok, code, response = postJson(config, body)
    if ok and code == 200 then
        if notify then
            self:showMessage(T(_("Submitted %1 to the host."), plan), 4)
        end
        return true
    end
    enqueue(plan, body)
    writeReviewMarker(plan, doc_path)
    local reason = ok and T(_("host answered %1"), tostring(code)) or _("network unreachable")
    self:showMessage(T(_("%1 not delivered (%2); queued for later."), plan, reason), 6)
    return false
end

function Plansubmit:submitCurrentPlan()
    local doc_path = self.ui and self.ui.document and self.ui.document.file
    if not doc_path then
        self:showMessage(_("Open a plan first."), 3)
        return
    end
    local config = loadConfig()
    local body, problem = payloadFor(doc_path, config or {})
    if not body then
        self:showMessage(problem, 4)
        return
    end
    local plan = planName(doc_path)
    NetworkMgr:runWhenOnline(function()
        self:deliver(plan, body, true)
    end)
end

function Plansubmit:flushQueue()
    local listed = io.popen(string.format("ls %q 2>/dev/null", queueDir()))
    if not listed then
        self:showMessage(_("Nothing queued."), 3)
        return
    end
    local names = {}
    for line in listed:lines() do
        if line:match("%.json$") then
            names[#names + 1] = line
        end
    end
    listed:close()
    if #names == 0 then
        self:showMessage(_("Nothing queued."), 3)
        return
    end
    NetworkMgr:runWhenOnline(function()
        local sent = 0
        for _, name in ipairs(names) do
            local path = queueDir() .. "/" .. name
            local body = readFile(path)
            local plan = name:match("^(.-)%-%d+%.json$") or name
            if body and self:deliver(plan, body, false) then
                os.remove(path)
                sent = sent + 1
            end
        end
        self:showMessage(T(_("Delivered %1 of %2 queued plans."), sent, #names), 5)
    end)
end

function Plansubmit:addToMainMenu(menu_items)
    menu_items.plansubmit = {
        text = _("Plan submit"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Submit this plan to the host"),
                callback = function()
                    self:submitCurrentPlan()
                end,
            },
            {
                text = _("Submit all queued plans"),
                callback = function()
                    self:flushQueue()
                end,
            },
            {
                text_func = function()
                    local config = loadConfig()
                    return config and T(_("Host: %1"), config.url) or _("Host: not configured")
                end,
                enabled_func = function()
                    return false
                end,
            },
        },
    }
end

function Plansubmit:init()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
end

return Plansubmit
