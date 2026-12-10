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

A second, independent target is **scribe**: "Submit note to scribe" posts the open
plan's markdown together with its raw `.inkaway` note to
`<base>/v1/annotations/ink`, so scribe can publish `review.annotation` for it.
That target has its own config file (`SCRIBE_CONFIG_FILE`, two plain lines: the
base URL and the device token), so the host setup above is untouched. Anything
scribe does not accept is written as the finished JSON body to
`SCRIBE_SPOOL_DIR` and retried by "Retry spooled scribe submissions".

Host config lives in `CONFIG_FILE` and is written by `install.sh`:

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
local logger = require("logger")
local ltn12 = require("ltn12")
local socket_http = require("socket.http")
local socket_https = require("ssl.https")
local _ = require("gettext")
local T = require("ffi/util").template

local PLANS_DIR = "/mnt/us/documents/plans"
-- KOReader resolves the open document under the real mount (`/mnt/base-us/...`
-- on this device) while hosts write plans under `/mnt/us/...`; both are the
-- same directory, so match plans after the mount point instead of by literal.
local PLAN_PATH_PATTERN = "^/mnt/[^/]+/documents/plans/(.+)$"

-- Scribe: a second submit target, configured out of band on the device.
local SCRIBE_CONFIG_FILE = "/mnt/us/koreader/plansubmit/scribe.txt"
local SCRIBE_SPOOL_DIR = "/mnt/us/koreader/plansubmit/spool"
local SCRIBE_ENDPOINT = "/v1/annotations/ink"
local INK_AWAY_NOTES_DIR = "/mnt/us/koreader/ink away/Book notes"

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

--- Scribe calls its subject a topic, and it is not the file name: the plan is
--- submitted to scribe first (`review_submit`), which hands back a `t_...` id.
--- That id is written by the host next to the plan (`<plan>.sdr/scribe-topic`)
--- or inline in the markdown; the file stem is only a last-resort fallback.
local function planTopic(doc_path)
    local stem = doc_path:gsub("%.md$", "")
    local sidecar = readFile(stem .. ".sdr/scribe-topic")
    if sidecar then
        local id = sidecar:match("^%s*(t_[%w_%-]+)")
        if id then return id end
    end
    local markdown = readFile(doc_path)
    if markdown then
        local id = markdown:match("<!%-%-%s*scribe%-topic:%s*(t_[%w_%-]+)")
        if id then return id end
    end
    return planName(doc_path)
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

------------------------------------------------------------------------------
-- Scribe
--
-- scribe takes the markdown and the raw `.inkaway` file as plain JSON strings,
-- so these payloads use a complete JSON escaper instead of `jsonEscape` above
-- (which folds the note's newlines in the short host fields).
------------------------------------------------------------------------------

local JSON_ESCAPES = {
    ['"'] = '\\"',
    ["\\"] = "\\\\",
    ["\b"] = "\\b",
    ["\f"] = "\\f",
    ["\n"] = "\\n",
    ["\r"] = "\\r",
    ["\t"] = "\\t",
}

--- One quoted JSON string; control characters become escapes, so a multi-line
--- Lua table stays valid JSON instead of collapsing to spaces.
--- @param text string
--- @return string quoted JSON string
local function jsonString(text)
    local escaped = tostring(text):gsub('[%z\1-\31\\"]', function(ch)
        return JSON_ESCAPES[ch] or string.format("\\u%04x", ch:byte())
    end)
    return '"' .. escaped .. '"'
end

local function trim(text)
    return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

--- Parse the two-line scribe config: base URL, then device token.
--- @param text file content
--- @return config table, or nil and "format" | "url"
local function parseScribeConfig(text)
    text = text:gsub("^\239\187\191", "") -- UTF-8 BOM from a desktop editor
    local base, token
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        line = trim(line:gsub("\r$", ""))
        if line ~= "" then
            if not base then
                base = line
            elseif not token then
                token = line
            end
        end
        if base and token then
            break
        end
    end
    if not base or not token then
        return nil, "format"
    end
    if not base:match("^https?://[^%s/]+") then
        return nil, "url"
    end
    base = base:gsub("/+$", "")
    -- tolerate a pasted full endpoint rather than posting to it twice
    local url = base:match("/v1/annotations/ink$") and base or base .. SCRIBE_ENDPOINT
    return { base = base, url = url, token = token }
end

--- The scribe config, or nil plus a message that says what to fix.
local function loadScribeConfig()
    local text = readFile(SCRIBE_CONFIG_FILE)
    if not text then
        return nil, T(
            _("Scribe is not configured: create %1 with the base URL on line 1 and the device token on line 2."),
            SCRIBE_CONFIG_FILE
        )
    end
    local config, problem = parseScribeConfig(text)
    if config then
        return config
    end
    if problem == "url" then
        return nil, T(_("%1: line 1 must be an http(s) base URL."), SCRIBE_CONFIG_FILE)
    end
    return nil, T(_("%1 needs two lines: the base URL and the device token."), SCRIBE_CONFIG_FILE)
end

--- Candidate paths for the Ink Away file a sidecar pointer names.
--- @param target path stored in the pointer
--- @param doc_path the plan document
local function pointerCandidates(target, doc_path)
    if target:sub(1, 1) == "/" then
        return { target }
    end
    target = target:gsub("^%./", "")
    return {
        DataStorage:getDataDir() .. "/" .. target,
        (doc_path:match("^(.*)/") or PLANS_DIR) .. "/" .. target,
        "/mnt/us/documents/" .. target,
    }
end

--- The Ink Away note for a plan: the `.sdr/inkaway.lua` pointer first, then the
--- per-document file under `INK_AWAY_NOTES_DIR`.
--- @return path, content, expected paths (for the "no note" dialog)
local function scribeNoteFor(doc_path, topic)
    local pointer_path = doc_path:gsub("%.md$", "") .. ".sdr/inkaway.lua"
    local fallback_path = INK_AWAY_NOTES_DIR .. "/" .. topic .. ".inkaway"
    local expected = { pointer = pointer_path, fallback = fallback_path }
    local pointer = readFile(pointer_path)
    if pointer then
        local target = pointer:match('%["notes"%]%s*=%s*"([^"]+)"')
            or pointer:match('%f[%w]notes%f[%W]%s*=%s*"([^"]+)"')
        if target then
            for _, candidate in ipairs(pointerCandidates(target, doc_path)) do
                local content = readFile(candidate)
                if content then
                    return candidate, content, expected
                end
            end
        end
    end
    local content = readFile(fallback_path)
    if content then
        return fallback_path, content, expected
    end
    return nil, nil, expected
end

--- Page count declared by a v2 Ink Away file (`["toc"]={["n"]=3,...}`), when it
--- is cheap to read. Older single-canvas files return nil and the field is left
--- out rather than guessed.
local function inkawayPageCount(note)
    if not note then
        return nil
    end
    local count = note:match('%["toc"%]%s*=%s*{%s*%["n"%]%s*=%s*(%d+)')
        or note:match('%f[%w]toc%f[%W]%s*=%s*{%s*n%s*=%s*(%d+)')
    count = tonumber(count)
    if count and count > 0 and count <= 10000 then
        return count
    end
    return nil
end

local function scribePayload(topic, markdown, note)
    local fields = {
        '"topic":' .. jsonString(topic),
        '"intent":"revise"',
        '"md":' .. jsonString(markdown),
        '"note":' .. jsonString(note),
    }
    local pages = inkawayPageCount(note)
    if pages then
        fields[#fields + 1] = string.format('"pages":%d', pages)
    end
    return "{" .. table.concat(fields, ",") .. "}"
end

--- POST a JSON body; every socket call stays inside pcall, so a broken network
--- stack can only turn into "not delivered" and the spool fallback.
local function postJsonTo(config, body)
    local target = config.url:match("^https://") and socket_https or socket_http
    local sink = {}
    local call_ok, answer, answer_code = pcall(target.request, {
        url = config.url,
        method = "POST",
        headers = {
            ["Content-Type"] = "application/json",
            ["Accept"] = "application/json",
            ["Content-Length"] = tostring(#body),
            ["Authorization"] = "Bearer " .. config.token,
        },
        source = ltn12.source.string(body),
        sink = ltn12.sink.table(sink),
    })
    if not call_ok then
        return false, 0, tostring(answer)
    end
    if not answer then
        return false, 0, tostring(answer_code)
    end
    return true, tonumber(answer_code) or 0, table.concat(sink)
end

--- The name for a spool entry; anything a file name cannot hold becomes "_".
local function spoolName(topic, stamp)
    return topic:gsub("[^%w%-%._]", "_") .. "-" .. stamp .. ".json"
end

--- Write a failed submission to the spool, never overwriting an earlier one.
--- @return spool path, or nil when the spool is not writable
local function spoolScribe(topic, body)
    os.execute(string.format("mkdir -p %q", SCRIBE_SPOOL_DIR))
    local stamp = os.time()
    local path
    for _ = 1, 20 do
        path = SCRIBE_SPOOL_DIR .. "/" .. spoolName(topic, stamp)
        local existing = io.open(path, "rb")
        if not existing then
            break
        end
        existing:close()
        stamp = stamp + 1
    end
    if not writeFile(path, body) then
        return nil
    end
    return path
end

--- Spooled file names, oldest first (the epoch suffix sorts with them).
local function listScribeSpool()
    local names = {}
    local ok, pipe = pcall(io.popen, string.format("ls -1 %q 2>/dev/null", SCRIBE_SPOOL_DIR))
    if not ok or not pipe then
        return names
    end
    for line in pipe:lines() do
        if line:match("^[^/]+%.json$") then
            names[#names + 1] = line
        end
    end
    pipe:close()
    table.sort(names)
    return names
end

--- The `id` scribe returns; nil when the body has none.
local function responseId(response)
    if type(response) ~= "string" then
        return nil
    end
    local id = response:match('"id"%s*:%s*"([^"]*)"') or response:match('"id"%s*:%s*(%d+)')
    if id and id ~= "" then
        return id
    end
    return nil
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

--- The current network state as a boolean that never throws; an unknown state
--- counts as offline so nothing waits on a socket that cannot work.
local function networkOnline()
    local ok, state = pcall(function()
        return NetworkMgr:isOnline()
    end)
    return ok and state and true or false
end

--- Submit the open plan plus its Ink Away note to scribe.
function Plansubmit:submitToScribe()
    local doc_path = self.ui and self.ui.document and self.ui.document.file
    if not doc_path then
        self:showMessage(_("Open a plan first."), 3)
        return
    end
    if not doc_path:match("%.md$") then
        self:showMessage(_("The open document is not a .md plan."), 4)
        return
    end
    if not doc_path:match(PLAN_PATH_PATTERN) then
        logger.info("plansubmit: scribe skipped, not a plan path: " .. tostring(doc_path))
        self:showMessage(T(_("Scribe only takes plans from %1."), PLANS_DIR), 5)
        return
    end
    local topic = planTopic(doc_path)
    logger.info(string.format("plansubmit: scribe submit plan=%s topic=%s", tostring(doc_path), tostring(topic)))
    if not topic or topic == "" then
        self:showMessage(_("Could not work out the plan name."), 4)
        return
    end
    local markdown = readFile(doc_path)
    if not markdown then
        self:showMessage(T(_("Could not read %1."), doc_path), 5)
        return
    end
    local note, note_text, expected = scribeNoteFor(doc_path, topic)
    if not note then
        self:showMessage(T(
            _("No Ink Away note for %1. Expected %2 or %3; write the note first."),
            topic, expected.pointer, expected.fallback
        ), 8)
        return
    end
    local body = scribePayload(topic, markdown, note_text)
    local config, problem = loadScribeConfig()
    if not config then
        local spooled = spoolScribe(topic, body)
        self:showMessage(problem .. " " .. (spooled
            and _("The note is spooled and will be retried once scribe is set up.")
            or _("The note could not be spooled either.")), 9)
        return
    end
    if not networkOnline() then
        local spooled = spoolScribe(topic, body)
        self:showMessage(spooled
            and T(_("No network, so %1 is spooled. Turn on Wi-Fi, then use Retry spooled scribe submissions."), topic)
            or T(_("No network and %1 could not be spooled."), topic), 8)
        return
    end
    self:deliverScribe(topic, body, config)
end

--- POST one scribe payload and spool it when it does not come back 200/201.
--- @return true when scribe accepted the submission
function Plansubmit:deliverScribe(topic, body, config)
    local ok, code, response = postJsonTo(config, body)
    if ok and (code == 200 or code == 201) then
        logger.info(string.format("plansubmit: scribe accepted topic=%s", tostring(topic)))
        local id = responseId(response)
        self:showMessage(id
            and T(_("Sent %1 to scribe (id %2)."), topic, id)
            or T(_("Sent %1 to scribe."), topic), 5)
        return true
    end
    local reason = ok and T(_("HTTP %1"), tostring(code)) or _("network error")
    logger.info(string.format("plansubmit: scribe rejected topic=%s result=%s", tostring(topic), tostring(reason)))
    if ok and code == 404 then
        -- Unknown topic is a setup mistake, not a delivery problem: retrying the
        -- same body would fail forever, so say what to fix instead of spooling.
        self:showMessage(T(
            _("scribe does not know %1 (HTTP 404). Submit the plan to scribe first, then write its topic id into %2."),
            topic, PLANS_DIR
        ), 10)
        return false
    end
    local spooled = spoolScribe(topic, body)
    self:showMessage(spooled
        and T(_("%1 not delivered to scribe (%2); spooled for retry."), topic, reason)
        or T(_("%1 not delivered to scribe (%2) and could not be spooled."), topic, reason), 7)
    return false
end

--- Re-post every spooled scribe payload; keep whatever does not go through.
function Plansubmit:retryScribeSpool()
    local names = listScribeSpool()
    if #names == 0 then
        self:showMessage(_("No spooled scribe submissions."), 4)
        return
    end
    local config, problem = loadScribeConfig()
    if not config then
        self:showMessage(T(_("%1 %2 submission(s) stay spooled."), problem, #names), 9)
        return
    end
    if not networkOnline() then
        self:showMessage(T(_("No network; %1 spooled submission(s) kept."), #names), 6)
        return
    end
    local sent, kept, uncleared = 0, 0, 0
    for _, name in ipairs(names) do
        local path = SCRIBE_SPOOL_DIR .. "/" .. name
        local body = readFile(path)
        if body then
            local posted, code = postJsonTo(config, body)
            if posted and (code == 200 or code == 201) then
                sent = sent + 1
                if not os.remove(path) then
                    uncleared = uncleared + 1
                end
            else
                kept = kept + 1
            end
        else
            kept = kept + 1
        end
    end
    local message = T(_("Scribe spool: %1 sent, %2 kept."), sent, kept)
    if uncleared > 0 then
        message = message .. " " .. T(_("%1 sent but not removed; delete them by hand."), uncleared)
    end
    self:showMessage(message, 8)
end

-- Pulling plans onto the device ------------------------------------------------
-- The host no longer pushes over SSH: whatever is submitted to scribe is
-- fetched here, on wake and on demand. The listing is TSV on purpose — a device
-- needs one line per plan, not a JSON decoder.

local SYNC_CURSOR_FILE = "/mnt/us/koreader/plansubmit/sync-cursor"

local function httpGet(url, token)
    local target = url:match("^https://") and socket_https or socket_http
    local sink = {}
    local headers = { ["Accept"] = "text/plain" }
    if token then headers["Authorization"] = "Bearer " .. token end
    local ok, answer, code = pcall(target.request, {
        url = url, method = "GET", headers = headers,
        sink = ltn12.sink.table(sink),
    })
    if not ok then return false, 0, tostring(answer) end
    if not answer then return false, 0, tostring(code) end
    return true, tonumber(code) or 0, table.concat(sink)
end

local function readCursor()
    local text = readFile(SYNC_CURSOR_FILE)
    return text and trim(text) ~= "" and trim(text) or nil
end

local function writeCursor(stamp)
    os.execute(string.format("mkdir -p %q", SCRIBE_SPOOL_DIR))
    local file = io.open(SYNC_CURSOR_FILE, "wb")
    if file then file:write(stamp, "\n"); file:close() end
end

--- Parse one TSV listing line: topic, name, revision, sha, bytes, updated, url.
local function parseLine(line)
    local fields = {}
    for field in (line .. "\t"):gmatch("([^\t]*)\t") do fields[#fields + 1] = field end
    if #fields < 7 then return nil end
    return {
        topic = fields[1], name = fields[2], revision = tonumber(fields[3]) or 0,
        sha = fields[4], bytes = tonumber(fields[5]) or 0,
        updated = fields[6], url = fields[7],
    }
end

local function writePlanFile(name, body)
    os.execute(string.format("mkdir -p %q", PLANS_DIR))
    local target = PLANS_DIR .. "/" .. name .. ".md"
    local tmp = target .. ".part"
    local file = io.open(tmp, "wb")
    if not file then return nil end
    file:write(body)
    file:close()
    os.remove(target)            -- rename over a live file, never truncate it
    os.rename(tmp, target)
    return target
end

local function writeTopicSidecar(name, topic)
    local dir = PLANS_DIR .. "/" .. name .. ".sdr"
    os.execute(string.format("mkdir -p %q", dir))
    local file = io.open(dir .. "/scribe-topic", "wb")
    if file then file:write(topic, "\n"); file:close() end
end

local function planDigest(path, sha)
    -- Cheap change check: the server's short sha of the markdown is written into
    -- the plan's sidecar, so an unchanged plan is not fetched again. Only the
    -- listing's sha is authoritative; the local copy just remembers it.
    local dir = path:gsub("%.md$", ".sdr")
    local file = io.open(dir .. "/scribe-sha", "rb")
    local current = file and file:read("*a") or nil
    if file then file:close() end
    return current and trim(current) == sha
end

local function writePlanDigest(path, sha)
    local dir = path:gsub("%.md$", ".sdr")
    os.execute(string.format("mkdir -p %q", dir))
    local file = io.open(dir .. "/scribe-sha", "wb")
    if file then file:write(sha, "\n"); file:close() end
end

--- Fetch every plan scribe has and write it under PLANS_DIR; returns how many
--- files changed. Silent when offline or unconfigured: pulling is a background
--- habit, not an error the reader should see on every wake.
--- @param notify boolean|nil show a message even when nothing changed
function Plansubmit:pullPlans(notify)
    local config = loadScribeConfig()
    if not config then return 0 end
    if not networkOnline() then return 0 end
    local since = readCursor()
    local url = config.base .. "/v1/documents?format=tsv"
    if since then url = url .. "&since=" .. since end
    local ok, code, body = httpGet(url, config.token)
    if not ok or code ~= 200 then
        if notify then
            self:showMessage(T(_("Could not reach scribe (HTTP %1)."), tostring(code)), 5)
        end
        return 0
    end
    local changed, seen, newest = 0, 0, since
    for line in body:gmatch("[^\n]+") do
        local item = parseLine(line)
        if item and item.name ~= "" and item.url ~= "" then
            seen = seen + 1
            local target = PLANS_DIR .. "/" .. item.name .. ".md"
            if not readFile(target) or not planDigest(target, item.sha) then
                local got, status, markdown = httpGet(item.url, nil)
                if got and status == 200 and #markdown > 0 then
                    writePlanFile(item.name, markdown)
                    writePlanDigest(target, item.sha)
                    changed = changed + 1
                end
            end
            writeTopicSidecar(item.name, item.topic)
            if item.updated and (not newest or item.updated > newest) then
                newest = item.updated
            end
        end
    end
    if newest and newest ~= since then writeCursor(newest) end
    if notify or changed > 0 then
        self:showMessage(changed > 0
            and T(_("%1 plan(s) updated from scribe."), changed)
            or T(_("No plan changes (%1 checked)."), seen), 4)
    end
    return changed
end

--- Pull on the way back from suspend: the most likely moment to have network.
function Plansubmit:onResume()
    self:pullPlans(false)
end

--- And once the network comes up, without waiting for a resume.
function Plansubmit:onNetworkConnected()
    self:pullPlans(false)
end

function Plansubmit:addToMainMenu(menu_items)
    menu_items.plansubmit = {
        text = _("Plan submit"),
        sorting_hint = "tools",
        -- the pull entry is appended below, next to the scribe ones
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
            {
                text = _("Submit note to scribe"),
                callback = function()
                    self:submitToScribe()
                end,
            },
            {
                text = _("Pull plans from scribe"),
                callback = function()
                    self:pullPlans(true)
                end,
            },
            {
                text = _("Retry spooled scribe submissions"),
                callback = function()
                    self:retryScribeSpool()
                end,
            },
            {
                text_func = function()
                    local config = loadScribeConfig()
                    return config and T(_("Scribe: %1"), config.base) or _("Scribe: not configured")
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
    -- Plans arrive by pull now: fetch once the UI is idle, silently.
    UIManager:nextTick(function()
        pcall(function() self:pullPlans(false) end)
    end)
end

return Plansubmit
