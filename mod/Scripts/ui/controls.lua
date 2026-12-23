local life = require("core/session")
local channel = life.channel
local orders = life.orders
local UEHelpers = require("UEHelpers")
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
local metrics = telemetry.metrics

local intervention = "HumanFactor.StressTrial"

local function civilian(controller, address, target)
    if not helpers.inWorld(controller, address) or controller:HasAnyFlags(helpers.templates) then
        return
    end
    local pawn = controller.Pawn
    if not helpers.inWorld(pawn, address) or pawn:HasAnyFlags(helpers.templates) then return end
    local npc = life.ids[helpers.pawnKey(pawn)]
    if
        not npc
        or not life.previous[npc.id]
        or (target and target ~= npc)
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

local function adjustStress(target, restoreAmount)
    if
        not target
        and (
            not channel.adaptive
            or not life.enabled
            or not channel.incoming
            or channel.incoming.session ~= life.session
            or channel.incoming.token ~= channel.connected
            or math.abs(os.time() - channel.incoming.stamp) > 3
        )
    then
        return
    end
    if not helpers.singlePlayer(UEHelpers.GetWorld()) then return end
    local key, address = helpers.missionKey()
    if not key or key ~= life.current then return end
    for _, controller in ipairs(FindAllOf(scanner.classes.civilian) or {}) do
        local valid, pawn, npc, before = pcall(civilian, controller, address, target)
        if valid and pawn and npc then
            local amount = restoreAmount or -math.min(0.10, before)
            if not target then ModRef:SetSharedVariable(intervention, key) end
            npc.manual = true
            local _, after, confirmed =
                relief.applyStress(pawn, npc, before, amount, target and "restore" or "manual")
            if not target then
                if confirmed then
                    npc.reduced, npc.trialSeq = after, life.sequence
                    notifications.notify(
                        string.format("Civilian #%d stress %.3f → %.3f", npc.id, before, after)
                    )
                    ExecuteInGameThreadWithDelay(10000, function()
                        if helpers.active() and npc.reduced and life.current == key then
                            if
                                not helpers.attempt(
                                    adjustStress,
                                    npc,
                                    math.min(-amount, before - after)
                                )
                            then
                                telemetry.emit(
                                    "manualEnd",
                                    ",\"id\":" .. npc.id .. ",\"result\":\"restore skipped\""
                                )
                                print(
                                    "[Human Factor] Civilian #"
                                        .. npc.id
                                        .. " — restore skipped\n"
                                )
                            end
                            npc.reduced, npc.manual, npc.trialSeq = nil, nil, nil
                        end
                    end)
                else
                    notifications.notify("Civilian #" .. npc.id .. " — reduction unconfirmed")
                end
            end
            if target or not npc.reduced then
                npc.manual = nil
                telemetry.emit(
                    "manualEnd",
                    ",\"id\":"
                        .. npc.id
                        .. ",\"result\":\""
                        .. (target and confirmed and math.abs(after - before - amount) < 0.00001 and "restored" or "unconfirmed")
                        .. "\""
                )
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
    local frame, now = channel.incoming, os.time()
    if channel.adaptive then
        channel.manualShadow = channel.connected
        ModRef:SetSharedVariable("HumanFactor.ManualShadow", channel.manualShadow)
        bridge.setMode(false, true)
    elseif
        life.enabled
        and metrics.ready
        and life.session
        and channel.reportedSession == life.session
        and frame
        and frame.token == channel.connected
        and frame.session == life.session
        and frame.stamp <= now
        and now - frame.stamp <= 3
    then
        channel.manualShadow = nil
        ModRef:SetSharedVariable("HumanFactor.ManualShadow", nil)
        bridge.setMode(true, true)
    else
        notifications.notify("Human Factor — Shadow (waiting for Semblance and observation)")
    end
end)

bind(Key.F11, ModifierKey.CONTROL, function() coordination.requestHelp(nil, true) end)
bind(Key.F10, ModifierKey.CONTROL, function() coordination.requestHelp() end)
bind(Key.F10, ModifierKey.SHIFT, function() coordination.requestHelp("people") end)
bind(Key.F11, ModifierKey.SHIFT, function() coordination.requestHelp("evidence") end)

bind(Key.F9, ModifierKey.CONTROL, inspector.toggle)

bind(Key.F7, ModifierKey.CONTROL, function()
    scanner.sample(true, true)
end)

bind(Key.F8, ModifierKey.CONTROL, function()
    life.enabled = not life.enabled
    orders.selection = nil
    if not life.enabled then
        motion.releaseAll()
        channel.tick = nil
        if channel.adaptive then bridge.setMode(false) end
    end
    notifications.notify(life.enabled and "Observation enabled" or "Observation disabled")
    if life.enabled then scanner.sample(true) end
end)
