local life = require("core/session")
local channel = life.channel
local helpers = require("core/helpers")
local telemetry = require("core/telemetry")
local eligibility = require("npc/eligibility")
local tuning = require("npc/tuning")
local restoration = require("npc/restoration")
local readFloat = restoration.readFloat
local metrics = telemetry.metrics
local edits = restoration.edits
local cone = "HFShotConeScale"
local cover = "CoverLandmarkEvaluationCooldown"
local bound

local function bindCone()
    if not HFCombatLayout or not HFCombatLayout() then return false end
    local path = "/Script/ReadyOrNot.BaseCombatActivity"
    local class = StaticFindObject(path)
    if not class or (class.IsValid and not class:IsValid()) then return end
    local anchor
    class:ForEachProperty(function(prop)
        if prop:GetFName():ToString() == cover then
            anchor = prop:GetOffset_Internal()
            return true
        end
    end)
    if anchor ~= 0x344 then return false end
    RegisterCustomProperty({
        Name = cone,
        Type = PropertyTypes.FloatProperty,
        BelongsToClass = path,
        OffsetInternal = 0x340,
    })
    return true
end

local function combatOwner(controller, pawn)
    if bound == nil then bound = helpers.attempt(bindCone) end
    if
        not bound
        or not controller:IsA("/Script/ReadyOrNot.SuspectController")
        or not pawn:IsA("/Script/ReadyOrNot.SuspectCharacter")
        or controller:IsSuspect() ~= true
        or controller:IsSWAT() ~= false
        or pawn:IsPlayerControlled() ~= false
        or controller:HasAnyFlags(helpers.templates)
        or pawn:HasAnyFlags(helpers.templates)
        or not helpers.possesses(controller, pawn)
    then
        return
    end
    local key, world = helpers.worldKey(pawn:GetWorld())
    if not key or key ~= life.current or not helpers.inWorld(controller, world) then return end
    local combat = eligibility.ownedCombat(controller, pawn)
    if combat then return combat, world end
end

local function endResponse(npc, field, change, result)
    telemetry.emit(
        "responseEnd",
        string.format(
            ",\"id\":%d,\"field\":\"%s\",\"result\":\"%s\",\"proposalSeq\":%d,\"samples\":%d",
            npc.id,
            field,
            result,
            change.seq,
            change.samples
        )
    )
end

local function responseKey(identity, field)
    return "HumanFactor.Response." .. identity .. "." .. field
end

local function restoreResponse(field, change)
    local object = change.object
    if not object:IsValid() or object:HasAnyFlags(helpers.templates) then return "expired" end
    if responseKey(helpers.pawnKey(object), field) ~= change.key then return "expired" end
    if ModRef:GetSharedVariable(change.key) ~= change.marker then return "owner changed" end
    -- The pawn retains its own turn settings across a controller handoff
    if field ~= "FocusTurnSpeed" and field ~= "TurnDegreesPerSecond" and not change.owned(true) then
        return "owner changed"
    end
    local current = object[field]
    if not helpers.finite(current) then return "unavailable" end
    if current ~= change.value then return "native override" end
    object[field] = change.base
    return object[field] == change.base and "restored" or "restore failed"
end

local function clearResponse(npc, only)
    if not only or only == cone then npc.movingAt = nil end
    if not only or only == cover then npc.coverSample = nil end
    local changes = edits.responses[npc]
    if not changes or (only and not changes[only]) then return end
    for field, change in pairs(changes) do
        if not only or only == field then
            local result = npc.expired and "expired"
                or helpers.attempt(restoreResponse, field, change)
                or "unavailable"
            if result == "unavailable" or result == "restore failed" then
                npc.retired[field] = true
                if not change.retried then
                    change.retried = true
                    goto continue
                end
            end
            endResponse(npc, field, change, result)
            if HFHealth and field == cone then npc.coneReason = result end --@debug
            if result ~= "restored" then
                npc.retired[field], npc.lasting = true, true
            end
            if result == "restored" or result == "native override" or result == "expired" then
                restoration.clearMarker(change.key, change.marker)
            end
            changes[field] = nil
            ::continue::
        end
    end
    if not next(changes) then edits.responses[npc] = nil end
end

local function unavailable(npc, field)
    --@debug
    if HFHealth and not metrics.reported[field] then
        metrics.reported[field] = true
        HFHealth("fieldUnavailable " .. field)
    end
    --@end
    if edits.responses[npc] and edits.responses[npc][field] then
        npc.retired[field] = true
        clearResponse(npc, field)
    end
end

local function targeting(controller)
    local target = controller.TargetingComponent
    if
        target
        and target:IsValid()
        and not target:HasAnyFlags(helpers.templates)
        and helpers.same(target:GetOwner(), controller)
    then
        return target
    end
end

local function recoverResponse(controller, pawn, npc)
    if not helpers.possesses(controller, pawn) then return false end
    local pawnKey = helpers.pawnKey(pawn)
    local function recover(object, identity, field)
        local key = responseKey(identity, field)
        local saved = ModRef:GetSharedVariable(key)
        if saved == nil then return true end
        local old, value, owner
        if type(saved) == "string" then
            old, value, owner = saved:match("^(%S+) (%S+) (.+)$")
        end
        old, value = tonumber(old), tonumber(value)
        if
            owner ~= pawnKey
            or not helpers.finite(old)
            or not helpers.finite(value)
            or not object:IsValid()
            or object:HasAnyFlags(helpers.templates)
        then
            return false
        end
        local current = readFloat(object, field)
        if not current then return false end
        if current == value then
            object[field] = old
            if object[field] ~= old then return false end
        end
        restoration.clearMarker(key, saved)
        return true
    end
    local function restore(object, identity, field)
        if not helpers.attempt(recover, object, identity, field) then
            npc.retired = npc.retired or {}
            npc.retired[field] = true
            unavailable(npc, field)
        end
    end
    if npc.role ~= "swat" then
        restore(controller, helpers.pawnKey(controller), "CallForHelpCoolDownDuration")
    end
    restore(pawn, pawnKey, "FocusTurnSpeed")
    if npc.role == "civilian" then return true end
    restore(pawn, pawnKey, "TurnDegreesPerSecond")
    if npc.role == "suspect" then
        local combat = helpers.attempt(combatOwner, controller, pawn)
        if combat then
            local key = helpers.pawnKey(combat)
            restore(combat, key, cone)
            restore(combat, key, cover)
        end
    end
    local target = helpers.attempt(targeting, controller)
    if target then
        local key = helpers.pawnKey(target)
        restore(target, key, "RequiredTimeTrackingTarget")
        restore(target, key, "LastKnownTrackingTime")
    end
    return true
end

local function responseField(npc, object, field, percent, owned, weapon, handling)
    if npc.retired[field] then return clearResponse(npc, field) end
    local changes = edits.responses[npc]
    local prior = changes and changes[field]
    if percent == 0 and not prior then return end
    if not owned() or object:HasAnyFlags(helpers.templates) then return end
    local state = npc.shadow
    local timing = state.combatTiming and field ~= "CallForHelpCoolDownDuration"
    local base = helpers.attempt(readFloat, object, field)
    if not base then return unavailable(npc, field) end
    if prior then
        if
            not helpers.same(object, prior.object)
            or not restoration.held(prior, base)
            or not prior.owned()
        then
            npc.retired[field] = true
            return clearResponse(npc, field)
        end
        if
            life.gameSeconds
            and prior.started
            and life.gameSeconds > (prior.sampleTime or prior.started)
        then
            prior.sampleTime = life.gameSeconds
            prior.samples = prior.samples + 1
        end
        if prior.samples >= 2 and not prior.persisted then
            prior.persisted = true
            telemetry.emit(
                "responseHeld",
                string.format(
                    ",\"id\":%d,\"proposalSeq\":%d,\"field\":\"%s\",\"heldSeconds\":%s",
                    npc.id,
                    prior.seq,
                    field,
                    helpers.number(helpers.elapsed(prior))
                )
            )
        end
        if
            (percent ~= 0 or timing)
            and (
                percent == prior.percent
                or not life.gameSeconds
                or not prior.nextChange
                or life.gameSeconds < prior.nextChange
            )
        then
            return
        end
        base = prior.base
    end
    if not channel.adaptive or not metrics.ready then return end
    if base <= 0 or base > 100000 then return unavailable(npc, field) end
    local start = prior and prior.percent or 0
    if timing then
        local step = weapon and tuning.coneStep or tuning.timingStep
        percent = math.max(start - step, math.min(start + step, percent))
    end
    if percent == 0 then return clearResponse(npc, field) end
    local before = prior and prior.value or base
    local value = restoration.scaledFloat(base, percent)
    if value == base then return clearResponse(npc, field) end
    if value <= 0 or value == before then return end
    local key = prior and prior.key or responseKey(helpers.pawnKey(object), field)
    local previous = prior and prior.marker
    --@debug
    local detail = ""
    npc.proposal = field .. "  " .. helpers.display(value)
    if timing then
        detail = ",\"combatTiming\":true,\"previousPercent\":"
            .. start
            .. ",\"appliedPercent\":"
            .. percent
        if handling then detail = detail .. ",\"handlingFraction\":" .. handling end
    end
    --@end
    telemetry.emit(
        "responseProposal",
        string.format(
            ",\"id\":%d,\"role\":\"%s\",\"field\":\"%s\",\"decisionSeq\":%s,\"frameSeq\":%d,\"original\":%s,\"requested\":%s",
            npc.id,
            npc.role,
            field,
            helpers.number(state.decision),
            state.frameSeq,
            helpers.number(base),
            helpers.number(value)
        )
            --@debug
            .. detail
        --@end
    )
    if not metrics.ready or not channel.adaptive then return end
    if
        not owned()
        or ModRef:GetSharedVariable(key) ~= previous
        or helpers.attempt(readFloat, object, field) ~= before
    then
        npc.retired[field] = true
        return clearResponse(npc, field)
    end
    local proposal = life.sequence
    local owner = npc.key or helpers.pawnKey(object)
    local marker = string.format("%.17g %.17g %s", base, value, owner)
    local ok, after, confirmed =
        restoration.writeFloat(object, field, before, value, key, marker, previous)
    local ambiguous = after and after ~= before and after ~= value
    if ambiguous then
        if prior then
            endResponse(npc, field, prior, "readback failed")
            changes[field] = nil
            if not next(changes) then edits.responses[npc] = nil end
        end
    elseif after ~= before then
        if prior then endResponse(npc, field, prior, "revised") end
        changes = changes or {}
        edits.responses[npc] = changes
        local interval = timing and tuning.combatInterval or tuning.responseInterval
        if weapon then interval = tuning.coneInterval end
        changes[field] = {
            marker = marker,
            object = object,
            base = base,
            value = value,
            owned = owned,
            started = life.gameSeconds,
            percent = percent,
            nextChange = life.gameSeconds and life.gameSeconds + interval,
            weapon = weapon,
            samples = 0,
            seq = proposal,
            key = key,
        }
    end
    --@debug
    if HFHealth and field == cone then
        npc.coneReason = not confirmed and "write rejected" or nil
    end
    --@end
    if not confirmed then npc.retired[field] = true end
    telemetry.interventionResult(npc, field, ok, before, after, confirmed)
    telemetry.emit(
        "responseAttempt",
        string.format(
            ",\"id\":%d,\"proposalSeq\":%d,\"action\":\"%s\",\"after\":%s,\"callOk\":%s,\"confirmed\":%s",
            npc.id,
            proposal,
            field,
            helpers.number(after),
            tostring(ok),
            tostring(confirmed)
        )
            .. ",\"unchanged\":"
            .. tostring(after == before)
    )
    if not confirmed then
        if ambiguous then
            telemetry.emit(
                "responseUnresolved",
                ",\"id\":"
                    .. npc.id
                    .. ",\"field\":\""
                    .. field
                    .. "\",\"proposalSeq\":"
                    .. proposal
            )
        end
        clearResponse(npc, field)
    end
end

local function visibleTarget(controller, pawn, target)
    if target.bCanSeeTarget ~= true or target.bHasLOSToTarget ~= true then return end
    local sight = life.sightCache and life.sightCache[controller:GetAddress()]
    if not sight or not sight.officers or not helpers.same(sight.pawn, pawn) then return end
    local enemy = target:GetTrackedTarget()
    if
        enemy
        and enemy:IsValid()
        and helpers.same(enemy, sight.officers[enemy:GetAddress()])
        and helpers.same(enemy:GetWorld(), pawn:GetWorld())
    then
        local first = next(sight.officers)
        return enemy, next(sight.officers, first) ~= nil
    end
end

local function traverse(pawn, enemy, turn)
    local from, to = pawn:K2_GetActorLocation(), enemy:K2_GetActorLocation()
    local x, y = to.X - from.X, to.Y - from.Y
    local squared = x * x + y * y
    if squared < 1 or not helpers.finite(squared) then return 0 end
    local facing = pawn:GetActorForwardVector()
    local alignment = (x * facing.X + y * facing.Y) / math.sqrt(squared)
    local velocity = enemy:GetVelocity()
    -- Transverse speed divided by range gives angular speed in radians per second
    local rate = math.deg(math.abs(x * velocity.Y - y * velocity.X) / squared)
    if not helpers.finite(rate) or not helpers.finite(alignment) then return 0 end
    local tracking = helpers.finite(turn) and turn > 0 and rate / turn or 0
    return math.min(1, math.max(1 - alignment, tracking))
end

local function handlingFraction(controller, pawn, npc, weapon, target)
    local now = life.gameSeconds
    local moving = pawn.bIsMoving
    local stopped = moving == false
        and now
        and npc.movingAt
        and now > npc.movingAt
        and now - npc.movingAt <= 2 * tuning.coneInterval
    npc.movingAt = moving and now or nil
    local suppression = pawn.SuppressionAmount
    local fraction = helpers.finite(suppression) and suppression > 0 and tuning.suppressed or 0
    if stopped then fraction = math.max(fraction, tuning.unsettled) end
    if not target then return fraction end
    local changes = edits.responses[npc] or {}
    if target.bCanSeeTarget == false or target.bHasLOSToTarget == false then
        local prior = changes.LastKnownTrackingTime
        local memory = prior and prior.base or target.LastKnownTrackingTime
        local age = target.TimeSinceLastSeenTarget
        local stale = 0
        if helpers.finite(memory) and memory > 0 and helpers.finite(age) and age > 0 then
            stale = math.min(1, age / memory)
        end
        return (1 + stale) * tuning.disrupted
    end
    local enemy, multiple = visibleTarget(controller, pawn, target)
    if not enemy then return fraction end
    local prior = changes.TurnDegreesPerSecond
    local turn = prior and prior.base or pawn.TurnDegreesPerSecond
    local motion = telemetry.readField("target traverse", traverse, pawn, enemy, turn) or 0
    fraction = math.max(fraction, motion * tuning.disrupted)
    local tracked = target.TimeTrackingTarget
    local settle = changes.RequiredTimeTrackingTarget
    local required = settle and settle.base or target.RequiredTimeTrackingTarget
    local acquiring = helpers.finite(tracked)
        and tracked >= 0
        and helpers.finite(required)
        and tracked < required
    if acquiring or pawn.bAimingAtTarget == false then
        fraction = math.max(fraction, multiple and tuning.disrupted or tuning.unsettled)
        -- Only interrupt a new aim during weapon recovery, leave steady bursts to native recoil
        if pawn.bHasEverShot == true then
            local age, reset = pawn.TimeSinceLastShot, weapon.FirstShotResetTime
            if helpers.finite(age) and age >= 0 and helpers.finite(reset) and reset > age then
                fraction = math.max(fraction, (1 - age / reset) * tuning.disrupted)
            end
        end
    end
    return fraction
end

local function reconsiderCover(controller, pawn, npc, combat, owned)
    local factor, now = npc.shadow.factor, life.gameSeconds
    if
        not factor
        or not now
        or npc.retired[cover]
        or pawn.bIsMoving ~= false
        or not helpers.same(controller.CurrentActivity, combat)
        or controller:GetActivityQueueCount() ~= 0
    then
        return false
    end
    local landmark, move = pawn.CurrentCoverLandmarkInUse, combat.CombatMoveActivity
    if landmark and landmark:IsValid() then return false end
    if move and move:IsValid() and move:GetActivityStatus() == 2 then return false end
    local suppressed = helpers.finite(pawn.SuppressionAmount) and pawn.SuppressionAmount > 0
    local fired = npc.inSight
        and pawn.bHasEverShot == true
        and helpers.finite(pawn.TimeSinceLastShot)
        and pawn.TimeSinceLastShot >= 0
        and pawn.TimeSinceLastShot <= 2
    if not suppressed and not fired then return false end
    local hard = combat.HardCoverCombatMove
    if
        not hard
        or not hard:IsValid()
        or hard:HasAnyFlags(helpers.templates)
        or not helpers.same(hard.OwningCombatActivity, combat)
    then
        return false
    end
    -- Require a stable setting across polls before changing the evaluation interval
    if not (edits.responses[npc] and edits.responses[npc][cover]) then
        local seconds = combat[cover]
        if not helpers.finite(seconds) or seconds < 0.1 or seconds > 30 then return false end
        local sample = npc.coverSample
        if not sample or not helpers.same(sample.combat, combat) then
            npc.coverSample = { combat = combat, seconds = seconds, started = now }
            return true
        end
        if sample.seconds ~= seconds or now - sample.started > 1 then return false end
        if now - sample.started < 0.25 then return true end
        npc.coverSample = nil
    end
    responseField(npc, combat, cover, -18 * (1 - factor), owned)
    return true
end

local function aim(controller, pawn, npc, percent, target)
    local prior = edits.responses[npc] and edits.responses[npc][cone]
    if not percent or npc.protected then return "no verified skill" end
    if npc.retired[cone] then return "retired" end
    local combat, world = combatOwner(controller, pawn)
    if not combat then return bound and "owner mismatch" or "unsupported layout" end
    local weapon = pawn:GetEquippedWeapon()
    if
        not helpers.inWorld(weapon, world)
        or weapon:HasAnyFlags(helpers.templates)
        or not weapon:IsA("/Script/ReadyOrNot.BaseWeapon")
        or not helpers.same(weapon:GetOwner(), pawn)
    then
        return "no owned weapon"
    end
    if
        prior and (not helpers.same(prior.weapon, weapon) or not helpers.same(prior.object, combat))
    then
        return "equipment changed"
    end
    if not prior and combat[cone] ~= 1 then return "nonstandard baseline" end
    -- Combat activities can outlast weapon drops and unpossession
    local function owned()
        if not controller:IsValid() then return false end
        local current = controller.Pawn
        if current and current:IsValid() and not helpers.same(current, pawn) then return false end
        local character = combat:GetCharacter()
        return controller:IsSuspect() == true
            and controller:IsSWAT() == false
            and helpers.same(combat:GetOwningController(), controller)
            and (not character or not character:IsValid() or helpers.same(character, pawn))
    end
    -- Use the strongest disruption once, within the remaining shot cone budget
    local fraction = telemetry.readField(
        "weapon handling",
        handlingFraction,
        controller,
        pawn,
        npc,
        weapon,
        target
    ) or 0
    percent = percent + (tuning.maxCone - percent) * fraction
    responseField(npc, combat, cone, percent, owned, weapon, fraction)
    if npc.retired[cone] then return "write rejected" end
    if not helpers.attempt(reconsiderCover, controller, pawn, npc, combat, owned) then
        clearResponse(npc, cover)
    end
    return false
end

local function settleMatches(target)
    local duration = target:GetRequiredTrackingTime()
    return helpers.finite(duration) and duration == target.RequiredTimeTrackingTarget
end

local function trackingMatches(target, prior)
    local duration = target:GetLastKnownTrackingTimeConfig()
    return helpers.finite(duration)
        and duration > 0
        and duration <= 120
        and (duration == target.LastKnownTrackingTime or (prior and duration == prior.base))
end

local function responsiveness(controller, pawn, npc)
    local state = npc.shadow
    if
        not channel.adaptive
        or not metrics.ready
        or not state
        or state.role ~= npc.role
        or (npc.role == "civilian" and not state.help)
        or (npc.role ~= "civilian" and not state.turn)
        or not channel.accepts(npc)
        or npc.eligible == false
    then
        return false
    end
    local ready, combat = eligibility.canReact(controller, pawn, npc.role, true)
    if
        not ready
        or pawn:IsPlayingRootMotionFromMontage() ~= false
        or pawn:IsPlayingCarryAnims() ~= false
    then
        return false
    end
    local officer = npc.role == "swat"
    if officer and npc.officerKind ~= "squad" then return false end
    local stage = not officer and eligibility.encounterStage(controller, pawn, combat)
    local searching = false
    if state.combatTiming then
        if
            npc.role ~= "suspect"
            or npc.eligible ~= true
            or not eligibility.freeToAim(controller, pawn)
            or (stage ~= "combat" and not (stage == "alert" and npc.inSight == true))
        then
            return false
        end
    elseif npc.role == "suspect" and (stage == "combat" or (stage == "alert" and npc.inSight)) then
        return false
    elseif not officer and stage ~= "combat" and not npc.inSight and not npc.hesitating then
        local response = npc.pending or npc.response
        searching = (stage == "suspicious" or stage == "alert")
            and npc.inSight == false
            and npc.eligible == true
            and response
            and response.first == response.last
            and state.decision == response.first
            and (helpers.elapsed(response) or math.huge) <= 3
        if not searching then return false end
    end
    npc.retired = npc.retired or {}
    local function owned(restoring)
        if not controller:IsValid() then return false end
        -- An unpossessed controller can still own its original targeting component
        if restoring then
            local current = controller.Pawn
            if not current or not current:IsValid() then return true end
        end
        return pawn:IsValid() and helpers.possesses(controller, pawn)
    end
    if not owned() then return false end
    if not npc.key then npc.key = helpers.pawnKey(pawn) end
    local target = npc.role ~= "civilian" and helpers.attempt(targeting, controller)
    if state.combatTiming then
        local reason = helpers.attempt(aim, controller, pawn, npc, state.cone, target)
        if reason ~= false then
            clearResponse(npc, cone)
            clearResponse(npc, cover)
        end
        --@debug
        if HFHealth and reason ~= false and not npc.retired[cone] then
            npc.coneReason = reason or "binding error"
        end
        --@end
    else
        clearResponse(npc, cone)
        clearResponse(npc, cover)
    end
    local help = npc.helpAction
    if
        not state.help
        or not help
        or not help:IsValid()
        or not helpers.same(help.OwningController, controller)
    then
        clearResponse(npc, "CallForHelpCoolDownDuration")
    elseif
        not officer
        and not npc.retired.CallForHelpCoolDownDuration
        and (
            state.help ~= 0
            or (edits.responses[npc] and edits.responses[npc].CallForHelpCoolDownDuration)
        )
    then
        local duration = helpers.attempt(
            function() return controller.CallForHelpCoolDownDuration end
        )
        if helpers.finite(duration) and duration > 0 and duration <= 120 then
            responseField(npc, controller, "CallForHelpCoolDownDuration", state.help, owned)
        else
            unavailable(npc, "CallForHelpCoolDownDuration")
        end
    end
    if npc.role == "civilian" then
        if
            state.orient
            and (npc.inSight or searching)
            and (
                (pawn.bIsMoving == false and pawn.bIsFleeing == false)
                or (
                    eligibility.civilianTravel(controller, pawn)
                    and controller:GetActivityQueueCount() == 0
                )
            )
        then
            responseField(npc, pawn, "FocusTurnSpeed", state.orient, owned)
        else
            clearResponse(npc, "FocusTurnSpeed")
        end
        return true
    end
    responseField(npc, pawn, "FocusTurnSpeed", state.turn, owned)
    if searching then
        clearResponse(npc, "TurnDegreesPerSecond")
        clearResponse(npc, "RequiredTimeTrackingTarget")
        clearResponse(npc, "LastKnownTrackingTime")
        return true
    end
    responseField(npc, pawn, "TurnDegreesPerSecond", state.turn, owned)
    local function tracking(restoring)
        return owned(restoring)
            and target:IsValid()
            and helpers.same(target:GetOwner(), controller)
            and helpers.same(controller.TargetingComponent, target)
    end
    local changes = edits.responses[npc]
    if state.settle ~= 0 or (changes and changes.RequiredTimeTrackingTarget) then
        if target and helpers.attempt(settleMatches, target) then
            local prior = changes and changes.RequiredTimeTrackingTarget
            responseField(npc, target, "RequiredTimeTrackingTarget", state.settle, tracking)
            local change = edits.responses[npc] and edits.responses[npc].RequiredTimeTrackingTarget
            if change and prior ~= change and not helpers.attempt(settleMatches, target) then
                unavailable(npc, "RequiredTimeTrackingTarget")
            end
        else
            unavailable(npc, "RequiredTimeTrackingTarget")
        end
    end
    local prior = changes and changes.LastKnownTrackingTime
    if
        state.tracking
        and not npc.retired.LastKnownTrackingTime
        and (state.tracking < 0 or prior)
    then
        if target and helpers.attempt(trackingMatches, target, prior) then
            responseField(npc, target, "LastKnownTrackingTime", state.tracking, tracking)
        else
            unavailable(npc, "LastKnownTrackingTime")
        end
    end
    return true
end

return {
    clearResponse = clearResponse,
    recoverResponse = recoverResponse,
    responseField = responseField, --@reference
    responsiveness = responsiveness,
    combatOwner = combatOwner, --@debug
    visibleTarget = visibleTarget, --@debug
}
