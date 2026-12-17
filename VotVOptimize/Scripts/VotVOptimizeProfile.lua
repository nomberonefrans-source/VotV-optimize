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
        "r.RHICmdBalanceParallelLists",
        "r.RHICmdMergeSmallDeferredContexts",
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
    { "parallelSystems",
        "a.ParallelAnimEvaluation",
        "a.ParallelAnimInterpolation",
        "a.ParallelAnimUpdate",
        "a.ParallelBlendPhysics",
        "FX.AllowAsyncTick",
        "fx.Niagara.SystemSimulation.ConcurrentGPUTickInit",
        "r.AsyncCreateLightPrimitiveInteractions",
        "r.AsyncPipelineCompile",
        "r.Cache.UpdatePrimsTaskEnabled",
        "r.OcclusionCullParallelPrimFetch",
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
    -- Try spatial rejection before testing every primitive individually.
    -- These CPU costs vary by map, so include them in the rendering trial.
    { "r.Shadow.UseOctreeForCulling" },
    { "r.AlsoUseSphereForFrustumCull" },
    { "r.SSR.Stencil", "r.SSR.Quality" },
    { "r.EarlyZSortMasked", "r.EarlyZPass" },
    { "r.AllowSubPrimitiveQueries", "r.AllowOcclusionQueries" },
    -- Only merge compatible passes and cull passes with unused outputs.
    { "r.RDG.CullPasses" },
    { "r.RDG.MergeRenderPasses" },
    { "r.RDG.AsyncCompute" },
    { "r.EnableAsyncComputeTranslucencyLightingVolumeClear" },
    { "r.TiledDeferredShading" },
}

local Profile = {}
Profile.__index = Profile

function Profile.new(config, log)
    local self = setmetatable({ rows = {}, log = log }, Profile)
    for _, group in ipairs(groups) do
        if config[group[1]] then
            for i = 2, #group do
                table.insert(self.rows, { name = group[i], group = group[1], target = 1, scope = "base" })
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
    -- Batch eligible local lights earlier in the deferred renderer. A zero
    -- threshold already batches all lights. Never raise a user's lower value.
    table.insert(self.rows, {
        name = "r.TiledDeferredShading.MinimumCount", requires = "r.TiledDeferredShading",
        target = 24, lower = true, scope = "gpu",
    })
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
        if (row.lower and current <= row.target) or (not row.lower and
            (current < 0 or current >= row.target or (row.target > 1 and current == 0))) then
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

-- Report confirmed differences, not merely the number of requested commands.
function Profile:report(ctx)
    local applied, counts = 0, {}
    for _, row in ipairs(self.rows) do
        if row.applied and not row.uncertain and read(ctx, row.name) == row.target then
            local key = row.group or row.scope
            counts[key] = (counts[key] or 0) + 1
            applied = applied + 1
        end
    end
    for key, number in pairs(counts) do self.log(("Active %s x%d"):format(key, number)) end
    local ok, cap = pcall(function() return ctx.system:GetConsoleVariableFloatValue("t.MaxFPS") end)
    if not ok or type(cap) ~= "number" then cap = read(ctx, "t.MaxFPS") end
    local sync = read(ctx, "r.VSync")
    local info = ("Engine %d"):format(applied)
    if cap and cap > 0 then info = info .. (" | FPS cap %.6g"):format(cap) end
    if sync and sync > 0 then info = info .. " | VSync ON" end
    return info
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
