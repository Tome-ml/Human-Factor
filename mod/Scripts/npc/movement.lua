local life = require("core/session")
local channel = life.channel
local navigation = require("swat/navigation")
local helpers = require("core/helpers")
local telemetry = require("core/telemetry")
local eligibility = require("npc/eligibility")
local expressionOps = require("npc/expressions")
local archetypeInfo = require("npc/archetypes")
local restoration = require("npc/restoration")
local interventions = require("npc/interventions")
local metrics = telemetry.metrics
local edits = restoration.edits

local function release(npc, final)
    if final and npc.restoreTrial then npc.restoreTrial() end --@debug
    -- Final release leaves no chance to retry
    for _ = 1, final and 2 or 1 do
        interventions.clearResponse(npc)
        restoration.releaseLimit(npc, false)
        restoration.releaseLimit(npc, true)
    end
    if final then
        edits.responses[npc], edits.limits[npc], edits.cowers[npc] = nil, nil, nil
    end
end

local function releaseAll(final)
    navigation.cancel()
    for _, changes in pairs(edits) do
        for npc in pairs(changes) do
            release(npc, final)
            if edits.responses[npc] then interventions.clearResponse(npc) end
        end
    end
    for _, entry in pairs(life.previous) do
        if entry.npc.restoreTrial then entry.npc.restoreTrial() end --@debug
        entry.npc.probe, entry.npc.cleanSince = nil, nil
        restoration.checkPose(entry.npc)
    end
end

local function applyLimit(changes, npc, controller, change)
    change.start, change.held = life.gameSeconds, 0
    change.shadow = not channel.adaptive
    if change.shadow then
        changes[npc] = change
        return
    end
    local target, field = change.object, change.field
    local base, value, key = change.base, change.value, change.key
    if not target:IsValid() or target:HasAnyFlags(helpers.templates) then return end
    local pawn = changes == edits.cowers and target or restoration.movementOwner(target)
    if
        not pawn
        or not helpers.possesses(controller, pawn)
        or helpers.pawnKey(pawn) ~= npc.key
        or ModRef:GetSharedVariable(key) ~= nil
        or target[field] ~= base
    then
        return
    end
    local marker = string.format("%.17g %.17g", base, value)
    ModRef:SetSharedVariable(key, marker)
    change.marker, changes[npc] = marker, change
    local ok = pcall(function() target[field] = value end)
    local after = helpers.attempt(function() return target[field] end)
    if after ~= value or (not ok and after == base) then
        -- Rollback could overwrite an engine update
        if ModRef:GetSharedVariable(key) == marker then
            local unresolved = after ~= base and ("?" .. marker .. " " .. helpers.number(after))
            ModRef:SetSharedVariable(key, unresolved or nil)
        end
        changes[npc] = nil
    end
    return ok, after, ok and after == value
end

local function cowerDuration(controller, pawn, npc, now)
    local state, frame = npc.shadow, channel.incoming
    if
        npc.cowerRetired
        or not npc.cowerCount
        or npc.cowerCount < 1
        or not now
        or not state
        or not state.cower
        or state.role ~= "civilian"
        or npc.fresh
        or state.decision ~= npc.pendingDecision
        or not metrics.ready
        or not channel.accepts(npc)
        or pawn.bIsFleeing ~= false
        or not eligibility.canReact(controller, pawn, npc.role)
        or archetypeInfo.cowerCount(pawn) == 0
    then
        return false
    end
    local base = pawn.CivilianCowerActivityDuration
    local active = edits.cowers[npc]
    if active then
        if base ~= (active.shadow and active.base or active.value) then
            if not active.shadow then npc.cowerRetired = true end
            return false
        end
        active.held = helpers.elapsed(active)
        return helpers.same(active.object, pawn)
            and active.decision == state.decision
            and pawn.bIsMoving == false
            and now < active.expires
    end
    if
        not npc.hesitating
        or pawn.bIsMoving ~= false
        or npc.cowerDecision == state.decision
        or now < (npc.cowerUntil or 0)
        or state.cower == 0
        or not helpers.finite(base)
        or base < 1
        or base > 60
    then
        return false
    end
    local duration = restoration.scaledFloat(base, state.cower)
    if duration == base then return false end
    npc.cowerDecision, npc.cowerUntil = state.decision, now + 12
    npc.proposal = "cower duration " .. helpers.display(duration) .. "s" --@debug
    telemetry.emit(
        "reactionProposal",
        string.format(
            ",\"id\":%d,\"role\":\"civilian\",\"mode\":\"%s\",\"decisionSeq\":%d,\"cowerDuration\":%s",
            npc.id,
            channel.mode(),
            state.decision,
            helpers.number(duration)
        )
            .. ",\"original\":"
            .. helpers.number(base)
            .. ",\"frameSeq\":"
            .. state.frameSeq
    )
    if not metrics.ready or frame ~= channel.incoming then return false end
    local proposal = life.sequence
    local ok, after, confirmed = applyLimit(edits.cowers, npc, controller, {
        object = pawn,
        field = "CivilianCowerActivityDuration",
        key = "HumanFactor.Cower." .. npc.key,
        base = base,
        value = duration,
        decision = state.decision,
        expires = now + 8,
        proposal = proposal,
    })
    if ok == nil then return not channel.adaptive end
    if confirmed then
        expressionOps.mute(npc, 8, "hesitation")
    else
        npc.cowerRetired = true
    end
    telemetry.interventionResult(npc, "cower duration", ok, base, after, confirmed)
    telemetry.emit(
        "reactionAttempt",
        string.format(
            ",\"id\":%d,\"proposalSeq\":%d,\"action\":\"cowerDuration\",\"callOk\":%s,\"before\":%s,\"after\":%s,\"confirmed\":%s",
            npc.id,
            proposal,
            tostring(ok),
            helpers.number(base),
            helpers.number(after),
            tostring(confirmed)
        )
            .. ",\"unchanged\":"
            .. tostring(after == base)
    )
    return confirmed
end

local function paceNote(role, reason)
    local key = role .. " pace: " .. reason
    if not metrics.reported[key] then
        metrics.reported[key] = true
        print("[Human Factor] " .. key .. "\n")
    end
    return false
end

local function walking(controller, pawn)
    if
        pawn.bMovementLocked ~= false
        or pawn.bIsWaiting ~= false
        or controller:GetActivityQueueCount() ~= 0
        or controller:GetMoveStatus() ~= 3
        or pawn.bIsMoving ~= true
        or controller:IsMoving() ~= true
    then
        return false
    end
    local activity = controller.CurrentActivity
    return activity
        and activity:IsValid()
        and helpers.ownsActivity(activity, controller, pawn)
        and activity:GetActivityStatus() == 2
        and activity:IsNoMoveActivity() == false
        and activity:IsActivityPaused() == false
        and helpers.same(activity, controller:GetFallinActivity())
end

local function modulate(controller, pawn, npc, yielding, now)
    if npc.officerKind ~= "squad" or npc.paceRetired then return false end
    local state, frame = npc.shadow, channel.incoming
    if
        not now
        or not metrics.ready
        or not state
        or not state.pace
        or state.role ~= npc.role
        or not channel.accepts(npc)
        or npc.fresh
    then
        return false
    end
    if not yielding then
        npc.spacingCandidate, npc.clearSpace = nil, npc.clearSpace or now
        if now - npc.clearSpace >= 5 then npc.yieldEpisode = nil end
        return false
    end
    npc.clearSpace = nil
    if npc.spacingCandidate ~= npc.activity then
        npc.spacingCandidate = npc.activity
        telemetry.emit(
            "spacingCandidate",
            ",\"id\":"
                .. npc.id
                .. ",\"context\":"
                .. helpers.quote(yielding)
                .. ",\"frameSeq\":"
                .. frame.seq
        )
    end
    local context, percent = yielding, state.pace
    if context == "task spacing" or context == "player spacing" then
        percent = math.min(19, percent + 4)
    end
    if percent < 3 then return false end
    if
        not eligibility.canReact(controller, pawn, npc.role)
        or pawn:IsActiveForMovement() ~= true
        or pawn.bIsCrouched ~= false
        or pawn:IsPlayingRootMotionFromMontage() ~= false
        or pawn:IsPlayingCarryAnims() ~= false
    then
        return paceNote(npc.role, "native state excludes movement")
    end
    if not walking(controller, pawn) then return paceNote(npc.role, "no active movement") end
    local move = pawn.CharacterMovement
    if
        not move:IsValid()
        or move:HasAnyFlags(helpers.templates)
        or not helpers.same(restoration.movementOwner(move), pawn)
    then
        return paceNote(npc.role, "no owned movement component")
    end
    local mode = move.MovementMode
    if mode ~= 1 and mode ~= 2 then return paceNote(npc.role, "outside walking modes") end
    local field = "MaxWalkSpeed"
    local base = move[field]
    if not helpers.finite(base) or base < 1 or base > 10000 then return false end
    local limit = edits.limits[npc]
    if not helpers.same(controller.CurrentActivity, npc.activity) then return false end
    local episode = npc.activity:GetAddress()
    if limit then
        local expected = limit.shadow and limit.base or limit.value
        if not helpers.same(move, limit.object) or base ~= expected then
            npc.paceRetired = true
            return false
        end
        limit.held = helpers.elapsed(limit)
        if limit.context ~= context or limit.episode ~= episode then return false end
        if not limit.shadow and not limit.persisted and limit.held and limit.held > 0 then
            limit.persisted = true
            telemetry.emit("paceHeld", ",\"id\":" .. npc.id .. restoration.persistence(limit))
        end
        return now - limit.start < 2
    elseif npc.yieldEpisode == episode or now < (npc.yieldUntil or 0) then
        return false
    end
    -- Engine floats store sixteenths exactly
    local cap = math.floor(base * (1 - percent / 100) * 16) / 16
    npc.proposal = string.format("%s  %s -%d%%", context, field, percent) --@debug
    telemetry.emit(
        "paceProposal",
        string.format(
            ",\"id\":%d,\"role\":\"%s\",\"mode\":\"%s\",\"decisionSeq\":%s,\"context\":\"%s\",\"original\":%s,\"cap\":%s",
            npc.id,
            npc.role,
            channel.mode(),
            helpers.number(state.decision),
            context,
            helpers.number(base),
            helpers.number(cap)
        )
            .. ",\"field\":\""
            .. field
            .. "\",\"frameSeq\":"
            .. state.frameSeq
    )
    npc.yieldUntil, npc.yieldEpisode = now + 3, episode
    if not metrics.ready or frame ~= channel.incoming then return false end
    local proposal = life.sequence
    local ok, after, confirmed = applyLimit(edits.limits, npc, controller, {
        object = move,
        field = field,
        key = "HumanFactor.Pace." .. npc.key,
        base = base,
        value = cap,
        context = context,
        episode = episode,
        proposal = proposal,
    })
    if ok == nil then return not channel.adaptive end
    if not confirmed then npc.paceRetired = true end
    telemetry.interventionResult(npc, field, ok, base, after, confirmed)
    telemetry.emit(
        "paceAttempt",
        string.format(
            ",\"id\":%d,\"proposalSeq\":%d,\"after\":%s,\"callOk\":%s,\"confirmed\":%s",
            npc.id,
            proposal,
            helpers.number(after),
            tostring(ok),
            tostring(confirmed)
        )
            .. ",\"unchanged\":"
            .. tostring(after == base)
    )
    return confirmed
end

return {
    cowerDuration = cowerDuration,
    modulate = modulate,
    release = release,
    releaseAll = releaseAll,
}
