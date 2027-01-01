local life = require("core/session")
local orders = life.orders
local Crew = require("swat/crew")
local helpers = require("core/helpers")
local perceptionOps = require("npc/perception")
local doors = require("swat/doors")

local activityStatus = { [0] = "uninitialized", "initialized", "started", "paused", "complete" } --@debug
-- Allow space for a door swing and for a player turning back through the formation
local spacingRange = { door = 260, player = 240, stalled = 205, waiting = 205 }
local function trailing(pawn, other, officers)
    if not other:IsValid() then return false end
    local priority = officers[other:GetAddress()]
    if not priority or helpers.same(pawn, other) or pawn:IsSameSquad(other) ~= true then
        return false
    end
    local p, q = pawn:K2_GetActorLocation(), other:K2_GetActorLocation()
    local dx, dy = q.X - p.X, q.Y - p.Y
    local dist = dx * dx + dy * dy
    local range = spacingRange[priority] or 160
    if dist >= range * range or math.abs(q.Z - p.Z) >= 75 then return false end
    local v = pawn:GetVelocity()
    local speed = v.X * v.X + v.Y * v.Y
    local forward = dx * v.X + dy * v.Y
    if speed <= 25 * 25 or forward <= 0 or forward * forward <= dist * speed * 0.7 then
        return false
    end
    local u = other:GetVelocity()
    if forward <= dx * u.X + dy * u.Y or pawn:HasLineOfSightToCharacter(other) ~= true then
        return false
    end
    if priority == "player" then return "player spacing" end
    if spacingRange[priority] or priority == "working" then
        return "task spacing"
    end
    return v.X * u.X + v.Y * u.Y > 0 and "spacing"
end

local function moveGoal(controller, activity, idle)
    local v = idle and activity.LastRequestedLocation or controller:GetImmediateMoveDestination()
    local x, y, z = v.X, v.Y, v.Z
    if helpers.finite(x) and helpers.finite(y) and helpers.finite(z) then
        return { X = x, Y = y, Z = z }
    end
end

local function monitorMove(npc, now, position, phase, queued, stopped, goal, idle)
    local prior = npc.watch
    local sameStep = prior
        and prior.idle == idle
        and prior.phase == phase
        and prior.queued == queued
        and now >= prior.time
        and now - prior.time <= 1.5
    local x, y, z = position.x, position.y, position.z
    local horizontal = sameStep and (x - prior.x) ^ 2 + (y - prior.y) ^ 2
    local moved = sameStep and horizontal + (z - prior.z) ^ 2 > 15 * 15
    local sameSegment = sameStep
        and (
            not goal and not prior.goal
            or goal
                and prior.goal
                and (goal.X - prior.goal.X) ^ 2 + (goal.Y - prior.goal.Y) ^ 2 + (goal.Z - prior.goal.Z) ^ 2 <= 15 * 15
        )
    -- Pacing resets the stationary timer
    local remaining = goal
        and (not sameSegment or moved)
        and math.sqrt((goal.X - x) ^ 2 + (goal.Y - y) ^ 2 + (goal.Z - z) ^ 2)
    if
        not sameSegment
        or moved
            and (stopped >= 0.5 or remaining and remaining < prior.best - 15 or horizontal > 90 ^ 2)
    then
        npc.watch = {
            since = now,
            time = now,
            x = x,
            y = y,
            z = z,
            phase = phase,
            queued = queued,
            goal = goal,
            best = remaining,
            idle = idle,
        }
        return false
    end
    prior.time = now
    if moved and not prior.away then
        prior.away = true
    elseif not moved and prior.away then
        prior.away = nil
        prior.returns = (prior.returns or 0) + 1
    end
    prior.stalled = now - prior.since >= 5
        and not moved
        and (idle or stopped >= 5 or (prior.returns or 0) >= 2)
    return prior.stalled
end

local function teamActivity(c, a)
    if helpers.same(a, c.ToggleDoorActivity) and a:IsA("/Script/ReadyOrNot.ToggleDoorActivity") then
        return "door"
    end
    if
        helpers.same(a, c.BreachAndClearActivity)
        and a:IsA("/Script/ReadyOrNot.TeamBreachAndClearActivity")
        and a.bIsSwapping == false
    then
        return "clearing"
    end
    if
        helpers.same(a, c.StackUpActivity)
        and a:IsA("/Script/ReadyOrNot.TeamStackUpActivity")
        and a.bIsSwapping == false
    then
        return "stack"
    end
    if
        helpers.same(a, c.SearchLandmarkActivity)
        and a:IsA("/Script/ReadyOrNot.SearchLandmarkActivity")
    then
        return "landmark"
    end
    if
        helpers.same(a, c.SearchAndSecureActivity)
        and a:IsA("/Script/ReadyOrNot.SearchAndSecureActivity")
    then
        return "search"
    end
end

local function teammate(controller, pawn, npc, now, entry, player)
    npc.movementPurpose = nil
    if entry then entry.rejoin = nil end
    local activity = controller.CurrentActivity
    local old = npc.activity
    if old and not helpers.same(old, activity) then
        npc.activity, npc.watch, npc.paused, npc.yieldEpisode = nil, nil, nil, nil
        --@debug
        npc.lastActivity = "previous outcome unknown"
        if old:IsValid() and helpers.same(old:GetOwningController(), controller) then
            local complete = old:IsActivityComplete()
            if type(complete) == "boolean" then
                npc.lastActivity = old:GetClass():GetFName():ToString()
                    .. (
                        complete and " complete"
                        or old:IsActivityPaused() and " interrupted"
                        or " incomplete"
                    )
            end
        end
        --@end
    end
    if
        not activity
        or not activity:IsValid()
        or activity:HasAnyFlags(helpers.templates)
        or not helpers.ownsActivity(activity, controller, pawn)
    then
        npc.watch = nil
        return false
    end
    local status = activity:GetActivityStatus()
    --@debug
    local name = activity:GetClass():GetFName():ToString()
    npc.task = name .. " / " .. (activityStatus[status] or "?")
    if status == 3 then
        npc.paused = activity
    elseif status == 2 and helpers.same(npc.paused, activity) then
        npc.lastActivity, npc.paused = "native activity resumed", nil
    else
        npc.paused = nil
    end
    --@end
    if status ~= 2 or not now or controller.bStopDecisionMaking ~= false then
        npc.watch = nil
        return false
    end
    npc.activity = activity
    local intent = next(orders.intents) and orders.intents[controller:GetTeam()]
    local purpose
    if helpers.same(activity, controller:GetFallinActivity()) then
        purpose = "formation"
    elseif helpers.same(activity, controller:GetMoveActivity()) then
        purpose = "move"
    elseif helpers.same(activity, controller:GetReportTargetActivity()) then
        purpose = "report"
    elseif helpers.same(activity, controller:GetArrestTargetActivity()) then
        purpose = "restrain"
    elseif helpers.same(activity, controller:GetCollectEvidenceActivity()) then
        purpose = "collect"
    elseif
        helpers.attempt(
            function() return helpers.same(activity, controller:GetMoveToActivity()) end
        )
    then
        purpose = "move"
    elseif intent or next(orders.trips) then
        purpose = helpers.attempt(teamActivity, controller, activity)
    end
    if not purpose then
        npc.watch, npc.passage = nil, nil
        return false
    end
    npc.movementPurpose = purpose
    local admin = purpose == "report" or purpose == "restrain" or purpose == "collect"
    local progress = activity:IsProgressActivity()
    if
        progress == true
        or pawn:IsFullBodyMontagePlaying() ~= false
        or pawn.IsPlayingRootMotionFromMontage
            and pawn:IsPlayingRootMotionFromMontage() ~= false
    then
        npc.watch = nil
        npc.task = npc.task .. " / engaged" --@debug
        return admin and "working"
    end
    local tolerance, stopped = activity.MoveAcceptanceRadius, activity.TimeNotMoving
    local path = controller:GetPathFollowingComponent()
    if
        not helpers.finite(tolerance)
        or tolerance < 0
        or not helpers.finite(stopped)
        or stopped < 0
        or not path
        or not path:IsValid()
        or path:HasAnyFlags(helpers.templates)
        or not helpers.same(path:GetOwner(), controller)
        or not path:IsA("/Script/ReadyOrNot.ReadyOrNotPathFollowingComp")
    then
        npc.watch = nil
        return false
    end
    local door, position = doors.sample(npc, pawn, path, now)
    if entry and HFWork then entry.routePoint = position end
    local searching = activity.bSearchingPath ~= false
        or activity.bLastRequestedLocationWaitingForRepath ~= false
        or stopped >= 0.5
            and controller.IsFindingAnyPath
            and controller:IsFindingAnyPath() == true
    local move = controller:GetMoveStatus()
    if
        entry
        and player
        and purpose == "formation"
        and not intent
        and (move == 0 or stopped >= 0.5)
    then
        local side = controller:GetTeam()
        if
            Crew.supports(life.settings, side, orders.guard)
            and not orders.trips[side]
            and player:GetDistanceTo(pawn) > Crew.localRange
        then
            entry.rejoin = player
        end
    end
    local idle = move == 0
        and (admin or intent or entry and entry.rejoin or purpose == "door")
        and activity.SetLocation
        and activity.AllowLocationOverride
        and controller:IsActivelyMovingOnPath() == false
        and activity.LastRequestedLocation ~= nil
    if
        progress ~= false
        or pawn.bIsWaiting ~= false
        or activity:IsNoMoveActivity() ~= false
        or pawn.bIsPairedInteractionPlaying ~= false
        or pawn:IsPlayingCarryAnims() ~= false
        or activity:IsActivityPaused() ~= false
        or activity:IsActivityComplete() ~= false
        or activity:HasReachedLocation(tolerance) ~= false
        or searching
        or (move ~= 3 and not idle)
        or door
        or not position
    then
        npc.watch = nil
        npc.task = npc.task .. " / waiting or engaged" --@debug
        if pawn.bIsWaiting == true or door or searching then return "waiting" end
        return false
    end
    local phase, queued = activity:GetActiveStateID(), controller:GetActivityQueueCount()
    if not helpers.finite(phase) or not helpers.finite(queued) then
        npc.watch = nil
        return false
    end
    if stopped >= 5 and (helpers.attempt(helpers.groundSpeed, pawn) or 0) > 25 then
        npc.watch = nil
    end
    local goal
    if idle or stopped >= 0.5 or intent or npc.recovery then
        goal = helpers.attempt(moveGoal, controller, activity, idle)
    end
    if monitorMove(npc, now, position, phase, queued, stopped, goal, idle) then
        npc.task = npc.task .. " / possible stall" --@debug
        return "stalled"
    end
    if stopped > 0.5 or controller:IsActivelyMovingOnPath() ~= true then return false end
    return admin and "working" or "travel"
end

local function spacing(controller, pawn, officers, npc)
    local other = pawn.AvoidingCharacter
    local context = other and trailing(pawn, other, officers)
    if context then return context end
    for _, actor in ipairs(perceptionOps.sightActors(controller, npc) or {}) do
        context = trailing(pawn, actor, officers)
        if context then return context end
    end
    return false
end

return {
    spacing = spacing,
    teammate = teammate,
}
