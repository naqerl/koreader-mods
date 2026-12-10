--[[--
Offline test for the plugin's plan pull (no device, no network).

    SCRIBE_TEST_ROOT=/tmp/pulltest/root luajit tools/test-pull.lua

Needs the KOReader stub harness used for the other plugin tests (dofile path
below points at /tmp/scribetest/harness). Asserts: two plans written with
their topic sidecars, identical shas cause no refetch, a new sha refetches
only the changed plan.
--]]

local ROOT = "/tmp/pulltest/root"
os.execute("rm -rf " .. ROOT)
os.execute("mkdir -p " .. ROOT .. "/koreader/plansubmit " .. ROOT .. "/documents/plans")
os.execute("printf 'https://scribe.test\\ndevtoken\\n' > " .. ROOT .. "/koreader/plansubmit/scribe.txt")

local env = dofile("/tmp/scribetest/harness/preload.lua")
env.state.online = true

local PLANS = "/mnt/us/documents/plans"
local function real(p) return (p:gsub("^/mnt/us", ROOT)) end

local LISTING = table.concat({
  "t_alpha\talpha\t3\taaa111\t120\t2026-12-10T08:00:00Z\thttps://scribe.test/v1/objects/alpha.md?t=x",
  "t_beta\tbeta\t1\tbbb222\t90\t2026-12-10T07:00:00Z\thttps://scribe.test/v1/objects/beta.md?t=y",
}, "\n")
local MD_ALPHA = "# Alpha\n\nrev 3\n"
local MD_BETA = "# Beta\n\nfirst\n"

local Plugin = dofile("/home/user/koreader-mods/plugins/plansubmit.koplugin/main.lua")
local self = { ui = {} }
for k, v in pairs(Plugin) do if type(v) == "function" then self[k] = v end end
self.showMessage = function(_, text) print("MSG: " .. text) end

local function feed(...) for _, r in ipairs({...}) do env.queue[#env.queue + 1] = r end end
local function exists(p) local f = io.open(real(p), "r"); if f then f:close(); return true end return false end
local function slurp(p) local f = io.open(real(p), "r"); if not f then return nil end local t = f:read("*a"); f:close(); return t end

-- first pull: listing + two documents
feed({code = 200, body = LISTING}, {code = 200, body = MD_ALPHA}, {code = 200, body = MD_BETA})
local changed = self:pullPlans(true)
print("changed1 =", changed)
assert(changed == 2, "expected 2 changed")
assert(slurp(PLANS .. "/alpha.md") == MD_ALPHA, "alpha content")
assert(slurp(PLANS .. "/beta.md") == MD_BETA, "beta content")
assert((slurp(PLANS .. "/alpha.sdr/scribe-topic") or ""):match("t_alpha"), "alpha topic sidecar")
assert(trim_cursor and true or exists(PLANS .. "/../koreader/plansubmit/sync-cursor") or exists("/mnt/us/koreader/plansubmit/sync-cursor"), "cursor written")

-- second pull with the same shas must not refetch the markdown
local before = #env.posts
feed({code = 200, body = LISTING})
local changed2 = self:pullPlans(true)
print("changed2 =", changed2)
assert(changed2 == 0, "expected no change on identical shas")
assert(#env.posts == before + 1, "only the listing was fetched: " .. tostring(#env.posts - before))

-- a changed sha must refetch just that plan
local LISTING2 = LISTING:gsub("aaa111", "aaa999")
feed({code = 200, body = LISTING2}, {code = 200, body = "# Alpha\n\nrev 4\n"})
local changed3 = self:pullPlans(true)
print("changed3 =", changed3)
assert(changed3 == 1, "expected 1 change")
assert((slurp(PLANS .. "/alpha.md") or ""):match("rev 4"), "alpha updated")
print("ALL PASS")
