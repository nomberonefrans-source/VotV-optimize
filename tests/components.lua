local test, loadMod, scene, parallelAllowed = ...
local bones, widget, particles = "SkeletalMeshComponent", "WidgetComponent", "ParticleSystemComponent"
local function add(map, class)
    map.families[class] = map.families[class] or {}
    local c = map:add(class)
    c.owner = c
    c.templateName = "P_Dust_Motes"
    c.Template = {
        IsValid = function() return true end,
        GetFName = function() return {ToString = function() return c.templateName end} end,
    }
    c.VisibilityBasedAnimTickOption = 0
    function c:GetOwner() return self.owner end
    function c:IsComponentTickEnabled() return self.enabled end
    function c:GetComponentTickInterval() return self.interval end
    function c:SetComponentTickInterval(value)
        if not self.blocked then self.interval, self.writes = value, self.writes + 1 end
    end
    function c:SetActorTickInterval() error("Components do not own actor ticks!") end
    function c:K2_GetComponentLocation() return {X = self.distance, Y = 0, Z = 0} end
    function c:GetNumChildrenComponents() return self.children or 0 end
    function c:GetCollisionEnabled() return self.collision or 0 end
    function c:IsAnyRigidBodyAwake() return self.awake == true end
    function c:GetTickWhenOffscreen() return self.offscreenTick == true end
    function c:GetWidgetSpace() return self.space or 0 end
    function c:IsActive() return not self.inactive end
    return c
end

local function start(map, config)
    local s = loadMod(config or {idleProps = false}, map)
    function s.pc.Pawn:GetAddress() return 4 end
    function s.pc.Pawn:K2_GetActorLocation() return {X = 0, Y = 0, Z = 0} end
    s:advance(11500)
    assert(not s:logged("failed") and not s:logged("Error:"))
    return s
end

test("world optimization works with zero props, reports applied settings and preserves frame caps", function()
    local map = scene()
    local b, ui, fx = add(map, bones), add(map, widget), add(map, particles)
    local s = start(map)
    assert(b.VisibilityBasedAnimTickOption == 1)
    assert(ui.interval == 0.10 and fx.interval == 1/15)
    s.values["t.MaxFPS"], s.values["r.VSync"] = 60, 1
    s.keys[3]()
    assert(s:logged("FPS cap 60 | VSync ON | Anim 1 | FX 1 | UI 1 | Props 0"))
    s.keys[7]()
    assert(b.VisibilityBasedAnimTickOption == 0 and ui.interval == 0 and fx.interval == 0)
    assert(s.values["t.MaxFPS"] == 60 and s.values["r.VSync"] == 1)
    s:advance(3000)
    assert(#s.queue == 0)
end)

test("proximity, visibility and changed safety conditions restore all component types", function()
    local map = scene()
    local b, ui, fx = add(map, bones), add(map, widget), add(map, particles)
    ui.interval, fx.interval = 0.02, 0.04
    local s = start(map)
    b.children, ui.visible, fx.distance = 1, true, 500
    s:advance(200)
    assert(b.VisibilityBasedAnimTickOption == 0 and ui.interval == 0.02 and fx.interval == 0.04)
    b.children, ui.visible, fx.distance = 0, false, 1400
    s:advance(200)
    assert(b.VisibilityBasedAnimTickOption == 1 and ui.interval == 0.1 and fx.interval == 1/15)
    b.awake, ui.offscreenTick, fx.templateName = true, true, "P_Impact"
    s:advance(200)
    assert(b.VisibilityBasedAnimTickOption == 0 and ui.interval == 0.02 and fx.interval == 0.04)
end)

test("skips collision, physics, attached bones, player, protected equipment and transient effects", function()
    local map = scene()
    local excluded = {}
    local function skip(class, key, value)
        local c = add(map,class)
        c[key] = value
        table.insert(excluded,c)
        return c
    end
    skip(bones, "collision", 3)
    skip(bones, "children", 1)
    skip(bones, "awake", true)
    skip(bones, "visible", true)
    skip(bones, "owner", {IsValid = function() return true end,
        IsActorBeingDestroyed = function() return false end, GetAddress = function() return 4 end,
        GetWorld = function() return map.world end})
    skip(widget, "offscreenTick", true)
    skip(widget, "space", 1)
    skip(widget, "enabled", false)
    skip(particles, "collision", 1)
    skip(particles, "templateName", "P_Explosion")
    skip(particles, "templateName", "P_Drain")
    skip(particles, "inactive", true)
    skip(particles, "bAutoDestroy", true)
    local camera = skip(widget, "path", "/Game/maps/map.map:PersistentLevel.Camera_01.Widget")
    map.objects[camera.path] = camera
    local already = add(map, bones)
    already.VisibilityBasedAnimTickOption = 3
    local s = start(map)
    s.keys[3]()
    for _, c in ipairs(excluded) do
        assert(c.writes == 0 and c.VisibilityBasedAnimTickOption == 0)
    end
    assert(already.VisibilityBasedAnimTickOption == 3)
    assert(s:logged("Anim 0 | FX 0 | UI 0 | Props 0"))
end)

test("component owner supplies the world and the FPS limit keeps fractional precision", function()
    local map = scene()
    local fx = add(map, particles)
    fx.templateName = "P_DustMotes"
    fx.owner, fx.GetWorld = map:add(), nil
    local s = start(map)
    assert(fx.interval == 1/15)
    s.values["t.MaxFPS"] = 59.94
    s.keys[3]()
    assert(s:logged("FPS cap 59.94"))
    s.values["t.MaxFPS"], s.noFloat = 90, true
    s.keys[3]()
    assert(s:logged("FPS cap 90"))
end)

test("Ctrl+F8 tests world-only changes without any active CVar differences", function()
    local map = scene()
    local ui = add(map, widget)
    local s = start(map, { idleProps = false, tickTasks = false, drawCache = false,
        parallelRendering = false, parallelSystems = false, gpuMode = "off" })
    s.fps = function() return ui.interval == 0 and 50 or 55 end
    s.keys[8]()
    s:advance(9000)
    assert(ui.interval == 0)
    s:advance(19000)
    assert(s:logged("FPS OFF 50.0 / ON 55.0 (+10.0%)") and ui.interval == 0.1 and #s.commands == 0)
end)

test("Ctrl+F8 drops a world-only comparison when its last candidate becomes visible", function()
    local map = scene()
    local ui = add(map, widget)
    local s = start(map, { idleProps = false, tickTasks = false, drawCache = false,
        parallelRendering = false, parallelSystems = false, gpuMode = "off" })
    s.keys[8]()
    s:advance(9000)
    ui.visible = true
    s:advance(19000)
    assert(ui.interval == 0 and s:logged("comparison cancelled") and not s:logged("FPS OFF"))
    ui.visible = false
    s:advance(200)
    assert(ui.interval == 0.1)
end)

test("props-only and GPU trials keep background systems active; full comparison is cancellable", function()
    local map = scene()
    local ui, obj = add(map, widget), map:add()
    local s = start(map, {idleProps = true})
    s.values["r.HZBOcclusion"] = 0
    for _, key in ipairs({5,6,8}) do
        s.keys[key]()
        s:advance(8000)
        assert(ui.interval == (key == 8 and 0 or 0.1))
        assert(obj.interval == (key == 6 and 0.125 or 0))
        s.keys[key]()
        assert(ui.interval == 0.1 and obj.interval == 0.125)
        s:advance(6000)
    end
end)

test("component changes by another mod survive rescans and shutdown", function()
    local map = scene()
    local b, ui = add(map, bones), add(map, widget)
    local s = start(map)
    b.VisibilityBasedAnimTickOption, ui.interval = 2, 0.20
    s:advance(60000)
    s.keys[7]()
    assert(b.VisibilityBasedAnimTickOption == 2 and ui.interval == 0.20)
end)

test("engine tasks are read back, and light batching only lowers a higher threshold", function()
    local key = "r.TiledDeferredShading.MinimumCount"
    for _, previous in ipairs({0, 16, 80}) do
        local s = loadMod()
        for name in pairs(parallelAllowed) do s.values[name] = 0 end
        s.values[key] = previous
        s:advance(3000)
        for name in pairs(parallelAllowed) do assert(s.values[name] == 1, name) end
        assert(s.values[key] == math.min(previous, 24))
        s.keys[3]()
        assert(s:logged("Active parallelSystems x10"))
        s.keys[7]()
        assert(s.values[key] == previous)
        for name in pairs(parallelAllowed) do assert(s.values[name] == 0, name) end
    end
end)
