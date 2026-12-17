-- No UE objects or callbacks here. Each candidate runs twice, in reverse
-- order on the second pass to balance gradual changes in scene cost.
local Trial = {}
Trial.__index = Trial

function Trial.new(tuning, mode, initial, propsOnly)
    if initial.pending > 0 then return end
    local self = setmetatable({ tuning = tuning, initial = initial, order = {}, samples = {} }, Trial)
    self.propsOnly = propsOnly
    local function add(label, enabled, gpuMode, propsOn)
        local sample = { label = label, enabled = enabled, mode = gpuMode, frames = 0, seconds = 0,
            propsOn = propsOn ~= false and enabled }
        self.samples[label] = sample
        table.insert(self.order, sample)
    end
    if propsOnly then
        if initial.props == 0 then return end
        add("ON", true, mode)
        add("OFF", true, mode, false)
    elseif tuning then
        -- 'off' only removes the new GPU changes. The base mod stays on.
        if initial.hzb > 0 then add("hzb", true, "hzb") end
        if initial.gpu > 0 then add("standard", true, "standard") end
        if #self.order == 0 then return end
        add("off", true, "off")
    else
        if initial.total == 0 and (initial.world or 0) == 0 then return end
        add("ON", true, mode)
        add("OFF", false, mode)
    end
    for i = #self.order, 1, -1 do table.insert(self.order, self.order[i]) end
    return self
end

-- The number of owned settings must also match while they are temporarily
-- restored. Otherwise an external edit could invalidate the OFF baseline.
function Trial:matches(state, sample)
    local initial = self.initial
    return state.pending == 0 and state.owned == initial.owned
        and state.base == (sample.enabled and initial.base or 0)
        and state.gpu == (sample.enabled and sample.mode ~= "off" and initial.gpu or 0)
        and state.hzb == (sample.enabled and sample.mode == "hzb" and initial.hzb or 0)
end

function Trial:record(index, frames, seconds)
    local s = self.order[index]
    s.frames, s.seconds = s.frames + frames, s.seconds + seconds
    s.fps = s.frames / s.seconds
    table.insert(s, frames / seconds)
end

local function faster(candidate, reference)
    -- Avoid switching on a single spike or a marginal difference.
    return candidate and candidate[1] > reference[1] and candidate[2] > reference[2]
        and candidate.fps >= reference.fps * 1.02
end

function Trial:summary()
    local lines = { "GPU test FPS" }
    for _, name in ipairs({ "off", "standard", "hzb" }) do
        local sample = self.samples[name]
        if sample then table.insert(lines, ("%s %.1f"):format(name, sample.fps)) end
    end
    return table.concat(lines, " | ")
end

function Trial:result()
    local s = self.samples
    if not self.tuning then
        local off, on = s.OFF.fps, s.ON.fps
        local label = self.propsOnly and ("Props %d | "):format(self.initial.props) or ""
        return label .. ("FPS OFF %.1f / ON %.1f (%+.1f%%)"):format(off, on, 100 * (on / off - 1))
    end
    local best = s.off
    if faster(s.standard, best) then best = s.standard end
    if faster(s.hzb, best) then best = s.hzb end
    if best == s.off then
        return ("GPU off | %.1f FPS | No consistent gain"):format(best.fps), best
    end
    local gain = 100 * (best.fps / s.off.fps - 1)
    return ("GPU %s | %.1f -> %.1f FPS (%+.1f%%)"):format(best.label, s.off.fps, best.fps, gain), best
end

return Trial
