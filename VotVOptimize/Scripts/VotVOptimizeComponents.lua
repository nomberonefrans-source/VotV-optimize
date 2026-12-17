-- Each rule operates on a render component, never its owning actor's Tick.
-- Negative checks are deliberate: unknown data is not permission to throttle.
local protected = {
    "mainplayer", "playercontroller", "kerfur", "kerfus", "signal", "server",
    "radar", "telescope", "camera", "scope", "securitytv", "cctv", "laptop", "dish",
    "analogdscreen", "transformer", "monitor", "drone", "miner", "printer",
    "trigger", "event", "cutscene", "projectile", "weapon", "damage", "hazard",
}

local function componentOK(component, item)
    if not component:IsComponentTickEnabled() then return false end
    local path = item.path:lower()
    for _, name in ipairs(protected) do
        if path:find(name, 1, true) then return false end
    end
    return true
end

local function offscreen(rule, component, pawn)
    if not component:IsComponentTickEnabled() or component:WasRecentlyRendered(1.0) ~= false then
        return false
    end
    local owner = component:GetOwner()
    if not owner or not owner:IsValid() or owner:IsActorBeingDestroyed() then return false end
    if owner:GetAddress() == pawn:GetAddress() then return false end
    -- Particle effects and signs can be far from the owning actor's origin.
    local p = pawn:K2_GetActorLocation()
    local c = component:K2_GetComponentLocation()
    return (c.X-p.X)^2 + (c.Y-p.Y)^2 + (c.Z-p.Z)^2 >= rule.distance2
end

local function interval(c) return c:GetComponentTickInterval() end
local function setInterval(c, value) c:SetComponentTickInterval(value) end

local function worldWidget(c)
    -- EWidgetSpace::World. Respect explicit offscreen updates requested by the game.
    return c:GetWidgetSpace() == 0 and c:GetTickWhenOffscreen() == false
end

local ambient = {
    ambient = true, dust = true, mist = true, fog = true, pollen = true, leaves = true,
    fireflies = true, snow = true, rain = true, steam = true, waterfall = true,
}
local function decorative(c)
    local template = c.Template
    if not template or not template:IsValid() then return false end
    -- Match whole words in P_Dust_Motes and P_DustMotes. A substring
    -- search for "rain" also matches unrelated names such as "Drain".
    local name = template:GetFName():ToString():gsub("(%l)(%u)", "%1_%2")
    for word in name:lower():gmatch("%a+") do
        if ambient[word] then return true end
    end
    return false
end

return function(config)
    local rules = {}
    local radius = math.max(6, math.min(80, tonumber(config.backgroundMeters) or 12))
    local distance2 = (radius * 100)^2

    if config.backgroundAnimations ~= false then
        rules[#rules+1] = {
            families = { "SkeletalMeshComponent" }, label = "Anim", distance2 = distance2,
            -- UE 4.27: 0 = AlwaysTickPoseAndRefreshBones, 1 = AlwaysTickPose.
            -- Animation time still advances. UE refreshes the bones on render.
            target = 1,
            accept = function(c, item)
                return c.VisibilityBasedAnimTickOption == 0 and componentOK(c, item)
            end,
            read = function(c) return c.VisibilityBasedAnimTickOption end,
            write = function(c, value) c.VisibilityBasedAnimTickOption = value end,
            eligible = function(rule, c, _, pawn)
                return offscreen(rule, c, pawn) and c:GetNumChildrenComponents() == 0
                    and c:GetCollisionEnabled() == 0 and c:IsAnyRigidBodyAwake() == false
            end,
        }
    end
    if config.backgroundWidgets ~= false then
        rules[#rules+1] = {
            families = { "WidgetComponent" }, label = "UI", distance2 = distance2,
            target = 0.10, read = interval, write = setInterval,
            accept = function(c, item) return componentOK(c, item) and worldWidget(c) end,
            eligible = function(rule, c, _, pawn)
                return offscreen(rule, c, pawn) and worldWidget(c)
            end,
        }
    end
    if config.backgroundParticles ~= false then
        rules[#rules+1] = {
            families = { "ParticleSystemComponent" }, label = "FX", distance2 = distance2,
            target = 1 / 15, read = interval, write = setInterval,
            accept = function(c, item) return componentOK(c, item) and decorative(c) end,
            eligible = function(rule, c, _, pawn)
                return offscreen(rule, c, pawn) and c:IsActive() and c:GetCollisionEnabled() == 0
                    and c.bAutoDestroy ~= true and decorative(c)
            end,
        }
    end
    return rules
end
