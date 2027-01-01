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
    local delta = after and after - before
    local confirmed = ok
        and delta ~= nil
        and after >= 0
        and delta * amount > 0
        and math.abs(delta) <= math.abs(amount) + 0.00001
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
            helpers.number(delta),
            tostring(ok),
            tostring(confirmed)
        )
            .. ",\"trialSeq\":" --@debug
            .. helpers.number(source == "restore" and npc.trialSeq) --@debug
            .. ",\"unchanged\":"
            .. tostring(after == before)
    )
    if after ~= before then
        npc.adjustment = { seq = life.sequence, stress = after, source = source }
    end
    if not ok then print("[Human Factor] " .. tostring(err) .. "\n") end
    return ok, after, confirmed
end

local function recoveryAmount(stress, arousal, drop, factor, spent)
    -- Dividing by low arousal amplifies small drops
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
        or npc.recoveryBlocked
        or npc.inSight ~= false
        or npc.expression ~= false
        or (state.decision == npc.usedDecision and npc.recoveries >= 3)
    then
        return
    end
    local pulse = state.tick
    state.tick = nil
    if not pulse.started then
        npc.baseline = nil
        return
    end
    local prior = npc.baseline
    local elapsed = prior and pulse.started - prior.time
    if elapsed and elapsed >= 0 and elapsed < 1 then return end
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
    -- Arousal can fall during exposure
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
            npc.recoveryBlocked = true
            print(
                "[Human Factor] Stress recovery stopped for "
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
    applyStress = applyStress, --@debug
    recovery = recovery,
}
