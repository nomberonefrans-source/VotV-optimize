-- Shared game-thread scheduler for independent groups of actors and components.
-- Store only paths, addresses and scalar settings between callbacks.
local makeProps = require("VotVOptimizeProps")
local makeComponents = require("VotVOptimizeComponents")
local World = {}
World.__index = World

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

local function same(a, b)
    return math.abs(a - b) < 0.00001
end

local function update(self, entry, pawn, restore)
    if entry.retired or (restore and not entry.original) then return end
    local obj = resolve(self, entry)
    local rule = entry.rule
    if not obj or (rule.live and not rule.live(obj)) then
        entry.retired, entry.original = true, nil
        return
    end
    local current = rule.read(obj)
    if entry.original and not same(current, rule.target) then
        -- The game or another mod took over.
        entry.retired, entry.original = true, nil
        return
    end
    if not entry.original and (current < 0 or current >= rule.target) then return end
    if not restore and rule.eligible(rule, obj, entry, pawn) then
        if not entry.original then
            entry.original = current
            rule.write(obj, rule.target)
            if not same(rule.read(obj), rule.target) then
                entry.original, entry.retired = nil, true
            end
        end
    elseif entry.original then
        rule.write(obj, entry.original)
        if same(rule.read(obj), entry.original) then entry.original = nil end
    end
end

local function visit(self, entry, pawn, restore)
    if entry.rule == self.props and not self.propsOn then restore = true end
    local ok, err = pcall(update, self, entry, pawn, restore)
    if not ok then
        if entry.original then pcall(update, self, entry, nil, true) end
        if not entry.original then entry.retired = true end
        if not self.warned[entry.family] then
            local group = entry.rule == self.props and "Prop" or entry.family
            self.log(group .. " check failed: " .. tostring(err))
            self.warned[entry.family] = true
        end
    end
end

function World.new(config, log, findAll, lookup)
    local props = makeProps(config)
    local families, rules = {}, {}
    local function register(rule)
        for _, class in ipairs(rule.families) do
            rules[class] = rule
            families[#families + 1] = class
        end
    end
    for _, component in ipairs(makeComponents(config)) do register(component) end
    if props then register(props) end
    return setmetatable({
        supported = #families > 0 and type(findAll) == "function" and type(lookup) == "function",
        props = props, families = families, rules = rules, warned = {},
        findAll = findAll, lookup = lookup, log = log, entries = {}, cursor = 1,
    }, World)
end

function World:count(group)
    local active, candidates = 0, 0
    for _, entry in ipairs(self.entries) do
        if not group or entry.rule.label == group then
            if entry.original then active = active + 1 end
            if not entry.retired then candidates = candidates + 1 end
        end
    end
    return active, candidates
end

function World:report(propsOnly)
    local active, candidates = self:count("Props")
    local line = ("Props %d/%d throttled"):format(active, candidates)
    local inspected, counts = 0, {}
    for family, number in pairs(self.inspections or {}) do
        local rule = self.rules[family]
        if rule == self.props then
            inspected = inspected + number
        elseif not propsOnly then
            local numberActive, tracked = self:count(rule.label)
            self.log(("%s | inspected %d | eligible %d | changed %d"):format(family, number, tracked, numberActive))
        end
    end
    if self.props then
        self.log(line .. (" | inspected %d | interval %.3fs"):format(inspected, self.props.target))
        for _, entry in ipairs(self.entries) do
            if entry.rule == self.props and entry.original then counts[entry.class] = (counts[entry.class] or 0) + 1 end
        end
        for class, count in pairs(counts) do self.log(("Throttled %s x%d"):format(class, count)) end
    end
    if propsOnly then return line end
    return ("Anim %d | FX %d | UI %d | Props %d"):format(self:count("Anim"), self:count("FX"), self:count("UI"), active)
end

function World:bind(ctx)
    if not self.supported then return false end
    local controller = identity(ctx.pc)
    if not controller then return false end
    local world = ctx.pc:GetWorld():GetAddress()
    if world ~= self.world then
        self.entries, self.cursor, self.ready, self.warned = {}, 1, false, {}
        self.inspections = {}
        self.world = world
    end
    self.controller = controller
    return true
end

-- Index a single family during normal play. Scan all groups on explicit
-- comparison so newly spawned items can participate without a long wait.
local function inspect(self, obj, old, family)
    if not valid(obj) then return end
    local item = identity(obj)
    if not item or item.path:find("Default__", 1, true) then return end
    local rule = self.rules[family]
    -- Some UE4SS releases expose GetWorld only on actors.
    local actor = obj
    if rule ~= self.props then actor = obj:GetOwner() end
    if not valid(actor) or actor:GetWorld():GetAddress() ~= self.world then return end
    local previous = old[item.path]
    if previous and previous.address == item.address then return previous end
    item.family, item.rule = family, rule
    if rule.accept(obj, item) then return item end
end

function World:scan(only)
    local old, found, entries = {}, {}, {}
    for _, entry in ipairs(self.entries) do old[entry.path] = entry end
    for _, family in ipairs(only and {only} or self.families) do
        local ok, list = pcall(self.findAll, family)
        if not ok then
            self.log("Cannot enumerate " .. family .. ": " .. tostring(list))
        else
            self.inspections[family] = list and #list or 0
            for _, actor in ipairs(list or {}) do
                local success, entry = pcall(inspect, self, actor, old, family)
                if not success and not self.warned[family] then
                    self.log(family .. " discovery failed: " .. tostring(entry))
                    self.warned[family] = true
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
function World:set(on, propsOn)
    self.on = on and self.supported
    self.propsOn = self.on and propsOn ~= false
    if not self.ready then return true end
    local pc = self.on and resolve(self, self.controller)
    local pawn = pc and pc.Pawn
    if self.on and not valid(pawn) then return false end
    if self.propsOn and self.props then self.props.prepare(self.props, pawn) end
    for _, entry in ipairs(self.entries) do visit(self, entry, pawn, not self.on) end
    if not self.on then return self:count() == 0 end
    return self.propsOn or self:count('Props') == 0
end

function World:batch()
    if not self.on or not self.ready then return end
    local pc = resolve(self, self.controller)
    local pawn = pc and pc.Pawn
    if not valid(pawn) then
        if self:count() > 0 then
            for _, entry in ipairs(self.entries) do visit(self, entry, nil, true) end
        end
        return
    end
    if self.propsOn and self.props then
        self.props.prepare(self.props, pawn)
        -- Give held objects priority over the ordinary round-robin cursor.
        local held = self.byAddress[self.props.held]
        local grabbed = self.byAddress[self.props.grabbed]
        if held and held.original then visit(self, held, pawn, true) end
        if grabbed and grabbed.original then visit(self, grabbed, pawn, true) end
    end
    local n = #self.entries
    for _ = 1, math.min(32, n) do
        visit(self, self.entries[self.cursor], pawn, false)
        self.cursor = self.cursor % n + 1
    end
end

function World:suspend()
    self.generation = (self.generation or 0) + 1
    self.on = false
end

-- Schedule the next batch only after the current one ran on the game thread.
-- A loading screen cannot build up a backlog of callbacks.
function World:start(ctx, enabled, later, comparing)
    self:suspend()
    if not self.supported then return true end
    if not enabled then return self:set(false) end
    if not self:bind(ctx) then return false end
    if not self:set(true) then return false end
    local id, families = self.generation, self.families
    local remaining, scans = 0, 0
    local checked, reported = 0, false
    local function tick()
        if id ~= self.generation then return end
        if remaining <= 0 and not comparing() then
            self:scan(families[scans % #families + 1])
            scans = scans + 1
            remaining = scans < #families and 240 or math.floor(45000 / #families)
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

return World
