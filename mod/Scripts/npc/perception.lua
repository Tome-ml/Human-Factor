local life = require("core/session")
local helpers = require("core/helpers")
local telemetry = require("core/telemetry")
local expressionOps = require("npc/expressions")

local function sightClass(sense)
    if not sense or not sense:IsValid() then return end
    local name = sense:GetFName():ToString()
    if name == "ReadyOrNotAISense_Sight" or name == "AISense_Sight" then return sense end
end

local function perceived(entry, address)
    local kind = entry:type()
    if kind == "LocalUnrealParam" or kind == "RemoteUnrealParam" then entry = entry:get() end
    if not entry or not entry:IsValid() then return end
    if
        EInternalObjectFlags
        and EInternalObjectFlags.PendingKill
        and entry:HasAnyInternalFlags(EInternalObjectFlags.PendingKill)
    then
        return
    end
    if entry:HasAnyFlags(helpers.templates) or not helpers.inWorld(entry, address) then return end
    return entry
end

local function query(controller, pawn, result)
    local key, address = helpers.worldKey(controller:GetWorld())
    if
        not key
        or key ~= life.current
        or not helpers.inWorld(pawn, address)
        or controller:HasAnyFlags(helpers.templates)
        or pawn:HasAnyFlags(helpers.templates)
        or not helpers.possesses(controller, pawn)
    then
        return "invalid owner"
    end
    if not controller:IsA("/Script/ReadyOrNot.CyberneticController") then
        return "unsupported controller"
    end
    result.operation = "bDisableSensePerception"
    local disabled = controller.bDisableSensePerception
    if disabled == true then return "disabled" end
    if disabled ~= false then return "flag unavailable" end

    result.operation = "perception component"
    local function owned(field)
        local component
        if field == "getter" then
            component = controller:GetAIPerceptionComponent()
        elseif field == "component" then
            local class = StaticFindObject("/Script/AIModule.AIPerceptionComponent")
            if class and class:IsValid() then component = controller:GetComponentByClass(class) end
        else
            component = controller[field]
        end
        if
            component
            and component:IsValid()
            and not component:HasAnyFlags(helpers.templates)
            and component:IsA("/Script/AIModule.AIPerceptionComponent")
            and helpers.same(component:GetOwner(), controller)
        then
            return component
        end
    end
    local perception
    for _, field in ipairs({ "AIPerceptionComponent", "PerceptionComponent", "getter", "component" }) do
        local ok, value = pcall(owned, field)
        if ok and value then
            perception = value
            break
        end
        if not ok then result.error = result.error or (field .. " / " .. tostring(value)) end
    end
    if not perception then return "component unavailable" end
    result.operation = "sight configuration"
    local function configured()
        return sightClass(perception.DominantSense)
    end
    local configuredOK, sense = pcall(configured)
    if not configuredOK then
        result.error, sense = tostring(sense), nil
    end
    if not sense then
        local found, configuredSense = pcall(function()
            local config = controller.SightConfig
            if config and config:IsValid() then return sightClass(config.Implementation) end
        end)
        if found then
            sense = configuredSense
        else
            result.error = tostring(configuredSense)
        end
    end
    if not sense then
        local configs = perception.SensesConfig
        if not configs then return "no visual sense" end
        configs:ForEach(function(_, entry)
            local config = entry:get()
            if
                config
                and config:IsValid()
                and config:IsA("/Script/AIModule.AISenseConfig_Sight")
            then
                sense = sightClass(config.Implementation)
                if sense then return true end
            end
        end)
    end
    if not sense then return "no visual sense" end

    result.operation = "GetCurrentlyPerceivedActors"
    local output, visible = {}, {}
    local returned = perception:GetCurrentlyPerceivedActors(sense, output)
    assert(returned == nil, "unexpected sight return type " .. type(returned))
    result.operation = "perceived actors"
    local count, partial = 0, false
    for index, entry in pairs(output) do
        count = count + 1
        assert(
            type(index) == "number" and index >= 1 and index % 1 == 0 and index <= #output,
            "invalid sight array"
        )
        local ok, actor = pcall(perceived, entry, address)
        if ok and actor then
            visible[#visible + 1] = actor
        else
            partial = true
            if not ok then result.error = tostring(actor) end
        end
    end
    assert(count == #output, "incomplete sight array")
    result.visible = visible
    return partial and "partial" or (#visible == 0 and "empty" or "available")
end

local function sightActors(controller, npc)
    if not controller or not controller:IsValid() then return nil, "invalid owner" end
    local key = controller:GetAddress()
    local pawn = controller.Pawn
    if not helpers.same(pawn and pawn:IsValid() and pawn.Controller, controller) then
        return nil, "invalid owner"
    end
    local result = life.sightCache[key]
    if not result or not helpers.same(result.pawn, pawn) then
        result = { pawn = pawn, operation = "possession" }
        local ok, status = pcall(query, controller, pawn, result)
        if ok then
            result.status = status
        else
            result.status, result.error = "failed", tostring(status)
        end
        life.sightCache[key] = result
    end
    if HFHealth then telemetry.perception(npc, controller, pawn, result) end --@debug
    return result.visible, result.status
end

-- A tag's timer can reset without another exposure
local function playerNoise(controller, npc, player)
    local tags = controller.ExposedToStimulusTags
    local current, count, fresh = {}, 0, 0
    local aggressive
    tags:ForEach(function(key, value)
        count = count + 1
        local item = value:get()
        if not helpers.same(item.Instigator, player) then return end
        local tag = key:get():ToString()
        if tag == "None" or item.Tag:ToString() ~= tag then return end
        current[tag] = true
        if
            npc.noises
            and not npc.noises[tag]
            and item.TimeSinceExposed >= 0
            and item.TimeSinceExposed <= 1
        then
            fresh, aggressive = fresh + 1, item.bAggressive
        end
    end)
    assert(count == #tags, "incomplete noise map")
    npc.noises = current
    if fresh == 1 and type(aggressive) == "boolean" then
        telemetry.emit(
            "playerNoise",
            string.format(
                ",\"id\":%d,\"role\":\"%s\",\"localPlayer\":true,\"aggressive\":%s",
                npc.id,
                npc.role,
                tostring(aggressive)
            )
        )
    end
    return true
end

-- An intervention would bias the hesitation sample
local function watchHesitation(npc)
    if
        npc.role == "swat"
        or not life.gameSeconds
        or npc.protected
        or npc.influenced
        or npc.manual --@debug
        or npc.probe
        or type(npc.hesitating) ~= "boolean"
        or not npc.eligible
    then
        return ""
    end
    npc.probe = { start = life.gameSeconds, seq = life.sequence + 1 }
    return ",\"eligible\":true,\"hesitating\":" .. tostring(npc.hesitating)
end

local function observeExpressions(controller, observer, sources, officers, address, now, player)
    if not helpers.inWorld(controller, address) then return false end
    local pawn = controller.Pawn
    if not helpers.inWorld(pawn, address) or not helpers.same(pawn.Controller, controller) then
        return false
    end
    if pawn:IsDeadOrUnconscious() or pawn:IsIncapacitated() or pawn:IsArrested() then
        return false
    end
    local visible, status = sightActors(controller, observer)
    if not visible then return false end
    local contact, localContact = false, false
    for i = 1, #visible do
        local actor = visible[1 + (observer.id + i - 1) % #visible]
        if helpers.attempt(helpers.inWorld, actor, address) then
            if observer.role ~= "swat" and officers[actor:GetAddress()] then contact = true end
            if helpers.same(actor, player) then localContact = true end
            local source = sources[actor:GetAddress()]
            if
                source
                and source.id ~= observer.id
                and not source.influenced
                and not observer.fresh
                and not source.witnesses[observer.id]
                and (not source.audience or source.audience[observer.id])
            then
                local squad = helpers.attempt(function()
                    if observer.officerKind and observer.officerKind ~= "squad" then
                        return false
                    end
                    if source.officerKind and source.officerKind ~= "squad" then return false end
                    return helpers.same(pawn.SquadManager, actor.SquadManager)
                        and pawn:IsSameSquad(actor)
                end)
                source.witnesses[observer.id] = true
                observer.baseline = nil
                local sample = watchHesitation(observer)
                if sample == "" then
                    sample = ",\"eligible\":" .. tostring(observer.eligible == true)
                end
                telemetry.emit(
                    "socialSignal",
                    string.format(
                        ",\"id\":%d,\"role\":\"%s\",\"sender\":%d,\"episode\":%d,\"expression\":\"%s\",\"sense\":\"sight\",\"influenced\":false,\"squad\":%s",
                        observer.id,
                        observer.role,
                        source.id,
                        source.episode,
                        source.expression,
                        tostring(squad == true)
                    )
                        .. ",\"priorEpisode\":"
                        .. helpers.number(source.recoveryOf)
                        .. sample
                )
                expressionOps.mute(
                    observer,
                    5,
                    "hesitation",
                    "flight",
                    "afraidFace",
                    "distressFace",
                    "cooperation",
                    "settledFace"
                )
                observer.pending = {
                    first = life.sequence,
                    last = life.sequence,
                    time = os.time(),
                    started = life.gameSeconds,
                }
                observer.requiredSeq = life.sequence
                observer.fresh = true
            end
        end
    end
    if observer.role == "swat" then return true end
    if status == "partial" and not contact then return false end
    if contact then
        if not observer.contactSeen and not observer.fresh and not observer.adjustment then
            telemetry.emit(
                "visualContact",
                string.format(
                    ",\"id\":%d,\"role\":\"%s\",\"localPlayer\":%s",
                    observer.id,
                    observer.role,
                    tostring(localContact)
                ) .. watchHesitation(observer)
            )
            observer.requiredSeq = life.sequence
            observer.fresh, observer.contactSeen = true, true
            observer.pending = {
                first = life.sequence,
                last = life.sequence,
                time = os.time(),
                started = life.gameSeconds,
            }
        end
        observer.absentSince = nil
    elseif now and observer.contactSeen and next(officers) then
        observer.absentSince = observer.absentSince or now
        if now - observer.absentSince >= 12 then observer.contactSeen = false end
    end
    if contact or next(officers) then observer.inSight = contact end
    return true
end

local function encounter(npc, stage)
    if stage ~= "suspicious" and stage ~= "alert" and stage ~= "combat" then return end
    local entered = not npc.oriented or (stage == "combat" and not npc.combatSeen)
    npc.oriented = true
    if stage == "combat" then npc.combatSeen = true end
    local recent = npc.pending or npc.response
    if
        entered
        and not npc.fresh
        and not npc.protected
        and not npc.manual --@debug
        and (not recent or (helpers.elapsed(recent) or os.time() - recent.time) > 3)
    then
        telemetry.emit(
            "encounter",
            string.format(",\"id\":%d,\"role\":\"%s\",\"stage\":\"%s\"", npc.id, npc.role, stage)
                .. watchHesitation(npc)
        )
        npc.requiredSeq = life.sequence
        npc.pending = {
            first = life.sequence,
            last = life.sequence,
            time = os.time(),
            started = life.gameSeconds,
        }
    end
end

return {
    encounter = encounter,
    observeExpressions = observeExpressions,
    playerNoise = playerNoise,
    sightActors = sightActors,
    watchHesitation = watchHesitation,
}
