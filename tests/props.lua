local test, loadMod = ...
local prefix = "/Game/maps/test.test:PersistentLevel."

local function scene()
    local map = {
        world = { GetAddress = function() return 77 end }, objects = {}, scans = 0, lookups = 0,
        families = { prop_C = {}, actorChipPile_C = {}, trashBitsPile_C = {} },
        controller = prefix .. "PlayerController_0", sequence = 1000,
    }
    function map:add(class, row, family)
        class = class or "prop_C"
        family = family or (self.families[class] and class or "prop_C")
        self.sequence = self.sequence + 1
        local obj = {
            interval = 0, enabled = true, world = self.world, address = self.sequence, writes = 0,
            row = row or "scrap_wood", distance = 1500, speed = 0,
            path = prefix .. class .. "_" .. self.sequence,
        }
        function obj:IsValid() return not self.destroyed end
        function obj:IsActorBeingDestroyed() return self.destroyed or false end
        function obj:GetFullName() return class .. " " .. self.path end
        function obj:GetAddress() return self.address end
        function obj:GetWorld() return self.world end
        function obj:IsActorTickEnabled() return self.enabled end
        function obj:GetActorTickInterval() return self.interval end
        function obj:SetActorTickInterval(value)
            self.writes = self.writes + 1
            if not self.blocked then self.interval = value end
        end
        function obj:GetSquaredDistanceTo(pawn) assert(pawn:IsValid()) return self.distance^2 end
        function obj:WasRecentlyRendered(seconds) assert(seconds > 0) return self.visible or false end
        function obj:GetAttachParentActor() return self.parent end
        function obj:GetVelocity() return { X = self.speed, Y = 0, Z = 0 } end
        obj.Name = { ToString = function() return obj.row end }
        obj.StaticMesh = {
            IsValid = function() return true end,
            IsAnyRigidBodyAwake = function() return obj.awake or false end,
        }
        self.objects[obj.path] = obj
        table.insert(self.families[family], obj)
        return obj
    end
    return map
end

test("only allowed VotV classes in the current world get slower ticks", function()
    local map = scene()
    local pile, bag, scrap = map:add("actorChipPile_C"), map:add("prop_garbageBag_C"), map:add()
    local ignored = {
        map:add("prop_kerfurOmega_0_C"), map:add("prop_drive_C"), map:add("prop_food_C"),
        map:add("actorChipPile_wetConcrete_C", nil, "actorChipPile_C"),
        map:add("prop_garbageClump_C"), map:add("prop_C", "signalDrive"),
        map:add("prop_C", "radar"), map:add("prop_C", "event_trigger"),
    }
    for _, obj in ipairs(ignored) do obj.sleep = true end
    local foreign, disabled, alreadySlow, unknown = map:add(), map:add(), map:add(), map:add("prop_C", "other")
    foreign.world = { GetAddress = function() return 45 end }
    disabled.enabled, alreadySlow.interval = false, 0.3
    local s = loadMod(nil, map)
    s:advance(8900)
    assert(map.scans == 0 and scrap.interval == 0)
    s:advance(2000)
    for _, obj in ipairs({pile, bag, scrap}) do assert(obj.interval == 0.125 and obj.writes == 1) end
    for _, obj in ipairs(ignored) do assert(obj.writes == 0) end
    assert(foreign.writes + disabled.writes + alreadySlow.writes + unknown.writes == 0)
    assert(not s:logged("Error:"))
end)

test("distance, motion, rendering, attachment, heat and player interaction restore original ticks", function()
    local map = scene()
    local obj = map:add()
    obj.interval = 0.025
    local s = loadMod(nil, map)
    s:advance(10000)
    for _, condition in ipairs({
        { obj, "visible", true }, { obj, "distance", 300 }, { obj, "speed", 25 },
        { obj, "awake", true }, { obj, "burning", true }, { obj, "enabled", false },
        { obj, "parent", s.pc }, { s.pc.Pawn, "grabbing_actor", obj }, { s.pc.Pawn, "holding_actor", obj },
    }) do
        local tableRef, key, value = table.unpack(condition)
        local previous = tableRef[key]
        tableRef[key] = value
        s:advance(250)
        assert(obj.interval == 0.025, key)
        tableRef[key] = previous
        s:advance(250)
        assert(obj.interval == 0.125, key)
    end
    s.keys[7]()
    s:advance(1000)
    assert(obj.interval == 0.025 and #s.queue == 0)
end)

test("props-only comparison holds all rendering settings fixed and counts actual writes", function()
    local map = scene()
    local a, b, c = map:add(), map:add(), map:add()
    b.visible, c.blocked = true, true
    local s = loadMod(nil, map)
    s.fps = function() return a.interval == 0 and 50 or 60 end
    s:advance(10000)
    local writes = #s.commands
    s.keys[5]()
    assert(s:logged("Props 1/2 throttled") and s:logged("inspected 3"))
    s:advance(8000)
    assert(a.interval == 0)
    s:advance(20000)
    assert(s:logged("Props 1 | FPS OFF 50.0 / ON 60.0 (+20.0%)"))
    assert(a.interval == 0.125 and #s.commands == writes)
    assert(not s:logged("Error:"))
end)

test("props alone support a full comparison when CVars are already enabled", function()
    local map = scene()
    local obj = map:add()
    local s = loadMod({drawCache = false, tickTasks = false, parallelRendering = false, gpuMode = "off"}, map)
    s:advance(3000)
    s.keys[8]()
    s:advance(8000)
    assert(obj.interval == 0)
    s:advance(20000)
    assert(obj.interval == 0.125 and s:logged("FPS OFF") and #s.commands == 0)
end)

test("no eligible objects, opt-out and unsupported API do not report a fake speedup", function()
    local map = scene()
    map:add().visible = true
    local s = loadMod(nil, map)
    s:advance(3000)
    s.keys[5]()
    assert(s:logged("No idle props to compare") and not s:logged("FPS OFF"))
    local disabled = loadMod({idleProps = false, backgroundAnimations = false,
        backgroundWidgets = false, backgroundParticles = false}, scene())
    disabled:advance(10000)
    disabled.keys[5]()
    assert(disabled:logged("Idle props disabled") and #disabled.queue == 0)
    local unsupported = loadMod()
    unsupported:advance(3000)
    unsupported.keys[5]()
    assert(unsupported:logged("API unavailable"))
end)

test("external changes, destruction and reused paths are respected", function()
    local map = scene()
    local a, b, c = map:add(), map:add(), map:add()
    local s = loadMod(nil, map)
    s:advance(10000)
    a.interval = 0.04
    b.destroyed = true
    local replacement = map:add()
    replacement.interval = c.interval
    map.objects[c.path] = replacement
    s:advance(1000)
    s.keys[7]()
    assert(a.writes == 1 and a.interval == 0.04 and b.writes == 1 and replacement.writes == 0)
end)

test("bounded batches, no duplicate loops after loads, rediscovery preserves the original value", function()
    local map = scene()
    local first = map:add()
    for _ = 2, 1000 do map:add() end
    local s = loadMod({backgroundAnimations = false, backgroundWidgets = false, backgroundParticles = false}, map)
    s.load()
    s.restart()
    s:advance(9000)
    assert(map.scans == 1 and map.lookups <= 34 and first.interval == 0.125)
    s:advance(5000)
    local last = map.families.prop_C[1000]
    assert(last.interval == 0.125 and #s.queue == 1 and map.scans == 3)
    assert(s:logged("Throttled prop_C x1000"))
    s.pc.Pawn.grabbing_actor = last
    s:advance(120)
    assert(last.interval == 0)
    s.pc.Pawn.grabbing_actor = nil
    local extra = map:add()
    s:advance(50000)
    assert(extra.interval == 0.125 and #s.queue == 1 and first.writes == 1)
    s.keys[7]()
    assert(first.interval == 0 and extra.interval == 0)
end)

test("config limits and unusable actor data fail safely", function()
    local map = scene()
    local ordinary, near, bad, missing = map:add(), map:add(), map:add(), map:add()
    near.distance, bad.StaticMesh, missing.WasRecentlyRendered = 799, nil, function() return nil end
    local s = loadMod({propUpdatesPerSecond = 1, propDistanceMeters = 8}, map)
    s:advance(10000)
    assert(ordinary.interval == 0.2 and near.writes == 0 and bad.writes == 0 and missing.writes == 0)
    ordinary.GetVelocity = function() error("engine failed") end
    s:advance(240)
    assert(ordinary.interval == 0 and s:logged("Prop check failed"))
end)

test("a blocked restore cancels the benchmark instead of producing invalid FPS data", function()
    local map = scene()
    local obj = map:add()
    local s = loadMod(nil, map)
    s:advance(10000)
    s.keys[5]()
    obj.blocked = true
    s:advance(29000)
    assert(s:logged("Switch failed") and not s:logged("FPS OFF") and obj.interval == 0.125)
    obj.blocked = false
    s.keys[7]()
    assert(obj.interval == 0)
end)

test("trial cancellation, pause, clock failure and reload recover actor state", function()
    for _, reason in ipairs({"cancel", "pause", "clock", "reload", "toggle"}) do
        local map = scene()
        local obj = map:add()
        local s = loadMod(nil, map)
        s:advance(10000)
        s.keys[5]()
        s:advance(8100)
        assert(obj.interval == 0)
        if reason == "cancel" then s.keys[5]()
        elseif reason == "pause" then s.paused = true
        elseif reason == "clock" then s.brokenClock = true
        elseif reason == "toggle" then s.keys[7]()
        else s.restart() end
        s:advance(30000)
        assert(obj.interval == (reason == "toggle" and 0 or 0.125) and not s:logged("FPS OFF"), reason)
    end
end)

test("losing the pawn restores intervals and new worlds have independent state", function()
    local map = scene()
    local obj = map:add()
    local s = loadMod(nil, map)
    s:advance(11000)
    s.ready = false
    s:advance(300)
    assert(obj.interval == 0)
    s.ready = true
    s:advance(300)
    assert(obj.interval == 0.125)
    map.world = { GetAddress = function() return 78 end }
    local fresh = map:add()
    s.load()
    s:advance(10000)
    s.keys[7]()
    assert(fresh.writes == 2 and obj.writes == 3)
end)

return scene
