local life = require("core/session")
local channel = life.channel
local UEHelpers = require("UEHelpers")
local tuning = require("npc/tuning")
local helpers = require("core/helpers")
local telemetry = require("core/telemetry")
local eligibility = require("npc/eligibility")
local metrics = telemetry.metrics

local function mute(npc, seconds, ...)
    npc.muted = npc.muted or {}
    local untilTime = life.gameSeconds + seconds
    for i = 1, select("#", ...) do
        local cue = select(i, ...)
        npc.muted[cue] = math.max(npc.muted[cue] or 0, untilTime)
    end
end

local function canTransmit(npc, cue)
    return not npc.muted or (npc.muted[cue] or 0) <= life.gameSeconds
end

local function awaitResponse(npc, firstDirect)
    npc.requiredSeq = life.sequence
    if npc.eligible and not npc.probe and npc.role ~= "swat" then
        life.refreshForecast, npc.refreshForecast = true, true
    end
    -- A sighting in the following poll can update the decision during a live command
    local prior = npc.pending or npc.response
    if
        npc.recent
        and npc.pressure
        and prior
        and prior.direct
        and npc.pressure >= prior.first
        and npc.pressure <= prior.last
        and (helpers.elapsed(prior) or math.huge) <= 2
    then
        prior.last = life.sequence
        npc.pending = prior
        return
    end
    npc.pending = {
        first = firstDirect or life.sequence,
        last = life.sequence,
        time = os.time(),
        started = life.gameSeconds,
        direct = firstDirect ~= nil,
    }
end

-- Only the controller property confirms the active component
local function currentMorale(controller, pawn, expected)
    local component, source = helpers.moraleComponent(controller, pawn)
    if component and source == "property" and helpers.same(component, expected) then
        return component:GetMorale()
    end
end

local function disadvantage(controller, pawn)
    local sight = life.sightCache and life.sightCache[controller:GetAddress()]
    if not sight or not sight.officers or not helpers.same(sight.pawn, pawn) then return 0 end
    local officers, close = 0, false
    for _, actor in pairs(sight.officers) do
        if actor:IsValid() and helpers.same(actor:GetWorld(), pawn:GetWorld()) then
            officers = officers + 1
            local cm = pawn:GetDistanceTo(actor)
            if helpers.finite(cm) and cm >= 0 and cm <= 600 then close = true end
        end
    end
    if officers == 0 then return 0 end
    local scale = close and 0.12 or 0
    if pawn.bAimingAtTarget == true then scale = scale - 0.15 end
    if helpers.finite(pawn.SuppressionAmount) and pawn.SuppressionAmount > 0 then
        scale = scale + 0.18
    end
    local target = controller.TargetingComponent
    if target and target:IsValid() and helpers.same(target:GetOwner(), controller) then
        local count, age = target:GetKnownFriendlyCount(), target:GetTimeSinceLastSeenFriendly()
        if count > 0 and age >= 0 and age <= 1 then
            scale = scale - 0.18
        elseif count == 0 and age >= 0 then
            scale = scale + (officers > 1 and 0.32 or 0.10)
        end
    end
    return scale
end

local function moraleAdjustment(controller, pawn, npc, state, morale, pressure, challenge, age)
    if state.willingness <= 0 or not state.pause then return 0 end
    -- Leave one poll inside the native two-second command window
    if challenge and (state.willingness < 0.12 or age * 1000 < math.min(1500, state.pause)) then
        return 0
    end
    if not challenge and pawn:IsHesitatingFor(state.pause / 1000) ~= true then return 0 end
    local scale = pressure and 1 or 0.75
    if challenge and npc.role == "suspect" then
        scale = scale + (helpers.attempt(disadvantage, controller, pawn) or 0)
    end
    return math.min(
        tuning.moraleStep * math.min(1, state.willingness * scale),
        tuning.moraleBudget - (npc.moraleSpent or 0),
        morale * 0.05,
        morale - 0.1
    )
end

local function express(controller, pawn, npc, component, morale, recent, transition)
    local state, pending = npc.shadow, npc.response
    if
        not pending
        or not state
        or not state.decision
        or state.role ~= npc.role
        or state.decision < pending.first
        or state.decision > pending.last
    then
        return
    end
    local frame, now = channel.incoming, os.time()
    if pending.started and not life.gameSeconds then return end
    local age = pending.started and life.gameSeconds - pending.started or now - pending.time
    if age < 0 then return end
    if age > 5 and not npc.hesitating and not transition then return end
    if not metrics.ready or not channel.accepts(npc) or now < pending.time then return end
    local safe = npc.eligible
    if safe == nil then
        safe = telemetry.readField(
            "reaction eligibility",
            eligibility.canReact,
            controller,
            pawn,
            npc.role,
            true
        )
    end
    if not safe then return end
    local opportunity = not npc.probe and ((age <= 3 and not pending.face) or transition)
    local face = opportunity
        and life.gameSeconds >= (npc.nextFace or 0)
        and telemetry.readField("current emotion", function() return pawn.CurrentEmotion end)
            == 0
    local amount = 0
    local pressure = recent == true
        and pending.direct
        and npc.pressure
        and npc.pressure >= pending.first
        and npc.pressure <= pending.last
    local combat, challenge
    if
        npc.role ~= "swat"
        and component
        and helpers.finite(morale)
        and not npc.probe
        and not pending.challenged
        and not npc.considered
        and not npc.moraleBlocked
        and npc.moraleOverride == false
        and life.gameSeconds >= (npc.nextMorale or 0)
        and morale > 0.1
        and morale <= 1
        and (pressure or (npc.inSight and npc.hesitating))
    then
        combat = eligibility.combatActivity(controller, pawn)
        challenge = pressure
            and age <= 2
            and (combat == false or (combat and npc.role == "suspect"))
            and npc.inSight
            and pawn.bIsMoving == false
        if
            (challenge or (combat == false and npc.hesitating))
            and pawn.bIsFleeing == false
            and (challenge or pawn:IsHesitating() == true)
            and helpers.attempt(currentMorale, controller, pawn, component) == morale
        then
            amount =
                moraleAdjustment(controller, pawn, npc, state, morale, pressure, challenge, age)
        end
    end
    local lowerMorale = amount >= 0.0001
    if not face and not lowerMorale then return end
    local input = lowerMorale and amount / tuning.maxMoraleRate
    --@debug
    npc.proposal = (face and helpers.faces[state.face] or "")
        .. (lowerMorale and " morale " .. helpers.display(-amount) or "")
    --@end
    telemetry.emit(
        "reactionProposal",
        string.format(
            ",\"id\":%d,\"role\":\"%s\",\"mode\":\"%s\",\"decisionSeq\":%d,\"face\":%s,\"blend\":%s,\"duration\":%s,\"moraleDelta\":%s,\"transition\":%s",
            npc.id,
            npc.role,
            channel.mode(),
            state.decision,
            helpers.number(face and state.face),
            helpers.number(face and state.blend),
            helpers.number(face and state.duration),
            helpers.number(lowerMorale and -amount),
            tostring(transition == true)
        )
            .. ",\"moraleInput\":"
            .. helpers.number(input)
            .. ",\"willingness\":"
            .. helpers.number(state.willingness)
            .. ",\"pauseMs\":"
            .. helpers.number(state.pause)
            .. ",\"frameSeq\":"
            .. state.frameSeq
    )
    local proposal = life.sequence
    if lowerMorale then
        pending.challenged = true
        if npc.hesitating then npc.considered = true end
    end
    if face then
        pending.face, pending.followed = state.face, transition == true
        npc.nextFace = life.gameSeconds + 3
    end
    if not channel.adaptive or not metrics.ready or channel.incoming ~= frame then return end
    local function result(action, ok, before, after, confirmed)
        telemetry.interventionResult(npc, action, ok, before, after, confirmed)
        telemetry.emit(
            "reactionAttempt",
            string.format(
                ",\"id\":%d,\"proposalSeq\":%d,\"action\":\"%s\",\"callOk\":%s,\"before\":%s,\"after\":%s,\"confirmed\":%s",
                npc.id,
                proposal,
                action,
                tostring(ok),
                helpers.number(before),
                helpers.number(after),
                tostring(confirmed == true)
            )
                .. ",\"unchanged\":"
                .. tostring(after ~= nil and before == after)
        )
    end
    if face and pawn.CurrentEmotion == 0 then
        if state.face == 4 then mute(npc, 3, "afraidFace") end
        if state.face == 3 then mute(npc, 3, "distressFace") end
        local ok = pcall(function()
            pawn:Multicast_ChangeFaceEmotion(state.face, state.duration, state.blend, 0.5, 0)
        end)
        local after = helpers.attempt(function()
            if pawn:IsValid() then return pawn.CurrentEmotion end
        end)
        local confirmed = ok and after == state.face
        result("face", ok, 0, after, confirmed)
        if confirmed then
            npc.pose = {
                face = after,
                requested = state.duration,
                blend = state.blend,
                start = life.gameSeconds,
                held = 0,
                proposal = proposal,
                override = helpers.attempt(function() return pawn.FacialAnimationOverrideTime end),
                target = helpers.attempt(function() return pawn.FacialAnimationBlendTarget end),
            }
        end
    end
    if
        lowerMorale
        and metrics.ready
        and channel.incoming == frame
        and telemetry.readField("cooperation eligibility", function()
            if currentMorale(controller, pawn, component) ~= morale then return false end
            local active = eligibility.combatActivity(controller, pawn)
            if active ~= combat then return false end
            if active and not eligibility.freeToAim(controller, pawn) then return false end
            if not eligibility.canReact(controller, pawn, npc.role, challenge, active) then
                return false
            end
            if challenge then return pawn:WasRecentlyYelledAt(2.0) end
            return pawn:IsHesitating() == true
        end)
    then
        local reason = telemetry.readField(
            "cooperation reason",
            UEHelpers.FindOrAddFName,
            helpers.cooperationReason
        )
        if not reason or reason:ToString() ~= helpers.cooperationReason then return end
        npc.nextMorale = life.gameSeconds + 6
        local ok = pcall(function() component:LowerMoraleOnCharacter(pawn, input, reason) end)
        mute(npc, 6, "hesitation", "surrenderAnimation", "cooperation", "flight")
        local after = helpers.attempt(currentMorale, controller, pawn, component)
        local confirmed = ok
            and helpers.finite(after)
            and after >= 0.1 - 1e-6
            and morale - after >= input * tuning.minMoraleRate - 1e-6
            and morale - after <= amount + 1e-6
        if confirmed then
            npc.moraleSpent = (npc.moraleSpent or 0) + morale - after
            npc.moraleCheck = proposal
        end
        npc.moraleBlocked = not confirmed
        result("morale", ok, morale, after, confirmed)
    end
end

local function expression(pawn, npc)
    if pawn:IsDeadOrUnconscious() ~= false or pawn:IsIncapacitated() ~= false then return end
    local anim, fleeing = pawn.bIsPlayingSurrenderAnim, pawn.bIsFleeing
    if anim == true then return "surrenderAnimation" end
    if fleeing == true then
        if helpers.groundSpeed(pawn) > 0 then return "flight" end
        return "paused"
    end
    if anim ~= false or fleeing ~= false then return end
    if pawn:IsSurrendered() == true or pawn:IsComplying() == true then
        if
            pawn:IsSurrenderComplete() == true
            and pawn.bIsFakeSurrender == false
            and pawn:IsBeingArrested() == false
        then
            return "cooperation"
        end
        return "paused"
    end
    local face = pawn.CurrentEmotion
    if (face == 3 or face == 4) and npc.pose and npc.pose.face == face then return "paused" end
    if face == 4 then return "afraidFace" end
    if face == 2 or face == 3 then return "distressFace" end
    if npc.hesitating and pawn.bIsMoving == false and pawn:IsHesitatingFor(0.5) == true then
        return pawn:IsHesitatingFor(2) and "stillHesitation" or "hesitation"
    end
    return false
end

return {
    awaitResponse = awaitResponse,
    canTransmit = canTransmit,
    express = express,
    expression = expression,
    mute = mute,
}
