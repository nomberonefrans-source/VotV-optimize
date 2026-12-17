-- Spatial throttling for ordinary VotV clutter. Only change the actor's
-- primary tick interval. Physics, component ticks and rendering stay live.
local Props = {}
Props.__index = Props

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

local function identity(obj)
    local class, path = obj:GetFullName():match("^(%S+) (.+)$")
    if not path then return end
    return { class = class, path = path, address = obj:GetAddress() }
end

-- Never keep borrowed UE4SS userdata across timers or level changes. Check
-- both the path and the instance, including when undoing a previous write.
local function resolve(self, entry)
    local object = self.lookup(entry.path)
    if valid(object) and object:GetAddress() == entry.address then return object end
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

local function same(a, b)
    return math.abs(a - b) < 0.00001
end

local function update(self, entry, pawn, restore)
    if entry.retired or (restore and not entry.original) then return end
    local actor = resolve(self, entry)
    if not actor or actor:IsActorBeingDestroyed() then
        entry.retired, entry.original = true, nil
        return
    end
    local interval = actor:GetActorTickInterval()
    if entry.original and not same(interval, self.interval) then
        -- Another mod or the game took over. Do not keep fighting it.
        entry.retired, entry.original = true, nil
        return
    end
    if not entry.original and (interval < 0 or interval >= self.interval) then return end
    if not restore and idle(self, actor, entry, pawn) then
        if not entry.original then
            entry.original = interval
            actor:SetActorTickInterval(self.interval)
            if not same(actor:GetActorTickInterval(), self.interval) then
                entry.original, entry.retired = nil, true
            end
        end
    elseif entry.original then
        actor:SetActorTickInterval(entry.original)
        if same(actor:GetActorTickInterval(), entry.original) then entry.original = nil end
    end
end

local function visit(self, entry, pawn, restore)
    local ok, err = pcall(update, self, entry, pawn, restore)
    if not ok then
        if entry.original then pcall(update, self, entry, nil, true) end
        if not entry.original then entry.retired = true end
        if not self.warned then self.log("Prop check failed: " .. tostring(err)) end
        self.warned = true
    end
end

function Props.new(config, log, findAll, lookup)
    local radius = math.max(5, math.min(50, tonumber(config.propDistanceMeters) or 8))
    local rate = math.max(5, math.min(30, tonumber(config.propUpdatesPerSecond) or 8))
    return setmetatable({
        supported = config.idleProps ~= false and type(findAll) == "function" and type(lookup) == "function",
        findAll = findAll, lookup = lookup, log = log, entries = {}, cursor = 1,
        interval = 1 / rate, distance2 = (radius * 100)^2,
    }, Props)
end

function Props:count()
    local active, candidates = 0, 0
    for _, entry in ipairs(self.entries) do
        if entry.original then active = active + 1 end
        if not entry.retired then candidates = candidates + 1 end
    end
    return active, candidates
end

function Props:report()
    local active, candidates = self:count()
    local line = ("Props %d/%d throttled"):format(active, candidates)
    local inspected = 0
    for _, number in pairs(self.inspections or {}) do inspected = inspected + number end
    self.log(line .. (" | inspected %d | interval %.3fs"):format(inspected, self.interval))
    local counts = {}
    for _, entry in ipairs(self.entries) do
        if entry.original then counts[entry.class] = (counts[entry.class] or 0) + 1 end
    end
    for class, count in pairs(counts) do self.log(("Throttled %s x%d"):format(class, count)) end
    return line
end

function Props:bind(ctx)
    if not self.supported then return false end
    local controller = identity(ctx.pc)
    if not controller then return false end
    local world = ctx.pc:GetWorld():GetAddress()
    if world ~= self.world then
        self.entries, self.cursor, self.ready, self.warned = {}, 1, false, false
        self.inspections = {}
        self.world = world
    end
    self.controller = controller
    return true
end

-- Index a single family during normal play. Scan all three on explicit
-- comparison so newly spawned items can participate without a long wait.
local function inspect(self, actor, old, family)
    if not valid(actor) then return end
    local item = identity(actor)
    if not item or not allowed[item.class] then return end
    if actor:GetWorld():GetAddress() ~= self.world then return end
    local previous = old[item.path]
    if previous and previous.address == item.address then return previous end
    item.family = family
    if actor:IsActorTickEnabled() then return item end
end

function Props:scan(only)
    local old, found, entries = {}, {}, {}
    for _, entry in ipairs(self.entries) do old[entry.path] = entry end
    for _, family in ipairs(only and {only} or families) do
        local ok, list = pcall(self.findAll, family)
        if not ok then
            self.log("Cannot enumerate " .. family .. ": " .. tostring(list))
        else
            self.inspections[family] = list and #list or 0
            for _, actor in ipairs(list or {}) do
                local success, entry = pcall(inspect, self, actor, old, family)
                if not success and not self.warned then
                    self.log("Prop discovery failed: " .. tostring(entry))
                    self.warned = true
                end
                if success and entry and not found[entry.path] then
                    found[entry.path] = true
                    entries[#entries + 1] = entry
                end
            end
        end
    end
    for _, entry in ipairs(self.entries) do
        if not found[entry.path] and (entry.original or (only and only ~= entry.family)) then
            entries[#entries + 1] = entry
        end
    end
    self.entries, self.ready = entries, true
    self.byAddress = {}
    for _, entry in ipairs(entries) do self.byAddress[entry.address] = entry end
    if self.cursor > #entries then self.cursor = 1 end
end

-- Synchronous restore at manual toggles and test boundaries. Re-enable
-- before the two-second warmup so neither measured interval includes it.
function Props:set(on)
    self.on = on and self.supported
    if not self.ready then return true end
    local pc = self.on and resolve(self, self.controller)
    local pawn = pc and pc.Pawn
    if self.on and not valid(pawn) then return false end
    if self.on then checkHands(self, pawn) end
    for _, entry in ipairs(self.entries) do visit(self, entry, pawn, not self.on) end
    return self.on or self:count() == 0
end

function Props:batch()
    if not self.on or not self.ready then return end
    local pc = resolve(self, self.controller)
    local pawn = pc and pc.Pawn
    if not valid(pawn) then
        if self:count() > 0 then
            for _, entry in ipairs(self.entries) do visit(self, entry, nil, true) end
        end
        return
    end
    checkHands(self, pawn)
    -- A large save can span many batches. Give a grabbed object its
    -- original interval without waiting for the round-robin cursor.
    local held, grabbed = self.byAddress[self.held], self.byAddress[self.grabbed]
    if held and held.original then visit(self, held, pawn, true) end
    if grabbed and grabbed.original then visit(self, grabbed, pawn, true) end
    local n = #self.entries
    for _ = 1, math.min(32, n) do
        visit(self, self.entries[self.cursor], pawn, false)
        self.cursor = self.cursor % n + 1
    end
end

function Props:suspend()
    self.generation = (self.generation or 0) + 1
    self.on = false
end

-- Schedule the next batch only after the current one ran on the game thread.
-- A loading screen cannot build up a backlog of callbacks.
function Props:start(ctx, enabled, later, comparing)
    self:suspend()
    if not self.supported then return true end
    if not enabled then return self:set(false) end
    if not self:bind(ctx) then return false end
    if not self:set(true) then return false end
    local id = self.generation
    local remaining, scans = 0, 0
    local checked, reported = 0, false
    local function tick()
        if id ~= self.generation then return end
        if remaining <= 0 and not comparing() then
            self:scan(families[scans % #families + 1])
            scans = scans + 1
            remaining = scans < #families and 240 or 15000
        end
        self:batch()
        if not reported and scans >= #families and not comparing() then
            checked = checked + 32
            if checked >= #self.entries then
                self:report()
                reported = true
            end
        end
        local delay = (#self.entries > 0 or scans < #families) and 120 or 2000
        remaining = remaining - delay
        later(delay, tick)
    end
    later(self.ready and 120 or 6000, tick)
    return true
end

return Props
