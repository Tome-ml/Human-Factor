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

local emptyHistory = {}
local function historyKeys(map)
    if map == nil then return nil end
    if type(map) == "table" and not getmetatable(map) and not next(map) then
        return emptyHistory
    end
    local keys
    local function add(key)
        keys = keys or {}
        keys[#keys + 1] = key:get():ToString()
    end
    -- UE4SS keeps map keys wrapped in Lua tables
    if type(map) == "table" then
        for key in pairs(map) do
            add(key)
        end
    else
        map:ForEach(add)
        assert(#(keys or emptyHistory) == #map, "incomplete TMap iteration")
    end
    return keys or emptyHistory
end

local function readMorale(component) return component:GetMorale() end
local function damageKeys(component) return historyKeys(component:GetMoraleDamageHistory()) end
local function gainKeys(component) return historyKeys(component:GetMoraleGainHistory()) end
local function stressLevel(pawn) return pawn.Stress end
local function hesitating(pawn) return pawn:IsHesitating() end
local function recentShout(pawn) return pawn:WasRecentlyYelledAt(2.0) end

local function combatState(pawn)
    local value = pawn.CombatState
    if type(value) ~= "number" then error("expected ECombatState, got " .. type(value)) end
    if helpers.finite(value) then return value end
end

local function stimulusAge(controller)
    local age = controller.TimeSinceLastExposedToAggressiveStimulus
    if helpers.finite(age) and age >= 0 then return age end
end

local function recordHistory(npc, kind, keys, fields, continuous, shout)
    if not keys or #keys == 0 then return end
    -- Gaps hide when entries first appeared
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
                fields()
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
    npc.friendly, npc.isolated, npc.wasSettled, npc.clearSince = nil, nil, nil, nil
    npc.paused, npc.finishWatch, npc.lastTrace = nil, nil, nil --@debug
end

local function checkProbe(npc, adjustment)
    local dt = life.gameSeconds and life.gameSeconds - npc.probe.start
    local clean = dt and dt >= 0 and npc.eligible and not npc.influenced and not adjustment
    if clean and dt < 0.25 then return end
    if clean and dt <= 1 and type(npc.hesitating) == "boolean" then
        telemetry.emit(
            "earlyResponse",
            string.format(
                ",\"id\":%d,\"role\":\"%s\",\"cueSeq\":%d,\"eligible\":true,\"hesitating\":%s",
                npc.id,
                npc.role,
                npc.probe.seq,
                tostring(npc.hesitating)
            )
        )
        life.refreshForecast, npc.refreshForecast = true, true
        npc.requiredSeq = life.sequence
    end
    npc.probe = nil
end

local function statusFields(entry)
    return ",\"stage\":"
        .. helpers.quote(entry.stage)
        .. ",\"eligible\":"
        .. tostring(entry.eligible)
end

local function observeHesitation(entry, snapshot, refresh, registered, adjustment, status)
    local npc, pawn, controller = entry.npc, entry.pawn, entry.controller
    local id, role = npc.id, npc.role
    local wasHesitating = npc.hesitating
    npc.hesitating = telemetry.readField("native hesitation", hesitating, pawn)
    if npc.hesitating == false then npc.considered = nil end
    if npc.probe then checkProbe(npc, adjustment) end
    if
        not snapshot
        and type(npc.hesitating) == "boolean"
        and wasHesitating ~= nil
        and wasHesitating ~= npc.hesitating
    then
        telemetry.emit(
            "hesitationEdge",
            ",\"id\":"
                .. id
                .. ",\"active\":"
                .. tostring(npc.hesitating)
                .. (status or statusFields(entry))
        )
    end
    if
        role == "civilian"
        and not registered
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
    if npc.hesitating == nil then npc.runs = nil end
    if
        not npc.influenced
        and not npc.protected
        and npc.hesitating ~= nil
        and (wasHesitating ~= npc.hesitating or (not npc.runs and (refresh or not npc.noActions)))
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
end

local function socialCue(entry, snapshot, sources, status)
    local npc, pawn = entry.npc, entry.pawn
    local cue = telemetry.readField("social expression", expressionOps.expression, pawn, npc)
    npc.expression, npc.audience, npc.recoveryOf = cue, nil, nil
    local at = life.gameSeconds
    if cue == false then
        npc.responseReady = true
        npc.clearSince = npc.clearSince or at
        if at - npc.clearSince >= 3 then
            -- Only prior witnesses can recognize recovery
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
                npc.episode, npc.witnesses, npc.audience = npc.serial, {}, previousFace.witnesses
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
        local canTransmit = expressionOps.canTransmit(npc, key)
        local terminal = cue == "flight" or cue == "cooperation"
        if not signal or (not terminal and at - signal.seen > 3) then
            npc.serial = (npc.serial or 0) + 1
            signal = {
                episode = npc.serial,
                witnesses = {},
                own = not canTransmit,
            }
            npc.cues[key] = signal
            if terminal then
                if npc.responseReady then
                    telemetry.emit(
                        "nativeResponse",
                        string.format(
                            ",\"id\":%d,\"role\":\"%s\",\"expression\":\"%s\",\"influenced\":%s",
                            npc.id,
                            npc.role,
                            cue,
                            tostring(npc.influenced == true or signal.own == true)
                        ) .. (status or statusFields(entry))
                    )
                end
                npc.responseReady = nil
            end
        end
        signal.seen = at
        npc.episode, npc.witnesses = signal.episode, signal.witnesses
        if not signal.own and canTransmit then
            sources[pawn:GetAddress()] = npc
        end
    end
end

local function character(controller, address, role, seen, snapshot, observers, sources, roster, ids)
    if not helpers.inWorld(controller, address) then return end
    -- Both SWAT class queries can return the same controller
    local controllerId = ids and controller:GetAddress()
    if ids and ids[controllerId] then return end
    local pawn = controller.Pawn
    if not helpers.inWorld(pawn, address) then return end
    local pawnKey = helpers.pawnKey(pawn)
    local npc = life.ids[pawnKey]
    local previous = npc and life.previous[npc.id]
    if previous and not helpers.same(previous.pawn, pawn) then
        npc.expired = true
        motion.release(npc, true)
        npc = nil
    end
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
    end
    local id = npc.id
    npc.refreshForecast = nil
    local last = life.previous[id]
    local replaced = last and not helpers.same(last.controller, controller)
    local reclassified = last and npc.officerKind ~= kind
    if replaced or reclassified then
        navigation.release(npc)
        interrupted(npc)
        npc.nextRoute, npc.nextApproach, npc.formedAfter = nil, nil, nil
        motion.release(npc, true)
        npc.duty, npc.work = nil, nil
        --@debug
        if HFHealth then
            npc.perception, npc.sightError, npc.sightReport = nil, nil, nil
        end
        --@end
        npc.checkedResponse, npc.checkedLimit, npc.checkedCower = nil, nil, nil
    end
    npc.officerKind = kind
    local continuous = last and not replaced and helpers.same(last.component, component)
    local direct = source == "property"
    local morale, damage, gain
    if component then
        morale = telemetry.readField("GetMorale", readMorale, component)
        if helpers.finite(morale) then
            damage = telemetry.readField("GetMoraleDamageHistory", damageKeys, component)
            gain = telemetry.readField("GetMoraleGainHistory", gainKeys, component)
            if not damage then
                source = "damage history unavailable"
            elseif not gain then
                source = "gain history unavailable"
            end
        else
            morale, source = nil, "GetMorale failed"
        end
    end
    local stress = telemetry.readField("Stress", stressLevel, pawn)
    if not helpers.finite(stress) then stress = nil end
    --@debug
    if npc.reduced and npc.reduced ~= stress then
        telemetry.endTrial(npc, "native override")
    end
    --@end
    local combat = telemetry.readField("CombatState", combatState, pawn)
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
        npc.native = data
        npc.assetLabel = label --@debug
        npc.refreshAsset = os.time() + (label and 10 or 3)
    end
    local extra = ""
    local check
    if usesMorale then
        check, npc.moraleCheck = npc.moraleCheck, nil
        if check and continuous and direct and morale ~= nil then
            extra = ",\"moraleProposalSeq\":" .. check
        end
    end
    local adjustment = npc.adjustment
    if adjustment then
        local stressSource = adjustment.stress and stress == adjustment.stress and adjustment.source
            or "mixed"
        extra = extra
            .. ",\"stressSource\":\""
            .. stressSource
            .. "\",\"adjustmentSeq\":"
            .. adjustment.seq
            .. ",\"postAdjustmentStress\":"
            .. helpers.number(adjustment.stress)
        npc.adjustment = nil
    elseif last and not replaced and last.stress and stress and last.stress ~= stress then
        extra = extra .. ",\"stressSource\":\"native\""
    end
    local entry = {
        stress = stress,
        combatState = combat,
        npc = npc,
        controller = controller,
        pawn = pawn,
    }
    if not last then life.ids[pawnKey] = npc end
    seen[id] = entry
    local stage
    if role == "swat" then
        stage = helpers.attempt(eligibility.officerStage, controller, pawn, entry)
    else
        stage = helpers.attempt(eligibility.encounterStage, controller, pawn)
    end
    stage = stage or "unknown"
    local active = stage ~= "unknown" and stage ~= "inactive" and stage ~= "surrendered"
    local eligible = active
        and not npc.protected
        and not npc.manual --@debug
        and helpers.attempt(
                eligibility.canReact,
                controller,
                pawn,
                role,
                true,
                stage == "combat"
            )
            == true
    entry.stage, entry.eligible, npc.eligible = stage, eligible, eligible
    if usesMorale then
        entry.component, entry.morale, entry.source = component, morale, source
        entry.damageRead, entry.gainRead = damage ~= nil, gain ~= nil
        --@debug
        extra = extra
            .. (
                telemetry.readField(
                    "morale diagnostics",
                    inspector.observe,
                    entry,
                    last,
                    source,
                    rejected,
                    replaced
                ) or ""
            )
        --@end
    end
    -- A single observation can feed several history events
    local encoded
    local previousStress = not replaced and last and last.stress
    local previousMorale = continuous and last.morale
    local function fields()
        if encoded then return encoded end
        local data = string.format(
            ",\"id\":%d,\"role\":\"%s\",\"stress\":%s,\"combatState\":%s",
            entry.npc.id,
            entry.npc.role,
            helpers.number(entry.stress),
            helpers.number(entry.combatState)
        )
        if usesMorale then data = data .. ",\"morale\":" .. helpers.number(entry.morale) end
        data = data .. ",\"previousStress\":" .. helpers.number(previousStress)
        if usesMorale then
            data = data .. ",\"previousMorale\":" .. helpers.number(previousMorale)
        end
        encoded = data .. extra
        return encoded
    end

    local status
    local registered = snapshot or not last or changed or replaced or reclassified
    if registered then
        status = statusFields(entry)
        if kind then status = status .. ",\"officerKind\":" .. helpers.quote(kind) end
        if HFHealth then status = status .. telemetry.classes(controller, pawn) end --@debug
        if replaced then status = status .. ",\"controllerChanged\":true" end
        npc.probe = nil
        if role == "civilian" then
            npc.cowerCount = helpers.attempt(archetypeInfo.cowerCount, pawn)
            extra = extra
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
            fields()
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
        last.stress ~= stress
        or last.morale ~= morale
        or last.combatState ~= combat
        or adjustment
        or check
        or last.stage ~= stage
        or last.eligible ~= eligible
        or last.source ~= source
        or (component and not continuous)
    then
        telemetry.emit("change", fields() .. statusFields(entry))
        if adjustment or not active or last.stage == "inactive" or last.stage == "surrendered" then
            npc.requiredSeq = life.sequence
        end
        if
            role == "suspect"
            and eligible
            and stage == "combat"
            and (last.stage ~= stage or not last.eligible)
        then
            life.refreshForecast, npc.refreshForecast = true, true
            npc.requiredSeq = life.sequence
        end
    end
    if not usesMorale then
        if ids then ids[controllerId] = true end
        return true
    end
    if life.enabled then
        observers[id] = controller
        if snapshot or changed then npc.runs = nil end
        if changed or replaced then
            npc.noActions, npc.helpAction = nil, nil
        end
        observeHesitation(entry, snapshot, refresh, registered, adjustment, status)
        socialCue(entry, snapshot, sources, status)
    end
    local beforeHistory = life.sequence
    local recent
    if life.enabled and not npc.protected and active then
        recent = telemetry.readField("recent shout", recentShout, pawn)
    end
    -- Morale history can repeat live shouts
    local shout = recent == true
        and npc.recent == false
        and not snapshot
        and last
        and not adjustment
    recordHistory(npc, "damage", damage, fields, continuous and last.damageRead, shout)
    recordHistory(npc, "gain", gain, fields, continuous and last.gainRead)
    if shout then
        telemetry.emit("officerPressure", fields() .. perceptionOps.watchHesitation(npc))
        npc.pressure = life.sequence
    end
    npc.recent = recent
    local quiet = telemetry.readField("aggressive stimulus age", stimulusAge, controller)
    if life.enabled and not snapshot and last and npc.quiet and quiet and quiet <= 0.75 then
        if npc.quiet >= 8 then
            if active and not adjustment and life.sequence == beforeHistory and recent ~= true then
                telemetry.emit("aggressiveStimulus", fields() .. perceptionOps.watchHesitation(npc))
            end
        elseif quiet < npc.quiet then
            npc.exposed = life.gameSeconds
        end
    end
    npc.quiet = quiet
    npc.fresh = life.sequence ~= beforeHistory or adjustment ~= nil
    if life.sequence ~= beforeHistory then
        expressionOps.awaitResponse(npc, beforeHistory + 1)
    elseif npc.fresh then
        npc.requiredSeq = life.sequence
    end
    entry.stable = continuous
        and stress ~= nil
        and last.stress == stress
        and morale
        and last.morale == morale
        and not npc.fresh
        and damage
        and gain
        and last.damageRead
        and last.gainRead
    return true
end

return { character = character, interrupted = interrupted }
