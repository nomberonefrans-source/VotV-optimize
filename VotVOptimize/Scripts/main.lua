local config = require("VotVOptimizeConfig")
local Profile = require("VotVOptimizeProfile")
local Trial = require("VotVOptimizeTrial")
local World = require("VotVOptimizeWorld")

local function log(message)
    print("[VotVOptimize] " .. message .. "\n")
end

local profile = Profile.new(config, log)
local world = World.new(config, log, FindAllOf, StaticFindObject)
local enabled = config.autoEnable
local gpuMode = config.gpuMode
if gpuMode ~= "off" and gpuMode ~= "hzb" then gpuMode = "standard" end
local initialized = false
local trial
local loadId = 0
local later

local function comparing()
    return trial ~= nil
end

local function valid(obj)
    return obj and obj:IsValid()
end

-- Never retain a UE object in a timer. A save can be unloaded at any point.
local function context()
    local pc = FindFirstOf("PlayerController")
    if not valid(pc) or not valid(pc.Pawn) then return end
    local system = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    local game = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    if not valid(system) or not valid(game) then return end
    local mode = game:GetGameMode(pc)
    if valid(mode) and mode.isInMainMenu == true then return end
    return { pc = pc, game = game, system = system, mode = mode }
end

local function notify(ctx, message)
    log(message)
    if not config.hints or not ctx or not valid(ctx.mode) then return end
    -- The hint function varies between VotV builds. The log is always available.
    pcall(function()
        ctx.mode["Add Hint from Gamemode"](ctx.mode, FText("VotV Optimize | " .. message), 0, false)
    end)
end

local function apply(ctx)
    local state = profile:set(ctx, enabled, gpuMode)
    local ok, started = pcall(world.start, world, ctx, enabled, later, comparing)
    if not ok then log("World startup failed: " .. tostring(started)) end
    initialized = true
    if not ok or not started or state.pending > 0 or (not enabled and state.total > 0) then
        notify(ctx, "Incomplete switch. Check UE4SS.log")
    elseif not enabled then
        notify(ctx, "OFF")
    elseif state.total == 0 and not world.on then
        notify(ctx, "No changes. Already enabled or unavailable")
    else
        local hint = " | Ctrl+F3 status | Ctrl+F8 FPS"
        notify(ctx, ("ON | Base %d | GPU %d"):format(state.base, state.gpu + state.hzb) .. hint)
    end
end

local function inGame(callback)
    ExecuteInGameThread(function()
        local ok, err = pcall(callback)
        if ok then return end
        log("Error: " .. tostring(err))
        if trial then
            trial = nil
            local recovered, failure = pcall(function()
                local ctx = context()
                if ctx then apply(ctx) end
            end)
            if not recovered then log("Recovery failed: " .. tostring(failure)) end
        end
    end)
end

later = function(ms, callback)
    ExecuteWithDelay(ms, function() inGame(callback) end)
end

local function onLoad()
    loadId = loadId + 1
    world:suspend()
    local id = loadId
    if trial then
        trial = nil
        log("Comparison cancelled on level change")
    end
    local function ready(attempt)
        if id ~= loadId or trial then return end
        local ctx = context()
        if ctx then
            apply(ctx)
        elseif attempt < 5 then
            later(2000, function() ready(attempt + 1) end)
        else
            log("Waiting for a player. Ctrl+F7 can retry after loading")
        end
    end
    later(3000, function() ready(1) end)
end

local function finish(ctx, message, winner)
    local run = trial
    trial = nil
    if ctx then
        if world.supported and enabled and (not world.on or not world.propsOn) then
            if world:bind(ctx) then world:set(true) end
        end
        if winner then
            local state = profile:set(ctx, enabled, winner.mode)
            if run:matches(state, winner) then
                gpuMode = winner.mode
                return notify(ctx, message)
            end
            message = "Could not apply GPU result, restoring previous mode"
        end
        local state = profile:set(ctx, enabled, gpuMode)
        if state.pending > 0 or (enabled and state.total == 0 and world:count() == 0) then
            message = message .. " | Check UE4SS.log"
        end
    elseif enabled then
        -- A temporary loss of the pawn may not produce a level-load hook.
        onLoad()
    end
    notify(ctx, message)
end

local function switch(ctx, run, sample)
    if world.supported and (sample.enabled ~= world.on or sample.propsOn ~= world.propsOn) then
        if not world:set(sample.enabled, sample.propsOn) then return false end
    end
    if run.propsOnly and sample.propsOn and world:count("Props") == 0 then return false end
    local state = profile:set(ctx, sample.enabled, sample.mode)
    -- A world-only comparison loses its reference if the last eligible
    -- component disappears or becomes visible during the OFF samples.
    if not run.tuning and sample.enabled and state.total == 0 and world:count() == 0 then return false end
    return run:matches(state, sample)
end

-- Snapshot numbers only. Some VotV builds do not expose a camera manager.
local function cameraView(pc)
    local ok, view = pcall(function()
        local camera = pc.PlayerCameraManager
        if not valid(camera) then return end
        local location = camera:GetCameraLocation()
        local x, y, z = location.X, location.Y, location.Z
        local rotation = camera:GetCameraRotation()
        local yaw, pitch = rotation.Yaw, rotation.Pitch
        if x and y and z and yaw and pitch then
            return { x = x, y = y, z = z, yaw = yaw, pitch = pitch }
        end
    end)
    if ok then return view end
end

local function changedView(start, pc)
    if not start then return false end
    local now = cameraView(pc)
    if not now then return true end
    local distance2 = (now.x - start.x)^2 + (now.y - start.y)^2 + (now.z - start.z)^2
    local yaw = (now.yaw - start.yaw + 180) % 360 - 180
    local pitch = (now.pitch - start.pitch + 180) % 360 - 180
    return distance2 > 50^2 or math.abs(yaw) > 8 or math.abs(pitch) > 8
end

local function step(run, index, measuring)
    if trial ~= run then return end
    local ctx = context()
    if not ctx or ctx.pc:GetAddress() ~= run.player or ctx.game:IsGamePaused(ctx.pc) then
        finish(ctx, "Comparison cancelled (pause or level change)")
        return
    end
    if changedView(run.view, ctx.pc) then
        finish(ctx, "Camera moved, comparison cancelled")
        return
    end
    local sample = run.order[index]
    if not switch(ctx, run, sample) then
        finish(ctx, "Settings changed, comparison cancelled")
        return
    end
    local frames = ctx.system:GetFrameCount()
    local seconds = ctx.game:GetRealTimeSeconds(ctx.pc)
    if not measuring then
        run.frames, run.seconds = frames, seconds
        later(5000, function() step(run, index, true) end)
        return
    end

    local elapsed, drawn = seconds - run.seconds, frames - run.frames
    if elapsed < 4 or elapsed > 8 or drawn <= 0 then
        finish(ctx, "Invalid timing, comparison cancelled")
        return
    end
    run:record(index, drawn, elapsed)
    log(("Sample %d %s %.1f FPS"):format(index, sample.label, drawn / elapsed))

    local nextSample = run.order[index + 1]
    if nextSample then
        if not switch(ctx, run, nextSample) then
            finish(ctx, "Switch failed, comparison cancelled")
            return
        end
        later(2000, function() step(run, index + 1, false) end)
    else
        if run.tuning then log(run:summary()) end
        finish(ctx, run:result())
    end
end

local function compare(tuning, propsOnly)
    local ctx = context()
    if trial then
        finish(ctx, "Comparison cancelled")
        return
    end
    if not ctx or not enabled or ctx.game:IsGamePaused(ctx.pc) then
        notify(ctx, "Enable with Ctrl+F7 and unpause first")
        return
    end
    -- Probe counters before any temporary profile change.
    assert(type(ctx.system:GetFrameCount()) == "number", "Frame counter unavailable")
    assert(type(ctx.game:GetRealTimeSeconds(ctx.pc)) == "number", "Game clock unavailable")
    local player = ctx.pc:GetAddress()
    if propsOnly and (not world.supported or not world.props) then
        return notify(ctx, "Idle props disabled or UE4SS API unavailable")
    end
    if world.supported then
        if not world.on or not initialized then world:start(ctx, true, later, comparing) end
        if not tuning and world.on then
            world:scan()
            world:set(true)
        end
    end
    local initial = profile:set(ctx, true, tuning and "hzb" or gpuMode)
    initial.props = world:count("Props")
    initial.world = world:count()
    initialized = true
    if propsOnly and initial.props == 0 then
        return notify(ctx, world:report(true) .. " | No idle props to compare")
    end
    if not tuning and not propsOnly then log(profile:report(ctx) .. " | " .. world:report()) end
    local run = Trial.new(tuning, gpuMode, initial, propsOnly)
    if not run then
        finish(ctx, tuning and "No verified GPU changes to compare" or "No verified profile to compare")
        return
    end
    trial = run
    run.player = player
    run.view = cameraView(ctx.pc)
    local label = propsOnly and world:report(true) or (tuning and "GPU test" or "FPS test")
    local key = propsOnly and "F5" or (tuning and "F6" or "F8")
    notify(ctx, ("%s %ds | Keep still | Ctrl+%s to cancel"):format(label, #run.order * 7, key))
    later(2000, function() step(run, 1, false) end)
end

local function status()
    local ctx = context()
    if not ctx then return log("Load a save first") end
    if trial then return log("Status deferred until the test finishes") end
    if not enabled then return notify(ctx, "OFF | Ctrl+F7 to enable") end
    if not initialized then apply(ctx) end
    if world.on then
        world:scan()
        world:set(true)
    end
    notify(ctx, profile:report(ctx) .. " | " .. world:report())
end

local function toggle()
    local ctx = context()
    if not ctx then return log("Load a save first") end
    loadId = loadId + 1
    trial = nil
    enabled = not (initialized and enabled)
    apply(ctx)
end

local function bind(key, callback)
    local ok, err = pcall(RegisterKeyBind, key, { ModifierKey.CONTROL }, function() inGame(callback) end)
    if not ok then log("Key bind failed: " .. tostring(err)) end
end

if Key and ModifierKey then
    bind(Key.F3, status)
    bind(Key.F5, function() compare(false, true) end)
    bind(Key.F6, function() compare(true) end)
    bind(Key.F7, toggle)
    bind(Key.F8, function() compare(false) end)
end
local gameHook = pcall(RegisterInitGameStatePostHook, onLoad)
local playerHook = pcall(RegisterHook, "/Script/Engine.PlayerController:ClientRestart", onLoad)
if not gameHook and not playerHook then log("No load hooks available. Use Ctrl+F7 after loading") end
onLoad()
log("Loaded | Ctrl+F3 status | Ctrl+F5 props | Ctrl+F6 GPU | Ctrl+F7 toggle | Ctrl+F8 FPS")
