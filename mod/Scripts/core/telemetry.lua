local life = require("core/session")
local helpers = require("core/helpers") --@debug
local metrics = {
    --@debug
    applied = 0,
    attempts = 0,
    --@end
    reported = {},
}

local function autonomy(reason, once, details)
    if once then
        if metrics.reported[reason] then return end
        metrics.reported[reason] = true
        print("[Human Factor] SWAT " .. reason .. (details or "") .. "\n")
        return
    end
    local now = os.time()
    if reason ~= metrics.idle then
        metrics.idle, metrics.since = reason, now
    end
    if not reason or now - metrics.since < 3 or now < (metrics.nextLog or 0) then return end
    local status = (now - metrics.since >= 30 and "still waiting / " or "idle / ") .. reason
    if status == metrics.status then return end
    metrics.status, metrics.nextLog = status, now + 10
    print("[Human Factor] SWAT " .. status .. "\n")
end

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
    --[[@native
    if not life.gameSeconds or (not metrics.ready and event ~= "snapshot") then
        return life.sequence
    end
    --]]
    --@debug
    local line = string.format(
        "{\"utc\":\"%s\",\"session\":\"%s\",\"seq\":%d,\"event\":\"%s\"%s%s}",
        os.date("!%Y-%m-%dT%H:%M:%SZ"),
        life.session,
        life.sequence,
        event,
        fields or "",
        life.gameSeconds and string.format(",\"gameSeconds\":%.4f", life.gameSeconds) or ""
    )
    --@end
    --[[@production
    local line = string.format(
        '{"session":"%s","seq":%d,"event":"%s"%s,"gameSeconds":%.4f}',
        life.session, life.sequence, event, fields or "", life.gameSeconds
    )
    --]]
    --@reference
    if metrics.ready and helpers.attempt(append, line) then return life.sequence end
    if metrics.ready then
        helpers.attempt(metrics.ready.close, metrics.ready)
        metrics.ready = nil
    end
    print("[HumanFactor] " .. line .. "\n")
    --@end
    --[[@native
    local ok, accepted = pcall(HFSubmit, line)
    metrics.ready = ok and accepted == true
    if not metrics.ready then life.channel.adaptive = false end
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
    if ok and (name == "expression" or name == "recovery") then return end
    local key = (ok and "missing " or "failed ") .. name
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
local function endTrial(npc, result)
    npc.reduced, npc.manual, npc.trialSeq, npc.restoreTrial = nil, nil, nil, nil
    emit("manualEnd", ",\"id\":" .. npc.id .. ",\"result\":" .. helpers.quote(result))
end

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

local function route(trip, state, now, action)
    if not HFHealth then return end
    local function coords(v)
        return v and string.format("[%.1f,%.1f,%.1f]", v.X, v.Y, v.Z) or "null"
    end
    local name = helpers.attempt(function()
        if trip.activity:IsValid() then return trip.activity:GetClass():GetFName():ToString() end
    end)
    trip.episode = trip.episode or life.sequence + 1
    emit(
        "navigation",
        ",\"id\":"
            .. trip.id
            .. ",\"episode\":"
            .. trip.episode
            .. ",\"state\":"
            .. helpers.quote(state)
            .. ",\"responsibility\":"
            .. helpers.quote(trip.purpose)
            .. ",\"activity\":"
            .. helpers.quote(name or "unknown")
            .. ",\"side\":"
            .. helpers.number(trip.side)
            .. ",\"playerDistanceCm\":"
            .. helpers.number(trip.playerDistance)
            .. ",\"revisit\":"
            .. tostring(trip.revisit == true)
            .. ",\"operator\":"
            .. helpers.number(trip.operator)
            .. ",\"commandFrame\":"
            .. helpers.number(trip.command and trip.intent.frame)
            .. ",\"orderSeq\":"
            .. helpers.number(trip.order)
            .. ",\"command\":"
            .. helpers.number(trip.command)
            .. ",\"action\":"
            .. helpers.quote(action or "")
            .. ",\"origin\":"
            .. coords(trip.origin)
            .. ",\"destination\":"
            .. coords(trip.destination)
            .. ",\"waypoint\":"
            .. coords(trip.goal)
            .. ",\"segment\":"
            .. coords(trip.segment)
            .. ",\"stallSeconds\":"
            .. helpers.number(state == "stall" and now - (trip.stall or trip.since) or nil)
            .. ",\"segmentGainCm\":"
            .. helpers.number(trip.segmentGain)
            .. ",\"displacementCm\":"
            .. helpers.number(trip.displacement)
            .. ",\"gainCm\":"
            .. helpers.number(trip.gain)
    )
end

local function followActivity(entry, now, access)
    local distance = access.distance
    local watch = entry.npc.finishWatch
    entry.npc.finishWatch = nil
    local controller, activity, pawn = entry.controller, watch.activity, watch.pawn
    if
        not now
        or life.orders.intents[watch.side] ~= watch.intent
        or not helpers.same(controller, watch.controller)
        or not helpers.same(controller.Pawn, pawn)
        or not helpers.same(entry.pawn, pawn)
        or not activity:IsValid()
        or not helpers.ownsActivity(activity, controller, pawn)
        or now - (watch.followed or watch.last) > 1.5
    then
        return
    end
    if activity:IsActivityComplete() == true then
        local position = pawn:K2_GetActorLocation()
        local goal, radius = watch.destination, activity.MoveAcceptanceRadius
        if not helpers.finite(radius) or radius < 0 then return end
        local height = math.abs(position.Z - goal.Z)
        if
            (position.X - goal.X) ^ 2 + (position.Y - goal.Y) ^ 2 <= radius * radius
            and height <= pawn.CapsuleComponent:GetScaledCapsuleHalfHeight() + radius
            and activity:HasReachedLocation(radius) == true
        then
            watch.displacement = distance(position, watch.origin)
            watch.gain = distance(watch.origin, goal) - distance(position, goal)
            route(watch, "activity complete", now)
        end
    elseif
        helpers.same(controller.CurrentActivity, activity)
        and activity:IsActivityPaused() == false
    then
        local goal = access.destination(controller)
        if goal and distance(goal, watch.destination) <= 15 then
            watch.followed, entry.npc.finishWatch = now, watch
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
    metrics.squadMs = mean
    orders.workCount = nil
    return fields .. ",\"meanSquadMs\":" .. helpers.number(mean)
end

local coverageKeys = {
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
    local fields, counts = {}, {}
    for value in values:gmatch("%d+") do
        local key = coverageKeys[#fields + 1]
        if not key then return end
        counts[key] = tonumber(value)
        fields[#fields + 1] = ",\"" .. key .. "\":" .. value
    end
    if #fields ~= #coverageKeys then return end
    life.orders.lastCoverage = values
    life.orders.coverage, life.orders.coverageAt = counts, now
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
    autonomy = autonomy,
    endTrial = endTrial, --@debug
    --@debug
    navigation = navigation,
    classes = classes,
    perception = perception,
    route = route,
    coverage = coverage,
    workTime = workTime,
    workTiming = workTiming,
    followActivity = followActivity,
    --@end
    emit = emit,
    interventionResult = interventionResult,
    readField = readField,
    metrics = metrics,
}
