local life = require("core/session")
local helpers = require("core/helpers")
local Access = require("swat/access")
local telemetry = require("core/telemetry") --@debug
local orders = life.orders

local function valid(actor, pawn)
    return actor:IsValid()
        and actor:IsA("/Script/ReadyOrNot.Door")
        and not actor:HasAnyFlags(helpers.templates)
        and helpers.same(actor:GetWorld(), pawn:GetWorld())
end

local function changes(now)
    local watched = orders.doors
    if not watched or not now then return end
    for _ = 1, math.min(2, #watched) do
        local item = table.remove(watched, 1)
        local actor = item.actor
        local ok, amount, locked = pcall(function()
            if actor:IsValid() then return actor.OpenCloseAmount, actor:IsLocked() end
        end)
        if ok and helpers.finite(amount) then
            if amount ~= item.amount or locked ~= item.locked then
                item.amount, item.locked = amount, locked
                local p = item.hit
                HFWork(
                    string.format(
                        "door %s %.17g %.17g %.17g %.17g",
                        now,
                        p.X,
                        p.Y,
                        p.Z,
                        item.radius
                    )
                )
            end
            watched[#watched + 1] = item
        end
    end
end

local function request(t, door, now, live)
    local a, p, m = door.actor, t.pawn, t.manager
    if not valid(a, p) or orders.mode ~= "autonomous" or not door.hit then
        return "door unavailable"
    end
    local watched = orders.doors or {}
    orders.doors = watched
    for i, item in ipairs(watched) do
        if helpers.same(a, item.actor) then
            table.remove(watched, i)
            break
        end
    end
    if #watched >= 64 then table.remove(watched, 1) end
    local r, h = Access.dimensions(p)
    if not r then return "door unavailable" end
    watched[#watched + 1] = {
        actor = a,
        hit = door.hit,
        center = Access.position(a),
        radius = r,
        amount = a.OpenCloseAmount,
        locked = a:IsLocked(),
    }
    local key = a:GetAddress()
    local retry = orders.doorRetry or {}
    for id, untilTime in pairs(retry) do
        if untilTime <= now then retry[id] = nil end
    end
    if retry[key] then return "door deferred" end
    for _, other in pairs(orders.trips) do
        if other.door and helpers.same(a, other.door) then return "door reserved" end
    end
    if
        a:IsOpen()
        or a:IsClosed() ~= true
        or a:IsAnyInteractionPlaying() ~= false
        or a:IsAnyAIOpening() ~= false
        or a:IsAnyAIClosing() ~= false
    then
        return "door busy"
    end
    if a:IsLocked() ~= false then return "door locked" end
    if
        a:IsJammed() ~= false
        or a.bJamInProgress ~= false
        or a:IsTrapLive() ~= false
        or a:IsElectronicDoor() ~= false
        or a.bOneWay ~= false
        or a.bNoAutomaticClearing ~= false
        or a:IsDoorBroken() ~= false
        or a:CanOpenDoor(p) ~= true
    then
        return "door restricted"
    end
    if
        not m:IsA("/Script/ReadyOrNot.SWATManager")
        or m:HasAnyFlags(helpers.templates)
        or not Access.signature(
            "SWATManager:GiveOpenDoorCommand",
            "Target:Actor TeamType:ETeamType CommandLocation:Vector"
        )
        or not p:IsA("/Script/ReadyOrNot.SWATCharacter")
    then
        return "door interface unavailable"
    end
    local hit, origin = door.hit, p:K2_GetActorLocation()
    if
        not (
            (hit.X - origin.X) ^ 2 + (hit.Y - origin.Y) ^ 2 <= (8 * r) ^ 2
            and math.abs(hit.Z - origin.Z) <= h
        )
    then
        return "door out of reach"
    end
    for _, member in pairs(life.previous) do
        if
            member.npc.officerKind == "squad"
            and member.controller:GetTeam() == t.side
            and (
                not live(member, m, t.side)
                or member.controller:GetMoveStatus() ~= 0
                or member.npc.condition and member.npc.condition.injured
            )
        then
            return "door team occupied"
        end
    end
    if orders.trips[t.side] ~= t then return "door interrupted" end
    orders.doorRetry, retry[key] = retry, now + 20
    t.purpose, t.door, t.since, t.episode, t.amount = "door", a, now, nil, a.OpenCloseAmount
    t.origin, t.destination =
        { X = origin.X, Y = origin.Y, Z = origin.Z }, { X = hit.X, Y = hit.Y, Z = hit.Z }
    telemetry.route(t,"door command attempted",now,"ordinary door") --@debug
    -- The squad manager positions and animates the officers
    m:GiveOpenDoorCommand(a, t.side, t.destination)
    return "door requested"
end

local function observe(t, seen, now)
    local a, m = t.door, t.manager
    if
        not valid(a, t.pawn)
        or t.controller:GetTeam() ~= t.side
        or orders.inMenu(t.side)
        or not life.channel.adaptive
        or not life.channel.connected
        or orders.mode ~= "autonomous"
        or #m.QueuedSwatCommandMap ~= 0
        or #m.ClearingQueue ~= 0
        or m:IsSWATTeamHoldingPosition(t.side) ~= false
    then
        return "door interrupted"
    end
    for id, entry in pairs(seen) do
        if entry.npc.officerKind == "squad" and entry.controller:GetTeam() == t.side then
            local c, p = entry.controller, entry.pawn
            local activity = c.CurrentActivity
            if
                entry.stage ~= "calm"
                or not entry.eligible
                or not helpers.possesses(c, p)
                or p:IsPlayerControlled() ~= false
                or entry.npc.condition
                    and (entry.npc.condition.unavailable or entry.npc.condition.injured)
            then
                return "door interrupted"
            end
            if
                helpers.same(activity, c:GetToggleDoorActivity())
                and helpers.same(activity.Door, a)
                and helpers.ownsActivity(activity, c, p)
            then
                if not t.operator then
                    t.operator, t.toggle = id, activity
                    telemetry.route(t,"door activity observed",now,"ordinary door") --@debug
                end
            elseif not helpers.same(activity, c:GetFallinActivity()) then
                return "door interrupted"
            end
        end
    end
    if a:IsOpen() == true and a:IsClosed() == false then
        orders.doorRetry[a:GetAddress()] = nil
        HFWork("recheck " .. now .. " " .. t.leg)
        return "door open observed"
    end
    if
        t.operator
        and (
            not seen[t.operator]
            or not helpers.same(seen[t.operator].controller.CurrentActivity, t.toggle)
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
        t.amount, t.since = amount, now
    elseif now - t.since >= 15 then
        return t.operator and "door stalled" or "door unconfirmed"
    end
end

local function doorChanged(pawn, center, now)
    if not HFWork or not center or orders.mode ~= "autonomous" then return end
    local radius = helpers.attempt(Access.dimensions, pawn)
    if radius then
        HFWork(
            string.format(
                "door %s %.17g %.17g %.17g %.17g",
                now,
                center.x,
                center.y,
                center.z,
                radius
            )
        )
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
        if not previous or previous.key ~= door:GetAddress() then
            npc.passage = { key = door:GetAddress(), from = p, center = Access.position(door) }
            doorChanged(pawn, npc.passage.center, now)
            telemetry.navigation(npc,"door wait") --@debug
        end
        npc.passage.at = now
    elseif previous then
        -- Clearing PendingDoor doesn't prove the officer crossed
        local a, b = previous.from, previous.center
        if
            not b
            or now - previous.at > 3
            or math.abs(a.z - p.z) > 90
            or (a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 > 350 ^ 2
            or (p.x - b.x) ^ 2 + (p.y - b.y) ^ 2 > 350 ^ 2
        then
            npc.passage = nil
        elseif (a.x - b.x) * (p.x - b.x) + (a.y - b.y) * (p.y - b.y) < 0 and a.cell ~= p.cell then
            npc.passage = nil
            if HFWork then HFWork("passage " .. now .. " " .. a.cell .. " " .. p.cell) end
            doorChanged(pawn, b, now)
            telemetry.navigation(npc,"passed door vicinity",',"from":"'..a.cell..'","to":"'..p.cell..'"') --@debug
        end
    end
    return pending, p
end

return { request = request, observe = observe, changes = changes, sample = sample }
