local scenario, fixtures = ...
if scenario == "navigation" then
    local env, loaded, session, bridge =
        fixtures.env, fixtures.loaded, fixtures.session, fixtures.bridge
    local object, yes, no, zero = fixtures.object, fixtures.yes, fixtures.no, fixtures.zero
    local emit, orders = fixtures.emit, fixtures.orders
    local a, c, pawn = fixtures.a, fixtures.c, fixtures.pawn
    local player, manager, seen = fixtures.player, fixtures.manager, fixtures.seen
    local command, opportunity, ledger, pair =
        fixtures.command, fixtures.opportunity, fixtures.ledger, fixtures.pair
    local returns = fixtures.returns
    local routing, spacing = loaded["swat/navigation"], loaded["swat/spacing"]
    local entry, following = seen[1], object(6)
    local member = entry.npc
    member.id = 2
    session.previous[2] = entry
    pawn.K2_GetActorLocation = returns({ X = 0, Y = 0, Z = 0 })
    c.GetMoveStatus, c.GetPathFollowingComponent = returns(3), returns(following)
    c.GetImmediateMoveDestination = function() return { X = 750, Y = 0, Z = 0 } end
    following.GetOwner, following.IsA, following.HasAnyFlags, following.PendingDoor =
        returns(c), yes, no, object(7)
    a.GetActiveStateID = zero
    a.GetClass = function()
        return {
            GetFName = function()
                return { ToString = function() return "FallIn" end }
            end,
        }
    end
    a.MoveAcceptanceRadius, a.TimeNotMoving = 30, 6
    a.HasReachedLocation, a.IsNoMoveActivity = no, no
    a.bRecalculatePathOnBlocked, a.bAllowRePathOnInvalidation = false, true
    orders.intents[1] = { team = 1, time = 5 }
    local function step(t)
        member.work = spacing.teammate(c, pawn, member, t)
        routing.step(entry, manager, t)
    end
    for t = 5, 11 do
        step(t)
        assert(member.work == "waiting" and not member.routeEdit)
    end
    following.PendingDoor = nil
    for t = 12, 16 do
        step(t)
        assert(not member.routeEdit)
    end
    manager.IsSWATTeamHoldingPosition = yes
    step(17)
    assert(member.work == "stalled" and not member.routeEdit)
    manager.IsSWATTeamHoldingPosition = no
    for t = 18, 22 do
        step(t)
        assert(not member.routeEdit)
    end
    step(23)
    assert(member.routeEdit and a.bRecalculatePathOnBlocked)
    command(1, 103, "Cancel")
    assert(
        not next(orders.intents)
            and not member.routeEdit
            and not a.bRecalculatePathOnBlocked
            and a.bAllowRePathOnInvalidation
    )
    step(39)
    assert(not member.routeEdit)
    orders.intents[1] = { team = 1, time = 40 }
    c.GetFallinActivity, c.GetMoveActivity = function() end, function() return a end
    manager.ClearingQueue = { true }
    for t = 41, 46 do
        step(t)
    end
    assert(member.routeEdit and a.bRecalculatePathOnBlocked)
    pawn.K2_GetActorLocation = returns({ X = 80, Y = 0, Z = 0 })
    step(47)
    assert(not member.routeEdit and not a.bRecalculatePathOnBlocked)
    for t = 48, 70 do
        step(t)
    end
    assert(not member.routeEdit and not a.bRecalculatePathOnBlocked)
    manager.ClearingQueue = {}
    routing.cancel()

    local approach = loaded["swat/approach"]
    local find = env.StaticFindObject
    local at = { X = 0, Y = 0, Z = 90 }
    local function position() return at end
    local functions = {}
    env.PropertyTypes = {
        StructProperty = "Vector",
        ObjectProperty = "Actor",
        ClassProperty = "class",
        BoolProperty = "bool",
        EnumProperty = "ETeamType",
    }
    local function signature(fields)
        return {
            IsValid = yes,
            GetFunctionFlags = function() return 0x400 end,
            ForEachProperty = function(_, visit)
                for name, kind in fields:gmatch("(%w+):(%w+)") do
                    local function label(s)
                        return { ToString = function() return s end }
                    end
                    local function ref()
                        return { GetFName = function() return label(kind) end }
                    end
                    visit({
                        GetFName = function() return label(name) end,
                        IsA = function(_, typ)
                            return kind == typ
                                or kind:match("^E") and typ == "ETeamType"
                                or kind == "Door" and typ == "Actor"
                        end,
                        GetStruct = ref,
                        GetPropertyClass = ref,
                        GetEnum = ref,
                    })
                end
            end,
        }
    end
    local corner
    ---@type {X:number, Y:number, Z:number}?
    local destination
    local moves, stops, incomplete = 0, 0, false
    local function route(v)
        return {
            IsValid = yes,
            IsPartial = no,
            GetPathLength = function() return math.sqrt((v.X - at.X) ^ 2 + (v.Y - at.Y) ^ 2) end,
            PathPoints = {
                ForEach = function(_, visit)
                    visit(1, { get = function() return v end })
                end,
            },
        }
    end
    local nav = {
        IsValid = yes,
        NavigationRaycast = no,
        FindPathToLocationSynchronously = function(_, _, _, goal) return route(goal) end,
    }
    env.StaticFindObject = function(key)
        if functions[key] then return functions[key] end
        if key == "/Script/ReadyOrNot.RoomVolume" then return object(28) end
        if key == "/Script/NavigationSystem.Default__NavigationSystemV1" then return nav end
        if key == "/Script/AIModule.Default__AIBlueprintHelperLibrary" then
            return {
                IsValid = yes,
                GetCurrentPath = function()
                    if not destination then return end
                    local result = route(destination)
                    if corner then
                        result.PathPoints.ForEach = function(_, visit)
                            visit(1, { get = function() return corner end })
                            visit(2, { get = function() return destination end })
                        end
                    end
                    result.IsPartial = function() return incomplete end
                    return result
                end,
            }
        end
        if key == "/Script/AIModule.EPathFollowingRequestResult" then
            return {
                ForEachName = function(_, visit)
                    visit({ ToString = function() return "Result::RequestSuccessful" end }, 8)
                end,
            }
        end
        return find(key)
    end
    local room = object(29)
    room.RoomGroupID, room.IsA = 1, yes
    room.GetWorld = pawn.GetWorld
    pawn.IsOverlappingActor = yes
    pawn.GetOverlappingActors = function(_, out) out[1] = room end
    local blocked = false
    loaded.UEHelpers.GetKismetSystemLibrary =
        returns({ SphereTraceSingle = function() return blocked end })
    player.K2_GetActorLocation, player.GetDistanceTo = position, zero
    pawn.K2_GetActorLocation, pawn.GetActorForwardVector =
        position, function() return { X = 1, Y = 0 } end
    pawn.IsPlayingRootMotionFromMontage, pawn.IsPlayerControlled = no, no
    pawn.CapsuleComponent = {
        IsValid = yes,
        GetOwner = function() return pawn end,
        GetScaledCapsuleRadius = function() return 35 end,
        GetScaledCapsuleHalfHeight = function() return 90 end,
    }
    do
        local work, query = env.HFWork, nav.FindPathToLocationSynchronously
        for shift = 0, 1 do
            local sweeps, walks, result = 0, 0
            env.HFWork = function(request)
                if request:match("^survey ") then return "probe 0 0 140 0 90" end
                if request:match("^observe ") then
                    result = request:match("^observe %S+ %d+ %d+ %d+ (%a+)")
                end
                return ""
            end
            nav.FindPathToLocationSynchronously = function(_, _, _, goal)
                local path = route({ X = goal.X + shift, Y = goal.Y, Z = goal.Z })
                local last = path.PathPoints.ForEach
                function path.PathPoints:ForEach(visit)
                    walks = walks + 1
                    for i = 1, 15 * shift do
                        if visit(i, { get = returns(goal) }) then return end
                    end
                    last(self, visit)
                end
                return path
            end
            loaded["swat/access"].survey(entry, 1, {
                SphereTraceSingle = function(_, _, _, q, r)
                    if r == 35 then sweeps = sweeps + 1 end
                    return r == 35 and q.X == 141
                end,
            }, nil, seen)
            assert(sweeps == 1 + shift and result == (shift == 0 and "open" or "blocked"))
            assert(walks == 1 + shift)
        end
        env.HFWork, nav.FindPathToLocationSynchronously = work, query
    end
    local function none() return { IsValid = no } end
    c.TargetingComponent = {
        IsValid = yes,
        GetOwner = function() return c end,
        GetTrackedTarget = none,
        GetLastKnownEnemy = none,
    }
    c.IsA, c.GetFallinActivity = yes, returns(a)
    c.GetMoveStatus = function() return destination and 3 or 0 end
    c.MoveToLocation = function(_, goal, _, _, usePath, _, _, _, partial)
        assert(usePath and not partial)
        destination, moves = goal, moves + 1
        return 8
    end
    c.StopMovement = function()
        stops, destination = stops + 1, nil
    end
    local function explore(now)
        local o = { npc = member, id = 2, state = "available", pawn = pawn, controller = c }
        return approach.choose({ manager = manager }, { o }, player, now)
    end
    local function update(now) approach.update(session.previous, manager, now, player) end
    local function tower()
        local previous, coordinator, clock =
            session.previous, orders.coordinator, session.gameSeconds
        local query = nav.FindPathToLocationSynchronously
        -- Tower spawn on 155543, capsule center at 132.15 and projected floor at 50
        local positions = {
            { X = 349, Y = -721, Z = 132.15 },
            { X = 347, Y = -822, Z = 132.15 },
            { X = 149, Y = -821, Z = 132.15 },
            { X = 222, Y = -806, Z = 132.15 },
        }
        nav.K2_ProjectPointToNavigation = function(_, _, point, floor)
            floor.X, floor.Y, floor.Z = point.X, point.Y, 50
            return true
        end
        nav.FindPathToLocationSynchronously = function(_, _, origin, goal)
            if math.abs(origin.Z - 50) > 20 or math.abs(goal.Z - 50) > 20 then
                return { IsValid = yes, IsPartial = no, GetPathLength = returns(-1) }
            end
            local path = route(goal)
            path.GetPathLength = returns(loaded["swat/access"].distance(origin, goal))
            return path
        end
        local squad, goals = {}, {}
        local function inherit(id, base)
            return setmetatable(object(id), { __index = base })
        end
        for id = 1, 4 do
            local side = id <= 2 and 1 or 2
            local p, ctrl = inherit(id + 200, pawn), inherit(id + 210, c)
            local fall, path = inherit(id + 220, a), inherit(id + 230, following)
            ctrl.Pawn, p.Controller, ctrl.GetTeam = p, ctrl, returns(side)
            ctrl.CurrentActivity = fall
            ctrl.GetFallinActivity = function() return object(fall:GetAddress()) end
            ctrl.GetArrestTargetActivity, ctrl.GetCollectEvidenceActivity = none, none
            ctrl.GetReportTargetActivity = none
            fall.GetOwningController, fall.GetCharacter = returns(ctrl), returns(p)
            fall.HasReachedLocation, fall.IsProgressActivity = yes, yes
            fall.MoveAcceptanceRadius = 10
            ctrl.GetPathFollowingComponent, path.GetOwner = returns(path), returns(ctrl)
            ctrl.TargetingComponent = inherit(id + 240, c.TargetingComponent)
            ctrl.TargetingComponent.GetOwner = returns(ctrl)
            ctrl.TargetingComponent.HasAnyFlags, ctrl.TargetingComponent.GetTimeSinceLastSeenEnemy =
                no, returns(86400)
            p.CapsuleComponent = inherit(id + 250, pawn.CapsuleComponent)
            p.CapsuleComponent.GetOwner = returns(p)
            p.CapsuleComponent.GetScaledCapsuleRadius = returns(20)
            p.IsDeadOrUnconscious, p.IsIncapacitated, p.GetDistanceTo = no, no, returns(120)
            p.K2_GetActorLocation = function() return positions[id] end
            ctrl.GetMoveStatus = function() return goals[id] and 3 or 0 end
            ctrl.MoveToLocation = function(_, goal, radius, _, usePath, _, _, _, partial)
                assert(goal.Z == 50 and radius == 20 and usePath and not partial)
                goals[id] = goal
                return 8
            end
            ctrl.StopMovement = function() goals[id] = nil end
            squad[id] = {
                pawn = p,
                controller = ctrl,
                npc = { id = id, role = "swat", officerKind = "squad" },
                eligible = true,
                stage = "calm",
            }
        end
        local coordination = loaded["swat/coordination"]
        local function poll(now)
            now = now + clock
            if not orders.sweep then opportunity(squad, 0, now, player) end
            update(now)
            if orders.sweep then coordination.administer(squad, 0, now, player) end
        end
        local function reset()
            coordination.endSweep("test")
            routing.cancel()
            HFWork("reset 0")
            orders.readyTeam, orders.lastCommand, orders.commandAt = nil, nil, {}
            goals = {}
        end
        reset()
        session.previous, orders.coordinator = squad, nil
        local previousSight = session.sightCache
        session.sightCache = {}
        for _, entry in ipairs(squad) do
            session.sightCache[entry.controller:GetAddress()] =
                { pawn = entry.pawn, visible = {}, status = "empty" }
        end
        session.channel.incoming.stamp = os.time()
        command(5, 2, "FallIn")
        assert(orders.intents[1] and orders.intents[2])
        local arrived
        for i = 0, 90 do
            poll(i * 0.5)
            if i < 4 then assert(not orders.sweep and not next(goals)) end
            if arrived and goals[arrived] then break end
            for id, goal in pairs(goals) do
                arrived = arrived or id
                positions[id] = { X = goal.X, Y = goal.Y, Z = goal.Z + 90 }
                goals[id] = nil
            end
        end
        assert(arrived, "Gold did not explore after Fall In")
        assert(orders.guard and not orders.trips[orders.guard])
        assert(goals[arrived], "Exploration stopped after reaching the first destination")
        command(5, 103, "Cancel")
        assert(not next(orders.trips))
        reset()
        for _, id in ipairs({ 1, 3 }) do
            squad[id].controller:GetPathFollowingComponent().PendingDoor = object(280 + id)
        end
        for i = 0, 18 do
            poll(46 + i * 0.5)
            if next(goals) then break end
        end
        assert(not goals[1] and not goals[3])
        assert(goals[2] or goals[4], "Officers waiting at doors starved their teammates")
        for _, id in ipairs({ 1, 3 }) do
            squad[id].controller:GetPathFollowingComponent().PendingDoor = nil
        end
        reset()
        for red = 0, 3 do
            for blue = 0, 3 do
                session.settings.redTeam, session.settings.blueTeam = red, blue
                poll(55)
                assert(orders.readySides == (red == 3 and 0 or 1) + (blue == 3 and 0 or 2))
            end
        end
        session.settings.redTeam, session.settings.blueTeam = 1, 3
        for _, preferred in ipairs({ 2, 1 }) do
            reset()
            for i = 1, 2 do
                squad[i].npc.shadow = {
                    duties = {
                        restrain = 0,
                        report = 0,
                        collect = 0,
                        scout = i == preferred and 5 or -5,
                    },
                }
            end
            for step = 0, 16 do
                poll(56 + step / 2)
                if orders.trips[1] then break end
            end
            assert(orders.trips[1].id == preferred and not orders.trips[2])
            squad[1].npc.shadow, squad[2].npc.shadow = nil, nil
        end
        reset()
        session.settings.redTeam, session.settings.blueTeam = 2, 2
        local function queue(side)
            return { true, ForEach = function(_, visit) visit({ get = returns(side) }) end }
        end
        for side = 1, 2 do
            manager.ActiveCommandTeam = side
            manager.QueuedSwatCommandMap = queue(side)
            poll(55)
            assert(orders.readySides == 3 - side)
            manager.QueuedSwatCommandMap, manager.ClearingQueue = {}, queue(3 - side)
            poll(55)
            assert(orders.readySides == side)
            manager.ClearingQueue = {}
            orders.menuOpen = side
            poll(55)
            assert(orders.readySides == 3 - side)
            orders.menuOpen = nil
        end
        manager.ActiveCommandTeam = 5
        squad[1].npc.condition, squad[2].npc.condition =
            { unavailable = true }, { unavailable = true }
        poll(55)
        assert(orders.readySides == 2 and orders.guard == 2)
        squad[1].npc.condition, squad[2].npc.condition = nil, nil
        manager.QueuedSwatCommandMap = queue(5)
        poll(55)
        assert(orders.readySides == 0)
        manager.QueuedSwatCommandMap = { true }
        poll(56)
        assert(orders.readySides == 0)
        manager.QueuedSwatCommandMap, manager.ClearingQueue = {}, { true }
        poll(57)
        assert(orders.readySides == 0)
        manager.ClearingQueue = {}
        manager.IsSWATTeamHoldingPosition = function(_, side) return side == 1 end
        poll(58)
        assert(orders.readySides == 2)
        manager.IsSWATTeamHoldingPosition = no
        local first, second = squad[1], squad[2]
        first.controller.IsActivelyMovingOnPath = yes
        poll(59)
        assert(orders.readySides == 3 and not first.idle and second.idle)
        first.controller.IsActivelyMovingOnPath = no
        first.controller.GetTeam = function() error("expired officer") end
        poll(60)
        assert(orders.readySides == 3 and second.idle)
        first.controller.GetTeam = returns(1)
        local formation = first.controller.CurrentActivity
        first.controller.CurrentActivity = { IsValid = no }
        poll(60.1)
        assert(first.idle)
        orders.intents[1] = { time = clock, frame = 7, name = "MoveTo" }
        poll(60.2)
        assert(orders.readySides == 2)
        orders.intents[1] = nil
        first.controller.CurrentActivity = formation
        local stage = loaded["npc/eligibility"].officerStage
        local target, track = object(299), first.controller.TargetingComponent
        target.IsA = function(_, cls) return cls:find("CyberneticCharacter") ~= nil end
        target.IsArrested, target.IsIncapacitated, target.IsDeadOrUnconscious = yes, no, no
        track.GetLastKnownEnemy, track.GetTrackedTarget = returns(target), returns(target)
        track.GetTimeSinceLastSeenEnemy = returns(1)
        local function observe()
            first.contact, first.recentEnemy = nil, nil
            first.stage = stage(first.controller, first.pawn, first)
        end
        observe()
        assert(first.stage == "calm")
        target.IsArrested, target.IsSurrendered, target.IsSurrenderComplete = no, yes, yes
        target.bIsFakeSurrender = false
        observe()
        assert(first.stage == "calm")
        target.IsSurrendered, target.IsDeadOrUnconscious = no, yes
        observe()
        assert(first.stage == "calm" and not first.contact)
        target.IsSurrendered, target.IsDeadOrUnconscious = yes, no
        target.bIsFakeSurrender, track.bCanSeeTarget = true, true
        observe()
        poll(61)
        assert(first.contact and orders.readySides == 0)
        track.bCanSeeTarget = false
        track.GetTimeSinceLastSeenEnemy = returns(-1)
        observe()
        assert(first.stage == "unknown")
        track.GetTimeSinceLastSeenEnemy = returns(5)
        observe()
        assert(first.stage == "calm" and first.recentEnemy)
        track.GetTimeSinceLastSeenEnemy = returns(9)
        observe()
        assert(first.stage == "calm" and not first.recentEnemy)
        local velocity, moving = player.GetVelocity, nil
        for i = 0, 860 do
            if i == 840 then
                assert(moving)
                player.GetVelocity = velocity
            end
            track.GetTimeSinceLastSeenEnemy = returns(i % 8 / 2)
            observe()
            assert(first.stage == "alert" and not first.contact)
            poll(62 + i * 0.5)
            assert(not goals[1])
            if i == moving then
                assert(not next(orders.trips))
                goals = {}
            elseif not moving and next(goals) then
                moving = i + 1
                player.GetVelocity = returns({ X = 200, Y = 0 })
            elseif i >= 840 and next(goals) then
                break
            end
        end
        assert(next(goals) and next(orders.trips), "No work resumed after following the player")
        first.stage = "combat"
        update(clock + 488)
        assert(not next(orders.trips))
        reset()
        session.previous, orders.coordinator, session.gameSeconds = previous, coordinator, clock
        session.sightCache = previousSight
        nav.FindPathToLocationSynchronously, nav.K2_ProjectPointToNavigation = query, nil
        manager.ActiveCommandTeam = 1
    end
    tower()
    session.settings.redTeam, orders.guard = 1, nil
    member.work = nil
    local function openGround(radius, indoors)
        local roomQuery, size =
            pawn.GetOverlappingActors, pawn.CapsuleComponent.GetScaledCapsuleRadius
        local anchor, playerDistance = player.K2_GetActorLocation, player.GetDistanceTo
        local origin, count, stopped = at, moves, stops
        if not indoors then pawn.GetOverlappingActors = nil end
        pawn.CapsuleComponent.GetScaledCapsuleRadius = returns(radius)
        player.K2_GetActorLocation = returns({ X = 0, Y = 0, Z = 90 })
        player.GetDistanceTo = function() return math.sqrt(at.X ^ 2 + at.Y ^ 2) end
        at, destination = { X = 0, Y = 0, Z = 90 }, nil
        member.nextApproach = nil
        HFWork("reset 0")
        local access = loaded["swat/access"]
        local survey, delayed = access.survey, false
        access.survey = function(o, t, system, heading, ...)
            if heading and not delayed then
                delayed = true
                return nil, "sampling"
            end
            if delayed then assert(heading, "Lost heading between scans") end
            return survey(o, t, system, heading, ...)
        end
        assert(explore(50))
        local now, progress = 50, {}
        for leg = 1, 4 do
            for _ = 1, 6 do
                if destination then break end
                now = now + 0.5
                update(now)
            end
            assert(destination, "No follow-up waypoint")
            local goal = destination
            assert(math.sqrt(goal.X ^ 2 + goal.Y ^ 2) <= 1200, "Scout sent beyond regroup range")
            if leg == 4 then break end
            progress[leg] = math.floor(goal.X)
            local dx, dy = goal.X - at.X, goal.Y - at.Y
            at.X, at.Y = at.X + dx / 2, at.Y + dy / 2
            now = now + 0.5
            update(now)
            assert(destination == goal, "Replaced a progressing path")
            at.X, at.Y, destination = goal.X - radius / 2, goal.Y, nil
            now = now + 0.5
            update(now)
        end
        assert(
            delayed and progress[1] >= 300 and progress[2] >= 600 and progress[3] >= 900,
            "Open ground progress in cm " .. table.concat(progress, ", ")
        )
        access.survey = survey
        command(1, 103, "Cancel")
        assert(not orders.trips[1] and not destination)
        pawn.GetOverlappingActors, pawn.CapsuleComponent.GetScaledCapsuleRadius = roomQuery, size
        player.K2_GetActorLocation, player.GetDistanceTo = anchor, playerDistance
        at, moves, stops = origin, count, stopped
    end
    openGround(20, false)
    openGround(35, true)
    do
        local query, origin, count = nav.FindPathToLocationSynchronously, at, moves
        local samples, partial = 0, false
        nav.FindPathToLocationSynchronously = function(_, _, _, goal)
            if goal.X > 200 then
                local path = route(goal)
                path.IsPartial, partial = yes, true
                return path
            end
            if goal.X == 140 and goal.Y == 0 then
                samples = samples + 1
                if samples > 1 then return route({ X = 110, Y = 0, Z = 0 }) end
            end
            return route(goal)
        end
        at = { X = 0, Y = 0, Z = 90 }
        HFWork("reset 0")
        assert(explore(60))
        for i = 1, 4 do
            update(60 + i / 2)
        end
        assert(partial and destination.X == 110 and orders.trips[1].destination.X == 140)
        -- Inside the projected path radius, still short of the surveyed waypoint
        at.X, destination = 80, nil
        update(63)
        assert(not orders.trips[1], "Accepted an early stop as a waypoint arrival")
        nav.FindPathToLocationSynchronously, at, moves = query, origin, count
    end
    HFWork("reset 0")
    orders.commandAt, orders.lastCommand = {}, nil
    session.settings.redTeam = 3
    for i = 69, 71 do
        opportunity(seen, 0, i, player)
    end
    assert(not orders.sweep and not explore(71))
    session.settings.redTeam = 0
    assert(not explore(72))
    session.settings.redTeam, session.settings.explore = 1, 0
    assert(not explore(72.5))
    session.settings.explore = 1
    opportunity(seen, 0, 72.5, player)
    assert(entry.idle and not orders.sweep)
    do
        local before, stopped = moves, stops
        session.settings.navigation = 0
        assert(explore(73))
        for i = 1, 4 do
            update(73 + i / 2)
        end
        assert(moves == before + 1)
        update(81)
        assert(moves == before + 1 and not orders.trips[1] and stops == stopped + 1)
        moves, stops, member.nextApproach = before, stopped, nil
        session.settings.navigation = 1
        HFWork("reset 0")
    end
    blocked = true
    assert(explore(73))
    for t = 1, 4 do
        update(73 + t * 0.5)
    end
    assert(not orders.trips[1] and moves == 0)
    HFWork("reset 0")
    member.nextApproach, blocked = nil, false
    do
        local move, interrupted = c.MoveToLocation, false
        c.MoveToLocation = function()
            command(1, 103, "Cancel")
            interrupted = true
            return 8
        end
        assert(explore(75))
        for t = 1, 4 do
            update(75 + t * 0.5)
        end
        assert(interrupted and not orders.trips[1] and stops == 0)
        c.MoveToLocation = move
        HFWork("reset 0")
    end
    assert(explore(75))
    for t = 1, 4 do
        update(75 + t * 0.5)
    end
    assert(moves == 1)
    local initialGoal = assert(destination)
    update(82)
    assert(moves == 2 and destination and destination.X == initialGoal.X)
    update(87)
    assert(moves == 3 and destination and destination.X ~= initialGoal.X)
    at = { X = destination.X, Y = destination.Y, Z = 90 }
    destination = nil
    update(88)
    assert(moves == 4 and destination and destination.X == initialGoal.X)
    at = { X = initialGoal.X, Y = initialGoal.Y, Z = 90 }
    destination = nil
    update(89)
    assert(orders.trips[1] and orders.trips[1].goal and moves == 5)
    command(1, 103, "Cancel")
    assert(not orders.trips[1] and stops == 1)
    assert(explore(97))
    for t = 1, 4 do
        update(97 + t * 0.5)
    end
    assert(moves == 6)
    destination = { X = 999, Y = 500, Z = 0 }
    update(98)
    assert(not orders.trips[1] and stops == 1)
    orders.intents[1] = { team = 1, time = 100 }
    a.bRecalculatePathOnBlocked = true
    member.nextRoute = nil
    for t = 100, 105 do
        step(t)
    end
    assert(
        member.recovery
            and not member.routeEdit
            and not member.nextRoute
            and not member.recovery.acted
    )
    local inputs, input = 0, { X = 0, Y = 0, Z = 0 }
    pawn.CharacterMovement =
        { IsValid = yes, HasAnyFlags = no, GetOwner = function() return pawn end, MovementMode = 1 }
    pawn.GetPendingMovementInputVector = function() return input end
    pawn.IsMoveInputIgnored = no
    pawn.AddMovementInput = function(_, v, scale, force)
        assert(v.X > 0 and v.Y ~= 0 and scale == 1 and force == false)
        inputs, input = inputs + 1, v
    end
    step(106)
    step(107)
    step(108)
    assert(inputs == 1 and moves == 6 and destination.X == 999 and member.recovery.acted)
    at = { X = at.X - 100, Y = at.Y, Z = 90 }
    step(109)
    assert(member.recovery and member.recovery.gain < 0)
    c.CurrentActivity = nil
    step(110)
    assert(not member.recovery and stops == 1)
    c.CurrentActivity = a
    routing.cancel()
    HFWork("reset 0")
    local door = object(8)
    door.K2_GetActorLocation = function() return { X = 0, Y = 0, Z = 90 } end
    door.GetDoorMidLocation = door.K2_GetActorLocation
    door.IsPointInFrontOfDoor = function(_, point) return point.X < 0 end
    for _, offset in ipairs({ 0, 160 }) do
        HFWork("reset 0")
        door.IsOpen, door.IsClosed = returns(offset ~= 0), returns(offset == 0)
        at, following.PendingDoor = { X = -205, Y = offset, Z = 90 }, door
        loaded["swat/doors"].sample(member, pawn, following, 108)
        at, following.PendingDoor = { X = 205, Y = offset, Z = 90 }, nil
        loaded["swat/doors"].sample(member, pawn, following, 109)
        assert(HFWork("route 109 -2/0/0 1/0/0") ~= "26")
        member.passage = nil
    end
    HFWork("reset 0")
    door.IsOpen, door.IsClosed = yes, no
    at, following.PendingDoor = { X = -205, Y = 0, Z = 90 }, door
    assert(loaded["swat/doors"].sample(member, pawn, following, 110))
    at, following.PendingDoor = { X = 205, Y = 0, Z = 90 }, nil
    loaded["swat/doors"].sample(member, pawn, following, 111)
    assert(not member.passage and HFWork("route 111 -2/0/0 1/0/0") == "26")

    local waiting, driver, fallin = object(9), object(10), object(11)
    waiting.Controller, driver.Pawn, driver.CurrentActivity, driver.bStopDecisionMaking =
        driver, waiting, fallin, false
    waiting.IsPlayerControlled = no
    waiting.K2_GetActorLocation = function() return { X = 60, Y = 0, Z = 90 } end
    waiting.IsSameSquad, waiting.HasLineOfSightToCharacter = yes, yes
    driver.GetTeam, driver.GetActivityQueueCount, driver.GetFallinActivity =
        c.GetTeam, zero, function() return fallin end
    driver.GetImmediateMoveDestination = c.GetImmediateMoveDestination
    driver.GetPathFollowingComponent = returns(following)
    fallin.HasAnyFlags, fallin.IsActivityPaused, fallin.IsActivityComplete = no, no, no
    fallin.GetOwningController, fallin.GetCharacter =
        function() return driver end, function() return waiting end
    fallin.bRecalculatePathOnBlocked, fallin.bAllowRePathOnInvalidation = true, true
    local stalled = {
        id = 9,
        officerKind = "squad",
        activity = fallin,
        work = "stalled",
        watch = { stalled = true, queued = 0, since = 111, x = 60, y = 0, z = 90 },
    }
    local active =
        { controller = driver, pawn = waiting, npc = stalled, stage = "calm", eligible = true }
    member.work, destination = nil, nil
    orders.intents[1] = { team = 1, time = 111 }
    routing.step(active, manager, 116)
    assert(
        orders.trips[1]
            and orders.trips[1].purpose == "yield"
            and orders.trips[1].id == 2
            and moves == 7
    )
    assert(not stalled.routeEdit and not stalled.nextRoute)
    routing.cancel()
    assert(stops == 2 and not orders.trips[1])

    local detourTarget = object(12)
    detourTarget.K2_GetActorLocation = function() return { X = 570, Y = 0, Z = 90 } end
    local detour = { officer = { id = 2, pawn = pawn }, actor = detourTarget, task = {} }
    local checks = 0
    nav.NavigationRaycast = function()
        checks = checks + 1
        return checks == 1
    end
    assert(approach.choose({ manager = manager, detour = detour }, {}, player, 122))
    assert(
        checks == 2 and destination and destination.Y > 0 and orders.trips[1].purpose == "approach"
    )
    routing.cancel()

    at, destination, input =
        { X = 0, Y = 0, Z = 90 }, { X = 750, Y = 0, Z = 0 }, { X = 0, Y = 0, Z = 0 }
    nav.NavigationRaycast = no
    orders.intents[1] = { team = 1, time = 123 }
    local previousMoves = moves
    for t = 123, 130 do
        step(t)
    end
    assert(member.recovery and inputs == 2 and member.recovery.acted and moves == previousMoves)
    at.X = 90
    step(131)
    assert(not member.recovery and destination.X == 750 and moves == previousMoves)
    if arg[2] == "1" then assert(member.finishWatch) end
    input = { X = 0, Y = 0, Z = 0 }
    for t = 132, 140 do
        step(t)
    end
    assert(member.recovery and inputs == 3 and member.recovery.acted and moves == previousMoves)
    at.X = 180
    step(141)
    assert(not member.recovery and destination.X == 750)
    at.X = 750
    a.IsActivityComplete, a.HasReachedLocation = yes, yes
    step(142)
    assert(not member.finishWatch)
    a.IsActivityComplete, a.HasReachedLocation = no, no
    routing.cancel()

    for _, wait in ipairs({ "door", "search", "waiting" }) do
        at, input = { X = 0, Y = 0, Z = 90 }, { X = 0, Y = 0, Z = 0 }
        orders.intents[1] = { team = 1, time = 150 }
        a.TimeNotMoving = 0
        for t = 150, 199 do
            step(t)
        end
        following.PendingDoor = wait == "door" and door or nil
        a.bSearchingPath, pawn.bIsWaiting = wait == "search", wait == "waiting"
        step(200)
        following.PendingDoor, a.bSearchingPath, pawn.bIsWaiting, a.TimeNotMoving =
            nil, false, false, 6
        for t = 201, 209 do
            step(t)
        end
        assert(member.recovery and member.recovery.acted, wait)
        routing.cancel()
    end
    for _, delay in ipairs({ 6, 19, 60 }) do
        at, input = { X = 0, Y = 0, Z = 90 }, { X = 0, Y = 0, Z = 0 }
        orders.intents[1] = { team = 1, time = 220 }
        incomplete = true
        for t = 220, 220 + delay do
            step(t)
        end
        incomplete = false
        for t = 221 + delay, 231 + delay do
            step(t)
        end
        assert(input.X > 0, delay)
        at.X, input = 90, { X = 0, Y = 0, Z = 0 }
        for t = 232 + delay, 241 + delay do
            step(t)
        end
        assert(input.X > 0, delay)
        routing.cancel()
    end
    local function checkPathRecovery()
        local fresh = nav.FindPathToLocationSynchronously
        for _, delay in ipairs({ 6, 19, 60 }) do
            for _, missing in ipairs({ false, true }) do
                local queries, restored = 0, false
                nav.FindPathToLocationSynchronously = function(_, _, _, goal)
                    local path = route(goal)
                    if goal.X == 750 then
                        queries = queries + 1
                        if not restored and missing then return end
                        path.IsPartial = function() return not restored end
                    end
                    return path
                end
                at, input = { X = 0, Y = 0, Z = 90 }, { X = 0, Y = 0, Z = 0 }
                session.gameSeconds = 220
                command(1, 1, "FallIn")
                local before = inputs
                for i = 0, delay do
                    step(220 + i)
                end
                assert(inputs == before and moves == previousMoves)
                local recovery = member.recovery
                restored = true
                for i = 1, 90 do
                    step(220 + delay + i)
                end
                assert(
                    inputs == before + 1 and moves == previousMoves and queries < 25,
                    delay .. "/" .. queries
                )
                if delay == 60 then
                    assert(recovery.stalledAt < 230 and recovery.started >= 280)
                end
                routing.cancel()
            end
        end
        nav.FindPathToLocationSynchronously = fresh
    end
    checkPathRecovery()
    local function checkCorner()
        local original = c.GetImmediateMoveDestination
        corner = { X = 0, Y = 360, Z = 0 }
        c.GetImmediateMoveDestination = function() return corner end
        orders.intents[1] = { team = 1, time = 300, name = "FallIn" }
        at, input = { X = 0, Y = 0, Z = 90 }, { X = 0, Y = 0, Z = 0 }
        local refresh, ignore = 0, false
        functions["/Script/ReadyOrNot.BaseActivity:SetLocation"] =
            signature("NewLocation:Vector bRequestMove:bool CustomExtent:Vector")
        a.GetLocation, a.LastRequestedLocation, a.AllowLocationOverride, a.IsA =
            returns(destination), destination, yes, yes
        a.SetLocation = function(_, v, request, extent)
            assert(request and v.X == 750 and v.Y == 0 and extent.X == 35)
            refresh = refresh + 1
            if not ignore and not destination then destination = v end
        end
        for t = 300, 308 do
            step(t)
        end
        assert(
            refresh == 1 and input.X == 0 and moves == previousMoves and not member.recovery.acted
        )
        local attempt = member.recovery
        at.Y = 90
        step(309)
        assert(not member.recovery and attempt.gain < 0 and attempt.segmentGain > 18)
        for t = 310, 317 do
            step(t)
        end
        assert(refresh == 2 and member.recovery)
        a.IsActivityComplete = yes
        step(318)
        a.IsActivityComplete = no
        for t = 319, 330 do
            step(t)
        end
        assert(not member.recovery and refresh == 2)
        routing.cancel()
        orders.intents[1] = { team = 1, time = 332, name = "FallIn" }
        corner, c.GetImmediateMoveDestination = nil, original
        incomplete, c.HasPartialPath = true, yes
        for t = 332, 340 do
            step(t)
        end
        assert(refresh == 3 and not member.recovery.destination and not member.obstruction.goal)
        incomplete, c.HasPartialPath = false, nil
        step(341)
        step(342)
        step(343)
        assert(member.recovery.destination.X == 750 and refresh == 3)
        routing.cancel()
        orders.intents[1] = { team = 1, time = 344, name = "FallIn" }
        destination, a.TimeNotMoving = nil, 0
        for t = 344, 352 do
            step(t)
        end
        assert(refresh == 4 and destination and destination.X == 750 and moves == previousMoves)
        at.X = 90
        step(353)
        assert(not member.recovery and refresh == 4)
        routing.cancel()
        orders.intents[1] = { team = 1, time = 354, name = "FallIn" }
        destination, ignore = nil, true
        for t = 354, 389 do
            step(t)
        end
        assert(refresh == 6 and not member.recovery and not destination and moves == previousMoves)
        routing.cancel()
        local leader, distance = manager.SquadLeader, player.GetDistanceTo
        session.settings.redTeam, manager.SquadLeader = 0, player
        player.GetDistanceTo = returns(850)
        following.PendingDoor = object(96)
        local function lagging(first, last)
            for t = first, last do
                member.work = spacing.teammate(c, pawn, member, t, entry, player)
                routing.step(entry, manager, t)
            end
        end
        lagging(390, 398)
        assert(member.work == "waiting" and not member.recovery and refresh == 6)
        following.PendingDoor = nil
        lagging(399, 403)
        assert(not member.recovery and refresh == 6)
        lagging(404, 421)
        assert(refresh == 7 and not destination and moves == previousMoves)
        player.GetDistanceTo = returns(200)
        lagging(422, 430)
        assert(not entry.rejoin and not member.recovery and refresh == 7)
        session.settings.redTeam, manager.SquadLeader, player.GetDistanceTo = 1, leader, distance
        a.SetLocation, a.IsA, a.TimeNotMoving = nil, no, 6
        routing.cancel()
    end
    checkCorner()
    do
        local peer = object(97)
        local velocity, line, squad =
            pawn.GetVelocity, pawn.HasLineOfSightToCharacter, pawn.IsSameSquad
        peer.K2_GetActorLocation = function() return { X = at.X + 220, Y = at.Y, Z = at.Z } end
        peer.GetVelocity = returns({ X = 0, Y = 0 })
        pawn.GetVelocity, pawn.AvoidingCharacter = returns({ X = 180, Y = 0 }), peer
        pawn.HasLineOfSightToCharacter, pawn.IsSameSquad = yes, yes
        local function slow(priority)
            return spacing.spacing(c, pawn, { [97] = priority }, member)
        end
        assert(slow("player") == "player spacing" and slow("door") == "task spacing")
        peer.GetVelocity = returns({ X = 210, Y = 0 })
        assert(not slow("player"))
        peer.GetVelocity, pawn.HasLineOfSightToCharacter = returns({ X = 0, Y = 0 }), no
        assert(not slow("door"))
        pawn.GetVelocity, pawn.HasLineOfSightToCharacter, pawn.IsSameSquad = velocity, line, squad
        pawn.AvoidingCharacter = nil
    end
    HFWork("reset 0")
    at, destination, member.work = { X = 0, Y = 0, Z = 90 }, nil, nil
    assert(explore(144))
    for t = 1, 4 do
        update(144 + t * 0.5)
    end
    local send, priorGoal = c.MoveToLocation, assert(destination)
    local function refuseMove()
        destination = nil
        c.MoveToLocation = send
        return -1
    end
    c.MoveToLocation = refuseMove
    update(151)
    assert(orders.trips[1].pending and not destination)
    update(151.5)
    assert(orders.trips[1].detour and destination and destination.Y ~= priorGoal.Y)
    at, destination = { X = destination.X, Y = destination.Y, Z = 90 }, nil
    update(152)
    assert(
        destination
            and destination.X == priorGoal.X
            and destination.Y == priorGoal.Y
            and not orders.trips[1].moved
    )
    routing.cancel()
    pawn.GetOverlappingActors = nil
    local function checkDoorways()
        local toggled, part = object(40), object(41)
        local leader, roster = manager.SquadLeader, manager.SwatAI
        local function list(...)
            local actors = { ... }
            function actors:ForEach(visit)
                for i, actor in ipairs(self) do
                    visit(i, { get = returns(actor) })
                end
            end
            return actors
        end
        manager.SquadLeader, manager.SwatAI = player, list(pawn)
        door.bHeldPushDoor, door.bPendingSubDoorKick, door.bCanPlayerInteract = false, false, true
        door.IsC2Placed, door.IsAlwaysLocked, door.IsStackUpDisabled = no, no, no
        door.IsActorInFrontOfDoor, door.bCanIssueOrdersOnFrontSide = yes, true
        door.CurrentActivities, door.CurrentStackUpActivities = {}, list()
        door.GetSubDoor = none
        local closed, locked, issued = true, true, 0
        pawn.IsA, manager.IsA, door.IsA, door.HasAnyFlags = yes, yes, yes, no
        door.IsClosed, door.IsOpen = function() return closed end, function() return not closed end
        door.IsLocked, door.CanOpenDoor = function() return locked end, yes
        door.IsAnyInteractionPlaying, door.IsAnyAIOpening, door.IsAnyAIClosing = no, no, no
        door.IsJammed, door.IsTrapLive, door.IsElectronicDoor, door.IsDoorBroken = no, no, no, no
        door.bJamInProgress, door.bOneWay, door.bNoAutomaticClearing = false, false, false
        door.OpenCloseAmount = 0
        part.GetOwner = function() return door end
        local system = loaded.UEHelpers.GetKismetSystemLibrary
        loaded.UEHelpers.GetKismetSystemLibrary = function()
            return {
                SphereTraceSingle = function(_, _, _, q, _, _, _, _, _, hit)
                    if not closed or q.X < 100 or q.Y ~= 0 then return false end
                    hit.Component = { Get = function() return part end }
                    hit.ImpactPoint = { X = 90, Y = 0, Z = 90 }
                    return true
                end,
            }
        end
        local method = "/Script/ReadyOrNot.SWATManager:GiveOpenDoorCommand"
        functions[method] = signature("Target:Actor TeamType:ETeamType CommandLocation:Vector")
        c.GetToggleDoorActivity = function() return toggled end
        toggled.Door, toggled.GetCharacter, toggled.GetOwningController =
            door, a.GetCharacter, a.GetOwningController
        toggled.IsActivityComplete = no
        manager.GiveOpenDoorCommand = function(_, actor, team, hit)
            assert(actor == door and team == 1 and hit.X == 90 and not destination)
            issued, c.CurrentActivity = issued + 1, toggled
        end
        local function attempt(now, interrupted)
            HFWork("reset 0")
            member.nextApproach, member.work, c.CurrentActivity = nil, nil, a
            at, destination = { X = 0, Y = 0, Z = 90 }, nil
            assert((not explore(now)) == (interrupted == true))
        end
        attempt(400)
        assert(issued == 0)
        routing.cancel()
        locked = false
        local verified = functions[method]
        functions[method] = signature("Target:Actor TeamType:ETeamType")
        attempt(400.5)
        assert(issued == 0)
        routing.cancel()
        functions[method] = verified
        attempt(401)
        update(402)
        assert(issued == 1 and orders.trips[1].operator == 2)
        command(1, 103, "Cancel")
        assert(not orders.trips[1] and c.CurrentActivity == toggled)
        attempt(403)
        assert(issued == 1)
        routing.cancel()
        attempt(424)
        update(425)
        c.CurrentActivity = a
        update(426)
        assert(not orders.trips[1] and not destination and issued == 2)
        attempt(445)
        update(446)
        closed, door.OpenCloseAmount = false, 1
        update(447)
        assert(not orders.trips[1] and not destination and issued == 3)
        c.CurrentActivity = a
        assert(explore(448))
        for i = 1, 4 do
            update(448 + i / 2)
        end
        assert(destination and destination.X == 140 and issued == 3)
        routing.cancel()
        closed, door.OpenCloseAmount = true, 0
        attempt(470)
        update(471)
        update(486)
        assert(issued == 4 and not orders.trips[1] and c.CurrentActivity == toggled)
        c.CurrentActivity = a
        local function checkClearing()
            local settings = session.settings
            local function inherit(id, base) return setmetatable(object(id), { __index = base }) end
            local partner, ctrl = inherit(50, pawn), inherit(51, c)
            local path, fall = inherit(52, following), inherit(53, a)
            local stable = { state = "stable", injured = false }
            ctrl.Pawn, partner.Controller = partner, ctrl
            ctrl.GetPathFollowingComponent, path.GetOwner = returns(path), returns(ctrl)
            ctrl.GetFallinActivity, ctrl.CurrentActivity = returns(fall), fall
            ctrl.TargetingComponent = inherit(54, c.TargetingComponent)
            ctrl.TargetingComponent.GetOwner = returns(ctrl)
            fall.GetCharacter, fall.GetOwningController = returns(partner), returns(ctrl)
            local other = {
                controller = ctrl,
                pawn = partner,
                stage = "calm",
                eligible = true,
                npc = { id = 50, role = "swat", officerKind = "squad", condition = stable },
            }
            member.condition, session.previous[50] = stable, other
            manager.SwatAI = list(pawn, partner)
            local function enumeration(key, values)
                functions["/Script/ReadyOrNot." .. key] = {
                    IsValid = yes,
                    GetNameByValue = function(_, n) return { ToString = returns(values[n]) } end,
                }
            end
            enumeration("EStackUpStyle", { [0] = "Auto" })
            enumeration("ETeamType", { "TT_SERT_RED", "TT_SERT_BLUE" })
            enumeration("EItemCategory", { [38] = "IC_C2Explosive", [41] = "IC_BatteringRam" })
            enumeration("EDoorBreachType", { "Open", "Move", "Kick", "Shotgun", "Ram", "C2" })
            local key = "/Script/ReadyOrNot.SWATManager:GiveBreachAndClearCommand"
            local contract = signature(
                "Door:Door DoorBreachType:EDoorBreachType TeamType:ETeamType CommandLocation:Vector"
                    .. " DoorBreachItemClass:class DoorUseItemClass:class bWithLeader:bool bWithLeaderItem:bool"
                    .. " bAutoClear:bool bLastAutoClear:bool CustomStackUpStyle:EStackUpStyle bIsSWATCommand:bool"
            )
            functions[key] = contract
            local sent, reject, interrupt
            manager.GiveBreachAndClearCommand = function(_, ...)
                local args = table.pack(...)
                assert(not sent and not destination)
                sent = args
                if interrupt then command(1, 8, "Hold") end
                if reject then return false end
            end
            door.GetDoorMidLocation = returns({ X = 90, Y = 0, Z = 90 })
            door.IsPointInFrontOfDoor = function(_, v) return v.X < 90 end
            door.bSWATKnowsLockState, door.bSWATKnowsTrapState = true, true
            door.bCanUseC2, door.bCanUseRam, door.bKickAlwaysFails = true, true, false
            door.CanKickDoor, door.CanRamDoor, door.CanEquipBatteringRam = yes, yes, yes
            door.CanPlaceC2Explosive, door.CanEquipC2Explosive = yes, yes

            local now = 500
            local function run(policy, expected, class, watched)
                routing.cancel()
                now = now + 30
                settings.doorPolicy, orders.doors, sent = policy, watched, nil
                door.CurrentStackUpActivities, ctrl.CurrentActivity = list(), fall
                closed, door.OpenCloseAmount = true, 0
                attempt(now, interrupt)
                if not expected then
                    assert(not sent)
                    return
                end
                assert(
                    sent
                        and sent.n == 12
                        and sent[1] == door
                        and sent[2] == expected
                        and sent[3] == c:GetTeam()
                        and sent[4].X == 90
                        and sent[5] == class
                        and sent[6] == nil
                        and sent[7] == false
                        and sent[8] == false
                        and sent[9] == false
                        and sent[10] == false
                        and sent[11] == 0
                        and sent[12] == true,
                    "Expected door method " .. expected .. " got " .. tostring(sent and sent[2])
                )
                return orders.trips[c:GetTeam()]
            end
            locked = true
            run(nil)
            run(0)
            run(3)
            door.bSWATKnowsLockState = false
            run(2)
            door.bSWATKnowsLockState = true
            local red = run(1, 3)
            local team, role = c.GetTeam, settings.blueTeam
            c.GetTeam, ctrl.GetTeam, settings.blueTeam = returns(2), returns(2), 1
            orders.doors, sent = nil, nil
            attempt(now + 1)
            assert(not sent and orders.trips[1] == red and orders.trips[2])
            assert(run(1, 3).side == 2)
            routing.cancel()
            command(1, 43, "OpenAndClear", door)
            orders.doors, sent = nil, nil
            attempt(now + 1)
            assert(not sent and orders.intents[1].target == door)
            c.GetTeam, ctrl.GetTeam, settings.blueTeam = team, team, role
            local queued = {
                Command = { bGrabContextualDataOnExecute = false, bUseSecondaryContextData = false },
                ContextualData = { Component = { Get = returns(part) } },
            }
            manager.QueuedSwatCommandMap = {
                true,
                ForEach = function(_, visit)
                    visit({ get = returns(2) }, { get = returns(queued) })
                end,
            }
            run(1)
            local elsewhere = inherit(60, door)
            queued.ContextualData.Component.Get =
                returns({ IsValid = yes, GetOwner = returns(elsewhere) })
            run(1, 3)
            queued.Command.bGrabContextualDataOnExecute = true
            run(1)
            manager.QueuedSwatCommandMap = {}
            door.bKickAlwaysFails = true
            run(2)
            local inv, class, tool = object(55), object(56), object(57)
            partner.InventoryComp, inv.GetOwner, inv.IsA = inv, returns(partner), yes
            local category = 41
            inv.CountInventoryItemType = function(_, n) return n == category and 1 or 0 end
            inv.GetInventoryItemOfType = returns(tool)
            inv.HasInventoryItem, inv.CanEquip = yes, yes
            tool.bInInventory, tool.bIsEmptyItem, tool.bDropping = true, false, false
            tool.GetClass, tool.HasAnyFlags = returns(class), no
            run(0)
            run(1, 5, class)
            category = 38
            run(1)
            inv.CanEquip = no
            run(2)
            inv.CanEquip = yes
            door.bSWATKnowsTrapState = false
            run(2)
            door.bSWATKnowsTrapState = true
            run(2, 6, class)
            for _, field in ipairs({
                "IsTrapLive",
                "IsJammed",
                "IsAlwaysLocked",
                "IsElectronicDoor",
                "IsC2Placed",
                "IsAnyInteractionPlaying",
                "IsStackUpDisabled",
            }) do
                door[field] = yes
                run(2)
                door[field] = no
            end
            door.bCanIssueOrdersOnFrontSide = false
            run(2)
            door.bCanIssueOrdersOnFrontSide = true
            ctrl.GetActivityQueueCount = returns(1)
            run(2)
            ctrl.GetActivityQueueCount = zero
            manager.SwatAI = list(pawn)
            run(2)
            session.previous[50] = nil
            run(2)
            session.previous[50], manager.SwatAI = other, list(pawn, partner)
            other.npc.condition = { injured = true }
            run(2)
            other.npc.condition = stable
            local query = nav.FindPathToLocationSynchronously
            nav.FindPathToLocationSynchronously = none
            run(2)
            nav.FindPathToLocationSynchronously = query
            functions[key] = signature("Door:Door DoorBreachType:EDoorBreachType")
            run(2)
            locked = false
            local before = issued
            run(0)
            assert(issued == before + 1)
            functions[key] = contract
            reject, locked = true, true
            local rejected = run(2, 6, class)
            assert(not rejected.door and not rejected.started)
            for _ = 1, 2 do
                run(2, 6, class, orders.doors)
            end
            run(2, nil, nil, orders.doors)
            locked = false
            run(2, 1, nil, orders.doors)
            reject, interrupt = false, true
            assert(not run(0, 1) and orders.intents[1].name == "Hold")
            interrupt = false
            local t = run(0, 1)
            assert(not t.started and not t.completed and not next(orders.intents))
            closed, door.OpenCloseAmount = false, 1
            update(now + 1)
            assert(t.opened and not t.started and not t.crossed and not t.completed)
            update(now + 16)
            assert(not orders.trips[1] and not t.completed)

            local first, second = inherit(58, a), inherit(59, fall)
            first.IsA, second.IsA = yes, yes
            c.BreachAndClearActivity, ctrl.BreachAndClearActivity = first, second
            local function start()
                local trip = run(0, 1)
                c.CurrentActivity, ctrl.CurrentActivity = first, second
                door.CurrentStackUpActivities = list(first, second)
                update(now + 1)
                assert(trip.started and not trip.completed and orders.trips[1] == trip)
                return trip
            end
            t = run(0, 1)
            c.CurrentActivity = first
            update(now + 1)
            assert(not t.started and not orders.trips[1])
            t = start()
            c.CurrentActivity = a
            update(now + 2)
            assert(not t.completed and not orders.trips[1])
            t = start()
            update(now + 17)
            assert(not orders.trips[1] and not t.completed)
            t = start()
            for i = 2, 17 do
                at = { X = 0, Y = i % 2 == 0 and 60 or 0, Z = 90 }
                update(now + i)
            end
            assert(not orders.trips[1] and not t.completed and c.CurrentActivity == first)
            t = start()
            command(2, 8, "Hold")
            assert(orders.trips[1] == t)
            command(1, 43, "OpenAndClear", door)
            assert(not orders.trips[1] and c.CurrentActivity == first and not t.completed)
            t = start()
            manager.QueuedSwatCommandMap = { true }
            update(now + 2)
            assert(not orders.trips[1] and not t.completed)
            manager.QueuedSwatCommandMap = {}
            t = start()
            ctrl.GetTeam = returns(2)
            update(now + 2)
            assert(not orders.trips[1] and not t.completed)
            ctrl.GetTeam = c.GetTeam
            t = start()
            door.IsValid = no
            update(now + 2)
            assert(not orders.trips[1] and not t.completed)
            door.IsValid = yes
            t = start()
            session.enabled = false
            update(now + 2)
            assert(not orders.trips[1] and not t.completed)
            session.enabled = true
            t = start()
            session.session = "another mission"
            update(now + 2)
            assert(not orders.trips[1] and not t.completed)
            session.session = t.session
            assert(session.channel.adaptive)
            t = start()
            closed, door.OpenCloseAmount = false, 1
            update(now + 2)
            assert(t.opened and not t.crossed and not t.completed)
            at = { X = 200, Y = 0, Z = 90 }
            update(now + 3)
            assert(
                t.crossed
                    and not t.completed
                    and HFWork("route " .. (now + 3) .. " 0/0/0 1/0/0") == "26"
            )
            first.IsActivityComplete, first.IsFinishedClearing, first.GetActivityStatus =
                yes, yes, returns(4)
            update(now + 4)
            assert(not t.completed and orders.trips[1] == t)
            second.IsActivityComplete, second.IsFinishedClearing, second.GetActivityStatus =
                yes, yes, returns(4)
            update(now + 5)
            assert(t.completed and not orders.trips[1])

            -- A watched opening is only a candidate on a route through it
            door.CurrentStackUpActivities, sent = list(), nil
            c.CurrentActivity, ctrl.CurrentActivity = a, fall
            at = { X = 0, Y = 0, Z = 90 }
            local ahead = loaded["swat/doors"].ahead
            assert(not ahead(t, { X = 140, Y = 0, Z = 90 }))
            closed, door.OpenCloseAmount = true, 0
            update(now + 6)
            closed, door.OpenCloseAmount = false, 1
            update(now + 7)
            assert(not ahead(t, { X = 200, Y = 200, Z = 90 }))
            HFWork("reset 0")
            now = now + 30
            assert(explore(now))
            for i = 1, 4 do
                if not sent then update(now + i / 2) end
            end
            assert(sent and sent[2] == 2 and not destination)
            routing.cancel()
            manager.SwatAI, manager.GiveBreachAndClearCommand = list(pawn), nil
            c.BreachAndClearActivity, member.condition, settings.doorPolicy = nil, nil, nil
            session.previous[50], functions[key], orders.doors, locked = nil, nil, nil, false
            door.GetDoorMidLocation = function() return door:K2_GetActorLocation() end
        end
        checkClearing()
        local query = nav.FindPathToLocationSynchronously
        local rock = object(45)
        rock.Mobility = 0
        functions["/Script/Engine.EComponentMobility"] = {
            IsValid = yes,
            GetNameByValue = function() return { ToString = returns("Static") } end,
        }
        player.K2_GetActorLocation = function() return { X = 0, Y = 0, Z = 90 } end
        local function building(width, front, upstairs, offset, tilt, obstruction)
            offset = offset or 0
            local now, visits, queries, peak = 500, {}, 0, 0
            local steady, memory
            local function height(x)
                return upstairs and math.max(0, math.min(280, (x - 980) / 2)) or 0
            end
            nav.K2_ProjectPointToNavigation = function(_, _, q, out)
                out.X, out.Y, out.Z = q.X, q.Y, height(q.X)
                return true
            end
            nav.FindPathToLocationSynchronously = function(_, _, _, goal)
                queries = queries + 1
                local path = route(goal)
                if
                    upstairs
                    and goal.X > 1610
                    and (goal.Y > 70 and now < 620 or goal.Y < -210 and now < 7700)
                then
                    path.IsPartial = yes
                end
                return path
            end
            local function geometry(_, _, p, q, r, _, _, _, _, hit)
                local overhead = q.Z - p.Z > 500
                local function contact(component, x, y)
                    hit.bBlockingHit, hit.bStartPenetrating = true, false
                    hit.ImpactNormal = { Z = overhead and -1 or 0 }
                    hit.ImpactPoint = { X = x, Y = y, Z = p.Z }
                    hit.Distance = math.sqrt((x - p.X) ^ 2 + (y - p.Y) ^ 2)
                    hit.Component = { Get = function() return component end }
                    return true
                end
                if overhead then
                    if front and p.X < front then return false end
                    return contact(rock, p.X, p.Y)
                end
                local steps = math.ceil(math.max(math.abs(q.X - p.X), math.abs(q.Y - p.Y)) / 5)
                for i = 0, steps do
                    local x, y = p.X + (q.X - p.X) * i / steps, p.Y + (q.Y - p.Y) * i / steps
                    local function wall(axis, distance, gap)
                        return axis ^ 2 + math.max(0, gap - math.abs(distance)) ^ 2 <= r * r
                    end
                    if front then
                        if wall(x - front, y - offset, width / 2) then
                            return contact(rock, x, y)
                        end
                    else
                        local axis, lateral = x - 350, y - offset
                        if tilt then
                            local norm = math.sqrt(1 + tilt ^ 2)
                            axis, lateral =
                                (axis - tilt * lateral) / norm, (lateral + tilt * axis) / norm
                        end
                        if
                            x - r <= -70
                            or x <= 910 and math.abs(y) + r >= 210
                            or wall(axis, lateral, width / 2)
                            or obstruction and axis ^ 2 + (lateral + width / 2) ^ 2 <= (r + obstruction) ^ 2
                            or wall(x - 910, y, upstairs and 70 or 0)
                        then
                            return contact(rock, x, y)
                        end
                        if closed and math.abs(axis) <= r then return contact(part, 350, y) end
                        if upstairs then
                            if
                                x > 910 and x < 1610 and math.abs(y) + r >= 70
                                or wall(x - 1610, y, 70)
                                or x + r >= 2030
                                or math.abs(y) + r >= 350
                            then
                                return contact(rock, x, y)
                            end
                        end
                    end
                end
                return false
            end
            loaded.UEHelpers.GetKismetSystemLibrary = function()
                return { SphereTraceSingle = geometry }
            end
            door.K2_GetActorLocation = function() return { X = 350, Y = offset, Z = 90 } end
            manager.GiveOpenDoorCommand = function(_, actor, side, hit)
                assert(actor == door and side == 1 and hit.X == 350 and closed and not destination)
                c.CurrentActivity = toggled
            end
            HFWork("reset 0")
            closed, door.OpenCloseAmount = not front, 0
            member.nextApproach, member.work, orders.doors = nil, nil, nil
            at, destination, c.CurrentActivity = { X = 0, Y = 0, Z = 90 }, nil, a
            local before, crossed = moves, false
            for tick = 1, upstairs and 15200 or 900 do
                now, queries = 500 + tick / (obstruction and 4 or 2), 0
                if upstairs and tick == 40 then
                    entry.stage = "combat"
                    update(now)
                    assert(not orders.trips[1])
                    entry.stage = "calm"
                end
                if c.CurrentActivity == toggled then
                    if arg[2] == "1" then assert(HFWork("coverage " .. now):match(" 0$")) end
                    closed, door.OpenCloseAmount, c.CurrentActivity = false, 1, a
                elseif destination then
                    local nextPoint =
                        { X = destination.X, Y = destination.Y, Z = destination.Z + 90 }
                    assert(
                        not geometry(nil, nil, at, nextPoint, 35, nil, nil, nil, nil, {}),
                        "obstructed move"
                    )
                    if not crossed and at.X < 350 and nextPoint.X > 350 then
                        if not front and arg[2] == "1" then
                            assert(HFWork("coverage " .. now):match(" 0$"))
                        end
                        crossed = true
                    end
                    at = nextPoint
                    visits[at.X .. "/" .. at.Y] = true
                    destination = nil
                    if front and at.X > front then
                        routing.cancel()
                        return
                    end
                end
                if orders.trips[1] then
                    update(now)
                elseif now >= (member.nextApproach or 0) then
                    explore(now)
                end
                peak = math.max(peak, queries)
                if upstairs and tick == 2400 then
                    collectgarbage()
                    steady, memory = moves, collectgarbage("count")
                    assert(
                        visits["1820/280"] and not visits["1820/-280"],
                        HFWork("coverage " .. now)
                    )
                elseif upstairs and tick == 14399 then
                    local pending = HFWork("coverage " .. now)
                    assert(moves == steady, pending .. " extra moves " .. (moves - steady))
                    if arg[2] == "1" then assert(pending:match(" 0$"), pending) end
                    collectgarbage()
                    assert(collectgarbage("count") < memory + 128)
                end
            end
            local summary = HFWork("coverage " .. now)
            assert(
                not front and not closed and moves - before < 130 and peak <= 3,
                summary .. " moves " .. (moves - before)
            )
            assert(crossed and visits["840/0"], summary .. " opening " .. width .. "/" .. offset)
            if upstairs then assert(visits["1820/280"] and visits["1820/-280"], summary) end
            if arg[2] == "1" then
                assert(summary:match(" 1$"), summary)
                if not upstairs then assert(summary:match("^2 0 2 0 21 0 0 "), summary) end
                if upstairs then
                    closed, door.OpenCloseAmount = true, 0
                    update(now + 1)
                    assert(HFWork("coverage " .. (now + 1)):match(" 0$"))
                end
            end
            routing.cancel()
        end
        for _, width in ipairs({ 90, 110, 120, 140 }) do
            for _, offset in ipairs({
                0,
                10,
                20,
                25,
                30,
                35,
                40,
                45,
                50,
                55,
                60,
                65,
                70,
                80,
                90,
                100,
                110,
                120,
                130,
                140,
            }) do
                building(width, nil, false, offset)
            end
        end
        building(80, nil, false, 43)
        building(160)
        building(180, nil, false, 43)
        building(120, nil, false, -40, 1 / 6)
        building(140, nil, false, 30, nil, 45)
        for _, distance in ipairs({ 350, 490, 630, 770, 910 }) do
            building(120, distance)
        end
        building(120, 630, false, 420)
        -- GetDistanceTo returns zero while the player follows the scout upstairs
        local start = player.K2_GetActorLocation
        player.K2_GetActorLocation = position
        building(120, nil, true)
        player.K2_GetActorLocation = start
        nav.FindPathToLocationSynchronously = query
        member.nextApproach = nil
        loaded.UEHelpers.GetKismetSystemLibrary = system
        manager.SquadLeader, manager.SwatAI = leader, roster
    end
    checkDoorways()

    HFWork("reset 0")
    member.work, member.nextApproach, destination = nil, nil, nil
    at = { X = 0, Y = 0, Z = 90 }
    player.GetDistanceTo = function() return math.sqrt(at.X ^ 2 + at.Y ^ 2) end
    nav.NavigationRaycast = no
    nav.K2_ProjectPointToNavigation = function(_, _, q, out)
        out.X, out.Y, out.Z = q.X, q.Y, 0
        return true
    end
    local part = object(13)
    part.Mobility = 0
    local sideBranch = true
    loaded.UEHelpers.GetKismetSystemLibrary = function()
        return {
            SphereTraceSingle = function(_, _, _, q, _, _, _, _, _, hit)
                local inside = q.X >= -50 and q.X <= 890 and math.abs(q.Y) <= 50
                    or sideBranch and math.abs(q.X - 140) <= 50 and q.Y >= 0 and q.Y <= 190
                if inside and q.Z <= 300 then return false end
                hit.bBlockingHit, hit.bStartPenetrating = true, false
                hit.ImpactNormal = { Z = q.Z > 300 and -1 or 0 }
                hit.Component = { Get = function() return part end }
                return true
            end,
        }
    end
    assert(explore(160))
    local far, branch, hops = 0, false, 0
    for i = 1, 100 do
        if destination then
            at = { X = destination.X, Y = destination.Y, Z = 90 }
            far, branch, hops = math.max(far, at.X), branch or at.Y > 0, hops + 1
            destination = nil
        end
        update(160 + i / 2)
        if not orders.trips[1] then break end
    end
    assert(
        far == 840 and branch and hops < 15 and not orders.trips[1],
        far .. "/" .. tostring(branch) .. "/" .. hops
    )
    HFWork("reset 0")
    sideBranch = false
    local item, queries, handed = object(35), 0, 0
    item.HasAnyFlags, item.GetAttachParentActor = no, none
    item.IsA = function(_, key) return key == "/Script/ReadyOrNot.EvidenceActor" end
    item.EvidenceComponent = {
        IsValid = yes,
        GetOwner = function() return item end,
        IsEvidenceCollected = no,
        GetEvidenceState = zero,
    }
    item.K2_GetActorLocation = function() return { X = 300, Y = 400, Z = 90 } end
    pawn.GetDistanceTo = function() return 500 end
    c.GetArrestTargetActivity, c.GetCollectEvidenceActivity, c.GetReportTargetActivity =
        none, none, none
    manager.GiveCollectEvidenceCommand = function(_, target, side)
        assert(target == item and side == 1)
        handed = handed + 1
    end
    local system = orders.coordinator
    local api = system.api
    api.active, api.ready, api.key, api.sight =
        yes, yes, function() return "item" end, function() return { item } end
    local partial = true
    nav.FindPathToLocationSynchronously = function(_, _, _, q)
        local path = route(q)
        if q.Y == 400 then
            queries = queries + 1
            path.IsPartial = function() return partial end
        end
        return path
    end
    at, destination, member.nextApproach = { X = 0, Y = 0, Z = 90 }, nil, nil
    assert(explore(220))
    local function sweep()
        return system:start({
            team = 1,
            manager = manager,
            automatic = true,
            settings = session.settings,
        })
    end
    local job = sweep()
    local before = stops
    for i = 0, 119 do
        local now = 220 + i / 2
        if destination then
            at.X = math.min(destination.X, at.X + 6)
            if at.X == destination.X then destination = nil end
        end
        update(now)
        if i % 4 == 0 then
            local reason = system:step(
                { [2] = entry },
                0,
                now,
                player,
                { assistance = {}, seq = 1 }
            )
            if reason then
                system:stop(reason)
                job = sweep()
            end
        end
        assert(orders.trips[1] and not job.task and stops == before and handed == 0)
    end
    assert(at.X > 500 and queries == 15, at.X .. "/" .. queries)
    partial = false
    job.settings.collect = 0
    system:step({ [2] = entry }, 0, 279.5, player, { assistance = {}, seq = 1 })
    assert(handed == 0 and not job.task)
    job.settings.collect = 1
    system:step({ [2] = entry }, 0, 281, player, { assistance = {}, seq = 1 })
    assert(handed == 1 and job.task and not orders.trips[1])
    item.EvidenceComponent.IsEvidenceCollected = yes
    local frame = { assistance = {}, seq = 2 }
    assert(
        system:step({ [2] = entry }, 0, 281.75, player, frame) == "verified" and job.completed == 1
    )
    system:stop("request complete")
    HFWork("reset 0")

    local function checkGoldDispatch()
        local function inherit(id, base) return setmetatable(object(id), { __index = base }) end
        local blue, bc, fall, follow =
            inherit(51, pawn), inherit(52, c), inherit(53, a), inherit(54, following)
        local nextBlue
        bc.Pawn, blue.Controller, bc.CurrentActivity, bc.GetTeam =
            blue, bc, fall, function() return 2 end
        fall.GetOwningController, fall.GetCharacter =
            function() return bc end, function() return blue end
        bc.GetFallinActivity, bc.GetPathFollowingComponent =
            function() return fall end, function() return follow end
        follow.GetOwner = function() return bc end
        blue.CapsuleComponent = inherit(55, pawn.CapsuleComponent)
        blue.CapsuleComponent.GetOwner = function() return blue end
        bc.TargetingComponent = inherit(56, c.TargetingComponent)
        bc.TargetingComponent.GetOwner = function() return bc end
        blue.K2_GetActorLocation = function() return { X = 840, Y = 0, Z = 90 } end
        bc.MoveToLocation = function(_, goal)
            nextBlue = goal
            return 8
        end
        bc.GetMoveStatus = function() return nextBlue and 3 or 0 end
        session.previous[51] = {
            controller = bc,
            pawn = blue,
            stage = "calm",
            eligible = true,
            npc = { role = "swat", officerKind = "squad", id = 51 },
        }
        local lookup = nav.FindPathToLocationSynchronously
        nav.FindPathToLocationSynchronously = function(_, _, origin, goal)
            local result = route(goal)
            result.GetPathLength = function() return math.abs(origin.X - goal.X) end
            return result
        end
        api.sight = function() return {} end
        session.settings.redTeam, session.settings.blueTeam = 1, 1
        manager.ActiveCommandTeam = 5
        at, destination, member.nextApproach, member.work = { X = 0, Y = 0, Z = 90 }, nil, nil, nil
        system:start({
            team = 5,
            manager = manager,
            free = { true, true },
            automatic = true,
            settings = session.settings,
        })
        assert(
            system:step({ [2] = entry, [51] = session.previous[51] }, 0, 282, player, frame)
                == "local move"
        )
        for i = 1, 4 do
            update(282 + i / 2)
        end
        assert(destination and nextBlue and destination.X == 140 and nextBlue.X == 700)
        assert(orders.trips[1].id == 2 and orders.trips[2].id == 51 and handed == 1)
        command(2, 1, "FallIn", nil, { menu = true })
        assert(orders.trips[1] and not orders.trips[2] and orders.intents[2].name == "FallIn")
        update(284.5)
        assert(orders.trips[1] and destination)
        command(5, 103, "Cancel")
        assert(not next(orders.trips) and not next(orders.intents))
        local function scout(red, blueRole)
            session.settings.redTeam, session.settings.blueTeam = red, blueRole
            destination, nextBlue = nil, nil
            HFWork("reset 0")
            local team = loaded["swat/crew"].scan(api, {
                team = 5,
                manager = manager,
                map = system.map,
                settings = session.settings,
                automatic = true,
            }, session.previous, 0, 290)
            local ranges = {}
            for _, officer in pairs(team) do
                if not (officer.npc.condition and officer.npc.condition.injured) then
                    ranges[officer.side] = player:GetDistanceTo(officer.pawn)
                end
            end
            orders.guard = loaded["swat/crew"].guard(session.settings, ranges, orders.guard)
            return approach.choose({ manager = manager, guard = orders.guard }, team, player, 290)
        end
        for _, roles in ipairs({ { 1, 0 }, { 1, 2 }, { 1, 3 }, { 2, 1 }, { 0, 1 } }) do
            local side = roles[1] == 1 and 1 or 2
            assert(scout(roles[1], roles[2]))
            assert(orders.trips[side] and not orders.trips[3 - side])
            routing.cancel()
        end
        assert(not scout(0, 0) and not scout(3, 3))
        assert(scout(2, 2) and orders.guard and not orders.trips[orders.guard])
        routing.cancel()
        local velocity = player.GetVelocity
        player.GetVelocity = returns({ X = 210, Y = 0 })
        assert(scout(0, 1) and orders.trips[2])
        update(290.5)
        assert(orders.trips[2] and not orders.trips[1])
        routing.cancel()
        player.GetVelocity = velocity
        member.condition = { injured = true }
        assert(scout(1, 1) and orders.trips[2] and not orders.trips[1])
        bc.GetTeam = returns(1)
        update(290.5)
        assert(not next(orders.trips))
        bc.GetTeam, member.condition = returns(2), nil
        session.settings.redTeam, session.settings.blueTeam = 2, 2
        session.gameSeconds = 300
        for _, side in ipairs({ 1, 2 }) do
            local officer = side == 1 and entry or session.previous[51]
            local actor = officer.controller.CurrentActivity
            actor.bRecalculatePathOnBlocked = false
            destination, nextBlue = { X = 750, Y = 0, Z = 0 }, { X = 750, Y = 0, Z = 0 }
            command(side, 8, "Hold")
            local hold = orders.intents[side]
            command(side, 146, "Ping")
            command(side, 19, "StackUp", nil, { queued = true })
            assert(hold and orders.intents[side] == hold)
            command(side, 1, "FallIn", nil, { reverse = true })
            local intent = orders.intents[side]
            assert(intent and intent.name == "FallIn" and intent.manager == manager)
            local function poll(t)
                officer.npc.work =
                    spacing.teammate(officer.controller, officer.pawn, officer.npc, t)
                routing.step(officer, manager, t)
            end
            for i = 300, 305 do
                poll(i)
            end
            local recovery = assert(officer.npc.recovery)
            assert(actor.bRecalculatePathOnBlocked)
            command(3 - side, 1, "FallIn", nil, { menu = true })
            poll(306)
            assert(orders.intents[side] == intent and orders.intents[3 - side].name == "FallIn")
            assert(officer.npc.recovery == recovery and actor.bRecalculatePathOnBlocked)
            command(5, 1, "FallIn")
            assert(not officer.npc.recovery and not actor.bRecalculatePathOnBlocked)
            assert(orders.intents[1] == orders.intents[2] and orders.intents[side].team == 5)
            session.settings.navigation = 0
            poll(307)
            assert(officer.npc.directive.intent == orders.intents[side])
            assert(not officer.npc.recovery and not actor.bRecalculatePathOnBlocked)
            session.settings.navigation = 1
            actor.bRecalculatePathOnBlocked = true
        end
        routing.cancel()
        system:stop("player command")
        session.previous[51], manager.ActiveCommandTeam, nav.FindPathToLocationSynchronously =
            nil, 1, lookup
    end
    checkGoldDispatch()
    local function checkRecall()
        local method = "/Script/ReadyOrNot.SWATManager:GiveFallInCommand"
        local distance, active = player.GetDistanceTo, c.IsActivelyMovingOnPath
        local locate, classify = player.K2_GetActorLocation, player.IsA
        local query, pickup =
            nav.FindPathToLocationSynchronously, manager.GiveCollectEvidenceCommand
        local leader, roster, class = manager.SquadLeader, manager.SwatAI, manager.IsA
        local separation, recalls, dispatched, routes = 100, 0, 0, 0
        local blocked, collecting = true, setmetatable(object(80), { __index = a })
        collecting.EvidenceItem, collecting.GetProgressState = item, zero
        collecting.GetActiveStateID, collecting.IsProgressActivity = zero, no
        collecting.GetOwningController, collecting.GetCharacter = returns(c), returns(pawn)
        collecting.IsActivityComplete, collecting.HasReachedLocation = no, no
        c.GetCollectEvidenceActivity = returns(collecting)
        manager.IsA, manager.SquadLeader = yes, player
        manager.SwatAI =
            { pawn, ForEach = function(_, visit) visit(1, { get = returns(pawn) }) end }
        manager.GiveCollectEvidenceCommand = function(_, target, side)
            assert(target == item and side == 1)
            dispatched = dispatched + 1
        end
        manager.GiveFallInCommand = function(_, side, pattern)
            assert(side == 1 and pattern == 2)
            recalls = recalls + 1
        end
        functions[method] = signature("Team:ETeamType Pattern:EFallInPattern")
        player.IsA = no
        player.GetDistanceTo = function() return separation end
        player.K2_GetActorLocation = function() return { X = separation, Y = 0, Z = 0 } end
        nav.FindPathToLocationSynchronously = function(_, _, _, goal)
            local path = route(goal)
            if goal.Y == 0 then
                routes = routes + 1
                path.IsPartial = returns(blocked)
            end
            return path
        end
        api.key, api.sight = returns("pickup"), returns({ item })
        at, destination, member.work = { X = 0, Y = 0, Z = 90 }, nil, nil
        session.settings.redTeam = 0
        orders.intents[1] = { name = "FallIn_Diamond", frame = 19 }
        member.formedAfter = 19
        item.EvidenceComponent.IsEvidenceCollected = no
        local function start()
            orders.sweep = system:start({
                team = 1,
                manager = manager,
                automatic = true,
                settings = session.settings,
            })
            return orders.sweep
        end
        local job = start()
        local function poll(now) return system:step({ [2] = entry }, 0, now, player, frame) end
        poll(310)
        local task = assert(job.task)
        assert(job.follow and dispatched == 1 and not task.owner)
        c.CurrentActivity, c.IsActivelyMovingOnPath, c.GetMoveStatus = collecting, yes, returns(3)
        member.work = "working"
        separation = 900
        poll(311)
        poll(312)
        separation = 300
        poll(313)
        assert(task.owner == 2 and routes == 0)
        for i, gap in ipairs({ 700, 1050, 1000, 950 }) do
            separation = gap
            poll(313 + i)
        end
        assert(routes == 0)
        entry.stage = "combat"
        poll(318)
        poll(319)
        entry.stage = "calm"
        poll(320)
        poll(321)
        assert(routes == 0)
        poll(322)
        assert(routes == 1 and recalls == 0)
        blocked = false
        following.PendingDoor = object(88)
        for now = 323, 326 do
            poll(now)
        end
        following.PendingDoor = nil
        pawn.IsFullBodyMontagePlaying = yes
        for now = 327, 330 do
            poll(now)
        end
        pawn.IsFullBodyMontagePlaying = no
        collecting.IsProgressActivity = yes
        for now = 331, 334 do
            poll(now)
        end
        collecting.IsProgressActivity = no
        orders.intents[1].name = "Hold"
        for now = 335, 338 do
            poll(now)
        end
        orders.intents[1].name = "FallIn_Diamond"
        assert(routes == 1 and recalls == 0)
        local activeRoster = manager.SwatAI
        manager.SwatAI = { pawn, object(99) }
        function manager.SwatAI:ForEach(visit)
            for i, p in ipairs(self) do
                visit(i, { get = returns(p) })
            end
        end
        for now = 339, 342 do
            poll(now)
        end
        manager.SwatAI = activeRoster
        local native = functions[method]
        functions[method] = signature("Pattern:EFallInPattern Team:ETeamType")
        for now = 343, 346 do
            poll(now)
        end
        functions[method] = native
        assert(routes == 1 and recalls == 0)
        separation = 200
        poll(347)
        separation = 950
        poll(348)
        poll(349)
        assert(recalls == 0)
        poll(350)
        assert(recalls == 1 and routes == 2 and job.follow.sent)
        for now = 351, 355 do
            poll(now)
        end
        assert(recalls == 1 and dispatched == 1 and job.completed == 0 and task.order)
        c.CurrentActivity, c.IsActivelyMovingOnPath = a, active
        c.GetMoveStatus = function() return destination and 3 or 0 end
        member.work = nil
        poll(356)
        poll(358)
        assert(job.task == task and job.completed == 0)
        poll(359)
        assert(not job.task and task.reason == "regrouping" and not task.closed)
        system:stop("no longer idle")
        separation = 100
        job = start()
        for now = 360, 366 do
            assert(not poll(now))
        end
        assert(dispatched == 1)
        poll(367)
        poll(368)
        assert(job.task == task and dispatched == 2 and job.completed == 0)
        item.EvidenceComponent.IsEvidenceCollected = yes
        assert(poll(369) == "verified" and job.completed == 1)
        system:stop("verified")
        orders.sweep, orders.intents[1], orders.returning[1], member.formedAfter =
            nil, nil, nil, nil
        session.settings.redTeam = 2
        c.GetCollectEvidenceActivity, player.GetDistanceTo, functions[method] = none, distance, nil
        player.K2_GetActorLocation, player.IsA = locate, classify
        nav.FindPathToLocationSynchronously, manager.GiveCollectEvidenceCommand = query, pickup
        manager.SquadLeader, manager.SwatAI, manager.IsA = leader, roster, class
        manager.GiveFallInCommand = nil
    end
    checkRecall()
    local function checkRecommendations()
        local person = object(61)
        person.HasAnyFlags, person.IsA =
            no, function(_, k) return k == "/Script/ReadyOrNot.CyberneticCharacter" end
        person.bPreArrested, person.IsExplosiveVestBeingDisarmed, person.IsBeingArrested =
            false, no, no
        person.bIsPairedInteractionPlaying, person.IsBeingTakenHostage, person.IsPlayingDead =
            false, no, no
        person.IsDeadOrUnconscious, person.IsIncapacitated, person.IsArrested = yes, no, no
        person.HasBeenReported, person.K2_GetActorLocation =
            no, function() return { X = 200, Y = 140, Z = 90 } end
        person.GetFullName, item.GetFullName =
            function() return "person" end, function() return "evidence" end
        item.EvidenceComponent.IsEvidenceCollected = no
        manager.GiveReportTargetCommand = yes
        session.previous[61] = { pawn = person, npc = { role = "civilian", protected = false } }
        local view = { pawn = pawn, visible = { item, person }, status = "ok" }
        session.sightCache = { [c:GetAddress()] = view }
        session.gameSeconds, at, destination = 310, { X = 0, Y = 0, Z = 90 }, nil
        orders.coordinator = nil
        local function collect(flags)
            command(1, 2, "DoCollectEvidence", item, flags)
        end
        local function recommendation()
            bridge.shadowPoll()
            assert(session.channel.adaptive and not session.channel.incoming.assistance.blue)
            return session.channel.incoming.assistance.red
        end
        collect({ automatic = true })
        collect({ default = true })
        collect({ queued = true })
        command(1, 2, "DoCollectEvidence", person)
        view.visible = { item }
        collect()
        view.visible = { item, person }
        local original = nav.FindPathToLocationSynchronously
        nav.FindPathToLocationSynchronously = function(_, _, _, q)
            local path = route(q)
            if q.Y == 140 then path.IsPartial = yes end
            return path
        end
        collect()
        nav.FindPathToLocationSynchronously = original
        for i = 1, 4 do
            collect({ reverse = i % 2 == 0, duplicate = true })
        end
        assert(not recommendation())
        collect({ menu = true })
        assert(recommendation() == "evidence")
        assert(
            ledger:choose(
                { pair(1, "collect", 50), pair(2, "report", 20) },
                recommendation(),
                nil,
                310
            ).task.kind == "collect"
        )
        HFReload()
        session.session, session.sequence = "299-2-2", 0
        emit("snapshot")
        assert(recommendation() == "evidence" and not next(session.channel.incoming.states))
        routing.cancel()
        session.previous[61], session.sightCache = nil, nil
    end
    checkRecommendations()
    orders.coordinator = nil
    HFWork("reset 0")

    c.GetFallinActivity, c.GetMoveActivity, c.GetMoveToActivity = none, none, none
    c.StackUpActivity, a.bIsSwapping, a.TimeNotMoving = a, true, 0
    a.IsA = function(_, name) return name == "/Script/ReadyOrNot.TeamStackUpActivity" end
    orders.intents[1] = { team = 1, time = 200, command = 20, name = "StackUpSplit" }
    at, destination, input =
        { X = 140, Y = 0, Z = 90 }, { X = 750, Y = 0, Z = 0 }, { X = 0, Y = 0, Z = 0 }
    for i = 281, 287 do
        step(i)
    end
    assert(not member.watch and not member.recovery)
    a.bIsSwapping = false
    for i = 288, 294 do
        at.Y = i % 2 * 30
        step(i)
    end
    assert(member.recovery and member.recovery.purpose == "stack" and destination.X == 750)
    local prior = moves
    c.CurrentActivity = nil
    step(295)
    assert(not member.recovery and moves == prior)
    c.CurrentActivity, c.StackUpActivity, a.IsA = a, nil, no
    c.GetFallinActivity = returns(a)
    routing.cancel()
    do
        local subject = object(85)
        a.ArrestTarget, a.EvidenceItem, a.Door, a.CoverLandmark = subject, subject, subject, subject
        manager.ReportQueue.ForEach = function(_, visit)
            visit({ get = function() return subject end }, { get = function() return pawn end })
        end
        c.GetFallinActivity = none
        a.TimeNotMoving = 6
        local roles = {
            { "MoveTo", "move", "GetMoveActivity" },
            { "DoCollectEvidence", "collect", "GetCollectEvidenceActivity" },
            { "DoArrestTarget", "restrain", "GetArrestTargetActivity" },
            { "DoReportTarget", "report", "GetReportTargetActivity" },
            { "OpenDoor", "door", "ToggleDoorActivity" },
            { "OpenAndClear", "clearing", "BreachAndClearActivity" },
            { "SearchAndSecure", "search", "SearchAndSecureActivity" },
            { "SearchAndSecure", "landmark", "SearchLandmarkActivity" },
        }
        for index, role in ipairs(roles) do
            local name, purpose, field = table.unpack(role)
            local previous = c[field]
            c[field] = field:match("^Get") and function() return a end or a
            a.IsA, a.bRecalculatePathOnBlocked = yes, false
            session.gameSeconds = 400 + index * 30
            local t = session.gameSeconds
            command(1, index + 30, name, subject)
            c.GetActivityQueueCount = function() return 1 end
            for i = 0, 6 do
                step(t + i)
                assert(not member.recovery)
            end
            c.GetActivityQueueCount = zero
            pawn.IsFullBodyMontagePlaying = yes
            step(t + 7)
            pawn.IsFullBodyMontagePlaying = no
            for i = 8, 13 do
                step(t + i)
            end
            assert(
                member.recovery
                    and member.recovery.purpose == purpose
                    and a.bRecalculatePathOnBlocked,
                name
            )
            entry.stage = "combat"
            step(t + 14)
            assert(not member.recovery and not a.bRecalculatePathOnBlocked and moves == prior)
            entry.stage, a.IsActivityComplete = "calm", yes
            step(t + 70)
            if
                purpose == "collect"
                or purpose == "restrain"
                or purpose == "report"
                or purpose == "door"
            then
                assert(not orders.intents[1], name)
            else
                assert(member.directive.ended, name)
            end
            a.IsActivityComplete, c[field] = no, previous
            routing.cancel()
        end
        c.GetFallinActivity, a.IsA = returns(a), no
    end
    env.StaticFindObject = find
    return
end

package.path = (
    os.getenv("HF_SCRIPTS") or (arg[0]:match("^(.*[/\\])") or "") .. "../../mod/Scripts"
)
    .. "/?.lua;"
    .. package.path
local Assistance, Crew, Access =
    require("swat/assistance"), require("swat/crew"), require("swat/access")
local function yes() return true end
local function no() return false end
local function zero() return 0 end
local function none() end
local function same(a, b) return a ~= nil and a == b end
local function attempt(f, ...)
    local ok, result = pcall(f, ...)
    if ok then return result end
end
local function pawn(id, x)
    return {
        GetAddress = function() return id end,
        HasAnyFlags = no,
        IsValid = yes,
        K2_GetActorLocation = function() return { X = x, Y = 0, Z = 0 } end,
    }
end
local function officer(id, x)
    local p, c =
        pawn(id, x), {
            GetTeam = function() return 1 end,
            GetActivityQueueCount = zero,
            GetArrestTargetActivity = none,
            GetCollectEvidenceActivity = none,
            GetReportTargetActivity = none,
            GetFallinActivity = none,
        }
    c.Pawn, p.Controller = p, c
    p.GetDistanceTo = function(_, other) return math.abs(other:K2_GetActorLocation().X - x) end
    p.bIsWaiting, p.IsPlayingCarryAnims = false, no
    local function empty() return { IsValid = no } end
    c.TargetingComponent = {
        IsValid = yes,
        GetOwner = function() return c end,
        GetTrackedTarget = empty,
        GetLastKnownEnemy = empty,
    }
    return {
        pawn = p,
        controller = c,
        eligible = true,
        stage = "calm",
        npc = { role = "swat", officerKind = "squad", id = id },
    }
end
local function own(entry, actor)
    local c = entry.controller
    local a = {
        ArrestTarget = actor,
        IsValid = yes,
        HasAnyFlags = no,
        IsActivityComplete = no,
        IsActivityPaused = no,
        GetCharacter = function() return entry.pawn end,
        GetOwningController = function() return c end,
        GetActiveStateID = zero,
        GetProgressState = zero,
    }
    c.CurrentActivity, c.GetArrestTargetActivity = a, function() return a end
    return a
end
local person, item = pawn(3, 350), pawn(4, 150)
person.IsA = function(_, s) return s:find("CyberneticCharacter") end
person.bPreArrested, person.bIsPairedInteractionPlaying, person.bIsFakeSurrender =
    false, false, false
person.IsExplosiveVestBeingDisarmed, person.IsBeingArrested, person.IsBeingTakenHostage = no, no, no
person.IsPlayingDead, person.IsDeadOrUnconscious, person.IsIncapacitated = no, no, no
person.IsSurrendered, person.IsSurrenderComplete, person.CanArrest = yes, yes, yes
person.IsArrested, person.HasBeenReported = no, no
item.IsA = function(_, s) return s:find("EvidenceActor") end
item.GetAttachParentActor = function() return { IsValid = no } end
item.EvidenceComponent = {
    IsValid = yes,
    GetOwner = function() return item end,
    IsEvidenceCollected = no,
    GetEvidenceState = zero,
}
local a, b = officer(1, 0), officer(2, 50)
local trailer = officer(4, 0)
trailer.npc.officerKind = "trailer"
trailer.controller.GetTeam = function() error("trailer included in squad") end
local seen =
    { a, b, { pawn = person, npc = { id = 3, role = "civilian", protected = false } }, trailer }
local events, seq, calls, now = {}, 0, {}, 0
local function emit(event, fields)
    events[event], seq = (events[event] or 0) + 1, seq + 1
    if os.getenv("HF_TRACE") then
        print(
            "{\"event\":\""
                .. event
                .. "\",\"seq\":"
                .. seq
                .. ",\"gameSeconds\":"
                .. now
                .. fields
                .. "}"
        )
    end
    return seq
end
local function give(_, target, team)
    assert(team == 1)
    calls[#calls + 1] = target
end
local manager = {
    ReportQueue = {},
    CanGiveActivityToSWAT = yes,
    IsSWATTeamHoldingPosition = no,
    GiveCollectEvidenceCommand = give,
    GiveReportTargetCommand = give,
    GiveRestrainCommand = give,
}
local visible, adaptive, reason = { person, item }, true, nil
local api = {
    inWorld = function(p) return p and not p.lost end,
    same = same,
    possesses = function(c, p) return c.Pawn == p and p.Controller == c end,
    attempt = attempt,
    emit = emit,
    number = tostring,
    teams = { "red" },
    notify = none,
    influence = none,
    combat = no,
    threat = function(actor) return actor.bIsFakeSurrender end,
    key = function(p) return tostring(p:GetAddress()) end,
    sight = function() return visible end,
    active = function() return adaptive end,
    ready = function() return not reason, reason end,
}
do
    local entry = officer(1, 45)
    local visits, point = 0, { x = 12, y = 0, z = 0, cell = "0/0/0" }
    entry.routePoint = point
    local map = { visit = function() visits = visits + 1 end }
    local selection =
        { team = 1, manager = manager, map = map, automatic = true, settings = { redTeam = 1 } }
    local team = Crew.scan(api, selection, { entry }, 0, 1)
    assert(team[1].point == point and visits == 0)
    selection.automatic = nil
    team = Crew.scan(api, selection, { entry }, 0, 1)
    assert(team[1].point.x == 45 and visits == 1)
end
do
    local entry, work = officer(1, 0), HFWork
    entry.pawn.CapsuleComponent = {
        IsValid = yes,
        GetOwner = function() return entry.pawn end,
        GetScaledCapsuleRadius = function() return 35 end,
        GetScaledCapsuleHalfHeight = function() return 90 end,
    }
    local traces, reply = 0
    HFWork = function(request)
        if request:match("^survey ") then return "check 2 0 140 0 0 0 0 0" end
        reply = request
    end
    Access.survey(entry, 1, {
        SphereTraceSingle = function(_, _, _, goal)
            traces = traces + 1
            assert(goal.X == 140 and goal.Z == 0)
            return true
        end,
    }, nil, {})
    HFWork = work
    assert(traces == 1 and reply == "access 1 1 2 0 0")
end
do
    local orders =
        { orderHooks = true, trips = {}, intents = {}, commandAt = {}, returning = {}, inMenu = no }
    local channel = { adaptive = true, connected = true, incoming = {} }
    local idle = assert(package.searchpath("bindings/idle", package.path))
    local env = setmetatable({ HFWork = none }, { __index = _G })
    local function commandState() return 1, 0, manager end
    local function fallingIn(activity) return activity == "formation" end
    local helpers = setmetatable({ groundSpeed = zero, fallingIn = fallingIn }, { __index = api })
    local opportunity = assert(loadfile(idle, "t", env))(
        channel,
        orders,
        { ready = true },
        helpers,
        { autonomy = none },
        { settings = { redTeam = 1, blueTeam = 0 } },
        commandState,
        api.teams
    )
    local free, busy = officer(6, 5), officer(7, 10)
    local intent = { name = "DoArrestTarget", time = 0, frame = 1 }
    orders.intents[1], manager.ClearingQueue, manager.QueuedSwatCommandMap = intent, {}, {}
    free.controller.CurrentActivity, free.controller.IsActivelyMovingOnPath = "formation", no
    free.controller.bStopDecisionMaking, free.npc.formedAfter = false, intent.frame
    free.pawn.bIsPairedInteractionPlaying, free.pawn.IsFullBodyMontagePlaying = false, no
    busy.npc.work = "working"
    busy.npc.directive = { intent = intent, purpose = "restrain" }
    local leader = { IsDeadOrUnconscious = no, GetDistanceTo = function() return 100 end }
    opportunity({ free, busy }, 1, 60, leader)
    assert(orders.readySides == 0)
    busy.stage, busy.npc.condition = "combat", { unavailable = true }
    opportunity({ busy, free }, 1, 60.25, leader)
    assert(orders.readySides == 1)
    busy.npc.condition = nil
    busy.npc.directive.ended = true
    opportunity({ busy, free }, 1, 60.5, leader)
    assert(orders.readySides == 0)
    busy.stage = "calm"
    opportunity({ busy, free }, 1, 61, leader)
    assert(orders.readySides == 1)
    orders.intents[1] = nil
    free.controller.GetTeam = function() return 2 end
    local distance, speed = 700, 0
    leader.GetDistanceTo = function() return distance end
    helpers.groundSpeed = function() return speed end
    local function poll(now, mask)
        opportunity({ free }, 1, now, leader)
        assert(orders.readySides == mask and orders.guard == 2)
    end
    poll(62, 0)
    distance = 450
    poll(64, 0)
    distance = 250
    poll(64.5, 2)
    speed = 200
    poll(65, 0)
    speed = 0
    poll(65.5, 0)
    poll(66.5, 2)
    local formation = { MoveAcceptanceRadius = 40, HasReachedLocation = no }
    free.controller.CurrentActivity = formation
    helpers.fallingIn = function(activity) return activity == formation end
    helpers.finite = function(value) return type(value) == "number" end
    distance = 700
    poll(67, 0)
    distance = 450
    poll(72, 0)
    formation.HasReachedLocation = yes
    poll(73, 2)
    local settings = { redTeam = 2, blueTeam = 2 }
    assert(Crew.guard(settings, { 200, 150 }) == 2)
    assert(Crew.guard(settings, { 100, 150 }, 2) == 2)
    assert(Crew.guard(settings, { 100, 675 }, 2) == 1)
    settings.blueTeam = 0
    assert(Crew.guard(settings, { 100, 400 }, 1) == 2)
end
local function start(system)
    return system:start({
        team = 1,
        manager = manager,
        priority = "people",
        settings = { restrain = 0, collect = 0 },
    })
end
do
    local player = { GetDistanceTo = function() return 651 end }
    for red = 0, 3 do
        for blue = 0, 3 do
            local settings = { redTeam = red, blueTeam = blue, explore = 1 }
            for side, role in ipairs({ red, blue }) do
                local search = role == 1 or role == 2
                assert(Crew.permits(settings, side, "explore") == search)
                for _, kind in ipairs({ "report", "collect", "restrain" }) do
                    assert(Crew.permits(settings, side, kind, player, person) == search)
                    assert(Crew.permits(settings, side, kind, a.pawn, person) == (role ~= 3))
                end
            end
        end
    end
    local auto = Assistance.new(setmetatable({ emit = function() return 1 end }, { __index = api }))
    local route = Access.route
    Access.route = function(officer, target) return officer.pawn:GetDistanceTo(target) end
    local job = auto:start({
        team = 1,
        manager = manager,
        automatic = true,
        settings = { redTeam = 2, blueTeam = 2, restrain = 0, collect = 0 },
    })
    auto:step(seen, 1, 0, {}, { assistance = {}, seq = seq })
    assert(not job.task and #calls == 0)
    local original = person.IsA
    person.IsA = function(_, cls) return original(nil, cls) or cls:find("SuspectCharacter") end
    person.bIsFakeSurrender, job.settings.collect = true, 1
    auto.api.approach = function() error("unsafe exploration") end
    auto:step(seen, 1, 2, {}, { assistance = {}, seq = seq })
    assert(not job.task and #calls == 0 and job.phase == "active enemy contact")
    visible = nil
    auto:step(seen, 1, 4, {}, { assistance = {}, seq = seq })
    assert(not job.task and #calls == 0)
    visible, auto.api.approach = { person, item }, nil
    person.IsA, person.bIsFakeSurrender, job.settings.collect = original, false, 0
    job.settings.restrain = 1
    auto:step(seen, 1, 6, {}, { assistance = {}, seq = seq })
    assert(job.task and calls[1] == person)
    job.settings.navigation = 0
    job.task.obstructed = 6
    auto:defer(job, "obstructed", 7, true)
    auto:step(seen, 1, 15, {}, { assistance = {}, seq = seq })
    assert(not job.task and #calls == 1)
    job.settings.collect = 1
    auto:step(seen, 1, 17, {}, { assistance = {}, seq = seq })
    assert(job.task and #calls == 2 and calls[2] == item)
    auto:stop("test ended")
    Access.route = route
    a.npc.duty, b.npc.duty = nil, nil
    calls = {}
end
do
    local route = Access.route
    Access.route = function() return 350 end
    for _, cause in ipairs({ "travel", "interaction", "paused", "replaced", "other" }) do
        local member, log, index = officer(1, 0), {}, 0
        local auto = Assistance.new(setmetatable({
            emit = function(name, fields)
                log[name], index = fields, index + 1
                return index
            end,
            sight = function() return { person } end,
        }, { __index = api }))
        local job = auto:start({
            team = 1,
            manager = setmetatable({ GiveRestrainCommand = yes }, { __index = manager }),
            automatic = true,
            settings = { redTeam = 1 },
        })
        local function poll(time)
            return auto:step({ member, seen[3] }, 1, time, {}, { seq = index })
        end
        poll(0)
        local active = own(member, person)
        member.npc.work = "working"
        active.IsProgressActivity = cause == "interaction" and yes or no
        poll(1)
        poll(2)
        assert(job.task.owner == 1 and not log.adminVerified)
        if cause == "travel" or cause == "interaction" then
            member.controller.CurrentActivity = nil
            poll(3)
            poll(6)
            assert(log.adminInterrupted:find("\"engaged\":" .. tostring(cause == "interaction")))
            assert(not job.task and not log.adminVerified)
        else
            active.IsActivityPaused = yes
            poll(3)
            if cause == "replaced" then own(member, person) end
            if cause == "other" then member.controller.CurrentActivity = nil end
            poll(4)
            person.IsArrested = yes
            assert(poll(5) == "verified" and log.adminVerified:find("\"observedOwner\":null"))
            assert(not job.task and member.npc.duty.completed == 0)
            person.IsArrested = no
        end
    end
    Access.route = route
end
do
    local route = Access.route
    Access.route = function(o, target) return o.pawn:GetDistanceTo(target) end
    for _, cause in ipairs({ "rejected", "blocked", "missing", "never started", "downed" }) do
        local first, peer = officer(1, 0), officer(2, 50)
        local roster = { first, peer, seen[3] }
        local index, requests, verified, retries = 0, 0, 0, 0
        local auto = Assistance.new(setmetatable({
            emit = function(name)
                index = index + 1
                if name == "adminVerified" then verified = verified + 1 end
                if name == "adminResumed" then retries = retries + 1 end
                return index
            end,
            teams = { "red", "blue" },
            sight = function() return { person } end,
        }, { __index = api }))
        local commands = setmetatable({
            GiveRestrainCommand = function()
                requests = requests + 1
                return cause ~= "rejected" or requests > 4
            end,
        }, { __index = manager })
        local function begin(side)
            return auto:start({
                team = side,
                manager = commands,
                automatic = true,
                settings = { redTeam = 1, blueTeam = 1 },
            })
        end
        local job = begin(1)
        local function poll(t)
            local ended = auto:step(roster, 1, t, {}, { seq = index })
            if ended then auto:stop(ended) end
            return ended
        end
        poll(0)
        assert(requests == 1 and verified == 0)
        local location = person.K2_GetActorLocation
        local resume
        if cause == "rejected" then
            for t = 1, 100 do
                if not auto.job then job = begin(1) end
                poll(t)
            end
            assert(requests == 3 and not job.task)
            auto:stop("finished")
            peer.controller.GetTeam = function() return 2 end
            job = begin(2)
            poll(101)
            assert(requests == 4 and not job.task)
            poll(180)
            assert(requests == 4)
            person.K2_GetActorLocation = pawn(3, 450).K2_GetActorLocation
            job = begin(2)
            resume = 182
        elseif cause == "blocked" then
            local active = own(first, person)
            first.npc.work = "stalled"
            for t = 1, 36 do
                poll(t)
            end
            assert(not job.task and first.controller.CurrentActivity == active and requests == 1)
            first.controller.CurrentActivity = nil
            resume = 38
        elseif cause == "missing" then
            person.lost = true
            poll(1)
            person.lost = nil
            resume = 9
        elseif cause == "downed" then
            own(first, person)
            poll(1)
            first.stage, first.npc.condition = "combat", { unavailable = true }
            poll(2)
            assert(first.controller.CurrentActivity and not job.task)
            resume = 10
        else
            for t = 1, 16 do
                poll(t)
            end
            resume = 18
        end
        assert(not job.task and verified == 0)
        poll(resume)
        assert(job.task and requests == retries + 1 and retries > 0)
        own(peer, person)
        poll(resume + 1)
        assert(job.task.owner == 2 and verified == 0)
        person.IsArrested = yes
        assert(poll(resume + 2) == "verified" and verified == 1 and auto.tasks.remaining == 0)
        person.IsArrested, person.K2_GetActorLocation = no, location
    end
    Access.route = route
end
local system = Assistance.new(api)
local job = start(system)
local function tick(t)
    now = t
    local stop = system:step(seen, 1, t, {}, { assistance = {}, seq = seq })
    if stop then system:stop(stop) end
    return stop
end
emit("character", ",\"id\":1,\"role\":\"swat\"")
emit("character", ",\"id\":2,\"role\":\"swat\"")
emit("shadowTick", ",\"mode\":\"adaptive\"")
tick(0)
assert(not trailer.npc.duty)
assert(
    #calls == 1 and calls[1] == person and events.adminDiscovered == 2 and not events.adminVerified
)
local activity = own(a, person)
activity.IsActivityPaused = yes
a.npc.work = "stalled"
for i = 1, 125 do
    tick(i)
end
assert(job.task.owner == 1 and not events.adminObstruction and #calls == 1)
activity.IsActivityPaused = no
for i = 126, 139 do
    tick(i)
end
assert(events.adminObstruction == 1 and job.task.owner == 1 and not events.adminInterrupted)
tick(141)
assert(#calls == 1 and job.task.owner == 1)
a.controller.CurrentActivity = nil
a.eligible = false
visible = { person }
tick(143)
assert(#calls == 1)
tick(146)
assert(not job.task and events.adminInterrupted == 1 and #calls == 1)
tick(147)
assert(#calls == 2 and events.adminResumed == 1)
own(b, person)
tick(148)
assert(job.task.owner == 2 and events.adminReassigned == 1)
person.IsArrested = yes
tick(149)
b.controller.CurrentActivity = nil
tick(150)
assert(job.task.kind == "report" and job.task.dependency and b.npc.duty.completed == 1)
person.HasBeenReported = yes
tick(151)
assert(events.adminVerified == 2 and b.npc.duty.completed == 1)
visible = { item }
tick(152)
tick(162)
tick(280)
assert(#calls == 4 and not job.task and system.tasks.remaining == 1)
item.EvidenceComponent.IsEvidenceCollected = yes
tick(282)
assert(events.adminLateVerified == 1 and system.tasks.remaining == 0)
reason = "player command"
assert(tick(283) == "player command" and not system.job)
reason = nil
system = Assistance.new(api)
assert(system.tasks.size == 0)
if HFWork then
    HFWork("reset 0")
else
    assert(system.map.size == 0)
end
a.eligible, person.IsArrested, person.HasBeenReported = true, no, no
job = start(system)
visible = { person }
adaptive = false
assert(tick(284) == "unavailable" and #calls == 4)
adaptive = true
job = start(system)
reason = "waiting"
tick(285)
reason = nil
tick(300)
for i = 0, 2 do
    local t = 301 + 30 * i
    own(a, person).IsProgressActivity = yes
    a.npc.work = "working"
    tick(t)
    tick(t + 0.5)
    assert(job.phase == "engaged")
    a.controller.CurrentActivity, a.npc.work = nil, nil
    tick(t + 1)
    tick(t + 5)
    tick(t + 25)
end
assert(#calls == 7 and not job.task and system.tasks.entries["restrain/3"].state == "unavailable")
tick(500)
assert(#calls == 7)
local hp, sources = 100, {}
a.pawn.GetCurrentHealth = function() return hp end
a.pawn.GetMaxHealth = function() return 100 end
a.pawn.IsDowned = no
a.pawn.IsInjured = function() return hp < 100 end
a.pawn.IsIncapacitated = function() return hp == 0 end
for i, h in ipairs({ 100, 0, 0, 100 }) do
    hp = h
    Crew.observe(a, i * 3, false, sources, emit)
end
assert(
    events.conditionLoss == 1
        and events.conditionRecovery == 1
        and sources[1].expression == "downed"
)
assert(not a.npc.condition.unavailable)
if HFWork then HFWork("reset 0") end
local map = Access.new()
local function estimate(origin, goal, t)
    if HFWork then return tonumber(HFWork("route " .. t .. " " .. origin .. " " .. goal)) end
    return map:estimate(origin, goal, t)
end
local x, y = Access.position(a.pawn), Access.position(person)
map:visit(1, x, 0)
map:visit(1, y, 1)
assert(estimate(x.cell, y.cell, 2) > 0 and estimate(y.cell, x.cell, 2) == 0)
map:obstruction({ failures = 0, cell = "unvisited" }, x.cell, 2)
assert(estimate(x.cell, "unvisited", 2) == -70)
map:served(x.cell, "unvisited", 2)
assert(estimate(x.cell, "unvisited", 2) == 30 and estimate(x.cell, "unvisited", 52) == 0)
map:obstruction({ failures = 0, cell = y.cell }, x.cell, 2)
assert(estimate(x.cell, y.cell, 3) < 0 and estimate(x.cell, y.cell, 55) == 0)
map:prune(125)
if HFWork then
    assert(estimate(x.cell, x.cell, 125) == 0 and estimate(y.cell, y.cell, 125) == 0)
else
    assert(map.size == 0 and not next(map.tracks))
end
if os.getenv("HF_TRACE") then return end

local queries, selectedSide = 0, nil
for _, actor in ipairs({ a.pawn, b.pawn, person }) do
    actor.CapsuleComponent = {
        IsValid = yes,
        GetScaledCapsuleHalfHeight = function() return 90 end,
    }
end
StaticFindObject = function(name)
    assert(name == "/Script/NavigationSystem.Default__NavigationSystemV1")
    return {
        IsValid = yes,
        FindPathToLocationSynchronously = function(_, world, from, to, controller, filter)
            assert(filter == nil)
            queries = queries + 1
            assert(world == a.pawn or world == b.pawn)
            assert(to.X == 350 and from.X < to.X)
            assert(from.Z == -90 and to.Z == -90)
            local points = {
                ForEach = function(_, visit)
                    visit(1, { get = function() return { X = 720, Y = 0, Z = 0 } end })
                end,
            }
            return {
                IsValid = yes,
                IsPartial = function() return controller == a.controller end,
                PathPoints = points,
                GetPathLength = function() return 375 end,
            }
        end,
    }
end
a.npc.duty, b.npc.duty = nil, nil
a.pawn.GetDistanceTo = function() return 125 end
b.controller.GetTeam = function() return 2 end
api.teams[5] = "squad"
manager.GiveRestrainCommand = function(_, target, team)
    assert(target == person and not selectedSide)
    selectedSide = team
end
system = Assistance.new(api)
job = system:start({ team = 5, manager = manager })
tick(510)
assert(queries == 2 and selectedSide == 2 and job.task.side == 2 and events.adminRouteDeferred == 1)
own(b, person)
tick(511)
assert(job.task.owner == 2 and job.completed == 0)
person.IsArrested = yes
tick(512)
assert(job.completed == 1 and b.npc.duty.completed == 1 and a.npc.duty.completed == 0)
if HFWork then
    HFWork("visit 513 3 4/0/0 720 0 0 1")
    assert(Access.route(b, person, y.cell, 514) == "busy approach")
    assert(Access.route(b, person, y.cell, 518) == 375)
end
local assigned = {}
local function assign(actor, side)
    return function(_, target, team)
        assert(target == actor and team == side and not assigned[team])
        assigned[team] = target
    end
end
manager.GiveCollectEvidenceCommand = assign(item, 2)
manager.GiveRestrainCommand = assign(person, 1)
StaticFindObject = function()
    return {
        IsValid = yes,
        FindPathToLocationSynchronously = function()
            return { IsValid = yes, IsPartial = no, GetPathLength = function() return 100 end }
        end,
    }
end
b.controller.CurrentActivity = nil
a.npc.work = nil
person.IsArrested, item.EvidenceComponent.IsEvidenceCollected = no, no
visible = { person, item }
local function startGold()
    system = Assistance.new(api)
    job = system:start({
        team = 5,
        manager = manager,
        automatic = true,
        settings = { redTeam = 0, blueTeam = 0 },
        free = { true, true },
        priority = "people",
    })
end
local function gold(t)
    return system:step(seen, 1, t, a.pawn, { assistance = {}, seq = seq })
end
startGold()
gold(520)
assert(assigned[1] == person and not assigned[2])
gold(520.5)
assert(not job.task.owner and assigned[2] == item and job.wing.task.side == 2)
own(a, person)
gold(521)
gold(522)
assert(job.task.owner == 1 and assigned[2] == item and job.wing.task.side == 2)
own(a, person)
person.IsArrested = yes
gold(523)
assert(system.job.task.kind == "collect" and not system.job.wing)
assert(job.completed == 1 and a.npc.duty.completed == 0)
system:stop("player command")
assert(not system.job)
for side = 1, 2 do
    assigned, person.IsArrested, a.controller.CurrentActivity = {}, no, nil
    startGold()
    local t = 530 + side * 10
    gold(t)
    own(a, person)
    gold(t + 1)
    gold(t + 2)
    local tasks = { job.task, job.wing.task }
    local other = tasks[3 - side]
    local order = assert(other.order)
    tasks[side].obstructed = t
    system:interrupt(side)
    assert(tasks[side].closed and not tasks[side].order and not tasks[side].obstructed)
    assert(system.job.team == 3 - side and system.job.task == other and not system.job.wing)
    assert(not other.closed and other.order == order)
    system:interrupt(5)
    assert(not system.job and other.closed and not other.order)
end
do
    assigned, a.controller.CurrentActivity = {}, nil
    startGold()
    gold(560)
    own(a, person)
    gold(561)
    gold(562)
    local other, ready = job.wing.task, api.ready
    api.ready = function(_, _, side)
        if side == 1 then return false, "player command" end
        return true
    end
    assert(not gold(563) and system.job.task == other, "Red hold cancelled Blue's assignment")
    assert(not other.closed and other.order and not job.task)
    api.ready = ready
    system:stop("player command")
end
assigned, visible, a.controller.CurrentActivity = {}, { person }, nil
system = Assistance.new(api)
job = start(system)
a.controller.Pawn = nil
tick(598)
assert(not job.task and not assigned[1])
a.controller.Pawn = a.pawn
tick(600)
local stuck = own(a, person)
a.npc.work = "working"
for t = 601, 735 do
    tick(t)
end
assert(not job.task and assigned[1] == person and a.controller.CurrentActivity == stuck)
assert(system.tasks.entries["restrain/3"].state == "deferred")
a.controller.CurrentActivity = nil
system = Assistance.new(api)
job = start(system)
manager.GiveRestrainCommand = function() system:interrupt(1) end
tick(740)
assert(not system.job and not job.task and not job.actor)
local late, observed = events.adminLateVerified, events.adminObservedComplete or 0
person.IsArrested, person.HasBeenReported = yes, yes
start(system)
tick(742)
assert(events.adminLateVerified == late and events.adminObservedComplete == observed + 1)
do
    local attempts = 0
    manager.GiveCollectEvidenceCommand = function(_, target, team)
        assert(target == item and team == 2)
        attempts = attempts + 1
        return attempts > 1
    end
    a.stage, a.npc.work, visible = "alert", nil, { item }
    item.EvidenceComponent.IsEvidenceCollected = no
    startGold()
    job.free[1] = false
    gold(750)
    assert(attempts == 1 and not job.task)
    gold(755)
    assert(attempts == 1)
    gold(759)
    assert(attempts == 2 and job.task.kind == "collect")
    local collect = own(b, item)
    b.controller.GetArrestTargetActivity = nil
    b.controller.GetCollectEvidenceActivity = function() return collect end
    collect.EvidenceItem = item
    gold(760)
    assert(job.task.owner == 2)
    item.EvidenceComponent.IsEvidenceCollected = yes
    assert(gold(761) == "verified" and system.tasks.remaining == 0)
    b.controller.CurrentActivity = nil
    local owner = a.pawn
    manager.ReportQueue = {
        true,
        ForEach = function(_, visit)
            visit({ get = function() return person end }, { get = function() return owner end })
        end,
    }
    assigned, visible, person.HasBeenReported = {}, { person }, no
    manager.GiveReportTargetCommand = assign(person, 2)
    startGold()
    job.free[1] = false
    gold(770)
    assert(not job.task and not assigned[2])
    owner = { lost = true }
    local tracked, original = seen[3], person.IsA
    seen[3] = nil
    person.IsA = function(_, cls)
        return original(nil, cls) or cls == "/Script/ReadyOrNot.CivilianCharacter"
    end
    person.IsPlayerControlled = no
    gold(772)
    assert(assigned[2] == person and job.task.kind == "report")
    local report = own(b, person)
    b.controller.GetArrestTargetActivity = none
    b.controller.GetReportTargetActivity = function() return report end
    owner = b.pawn
    gold(773)
    assert(job.task.owner == 2)
    person.HasBeenReported = yes
    assert(gold(774) == "verified" and system.tasks.remaining == 0)
    seen[3], person.IsA = tracked, original
    b.controller.CurrentActivity = nil
    assigned, visible, item.EvidenceComponent.IsEvidenceCollected = {}, { item }, no
    manager.GiveCollectEvidenceCommand = assign(item, 2)
    startGold()
    job.free[1] = false
    gold(780)
    assert(assigned[2] == item, "A completed report blocked evidence collection")
    assigned, visible, person.HasBeenReported = {}, { person }, no
    local queue = manager.ReportQueue
    manager.ReportQueue = nil
    startGold()
    job.free[1] = false
    gold(785)
    assert(not job.task and not assigned[2])
    visible = { person, item }
    gold(787)
    assert(assigned[2] == item and job.task.kind == "collect")
    manager.ReportQueue = queue
end
print("Scheduling, ownership, recovery, conditions and access checks passed")
