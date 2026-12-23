local life = require("core/session")
local displayState = life.display --@debug
local orders = life.orders
local helpers = require("core/helpers")
local telemetry = require("core/telemetry")
local scanner = require("core/lifecycle")
local navigation = require("swat/navigation")
local inspector = require("ui/inspector") --@debug
local metrics = telemetry.metrics

local timer
local function poll()
    if not helpers.active() then
        navigation.cancel()
        inspector.detachPanel() --@debug
        orders.sweep, orders.coordinator = nil, nil
        if metrics.ready then helpers.attempt(metrics.ready.close, metrics.ready) metrics.ready = nil end --@reference
        CancelDelayedAction(timer)
        return
    end
    --@debug
    if HFHealth then HFHealth(life.enabled and "poll" or "paused") end
    if life.enabled then scanner.sample() end
    if displayState.overlayOn then inspector.refreshOverlay() end
    --@end
    --[[@production
    scanner.sample()
    --]]
end

local function register()
    if timer and IsValidDelayedActionHandle(timer) then return end
    timer = LoopInGameThreadWithDelay(500, poll)
    if HFHealth then HFHealth("registered") end --@debug
end

register()
if RegisterLoadMapPreHook and RegisterLoadMapPostHook then
    RegisterLoadMapPreHook(function()
        if not helpers.active() then return end
        if HFHealth then HFHealth("loading") end --@debug
        scanner.travel()
    end)
    RegisterLoadMapPostHook(function()
        if not helpers.active() then return end
        if HFHealth then HFHealth("loaded") end --@debug
        register()
    end)
end
