local life = require("core/session")
local helpers = require("core/helpers")
local metrics = {
    applied = 0, attempts = 0, --@debug
    reported = {},
}

--@reference
metrics.ready = io and helpers.attempt(io.open, "human-factor.jsonl", "a")

local function append(line)
    return metrics.ready:write(line, "\n") and metrics.ready:flush()
end
--@end
--[[@native
metrics.ready = true
--]]
local function emit(event, fields)
    life.sequence = life.sequence + 1
    if life.gameSeconds then
        fields = (fields or "") .. string.format(",\"gameSeconds\":%.4f", life.gameSeconds)
    end
    local line = string.format(
        "{\"utc\":\"%s\",\"session\":\"%s\",\"seq\":%d,\"event\":\"%s\"%s}",
        os.date("!%Y-%m-%dT%H:%M:%SZ"),
        life.session,
        life.sequence,
        event,
        fields or ""
    )
    --@reference
    if metrics.ready and helpers.attempt(append, line) then return life.sequence end
    if metrics.ready then
        helpers.attempt(metrics.ready.close, metrics.ready)
        metrics.ready = nil
    end
    print("[HumanFactor] " .. line .. "\n")
    --@end
    --[[@native
    if life.gameSeconds and (metrics.ready or event == "snapshot") then
        metrics.ready = HFSubmit(line)
        if not metrics.ready then life.channel.adaptive = false end
    end
    --]]
    return life.sequence
end

local function interventionResult(npc, action, ok, before, after, confirmed)
    metrics.attempts = metrics.attempts + 1 --@debug
    if action ~= "face" and (confirmed or after == nil or before ~= after) then
        npc.influenced, npc.cleanSince = true, nil
        if not confirmed or action == "morale" or action:find("stress", 1, true) then
            npc.lasting = true
        end
    end
    --@debug
    local text = action .. "   " .. helpers.display(before) .. " -> " .. helpers.display(after)
    if action == "face" then
        text = "face   " .. (helpers.faces[after] or (after == 0 and "neutral" or "-"))
    end
    if confirmed then
        metrics.applied = metrics.applied + 1
        npc.applied, npc.failed = text, nil
    else
        npc.failed = action .. (ok and " unconfirmed" or " call failed")
    end
    --@end
end

local function readField(name, fn, ...)
    local ok, value = pcall(fn, ...)
    if ok and value ~= nil then return value end
    local key = (ok and "missing " or "failed ") .. name
    if ok and (name == "expression" or name == "recovery") then return end
    if life.display.overlayOn then life.display.issue = life.display.issue or key end --@debug
    if not metrics.reported[key] then
        metrics.reported[key] = true
        if metrics.ready and life.session and not ok then
            emit("runtimeError", ",\"operation\":\"" .. name:gsub("[^%w ]", "") .. "\"")
        end
        local reason = ok and "unavailable" or tostring(value):match("[^\r\n]+")
        print(string.format("[Human Factor] %s: %s\n", name, (reason or "read failed"):sub(1, 240)))
    end
    return nil
end

--@debug
local function classes(controller, pawn)
    local function name(object)
        return helpers.attempt(function() return object:GetClass():GetFName():ToString() end)
            or "unavailable"
    end
    return ",\"controllerClass\":"
        .. helpers.quote(name(controller))
        .. ",\"pawnClass\":"
        .. helpers.quote(name(pawn))
end

local function navigation(npc, state, details)
    if HFHealth then
        emit(
            "navigation",
            ",\"id\":" .. npc.id .. ",\"state\":\"" .. state .. "\"" .. (details or "")
        )
    end
end

local function route(t, state, now, action)
    if not HFHealth then return end
    local function coords(v)
        return v and string.format("[%.1f,%.1f,%.1f]", v.X, v.Y, v.Z) or "null"
    end
    local name = helpers.attempt(function()
        if t.activity:IsValid() then return t.activity:GetClass():GetFName():ToString() end
    end)
    t.episode = t.episode or life.sequence + 1
    emit(
        "navigation",
        ",\"id\":"
            .. t.id
            .. ",\"episode\":"
            .. t.episode
            .. ",\"state\":"
            .. helpers.quote(state)
            .. ",\"responsibility\":"
            .. helpers.quote(t.purpose)
            .. ",\"activity\":"
            .. helpers.quote(name or "unknown")
            .. ",\"side\":"
            .. helpers.number(t.side)
            .. ",\"playerDistanceCm\":"
            .. helpers.number(t.playerDistance)
            .. ",\"revisit\":"
            .. tostring(t.revisit == true)
            .. ",\"operator\":"
            .. helpers.number(t.operator)
            .. ",\"commandFrame\":"
            .. helpers.number(t.command and t.intent.frame)
            .. ",\"orderSeq\":"
            .. helpers.number(t.order)
            .. ",\"command\":"
            .. helpers.number(t.command)
            .. ",\"action\":"
            .. helpers.quote(action or "")
            .. ",\"origin\":"
            .. coords(t.origin)
            .. ",\"destination\":"
            .. coords(t.destination)
            .. ",\"waypoint\":"
            .. coords(t.goal)
            .. ",\"segment\":"
            .. coords(t.segment)
            .. ",\"stallSeconds\":"
            .. helpers.number(state == "stall" and now - (t.stall or t.since) or nil)
            .. ",\"segmentGainCm\":"
            .. helpers.number(t.segmentGain)
            .. ",\"displacementCm\":"
            .. helpers.number(t.displacement)
            .. ",\"gainCm\":"
            .. helpers.number(t.gain)
    )
end

local function followActivity(entry, now, access)
    local distance = access.distance
    local t = entry.npc.finishWatch
    entry.npc.finishWatch = nil
    local c, a, pawn = entry.controller, t.activity, t.pawn
    if
        not now
        or life.orders.intents[t.side] ~= t.intent
        or not helpers.same(c, t.controller)
        or not helpers.same(c.Pawn, pawn)
        or not helpers.same(entry.pawn, pawn)
        or not a:IsValid()
        or not helpers.ownsActivity(a, c, pawn)
        or now - (t.followed or t.last) > 1.5
    then
        return
    end
    if a:IsActivityComplete() == true then
        local p, goal, r = pawn:K2_GetActorLocation(), t.destination, a.MoveAcceptanceRadius
        if
            helpers.finite(r)
            and r >= 0
            and (p.X - goal.X) ^ 2 + (p.Y - goal.Y) ^ 2 <= r * r
            and math.abs(p.Z - goal.Z) <= pawn.CapsuleComponent:GetScaledCapsuleHalfHeight() + r
            and a:HasReachedLocation(r) == true
        then
            t.displacement = distance(p, t.origin)
            t.gain = distance(t.origin, goal) - distance(p, goal)
            route(t, "activity complete", now)
        end
    elseif helpers.same(c.CurrentActivity, a) and a:IsActivityPaused() == false then
        local goal = access.destination(c)
        if goal and distance(goal, t.destination) <= 15 then
            t.followed, entry.npc.finishWatch = now, t
        end
    end
end

local function workTime(started)
    local orders = life.orders
    orders.workMs = (orders.workCount and orders.workMs or 0) + (os.clock() - started) * 1000
    orders.workCount = (orders.workCount or 0) + 1
end

local function workTiming(fields)
    local orders = life.orders
    if not orders.workCount then return fields end
    local mean = orders.workMs / orders.workCount
    orders.workCount = nil
    return fields .. ",\"meanSquadMs\":" .. helpers.number(mean)
end

local function coverage(t, now, leg, measured)
    if t.checkVisit and (measured or leg ~= "sampling") then
        emit(
            "spatialVisit",
            ",\"episode\":" .. t.checkVisit .. ",\"added\":" .. tostring(measured == true)
        )
        t.checkVisit = nil
    end
    if leg and now < (life.orders.nextCoverage or 0) then return end
    life.orders.nextCoverage = now + 2
    local values = HFWork("coverage " .. now)
    if values == life.orders.lastCoverage or values == "" then return end
    life.orders.lastCoverage = values
    local fields = {}
    local keys = {
        "regions",
        "partial",
        "explored",
        "gaps",
        "visited",
        "frontiers",
        "blocked",
        "connections",
        "unroofed",
        "measured",
        "connectors",
        "slopeDirections",
        "exterior",
        "uncertain",
        "transitions",
        "buildings",
        "surveyedBuildings",
        "conflictDirections",
        "disagreements",
        "reconciled",
        "reopened",
        "retryDue",
        "capacityReached",
        "knownInteriorComplete",
    }
    for value in values:gmatch("%d+") do
        fields[#fields + 1] = ",\"" .. keys[#fields + 1] .. "\":" .. value
    end
    emit("spatialCoverage", table.concat(fields))
end

local function perception(npc, controller, pawn, result)
    if not npc then return end
    local reason = result.error and result.error:sub(1, 300)
    local status = result.status
    npc.perception, npc.sightError = status, reason
    if reason then
        life.display.issue = life.display.issue or ("Sight #" .. npc.id .. " " .. result.operation)
    end
    local state = (status == "empty" and "available" or status) .. (reason or "")
    if npc.sightReport == state then return end
    npc.sightReport = state
    emit(
        reason and "runtimeError" or "perceptionStatus",
        ",\"id\":"
            .. npc.id
            .. ",\"role\":"
            .. helpers.quote(npc.role)
            .. (npc.officerKind and ",\"officerKind\":" .. helpers.quote(npc.officerKind) or "")
            .. classes(controller, pawn)
            .. ",\"operation\":"
            .. helpers.quote(result.operation)
            .. ",\"sight\":"
            .. helpers.quote(status)
            .. (reason and ",\"exception\":" .. helpers.quote(reason) or "")
    )
end
--@end

return {
    navigation = navigation, classes = classes, perception = perception, route = route, coverage = coverage, workTime = workTime, workTiming = workTiming, followActivity = followActivity, --@debug
    emit = emit,
    interventionResult = interventionResult,
    readField = readField,
    metrics = metrics,
}
