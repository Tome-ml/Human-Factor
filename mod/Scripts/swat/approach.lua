local life = require("core/session")
local helpers = require("core/helpers")
local telemetry = require("core/telemetry")
local UEHelpers = require("UEHelpers")
local Access = require("swat/access")
local Crew = require("swat/crew")
local doors = require("swat/doors")
local eligibility = require("npc/eligibility")
local orders = life.orders
local checks = { combat = eligibility.combatActivity }

local function range(a, b)
    return math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2)
end

local function live(entry, manager, side, collection)
    local controller, pawn = entry.controller, entry.pawn
    if
        entry.npc.officerKind ~= "squad"
        or not manager
        or not manager:IsValid()
        or not controller:IsValid()
        or not pawn:IsValid()
        or pawn:IsPlayerControlled() ~= false
        or not helpers.possesses(controller, pawn)
        or controller:GetTeam() ~= side
        or (side ~= 1 and side ~= 2)
        or not controller:IsA("/Script/AIModule.AIController")
        or not life.enabled
        or not life.channel.adaptive
        or not life.channel.connected
        or orders.inMenu(side)
        or not orders.orderHooks
        or orders.callbackFault
        or controller.bStopDecisionMaking ~= false
        or Crew.busy(manager, side)
        or Crew.available(checks, entry, manager, side) ~= "available"
    then
        return false
    end
    local activity, path = controller.CurrentActivity, controller:GetPathFollowingComponent()
    return (
        collection and helpers.same(collection, activity)
        or not collection and helpers.fallingIn(activity, controller, pawn)
    )
        and pawn.bIsPairedInteractionPlaying == false
        and pawn:IsFullBodyMontagePlaying() == false
        and pawn:IsPlayingRootMotionFromMontage() == false
        and path:IsValid()
        and helpers.same(path:GetOwner(), controller)
        and path:IsA("/Script/ReadyOrNot.ReadyOrNotPathFollowingComp")
        and not (path.PendingDoor and path.PendingDoor:IsValid())
end

local patterns =
    { FallIn = 0, FallIn_Snake = 0, FallIn_HalfSnake = 1, FallIn_Diamond = 2, FallIn_Flock = 3 }

local function recall(job, officer, player, now)
    local manager, side = job.manager, officer.side
    local intent = orders.intents[side]
    local activity, c = officer.activity, officer.controller
    if
        not orders.sweep
        or orders.sweep ~= job and orders.sweep.wing ~= job
        or orders.trips[side]
        or intent and not patterns[intent.name]
        or not helpers.same(manager.SquadLeader, player)
        or player:IsDeadOrUnconscious() ~= false
        or not manager:IsA("/Script/ReadyOrNot.SWATManager")
        or manager:HasAnyFlags(helpers.templates)
        or not helpers.same(c:GetCollectEvidenceActivity(), activity)
        or not helpers.same(activity.EvidenceItem, job.actor)
        or not helpers.ownsActivity(activity, c, officer.pawn)
        or activity:GetActivityStatus() ~= 2
        or activity:IsActivityComplete() ~= false
        or activity:IsActivityPaused() ~= false
        or activity:IsProgressActivity() ~= false
        or activity:IsNoMoveActivity() ~= false
        or activity:HasReachedLocation(activity.MoveAcceptanceRadius) ~= false
        or activity.bSearchingPath ~= false
        or activity.bLastRequestedLocationWaitingForRepath ~= false
        or c:GetMoveStatus() ~= 3
        or c:IsActivelyMovingOnPath() ~= true
    then
        return
    end

    -- Fall In affects everyone on the side, including partners without a task
    local known = {}
    for id, entry in pairs(life.previous) do
        if entry.npc.officerKind == "squad" then
            local team = entry.controller:GetTeam()
            if team ~= 1 and team ~= 2 then return end
            if team == side then
                if
                    intent and entry.npc.formedAfter ~= intent.frame
                    or entry.contact
                    or entry.npc.condition and entry.npc.condition.injured
                    or not live(entry, manager, side, id == officer.id and activity or nil)
                then
                    return
                end
            end
            known[entry.pawn:GetAddress()] = team
        end
    end
    local complete, owner, count = true, false, 0
    manager.SwatAI:ForEach(function(_, ref)
        local pawn = ref:get()
        if not pawn:IsValid() or not known[pawn:GetAddress()] then complete = false end
        if helpers.same(pawn, officer.pawn) then owner = true end
        count = count + 1
    end)
    if #manager.ReportQueue > 0 then
        manager.ReportQueue:ForEach(function(_, ref)
            if known[ref:get():GetAddress()] ~= 3 - side then complete = false end
        end)
    end
    if
        not complete
        or not owner
        or count ~= #manager.SwatAI
        or known[officer.pawn:GetAddress()] ~= side
        or not manager.GiveFallInCommand
        or not Access.signature("SWATManager:GiveFallInCommand", "ETeamType EFallInPattern", true)
        or type(Access.route(officer, player, nil, now)) ~= "number"
        or orders.intents[side] ~= intent
        or not job.follow
    then
        return
    end

    -- A request does not establish arrival or release the evidence reservation
    local follow = job.follow
    follow.attempted = true
    local pattern = intent and patterns[intent.name] or patterns.FallIn
    follow.sent = manager:GiveFallInCommand(side, pattern) ~= false
    if follow.sent and job.follow == follow then orders.returning[side] = now + Crew.settle end
end

local function onRoute(t, status)
    if status ~= 3 then return false end
    local dest = Access.destination(t.controller)
    return dest and range(dest, t.goal) <= 2 and math.abs(dest.Z - t.goal.Z) <= 2
end

local function owns(t, status)
    local controller = t.controller
    if
        not controller:IsValid()
        or not t.pawn:IsValid()
        or t.pawn:IsPlayerControlled() ~= false
        or not helpers.possesses(controller, t.pawn)
        or not helpers.same(controller.CurrentActivity, t.activity)
        or not helpers.same(controller:GetPathFollowingComponent(), t.path)
    then
        return false
    end
    return onRoute(t, status or controller:GetMoveStatus())
end

local function finish(t, reason, stop)
    if orders.trips[t.side] ~= t then return false end
    orders.trips[t.side] = nil
    if t.purpose == "explore" or t.door then HFWork("vacate 0 " .. t.id) end
    if stop and t.goal and helpers.attempt(owns, t) then
        helpers.attempt(function() t.controller:StopMovement() end)
    end
    telemetry.route(t, reason, life.gameSeconds) --@debug
    return false
end

local function dispatched(side)
    local trip = orders.trips[side]
    if trip and trip.purpose == "explore" then finish(trip, "administrative dispatch", true) end
end

local function cancel(reason, team)
    for side, t in pairs(orders.trips) do
        if not team or team == 5 or team == side then finish(t, reason, true) end
    end
end

local function move(t, point, now, action)
    local controller = t.controller
    if t.requested and now - t.requested < 0.5 then return false, "pending" end
    local goal, radius, half =
        Access.approach(t, point, now, UEHelpers.GetKismetSystemLibrary(), t.crossing)
    if not goal then
        telemetry.route(t, radius, now, action) --@debug
        return false, radius
    end
    local peer = orders.trips[3 - t.side]
    if
        peer
        and peer.goal
        and math.abs(goal.Z - peer.goal.Z) < half
        and range(goal, peer.goal) < radius + peer.radius
    then
        return false, "occupied"
    end
    local paths = StaticFindObject("/Script/AIModule.Default__AIBlueprintHelperLibrary")
    if
        not paths
        or not paths:IsValid()
        or not paths.GetCurrentPath
        or not controller.MoveToLocation
        or not controller.StopMovement
    then
        error("missing controller path interface")
    end
    local accepted = orders.acceptedMove
    if not accepted then
        local results = StaticFindObject("/Script/AIModule.EPathFollowingRequestResult")
        if not results then error("missing move result enum") end
        results:ForEachName(function(name, value)
            if name:ToString():match("([^:]+)$") == "RequestSuccessful" then
                accepted = value
                return true
            end
        end)
        if not accepted then error("unknown move result enum") end
        orders.acceptedMove = accepted
    end
    if orders.trips[t.side] ~= t then return false end
    local status = controller:GetMoveStatus()
    if status ~= 0 then
        if not t.goal or not owns(t, status) then return false end
    elseif controller:IsActivelyMovingOnPath() ~= false then
        return false
    end
    t.requested = now
    telemetry.route(t, "proposed", now, action) --@debug
    telemetry.route(t, "attempted", now, action) --@debug
    if t.crossing then radius = radius / 8 end
    local result = controller:MoveToLocation(goal, radius, false, true, false, false, nil, false)
    if life.measuring then pcall(HFSettings, result == accepted and "move" or "rejected") end
    if orders.trips[t.side] ~= t then return false end
    if result ~= accepted then
        telemetry.route(t, "request rejected", now, action) --@debug
        return false, "rejected"
    end
    t.goal, t.radius, t.half = goal, radius, half
    telemetry.route(t, "accepted", now, action) --@debug
    t.best, t.last = range(t.pawn:K2_GetActorLocation(), goal), now
    return true
end

local function scout(t, entry, now, player)
    if t.controller:GetMoveStatus() ~= 0 or t.controller:IsActivelyMovingOnPath() ~= false then
        return finish(t, "native replacement")
    end
    if t.requested and now - t.requested < 0.5 then return true end
    local point, leg, revisit, bearing, measured, door = Access.survey(
        entry,
        now,
        UEHelpers.GetKismetSystemLibrary(),
        t.bearing,
        life.previous,
        orders.doors,
        player
    )
    --@debug
    if HFHealth and entry.npc.passable then
        telemetry.route(t, "door passage navigable", now)
        entry.npc.passable = nil
    end
    if HFHealth then telemetry.coverage(t, now, leg, measured) end
    --@end
    if door then
        t.leg = leg
        local ok, state = pcall(doors.request, t, door, now, live)
        if not ok then return finish(t, "door interface unavailable") end
        telemetry.route(t, state, now, "ordinary door") --@debug
        return true
    end
    if not point then
        if leg == "sampling" then return true end
        entry.npc.nextApproach = now + 5
        telemetry.autonomy("no reachable destination / officer " .. t.id, true)
        return finish(t, "survey paused")
    end
    local p = t.pawn:K2_GetActorLocation()
    if HFHealth then t.revisit = revisit end --@debug
    t.since, t.origin, t.destination, t.leg, t.bearing =
        now, { X = p.X, Y = p.Y, Z = p.Z }, point, leg, bearing
    t.legOrigin = t.origin
    t.episode, t.stall = nil, nil
    t.moved, t.displacement, t.gain = nil, nil, nil --@debug
    t.nextSide, t.pending, t.waited = nil, nil, nil
    t.crossing = point.next ~= nil
    local accepted, reason = move(t, point, now, "explore")
    if accepted then
        telemetry.autonomy(nil)
        --@debug
        telemetry.autonomy(
            "exploration started / officer " .. t.id,
            true,
            string.format(" / waypoint %.0f cm", range(p, point))
        )
        --@end
        return true
    end
    if orders.trips[t.side] ~= t then return false end
    if reason == "occupied" then return finish(t, "destination reserved") end
    telemetry.autonomy(
        "navigation rejected / officer " .. t.id,
        true,
        " / " .. (reason == "rejected" and "MoveToLocation" or reason or "movement unavailable")
    )
    HFWork("obstruct " .. now .. " " .. leg)
    t.leg, t.goal = nil, nil
    telemetry.route(t, "connection blocked", now) --@debug
    return true
end

local function start(entry, manager, point, now, purpose, episode, player)
    if not entry or now < (entry.npc.nextApproach or 0) then return end
    local controller, pawn = entry.controller, entry.pawn
    local side = controller:GetTeam()
    if
        orders.trips[side]
        or purpose == "explore" and side == orders.guard
        or not Crew.permits(life.settings, side, purpose)
        or not live(entry, manager, side)
        or controller:GetMoveStatus() ~= 0
    then
        return
    end
    local origin = pawn:K2_GetActorLocation()
    local trip = {
        id = entry.npc.id,
        side = side,
        pawn = pawn,
        controller = controller,
        activity = controller.CurrentActivity,
        manager = manager,
        path = controller:GetPathFollowingComponent(),
        purpose = purpose,
        since = now,
        origin = { X = origin.X, Y = origin.Y, Z = origin.Z },
        destination = point,
        episode = episode,
        session = life.session,
    }
    orders.trips[side] = trip
    if purpose == "explore" then
        local ok = telemetry.readField("survey", scout, trip, entry, now, player)
        if not ok then finish(trip, "survey unavailable", true) end
        return ok
    end
    local accepted = telemetry.readField("officer approach", move, trip, point, now, purpose)
    if not accepted and orders.trips[side] == trip then
        if trip.goal then
            finish(trip, "route unavailable", true)
        else
            orders.trips[side] = nil
        end
    end
    if trip.requested then entry.npc.nextApproach = now + 5 end
    return accepted
end

local function abandon(t, now, reason)
    if orders.trips[t.side] ~= t then return false end
    Access:block(Access.cell(t.origin), Access.cell(t.destination), now)
    if t.leg then HFWork("obstruct " .. now .. " " .. t.leg) end
    return finish(t, reason, true)
end

local function detour(job, pair, now)
    local task, officer = pair.task, pair.officer
    if
        task.order
        or task.closed
        or task.reserved
        or (task.stages or 0) >= 2
        or now < (task.recheck or 0)
    then
        return
    end
    if officer.side and orders.trips[officer.side] then return end
    local p, q = officer.pawn:K2_GetActorLocation(), pair.actor:K2_GetActorLocation()
    local d = range(p, q)
    if d <= 180 or math.abs(p.Z - q.Z) > 150 then return end
    task.recheck, task.stages = now + 4, (task.stages or 0) + 1
    local dx, dy = (p.X - q.X) / d, (p.Y - q.Y) / d
    local from = Access.cell(p)
    for _, sign in ipairs({ 1, -1 }) do
        local candidate =
            Access.shifted(p, (135 - d) * dx - sign * 90 * dy, (135 - d) * dy + sign * 90 * dx)
        if
            HFWork("avoid " .. now .. " " .. Access.cell(candidate) .. " " .. from) ~= "yes"
            and start(life.previous[officer.id], job.manager, candidate, now, "approach")
        then
            return true
        end
    end
end

local function choose(job, team, player, now)
    if not HFWork then return end
    if
        job.detour
        and (not life.settings or life.settings.navigation ~= 0)
        and detour(job, job.detour, now)
    then
        return true
    end
    local moving = helpers.groundSpeed(player) > Crew.moving
    local selected = {}
    for _, officer in pairs(team) do
        local side = officer.side or officer.controller:GetTeam()
        if
            Crew.permits(life.settings, side, "explore")
            and side ~= job.guard
            and (not moving or Crew.role(life.settings, side) == "Search")
            and not orders.trips[side]
            and officer.state == "available"
            and not officer.kind
            and not officer.disabled
            and (not officer.npc.work or officer.npc.work == "travel")
            and now >= (officer.npc.nextApproach or 0)
            and officer.controller:IsActivelyMovingOnPath() == false
            and player:GetDistanceTo(officer.pawn) <= Access.explorationRange
            and not (officer.npc.condition and officer.npc.condition.injured)
        then
            local other = selected[side]
            local load = officer.duty and officer.duty.load or 0
            local otherLoad = other and other.duty and other.duty.load or 0
            local preferred = not other or load < otherLoad
            if other and load == otherLoad then
                local completed = officer.duty and officer.duty.completed or 0
                local otherCompleted = other.duty and other.duty.completed or 0
                preferred = completed > otherCompleted
                    or completed == otherCompleted and officer.id < other.id
            end
            if preferred then selected[side] = officer end
        end
    end
    local active = false
    for side = 1, 2 do
        local officer = selected[side]
        if officer then
            if life.measuring then pcall(HFSettings, "exploration") end
            local entry = life.previous[officer.id]
            local ok, started = pcall(start, entry, job.manager, nil, now, "explore", nil, player)
            if ok and started then
                active = true
            else
                officer.npc.nextApproach = now + 5
                if not ok then
                    telemetry.autonomy("movement unavailable / officer " .. officer.id, true)
                end
            end
        end
    end
    return active
end

local function yield(entry, manager, now, episode)
    if not HFWork then return end
    local job = orders.sweep
    local side = entry.controller:GetTeam()
    if job then
        if job.wing and job.wing.free[side] then job = job.wing end
        if job.task and job.task.side == side and job.task.owner ~= entry.npc.id then return end
    end
    local p, goal = entry.pawn:K2_GetActorLocation(), entry.controller:GetImmediateMoveDestination()
    local d = range(p, goal)
    if d < 15 then return end
    local dx, dy = (goal.X - p.X) / d, (goal.Y - p.Y) / d
    for _, other in pairs(life.previous) do
        local peer = other ~= entry
            and other.npc.officerKind == "squad"
            and not other.npc.work
            and other.controller:GetTeam()
        local canYield = peer and not orders.trips[peer]
        if canYield and peer ~= side then
            local intent = orders.intents[peer]
            canYield = not job
                and intent
                and intent == orders.intents[side]
                and other.npc.formedAfter == intent.frame
        end
        if
            canYield
            and entry.pawn:IsSameSquad(other.pawn)
            and entry.pawn:HasLineOfSightToCharacter(other.pawn)
        then
            local q = other.pawn:K2_GetActorLocation()
            local forward = (q.X - p.X) * dx + (q.Y - p.Y) * dy
            local offset = (q.Y - p.Y) * dx - (q.X - p.X) * dy
            if
                math.abs(q.Z - p.Z) < 75
                and forward > 0
                and forward < math.min(205, d)
                and math.abs(offset) < 90
            then
                local first = offset >= 0 and 1 or -1
                for _, sign in ipairs({ first, -first }) do
                    if
                        start(
                            other,
                            manager,
                            Access.shifted(q, -sign * dy * 180, sign * dx * 180),
                            now,
                            "yield",
                            episode
                        )
                    then
                        return true
                    end
                end
            end
        end
    end
end

local function advance(t, seen, manager, now, player, scanError, engaged)
    local entry = seen[t.id]
    if
        not entry
        or scanError
        or not player
        or not now
        or t.session ~= life.session
        or not helpers.same(manager, t.manager)
        or not Crew.permits(life.settings, t.side, t.door and "explore" or t.purpose)
        or entry.controller:GetTeam() ~= t.side
        or not helpers.same(entry.controller, t.controller)
        or not helpers.same(entry.pawn, t.pawn)
        or (not t.door and not helpers.same(t.controller.CurrentActivity, t.activity))
        or not helpers.same(t.controller:GetPathFollowingComponent(), t.path)
    then
        return finish(t, "native replacement", true)
    end
    if engaged then return finish(t, "squad engaged", true) end
    if
        t.purpose == "explore"
        and (
            t.side == orders.guard
            or helpers.groundSpeed(player) > Crew.moving and Crew.role(life.settings, t.side) ~= "Search"
            or player:GetDistanceTo(t.pawn) > Access.explorationRange
        )
    then
        return finish(t, "regrouping", true)
    end
    if t.door then
        if player:IsDeadOrUnconscious() ~= false then return finish(t, "door interrupted") end
        local result = doors.observe(t, seen, now)
        if result then return finish(t, result) end
        return
    end
    if
        not live(entry, manager, t.side)
        or player:IsDeadOrUnconscious() ~= false
        or (entry.npc.condition and entry.npc.condition.injured)
    then
        return finish(t, "suspended", true)
    end
    --@debug
    if HFHealth then
        t.playerDistance = helpers.attempt(function() return player:GetDistanceTo(t.pawn) end)
    end
    --@end
    if t.purpose == "explore" and not t.goal then return scout(t, entry, now, player) end
    local p = t.pawn:K2_GetActorLocation()
    local d = range(p, t.goal)
    local remaining = range(p, t.destination)
    --@debug
    t.displacement, t.gain = range(p, t.origin), range(t.origin, t.destination) - remaining
    --@end
    local status = t.controller:GetMoveStatus()
    local idle = status == 0
    if not idle and not onRoute(t, status) then return finish(t, "native replacement") end
    if d <= t.radius and math.abs(p.Z - t.goal.Z - t.half) <= t.radius then
        if not idle then
            if now - t.since >= 15 then return abandon(t, now, "arrival unconfirmed") end
            return
        end
        if t.destination.next and now - t.requested < 0.5 then return end
        if t.detour then
            local accepted, reason = move(t, t.destination, now, "resume")
            if accepted then
                t.detour, t.resuming = nil, nil
                return
            end
            if now - t.since < 15 and (reason == "pending" or not t.resuming) then
                t.resuming = reason ~= "pending" or t.resuming
                return
            end
            return abandon(t, now, "resume unavailable")
        end
        t.goal = nil
        if t.destination.next then
            t.destination = t.destination.next
            if move(t, t.destination, now, "explore") then return true end
            return abandon(t, now, "passage blocked")
        end
        local length = range(t.legOrigin or t.origin, t.destination)
        local gain = length - remaining
        if t.purpose == "explore" then
            if
                remaining > t.radius
                or gain < length / 2
                or math.abs(p.Z - t.destination.Z) > t.radius
            then
                return abandon(t, now, "ended short")
            end
        end
        if gain > 15 then
            Access:visit(t.id, Access.position(t.pawn, p), now, false)
            if t.purpose == "explore" then
                --@debug
                telemetry.autonomy(
                    "exploration waypoint reached / officer " .. t.id,
                    true,
                    string.format(
                        " / moved %.0f cm in %.1f s",
                        range(p, t.legOrigin),
                        now - t.since
                    )
                )
                telemetry.route(t, "arrived", now)
                --@end
                HFWork("vacate 0 " .. t.leg)
                if HFHealth then t.checkVisit = t.revisit and t.episode end --@debug
                t.leg, t.episode = nil, nil
                return scout(t, entry, now, player)
            end
            return finish(t, "arrived")
        end
        return abandon(t, now, "arrival unconfirmed")
    end
    if idle and not t.pending then return abandon(t, now, "ended short") end
    if d < t.best - 15 and not idle then
        t.best, t.last, t.pending = d, now, nil
        --@debug
        if not t.moved and t.gain > 18 then
            t.moved = true
            telemetry.route(t, t.stall and "progress restored" or "movement resumed", now)
        end
        --@end
    end
    if now - t.since >= 15 then return abandon(t, now, "exhausted") end
    if not t.pending and now - t.last < 5 then return end
    if life.settings and life.settings.navigation == 0 then
        return finish(t, "recovery disabled", true)
    end
    if not t.stall then
        if t.purpose == "yield" then t.episode = nil end
        t.stall = t.last
        t.origin = { X = p.X, Y = p.Y, Z = p.Z }
        t.moved, t.displacement, t.gain = nil, 0, 0 --@debug
        telemetry.route(t, "stall", now) --@debug
        t.nextSide = 1
        local accepted, reason = move(t, t.destination, now, "replan")
        if accepted then return end
        if reason == "rejected" then
            -- Unreal can cancel a move before rejecting its replacement
            t.pending = true
            return
        end
    end
    if remaining > 0 and t.nextSide ~= 0 then
        local sign = t.nextSide
        local dx, dy = (t.destination.X - p.X) / remaining, (t.destination.Y - p.Y) / remaining
        local accepted, reason =
            move(t, Access.shifted(p, -sign * dy * 180, sign * dx * 180), now, "sidestep")
        if reason == "pending" then return end
        if not t.waited and (reason == "busy approach" or reason == "obstructed") then
            t.waited = true
            return
        end
        t.nextSide, t.waited = sign == 1 and -1 or 0, nil
        if accepted then
            t.detour, t.pending = true, nil
            return
        end
        if t.nextSide ~= 0 then
            t.pending = true
            return
        end
    end
    return abandon(t, now, "exhausted")
end

local function update(seen, manager, now, player, scanError)
    if HFWork then doors.changes(now) end
    if not next(orders.trips) then return end
    local engaged = false
    for _, entry in pairs(seen) do
        if entry.npc.officerKind == "squad" and (entry.stage == "combat" or entry.contact) then
            engaged = true
            break
        end
    end
    for side = 1, 2 do
        local t = orders.trips[side]
        if t then
            local ok, reason = pcall(advance, t, seen, manager, now, player, scanError, engaged)
            if not ok then
                finish(t, "route unavailable", true)
                telemetry.readField("officer route", error, reason)
            end
        end
    end
end

return {
    choose = choose,
    recall = recall,
    dispatched = dispatched,
    yield = yield,
    update = update,
    cancel = cancel,
}
