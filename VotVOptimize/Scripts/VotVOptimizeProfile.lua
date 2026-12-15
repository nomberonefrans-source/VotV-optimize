-- Keep an allowlist. Never pass arbitrary text from the config to the console.
local groups = {
    { "drawCache",
        "r.MeshDrawCommands.UseCachedCommands",
        "r.MeshDrawCommands.DynamicInstancing",
        "r.AllowCachedUniformExpressions",
        "r.DeferUniformExpressionCaching",
        "r.DeferUpdateRenderStates",
        "r.Shadow.CachePreshadow",
        "r.Shadow.CacheWholeSceneShadows",
    },
    { "parallelRendering",
        "r.RHICmdUseParallelAlgorithms",
        "r.MeshDrawCommands.ParallelPassSetup",
        "r.ParallelInitViews",
        "r.UseParallelGetDynamicMeshElementsTasks",
        "r.ParallelGatherShadowPrimitives",
        "r.ParallelPrePass",
        "r.ParallelBasePass",
        "r.ParallelShadows",
        "r.ParallelShadowsNonWholeScene",
        "r.ParallelTranslucency",
        "r.ParallelVelocity",
    },
    { "tickTasks",
        "tick.AllowAsyncTickDispatch",
        "tick.AllowAsyncTickCleanup",
    },
}

-- Keep the original profile independent so the GPU trial holds it constant.
-- These switches affect work scheduling or rejection, never output resolution,
-- effect quality, LOD, light count, or the visibility distance of any actor.
local gpu = {
    -- Reject pixels outside the relevant depth range on supported hardware.
    { "r.AllowDepthBoundsTest" },
    { "r.FogUseDepthBounds" },
    { "r.AmbientOcclusion.DepthBoundsTest" },
    { "r.Shadow.CSMDepthBoundsTest" },
    -- Skip redundant shading and stencil clears.
    { "r.Shadow.StencilOptimization" },
    { "r.Shadow.LightViewConvexHullCull" },
    { "r.SSR.Stencil", "r.SSR.Quality" },
    { "r.EarlyZSortMasked", "r.EarlyZPass" },
    { "r.AllowSubPrimitiveQueries", "r.AllowOcclusionQueries" },
    -- Only merge compatible passes and cull passes with unused outputs.
    { "r.RDG.CullPasses" },
    { "r.RDG.MergeRenderPasses" },
}

local Profile = {}
Profile.__index = Profile

function Profile.new(config, log)
    local self = setmetatable({ rows = {}, log = log }, Profile)
    for _, group in ipairs(groups) do
        if config[group[1]] then
            for i = 2, #group do
                table.insert(self.rows, { name = group[i], target = 1, scope = "base" })
            end
        end
    end
    local mb = math.tointeger(config.shadowCacheMB)
    if config.drawCache and mb and mb >= 64 and mb <= 512 then
        table.insert(self.rows, { name = "r.Shadow.WholeSceneShadowCacheMb", target = mb, scope = "base" })
    end
    for _, item in ipairs(gpu) do
        table.insert(self.rows, { name = item[1], requires = item[2], target = 1, scope = "gpu" })
    end
    -- Never use 2 (force HZB against platform preferences).
    table.insert(self.rows, {
        name = "r.HZBOcclusion", requires = "r.AllowOcclusionQueries", target = 1, scope = "hzb"
    })
    return self
end

local function read(ctx, name)
    local ok, value = pcall(function()
        return ctx.system:GetConsoleVariableIntValue(name)
    end)
    if ok then return math.tointeger(value) end
end

-- Capture once per process. UE4 returns 0 for unknown CVars, so a successful
-- command call alone is never evidence of an optimization.
local function change(ctx, row, on, log)
    if row.skip or (not on and row.original == nil) then return end
    if row.original == nil and row.requires and (read(ctx, row.requires) or 0) <= 0 then
        return
    end
    local current = read(ctx, row.name)
    if current == nil then
        log("Cannot read " .. row.name)
        if row.original == nil then row.skip = true else row.unreadable = true end
        return
    end
    row.unreadable = false
    if row.uncertain then
        row.applied = current == row.target
        row.uncertain = false
    end
    if row.original == nil then
        if current < 0 or current >= row.target or (row.target > 1 and current == 0) then
            row.skip = true
            return
        end
        row.original = current
    end

    local expected = row.applied and row.target or row.original
    if current ~= expected then
        log(row.name .. " changed externally, leaving it alone")
        row.skip, row.applied = true, false
        return
    end
    local target = on and row.target or row.original
    if current == target then return end
    local ok, err = pcall(function()
        ctx.system:ExecuteConsoleCommand(ctx.pc, row.name .. " " .. target, ctx.pc)
    end)
    local actual = read(ctx, row.name)
    if actual == target then
        row.applied = on
        log(("%s %d -> %d"):format(row.name, current, target))
    elseif actual == nil then
        -- Retain the original for a later restore even if verification failed.
        row.uncertain = true
        log("Readback failed for " .. row.name)
    else
        if on then row.skip = true end
        log("Rejected " .. row.name .. (ok and "" or " (" .. tostring(err) .. ")"))
    end
end

function Profile:set(ctx, on, mode)
    local use = { base = on, gpu = on and mode ~= "off", hzb = on and mode == "hzb" }
    local state = { base = 0, gpu = 0, hzb = 0, pending = 0, owned = 0 }
    for _, row in ipairs(self.rows) do
        change(ctx, row, use[row.scope], self.log)
        if row.original ~= nil and not row.skip then state.owned = state.owned + 1 end
        -- A rejected restore can leave just HZB active even while the base
        -- profile is healthy. Never report that as a successful switch.
        if row.uncertain or row.unreadable or (row.applied and not use[row.scope]) then
            state.pending = state.pending + 1
        elseif row.applied then
            state[row.scope] = state[row.scope] + 1
        end
    end
    state.total = state.base + state.gpu + state.hzb
    return state
end

return Profile
