local life = require("core/session")
local channel = life.channel
local orders = life.orders
local helpers = require("core/helpers")
local telemetry = require("core/telemetry")
local notifications = require("ui/notifications")
local eligibility = require("npc/eligibility")
local relief = require("npc/recovery")
local motion = require("npc/movement")
local coordination = require("swat/coordination")
local scanner = require("core/lifecycle")
local bridge = require("core/bridge")
local inspector = require("ui/inspector")

local intervention = "HumanFactor.StressTrial"

local function civilian(controller, address, target)
    if not helpers.inWorld(controller, address) or controller:HasAnyFlags(helpers.templates) then
        return
    end
    local pawn = controller.Pawn
    if not helpers.inWorld(pawn, address) or pawn:HasAnyFlags(helpers.templates) then return end
    local entry = inspector.tracked(pawn)
    local npc = entry and entry.npc
    if
        not npc
        or npc.role ~= "civilian"
        or (target and target ~= npc)
        or not helpers.same(entry.controller, controller)
        or not helpers.same(pawn.Controller, controller)
    then
        return
    end
    if not target and (npc.protected or not eligibility.canReact(controller, pawn, npc.role)) then
        return
    end
    local stress = pawn.Stress
    if not helpers.finite(stress) then return end
    if (target and stress == npc.reduced) or (not target and stress > 0) then
        return pawn, npc, stress
    end
end

local function restoreStress(entry, amount)
    local key, address = helpers.missionKey()
    if not key then return end
    local pawn, npc, before = civilian(entry.controller, address, entry.npc)
    if not pawn then return end
    local _, after, confirmed = relief.applyStress(pawn, npc, before, amount, "restore")
    return confirmed and math.abs(after - before - amount) < 0.00001 and "restored" or "unconfirmed"
end

local function scheduleRestore(key, id, trial, amount)
    local session = life.session
    local function restore()
        if not helpers.active() or life.session ~= session or life.current ~= key then return end
        local entry = life.previous[id]
        local npc = entry and entry.npc
        if not npc or npc.trialSeq ~= trial or not npc.reduced then return end
        local result = helpers.attempt(restoreStress, entry, amount)
        telemetry.endTrial(npc, result or "restore skipped")
        if not result then
            print("[Human Factor] Civilian #" .. id .. " — restore skipped\n")
        elseif life.enabled then
            scanner.sample(false)
        end
    end
    local ok, handle = pcall(ExecuteInGameThreadWithDelay, 10000, restore)
    if ok and handle ~= false then return true end
    restore()
end

local function adjustStress()
    if not channel.adaptive or not inspector.synchronized() then return end
    local key, address = helpers.missionKey()
    if not key then return end
    for _, controller in ipairs(FindAllOf(scanner.classes.civilian) or {}) do
        local valid, pawn, npc, before = pcall(civilian, controller, address)
        if valid and pawn then
            local amount = math.min(0.10, before)
            ModRef:SetSharedVariable(intervention, key)
            npc.manual = true
            local _, after, confirmed = relief.applyStress(pawn, npc, before, -amount, "manual")
            if confirmed then
                npc.reduced, npc.trialSeq = after, life.sequence
                notifications.notify(
                    string.format("Civilian #%d stress %.3f → %.3f", npc.id, before, after)
                )
                local restore = math.min(amount, before - after)
                if not scheduleRestore(key, npc.id, npc.trialSeq, restore) then return true end
            else
                telemetry.endTrial(npc, "unconfirmed")
                notifications.notify("Civilian #" .. npc.id .. " — reduction unconfirmed")
            end
            if life.enabled then scanner.sample(false) end
            return true
        end
    end
end

local function bind(key, modifier, callback)
    RegisterKeyBind(key, { modifier }, function()
        ExecuteInGameThread(function()
            if helpers.active() then callback() end
        end)
    end)
end

bind(Key.F6, ModifierKey.CONTROL, function()
    if not life.enabled then
        notifications.notify("Enable observation first")
    elseif life.current and ModRef:GetSharedVariable(intervention) == life.current then
        notifications.notify("Stress trial already used this mission")
    elseif not helpers.attempt(adjustStress) then
        notifications.notify("No eligible civilian observed")
    end
end)

bind(Key.F5, ModifierKey.CONTROL, function()
    if channel.adaptive then
        channel.manualShadow = channel.connected
        ModRef:SetSharedVariable("HumanFactor.ManualShadow", channel.manualShadow)
        bridge.setMode(false, true)
    elseif inspector.synchronized() then
        channel.manualShadow = nil
        ModRef:SetSharedVariable("HumanFactor.ManualShadow", nil)
        bridge.setMode(true, true)
    else
        notifications.notify("Human Factor — Shadow (waiting for Semblance and observation)")
    end
    inspector.refreshOverlay()
end)

bind(Key.F11, ModifierKey.CONTROL, function() coordination.requestHelp(nil, true) end)
bind(Key.F10, ModifierKey.CONTROL, function() coordination.requestHelp() end)
bind(Key.F10, ModifierKey.SHIFT, function() coordination.requestHelp("people") end)
bind(Key.F11, ModifierKey.SHIFT, function() coordination.requestHelp("evidence") end)

bind(Key.F9, ModifierKey.CONTROL, inspector.toggle)
bind(Key.F9, ModifierKey.SHIFT, function() inspector.toggle(true) end)
bind(Key.PAGE_UP, ModifierKey.CONTROL, function() inspector.page(-1) end)
bind(Key.PAGE_DOWN, ModifierKey.CONTROL, function() inspector.page(1) end)

bind(Key.F7, ModifierKey.CONTROL, function()
    scanner.sample(true, true)
end)

bind(Key.F8, ModifierKey.CONTROL, function()
    life.enabled = not life.enabled
    orders.selection = nil
    if not life.enabled then
        if channel.adaptive then
            bridge.setMode(false)
        else
            motion.releaseAll()
        end
        channel.tick, channel.incoming, channel.reportedSession = nil, nil, nil
    end
    notifications.notify(life.enabled and "Observation enabled" or "Observation disabled")
    if life.enabled then scanner.sample(true) end
    inspector.refreshOverlay()
end)
