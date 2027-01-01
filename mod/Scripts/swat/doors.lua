local life = require("core/session")
local helpers = require("core/helpers")
local Crew = require("swat/crew")
local Access = require("swat/access")
local telemetry = require("core/telemetry") --@debug
local UEHelpers = require("UEHelpers")
local orders = life.orders

local function valid(actor, pawn)
    return actor:IsValid()
        and actor:IsA("/Script/ReadyOrNot.Door")
        and not actor:HasAnyFlags(helpers.templates)
        and helpers.same(actor:GetWorld(), pawn:GetWorld())
end

local function reportDoor(now, x, y, z, radius)
    HFWork(string.format("door %s %.17g %.17g %.17g %.17g", now, x, y, z, radius))
end

local function doorState(actor)
    if actor:IsValid() then return actor.OpenCloseAmount, actor:IsLocked() end
end

local function refresh(item, amount, locked, now)
    if amount == item.amount and locked == item.locked then return end
    if locked ~= item.locked or amount == 0 then
        item.retry, item.attempts = nil, 0
    end
    if amount == 0 then item.crossed = nil end
    item.amount, item.locked = amount, locked
    local p = item.hit
    if HFWork then reportDoor(now, p.X, p.Y, p.Z, item.radius) end
end

local function changes(now)
    local watched = orders.doors
    if not watched or not now then return end
    for _ = 1, math.min(2, #watched) do
        local item = table.remove(watched, 1)
        local ok, amount, locked = pcall(doorState, item.actor)
        if ok and helpers.finite(amount) and type(locked) == "boolean" then
            refresh(item, amount, locked, now)
            watched[#watched + 1] = item
        end
    end
end

local function watch(door, radius, now)
    local a = door.actor
    local amount, locked = doorState(a)
    local watched = orders.doors or {}
    orders.doors = watched
    for _, item in ipairs(watched) do
        if helpers.same(a, item.actor) then
            item.hit = door.hit
            refresh(item, amount, locked, now)
            return item
        end
    end
    if #watched >= 64 then table.remove(watched, 1) end
    local item = {
        actor = a,
        hit = door.hit,
        center = Access.position(a),
        radius = radius,
        amount = amount,
        locked = locked,
        attempts = 0,
    }
    watched[#watched + 1] = item
    return item
end

-- A change of side away from the opening can mean going around a wall
local function crosses(a, from, to, mid, radius)
    local dx, dy = to.X - from.X, to.Y - from.Y
    local u, v = mid.X - from.X, mid.Y - from.Y
    local length = dx * dx + dy * dy
    local along = dx * u + dy * v
    if
        length == 0
        or along < 0
        or along > length
        or (dx * v - dy * u) ^ 2 > radius ^ 2 * length
        or math.abs(from.Z - to.Z) > 90
    then
        return false
    end
    local front = a:IsPointInFrontOfDoor(from)
    return type(front) == "boolean" and a:IsPointInFrontOfDoor(to) == not front
end

local function opened(a)
    return a:IsOpen() == true and a:IsClosed() == false
end

local function ahead(t, point)
    if not orders.doors then return end
    local p = t.pawn:K2_GetActorLocation()
    for _, item in ipairs(orders.doors) do
        local a = item.actor
        if
            not item.crossed
            and Access.distance(item.hit, p) <= 8 * item.radius
            and valid(a, t.pawn)
            and opened(a)
        then
            local mid = a:GetDoorMidLocation()
            if crosses(a, p, point, mid, item.radius) then
                return { actor = a, hit = { X = mid.X, Y = mid.Y, Z = mid.Z }, goal = point }
            end
        end
    end
end

local function enum(name, value, expected)
    local e = StaticFindObject("/Script/ReadyOrNot." .. name)
    return e and e:IsValid() and e:GetNameByValue(value):ToString():match("([^:]+)$") == expected
end

local function equipment(p, category, name)
    local inventory = p.InventoryComp
    if
        not inventory
        or not inventory:IsValid()
        or not helpers.same(inventory:GetOwner(), p)
        or not inventory:IsA("/Script/ReadyOrNot.InventoryComponent")
        or not enum("EItemCategory", category, name)
        or inventory:CountInventoryItemType(category) <= 0
    then
        return
    end
    local item = inventory:GetInventoryItemOfType(category)
    if
        item
        and item:IsValid()
        and not item:HasAnyFlags(helpers.templates)
        and item.bInInventory == true
        and item.bIsEmptyItem == false
        and item.bDropping == false
        and inventory:HasInventoryItem(item) == true
        and inventory:CanEquip(item) == true
    then
        local class = item:GetClass()
        if class and class:IsValid() then return class end
    end
end

local function forced(a, members, policy)
    if (policy ~= 1 and policy ~= 2) or a.bSWATKnowsLockState ~= true then return end
    for _, member in ipairs(members) do
        if a.bKickAlwaysFails == false and a:CanKickDoor(member.pawn) == true then return 3 end
    end
    for _, member in ipairs(members) do
        local p = member.pawn
        if
            a.bCanUseRam == true
            and a:CanRamDoor(p) == true
            and a:CanEquipBatteringRam(p) == true
        then
            local class = equipment(p, 41, "IC_BatteringRam")
            if class then return 5, class end
        end
    end
    if policy ~= 2 or a.bSWATKnowsTrapState ~= true then return end
    for _, member in ipairs(members) do
        local p = member.pawn
        if
            a.bCanUseC2 == true
            and a:CanEquipC2Explosive(p) == true
            and a:CanPlaceC2Explosive(p) == true
        then
            local class = equipment(p, 38, "IC_C2Explosive")
            if class then return 6, class end
        end
    end
end

local breach = "Door:Door DoorBreachType:EDoorBreachType TeamType:ETeamType CommandLocation:Vector"
    .. " DoorBreachItemClass:class DoorUseItemClass:class bWithLeader:bool bWithLeaderItem:bool"
    .. " bAutoClear:bool bLastAutoClear:bool CustomStackUpStyle:EStackUpStyle bIsSWATCommand:bool"
local methods = { "Open", "Move", "Kick", [5] = "Ram", [6] = "C2" }

local function clearMethod(t, door, item, members, now, origin, front)
    local a, hit, radius = door.actor, door.hit, item.radius
    if
        #members ~= 2
        or not t.manager.GiveBreachAndClearCommand
        or not Access.signature("SWATManager:GiveBreachAndClearCommand", breach)
        or not enum("EStackUpStyle", 0, "Auto")
        or not enum("ETeamType", t.side, t.side == 1 and "TT_SERT_RED" or "TT_SERT_BLUE")
        or a:IsStackUpDisabled(hit) ~= false
    then
        return
    end
    for _, member in ipairs(members) do
        if not member.stable or a:IsActorInFrontOfDoor(member.pawn) ~= front then return end
    end
    local goal = door.goal
    if not goal then
        local dx, dy = hit.X - origin.X, hit.Y - origin.Y
        local span = math.sqrt(dx * dx + dy * dy)
        if span <= 1.5 * radius then return end
        local scale = 1 - 1.25 * radius / span
        goal = Access.shifted(origin, dx * scale, dy * scale)
    end
    if not Access.approach(t, goal, now, UEHelpers.GetKismetSystemLibrary(), true) then return end
    local method, class
    if item.locked then
        method, class = forced(a, members, life.settings.doorPolicy)
    else
        method = door.goal and 2 or 1
    end
    if method and enum("EDoorBreachType", method, methods[method]) then return method, class end
end

local function sameDoor(a, other)
    return other
        and other:IsValid()
        and (
            helpers.same(a, other)
            or helpers.same(a:GetSubDoor(), other)
            or other:IsA("/Script/ReadyOrNot.Door") and helpers.same(other:GetSubDoor(), a)
        )
end

local function reserved(t, a)
    local peer = orders.intents[3 - t.side]
    if peer and sameDoor(a, peer.target) then return true end
    local other = orders.trips[3 - t.side]
    if other and sameDoor(a, other.door) then return true end
    local queue = t.manager.QueuedSwatCommandMap
    if #queue == 0 then return false end
    -- Only a confirmed order for a different door can run independently
    local independent = 0
    if queue.ForEach then
        queue:ForEach(function(key, value)
            if key:get() ~= 3 - t.side or not value then return end
            local target = Access.queuedDoor(value:get())
            if
                target
                and helpers.same(target:GetWorld(), a:GetWorld())
                and not sameDoor(a, target)
            then
                independent = independent + 1
            end
        end)
    end
    return independent ~= #queue
end

local function eligible(t, player, live)
    local side, m = t.side, t.manager
    local intent = orders.intents[side]
    if
        not Crew.permits(life.settings, side, "explore")
        or side == orders.guard
        or intent and not (intent.name or ""):match("^FallIn")
        or not m:IsA("/Script/ReadyOrNot.SWATManager")
        or m:HasAnyFlags(helpers.templates)
        or not helpers.same(m.SquadLeader, player)
        or player:IsDeadOrUnconscious() ~= false
    then
        return
    end
    local members, known = {}, {}
    for id, entry in pairs(life.previous) do
        if entry.npc.officerKind == "squad" then
            local c, p = entry.controller, entry.pawn
            local team = c:GetTeam()
            if (team ~= 1 and team ~= 2) or known[p:GetAddress()] then return end
            known[p:GetAddress()] = team
            if team == side then
                local condition = entry.npc.condition
                if
                    not live(entry, m, side)
                    or entry.contact
                    or c:GetMoveStatus() ~= 0
                    or c:IsActivelyMovingOnPath() ~= false
                    or not p:IsA("/Script/ReadyOrNot.SWATCharacter")
                    or condition and condition.injured
                    or intent and entry.npc.formedAfter ~= intent.frame
                then
                    return
                end
                members[#members + 1] = {
                    id = id,
                    pawn = p,
                    controller = c,
                    stable = condition and condition.state == "stable",
                }
            end
        end
    end
    if Crew.roster(m, known, side, t.pawn) then return members end
end

local function request(t, door, now, live, player)
    local a, p, m = door.actor, t.pawn, t.manager
    if not valid(a, p) or not door.hit then return "door unavailable" end
    local r, h = Access.dimensions(p)
    if not r then return "door unavailable" end
    local item = watch(door, r, now)
    if reserved(t, a) then return "door reserved" end
    if item.attempts >= 3 or item.retry and now < item.retry then return "door deferred" end
    local hit, origin = door.hit, p:K2_GetActorLocation()
    if
        not (
            (hit.X - origin.X) ^ 2 + (hit.Y - origin.Y) ^ 2 <= (8 * r) ^ 2
            and math.abs(hit.Z - origin.Z) <= h
        )
    then
        return "door out of reach"
    end
    local locked = item.locked
    if
        type(locked) ~= "boolean"
        or (door.goal and (locked or not opened(a)))
        or not door.goal and (a:IsOpen() ~= false or a:IsClosed() ~= true)
        or a:IsAnyInteractionPlaying() ~= false
        or a:IsAnyAIOpening() ~= false
        or a:IsAnyAIClosing() ~= false
        or a.bHeldPushDoor ~= false
        or a.bPendingSubDoorKick ~= false
        or #a.CurrentStackUpActivities ~= 0
        or #a.CurrentActivities ~= 0
    then
        return "door busy"
    end
    local front = a:IsActorInFrontOfDoor(p)
    if
        a:IsJammed() ~= false
        or a.bJamInProgress ~= false
        or a:IsTrapLive() ~= false
        or a:IsC2Placed() ~= false
        or a.AttachedWedge and a.AttachedWedge:IsValid()
        or a:IsElectronicDoor() ~= false
        or a:IsAlwaysLocked() ~= false
        or a.bOneWay ~= false
        or a.bNoAutomaticClearing ~= false
        or a:IsDoorBroken() ~= false
        or a.bCanPlayerInteract ~= true
        or not (front == true and a.bCanIssueOrdersOnFrontSide == true or front == false and a.bCanIssueOrdersOnBackSide == true)
        or not locked and not door.goal and a:CanOpenDoor(p) ~= true
    then
        return "door restricted"
    end
    local members = eligible(t, player, live)
    if not members then return "door team occupied" end

    local ok, method, class = pcall(clearMethod, t, door, item, members, now, origin, front)
    if not ok then method = nil end
    if not method then
        if locked then return "door locked" end
        if
            door.goal
            or not Access.signature(
                "SWATManager:GiveOpenDoorCommand",
                "Target:Actor TeamType:ETeamType CommandLocation:Vector"
            )
        then
            return "door interface unavailable"
        end
    end
    if orders.trips[t.side] ~= t then return "door interrupted" end
    item.attempts = item.attempts + 1
    item.retry = now + 20
    t.purpose, t.door, t.since, t.episode, t.amount = "door", a, now, nil, a.OpenCloseAmount
    t.origin, t.destination = { X = origin.X, Y = origin.Y, Z = origin.Z }, hit
    t.members, t.clear, t.watched = members, method, item
    telemetry.route(t, "door command attempted", now, methods[method] or "ordinary door") --@debug
    -- Manager calls bypass the player widget. Never suppress its interruption hooks
    local result
    if method then
        result = m:GiveBreachAndClearCommand(
            a,
            method,
            t.side,
            hit,
            class,
            nil,
            false,
            false,
            false,
            false,
            0,
            true
        )
    else
        result = m:GiveOpenDoorCommand(a, t.side, hit)
    end
    if result == false then
        t.purpose, t.door, t.members, t.clear = "explore", nil, nil, nil
        return "door rejected"
    end
    return "door requested"
end

local function passage(a, from, to, radius, now)
    if not from or not to or not a:IsValid() or not opened(a) then return false end
    local mid = a:GetDoorMidLocation()
    local start = { X = from.x, Y = from.y, Z = from.z }
    local finish = { X = to.x, Y = to.y, Z = to.z }
    if
        Access.distance(start, mid) > Crew.near
        or Access.distance(finish, mid) > Crew.near
        or not crosses(a, start, finish, mid, radius)
    then
        return false
    end
    if HFWork and from.cell ~= to.cell then
        HFWork("passage " .. now .. " " .. from.cell .. " " .. to.cell)
    end
    return true
end

local function linked(a, activity)
    local matched = false
    a.CurrentStackUpActivities:ForEach(function(_, ref)
        if helpers.same(ref:get(), activity) then matched = true end
    end)
    if matched then return true end
    local stack = activity.OccupiedStackUpActor
    return stack and stack:IsValid() and helpers.same(stack.LinkedDoor, a)
end

local function clearing(t, member, now)
    local c, p, a = member.controller, member.pawn, t.door
    local activity = c.CurrentActivity
    if member.complete then
        return helpers.same(activity, member.activity) or helpers.fallingIn(activity, c, p)
    end
    if not helpers.same(activity, c.BreachAndClearActivity) then
        if helpers.same(activity, c:GetFallinActivity()) then
            return not member.activity and helpers.fallingIn(activity, c, p)
        end
        local interaction = t.clear == 3 and c.KickDoorActivity
            or t.clear == 5 and c.RamDoorActivity
            or t.clear == 6 and c.C2DoorActivity
        return (
            helpers.same(activity, interaction) or helpers.same(activity, c:GetToggleDoorActivity())
        )
            and helpers.ownsActivity(activity, c, p)
            and helpers.same(activity.Door, a)
    end
    if
        not activity:IsA("/Script/ReadyOrNot.TeamBreachAndClearActivity")
        or activity:HasAnyFlags(helpers.templates)
        or not helpers.ownsActivity(activity, c, p)
        or member.activity and not helpers.same(member.activity, activity)
    then
        return false
    end
    local status = activity:GetActivityStatus()
    if status == 4 then
        if
            not member.activity
            or activity:IsActivityComplete() ~= true
            or activity:IsFinishedClearing() ~= true
        then
            return false
        end
        member.complete, t.since = true, now
    elseif
        status ~= 2
        or activity:IsActivityPaused() ~= false
        or activity:IsActivityComplete() ~= false
        or not linked(a, activity)
    then
        return false
    elseif not member.activity then
        member.activity, t.started, t.since = activity, true, now
        telemetry.route(t, "door activity observed", now, methods[t.clear]) --@debug
    end
    local point = Access.position(p)
    local last = member.last
    if not point then return false end
    Access:visit(member.id, point, now, false)
    if
        last
        and now - member.at <= 2
        and not member.crossed
        and passage(a, last, point, t.watched.radius, now)
    then
        member.crossed, t.crossed, t.watched.crossed = true, true, true
        member.best = nil
        telemetry.route(t, "door crossing observed", now, methods[t.clear]) --@debug
    end
    member.last, member.at = point, now
    -- Pacing near the threshold must not extend the observation indefinitely
    local distance = math.sqrt((point.x - t.destination.X) ^ 2 + (point.y - t.destination.Y) ^ 2)
    local progress = member.crossed and distance or -distance
    if not member.best or progress >= member.best + t.watched.radius then
        member.best, t.since = progress, now
    end
    return true
end

local function observe(t, seen, now)
    local a, m = t.door, t.manager
    if
        not valid(a, t.pawn)
        or not life.enabled
        or orders.inMenu(t.side)
        or reserved(t, a)
        or not life.channel.adaptive
        or not life.channel.connected
        or not orders.orderHooks
        or orders.callbackFault
        or Crew.busy(m, t.side, t.clear)
    then
        return "door interrupted"
    end
    local complete = true
    for _, member in ipairs(t.members) do
        local entry = seen[member.id]
        local c, p = member.controller, member.pawn
        if
            not entry
            or not helpers.same(entry.controller, c)
            or not helpers.same(entry.pawn, p)
            or c:GetTeam() ~= t.side
            or entry.stage ~= "calm"
            or not entry.eligible
            or not helpers.possesses(c, p)
            or p:IsPlayerControlled() ~= false
            or entry.npc.condition
                and (entry.npc.condition.unavailable or entry.npc.condition.injured)
        then
            return "door interrupted"
        end
        if t.clear then
            if not clearing(t, member, now) then return "door interrupted" end
            complete = complete and member.complete
        else
            local activity = c.CurrentActivity
            if
                helpers.same(activity, c:GetToggleDoorActivity())
                and helpers.same(activity.Door, a)
                and helpers.ownsActivity(activity, c, p)
            then
                if not t.operator then
                    t.operator, t.toggle = member.id, activity
                    telemetry.route(t, "door activity observed", now, "ordinary door") --@debug
                end
            elseif not helpers.same(activity, c:GetFallinActivity()) then
                return "door interrupted"
            end
        end
    end
    if not t.opened and opened(a) then
        t.opened = true
        if t.clear ~= 2 then HFWork("recheck " .. now .. " " .. t.leg) end
        if not t.clear then
            t.watched.retry, t.watched.attempts = nil, 0
            return "door open observed"
        end
        telemetry.route(t, "door open observed", now, methods[t.clear]) --@debug
    end
    if t.clear and complete then
        t.completed = true
        return "native action completed"
    end
    if
        t.operator
        and (
            not helpers.same(seen[t.operator].controller.CurrentActivity, t.toggle)
            or t.toggle:IsActivityComplete()
        )
    then
        return "door ended closed"
    end
    local amount = a.OpenCloseAmount
    if
        helpers.finite(amount)
        and (not helpers.finite(t.amount) or math.abs(amount) > math.abs(t.amount) + 0.01)
    then
        t.amount = amount
        if t.operator or t.started then t.since = now end
    elseif now - t.since >= 15 then
        return (t.operator or t.started) and "door stalled" or "door unconfirmed"
    end
end

local function doorChanged(pawn, center, now)
    if not HFWork or not center then return end
    local radius = helpers.attempt(Access.dimensions, pawn)
    if radius then reportDoor(now, center.x, center.y, center.z, radius) end
end

local function remember(door, pawn, now)
    if not valid(door, pawn) then return end
    local r = Access.dimensions(pawn)
    local mid = door:GetDoorMidLocation()
    if r and Access.position(door, mid) then
        watch({ actor = door, hit = { X = mid.X, Y = mid.Y, Z = mid.Z } }, r, now)
    end
end

local function sample(npc, pawn, path, now)
    local p = Access.position(pawn)
    local door = path.PendingDoor
    local pending = door and door:IsValid()
    if not p then
        npc.passage = nil
        return pending
    end
    if HFWork then Access:visit(npc.id, p, now, pending) end
    local previous = npc.passage
    if pending then
        local key = door:GetAddress()
        if not previous or previous.key ~= key then
            npc.passage = { key = key, actor = door, from = p, center = Access.position(door) }
            helpers.attempt(remember, door, pawn, now)
            doorChanged(pawn, npc.passage.center, now)
            telemetry.navigation(npc, "door wait") --@debug
        end
        npc.passage.at = now
    elseif previous then
        -- PendingDoor can clear before crossing
        local a, b = previous.from, previous.center
        if
            not b
            or now - previous.at > 3
            or math.abs(a.z - p.z) > 90
            or (a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 > 350 ^ 2
            or (p.x - b.x) ^ 2 + (p.y - b.y) ^ 2 > 350 ^ 2
        then
            npc.passage = nil
        elseif
            helpers.attempt(
                passage,
                previous.actor,
                a,
                p,
                helpers.attempt(Access.dimensions, pawn),
                now
            )
        then
            npc.passage = nil
            doorChanged(pawn, b, now)
            --@debug
            telemetry.navigation(
                npc,
                "door crossing observed",
                ",\"from\":\"" .. a.cell .. "\",\"to\":\"" .. p.cell .. "\""
            )
            --@end
        end
    end
    return pending, p
end

return { ahead = ahead, request = request, observe = observe, changes = changes, sample = sample }
