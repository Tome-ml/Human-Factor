local life = require("core/session")
local navigation = require("swat/navigation")
local helpers = require("core/helpers")
local telemetry = require("core/telemetry")
local eligibility = require("npc/eligibility")
local expressionOps = require("npc/expressions")
local perceptionOps = require("npc/perception")
local archetypeInfo = require("npc/archetypes")
local motion = require("npc/movement")
local inspector = require("ui/morale") --@debug

local function historyKeys(map)
    if map == nil then return nil end
    local keys = {}
    local function add(key)
        keys[#keys + 1] = key:get():ToString()
    end
    -- UE4SS leaves keys wrapped when converting maps to tables
    if type(map) == "table" then
        for key in pairs(map) do
            add(key)
        end
    else
        map:ForEach(add)
        assert(#keys == #map, "incomplete TMap iteration")
    end
    return keys
end

local function recordHistory(npc, kind, keys, fields, continuous, shout)
    if not keys then return end
    -- Gaps make new entries indistinguishable from missed ones
    local known = npc[kind] or {}
    npc[kind] = known
    for _, reason in ipairs(keys) do
        if
            continuous
            and not known[reason]
            and reason ~= helpers.cooperationReason
            and not (shout and reason == "Yell")
        then
            telemetry.emit(
                "moraleHistory",
                fields
                    .. ",\"kind\":\""
                    .. kind
                    .. "\",\"reasonKey\":"
                    .. helpers.quote(reason)
                    .. ",\"eventTime\":null"
            )
            if kind == "damage" and reason == "Yell" then npc.pressure = life.sequence end
        end
        known[reason] = true
    end
end

local function officerKind(controller, pawn, roster)
    if
        not helpers.possesses(controller, pawn)
        or controller:HasAnyFlags(helpers.templates)
        or pawn:HasAnyFlags(helpers.templates)
        or not controller:IsA("/Script/ReadyOrNot.SWATController")
        or not pawn:IsA("/Script/ReadyOrNot.SWATCharacter")
        or pawn:IsPlayerControlled() ~= false
    then
        return
    end
    if pawn:IsA("/Script/ReadyOrNot.TrailerSWATCharacter") then return "trailer" end
    return roster and roster[pawn:GetAddress()] or "other"
end

local function interrupted(npc)
    npc.passage, npc.activity, npc.watch, npc.obstruction, npc.directive = nil, nil, nil, nil, nil
    npc.helpAction, npc.trackingOwner, npc.pendingDecision = nil, nil, nil
    npc.responseReady, npc.hesitating, npc.inSight, npc.absentSince = nil, nil, nil, nil
    npc.exposed, npc.cleanSince, npc.considered, npc.cues, npc.contactSeen = nil, nil, nil, nil, nil
    npc.pending, npc.response, npc.shadow, npc.runs, npc.recent = nil, nil, nil, nil, nil
    npc.probe, npc.baseline, npc.quiet, npc.noises = nil, nil, nil, nil
    npc.stage, npc.oriented, npc.combatSeen, npc.calmSince = nil, nil, nil, nil
    npc.friendly, npc.wasSettled = nil, nil
    npc.paused, npc.finishWatch = nil, nil --@debug
end

local function character(controller, address, role, seen, snapshot, observers, sources, roster)
    if not helpers.inWorld(controller, address) then return end
    local pawn = controller.Pawn
    if not helpers.inWorld(pawn, address) then return end
    local pawnKey = helpers.pawnKey(pawn)
    local npc = life.ids[pawnKey]
    if npc and (seen[npc.id] or npc.role ~= role) then return end
    local usesMorale = role == "civilian" or role == "suspect"
    local component, source, rejected, kind
    if not usesMorale then
        kind = officerKind(controller, pawn, roster)
        if not kind then return end
    else
        local ok
        ok, component, source, rejected = pcall(helpers.moraleComponent, controller, pawn)
        if not ok then
            component, source = nil, "access failed"
        end
        if source == "superseded controller" then return end
    end
    if not npc then
        life.nextId = life.nextId + 1
        npc = { id = life.nextId, role = role, key = pawnKey }
        life.ids[pawnKey] = npc
    end
    local id = npc.id
    npc.refreshForecast = nil
    local last = life.previous[id]
    local replaced = last and not helpers.same(last.controller, controller)
    local reclassified = last and npc.officerKind ~= kind
    if replaced or reclassified then
        navigation.release(npc)
        interrupted(npc)
        npc.nextRoute = nil
        motion.release(npc, true)
        npc.duty, npc.work = nil, nil
        if HFHealth then npc.perception, npc.sightError, npc.sightReport = nil, nil, nil end --@debug
        npc.checkedResponse, npc.checkedLimit, npc.checkedCower = nil, nil, nil
    end
    npc.officerKind = kind
    local continuous = last and not replaced and helpers.same(last.component, component)
    local direct = source == "property"
    local morale, damage, gain
    if component then
        morale = telemetry.readField("GetMorale", function() return component:GetMorale() end)
        if helpers.finite(morale) then
            damage = telemetry.readField("GetMoraleDamageHistory", function()
                return historyKeys(component:GetMoraleDamageHistory())
            end)
            gain = telemetry.readField("GetMoraleGainHistory", function()
                return historyKeys(component:GetMoraleGainHistory())
            end)
            if not damage then
                source = "damage history unavailable"
            elseif not gain then
                source = "gain history unavailable"
            end
        else
            morale, source = nil, "GetMorale failed"
        end
    end
    local stress = telemetry.readField("Stress", function() return pawn.Stress end)
    if not helpers.finite(stress) then stress = nil end
    --@debug
    if npc.reduced and npc.reduced ~= stress then
        telemetry.emit("manualEnd", ",\"id\":" .. id .. ",\"result\":\"native override\"")
        npc.reduced, npc.manual = nil, nil
    end
    --@end
    local combat = telemetry.readField("CombatState", function()
        local value = pawn.CombatState
        assert(type(value) == "number", "expected ECombatState, got " .. type(value))
        return value
    end)
    local state = string.format(
        ",\"id\":%d,\"role\":\"%s\",\"stress\":%s,\"combatState\":%s",
        id,
        role,
        helpers.number(stress),
        helpers.number(combat)
    )
    if usesMorale then state = state .. ",\"morale\":" .. helpers.number(morale) end
    local changed = false
    local refresh = snapshot or not last or replaced or os.time() >= (npc.refreshAsset or 0)
    if refresh then
        local ok, data, label = pcall(archetypeInfo.nativeArchetype, pawn, npc, snapshot)
        if not ok or not data then
            npc.assetPath, npc.assetName, npc.assetSource = nil, nil, nil
            npc.protected = role ~= "swat"
            data, label = nil, nil
        end
        data = data or "null"
        changed = npc.native ~= data
        npc.native, npc.assetLabel = data, label
        npc.refreshAsset = os.time() + (label and 10 or 3)
    end
    local fields = state
        .. ",\"previousStress\":"
        .. helpers.number(not replaced and last and last.stress)
    local check
    if usesMorale then
        fields = fields .. ",\"previousMorale\":" .. helpers.number(continuous and last.morale)
        check, npc.moraleCheck = npc.moraleCheck, nil
        if check and continuous and direct and morale ~= nil then
            fields = fields .. ",\"moraleProposalSeq\":" .. check
        end
    end
    local adjustment = npc.adjustment
    if adjustment then
        local stressSource = adjustment.stress and stress == adjustment.stress and adjustment.source
            or "mixed"
        fields = fields
            .. ",\"stressSource\":\""
            .. stressSource
            .. "\",\"adjustmentSeq\":"
            .. adjustment.seq
            .. ",\"postAdjustmentStress\":"
            .. helpers.number(adjustment.stress)
        npc.adjustment = nil
    elseif last and not replaced and last.stress and stress and last.stress ~= stress then
        fields = fields .. ",\"stressSource\":\"native\""
    end
    local entry =
        { state = state, stress = stress, npc = npc, controller = controller, pawn = pawn }
    seen[id] = entry
    local stage = helpers.attempt(
        role == "swat" and eligibility.officerStage or eligibility.encounterStage,
        controller,
        pawn
    ) or "unknown"
    local active = stage ~= "unknown" and stage ~= "inactive" and stage ~= "surrendered"
    local eligible = active
        and not npc.protected
        and not npc.manual --@debug
        and helpers.attempt(eligibility.canReact, controller, pawn, role, true) == true
    entry.stage, entry.eligible, npc.eligible = stage, eligible, eligible
    if usesMorale then
        entry.component, entry.morale, entry.source = component, morale, source
        entry.damageRead, entry.gainRead = damage ~= nil, gain ~= nil
        fields = fields .. (telemetry.readField("morale diagnostics", inspector.observe, entry, last, source, rejected) or "") --@debug
    end
    local status = ",\"stage\":" .. helpers.quote(stage) .. ",\"eligible\":" .. tostring(eligible)
    if snapshot or not last or changed or replaced or reclassified then
        if kind then status = status .. ",\"officerKind\":" .. helpers.quote(kind) end
        if HFHealth then status = status .. telemetry.classes(controller, pawn) end --@debug
        if replaced then status = status .. ",\"controllerChanged\":true" end
        npc.probe = nil
        if role == "civilian" then
            npc.cowerCount = helpers.attempt(archetypeInfo.cowerCount, pawn)
            fields = fields
                .. ",\"cowerActivities\":"
                .. helpers.number(npc.cowerCount)
                .. ",\"cowerSeconds\":"
                .. helpers.number(
                    helpers.attempt(function() return pawn.CivilianCowerActivityDuration end)
                )
        end
        local history = usesMorale
                and (",\"damageKeys\":" .. helpers.number(damage and #damage) .. ",\"gainKeys\":" .. helpers.number(
                    gain and #gain
                ))
            or ""
        telemetry.emit(
            "character",
            fields
                .. status
                .. ",\"world\":"
                .. life.worldName
                .. ",\"influenced\":"
                .. tostring(npc.influenced == true)
                .. ",\"protected\":"
                .. (npc.protected == nil and "null" or tostring(npc.protected))
                .. ",\"nativeArchetype\":"
                .. npc.native
                .. history
        )
        npc.requiredSeq = life.sequence
        if changed then
            npc.pending, npc.pendingDecision, npc.response = nil, nil, nil
        end
    elseif
        last.state ~= state
        or adjustment
        or check
        or last.stage ~= stage
        or last.eligible ~= eligible
        or last.source ~= source
        or (component and not continuous)
    then
        telemetry.emit("change", fields .. status)
        if adjustment or not active or last.stage == "inactive" or last.stage == "surrendered" then
            npc.requiredSeq = life.sequence
        end
    end
    if role == "civilian" or role == "suspect" then
        if life.enabled then
            observers[id] = controller
            local wasHesitating = npc.hesitating
            npc.hesitating = telemetry.readField(
                "native hesitation",
                function() return pawn:IsHesitating() end
            )
            if npc.hesitating == false then npc.considered = nil end
            if npc.probe then
                local dt = life.gameSeconds and life.gameSeconds - npc.probe.start
                if
                    dt
                    and dt >= 0.25
                    and dt <= 1
                    and eligible
                    and not npc.influenced
                    and not adjustment
                    and type(npc.hesitating) == "boolean"
                then
                    telemetry.emit(
                        "earlyResponse",
                        string.format(
                            ",\"id\":%d,\"role\":\"%s\",\"cueSeq\":%d,\"eligible\":true,\"hesitating\":%s",
                            id,
                            role,
                            npc.probe.seq,
                            tostring(npc.hesitating)
                        )
                    )
                    life.refreshForecast, npc.refreshForecast = true, true
                    npc.requiredSeq = life.sequence
                end
                if
                    not dt
                    or dt < 0
                    or dt >= 0.25
                    or not eligible
                    or npc.influenced
                    or adjustment
                then
                    npc.probe = nil
                end
            end
            if
                not snapshot
                and type(npc.hesitating) == "boolean"
                and wasHesitating ~= nil
                and wasHesitating ~= npc.hesitating
            then
                telemetry.emit(
                    "hesitationEdge",
                    ",\"id\":" .. id .. ",\"active\":" .. tostring(npc.hesitating) .. status
                )
            end
            if
                role == "civilian"
                and npc.hesitating
                and (not wasHesitating or (not npc.cowerCount or npc.cowerCount == 0) and refresh)
            then
                local count = helpers.attempt(archetypeInfo.cowerCount, pawn)
                if count ~= npc.cowerCount then
                    npc.cowerCount = count
                    telemetry.emit(
                        "cowerAvailability",
                        ",\"id\":"
                            .. id
                            .. ",\"role\":\"civilian\",\"cowerActivities\":"
                            .. helpers.number(count)
                    )
                    npc.requiredSeq = life.sequence
                end
            end
            if snapshot or changed or npc.hesitating == nil then npc.runs = nil end
            if changed or replaced then
                npc.noActions, npc.helpAction = nil, nil
            end
            if
                not npc.influenced
                and not npc.protected
                and npc.hesitating ~= nil
                and (
                    wasHesitating ~= npc.hesitating
                    or (not npc.runs and (refresh or not npc.noActions))
                )
            then
                local ok, still, reason = pcall(archetypeInfo.hesitationRuns, controller, pawn, npc)
                if not ok then
                    npc.runs, npc.helpAction, reason = nil, nil, "unreadable action"
                end
                if reason then
                    if npc.noActions ~= reason then
                        telemetry.emit(
                            "actionObservationUnavailable",
                            ",\"id\":" .. id .. ",\"reason\":" .. helpers.quote(reason)
                        )
                    end
                elseif
                    wasHesitating == false
                    and npc.hesitating
                    and still ~= nil
                    and not adjustment
                    and helpers.attempt(eligibility.canReact, controller, pawn, role, true)
                then
                    npc.actionEpisode = (npc.actionEpisode or 0) + 1
                    telemetry.emit(
                        "hesitationChoice",
                        string.format(
                            ",\"id\":%d,\"role\":\"%s\",\"episode\":%d,\"eligible\":true,\"stationary\":%s",
                            id,
                            role,
                            npc.actionEpisode,
                            tostring(still)
                        )
                    )
                    life.refreshForecast, npc.refreshForecast = true, true
                    npc.requiredSeq = life.sequence
                end
                npc.noActions = reason
            end
            local cue =
                telemetry.readField("social expression", expressionOps.expression, pawn, npc)
            npc.expression, npc.audience, npc.recoveryOf = cue, nil, nil
            local at = life.gameSeconds
            -- Brief pauses between cues don't end the encounter
            if cue == false then
                npc.responseReady = true
                npc.clearSince = npc.clearSince or at
                if at - npc.clearSince >= 3 then
                    -- Only witnesses of the earlier expression can recognize recovery
                    local previousFace = npc.cues and npc.cues.afraidFace
                    local distress = npc.cues and npc.cues.distressFace
                    if distress and (not previousFace or distress.seen > previousFace.seen) then
                        previousFace = distress
                    end
                    if
                        previousFace
                        and not previousFace.own
                        and at - previousFace.seen <= 5
                        and pawn.CurrentEmotion == 0
                        and expressionOps.canTransmit(npc, "settledFace")
                    then
                        npc.serial = npc.serial + 1
                        npc.episode, npc.witnesses, npc.audience =
                            npc.serial, {}, previousFace.witnesses
                        npc.expression, npc.recoveryOf = "settledFace", previousFace.episode
                        sources[pawn:GetAddress()] = npc
                    end
                    npc.cues = nil
                end
            else
                if cue == nil or snapshot then npc.responseReady = nil end
                npc.clearSince = nil
            end
            if cue and cue ~= "paused" then
                npc.cues = npc.cues or {}
                local key = cue == "stillHesitation" and "hesitation" or cue
                local signal = npc.cues[key]
                local terminal = cue == "flight" or cue == "cooperation"
                if not signal or (not terminal and at - signal.seen > 3) then
                    npc.serial = (npc.serial or 0) + 1
                    signal = {
                        episode = npc.serial,
                        witnesses = {},
                        own = not expressionOps.canTransmit(npc, key),
                    }
                    npc.cues[key] = signal
                    if terminal then
                        if npc.responseReady then
                            telemetry.emit(
                                "nativeResponse",
                                string.format(
                                    ",\"id\":%d,\"role\":\"%s\",\"expression\":\"%s\",\"influenced\":%s",
                                    id,
                                    role,
                                    cue,
                                    tostring(npc.influenced == true or signal.own == true)
                                ) .. status
                            )
                        end
                        npc.responseReady = nil
                    end
                end
                signal.seen = at
                npc.episode, npc.witnesses = signal.episode, signal.witnesses
                if not signal.own and expressionOps.canTransmit(npc, key) then
                    sources[pawn:GetAddress()] = npc
                end
            end
        end
    end
    if role == "swat" then return true end
    local beforeHistory = life.sequence
    local recent
    if life.enabled and not npc.protected and active then
        recent = telemetry.readField(
            "recent shout",
            function() return pawn:WasRecentlyYelledAt(2.0) end
        )
    end
    -- Morale history can repeat a shout detected live
    local shout = recent == true
        and npc.recent == false
        and not snapshot
        and last
        and not adjustment
    recordHistory(npc, "damage", damage, fields, continuous and last.damageRead, shout)
    recordHistory(npc, "gain", gain, fields, continuous and last.gainRead)
    if role == "civilian" or role == "suspect" then
        if shout then
            telemetry.emit("officerPressure", fields .. perceptionOps.watchHesitation(npc))
            npc.pressure = life.sequence
        end
        npc.recent = recent
        local quiet = telemetry.readField("aggressive stimulus age", function()
            local age = controller.TimeSinceLastExposedToAggressiveStimulus
            if helpers.finite(age) and age >= 0 then return age end
        end)
        if
            life.enabled
            and active
            and not snapshot
            and last
            and not adjustment
            and life.sequence == beforeHistory
            and npc.quiet
            and npc.quiet >= 8
            and quiet
            and quiet <= 0.75
            and recent ~= true
        then
            telemetry.emit("aggressiveStimulus", fields .. perceptionOps.watchHesitation(npc))
        end
        if
            life.enabled
            and not snapshot
            and last
            and quiet
            and npc.quiet
            and npc.quiet < 8
            and quiet < npc.quiet
            and quiet <= 0.75
        then
            npc.exposed = life.gameSeconds
        end
        npc.quiet = quiet
        npc.fresh = life.sequence ~= beforeHistory or adjustment ~= nil
        if npc.fresh then npc.requiredSeq = life.sequence end
        if life.sequence ~= beforeHistory then
            npc.pending = {
                first = beforeHistory + 1,
                last = life.sequence,
                time = os.time(),
                started = life.gameSeconds,
                direct = true,
            }
        end
        seen[id].stable = continuous
            and stress ~= nil
            and last.stress == stress
            and morale
            and last.morale == morale
            and not npc.fresh
            and damage
            and gain
            and last.damageRead
            and last.gainRead
    end
    return true
end

return { character = character, interrupted = interrupted }
