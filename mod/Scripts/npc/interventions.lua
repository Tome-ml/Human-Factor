local life = require("core/session")
local channel = life.channel
local helpers = require("core/helpers")
local telemetry = require("core/telemetry")
local eligibility = require("npc/eligibility")
local restoration = require("npc/restoration")
local metrics = telemetry.metrics
local edits = restoration.edits
local cone = "HFShotConeScale"
local bound

local function bindCone()
    if not HFCombatLayout or not HFCombatLayout() then return false end
    local path = "/Script/ReadyOrNot.BaseCombatActivity"
    local class = StaticFindObject(path)
    local anchor
    class:ForEachProperty(function(prop)
        if prop:GetFName():ToString() == "CoverLandmarkEvaluationCooldown" then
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
    if bound == nil then bound = helpers.attempt(bindCone) == true end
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
    local combat = controller:GetCombatActivity()
    if
        combat
        and combat:IsValid()
        and not combat:HasAnyFlags(helpers.templates)
        and combat:IsA("/Script/ReadyOrNot.BaseCombatActivity")
        and helpers.ownsActivity(combat, controller, pawn)
    then
        return combat, world
    end
end

local function clearResponse(npc, only)
    local changes = edits.responses[npc]
    if not changes or (only and not changes[only]) then return end
    for field, change in pairs(changes) do
        if not only or only == field then
            local result = helpers.attempt(function()
                local object = change.object
                if not object:IsValid() or object:HasAnyFlags(helpers.templates) then
                    return "expired"
                end
                if object[field] ~= change.value then return "native override" end
                if not change.owned() then return "owner changed" end
                object[field] = change.base
                return object[field] == change.base and "restored" or "restore failed"
            end)
            if not result or result == "restore failed" then
                npc.retired[field] = true
                if not change.retried then
                    change.retried = true
                    goto continue
                end
            end
            telemetry.emit(
                "responseEnd",
                ",\"id\":"
                    .. npc.id
                    .. ",\"field\":\""
                    .. field
                    .. "\",\"result\":\""
                    .. (result or "unavailable")
                    .. "\",\"proposalSeq\":"
                    .. change.seq
                    .. ",\"samples\":"
                    .. change.samples
            )
            if HFHealth and field == cone then npc.coneReason = result or "unavailable" end --@debug
            if result ~= "restored" then
                npc.retired[field], npc.lasting = true, true
            end
            if result == "restored" or result == "native override" or result == "expired" then
                ModRef:SetSharedVariable(change.key, nil)
            end
            changes[field] = nil
            ::continue::
        end
    end
    if not next(changes) then edits.responses[npc] = nil end
end

local function recoverResponse(controller, pawn, npc)
    if not helpers.possesses(controller, pawn) then return false end
    local function recover(object, field)
        local key = "HumanFactor.Response." .. helpers.pawnKey(object) .. "." .. field
        local saved = ModRef:GetSharedVariable(key)
        if not saved then return end
        local old, value, owner = saved:match("^(%S+) (%S+) (.+)$")
        if
            saved:sub(1, 1) == "?"
            or owner ~= helpers.pawnKey(pawn)
            or not helpers.finite(tonumber(old))
            or not helpers.finite(tonumber(value))
        then
            npc.retired = npc.retired or {}
            npc.retired[field] = true
            return
        end
        if object[field] == tonumber(value) and not object:HasAnyFlags(helpers.templates) then
            object[field] = tonumber(old)
            assert(object[field] == tonumber(old), "response restoration failed")
        end
        ModRef:SetSharedVariable(key, nil)
    end
    if npc.role ~= "swat" then recover(controller, "CallForHelpCoolDownDuration") end
    recover(pawn, "FocusTurnSpeed")
    if npc.role == "civilian" then return true end
    recover(pawn, "TurnDegreesPerSecond")
    if npc.role == "suspect" then
        local combat = helpers.attempt(combatOwner, controller, pawn)
        if combat then recover(combat, cone) end
    end
    local target = controller.TargetingComponent
    if target and target:IsValid() and helpers.same(target:GetOwner(), controller) then
        recover(target, "RequiredTimeTrackingTarget")
        recover(target, "LastKnownTrackingTime")
    end
    return true
end

local function responseField(npc, object, field, percent, owned, weapon)
    if npc.retired[field] and edits.responses[npc] and edits.responses[npc][field] then
        return clearResponse(npc, field)
    end
    if npc.retired[field] or not owned() or object:HasAnyFlags(helpers.templates) then return end
    local changes = edits.responses[npc]
    local prior = changes and changes[field]
    local state = npc.shadow
    local timing = state.combatTiming and field ~= "CallForHelpCoolDownDuration"
    if math.abs(percent) < 3 then
        if not prior then return end
        percent = 0
    end
    local base = object[field]
    if prior then
        if not helpers.same(object, prior.object) or base ~= prior.value or not prior.owned() then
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
                ",\"id\":"
                    .. npc.id
                    .. ",\"proposalSeq\":"
                    .. prior.seq
                    .. ",\"field\":\""
                    .. field
                    .. "\",\"heldSeconds\":"
                    .. helpers.number(
                        life.gameSeconds and prior.started and life.gameSeconds - prior.started
                    )
            )
        end
        if
            (percent ~= 0 or timing)
            and (
                (percent ~= 0 and math.abs(percent - prior.percent) < 3)
                or not life.gameSeconds
                or not prior.nextChange
                or life.gameSeconds < prior.nextChange
            )
        then
            return
        end
        base = prior.base
    end
    if
        not channel.adaptive
        or not metrics.ready
        or not helpers.finite(base)
        or base <= 0
        or base > 100000
    then
        return
    end
    local start = prior and prior.percent or 0
    if timing then
        local step = weapon and 10 or 6
        percent = math.max(start - step, math.min(start + step, percent))
    end
    if percent == 0 then return clearResponse(npc, field) end
    local key = prior and prior.key
        or "HumanFactor.Response." .. helpers.pawnKey(object) .. "." .. field
    local value = math.floor(base * (1 + percent / 100) * 65536 + 0.5) / 65536
    if value <= 0 or value == object[field] then return end
    --@debug
    local detail = ""
    npc.proposal = field .. "  " .. helpers.display(value)
    if timing then
        detail = ",\"combatTiming\":true,\"previousPercent\":"
            .. start
            .. ",\"appliedPercent\":"
            .. percent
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
            .. detail --@debug
    )
    if not metrics.ready then return end
    local proposal = life.sequence
    local before = prior and prior.value or base
    local function saved(expected)
        return string.format("%.17g %.17g %s", base, expected, npc.key or helpers.pawnKey(object))
    end
    ModRef:SetSharedVariable(key, saved(value))
    local ok = pcall(function() object[field] = value end)
    local after = helpers.attempt(function() return object[field] end)
    local confirmed = ok
        and helpers.finite(after)
        and math.abs(after - value) <= math.max(1e-7, value * 1e-7)
    local ambiguous = not confirmed and after ~= before and after ~= value
    if ambiguous then
        ModRef:SetSharedVariable(key, "?" .. saved(value) .. " " .. helpers.number(after))
        if prior then
            changes[field] = nil
            if not next(changes) then edits.responses[npc] = nil end
        end
    elseif after == before and not confirmed then
        ModRef:SetSharedVariable(key, prior and saved(before) or nil)
    else
        if prior then
            telemetry.emit(
                "responseEnd",
                ",\"id\":"
                    .. npc.id
                    .. ",\"field\":\""
                    .. field
                    .. "\",\"result\":\"revised\",\"proposalSeq\":"
                    .. prior.seq
                    .. ",\"samples\":"
                    .. prior.samples
            )
        end
        changes = changes or {}
        edits.responses[npc] = changes
        local expected = confirmed and after or value
        changes[field] = {
            object = object,
            base = base,
            value = expected,
            owned = owned,
            started = life.gameSeconds,
            percent = percent,
            nextChange = life.gameSeconds and life.gameSeconds + (weapon and 1 or 4),
            weapon = weapon,
            samples = 0,
            seq = proposal,
            key = key,
        }
        if confirmed then ModRef:SetSharedVariable(key, saved(expected)) end
    end
    if HFHealth and field == cone then npc.coneReason, npc.coneRead = not confirmed and "write rejected" or nil, nil end --@debug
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

local function aim(controller, pawn, npc, percent)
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
    -- Combat activities can persist after weapon drops or unpossession
    local function owned()
        local character = combat:GetCharacter()
        return controller:IsValid()
            and controller:IsSuspect() == true
            and controller:IsSWAT() == false
            and helpers.same(combat:GetOwningController(), controller)
            and (not character or not character:IsValid() or helpers.same(character, pawn))
    end
    responseField(npc, combat, cone, percent, owned, weapon)
    if npc.retired[cone] then return "write rejected" end
    return false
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
        or not eligibility.canReact(controller, pawn, npc.role, true)
        or pawn:IsPlayingRootMotionFromMontage() ~= false
        or pawn:IsPlayingCarryAnims() ~= false
    then
        return false
    end
    local officer = npc.role == "swat"
    if officer and npc.officerKind ~= "squad" then return false end
    local stage = not officer and eligibility.encounterStage(controller, pawn)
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
        return false
    end
    npc.retired = npc.retired or {}
    local function owned()
        return controller:IsValid() and pawn:IsValid() and helpers.possesses(controller, pawn)
    end
    if not owned() then return false end
    if not npc.key then npc.key = helpers.pawnKey(pawn) end
    if state.combatTiming then
        local reason = helpers.attempt(aim, controller, pawn, npc, state.cone)
        if reason ~= false then clearResponse(npc, cone) end
        if HFHealth and reason ~= false and not npc.retired[cone] then npc.coneReason = reason or "binding error" end --@debug
    else
        clearResponse(npc, cone)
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
            math.abs(state.help) >= 3
            or (edits.responses[npc] and edits.responses[npc].CallForHelpCoolDownDuration)
        )
    then
        local duration = helpers.attempt(
            function() return controller.CallForHelpCoolDownDuration end
        )
        if helpers.finite(duration) and duration > 0 and duration <= 120 then
            responseField(npc, controller, "CallForHelpCoolDownDuration", state.help, owned)
        else
            npc.retired.CallForHelpCoolDownDuration = true
            clearResponse(npc, "CallForHelpCoolDownDuration")
        end
    end
    if npc.role == "civilian" then
        local moving = pawn.bIsMoving == true
            and eligibility.travelActivity(controller, pawn, controller.CurrentActivity)
            and controller:GetMoveStatus() == 3
            and controller:GetActivityQueueCount() == 0
        if
            state.orient
            and npc.inSight
            and pawn.bIsFleeing == false
            and (pawn.bIsMoving == false or moving)
        then
            responseField(npc, pawn, "FocusTurnSpeed", state.orient, owned)
        else
            clearResponse(npc, "FocusTurnSpeed")
        end
        return true
    end
    for _, field in ipairs({ "FocusTurnSpeed", "TurnDegreesPerSecond" }) do
        responseField(npc, pawn, field, state.turn, owned)
    end
    local target = controller.TargetingComponent
    local function tracking()
        return owned()
            and target:IsValid()
            and helpers.same(target:GetOwner(), controller)
            and helpers.same(controller.TargetingComponent, target)
    end
    local valid = target
        and target:IsValid()
        and not target:HasAnyFlags(helpers.templates)
        and tracking()
    local tracked = valid and target:GetRequiredTrackingTime() == target.RequiredTimeTrackingTarget
    if tracked then
        responseField(npc, target, "RequiredTimeTrackingTarget", state.settle, tracking)
        if state.combatTiming then
            tracked = target:GetRequiredTrackingTime() == target.RequiredTimeTrackingTarget
        end
    end
    if not tracked and edits.responses[npc] and edits.responses[npc].RequiredTimeTrackingTarget then
        npc.retired.RequiredTimeTrackingTarget = true
        clearResponse(npc, "RequiredTimeTrackingTarget")
    end
    local prior = edits.responses[npc] and edits.responses[npc].LastKnownTrackingTime
    if
        state.tracking
        and not npc.retired.LastKnownTrackingTime
        and (state.tracking <= -3 or prior)
    then
        local duration = valid
            and helpers.attempt(function() return target:GetLastKnownTrackingTimeConfig() end)
        if
            helpers.finite(duration)
            and duration > 0
            and duration <= 120
            and (duration == target.LastKnownTrackingTime or (prior and duration == prior.base))
        then
            if
                prior
                or (npc.trackingConfig == duration and npc.trackingOwner == target:GetAddress())
            then
                responseField(npc, target, "LastKnownTrackingTime", state.tracking, tracking)
            end
            npc.trackingConfig, npc.trackingOwner = duration, target:GetAddress()
        else
            npc.trackingConfig, npc.trackingOwner = nil, nil
            if prior then
                npc.retired.LastKnownTrackingTime = true
                clearResponse(npc, "LastKnownTrackingTime")
            end
        end
    end
    return true
end

return {
    clearResponse = clearResponse,
    recoverResponse = recoverResponse,
    responseField = responseField,
    responsiveness = responsiveness,
    combatOwner = combatOwner,
}
