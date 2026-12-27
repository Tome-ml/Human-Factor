--@reference
local channel, orders, metrics, helpers, telemetry, eligibility, commandState, teams, startWork =
    ...
--@end
local function formed(activity)
    local radius = activity.MoveAcceptanceRadius
    return helpers.finite(radius) and radius >= 0 and activity:HasReachedLocation(radius) == true
end

local function idleTeam(seen, address, player)
    if
        not orders.orderHooks
        or orders.menuOpen
        or not channel.adaptive
        or not helpers.inWorld(player, address)
        or player:IsDeadOrUnconscious() ~= false
        or not channel.connected
        or not channel.incoming
        or not metrics.ready
    then
        return
    end
    local team, queued, manager = commandState(address)
    if not teams[team] or queued ~= 0 or #manager.ClearingQueue ~= 0 then return end
    local autonomous = orders.mode == "autonomous"
    local free, moving = {}, not autonomous and helpers.groundSpeed(player) > 180
    for _, entry in pairs(seen) do
        local npc = entry.npc
        if npc.officerKind == "squad" and entry.stage ~= "inactive" then
            local c, p = entry.controller, entry.pawn
            if
                not helpers.inWorld(c, address)
                or not helpers.inWorld(p, address)
                or not helpers.possesses(c, p)
                or entry.stage ~= "calm"
                or eligibility.combatActivity(c, p) ~= false
            then
                return
            end
            local side = c:GetTeam()
            if side ~= 1 and side ~= 2 then return end
            -- Team 5 is Gold
            if (team == 5 or team == side) and free[side] ~= false then
                local a, intent = c.CurrentActivity, orders.intents[side]
                local followingOrder = intent
                    and (intent.team == side or intent.team == 5)
                    and npc.formedAfter ~= intent.frame
                local idle = c:IsActivelyMovingOnPath() == false
                local trip = orders.trips[side]
                free[side] = (not trip or trip.purpose == "explore")
                    and entry.eligible == true
                    and not (npc.condition and npc.condition.unavailable)
                    and (not moving or p:GetDistanceTo(player) <= 350)
                    and npc.work ~= "waiting"
                    and npc.work ~= "stalled"
                    and npc.work ~= "working"
                    and helpers.fallingIn(a, c, p) == true
                    and (idle or npc.work == "travel" and (autonomous or moving or p:GetDistanceTo(
                        player
                    ) <= 650))
                    and (not followingOrder or idle and formed(a))
                    and c:GetActivityQueueCount() == 0
                    and c.bStopDecisionMaking == false
                    and p.bIsWaiting == false
                    and p:IsPlayingCarryAnims() == false
                    and p.bIsPairedInteractionPlaying == false
                    and p:IsFullBodyMontagePlaying() == false
                    and (free[side] or manager:IsSWATTeamHoldingPosition(side) == false)
                    and manager:CanGiveActivityToSWAT(p, side) == true
                if free[side] and followingOrder then npc.formedAfter = intent.frame end
            end
        end
    end
    if free[1] or free[2] then return team, manager, free end
end

local function opportunity(seen, address, now, player)
    if not now or orders.sweep or orders.mode == "player-directed" then return end
    local ok, team, manager, free = pcall(idleTeam, seen, address, player)
    local eligible = ok and team or 0
    if not ok then telemetry.readField("idle team", error, team) end
    local mask = free and (free[1] and 1 or 0) + (free[2] and 2 or 0) or 0
    if
        eligible ~= orders.readyTeam
        or mask ~= orders.readySides
        or now - (orders.lastReady or now) > 1.5
    then
        orders.readyTeam, orders.readySides, orders.readyAt = eligible, mask, now
        HFWork("idle " .. now .. " 0")
    end
    orders.lastReady = now
    if eligible == 0 then return end
    local reply = HFWork("idle " .. now .. " " .. eligible .. " " .. (orders.lastCommand or -100))
    if reply == "start" then
        --@debug
        if HFHealth then
            telemetry.emit("adminOpportunity", ",\"team\":" .. team .. ",\"sides\":" .. mask)
        end
        --@end
        startWork(team, manager, nil, false)
        orders.sweep.automatic, orders.sweep.free = true, free
        orders.sweep.autonomous = orders.mode == "autonomous"
        orders.sweep.opportunity, orders.sweep.command = orders.readyAt, orders.lastCommand
        orders.readyTeam = nil
    end
end

local function restrictSides(job, free)
    if job.task then return end
    if job.split then
        for side in pairs(job.free) do
            if not free[side] then job.free[side] = nil end
        end
    else
        job.free = free
    end
end

local function availableSides(job, seen, address, now, player)
    if not job.automatic or job.menu or job.task and (not job.wing or job.wing.task) then
        return true
    end
    if not now then return false end
    local team, manager, free = idleTeam(seen, address, player)
    if not free or team ~= job.team or not helpers.same(manager, job.manager) then
        if not job.task and not job.wing then return false end
        free = {}
    end
    restrictSides(job, free)
    if job.wing then restrictSides(job.wing, free) end
    return true
end
return opportunity, availableSides --@reference
