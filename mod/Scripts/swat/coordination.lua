local life = require("core/session")
local channel = life.channel
local orders = life.orders
local Assistance = require("swat/assistance")
local approach = require("swat/approach")
local helpers = require("core/helpers")
local telemetry = require("core/telemetry")
local notifications = require("ui/notifications") --@debug
local eligibility = require("npc/eligibility")
local expressionOps = require("npc/expressions")
local perceptionOps = require("npc/perception")
local metrics = telemetry.metrics

local function findManager(address, known)
    local manager = known or orders.cachedManager
    if manager and helpers.attempt(helpers.inWorld, manager, address) then
        orders.cachedManager = manager
        return manager
    end
    orders.cachedManager = nil
    if known then return end
    for _, candidate in ipairs(helpers.attempt(FindAllOf, "SWATManager") or {}) do
        if helpers.attempt(helpers.inWorld, candidate, address) then
            orders.cachedManager = candidate
            return candidate
        end
    end
end

local function commandState(address, known)
    local manager = findManager(address, known)
    if not manager then return end
    local team = helpers.attempt(function() return manager.ActiveCommandTeam end)
    local count = helpers.attempt(function() return #manager.QueuedSwatCommandMap end)
    return team, count, manager
end

local teams = { [1] = "red", [2] = "blue", [5] = "squad" }

local function endSweep(reason)
    if orders.sweep then
        orders.coordinator:stop(reason)
        --@debug
        if
            reason == "request limit"
            or reason == "nothing eligible in sight"
            or reason == "timeout"
        then
            notifications.notify("Local tasks stopped / " .. reason)
        end
        --@end
        orders.sweep = nil
    end
end

local function adminActive(job, frame)
    local now = os.time()
    return orders.orderHooks
        and not orders.callbackFault
        and channel.adaptive
        and life.enabled
        and metrics.ready
        and life.session == job.session
        and channel.connected
        and frame
        and frame.token == channel.connected
        and frame.session == life.session
        and frame.seq <= life.sequence
        and frame.stamp <= now
        and now - frame.stamp <= 3
        and helpers.active()
end

local function adminReady(job, address, side)
    if job.cancel or job.menu or not adminActive(job, channel.incoming) then
        return false, "cancelled"
    end
    if
        side and (orders.inMenu(side) or life.gameSeconds - (orders.commandAt[side] or -100) < 2)
    then
        return false, "player command"
    end
    local team, queued, manager = commandState(address, job.manager)
    if not manager or not teams[team] or queued ~= 0 or not helpers.same(manager, job.manager) then
        return false, "player command"
    end
    if
        #manager.ClearingQueue ~= 0
        or (job.team ~= 5 and manager:IsSWATTeamHoldingPosition(job.team) ~= false)
        or (side and side ~= job.team and manager:IsSWATTeamHoldingPosition(side) ~= false)
    then
        return false, job.automatic and "player command" or "waiting"
    end
    return true
end

local function coordinator()
    if not orders.coordinator then
        orders.coordinator = Assistance.new({
            emit = telemetry.emit,
            status = telemetry.autonomy,
            notify = notifications.notify, --@debug
            teams = teams,
            templates = helpers.templates,
            same = helpers.same,
            possesses = helpers.possesses,
            active = adminActive,
            ready = adminReady,
            approach = approach.choose,
            dispatched = approach.dispatched,
            attempt = helpers.attempt,
            key = helpers.pawnKey,
            number = helpers.number,
            inWorld = helpers.inWorld,
            sight = function(controller, npc)
                local visible, status = perceptionOps.sightActors(controller, npc)
                if status ~= "partial" then return visible end
            end,
            threat = eligibility.threat,
            combat = eligibility.combatActivity,
            influence = function(npc, order, ok)
                telemetry.emit(
                    "adminAttempt",
                    ",\"id\":"
                        .. npc.id
                        .. ",\"orderSeq\":"
                        .. order
                        .. ",\"callOk\":"
                        .. tostring(ok)
                )
                if ok then
                    npc.influenced, npc.lasting = true, true
                    expressionOps.mute(npc, 8, "cooperation", "hesitation", "flight")
                end
            end,
        })
    end
    return orders.coordinator
end

local function startWork(team, manager, priority, persistent)
    orders.sweep = coordinator():start({
        team = team,
        manager = manager,
        session = life.session,
        settings = life.settings,
        priority = priority,
        persistent = persistent == true,
    })
end

local function choice(team, address, player, target, kind)
    local active, queued, manager = commandState(address)
    if
        not manager
        or team == 5
        or team ~= active
        or queued ~= 0
        or #manager.ClearingQueue ~= 0
        or manager:IsSWATTeamHoldingPosition(team) ~= false
        or not helpers.inWorld(target, address)
    then
        return
    end
    local system = coordinator()
    local job = { team = team, manager = manager, map = system.map, unsupported = {} }
    return system:choice(job, life.previous, address, player, life.gameSeconds, target, kind)
end

--@include idle

local function administer(seen, address, now, player)
    --[[@native
    if not availableSides(orders.sweep,seen,address,now,player) then return endSweep("no longer idle") end
    --]]
    local reason = orders.coordinator:step(seen, address, now, player, channel.incoming)
    orders.sweep = orders.coordinator.job
    if reason then endSweep(reason) end
end

--@debug
local function requestHelp(priority, persistent)
    if orders.sweep then
        endSweep("player cancelled")
        return notifications.notify("Local tasks stopped")
    end
    local key, address = helpers.missionKey()
    if not orders.orderHooks or not channel.adaptive or not key or not metrics.ready then
        return notifications.notify("Local tasks need Adaptive and command hooks")
    end
    local team, queued, manager = commandState(address)
    if not teams[team] or queued ~= 0 then
        return notifications.notify("Select a squad and clear queued orders first")
    end
    approach.cancel("administrative task", team)
    startWork(team, manager, priority, persistent)
    notifications.notify(
        "Local tasks: "
            .. teams[team]
            .. " / "
            .. (persistent and "continuous" or priority or "nearby")
            .. " / Ctrl+F10 to stop"
    )
end
--@end

return {
    --[[@native
    opportunity = opportunity,
    --]]
    administer = administer,
    manager = findManager,
    commandState = commandState,
    endSweep = endSweep,
    choice = choice,
    requestHelp = requestHelp, --@debug
    teams = teams,
}
