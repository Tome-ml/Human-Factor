local life = require("core/session")
local helpers = require("core/helpers")
local telemetry = require("core/telemetry")
local Crew = require("swat/crew")
local Access = require("swat/access")
local orders = life.orders
local UEHelpers = require("UEHelpers")
local approach = require("swat/approach")

local function restore(edit)
    local a = edit.activity
    if not a:IsValid() then return true end
    if
        a:HasAnyFlags(helpers.templates) or not helpers.ownsActivity(a, edit.controller, edit.pawn)
    then
        return false
    end
    while #edit.fields > 0 do
        local field = edit.fields[#edit.fields]
        if a[field] == true then a[field] = false end
        if a[field] ~= false then return false end
        edit.fields[#edit.fields] = nil
    end
    return true
end

local function undo(npc)
    local edit = npc.routeEdit
    if not edit then return end
    if npc.expired or helpers.attempt(restore, edit) then
        npc.routeEdit = nil
    elseif not edit.failed then
        edit.failed = true
        telemetry.navigation(npc, "restore unavailable") --@debug
    end
end

local function release(npc, reason)
    if npc.recovery and life.measuring and life.gameSeconds then
        local t = npc.recovery
        local outcome = reason == "progress restored" and "restored"
            or t.attempted and "attempt"
            or "watch"
        pcall(HFSettings, "stall " .. outcome .. " " .. (life.gameSeconds - t.stalledAt))
    end
    --@debug
    if npc.recovery then
        telemetry.route(npc.recovery, reason or "observation ended", life.gameSeconds)
    end
    --@end
    npc.recovery, npc.watch = nil, nil
    undo(npc)
end

local function cancel(reason, team)
    local all = not team or team == 5
    local preserve = reason == "menu" or reason == "queued" or reason == "command unavailable"
    if not preserve then
        if all then
            orders.intents = {}
        else
            orders.intents[team] = nil
        end
    end
    approach.cancel(reason or "session ended", team)
    for _, entry in pairs(life.previous) do
        local npc = entry.npc
        if npc.role ~= "swat" then goto continue end
        local side = not all
            and (
                npc.recovery and npc.recovery.side
                or npc.directive and npc.directive.side
                or helpers.attempt(function() return entry.controller:GetTeam() end)
            )
        if all or team == side then
            if HFHealth then npc.finishWatch = nil end --@debug
            if not preserve then
                npc.formedAfter = nil
                npc.obstruction, npc.directive, npc.nextRoute = nil, nil, nil
            end
            release(npc, reason)
        end
        ::continue::
    end
end

local function permitted(manager, side)
    return manager
        and manager:IsValid()
        and not manager:HasAnyFlags(helpers.templates)
        and not Crew.queued(manager.QueuedSwatCommandMap, side)
        and manager:IsSWATTeamHoldingPosition(side) == false
end

local function assignment(npc)
    local job = orders.sweep
    if not job or job.suspended or job.cancel then return end
    if job.wing and job.wing.task and job.wing.task.owner == npc.id then job = job.wing end
    local task = job.task
    if
        task
        and task.owner == npc.id
        and not job.released
        and not job.suspended
        and not task.external
        and not task.handoff
        and not (job.follow and job.follow.sent)
        and task.order
    then
        return task
    end
end

local pathPolicies = { "bRecalculatePathOnBlocked", "bAllowRePathOnInvalidation" }
local function attemptRecovery(t)
    t.attempted = true
    if t.task then t.task.intervened = true end
end

local function enable(npc, t, now)
    local a = t.activity
    local fields = {}
    for _, field in ipairs(pathPolicies) do
        if a[field] == false then fields[#fields + 1] = field end
    end
    if #fields == 0 then return end
    telemetry.route(t, "proposed", now, "path policy") --@debug
    local edit =
        { activity = a, controller = t.controller, pawn = t.pawn, fields = {}, untilTime = now + 4 }
    npc.routeEdit = edit
    attemptRecovery(t)
    telemetry.route(t, "attempted", now, "path policy") --@debug
    for _, field in ipairs(fields) do
        if a[field] == false then
            edit.fields[#edit.fields + 1] = field
            a[field] = true
            if a[field] ~= true then error("native path policy rejected") end
        end
    end
    if #edit.fields > 0 then
        t.acted = true
        npc.nextRoute = now + 20
        telemetry.route(t, "accepted", now, "path policy") --@debug
    end
end

local distance = Access.distance

local function sidestep(t, now)
    local pawn, c, goal = t.pawn, t.controller, t.segment
    local movement = pawn.CharacterMovement
    if
        not goal
        or not movement
        or not movement:IsValid()
        or not helpers.same(movement:GetOwner(), pawn)
        or movement:HasAnyFlags(helpers.templates)
        or not pawn.AddMovementInput
        or (movement.MovementMode ~= 1 and movement.MovementMode ~= 2)
        or pawn:IsPlayerControlled() ~= false
        or pawn:IsPlayingRootMotionFromMontage() ~= false
        or pawn:IsMoveInputIgnored() ~= false
        or c:GetMoveStatus() ~= 3
        or not helpers.same(c:GetPathFollowingComponent(), t.path)
    then
        return
    end
    local input = pawn:GetPendingMovementInputVector()
    if input.X ~= 0 or input.Y ~= 0 or input.Z ~= 0 then return end
    local p = pawn:K2_GetActorLocation()
    local dx, dy = goal.X - p.X, goal.Y - p.Y
    local length = math.sqrt(dx * dx + dy * dy)
    local radius, half = Access.dimensions(pawn)
    if not radius or length <= 2 * radius or math.abs(p.Z - goal.Z) > half + radius then return end
    local endpoint = Access.destination(c)
    if not endpoint or distance(endpoint, t.destination) > 15 then return end
    local system = UEHelpers.GetKismetSystemLibrary()
    local scale = length * math.sqrt(5)
    for side = t.direction or 1, -1, -2 do
        t.direction = side - 2
        local x, y = (dx - 2 * side * dy) / scale, (dy + 2 * side * dx) / scale
        local q = { X = p.X + 2 * radius * x, Y = p.Y + 2 * radius * y, Z = p.Z }
        local finish, _, _, nav = Access.approach(t, q, now, system)
        if finish and nav and nav:NavigationRaycast(pawn, finish, goal, {}, nil, c) == false then
            telemetry.route(t, "proposed", now, "walking input") --@debug
            attemptRecovery(t)
            telemetry.route(t, "attempted", now, "walking input") --@debug
            pawn:AddMovementInput({ X = x, Y = y, Z = 0 }, 1, false)
            local after = pawn:GetPendingMovementInputVector()
            if after.X * x + after.Y * y > 0 then
                t.acted = true
                telemetry.route(t, "accepted", now, "walking input") --@debug
            else
                telemetry.route(t, "input ignored", now) --@debug
            end
            t.nextStep = now + 3
            return
        end
    end
    telemetry.route(t, "no clear sidestep", now) --@debug
end

local function refresh(t, now)
    local a, c = t.activity, t.controller
    if
        not a.SetLocation
        or not a:IsA("/Script/ReadyOrNot.BaseActivity")
        or not Access.signature(
            "BaseActivity:SetLocation",
            "NewLocation:Vector bRequestMove:bool CustomExtent:Vector"
        )
        or a:AllowLocationOverride() ~= true
        or a:GetActivityStatus() ~= 2
        or a:IsNoMoveActivity() ~= false
        or a:IsProgressActivity() ~= false
        or a.bSearchingPath ~= false
        or a.bLastRequestedLocationWaitingForRepath ~= false
        or not helpers.same(c.CurrentActivity, a)
        or not helpers.same(t.path:GetOwner(), c)
        or t.pawn:IsPlayingRootMotionFromMontage() ~= false
    then
        return
    end
    local status = c:GetMoveStatus()
    if status ~= 3 and (status ~= 0 or c:IsActivelyMovingOnPath() ~= false) then return end
    local goal = a:GetLocation()
    local radius, half = Access.dimensions(t.pawn)
    if
        not radius
        or not (distance(goal, a.LastRequestedLocation) <= 1)
        or a:HasReachedLocation(a.MoveAcceptanceRadius) ~= false
    then
        return
    end
    local current, reason
    if status == 3 then
        current, reason = Access.destination(c)
    end
    if t.destination and distance(goal, t.destination) > 15 then return end
    if current then
        if not t.destination or distance(current, t.destination) > 15 then return end
    else
        if status == 3 and reason == "partial" then
            if c:HasPartialPath() ~= true then return end
        elseif
            status == 3
            and (
                (reason ~= "invalid path" and reason ~= "empty path")
                or distance(t.path:GetPathDestination(), goal) > 15
            )
        then
            return
        end
        local origin = t.pawn:K2_GetActorLocation()
        if not (distance(goal, origin) > radius) then return end
        if type(Access.path(t, goal, nil, nil, nil, origin)) ~= "number" then return false end
    end
    telemetry.route(t, "proposed", now, "activity refresh") --@debug
    attemptRecovery(t)
    telemetry.route(t, "attempted", now, "activity refresh") --@debug
    local requested = { X = goal.X, Y = goal.Y, Z = goal.Z }
    a:SetLocation(requested, true, { X = radius, Y = radius, Z = half })
    if status == 0 then t.destination = requested end
    --@debug
    -- SetLocation cannot confirm movement
    telemetry.route(t, "request sent", now, "activity refresh")
    if
        helpers.same(c.CurrentActivity, a)
        and (a.bSearchingPath or a.bLastRequestedLocationWaitingForRepath)
    then
        telemetry.route(t, "path search observed", now, "activity refresh")
    end
    --@end
    t.nextStep = now + 2
    return true
end

local function cornerGain(origin, p, corner, current, displacement)
    if not corner or not current then return end
    if distance(current, corner) <= 15 then
        return distance(origin, corner) - distance(p, corner)
    end
    if corner.next and distance(current, corner.next) <= 15 then
        -- Path indices can advance without movement
        local gain = distance(origin, corner) + distance(corner, current) - distance(p, current)
        if gain <= (displacement or distance(origin, p)) + 15 then return gain end
    end
end

local function follow(npc, t, now)
    local p = t.pawn:K2_GetActorLocation()
    t.displacement = distance(p, t.origin)
    if t.destination then
        t.gain = distance(t.origin, t.destination) - distance(p, t.destination)
    end
    if t.displacement > 15 and not t.moved then
        t.moved = true
        telemetry.route(t, "displacement", now) --@debug
        undo(npc)
    end
    if t.destination and t.displacement > 18 and (t.gain > 18 or t.corner) then
        local current, _, corner = Access.destination(t.controller, npc.watch.goal)
        if current and distance(current, t.destination) > 15 then
            return release(npc, "destination changed")
        end
        t.segmentGain = cornerGain(t.origin, p, t.corner, corner, t.displacement)
        if current and (t.gain > 18 or (t.segmentGain or 0) > 18) then
            npc.obstruction.advanced = true
            return release(
                npc,
                (t.acted or t.refreshed) and "progress restored" or "unassisted progress"
            )
        end
    end
    if now - t.started >= 12 and not t.deferred then
        return release(npc, (t.acted or t.refreshed) and "exhausted" or "no safe action")
    end
    if npc.routeEdit then
        for _, field in ipairs(npc.routeEdit.fields) do
            if t.activity[field] ~= true then return release(npc, "native override") end
        end
        if now >= npc.routeEdit.untilTime then undo(npc) end
    end
end

local targets = {
    collect = "EvidenceItem",
    restrain = "ArrestTarget",
    door = "Door",
    landmark = "CoverLandmark",
}

local function subject(a, purpose, manager, pawn)
    if purpose ~= "report" then return a[targets[purpose]] end
    -- ReportTarget exposes only a script interface
    local target
    manager.ReportQueue:ForEach(function(actor, officer)
        if helpers.same(officer:get(), pawn) then
            if target then
                target = nil
                return true
            end
            target = actor:get()
        end
    end)
    return target
end
local commandRoles = {
    DoArrestTarget = "restrain",
    DoCollectEvidence = "collect",
    DoReportTarget = "report",
    OpenDoor = "door",
    CloseDoor = "door",
}

local function matches(name, purpose)
    if not name or name == "Execute" then return true end
    if name:match("^FallIn") then return purpose == "formation" end
    if name:match("^StackUp") then return purpose == "stack" or purpose == "move" end
    if name:find("Clear") then
        return purpose == "clearing" or purpose == "stack" or purpose == "move"
    end
    if name:match("^SearchAndSecure") then
        return purpose == "search" or purpose == "landmark" or purpose == "move"
    end
    if name:match("^MoveTo") then return purpose == "move" end
    if name == "Hold" or name == "Cover" or name:match("^Focus") then return false end
    return (commandRoles[name] or "native") == purpose
end

local function bind(entry, manager, now)
    local npc, c, pawn = entry.npc, entry.controller, entry.pawn
    local a, side = c.CurrentActivity, c:GetTeam()
    local intent, b = orders.intents[side], npc.directive
    if b and (b.intent ~= intent or b.side ~= side) then
        npc.directive, npc.formedAfter, npc.obstruction = nil, nil, nil
        b = nil
    end
    if not intent then return end
    if b then
        if b.ended then return end
        local current = helpers.same(a, b.activity)
        if
            not helpers.same(b.manager, manager)
            or not helpers.same(b.controller, c)
            or not helpers.same(b.pawn, pawn)
            or not helpers.same(b.path, c:GetPathFollowingComponent())
            or not helpers.possesses(c, pawn)
            or not b.activity:IsValid()
            or not helpers.ownsActivity(b.activity, c, pawn)
        then
            npc.directive, npc.obstruction = nil, nil
            return
        end
        if b.activity:IsActivityComplete() == true then
            -- A staging move can finish before the team stacks or enters
            local name = intent.name or ""
            if
                b.purpose == "move" and (name:match("^StackUp") or name:find("Clear"))
                or b.purpose == "stack" and name:find("Clear")
            then
                npc.directive, npc.obstruction = nil, nil
                return
            end
            if
                commandRoles[name]
                or b.purpose == "native"
                or name:find("_Individual")
                or name:match("^MoveTo%u")
            then
                for team, pending in pairs(orders.intents) do
                    if pending == intent then orders.intents[team] = nil end
                end
            end
            npc.directive, npc.obstruction = { intent = intent, side = side, ended = true }, nil
            return
        end
        if
            b.target and not helpers.same(b.target, subject(b.activity, b.purpose, manager, pawn))
        then
            npc.directive, npc.obstruction = nil, nil
            return
        end
        return current and b.purpose ~= "native"
    end
    if
        now < intent.time
        or not helpers.same(a, npc.activity)
        or not helpers.ownsActivity(a, c, pawn)
        or a:IsActivityComplete() ~= false
        or not manager
        or intent.manager and not helpers.same(manager, intent.manager)
        or intent.team ~= 5 and intent.team ~= side
    then
        return
    end
    local purpose = npc.movementPurpose
    if not purpose and npc.watch and helpers.same(a, c:GetFallinActivity()) then
        purpose = "formation"
    end
    -- Track completion of nonmovement activities without modifying their paths
    if not purpose and entry.stage == "calm" then purpose = "native" end
    if not purpose or not matches(intent.name, purpose) then return end
    local target
    if targets[purpose] or purpose == "report" then
        target = subject(a, purpose, manager, pawn)
        if
            not target
            or not target:IsValid()
            or not helpers.same(target:GetWorld(), pawn:GetWorld())
        then
            return
        end
    end
    npc.directive = {
        intent = intent,
        manager = manager,
        activity = a,
        controller = c,
        pawn = pawn,
        path = c:GetPathFollowingComponent(),
        side = side,
        purpose = purpose,
        target = target,
    }
    return purpose ~= "native"
end

local function recover(entry, manager, now, bound)
    local npc, c, pawn = entry.npc, entry.controller, entry.pawn
    local watch, t, task = npc.watch, npc.recovery, assignment(npc)
    if t and t.task and t.task.state == "completed" then return release(npc, "target complete") end
    local side, a = c:GetTeam(), c.CurrentActivity
    if
        not entry.eligible
        or entry.stage ~= "calm"
        or pawn:IsPlayerControlled() ~= false
        or npc.officerKind ~= "squad"
        or (npc.condition and (npc.condition.unavailable or npc.condition.injured))
        or c.bStopDecisionMaking ~= false
        or not helpers.possesses(c, pawn)
        or not life.channel.adaptive
        or not orders.orderHooks
        or orders.callbackFault
        or entry.recentEnemy
        or orders.inMenu(side)
        or (side ~= 1 and side ~= 2)
        or not permitted(manager, side)
        or not helpers.same(a, npc.activity)
        or a:HasAnyFlags(helpers.templates)
        or not helpers.ownsActivity(a, c, pawn)
        or a:IsActivityPaused() ~= false
        or a:IsActivityComplete() ~= false
        or c:GetActivityQueueCount() ~= 0
    then
        return release(npc, "suspended")
    end
    local trip = orders.trips[side]
    local rejoin = entry.rejoin
        and not trip
        and not orders.intents[side]
        and Crew.supports(life.settings, side, orders.guard)
        and helpers.same(manager.SquadLeader, entry.rejoin)
        and entry.rejoin:IsDeadOrUnconscious() == false
        and not Crew.queued(manager.ClearingQueue, side)
        and helpers.fallingIn(a, c, pawn)
    local door
    if
        trip
        and trip.operator == npc.id
        and helpers.same(trip.toggle, a)
        and helpers.same(trip.door, a.Door)
    then
        door = trip
    end
    if t then
        if
            not helpers.same(t.activity, a)
            or not helpers.same(t.controller, c)
            or t.side ~= side
            or t.door ~= door
            or not helpers.same(t.pawn, pawn)
            or not helpers.same(t.path, c:GetPathFollowingComponent())
            or t.order and (not task or task.order ~= t.order)
            or not t.order
                and not door
                and (not (bound or rejoin) or orders.intents[side] ~= t.intent)
        then
            return release(npc, "native replacement")
        end
        if not watch and t.refreshed and npc.work == "waiting" and now - t.started < 12 then
            undo(npc)
            t.last = now
            return
        end
        if not watch or watch.phase ~= t.phase or now - t.last > 1.5 then
            return release(npc, npc.work == "waiting" and "waiting" or "movement phase ended")
        end
        t.last = now
        follow(npc, t, now)
        if not npc.recovery or not watch.stalled then return end
        if
            (watch.goal or t.segment)
            and (not watch.goal or not t.segment or distance(watch.goal, t.segment) > 15)
        then
            return release(npc, "segment changed")
        end
    else
        if
            not watch
            or not watch.stalled
            or watch.assessed
            or watch.queued ~= 0
            or npc.routeEdit
            or trip and trip.id == npc.id and not door
        then
            return
        end
        local purpose, intent
        if door then
            purpose = "door"
        elseif task then
            if
                task.side ~= side
                or not task.sample
                or not helpers.same(task.sample.activity, a)
                or task.sample.at ~= now
                or now - task.sample.since < 5
            then
                return
            end
            purpose = "routine"
        elseif rejoin then
            purpose = "formation"
        else
            if not bound then return end
            purpose, intent = npc.directive.purpose, npc.directive.intent
            if watch.since < intent.time then return end
            if purpose == "move" then
                local stack = intent.command and intent.command >= 19 and intent.command <= 22
                purpose = Crew.queued(manager.ClearingQueue, side) and "clearing"
                    or stack and "stack"
                    or "move"
            end
        end
        local objective = door or task and task.order or intent or purpose
        local prior = npc.obstruction
        local repeated = prior
            and prior.objective == objective
            and helpers.same(prior.activity, a)
            and helpers.same(prior.controller, c)
            and helpers.same(prior.pawn, pawn)
        if repeated and now < (prior.check or 0) then return end
        local goal, status, corner
        if not watch.idle then
            goal, status, corner = Access.destination(c, watch.goal)
        end
        if repeated and not goal then
            prior.delay = math.min((prior.delay or 0.5) * 2, 8)
            prior.check = now + prior.delay
            if status ~= prior.status then telemetry.navigation(npc, status) end --@debug
            prior.status = status
            prior.unavailable = true
            return
        end
        local p = pawn:K2_GetActorLocation()
        local remaining = goal and distance(p, goal)
        if repeated and prior.goal then
            if distance(goal, prior.goal) <= 15 then
                if
                    remaining >= prior.remaining - 18
                    and (cornerGain(prior.origin, p, prior.corner, corner) or 0) <= 18
                then
                    prior.check = now + 8
                    local path = helpers.attempt(Access.path, entry, goal, nil, nil, nil, p)
                    local wasUnavailable = prior.unavailable
                    prior.unavailable = type(path) ~= "number"
                    if prior.unavailable or not wasUnavailable then return end
                end
            elseif not prior.advanced then
                return
            end
        end
        t = {
            id = npc.id,
            side = side,
            activity = a,
            controller = c,
            pawn = pawn,
            phase = watch.phase,
            since = watch.since,
            path = c:GetPathFollowingComponent(),
            task = task,
            order = task and task.order,
            purpose = purpose,
            stalledAt = now,
            started = now,
            last = now,
            segment = watch.goal,
            intent = intent,
            command = intent and intent.command, --@debug
            origin = { X = p.X, Y = p.Y, Z = p.Z },
            destination = goal,
            corner = corner,
            door = door,
        }
        npc.recovery, watch.assessed = t, true
        npc.obstruction = {
            objective = objective,
            activity = a,
            controller = c,
            pawn = pawn,
            goal = goal,
            corner = corner,
            origin = t.origin,
            status = status,
            remaining = remaining,
        }
        telemetry.route(t, "stall", now) --@debug
        if repeated and not prior.goal then telemetry.route(t, "destination observed", now) end --@debug
        if status then telemetry.route(t, status, now) end --@debug
        if now >= (npc.nextRoute or 0) then enable(npc, t, now) end
    end
    if HFWork and now >= (t.pathCheck or t.started + 2) and (not t.reachable or t.deferred) then
        local current, status, corner
        if not watch.idle then
            current, status, corner = Access.destination(c, t.segment)
        end
        t.incomplete = watch.idle
            or status == "partial"
            or status == "invalid path"
            or status == "empty path"
        if current then
            if t.destination and distance(current, t.destination) > 15 then
                return release(npc, "destination changed")
            end
            if not t.destination then
                local p = pawn:K2_GetActorLocation()
                t.corner, npc.obstruction.corner = corner, corner
                t.origin, t.destination = { X = p.X, Y = p.Y, Z = p.Z }, current
                npc.obstruction.origin, npc.obstruction.goal, npc.obstruction.remaining =
                    t.origin, current, distance(p, current)
                telemetry.route(t, "destination observed", now) --@debug
            end
            status = helpers.attempt(Access.path, entry, current)
            t.reachable = type(status) == "number"
            if t.reachable and t.deferred then
                t.started, t.deferred = now, nil
                t.checkedRefresh = t.refreshed
                telemetry.route(t, "route available", now) --@debug
            end
        end
        t.delay = math.min((t.delay or 1) * 2, 8)
        t.pathCheck = now + t.delay
        npc.obstruction.unavailable = not t.reachable
        if t.destination and not t.reachable and not t.refreshed then t.deferred = true end
        if t.destination and (status == "partial" or status == "no path") then
            local goal = task and task.cell or Access.cell(t.destination)
            Access:block(Access.cell(t.origin), goal, now)
            telemetry.route(t, status, now) --@debug
        end
    end
    if not rejoin and not t.yielded and now - t.started < 12 and now >= (t.retry or 0) then
        t.retry = now + 2
        if approach.yield(entry, manager, now, t.episode) then
            t.yielded, t.acted = true, true
            telemetry.route(t, "teammate yielding", now) --@debug
        end
    end
    if now - t.started >= (t.yielded and 5 or 2) then
        local retry = not rejoin
            and watch.idle
            and t.refreshed
            and not t.moved
            and now >= (t.retryIdle or math.huge)
        if
            retry
            or (t.reachable or t.incomplete)
                and not t.checkedRefresh
                and now >= (t.refreshCheck or 0)
        then
            local refreshed = helpers.attempt(refresh, t, now)
            t.retryIdle = not retry and watch.idle and refreshed and now + 6 or nil
            t.refreshed = t.refreshed or refreshed
            t.checkedRefresh = t.refreshed ~= false
            if not t.checkedRefresh then
                t.deferred, t.refreshCheck = true, t.pathCheck
            elseif t.deferred and (t.refreshed or not t.destination) then
                t.started, t.deferred = now, nil
            end
        end
        if not rejoin and t.reachable and (t.direction or 1) >= -1 and now >= (t.nextStep or 0) then
            sidestep(t, now)
        end
    end
    if (t.acted or t.refreshed) and not t.accepted then
        local p = pawn:K2_GetActorLocation()
        t.accepted, t.origin, t.moved = now, { X = p.X, Y = p.Y, Z = p.Z }, nil
    end
    --@debug
    if HFHealth and (t.acted or t.refreshed) and not task and not door and t.destination then
        npc.finishWatch = t
    end
    --@end
end

local function step(entry, manager, now)
    local npc = entry.npc
    --@debug
    if HFHealth and npc.finishWatch then
        helpers.attempt(telemetry.followActivity, entry, now, Access)
    end
    --@end
    if not npc.recovery and npc.routeEdit then undo(npc) end
    if not now then return release(npc) end
    local bound = (npc.directive or next(orders.intents))
        and helpers.attempt(bind, entry, manager, now)
    if life.settings and life.settings.navigation == 0 then return release(npc) end
    if npc.recovery or npc.work == "stalled" then
        local ok, reason = pcall(recover, entry, manager, now, bound)
        if not ok then
            release(npc, "recovery unavailable")
            telemetry.readField("native path recovery", error, reason)
        end
    end
end

return {
    step = step,
    release = release,
    cancel = cancel,
    assignment = assignment, --@debug
}
