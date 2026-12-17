-- Spatial throttling for ordinary VotV clutter. Only change the actor's
-- primary tick interval. Physics, component ticks and rendering stay live.

-- FindAllOf includes subclasses. An exact class check is essential: e.g.
-- actorChipPile_wetConcrete_C has its own drying timer.
local families = { "prop_C", "actorChipPile_C", "trashBitsPile_C" }
local allowed = {
    prop_C = true, prop_garbageBag_C = true, prop_garbBagFold_C = true,
    prop_garbBagRoll_C = true, actorChipPile_C = true, trashBitsPile_C = true,
}
local simpleRows = {
    scrap_plastic = true, scrap_metal = true, scrap_elec = true, scrap_glass = true,
    scrap_rubber = true, scrap_paper = true, scrap_wood = true, scrap_rubble = true,
    paper = true, brick = true, rubble = true, trash = true, garbage = true,
}
-- Even a plain prop can carry a special data-table row.
local protected = {
    "signal", "drive", "tape", "cassette", "disk", "disc", "radar", "radio", "server",
    "dish", "transformer", "computer", "screen", "monitor", "analog", "camera", "cctv",
    "kerf", "event", "trigger", "story", "quest", "drone", "miner", "printer", "charge",
    "battery", "power", "light", "lamp", "electro", "sprinkler", "farm", "plant", "hive",
    "stove", "oven", "cook", "food", "fridge", "fire", "fuel", "explos", "timer", "clock",
    "beacon", "detector", "machine", "generator", "module", "device", "mannequin", "turret",
    "roomba", "filter", "microwave", "chipper", "telescope", "player", "ritual", "portal",
}

local function valid(obj)
    return obj and obj:IsValid()
end

local function plainProp(actor)
    local name = actor.Name:ToString():lower()
    if simpleRows[name] then return true end
    if actor.sleep ~= true or name == "" or name == "none" then return false end
    for _, term in ipairs(protected) do
        if name:find(term, 1, true) then return false end
    end
    return true
end

local function heldByPlayer(pawn)
    local held, grabbed = pawn.holding_actor, pawn.grabbing_actor
    return valid(held) and held:GetAddress(), valid(grabbed) and grabbed:GetAddress()
end

local function checkHands(self, pawn)
    local ok, held, grabbed = pcall(heldByPlayer, pawn)
    self.held, self.grabbed = ok and held, ok and grabbed
end

local function idle(self, actor, entry, pawn)
    if entry.address == self.held or entry.address == self.grabbed then return false end
    if not actor:IsActorTickEnabled() then return false end
    if actor:GetSquaredDistanceTo(pawn) < self.distance2 then return false end
    if actor:WasRecentlyRendered(0.65) ~= false or valid(actor:GetAttachParentActor()) then return false end
    if entry.class == "prop_C" and not plainProp(actor) then return false end
    if actor.burning == true or actor.isBurning == true then return false end
    local mesh = actor.StaticMesh
    if not valid(mesh) then mesh = actor.RootComponent end
    if not valid(mesh) or mesh:IsAnyRigidBodyAwake() ~= false then return false end
    local v = actor:GetVelocity()
    return v.X*v.X + v.Y*v.Y + v.Z*v.Z < 1
end

return function(config)
    if config.idleProps == false then return end
    local radius = math.max(5, math.min(50, tonumber(config.propDistanceMeters) or 8))
    local rate = math.max(5, math.min(30, tonumber(config.propUpdatesPerSecond) or 8))
    return {
        label = "Props", families = families, target = 1 / rate,
        distance2 = (radius * 100)^2, prepare = checkHands, eligible = idle,
        accept = function(actor, item)
            return allowed[item.class] and actor:IsActorTickEnabled()
        end,
        live = function(actor) return not actor:IsActorBeingDestroyed() end,
        read = function(actor) return actor:GetActorTickInterval() end,
        write = function(actor, value) actor:SetActorTickInterval(value) end,
    }
end
