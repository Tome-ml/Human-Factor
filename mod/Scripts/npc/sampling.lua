local life = require("core/session")
local channel = life.channel --@debug
local displayState = life.display --@debug
local helpers = require("core/helpers")
local telemetry = require("core/telemetry")
local eligibility = require("npc/eligibility")
local expressionOps = require("npc/expressions")
local edits = require("npc/restoration").edits

--@debug
local interventions = require("npc/interventions")

local function combatSample(entry)
    local pawn, controller = entry.pawn, entry.controller
    local target = controller.TargetingComponent
    local view, sample = {}, { time = life.gameSeconds }
    local eligible = helpers.attempt(eligibility.freeToAim, controller, pawn)
    sample.freeToAim = eligible
    if type(eligible) == "boolean" then view[#view + 1] = "\"freeToAim\":" .. tostring(eligible) end
    local function add(key, value)
        if helpers.finite(value) then
            sample[key] = value
            view[#view + 1] = helpers.quote(key) .. ":" .. helpers.number(value)
        end
    end
    local npc = entry.npc
    local combat = helpers.attempt(interventions.combatOwner, controller, pawn)
    local changes = edits.responses[npc]
    local shot = changes and changes.HFShotConeScale
    local scale = combat and helpers.attempt(function() return combat.HFShotConeScale end)
    add("coneScale", scale)
    if shot then
        add("coneBase", shot.base)
        add("coneApplied", shot.value)
        add("coneSeq", shot.seq)
        add("coneSamples", shot.samples)
    elseif npc.coneReason then
        view[#view + 1] = "\"coneReason\":" .. helpers.quote(npc.coneReason)
    end
    local age = pawn.TimeSinceLastShot
    local visible
    add("shotTimer", age)
    add("suppression", pawn.SuppressionAmount)
    add("aimInterpolation", pawn.AimOffsetInterpSpeed)
    add("speed", helpers.groundSpeed(pawn))
    add("FocusTurnSpeed", pawn.FocusTurnSpeed)
    add("TurnDegreesPerSecond", pawn.TurnDegreesPerSecond)
    if
        target
        and target:IsValid()
        and not target:HasAnyFlags(helpers.templates)
        and helpers.same(target:GetOwner(), controller)
    then
        add("RequiredTimeTrackingTarget", target.RequiredTimeTrackingTarget)
        add("LastKnownTrackingTime", target.LastKnownTrackingTime)
        add("trackingSeconds", target.TimeTrackingTarget)
        visible = target.bCanSeeTarget
        if type(visible) == "boolean" then
            sample.visible = visible
            view[#view + 1] = "\"visible\":" .. tostring(visible)
        end
    end
    local previous = npc.lastTrace
    npc.lastTrace = nil
    local weapon = pawn:GetEquippedWeapon()
    if
        weapon
        and weapon:IsValid()
        and not weapon:HasAnyFlags(helpers.templates)
        and weapon:IsA("/Script/ReadyOrNot.BaseWeapon")
        and helpers.same(weapon:GetOwner(), pawn)
    then
        sample.weapon = weapon:GetClass():GetFName():ToString()
        view[#view + 1] = "\"weapon\":" .. helpers.quote(sample.weapon)
        local spread = weapon.SpreadPattern
        add("spreadPitch", spread.Pitch)
        add("spreadYaw", spread.Yaw)
        add("firstShotSpread", weapon.FirstShotSpread)
        add("velocitySpreadMultiplier", weapon.VelocitySpreadMultiplier)
        -- Cached rays can repeat shots or hide bursts
        helpers.attempt(function()
            local now = life.gameSeconds
            if
                not eligible
                or not scale
                or not now
                or not helpers.finite(age)
                or age < 0
                or visible ~= true
            then
                return
            end
            local enemy = target:GetTrackedTarget()
            if not enemy:IsValid() or not helpers.same(enemy:GetWorld(), pawn:GetWorld()) then
                return
            end
            local hit = pawn.CachedHitScanResult
            local a, b, c = hit.TraceStart, hit.TraceEnd, enemy:K2_GetActorLocation()
            local x, y, z = b.X - a.X, b.Y - a.Y, b.Z - a.Z
            local i, j, k = c.X - a.X, c.Y - a.Y, c.Z - a.Z
            local ray, range = math.sqrt(x * x + y * y + z * z), math.sqrt(i * i + j * j + k * k)
            if ray < 1 or range < 1 then return end
            local seq = shot and shot.seq
            npc.lastTrace = {
                time = now,
                age = age,
                x = x,
                y = y,
                z = z,
                weapon = weapon:GetAddress(),
                target = enemy:GetAddress(),
                baseline = scale == 1 and not shot,
            }
            if
                not previous
                or previous.weapon ~= npc.lastTrace.weapon
                or previous.target ~= npc.lastTrace.target
                or now - previous.time > 3
                or age > 0.5
                or now - age <= previous.time
                or age == previous.age
                or (previous.x == x and previous.y == y and previous.z == z)
            then
                return
            end
            add("rangeM", range / 100)
            add("targetSpeed", helpers.groundSpeed(enemy))
            -- Bone choice and tracking lag can skew aim error
            add(
                "aimErrorDeg",
                math.deg(
                    math.acos(math.max(-1, math.min(1, (x * i + y * j + z * k) / (ray * range))))
                )
            )
            if previous.baseline and npc.lastTrace.baseline then
                sample.baseRay = true
                view[#view + 1] = "\"baseRay\":true"
            end
            if
                shot
                and scale == shot.value
                and helpers.same(shot.weapon, weapon)
                and shot.started
                and shot.started < now - age
            then
                add("shotConeSeq", seq)
            end
        end)
    end
    npc.combatSample = sample
    return string.format("\"%d\":{%s}", entry.npc.id, table.concat(view, ","))
end
--@end

local function physicalState(entry, health, snapshot, stage)
    local npc = entry.npc
    local status = npc.condition
    if status and status.injured and status.health and status.health < status.maximum then
        health[#health + 1] = string.format("\"%d\":%.4f", npc.id, status.health / status.maximum)
    end
    if not stage or stage == "inactive" or stage == "unknown" or npc.protected or snapshot then
        npc.friendly, npc.isolated = nil, nil
        return
    end
    local cue
    if stage == "surrendered" then
        if npc.stage and npc.stage ~= stage then cue = "settled" end
        npc.wasSettled = true
    elseif npc.wasSettled then
        cue, npc.wasSettled = "resumed", nil
    elseif npc.role == "swat" and entry.controller.bDisableSensePerception ~= false then
        npc.friendly, npc.isolated = nil, nil
    elseif not npc.fresh then
        local component = entry.controller.TargetingComponent
        if
            component
            and component:IsValid()
            and helpers.same(component:GetOwner(), entry.controller)
        then
            local count, age =
                component:GetKnownFriendlyCount(), component:GetTimeSinceLastSeenFriendly()
            if count > 0 and age >= 0 and age <= 1 then
                if npc.friendly == "apart" then cue = "reunion" end
                npc.friendly, npc.isolated = "seen", nil
            elseif
                npc.friendly == "seen"
                and count == 0
                and age >= 8
                and age < 60
                and life.gameSeconds
            then
                npc.isolated = npc.isolated or life.gameSeconds
                if life.gameSeconds - npc.isolated >= 1 then
                    cue, npc.friendly = "separation", "apart"
                end
            else
                npc.isolated = nil
            end
        end
    end
    if not cue then return end
    telemetry.emit(cue, string.format(",\"id\":%d,\"role\":\"%s\"", npc.id, npc.role))
    if not npc.fresh and stage ~= "surrendered" then
        expressionOps.awaitResponse(npc)
    else
        npc.requiredSeq = life.sequence
    end
end

local function gridCell(id, pawn)
    local position = pawn:K2_GetActorLocation()
    return string.format(
        "\"%d\":\"%d/%d/%d\"",
        id,
        math.floor(position.X / 600),
        math.floor(position.Y / 600),
        math.floor(position.Z / 250)
    )
end

local function stunned(pawn)
    return pawn:IsStunned()
end

return function(seen, observers, now, snapshot, scanError)
    local fields = channel.adaptive and ",\"mode\":\"adaptive\"" or ",\"mode\":\"shadow\"" --@debug
    --[[@production
    local fields = ""
    --]]
    local stages = {}
    if scanError then
        for id, entry in pairs(seen) do
            stages[#stages + 1] = string.format("\"%d\":\"unknown\"", id)
            entry.npc.cleanSince, entry.npc.calmSince = nil, nil
        end
        return fields .. ",\"eligibleIds\":[],\"stages\":{" .. table.concat(stages, ",") .. "}"
    end
    local exposed, engaged, health, eligible, places, travel, contacts = {}, {}, {}, {}, {}, {}, {}
    local combatSamples = {} --@debug
    for id, entry in pairs(seen) do
        if entry.eligible then eligible[#eligible + 1] = id end
        if
            entry.npc.role == "civilian"
            and not entry.npc.protected
            and entry.stage ~= "inactive"
        then
            if not life.settings or life.settings.memory ~= 0 then
                local place = helpers.attempt(gridCell, id, entry.pawn)
                if place then places[#places + 1] = place end
            end
            if
                entry.eligible
                and helpers.attempt(eligibility.civilianTravel, entry.controller, entry.pawn)
            then
                travel[#travel + 1] = id
            end
        end
    end
    for id in pairs(observers) do
        local entry = seen[id]
        local npc = entry.npc
        local when = npc.exposed
        local sustained = (when and life.gameSeconds and life.gameSeconds - when <= 2)
            or helpers.attempt(stunned, entry.pawn) == true
        if sustained then
            exposed[#exposed + 1] = id
        end
        npc.exposed = nil
        local engagedNow = npc.hesitating or npc.inSight or npc.expression == "flight"
        if engagedNow then
            engaged[#engaged + 1] = id
        end
        local stage = entry.stage or "unknown"
        npc.combatSample = nil --@debug
        if
            npc.role == "suspect"
            and not npc.protected
            and (stage == "combat" or stage == "alert")
        then
            if stage == "alert" and npc.inSight == true then contacts[#contacts + 1] = id end
            combatSamples[#combatSamples + 1] = helpers.attempt(combatSample, entry) --@debug
        end
        helpers.attempt(physicalState, entry, health, snapshot, stage)
        stages[#stages + 1] = string.format("\"%d\":\"%s\"", id, stage)
        local calm = stage == "calm" and now and not sustained and not engagedNow and not npc.fresh
        if
            calm
            and npc.influenced
            and not npc.lasting
            and not snapshot
            and not npc.pose
            and entry.eligible
            and entry.stable
            and npc.inSight == false
            and npc.expression == false
            and not edits.responses[npc]
            and not edits.cowers[npc]
            and not edits.limits[npc]
        then
            npc.cleanSince = npc.cleanSince or now
            if now - npc.cleanSince >= 8 then
                telemetry.emit(
                    "cleanBaseline",
                    ",\"id\":" .. id .. ",\"quietSeconds\":" .. helpers.number(now - npc.cleanSince)
                )
                npc.influenced, npc.cleanSince, npc.runs, npc.responseReady = nil, nil, nil, nil
                npc.pending, npc.response, npc.cues = nil, nil, nil
                npc.requiredSeq = life.sequence
            end
        else
            npc.cleanSince = nil
        end
        if calm then
            npc.calmSince = npc.calmSince or now
            if now - npc.calmSince >= 8 then
                npc.oriented, npc.combatSeen = nil, nil
            end
        else
            npc.calmSince = nil
        end
        npc.stage = stage
    end
    for id, entry in pairs(seen) do
        local npc = entry.npc
        if npc.role == "swat" then
            local stage = entry.stage
            helpers.attempt(physicalState, entry, health, snapshot, stage)
            if stage then
                stages[#stages + 1] = string.format("\"%d\":\"%s\"", id, stage)
                if
                    (stage == "combat" or stage == "alert")
                    and stage ~= npc.stage
                    and not snapshot
                then
                    telemetry.emit(
                        "encounter",
                        string.format(",\"id\":%d,\"role\":\"swat\",\"stage\":\"%s\"", id, stage)
                    )
                    npc.requiredSeq = life.sequence
                end
            end
            npc.stage = stage
        end
    end
    return table.concat({
        fields,
        ",\"eligibleIds\":[",
        table.concat(eligible, ","),
        "]",
        #places > 0 and ",\"places\":{" .. table.concat(places, ",") .. "}" or "",
        ",\"travel\":[",
        table.concat(travel, ","),
        "]",
        #health > 0 and ",\"health\":{" .. table.concat(health, ",") .. "}" or "",
        #stages > 0 and ",\"stages\":{" .. table.concat(stages, ",") .. "}" or "",
        #exposed > 0 and ",\"exposed\":[" .. table.concat(exposed, ",") .. "]" or "",
        #engaged > 0 and ",\"engaged\":[" .. table.concat(engaged, ",") .. "]" or "",
        #contacts > 0 and ",\"contactIds\":[" .. table.concat(contacts, ",") .. "]" or "",
            --@debug
        #combatSamples > 0 and ",\"combatNative\":{" .. table.concat(combatSamples, ",") .. "}"
            or "",
        displayState.overlayOn and ",\"inspect\":" .. (displayState.inspect or 0) or "",
        --@end
    })
end
