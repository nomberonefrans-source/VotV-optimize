local config = require("VotVOptimizeConfig")
local Profile = require("VotVOptimizeProfile")

local function log(message)
    print("[VotVOptimize] " .. message .. "\n")
end

local profile = Profile.new(config, log)
local enabled = config.autoEnable
local initialized = false
local trial
local loadId = 0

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
    local count, pending = profile:set(ctx, enabled)
    initialized = true
    if pending > 0 or (not enabled and count > 0) then
        notify(ctx, "Incomplete switch. Check UE4SS.log")
    elseif not enabled then
        notify(ctx, "OFF")
    elseif count == 0 then
        notify(ctx, "No changes. Already enabled or unavailable")
    else
        notify(ctx, ("ON | %d settings"):format(count))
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

local function later(ms, callback)
    ExecuteWithDelay(ms, function() inGame(callback) end)
end

local function onLoad()
    loadId = loadId + 1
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

-- Two runs per setting in a symmetric order reduce bias from a gradual change
-- in scene cost. Allow two seconds to settle before each five-second sample.
local order = { true, false, false, true }

local function finish(ctx, message)
    trial = nil
    if ctx then
        local count, pending = profile:set(ctx, enabled)
        if pending > 0 or (enabled and count == 0) then
            message = message .. " | Check UE4SS.log"
        end
    elseif enabled then
        -- A temporary loss of the pawn may not produce a level-load hook.
        onLoad()
    end
    notify(ctx, message)
end

local function step(run, index, measuring)
    if trial ~= run then return end
    local ctx = context()
    if not ctx or ctx.pc:GetAddress() ~= run.player or ctx.game:IsGamePaused(ctx.pc) then
        finish(ctx, "Comparison cancelled (pause or level change)")
        return
    end

    local on = order[index]
    local count, pending = profile:set(ctx, on)
    if pending ~= 0 or count ~= (on and run.count or 0) then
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
    local sample = run[on]
    sample.frames = sample.frames + drawn
    sample.seconds = sample.seconds + elapsed
    log(("Sample %d %s %.1f FPS"):format(index, on and "ON" or "OFF", drawn / elapsed))

    if index < #order then
        local nextOn = order[index + 1]
        local active, unverified = profile:set(ctx, nextOn)
        if unverified ~= 0 or active ~= (nextOn and run.count or 0) then
            finish(ctx, "Switch failed, comparison cancelled")
            return
        end
        later(2000, function() step(run, index + 1, false) end)
    else
        local offFPS = run[false].frames / run[false].seconds
        local onFPS = run[true].frames / run[true].seconds
        finish(ctx, ("FPS OFF %.1f / ON %.1f (%+.1f%%)"):format(offFPS, onFPS, 100 * (onFPS / offFPS - 1)))
    end
end

local function compare()
    local ctx = context()
    if trial then
        finish(ctx, "Comparison cancelled")
        return
    end
    if not ctx or not enabled or ctx.game:IsGamePaused(ctx.pc) then
        notify(ctx, "Enable with Ctrl+F7 and unpause first")
        return
    end
    local count, pending = profile:set(ctx, true)
    initialized = true
    if count == 0 or pending > 0 then
        notify(ctx, "No verified profile to compare")
        return
    end
    -- Check that both counters exist before scheduling any switches.
    assert(type(ctx.system:GetFrameCount()) == "number", "Frame counter unavailable")
    assert(type(ctx.game:GetRealTimeSeconds(ctx.pc)) == "number", "Game clock unavailable")
    local run = {
        player = ctx.pc:GetAddress(), count = count,
        [true] = { frames = 0, seconds = 0 },
        [false] = { frames = 0, seconds = 0 },
    }
    trial = run
    notify(ctx, "FPS test 28s | Keep still | Ctrl+F8 to cancel")
    later(2000, function() step(run, 1, false) end)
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
    bind(Key.F7, toggle)
    bind(Key.F8, compare)
end
local gameHook = pcall(RegisterInitGameStatePostHook, onLoad)
local playerHook = pcall(RegisterHook, "/Script/Engine.PlayerController:ClientRestart", onLoad)
if not gameHook and not playerHook then log("No load hooks available. Use Ctrl+F7 after loading") end
onLoad()
log("Loaded | Ctrl+F7 toggle | Ctrl+F8 FPS test")
