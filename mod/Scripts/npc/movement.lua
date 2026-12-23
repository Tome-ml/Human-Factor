local life = require("core/session")
local channel = life.channel
local navigation = require("swat/navigation")
local tuning = require("npc/tuning")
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
    -- Restoration can't retry once we release the actor references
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
        entry.npc.probe, entry.npc.cleanSince = nil, nil
        restoration.checkPose(entry.npc)
    end
end

local function applyLimit(changes, npc, target, field, base, value)
    local key = changes[npc].key
    ModRef:SetSharedVariable(key, string.format("%.17g %.17g", base, value))
    local ok = pcall(function() target[field] = value end)
    local after = helpers.attempt(function() return target[field] end)
    if after ~= value or (not ok and after == base) then
        -- Restoring an unconfirmed write could overwrite an engine update
        local marker
        if after ~= base then
            marker = string.format("?%.17g %.17g %s", base, value, helpers.number(after))
        end
        ModRef:SetSharedVariable(key, marker)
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
        if base == active.expected then
            active.held = helpers.elapsed(active)
        elseif not active.shadow then
            npc.cowerRetired = true
        end
        return helpers.same(active.pawn, pawn)
            and active.decision == state.decision
            and pawn.bIsMoving == false
            and now < active.expires
            and base == active.expected
    end
    if
        not npc.hesitating
        or pawn.bIsMoving ~= false
        or npc.cowerDecision == state.decision
        or now < (npc.cowerUntil or 0)
        or math.abs(state.cower) < 3
        or not helpers.finite(base)
        or base < 1
        or base > 60
    then
        return false
    end
    local change = math.max(-tuning.maxCowerPercent, math.min(tuning.maxCowerPercent, state.cower))
    local duration = math.floor(base * (1 + change / 100) * 64 + 0.5) / 64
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
    local key = "HumanFactor.Cower." .. helpers.pawnKey(pawn)
    edits.cowers[npc] = {
        pawn = pawn,
        key = key,
        decision = state.decision,
        expires = now + 8,
        expected = channel.adaptive and duration or base,
        shadow = not channel.adaptive,
        proposal = life.sequence,
        start = life.gameSeconds,
        held = 0,
    }
    if not channel.adaptive then return true end
    local ok, after, confirmed =
        applyLimit(edits.cowers, npc, pawn, "CivilianCowerActivityDuration", base, duration)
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
            life.sequence,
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
    then
        return false
    end
    -- An active path doesn't guarantee the pawn is moving
    if
        controller:GetMoveStatus() ~= 3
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
        if not helpers.same(move, limit.move) or base ~= limit.cap then
            npc.paceRetired = true
            return false
        end
        limit.held = helpers.elapsed(limit)
        if limit.context ~= context or limit.episode ~= episode then return false end
        if not limit.shadow and not limit.persisted and limit.held and limit.held > 0 then
            limit.persisted = true
            telemetry.emit("paceHeld", ",\"id\":" .. npc.id .. restoration.persistence(limit))
        end
        return now - limit.since < 2
    elseif npc.yieldEpisode == episode or now < (npc.yieldUntil or 0) then
        return false
    end
    -- Sixteenths round-trip exactly through engine floats
    local cap = math.floor(base * (1 - percent / 100) * 16) / 16
    local key = "HumanFactor.Pace." .. helpers.pawnKey(pawn)
    --@debug
    npc.paceText = string.format("%s  %s -%d%%", context, field, percent)
    npc.proposal = npc.paceText
    --@end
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
    edits.limits[npc] = {
        move = move,
        since = now,
        key = key,
        cap = channel.adaptive and cap or base,
        context = context,
        episode = episode,
        shadow = not channel.adaptive,
        proposal = life.sequence,
        start = life.gameSeconds,
        held = 0,
    }
    if not channel.adaptive then return true end
    local ok, after, confirmed = applyLimit(edits.limits, npc, move, field, base, cap)
    if not confirmed then npc.paceRetired = true end
    telemetry.interventionResult(npc, field, ok, base, after, confirmed)
    telemetry.emit(
        "paceAttempt",
        string.format(
            ",\"id\":%d,\"proposalSeq\":%d,\"after\":%s,\"callOk\":%s,\"confirmed\":%s",
            npc.id,
            life.sequence,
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
