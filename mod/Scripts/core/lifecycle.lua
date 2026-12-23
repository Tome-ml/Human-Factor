local life = require("core/session")
local channel = life.channel
local displayState = life.display --@debug
local orders = life.orders
local UEHelpers = require("UEHelpers")
local Crew = require("swat/crew")
local helpers = require("core/helpers")
local telemetry = require("core/telemetry")
--@debug
local notifications = require("ui/notifications")
local inspector = require("ui/inspector")
local inspectorMorale = require("ui/morale")
--@end
local sampleActors = require("npc/sampling")
local expressionOps = require("npc/expressions")
local relief = require("npc/recovery")
local perceptionOps = require("npc/perception")
local observer = require("npc/observation")
local formation = require("swat/spacing")
local restoration = require("npc/restoration")
local interventions = require("npc/interventions")
local motion = require("npc/movement")
local coordination = require("swat/coordination")
local navigation = require("swat/navigation")
local approach = require("swat/approach")
local metrics = telemetry.metrics
local bridge = require("core/bridge")

local nextTick, pollMs, pollCount = 0, 0, 0
local classes = {
    suspect = "SuspectController",
    civilian = "BP_CivilianController_C",
    swat = "BP_SWAT_GOAP_Controller_C",
}

-- Squad members and trailers share the same controller Blueprint
local function officerRoster(manager, address, player)
    local members = {}
    if
        not manager
        or manager:HasAnyFlags(helpers.templates)
        or not helpers.inWorld(manager, address)
    then
        return members
    end
    local function collect(list, kind)
        list:ForEach(function(_, ref)
            local pawn = ref:get()
            if helpers.inWorld(pawn, address) and not pawn:HasAnyFlags(helpers.templates) then
                members[pawn:GetAddress()] = kind
            end
        end)
    end
    local leader = manager.SquadLeader
    if player and (not leader or not leader:IsValid() or helpers.same(leader, player)) then
        collect(manager.SwatAI, "squad")
    end
    collect(manager.SwatTrailers, "trailer")
    return members
end

local suspended
local function leave(reason, temporary)
    for _, entry in pairs(life.previous) do helpers.attempt(inspectorMorale.finish, entry, reason) end --@debug
    channel.adaptive, channel.connected, channel.incoming = false, nil, nil
    channel.tick, channel.reportedSession = nil, nil
    helpers.attempt(coordination.endSweep, reason)
    local released = pcall(motion.releaseAll, true)
    if not released and life.session then
        telemetry.emit("runtimeError", ",\"operation\":\"cleanup\"")
    end
    if temporary and life.session then
        suspended =
            { key = life.current, session = life.session, seconds = life.gameSeconds, ids = {} }
        for id in pairs(life.previous) do
            suspended.ids[#suspended.ids + 1] = id
        end
    else
        if HFHealth and (life.session or suspended) then HFHealth("retired " .. reason) end --@debug
        suspended = nil
    end
    if HFWork and not temporary then HFWork("reset 0") end
    life.resetOrders()
    --@debug
    inspector.detachPanel()
    displayState.census = nil
    --@end
    life.gameSeconds, life.current, life.session = nil, nil, nil
    life.ids, life.previous, life.sightCache, life.archetypes = {}, {}, {}, {}
end

local function unavailable(reason)
    if HFHealth then HFHealth("unavailable " .. reason) end --@debug
    if life.session then leave(reason, true) end
end

local function react(entry, localPawn)
    local npc, controller, pawn = entry.npc, entry.controller, entry.pawn
    local pending, state = npc.pending, npc.shadow
    if not npc.fresh and state and state.decision and state.role == npc.role and localPawn then
        if pending and state.decision >= pending.first and state.decision <= pending.last then
            npc.pendingDecision, npc.response, npc.pending = state.decision, pending, nil
        end
        local response = npc.response
        local transition = false
        if response and response.face and not response.followed and state.tick then
            transition = response.candidate == state.face and state.face ~= response.face
            response.candidate = state.face
        end
        if
            response
            and (
                transition
                or npc.hesitating
                or (
                    (not response.face or npc.recent)
                    and (helpers.elapsed(response) or os.time() - response.time) <= 3
                )
            )
        then
            telemetry.readField(
                "expression",
                expressionOps.express,
                controller,
                pawn,
                npc,
                entry.component,
                entry.morale,
                npc.recent,
                transition
            )
        end
    end
    if localPawn and entry.stable and not npc.fresh and not npc.probe then
        telemetry.readField("recovery", relief.recovery, controller, pawn, npc, entry.stress)
    else
        npc.baseline = nil
    end
end

local function poll(snapshot)
    local world = helpers.attempt(UEHelpers.GetWorld)
    local key, address = helpers.worldKey(world)
    if not world or not key then
        return unavailable(world and world:IsValid() and "game state missing" or "world missing")
    end
    local allowed, mode = helpers.singlePlayer(world)
    if not allowed then return unavailable(mode) end
    local now = telemetry.readField("movement clock", function()
        return UEHelpers.GetKismetSystemLibrary():GetGameTimeInSeconds(world)
    end)
    if not helpers.finite(now) or now < 0 then return unavailable("clock unavailable") end
    if HFHealth then HFHealth("valid") end --@debug
    if suspended then
        if suspended.key == key and now >= suspended.seconds - 0.01 then
            life.current, life.session, life.gameSeconds = key, suspended.session, suspended.seconds
            for _, id in ipairs(suspended.ids) do
                telemetry.emit("lost", ",\"id\":" .. id)
            end
            suspended, snapshot = nil, true
            if HFHealth then HFHealth("resumed " .. life.session) end --@debug
        else
            leave("world replaced")
        end
    end
    if key ~= life.current or now < life.gameSeconds - 0.01 then
        if life.session then leave(key ~= life.current and "new world" or "clock reset") end
        --@reference
        if channel.autoToken and channel.manualShadow ~= channel.autoToken then
            channel.autoToken = nil
            ModRef:SetSharedVariable("HumanFactor.AutoToken", nil)
        end
        --@end
        --[[@native
        HFWork("reset 0")
        orders.mode = HFWork("mode 0")
        --]]
        life.mission = life.mission + 1
        life.current, life.session, life.sequence = key, life.run .. "-" .. life.mission, 0
        metrics.reported = {}
        life.worldName = helpers.quote(world:GetFullName())
        if HFHealth then HFHealth("created " .. life.session .. " " .. world:GetFullName()) end --@debug
        pollMs, pollCount, nextTick = 0, 0, 0
        life.nextId, life.commands = 0, nil
        metrics.applied, metrics.attempts = 0, 0 --@debug
        snapshot = true
    else
        now = math.max(life.gameSeconds, now)
        life.gameSeconds = now
        if snapshot == nil then snapshot = bridge.shadowPoll() end
    end
    life.gameSeconds, life.sightCache, life.archetypes = now, {}, {}
    if snapshot then
        local details = ",\"world\":"
            .. life.worldName
            .. ",\"sessionMode\":"
            .. helpers.quote(mode)
        if HFHealth then details = details .. ',"autonomy":' .. helpers.quote(orders.mode or "unknown") end --@debug
        telemetry.emit("snapshot", details)
    end

    if HFHealth then HFHealth("scan") end --@debug
    life.refreshForecast = false
    local seen, counts = {}, { swat = 0, suspect = 0, civilian = 0 }
    local scanError
    local observers, sources, officers, squad = {}, {}, {}, {}
    local player = helpers.attempt(UEHelpers.GetPlayerController)
    if HFHealth then HFHealth(player and helpers.attempt(helpers.inWorld,player,address) and "controller" or "noController") end --@debug
    local localPawn, leader
    helpers.attempt(function()
        if
            not player
            or not helpers.inWorld(player, address)
            or player:IsLocalPlayerController() ~= true
        then
            return
        end
        local pawn = player.Pawn
        if not helpers.inWorld(pawn, address) or not helpers.same(pawn.Controller, player) then
            return
        end
        leader = pawn
        if pawn:IsDeadOrUnconscious() == false then
            local id = pawn:GetAddress()
            localPawn = pawn
            officers[id], squad[id] = "player", "player"
        end
    end)
    local _, _, manager = coordination.commandState(address)
    local roster = telemetry.readField("officer roster", officerRoster, manager, address, leader)
        or {}
    local function discover(role, class)
        local found, controllers = pcall(FindAllOf, class)
        if not found then scanError = scanError or class .. ": " .. tostring(controllers) end
        for _, controller in ipairs(found and controllers or {}) do
            local ok, captured = pcall(
                observer.character,
                controller,
                address,
                role,
                seen,
                snapshot,
                observers,
                sources,
                roster
            )
            if not ok then
                scanError = scanError or class .. ": " .. tostring(captured)
            elseif captured then
                counts[role] = counts[role] + 1
            end
        end
    end
    for role, class in pairs(classes) do
        discover(role, class)
    end
    discover("swat", "SWATController")
    if life.enabled and not scanError then
        for _, entry in pairs(seen) do
            helpers.attempt(Crew.observe, entry, now, snapshot, sources, telemetry.emit)
        end
    end
    for _, entry in pairs(seen) do
        local npc = entry.npc
        restoration.checkPose(npc, entry.pawn)
        npc.task = nil --@debug
        if
            npc.role == "swat"
            and helpers.attempt(function() return entry.pawn:IsDeadOrUnconscious() == false end)
        then
            local work
            if npc.officerKind == "squad" and life.enabled and not scanError and not snapshot then
                work = telemetry.readField(
                    "teammate activity",
                    formation.teammate,
                    entry.controller,
                    entry.pawn,
                    npc,
                    now
                )
            end
            if not snapshot and npc.work ~= work then
                telemetry.emit(
                    "officerActivity",
                    ",\"id\":" .. npc.id .. ",\"state\":" .. helpers.quote(work or "released")
                )
                npc.work = work
            end
            npc.fresh = false
            local id = entry.pawn:GetAddress()
            officers[id] = true
            if npc.officerKind == "squad" then squad[id] = work or true end
            local checkSight = next(sources)
            if HFHealth then checkSight = checkSight or displayState.inspect == npc.id or npc.sightError end --@debug
            if life.enabled and not scanError and checkSight then
                telemetry.readField(
                    "officer perception",
                    perceptionOps.observeExpressions,
                    entry.controller,
                    npc,
                    sources,
                    officers,
                    address,
                    now,
                    localPawn
                )
            end
        end
        if not npc.checkedResponse and (npc.role ~= "swat" or npc.officerKind == "squad") then
            npc.checkedResponse = telemetry.readField(
                "recover response",
                interventions.recoverResponse,
                entry.controller,
                entry.pawn,
                npc
            )
        end
        if npc.officerKind == "squad" and not npc.checkedLimit then
            npc.checkedLimit = telemetry.readField("recover pace", function()
                local pawn = entry.pawn
                return restoration.restoreLimit(
                    pawn.CharacterMovement,
                    "HumanFactor.Pace." .. helpers.pawnKey(pawn)
                )
            end)
        end
        if npc.role == "civilian" and not npc.checkedCower then
            npc.checkedCower = telemetry.readField(
                "recover cower",
                restoration.restoreLimit,
                entry.pawn,
                "HumanFactor.Cower." .. helpers.pawnKey(entry.pawn),
                true
            )
        end
    end
    if life.enabled and not scanError then
        for id, controller in pairs(observers) do
            local npc = seen[id].npc
            npc.inSight = nil
            if
                not telemetry.readField(
                    "current visual perception",
                    perceptionOps.observeExpressions,
                    controller,
                    npc,
                    sources,
                    officers,
                    address,
                    now,
                    localPawn
                )
            then
                npc.absentSince = nil
            end
            if snapshot then
                npc.noises = nil
            else
                perceptionOps.encounter(npc, seen[id].stage)
            end
            if
                seen[id].stage == "inactive"
                or not localPawn
                or not telemetry.readField(
                    "player noise",
                    perceptionOps.playerNoise,
                    controller,
                    npc,
                    localPawn
                )
            then
                npc.noises = nil
            end
        end
    end
    if life.refreshForecast and bridge.refresh and not scanError and not snapshot then
        bridge.refresh()
    end
    for _, entry in pairs(seen) do
        local npc, controller = entry.npc, entry.controller
        local pawn = entry.pawn
        if npc.shadow and npc.shadow.frameSeq < (npc.requiredSeq or 1) then npc.shadow = nil end
        if
            not life.enabled
            or scanError
            or snapshot
            or npc.protected
            or entry.stage == "inactive"
            or (npc.role == "swat" and npc.officerKind ~= "squad")
            or entry.stage == "surrendered"
            or entry.stage == "unknown"
            or not helpers.inWorld(pawn, address)
        then
            npc.probe = nil
            npc.baseline = nil
            npc.watch = nil
            npc.absentSince = nil
            if scanError then
                npc.shadow, npc.pending, npc.response, npc.cleanSince, npc.runs =
                    nil, nil, nil, nil, nil
                entry.stage, entry.eligible, npc.eligible = "unknown", false, false
            end
            motion.release(npc)
        else
            local yielding
            if npc.role == "swat" then
                if not npc.paceRetired and npc.shadow and squad[pawn:GetAddress()] == "travel" then
                    yielding = telemetry.readField(
                        "teammate spacing",
                        formation.spacing,
                        controller,
                        pawn,
                        squad,
                        npc
                    )
                end
            else
                react(entry, localPawn)
            end
            if
                npc.probe
                or not localPawn
                or not npc.checkedResponse
                or not telemetry.readField(
                    "response timing",
                    interventions.responsiveness,
                    controller,
                    pawn,
                    npc
                )
            then
                interventions.clearResponse(npc)
            end
            if
                not localPawn
                or npc.probe
                or not npc.checkedCower
                or not telemetry.readField(
                    "cower duration",
                    motion.cowerDuration,
                    controller,
                    pawn,
                    npc,
                    now
                )
            then
                restoration.releaseLimit(npc, true)
            end
            if
                not localPawn
                or not npc.checkedLimit
                or not telemetry.readField(
                    "native pace",
                    motion.modulate,
                    controller,
                    pawn,
                    npc,
                    yielding,
                    now
                )
            then
                restoration.releaseLimit(npc, false)
            end
        end
    end
    for id, last in pairs(life.previous) do
        if not seen[id] then
            navigation.release(last.npc)
            helpers.attempt(inspectorMorale.finish, last, scanError and "incomplete scan" or "actor lost") --@debug
            restoration.checkPose(last.npc)
            motion.release(last.npc, not scanError)
            --@debug
            if last.npc.manual then
                telemetry.emit("manualEnd", ",\"id\":" .. id .. ",\"result\":\"actor lost\"")
            end
            last.npc.reduced, last.npc.manual = nil, nil
            --@end
            if scanError then
                observer.interrupted(last.npc)
                last.stage, last.eligible, last.npc.eligible = "unknown", false, false
                last.component, last.morale, last.stress, last.npc.moraleCheck = nil, nil, nil, nil
                seen[id] = last
            else
                life.ids[last.npc.key] = nil
                telemetry.emit("lost", ",\"id\":" .. id)
            end
        end
    end
    if HFHealth then orders.workStart = not snapshot and helpers.attempt(os.clock) end --@debug
    life.previous = seen
    --[[@native
    if not snapshot and not scanError and not orders.sweep then
        coordination.opportunity(seen,address,now,localPawn)
    end
    --]]
    if not snapshot then approach.update(seen, manager, now, localPawn, scanError) end
    if orders.sweep then
        if scanError then
            coordination.endSweep("incomplete scan")
        elseif not snapshot then
            local ok, err = pcall(coordination.administer, seen, address, now, localPawn)
            if not ok then
                telemetry.emit("runtimeError", ",\"operation\":\"admin\"")
                coordination.endSweep("unavailable interface")
                print("[Human Factor] Local tasks: " .. tostring(err) .. "\n")
            end
        end
    end

    for _, entry in pairs(seen) do
        if entry.npc.officerKind == "squad" and not scanError and not snapshot and localPawn then
            navigation.step(entry, manager, now)
        else
            navigation.release(entry.npc)
        end
    end
    if HFHealth and orders.workStart then telemetry.workTime(orders.workStart) end --@debug
    local team, count = coordination.commandState(address, orders.sweep and orders.sweep.manager)
    local state = ",\"activeTeam\":"
        .. helpers.number(team)
        .. ",\"queued\":"
        .. helpers.number(count)
    if snapshot or state ~= life.commands then
        telemetry.emit("commands", state)
        life.commands = state
    end
    if
        channel.connected
        and life.enabled
        and metrics.ready
        and (scanError or os.time() >= nextTick)
    then
        local fields = sampleActors(seen, observers, now, snapshot, scanError)
        if pollCount > 0 then
            fields = fields .. ",\"meanPollMs\":" .. helpers.number(pollMs / pollCount)
            pollMs, pollCount = 0, 0
        end
        if HFHealth then fields = telemetry.workTiming(fields) end --@debug
        telemetry.emit("shadowTick", fields)
        channel.tick = {
            seq = life.sequence,
            session = life.session,
            time = os.time(),
            token = channel.connected,
            started = life.gameSeconds,
        }
        nextTick = os.time() + 2
    end
    if HFHealth then HFHealth(scanError and "scanError" or string.format("scanned %d %d %d", counts.civilian, counts.suspect, counts.swat)) end --@debug
    return counts, scanError
end

local scanWarned = false
--@debug
local startup = "Human Factor — Active"
local initialized, warned, pending = false, false, false
local retryMission
local function inspectActions(entry)
    local controller, pawn = entry.controller, entry.pawn
    if not helpers.possesses(controller, pawn) then return end
    local actions = {}
    local complete = require("npc/archetypes").ownedActions(
        controller,
        pawn,
        function(_, class, data, count)
            actions[#actions + 1] = string.format(
                "{\"class\":%s,\"name\":%s,\"runs\":%s,\"weight\":%s,\"threshold\":%s}",
                helpers.quote(class),
                helpers.quote(data.Name:ToString()),
                helpers.number(count),
                helpers.number(data.Weight),
                helpers.number(data.ScoreThreshold)
            )
        end
    )
    assert(complete, "unbound action")
    telemetry.emit(
        "ownedActions",
        ",\"id\":" .. entry.npc.id .. ",\"actions\":[" .. table.concat(actions, ",") .. "]"
    )
end
--@end

local function sample(snapshot, manual)
    displayState.issue = nil --@debug
    local started = helpers.attempt(os.clock)
    local ok, counts, scanError = pcall(poll, snapshot)
    if started and ok and counts then
        pollMs, pollCount = pollMs + (os.clock() - started) * 1000, pollCount + 1
    end
    displayState.census = ok and not scanError and counts or nil --@debug
    if not ok then scanError = tostring(counts) end
    if scanError and not scanWarned then
        if life.session and metrics.ready then
            telemetry.emit("runtimeError", ",\"operation\":\"scan\"")
        end
        print("[Human Factor] Incomplete NPC scan: " .. scanError .. "\n")
        scanWarned = true
    end
    if not ok then
        if HFHealth then HFHealth("scanError " .. tostring(counts):sub(1,160)) end --@debug
        leave("scan failed", true)
    end
    --@debug
    if not metrics.ready then
        if manual or not warned then notifications.notify("Human Factor — Recording failed") end
        warned = true
    elseif scanError or not counts then
        if manual then notifications.notify("Human Factor — Snapshot incomplete") end
    else
        warned = false
        if not initialized then
            pending = not notifications.notify(startup)
            initialized = true
        elseif pending and next(life.previous) and retryMission ~= life.mission then
            retryMission = life.mission
            pending = not helpers.attempt(notifications.toast, startup)
        end
        if manual then
            for _, entry in pairs(life.previous) do
                if not pcall(inspectActions, entry) then
                    telemetry.emit("actionObservationUnavailable", ",\"id\":" .. entry.npc.id)
                end
            end
            notifications.notify(
                string.format(
                    "Snapshot captured — %d suspects, %d civilians, %d SWAT",
                    counts.suspect,
                    counts.civilian,
                    counts.swat
                )
            )
        end
    end
    --@end
end

return {
    sample = sample,
    classes = classes,
    travel = function() leave("map travel") end,
}
