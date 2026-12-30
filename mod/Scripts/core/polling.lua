local life = require("core/session")
local displayState = life.display --@debug
local helpers = require("core/helpers")
local scanner = require("core/lifecycle")
local inspector = require("ui/inspector") --@debug
local metrics = require("core/telemetry").metrics --@reference

local options = require("menu/options")
local timer
local function stop()
    local generation = life.generation
    if not generation then return end
    life.generation, life.enabled = nil, false
    displayState.overlayOn = false --@debug
    if timer then helpers.attempt(CancelDelayedAction, timer) end
    timer = nil
    local function finish(abandoned)
        local active = not abandoned and helpers.attempt(helpers.active, generation)
        if not abandoned then options.close(true, not active) end
        scanner.shutdown(active)
        --@reference
        if metrics.ready then
            helpers.attempt(metrics.ready.close, metrics.ready)
            metrics.ready = nil
        end
        --@end
    end
    if IsInGameThread and not IsInGameThread() then
        if not pcall(ExecuteInGameThread, finish) then finish(true) end
    else
        finish()
    end
end
ModRef.OnUnload = stop

local function register()
    if timer and IsValidDelayedActionHandle(timer) then return end
    local handle
    handle = LoopInGameThreadWithDelay(500, function()
        if handle ~= timer or not handle then return end
        if not helpers.active() then return stop() end
        if life.loading then return end
        options.tick()
        if life.restoreGameplay then
            life.restoreGameplay = nil
            scanner.travel()
        end
        --@debug
        if HFHealth then HFHealth(life.enabled and "poll" or "paused") end
        if life.enabled then scanner.sample() end
        inspector.refreshOverlay()
        --@end
        --[[@production
        scanner.sample()
        --]]
    end)
    timer = handle
    if HFHealth then HFHealth("registered") end --@debug
end

register()
if RegisterLoadMapPreHook and RegisterLoadMapPostHook then
    RegisterLoadMapPreHook(function()
        if not helpers.active() or life.loading then return end
        life.loading = true
        options.close(true)
        if HFHealth then HFHealth("loading") end --@debug
        scanner.travel()
    end)
    RegisterLoadMapPostHook(function()
        if not helpers.active() then return end
        life.loading = false
        if HFHealth then HFHealth("loaded") end --@debug
        register()
    end)
end
