local life = require("core/session")
local channel = life.channel
local tuning = require("npc/tuning")
local helpers = require("core/helpers")
local telemetry = require("core/telemetry")
local eligibility = require("npc/eligibility")
local expressionOps = require("npc/expressions")
local metrics = telemetry.metrics

local function applyStress(pawn, npc, before, amount, source, proposal)
    expressionOps.mute(npc, 3, "hesitation", "flight", "afraidFace", "distressFace")
    local ok, err = pcall(function()
        if amount > 0 then
            pawn:IncreaseStress(amount)
        else
            pawn:DecreaseStress(-amount)
        end
    end)
    local after = helpers.attempt(function()
        if pawn:IsValid() then return pawn.Stress end
    end)
    if not helpers.finite(after) then after = nil end
    local confirmed = ok
        and after ~= nil
        and after >= 0
        and (after - before) * amount > 0
        and math.abs(after - before) <= math.abs(amount) + 0.00001
    telemetry.interventionResult(npc, source .. " stress", ok, before, after, confirmed)
    telemetry.emit(
        "stressAdjustment",
        string.format(
            ",\"id\":%d,\"role\":\"%s\",\"source\":\"%s\",\"proposalSeq\":%s,\"originalStress\":%s,\"requestedDelta\":%s,\"observedStress\":%s,\"observedDelta\":%s,\"callOk\":%s,\"confirmed\":%s",
            npc.id,
            npc.role,
            source,
            helpers.number(proposal),
            helpers.number(before),
            helpers.number(amount),
            helpers.number(after),
            helpers.number(after and after - before),
            tostring(ok),
            tostring(confirmed)
        )
            .. ",\"trialSeq\":"
            .. helpers.number(source == "restore" and npc.trialSeq)
            .. ",\"unchanged\":"
            .. tostring(after == before)
    )
    if after == nil or after ~= before then
        npc.adjustment = { seq = life.sequence, stress = after, source = source }
    end
    if not ok then print("[Human Factor] " .. tostring(err) .. "\n") end
    return ok, after, confirmed
end

local function recoveryAmount(stress, arousal, drop, factor, spent)
    -- Near zero, dividing by arousal exaggerates small drops
    local fraction = math.max(0, drop) / math.max(0.15, arousal)
    return math.min(
        stress * fraction * factor,
        tuning.stressStep,
        stress * tuning.stressFraction,
        tuning.stressBudget - spent
    )
end

local function recovery(controller, pawn, npc, stress)
    local state = npc.shadow
    if
        not state
        or not state.tick
        or not state.decision
        or state.role ~= npc.role
        or not npc.response
        or not npc.response.direct
        or state.decision ~= npc.pendingDecision
        or npc.manual --@debug
        or npc.blocked
        or npc.inSight ~= false
        or npc.expression ~= false
        or (state.decision == npc.usedDecision and npc.recoveries >= 3)
    then
        return
    end
    local pulse = state.tick
    state.tick = nil
    local prior = npc.baseline
    if
        prior
        and pulse.started
        and pulse.started >= prior.time
        and pulse.started - prior.time < 1
    then
        return
    end
    if not pulse.started then
        npc.baseline = nil
        return
    end
    npc.baseline = {
        time = pulse.started,
        arousal = state.arousal,
        profile = state.profile,
        token = pulse.token,
        decision = state.decision,
    }
    if
        not prior
        or prior.token ~= pulse.token
        or prior.profile ~= state.profile
        or prior.decision ~= state.decision
    then
        return
    end
    local elapsed = pulse.started - prior.time
    if elapsed < 1 or elapsed > 3 or life.gameSeconds < (npc.nextRecovery or 0) then return end
    if not metrics.ready or not helpers.finite(stress) or stress <= 0 then return end
    if
        not telemetry.readField(
            "recovery eligibility",
            eligibility.canReact,
            controller,
            pawn,
            npc.role
        )
    then
        return
    end
    -- Falling arousal doesn't mean the stimulus has ended
    local quiet = npc.quiet
    if not helpers.finite(quiet) or quiet < 6 or pawn:IsHesitating() ~= false then return end

    local drop = prior.arousal - state.arousal
    local amount = recoveryAmount(stress, prior.arousal, drop, state.factor, npc.spent or 0)
    if amount < 0.0001 then return end
    npc.proposal = "stress " .. helpers.display(-amount) --@debug
    telemetry.emit(
        "stressProposal",
        string.format(
            ",\"id\":%d,\"role\":\"%s\",\"mode\":\"%s\",\"tickSeq\":%d,\"decisionSeq\":%d,\"recoveryFactor\":%s,\"profile\":\"%s\",\"arousalDrop\":%s,\"originalStress\":%s,\"requestedDelta\":%s",
            npc.id,
            npc.role,
            channel.mode(),
            pulse.seq,
            state.decision,
            helpers.number(state.factor),
            state.profile,
            helpers.number(drop),
            helpers.number(stress),
            helpers.number(-amount)
        )
            .. ",\"frameSeq\":"
            .. state.frameSeq
    )
    npc.recoveries = state.decision == npc.usedDecision and npc.recoveries + 1 or 1
    npc.usedDecision = state.decision
    local frame = channel.incoming
    if channel.adaptive then
        if
            not metrics.ready
            or not frame
            or frame.token ~= pulse.token
            or frame.session ~= pulse.session
            or frame.seq < pulse.seq
            or frame.states[npc.id] ~= state
            or os.time() - pulse.time > 2
            or pawn.Stress ~= stress
        then
            return
        end
        npc.spent = (npc.spent or 0) + amount
        local _, _, confirmed = applyStress(pawn, npc, stress, -amount, "adaptive", life.sequence)
        if not confirmed then
            npc.blocked = true
            print(
                "[Human Factor] Adaptive stopped for "
                    .. npc.role
                    .. " #"
                    .. npc.id
                    .. " — unexpected stress result\n"
            )
        end
    end
    npc.nextRecovery = life.gameSeconds + 6
end

return {
    applyStress = applyStress,
    recovery = recovery,
}
