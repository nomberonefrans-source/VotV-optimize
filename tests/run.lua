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
local ssr = "r.SSR.Stencil"
local hzb = "r.HZBOcclusion"
local parallelAllowed = {
    ["a.ParallelAnimEvaluation"] = true, ["a.ParallelAnimInterpolation"] = true,
    ["a.ParallelAnimUpdate"] = true, ["a.ParallelBlendPhysics"] = true,
    ["FX.AllowAsyncTick"] = true, ["fx.Niagara.SystemSimulation.ConcurrentGPUTickInit"] = true,
    ["r.AsyncCreateLightPrimitiveInteractions"] = true, ["r.AsyncPipelineCompile"] = true,
    ["r.Cache.UpdatePrimsTaskEnabled"] = true, ["r.OcclusionCullParallelPrimFetch"] = true,
}
local gpuAllowed = {
    ["r.Shadow.UseOctreeForCulling"] = true, ["r.AlsoUseSphereForFrustumCull"] = true,
    ["r.RDG.AsyncCompute"] = true, ["r.TiledDeferredShading"] = true,
    ["r.EnableAsyncComputeTranslucencyLightingVolumeClear"] = true,
    ["r.AllowDepthBoundsTest"] = true,
    ["r.FogUseDepthBounds"] = true,
    ["r.AmbientOcclusion.DepthBoundsTest"] = true,
    ["r.Shadow.CSMDepthBoundsTest"] = true,
    ["r.Shadow.StencilOptimization"] = true,
    ["r.Shadow.LightViewConvexHullCull"] = true,
    ["r.EarlyZSortMasked"] = true,
    ["r.AllowSubPrimitiveQueries"] = true,
    ["r.RDG.CullPasses"] = true,
    ["r.RDG.MergeRenderPasses"] = true,
    [ssr] = true, [hzb] = true,
}

-- Mock the public UE4SS globals used by the entry point. The frame clock
-- advances at two known rates and never depends on the mod's measured result.
local function loadMod(overrides, scene)
    local s = {
        now = 0, frames = 0, queue = {}, keys = {}, lines = {}, hints = {},
        values = { [batching] = 0, [tasks] = 0, [budget] = 150, ["t.MaxFPS"] = 0, ["r.VSync"] = 0 },
        commands = {}, rejected = {}, ready = true, address = 42,
    }
    local thread = false
    local function valid() return true end
    local pc = {
        Pawn = { IsValid = function() return s.ready end }, IsValid = valid,
        GetAddress = function() return s.address end,
    }
    s.pc = pc
    if scene then
        pc.GetWorld = function() return scene.world end
        pc.GetFullName = function() return "PlayerController " .. scene.controller end
        scene.objects[scene.controller] = pc
    end
    local mode = { IsValid = valid }
    mode["Add Hint from Gamemode"] = function(self, line, kind, flag)
        assert(self == mode and kind == 0 and flag == false)
        table.insert(s.hints, line)
    end
    local system = { IsValid = valid }
    function system:GetConsoleVariableFloatValue(name)
        assert(thread and name == "t.MaxFPS")
        if s.noFloat then error("Float getter unavailable") end
        return s.values[name]
    end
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
        Key = { F3 = 3, F5 = 5, F6 = 6, F7 = 7, F8 = 8 }, ModifierKey = { CONTROL = 1 },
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
        FindAllOf = scene and function(name)
            assert(thread)
            scene.scans = scene.scans + 1
            return scene.families[name]
        end,
        StaticFindObject = function(name)
            assert(thread)
            if scene and name:find(":PersistentLevel.", 1, true) then
                scene.lookups = scene.lookups + 1
                return scene.objects[name]
            end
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
            local fps = self.fps and self.fps(self.values, self.now) or (self.values[tasks] == 1 and 60 or 50)
            self.frames = self.frames + (t - self.now) * fps / 1000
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

test("only approved rendering and scheduling switches are allowed", function()
    local p = Profile.new({ drawCache = true, parallelRendering = true, tickTasks = true,
        parallelSystems = true, shadowCacheMB = 256 }, print)
    local seen = {}
    for _, row in ipairs(p.rows) do
        assert(not seen[row.name])
        seen[row.name] = true
        if row.name == "r.TiledDeferredShading.MinimumCount" then
            assert(row.lower and row.target == 24)
        elseif row.scope ~= "base" then
            assert(gpuAllowed[row.name] and row.target == 1, row.name)
        elseif row.group == "parallelSystems" then
            assert(parallelAllowed[row.name] and row.target == 1)
        else
            assert(row.name:match("^r%.Parallel") or row.name:match("^r%.MeshDrawCommands%.")
                or row.name:match("^r%.Shadow%.Cache") or row.name:match("^r%.Defer")
                or row.name:match("^tick%.AllowAsyncTick") or row.name == budget
                or row.name == "r.AllowCachedUniformExpressions" or row.name == "r.RHICmdUseParallelAlgorithms"
                or row.name == "r.RHICmdBalanceParallelLists" or row.name == "r.RHICmdMergeSmallDeferredContexts"
                or row.name == "r.UseParallelGetDynamicMeshElementsTasks", row.name)
        end
    end
    for k in pairs(gpuAllowed) do assert(seen[k], k) end
    for k in pairs(parallelAllowed) do assert(seen[k], k) end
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

test("standard enables depth and stencil work, not HZB, and restores every switch", function()
    local s = loadMod()
    for name in pairs(gpuAllowed) do s.values[name] = 0 end
    s:advance(3000)
    assert(s:logged("Base 2 | GPU 16"))
    for name in pairs(gpuAllowed) do assert(s.values[name] == (name == hzb and 0 or 1), name) end
    s.keys[7]()
    for name in pairs(gpuAllowed) do assert(s.values[name] == 0, name) end
    assert(#s.queue == 0)
end)

test("disabled rendering features stay disabled; forced HZB is never overridden", function()
    local s = loadMod({gpuMode = "hzb"})
    s.values["r.SSR.Quality"], s.values[ssr] = 0, 0
    s.values["r.EarlyZPass"], s.values["r.EarlyZSortMasked"] = 0, 0
    s.values["r.AllowOcclusionQueries"], s.values[hzb] = 0, 0
    s.values["r.AllowSubPrimitiveQueries"] = 0
    s:advance(3000)
    s.keys[6]()
    assert(#s.commands == 2 and #s.queue == 0 and s:logged("No verified GPU changes"))
    s.values["r.AllowOcclusionQueries"], s.values[hzb] = 1, 2
    s.keys[6]()
    assert(s.values["r.AllowSubPrimitiveQueries"] == 1 and s:logged("GPU test 28s"))
    s:advance(28000)
    assert(s.values[hzb] == 2 and #s.queue == 0)
end)

-- Synthetic rates for the three GPU candidates while the original mod is ON.
local function gpuTrial(plain, standard, hierarchical, cfg)
    local s = loadMod(cfg)
    s.values[ssr], s.values[hzb] = 0, 0
    s.fps = function(v)
        if v[tasks] ~= 1 or v[batching] ~= 1 then return 30 end
        if v[hzb] == 1 then return hierarchical end
        if v[ssr] == 1 then return standard end
        return plain
    end
    s:advance(3000)
    s.keys[6]()
    assert(s:logged("GPU test 42s"))
    return s
end

test("GPU-only tuning holds base constant, selects HZB and keeps it across loads", function()
    local s = gpuTrial(60, 65, 72)
    s:advance(42000)
    assert(s:logged("GPU test FPS | off 60.0 | standard 65.0 | hzb 72.0"))
    assert(s:logged("GPU hzb | 60.0 -> 72.0 FPS (+20.0%)") and #s.queue == 0)
    for i = 3, #s.commands do
        assert(not s.commands[i]:find(tasks, 1, true) and not s.commands[i]:find(batching, 1, true))
    end
    s.load()
    s:advance(3000)
    assert(s.values[hzb] == 1 and s.values[ssr] == 1)
    s.keys[8]()
    s:advance(28000)
    assert(s:logged("FPS OFF 30.0 / ON 72.0") and s.values[hzb] == 1)
    s.keys[7]()
    assert(s.values[tasks] == 0 and s.values[ssr] == 0 and s.values[hzb] == 0)
    s.keys[7]()
    assert(s.values[tasks] == 1 and s.values[ssr] == 1 and s.values[hzb] == 1)
end)

test("standard wins when HZB is slower, including manual opt-in from off", function()
    local s = gpuTrial(65, 75, 62, { gpuMode = "off" })
    s:advance(42000)
    assert(s:logged("GPU standard") and s.values[ssr] == 1 and s.values[hzb] == 0)
end)

test("regressions, ties and sub-2% wins revert just GPU changes", function()
    for _, rate in ipairs({75, 100, 101}) do
        local s = gpuTrial(100, rate, rate)
        s:advance(42000)
        assert(s:logged("GPU off") and s.values[tasks] == 1 and s.values[hzb] == 0 and s.values[ssr] == 0)
        s.keys[8]()
        s:advance(28000)
        assert(s:logged("FPS OFF 30.0 / ON 100.0") and s.values[ssr] == 0)
    end
end)

test("a single fast sample cannot win the GPU comparison", function()
    local s = gpuTrial(60, 60, 60)
    s.fps = function(v, now)
        if v[hzb] == 1 then return now < 10000 and 120 or 55 end
        return 60
    end
    s:advance(42000)
    assert(s:logged("GPU off") and s.values[hzb] == 0)
end)

test("two distinct profiles use a shorter trial; rejected options are excluded", function()
    for _, rejected in ipairs({ssr, hzb}) do
        local s = loadMod()
        s.values[ssr], s.values[hzb] = 0, 0
        s.rejected[rejected] = true
        s.fps = function(v) return (v[ssr] == 1 or v[hzb] == 1) and 70 or 60 end
        s:advance(3000)
        s.keys[6]()
        assert(s:logged("GPU test 28s"))
        s:advance(28000)
        assert(s:logged("60.0 -> 70.0 FPS") and #s.queue == 0 and s.values[rejected] == 0)
    end
end)

test("GPU trial cancellation restores the prior mode; Ctrl+F7 exits to all off", function()
    for _, action in ipairs({"cancel", "toggle", "load", "pause", "clock"}) do
        local s = gpuTrial(60, 75, 80, { gpuMode = "hzb" })
        s:advance(16500)
        assert(s.values[hzb] == 0 and s.values[ssr] == 0)
        if action == "cancel" then s.keys[6]()
        elseif action == "toggle" then s.keys[7]()
        elseif action == "load" then s.restart()
        elseif action == "pause" then s.paused = true
        else s.brokenClock = true end
        s:advance(40000)
        local target = action == "toggle" and 0 or 1
        assert(s.values[hzb] == target and s.values[ssr] == target and s.values[tasks] == target, action)
        assert(#s.queue == 0 and not s:logged("-> 80.0 FPS"))
    end
end)

test("foreign edits during an OFF sample abort tuning and are not overwritten", function()
    local s = gpuTrial(60, 70, 75)
    s:advance(16500)
    s.values[ssr] = 2
    s:advance(40000)
    assert(s:logged("Settings changed") and s.values[ssr] == 2 and s.values[hzb] == 0)
    assert(s.values[tasks] == 1 and #s.queue == 0)
end)

test("a blocked HZB restore is reported and retried after loading", function()
    local s = gpuTrial(60, 65, 70)
    s.rejected[hzb] = true
    s:advance(42000)
    assert(s:logged("Switch failed") and s:logged("Check UE4SS.log") and not s:logged("GPU test FPS"))
    s.rejected[hzb] = false
    s.restart()
    s:advance(3000)
    assert(s.values[hzb] == 0 and s.values[ssr] == 1 and s.values[tasks] == 1)
end)

local function withCamera()
    local s = loadMod()
    s.values[ssr], s.values[hzb] = 0, 0
    local pose = { X = 0, Y = 0, Z = 180, Pitch = 0, Yaw = 179 }
    s.pc.PlayerCameraManager = {
        IsValid = function() return true end,
        GetCameraLocation = function() return pose end,
        GetCameraRotation = function() return pose end,
    }
    s:advance(3000)
    s.keys[6]()
    return s, pose
end

test("a changed viewpoint aborts tuning and restores the pre-test mode", function()
    for field, value in pairs({ X = 51, Pitch = 10, Yaw = 160 }) do
        local s, pose = withCamera()
        s:advance(16500)
        pose[field] = value
        s:advance(30000)
        assert(s:logged("Camera moved") and not s:logged("GPU test FPS"))
        assert(s.values[ssr] == 1 and s.values[hzb] == 0)
    end
end)

test("idle motion across the yaw wraparound does not cancel tuning", function()
    local s, pose = withCamera()
    pose.Yaw, pose.Z = -179, 182
    s:advance(42000)
    assert(s:logged("GPU test FPS") and not s:logged("Camera moved"))
end)

local scene = assert(loadfile("tests/props.lua"))(test, loadMod)
assert(loadfile("tests/components.lua"))(test, loadMod, scene, parallelAllowed)
print(("%d tests passed"):format(count))
