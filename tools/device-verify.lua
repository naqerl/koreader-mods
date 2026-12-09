--[[--
Drive `plansubmit:submitToScribe()` on the Kindle without the UI.

    cd /mnt/us/koreader && ./luajit /mnt/us/koreader/tools/device-verify.lua [plan.md]

It loads the installed plugin with a stub host object, so this exercises the
real code path (plan gate, topic lookup, payload, HTTP) instead of a copy. Use
it after a plugin change, when tapping the menu is not practical.

The default plan is the one whose review is being recovered; pass another path
to check a different plan. Output: the messages the plugin would show, plus the
HTTP result the plugin saw.
--]]

local KOREADER = "/mnt/us/koreader"
package.path = KOREADER .. "/common/?.lua;" .. KOREADER .. "/frontend/?.lua;" .. package.path
package.cpath = KOREADER .. "/common/?.so;" .. package.cpath

local doc = arg and arg[1] or "/mnt/base-us/documents/plans/scribe-inkaway-rework.md"

-- The plugin reaches for these widgets only to show its result.
package.loaded["ui/network/manager"] = { isOnline = function() return true end }
package.loaded["ui/uimanager"] = { show = function() end, nextTick = function(_, f) f() end }

local Plugin = assert(dofile(KOREADER .. "/plugins/plansubmit.koplugin/main.lua"))

local said = {}
local self = {
    ui = { document = { file = doc } },
    showMessage = function(_, text)
        said[#said + 1] = tostring(text)
        io.write("MESSAGE: ", tostring(text), "\n")
    end,
}
for name, fn in pairs(Plugin) do
    if type(fn) == "function" then self[name] = fn end
end

local ok, err = pcall(self.submitToScribe, self)
if not ok then
    io.write("ERROR: ", tostring(err), "\n")
    os.exit(1)
end
io.write("DONE\n")
