--@reference
local Crew = require("swat/crew")
local channel, orders, metrics, helpers, telemetry, life, commandState, teams, coordinator = ...
--@end
local function reachedFormation(activity)
    local radius = activity.MoveAcceptanceRadius
    return helpers.finite(radius) and radius >= 0 and activity:HasReachedLocation(radius) == true
end

local function idleOfficer(entry, side, manager, address, player)
    local c, p, npc = entry.controller, entry.pawn, entry.npc
    if
        not helpers.inWorld(c, address)
        or not helpers.inWorld(p, address)
        or not helpers.possesses(c, p)
    then
        return "officer unavailable"
    end
    if not entry.eligible or Crew.unavailable(entry) then
        return "officer unavailable"
    end
    if c:GetActivityQueueCount() ~= 0 then return "queued command", true end
    local activity, intent = c.CurrentActivity, orders.intents[side]
    local bound = intent and npc.directive and npc.directive.intent == intent
    local pending = intent and not bound and npc.formedAfter ~= intent.frame
    if
        bound and not npc.directive.ended and npc.directive.purpose ~= "formation"
        or pending and not (intent.name or ""):match("^FallIn")
    then
        return "player command", true
    end
    local formation = helpers.fallingIn(activity, c, p)
    if not formation and activity and activity:IsValid() then
        if not helpers.ownsActivity(activity, c, p) or activity:IsActivityComplete() ~= true then
            return "native activity", helpers.same(activity, c.BreachAndClearActivity)
        end
    end
    if entry.stage == "unknown" then return "targeting unavailable" end
    if entry.stage ~= "calm" or entry.recentEnemy then return "officer engaged" end
    if
        c.bStopDecisionMaking ~= false
        or p.bIsWaiting ~= false
        or p:IsPlayingCarryAnims() ~= false
        or p.bIsPairedInteractionPlaying ~= false
        or p:IsFullBodyMontagePlaying() ~= false
        or npc.work == "waiting"
        or npc.work == "stalled"
        or npc.work == "working"
    then
        return "officer occupied"
    end
    local idle = c:IsActivelyMovingOnPath() == false
    if not idle and (not formation or npc.work ~= "travel") then return "formation adjusting" end
    if pending and not formation then return "regrouping" end
    if formation and intent and npc.formedAfter ~= intent.frame then
        if not idle or not reachedFormation(activity) then return "regrouping" end
        npc.formedAfter = intent.frame
    end
    if manager:CanGiveActivityToSWAT(p, side) ~= true then return "officer unavailable" end
    entry.formationRange = player:GetDistanceTo(p)
    if not (entry.formationRange >= 0 and entry.formationRange < math.huge) then
        return "position unavailable"
    end
    if orders.returning[side] and idle and formation and entry.formationRange > Crew.near then
        return nil, nil, helpers.attempt(reachedFormation, activity)
    end
end

local function idleTeam(seen, address, player, now)
    if not orders.orderHooks or orders.callbackFault then
        return nil, "command hooks unavailable"
    end
    if
        not channel.adaptive
        or not channel.connected
        or not channel.incoming
        or not metrics.ready
    then
        return nil, "adaptive bridge unavailable"
    end
    if not helpers.inWorld(player, address) or player:IsDeadOrUnconscious() ~= false then
        return nil, "waiting for player"
    end
    local _, _, manager = commandState(address)
    if not manager then return nil, "waiting for SWAT manager" end
    local free, reason = {}, "no eligible officers"
    local moving = helpers.groundSpeed(player) > Crew.moving
    local ranges, formed = {}, {}
    for side = 1, 2 do
        local trip = orders.trips[side]
        if
            not Crew.permits(life.settings, side)
            or orders.inMenu(side)
            or trip and trip.purpose ~= "explore"
        then
            free[side] = false
        elseif Crew.busy(manager, side) then
            reason, free[side] = teams[side] .. " committed", false
        elseif now - (orders.commandAt[side] or -100) < 2 then
            reason, free[side] = teams[side] .. " player command", false
        end
    end
    for id, entry in pairs(seen) do
        if entry.npc.officerKind == "squad" then
            if Crew.contact(entry) then return nil, "active enemy contact" end
            local side = helpers.attempt(function() return entry.controller:GetTeam() end)
            entry.idle, entry.formationRange = false, nil
            if (side == 1 or side == 2) and free[side] ~= false then
                local ok, why, shared, arrived =
                    pcall(idleOfficer, entry, side, manager, address, player)
                if ok and not why then
                    entry.idle, free[side] = true, true
                    if not (entry.npc.condition and entry.npc.condition.injured) then
                        if arrived then formed[side] = true end
                        ranges[side] = math.min(ranges[side] or math.huge, entry.formationRange)
                    end
                else
                    if shared then free[side] = false end
                    reason = (ok and why or "officer binding unavailable")
                        .. " / "
                        .. teams[side]
                        .. " "
                        .. id
                end
            end
        end
    end
    for side = 1, 2 do
        if not free[side] then ranges[side] = nil end
    end
    orders.guard = Crew.guard(life.settings, ranges, orders.guard)
    for side = 1, 2 do
        if free[side] and Crew.supports(life.settings, side, orders.guard) then
            local range = ranges[side]
            local untilTime = orders.returning[side]
            if moving or not range or range > Crew.localRange then
                orders.returning[side] = now + Crew.settle
                reason, free[side] = "following player", false
            elseif untilTime and (now < untilTime or range > Crew.near and not formed[side]) then
                reason, free[side] = "regrouping", false
            else
                orders.returning[side] = nil
            end
        end
    end
    if free[1] or free[2] then return 5, manager, free end
    return nil, reason
end

local function opportunity(seen, address, now, player)
    if not now or orders.sweep then return end
    local ok, team, manager, free = pcall(idleTeam, seen, address, player, now)
    local eligible = ok and team or 0
    if not ok then telemetry.readField("idle team", error, team) end
    local mask = free and (free[1] and 1 or 0) + (free[2] and 2 or 0) or 0
    if
        eligible ~= orders.readyTeam
        or mask ~= orders.readySides and (mask & (orders.readySides or 0)) == 0
        or now - (orders.lastReady or now) > 1.5
    then
        orders.readyTeam, orders.readyAt = eligible, now
        HFWork("idle " .. now .. " 0")
    end
    orders.readySides, orders.lastReady = mask, now
    if eligible == 0 then
        telemetry.autonomy(ok and manager or "SWAT manager binding unavailable")
        return
    end
    local reply = HFWork("idle " .. now .. " " .. eligible .. " " .. (orders.lastCommand or -100))
    if reply == "start" then
        telemetry.autonomy("task search started", true)
        --@debug
        if HFHealth then
            telemetry.emit("adminOpportunity", ",\"team\":" .. team .. ",\"sides\":" .. mask)
        end
        --@end
        orders.sweep = coordinator():start({
            team = team,
            manager = manager,
            session = life.session,
            settings = life.settings,
            automatic = true,
            free = free,
            checked = now,
            guard = orders.guard,
            opportunity = orders.readyAt,
            command = orders.lastCommand,
        })
        orders.readyTeam = nil
    end
end

local function availableSides(job, seen, address, now, player)
    if not job.automatic or job.checked == now then return true end
    if not now then return false end
    local wing = job.wing
    if job.task then
        if wing and wing.task then return true end
        if not wing and (job.team ~= 5 or now < job.nextSearch) then return true end
    end
    local _, manager, free = idleTeam(seen, address, player, now)
    if not free or not helpers.same(manager, job.manager) then
        if not job.task and not wing then return false end
        free = {}
    end
    job.guard = orders.guard
    if wing then wing.guard = orders.guard end
    if not wing then
        if job.task then free[job.task.side] = true end
        job.free = free
    else
        if not job.task then job.free[job.split] = free[job.split] end
        if not wing.task then wing.free[wing.split] = free[wing.split] end
    end
    return true
end
return opportunity, availableSides --@reference
