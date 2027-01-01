--@reference
local channel, orders, metrics, helpers, telemetry, eligibility, commandState, teams, startWork =
    ...
--@end
local function idleOfficer(entry, side, manager, address, player, moving, now)
    local c, p, npc = entry.controller, entry.pawn, entry.npc
    if
        not helpers.inWorld(c, address)
        or not helpers.inWorld(p, address)
        or not helpers.possesses(c, p)
    then
        return "officer unavailable"
    end
    if c:GetActivityQueueCount() ~= 0 then return "queued command", true end
    local activity, intent = c.CurrentActivity, orders.intents[side]
    local bound = intent and npc.directive and npc.directive.intent == intent
    local pending = intent
        and not bound
        and npc.formedAfter ~= intent.frame
        and now - intent.time <= 45
    if
        bound and not npc.directive.ended and npc.directive.purpose ~= "formation"
        or pending and not (intent.name or ""):match("^FallIn")
    then
        return "player command", true
    end
    local formation = helpers.fallingIn(activity, c, p)
    if not formation and activity and activity:IsValid() then
        if not helpers.ownsActivity(activity, c, p) or activity:IsActivityComplete() ~= true then
            return "native activity"
        end
    end
    if entry.stage == "unknown" then return "targeting unavailable" end
    if entry.stage ~= "calm" or entry.recentEnemy then return "officer engaged" end
    if not entry.eligible or npc.condition and npc.condition.unavailable then
        return "officer unavailable"
    end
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
    if moving and p:GetDistanceTo(player) > 350 then return "following player" end
    if pending and not formation then return "regrouping" end
    if formation and intent and npc.formedAfter ~= intent.frame then
        local radius = activity.MoveAcceptanceRadius
        if
            not idle
            or not helpers.finite(radius)
            or radius < 0
            or activity:HasReachedLocation(radius) ~= true
        then
            return "regrouping"
        end
        npc.formedAfter = intent.frame
    end
    if manager:CanGiveActivityToSWAT(p, side) ~= true then return "officer unavailable" end
end

local function idleTeam(seen, address, player, now)
    if not orders.orderHooks or orders.callbackFault then
        return nil, "command hooks unavailable"
    end
    if orders.menuOpen then return nil, "command menu open" end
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
    local team, queued, manager = commandState(address)
    if not teams[team] then return nil, "waiting for SWAT manager" end
    if queued ~= 0 then return nil, "queued player command" end
    if #manager.ClearingQueue ~= 0 then return nil, "clearing operation" end
    local free, reason = {}, "no eligible officers"
    local moving = helpers.groundSpeed(player) > 180
    for side = 1, 2 do
        local trip = orders.trips[side]
        if team ~= 5 and team ~= side or trip and trip.purpose ~= "explore" then
            free[side] = false
        elseif manager:IsSWATTeamHoldingPosition(side) ~= false then
            reason, free[side] = teams[side] .. " holding position", false
        elseif now - (orders.commandAt[side] or -100) < 2 then
            reason, free[side] = teams[side] .. " player command", false
        end
    end
    for id, entry in pairs(seen) do
        if entry.npc.officerKind == "squad" then
            if entry.stage == "combat" or entry.contact then return nil, "active enemy contact" end
            local side = helpers.attempt(function() return entry.controller:GetTeam() end)
            entry.idle = false
            if (side == 1 or side == 2) and free[side] ~= false then
                local ok, why, shared =
                    pcall(idleOfficer, entry, side, manager, address, player, moving, now)
                if ok and not why then
                    entry.idle, free[side] = true, true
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
    if free[1] or free[2] then return team, manager, free end
    return nil, reason
end

local function opportunity(seen, address, now, player)
    if not now or orders.sweep or orders.mode == "player-directed" then return end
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
        startWork(team, manager, nil, false)
        orders.sweep.automatic, orders.sweep.free, orders.sweep.checked = true, free, now
        orders.sweep.autonomous = orders.mode == "autonomous"
        orders.sweep.opportunity, orders.sweep.command = orders.readyAt, orders.lastCommand
        orders.readyTeam = nil
    end
end

local function availableSides(job, seen, address, now, player)
    if not job.automatic or job.menu or job.checked == now then return true end
    if not now then return false end
    local wing = job.wing
    if job.task then
        if wing and wing.task then return true end
        if not wing and (job.team ~= 5 or now < job.nextSearch) then return true end
    end
    local team, manager, free = idleTeam(seen, address, player, now)
    if not free or team ~= job.team or not helpers.same(manager, job.manager) then
        if not job.task and not wing then return false end
        free = {}
    end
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
