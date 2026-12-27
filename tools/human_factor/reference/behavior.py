from zlib import crc32

from semblance import performance

from .observations import DUTIES


def expression(decision, traits, bias):
    e = decision.emotion
    a = decision.appraisal
    control = a.control
    alarm = e.fear * (0.5 + traits.caution) + e.distress * e.arousal
    alert = 0.06 * e.composure * (1 - decision.hesitation)
    face = max(
        (alert * (1 - 0.5 * bias), 5),
        (alarm * (1 + bias), 4),
        (e.distress * (1 - e.arousal), 3),
        (e.anger * (0.5 + traits.agency), 1),
    )[1]
    blend = 0.25 + 0.55 * min(1, 0.7 * e.arousal + 0.3 * (1 - control) + e.fear + e.distress)
    # FacialAnimationOverrideTime does not set pose duration
    duration = 0.6 + 1.4 * (0.6 * decision.hesitation + 0.4 * (1 - control)) * (
        1 - 0.5 * a.familiarity
    )
    willingness = decision.cooperation * (1 - decision.hesitation) * (1 - decision.avoidance)
    return face, blend, duration, willingness


def task_performance(mind, now, emotion, *, appraisal=None):
    return performance(
        mind.character.personality,
        mind.appraisal(now, emotion) if appraisal is None else appraisal,
        emotion,
        mind.practice,
        mind.resilience,
        mind.pressure,
        expectation=mind.strain if mind.decision else 0.0,
        body=mind.character.physiology,
    )


def combat_timing(mind, now, emotion, decision=None):
    if (
        mind.role != "suspect"
        or mind.protected
        or mind.eligible is not True
        or now > mind.valid_until
        or not (mind.stage == "combat" or (mind.stage == "alert" and now <= mind.contact_until))
    ):
        return None
    appraisal = decision.appraisal if decision is not None else None
    task = task_performance(mind, now, emotion, appraisal=appraisal)
    # Movement already reduces native accuracy
    cone = -1
    if mind.weapon_skill >= 0:
        if decision is None and mind.decision:
            decision = mind.current(now, emotion)
        preservation = decision.self_preservation if decision else 0.0
        load = (
            0.55 * task.load
            + 0.25 * (1 - task.attention_stability)
            + 0.20 * (1 - emotion.composure)
        )
        load = max(0.0, min(1.0, load * (1 + 0.2 * preservation)))
        cone = round(60 * load * load * (1 - 0.5 * mind.weapon_skill))
    reserve = (mind.practice - 0.5) * 0.10 + (mind.character.personality.agency - 0.5) * 0.06
    return dict(
        turn=max(-20, round(100 * reserve - 20 * (1 - task.motor_stability))),
        settle=min(38, round(36 * task.latency_cost - 120 * reserve)),
        tracking=-round(18 * (1 - task.attention_stability)),
        cone=cone,
    )


def responsiveness(mind, now, emotion, strength=None, appraisal=None):
    traits = mind.character.personality
    control, uncertainty, familiarity = traits.agency, 0.5, 0.0
    if strength is None:
        strength = mind.influence(now, emotion)
    if strength:
        if appraisal is None:
            appraisal = mind.appraisal(now, emotion)
        familiarity = appraisal.familiarity
        control += strength * (appraisal.control - control)
        uncertainty += strength * (appraisal.uncertainty - uncertainty)
    reserve = 0.13 + 0.25 * mind.resilience + 0.12 * mind.practice + 0.10 * control
    load = (
        0.35 * emotion.arousal
        + 0.45 * emotion.distress
        + 0.30 * mind.pressure
        + 0.12 * mind.social
        + 0.12 * mind.stress_context
        + strength * (0.18 * (uncertainty - mind.tolerance) + 0.12 * mind.bias)
    )
    reserve += 0.08 * familiarity * strength
    load += (
        0.16 * emotion.fear * (1 - control)
        + 0.09 * emotion.anger * uncertainty
        + 0.12 * mind.injury * mind.demand
    )
    overload = max(0, load - reserve)
    focus = min(reserve, max(0, load)) * control * emotion.composure
    deviation = 0.0
    if overload:
        seed = f"{mind.character.character_id}/{mind.decision[0] if mind.decision else 0}"
        deviation = (crc32(seed.encode()) / 2**31 - 1) * overload * (1 - mind.practice)
    readiness = (mind.practice - 0.5) * 0.12 + (control - 0.5) * 0.08 + 0.17 * focus
    readiness -= overload * (0.36 - 0.14 * mind.practice) + 0.12 * deviation
    turn = round(100 * readiness)
    settle = round(100 * (-1.6 * readiness + 0.12 * (uncertainty - 0.5) * strength))
    decay = strength * (
        0.55 * overload
        + 0.35 * uncertainty * (1 - mind.practice)
        + 0.1 * emotion.fear
        - 0.18 * familiarity
    )
    return dict(
        turn=max(-20, min(17, turn)),
        settle=max(-16, min(38, settle)),
        tracking=-round(18 * max(0, min(1, decay))),
    )


def proposal(mind, now, state, timing=None):
    strength = mind.influence(now, state)
    if not strength:
        return None
    d = mind.current(now, state)
    restraint = max(d.self_preservation, d.avoidance, d.withdrawal, d.hesitation)
    factor = state.composure * (1 - restraint) * (0.5 + 0.5 * d.appraisal.control)
    traits = mind.character.personality
    # The Beta prior already tempers small samples
    bias = mind.bias * strength
    face, blend, duration, willingness = expression(d, traits, bias)
    duration += abs(bias) * ((2 if bias > 0 else 0.6) - duration)
    blend += abs(bias) * ((0.8 if bias > 0 else 0.25) - blend)
    duration = min(2, max(0.6, duration))
    caution = d.self_preservation * (1 - d.appraisal.control)
    willingness = (
        max(
            0,
            willingness
            + 0.15 * caution
            - 0.12 * state.anger
            - 0.12 * d.withdrawal
            - 0.08 * mind.social,
        )
        * strength
    )
    willingness = min(1, willingness)
    result = dict(
        recovery=factor, face=face, blend=blend, duration=duration, willingness=willingness
    )
    if mind.role == "suspect":
        result.update(
            timing
            or combat_timing(mind, now, state, d)
            or responsiveness(mind, now, state, strength, d.appraisal)
        )
        # Native morale controls suspect surrender
        strain = mind.pressure * state.distress * (1 - d.appraisal.control)
        result["willingness"] = min(
            1, willingness + strength * strain * d.withdrawal * (1 - 0.5 * mind.resilience)
        )
    pause = (
        0.78
        + 0.62 * d.hesitation
        + 0.42 * d.appraisal.uncertainty
        + 0.30 * state.anger
        - 0.65 * result["willingness"]
        - 0.32 * d.self_preservation
        - 0.18 * mind.practice
    )
    social_pause = mind.social_prior * traits.social_susceptibility * (1 - d.appraisal.control)
    pause += strength * (
        social_pause
        + mind.pause_prior * (0.55 + d.hesitation)
        + 0.35 * mind.freeze * d.hesitation
        + 0.28 * d.withdrawal
        - 0.20 * d.appraisal.familiarity
    )
    if mind.role == "civilian":
        returning = mind.travelling and mind.interrupted is not None and mind.stage == "calm"
        routine = mind.occupation * mind.scene_weight(now)
        pause += strength * (
            0.45 * (mind.patience - 0.5)
            + 0.35 * routine
            + 0.21 * mind.place_pressure
            - 0.24 * mind.place
        )
        if returning:
            pause -= 0.28 * state.composure
    result["pause"] = round(1000 * max(0.32, min(2.1, pause)))
    urgency = (
        d.avoidance
        + state.fear
        + mind.social
        - d.hesitation
        - state.composure
        + traits.affiliation
        - 0.5
    )
    result["help"] = round(
        16 * strength * max(-1, min(1, mind.pause_prior - urgency - social_pause))
    )
    if mind.role == "civilian":
        readiness = (
            willingness
            + d.initiative
            - d.avoidance
            - d.withdrawal
            - d.hesitation
            - mind.pause_prior * (1 - mind.practice)
        )
        if returning:
            readiness += 0.42 * state.composure
        elif mind.travelling:
            readiness -= 0.35 * max(0.0, routine)
        result["orient"] = round(12 * strength * max(-1, min(1, readiness)))
    if mind.can_cower:
        freeze = (
            d.hesitation
            + state.fear
            + state.distress
            + mind.pressure * 0.5
            - d.initiative
            - willingness
            + 0.25 * mind.freeze
        )
        result["cower"] = round(20 * max(-1, min(1, freeze)) * strength)
    return result


def duties(mind, now, state=None):
    traits = mind.character.personality
    if state is None:
        state = mind.character.emotion_at(now)
    focus = mind.practice * state.composure
    interests = (
        traits.affiliation - state.distress * (1 - mind.resilience),
        traits.agency,
        traits.caution,
    )
    return {
        kind: round(
            12 * (value - 0.5)
            + 4 * focus
            - 8 * mind.character.expectation("interruption " + kind).influence
        )
        for kind, value in zip(DUTIES, interests)
    }
