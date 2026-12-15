-- Run from the repository root with Lua 5.4. No game files needed.
package.path = "VotVOptimize/Scripts/?.lua;" .. package.path
local config = require("VotVOptimizeConfig")
local Profile = require("VotVOptimizeProfile")
local count = 0
local function test(label, fn)
    fn()
    count = count + 1
    print("ok - " .. label)
end

local batching = "r.MeshDrawCommands.DynamicInstancing"
local tasks = "tick.AllowAsyncTickDispatch"
local budget = "r.Shadow.WholeSceneShadowCacheMb"

-- Mock the public UE4SS globals used by the entry point. The frame clock
-- advances at two known rates and never depends on the mod's measured result.
local function loadMod(overrides)
    local s = {
        now = 0, frames = 0, queue = {}, keys = {}, lines = {}, hints = {},
        values = { [batching] = 0, [tasks] = 0, [budget] = 150 },
        commands = {}, rejected = {}, ready = true, address = 42,
    }
    local thread = false
    local function valid() return true end
    local pc = {
        Pawn = { IsValid = function() return s.ready end }, IsValid = valid,
        GetAddress = function() return s.address end,
    }
    local mode = { IsValid = valid }
    mode["Add Hint from Gamemode"] = function(self, line, kind, flag)
        assert(self == mode and kind == 0 and flag == false)
        table.insert(s.hints, line)
    end
    local system = { IsValid = valid }
    function system:GetConsoleVariableIntValue(name)
        assert(thread)
        if s.readError == name then error("Missing getter") end
        return s.values[name] or 1
    end
    function system:ExecuteConsoleCommand(world, command, player)
        assert(thread and world == pc and player == pc)
        local name, value = command:match("^([%w.]+) (%d+)$")
        assert(name and s.values[name] ~= nil, "Unexpected write: " .. command)
        table.insert(s.commands, command)
        if not s.rejected[name] then s.values[name] = tonumber(value) end
        if s.loseReadback == name then s.readError = name end
    end
    function system:GetFrameCount()
        if s.brokenClock then error("Clock unavailable") end
        return s.frames
    end
    local game = {
        IsValid = valid,
        GetGameMode = function(_, player) assert(player == pc) return mode end,
        IsGamePaused = function() return s.paused == true end,
        GetRealTimeSeconds = function() return s.now / 1000 end,
    }
    s.mode = mode
    local cfg = setmetatable(overrides or {}, { __index = config })
    local env = setmetatable({
        require = function(name)
            if name == "VotVOptimizeConfig" then return cfg end
            return require(name)
        end,
        print = function(line) table.insert(s.lines, line) end,
        Key = { F7 = 7, F8 = 8 }, ModifierKey = { CONTROL = 1 },
        FText = tostring,
        RegisterKeyBind = function(key, mods, fn)
            assert(mods[1] == 1)
            s.keys[key] = fn
        end,
        RegisterInitGameStatePostHook = function(fn) s.load = fn end,
        RegisterHook = function(name, fn)
            assert(name == "/Script/Engine.PlayerController:ClientRestart")
            s.restart = fn
        end,
        FindFirstOf = function(name) assert(thread and name == "PlayerController") return pc end,
        StaticFindObject = function(name)
            assert(thread)
            if name == "/Script/Engine.Default__GameplayStatics" then return game end
            assert(name == "/Script/Engine.Default__KismetSystemLibrary")
            return system
        end,
        ExecuteInGameThread = function(fn)
            assert(not thread)
            thread = true
            fn()
            thread = false
        end,
        ExecuteWithDelay = function(ms, fn)
            table.insert(s.queue, { when = s.now + ms, fn = fn })
        end,
    }, { __index = _G })
    function s:advance(ms)
        local target = self.now + ms
        local function advanceTo(t)
            self.frames = self.frames + (t - self.now) * (self.values[tasks] == 1 and 60 or 50) / 1000
            self.now = t
        end
        while #self.queue > 0 do
            table.sort(self.queue, function(a,b) return a.when < b.when end)
            if self.queue[1].when > target then break end
            local ev = table.remove(self.queue, 1)
            advanceTo(ev.when)
            ev.fn()
        end
        advanceTo(target)
    end
    function s:logged(str)
        return table.concat(self.lines):find(str, 1, true) ~= nil
    end
    assert(loadfile("VotVOptimize/Scripts/main.lua", "t", env))()
    return s
end

test("only engine scheduling, caching and draw batching are allowed", function()
    local p = Profile.new({ drawCache = true, parallelRendering = true, tickTasks = true,
        shadowCacheMB = 256 }, print)
    local seen = {}
    for _, row in ipairs(p.rows) do
        assert(not seen[row.name])
        seen[row.name] = true
        assert(row.name:match("^r%.Parallel") or row.name:match("^r%.MeshDrawCommands%.")
            or row.name:match("^r%.Shadow%.Cache") or row.name:match("^r%.Defer")
            or row.name:match("^tick%.AllowAsyncTick") or row.name == budget
            or row.name == "r.AllowCachedUniformExpressions" or row.name == "r.RHICmdUseParallelAlgorithms"
            or row.name == "r.UseParallelGetDynamicMeshElementsTasks", row.name)
    end
    assert(seen[tasks] and seen[batching] and seen[budget])
end)

test("startup waits for a pawn, merges load hooks and leaves no polling timer", function()
    local s = loadMod()
    s.ready = false
    s.load()
    s.restart()
    s:advance(3000)
    assert(#s.commands == 0)
    s.ready = true
    s:advance(2000)
    assert(#s.commands == 2 and s.values[batching] == 1 and s.values[tasks] == 1)
    assert(#s.queue == 0 and #s.hints == 1 and not s:logged("Error:"))
    s.restart()
    s:advance(4000)
    assert(#s.commands == 2)
end)

test("menu retries stop and a later restart enables the profile", function()
    local s = loadMod()
    s.mode.isInMainMenu = true
    s:advance(20000)
    assert(#s.commands == 0 and #s.queue == 0)
    s.mode.isInMainMenu = false
    s.restart()
    s:advance(3000)
    assert(s.values[tasks] == 1)
end)

test("manual mode and group switches respect the config", function()
    local s = loadMod({autoEnable = false, tickTasks = false, hints = false, shadowCacheMB = 256})
    s:advance(4000)
    assert(#s.commands == 0)
    s.keys[7]()
    assert(s.values[batching] == 1 and s.values[tasks] == 0 and s.values[budget] == 256)
    s.keys[7]()
    assert(s.values[batching] == 0 and s.values[budget] == 150 and #s.hints == 0)
end)

test("already enabled settings, high budgets and foreign changes survive toggles", function()
    local s = loadMod({shadowCacheMB = 128})
    s.values[batching] = 2
    s:advance(3000)
    assert(#s.commands == 1)
    s.values[tasks] = 2
    s.keys[7]()
    s.keys[7]()
    assert(s.values[tasks] == 2 and s.values[budget] == 150 and #s.commands == 1)
    assert(s:logged("changed externally"))
end)

test("missing or blocked CVars never count as a successful write", function()
    local s = loadMod()
    s.readError, s.rejected[tasks] = batching, true
    s:advance(3000)
    s.keys[8]()
    assert(s:logged("Rejected " .. tasks) and s:logged("No verified profile"))
    assert(#s.queue == 0 and s.values[tasks] == 0)
end)

test("a temporarily lost readback can be restored", function()
    local s = loadMod()
    s.loseReadback = tasks
    s:advance(3000)
    assert(s:logged("Incomplete") and s.values[tasks] == 1)
    s.readError, s.loseReadback = nil, nil
    s.keys[7]()
    assert(s.values[tasks] == 0 and s.values[batching] == 0)
end)

test("comparison measures the two frame rates and restores ON", function()
    local s = loadMod()
    s:advance(3000)
    s.keys[8]()
    s:advance(28000)
    assert(s:logged("FPS OFF 50.0 / ON 60.0 (+20.0%)"))
    assert(#s.queue == 0 and s.values[tasks] == 1 and #s.commands == 6)
end)

test("cancellation, pause, player change and counter errors roll back the OFF window", function()
    for _, reason in ipairs({"cancel", "pause", "change", "clock", "load"}) do
        local s = loadMod()
        s:advance(3000)
        s.keys[8]()
        s:advance(9500)
        assert(s.values[tasks] == 0)
        if reason == "cancel" then s.keys[8]()
        elseif reason == "pause" then s.paused = true
        elseif reason == "change" then s.address = 101
        elseif reason == "clock" then s.brokenClock = true
        else s.load() end
        s:advance(30000)
        assert(s.values[tasks] == 1 and not s:logged("FPS OFF") and #s.queue == 0, reason)
    end
end)

test("losing the pawn during OFF schedules a bounded recovery", function()
    local s = loadMod()
    s:advance(3000)
    s.keys[8]()
    s:advance(9500)
    s.ready = false
    s:advance(5000)
    s.ready = true
    s:advance(5000)
    assert(s.values[tasks] == 1 and not s:logged("FPS OFF") and #s.queue == 0)
end)

test("refusing an OFF command cancels the comparison without reporting a result", function()
    local s = loadMod()
    s:advance(3000)
    s.keys[8]()
    s.rejected[tasks] = true
    s:advance(30000)
    assert(s:logged("Switch failed") and s.values[tasks] == 1 and s.values[batching] == 1)
    assert(not s:logged("FPS OFF") and #s.queue == 0)
end)

test("Ctrl+F7 cancels a running trial and stays off across loads", function()
    local s = loadMod()
    s:advance(3000)
    s.keys[8]()
    s:advance(9000)
    s.keys[7]()
    s.load()
    s:advance(30000)
    assert(s.values[tasks] == 0 and s.values[batching] == 0 and not s:logged("FPS OFF"))
end)

print(("%d tests passed"):format(count))
