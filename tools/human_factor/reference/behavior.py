from zlib import crc32

from human_factor.data.psychology import COMBAT
from semblance import performance

from .observations import DUTIES
from .settings import level


def expression(decision, traits, bias):
    emotion = decision.emotion
    appraisal = decision.appraisal
    control = appraisal.control
    alarm = emotion.fear * (0.5 + traits.caution) + emotion.distress * emotion.arousal
    alert = 0.06 * emotion.composure * (1 - decision.hesitation)
    face = max(
        (alert * (1 - 0.5 * bias), 5),
        (alarm * (1 + bias), 4),
        (emotion.distress * (1 - emotion.arousal), 3),
        (emotion.anger * (0.5 + traits.agency), 1),
    )[1]
    blend = 0.25 + 0.55 * min(
        1, 0.7 * emotion.arousal + 0.3 * (1 - control) + emotion.fear + emotion.distress
    )
    # FacialAnimationOverrideTime does not set pose duration
    duration = 0.6 + 1.4 * (0.6 * decision.hesitation + 0.4 * (1 - control)) * (
        1 - 0.5 * appraisal.familiarity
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
    return suspect_timing(mind, now, emotion, decision, combat=True)


def suspect_timing(mind, now, emotion, decision=None, *, combat=False):
    decision = decision or mind.current(now, emotion)
    task = task_performance(mind, now, emotion, appraisal=decision.appraisal)
    proficiency = mind.weapon_skill if mind.weapon_skill >= 0 else mind.practice
    reserve = (
        (proficiency - 0.5) * 0.15
        + (mind.character.personality.agency - 0.5) * 0.06
        + (0.35 - decision.hesitation) * 0.10
    )
    commitment = resistance(mind, decision.self_preservation) if mind.stage == "combat" else 0
    turn = 100 * (reserve + commitment) - COMBAT["motor"] * (1 - task.motor_stability)
    delay = task.latency_cost + (1 - task.latency_cost) * mind.injury
    settle = COMBAT["latency"] * delay - 120 * reserve
    settle += COMBAT["reaction"] * level(mind.settings, "reaction")
    result = dict(
        turn=max(-20, min(17, turn)),
        settle=max(-16, min(38, settle)),
        tracking=-COMBAT["attention"] * (1 - task.attention_stability),
    )
    if not combat:
        return result
    result["cone"] = -1
    if mind.weapon_skill >= 0:
        load = (
            0.55 * task.load
            + 0.25 * (1 - task.attention_stability)
            + 0.20 * (1 - emotion.composure)
        )
        if mind.decision:
            load = min(1.0, load * (1 + 0.2 * decision.self_preservation))
        result["cone"] = COMBAT["cone"] * load * (1 - 0.5 * mind.weapon_skill)
    return result


def responsiveness(mind, now, emotion, strength=None):
    if mind.role == "suspect":
        return suspect_timing(mind, now, emotion)
    traits = mind.character.personality
    control, uncertainty, familiarity = traits.agency, 0.5, 0.0
    if strength is None:
        strength = mind.influence(now, emotion)
    if strength:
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
    turn = 100 * readiness
    settle = 100 * (-1.6 * readiness + 0.12 * (uncertainty - 0.5) * strength)
    decay = strength * (
        0.55 * overload
        + 0.35 * uncertainty * (1 - mind.practice)
        + 0.1 * emotion.fear
        - 0.18 * familiarity
    )
    return dict(
        turn=max(-20, min(17, turn)),
        settle=max(-16, min(38, settle)),
        tracking=-18 * max(0.0, min(1, decay)),
    )


def resistance(mind, preservation):
    return 0.065 * level(mind.settings, "aggression") * (1 - 0.6 * preservation)


def proposal(mind, now, state, timing=None):
    strength = mind.influence(now, state)
    if not strength:
        return None
    decision = mind.current(now, state)
    restraint = max(
        decision.self_preservation, decision.avoidance, decision.withdrawal, decision.hesitation
    )
    factor = state.composure * (1 - restraint) * (0.5 + 0.5 * decision.appraisal.control)
    traits = mind.character.personality
    # The Beta prior already tempers small samples
    bias = mind.bias * strength
    face, blend, duration, willingness = expression(decision, traits, bias)
    duration += abs(bias) * ((2 if bias > 0 else 0.6) - duration)
    blend += abs(bias) * ((0.8 if bias > 0 else 0.25) - blend)
    duration = min(2, max(0.6, duration))
    caution = decision.self_preservation * (1 - decision.appraisal.control)
    willingness = (
        willingness
        + 0.15 * caution
        - 0.12 * state.anger
        - 0.12 * decision.withdrawal
        - 0.08 * mind.social
    )
    willingness = min(1, max(0, willingness) * strength)
    result = dict(face=face, blend=blend, duration=duration)
    if mind.role == "suspect":
        result.update(
            timing
            or combat_timing(mind, now, state, decision)
            or suspect_timing(mind, now, state, decision)
        )
        # Native morale controls suspect surrender
        strain = mind.pressure * state.distress * (1 - decision.appraisal.control)
        willingness = min(
            1, willingness + strength * strain * decision.withdrawal * (1 - 0.5 * mind.resilience)
        )
        surrender = 0.09 * level(mind.settings, "surrender") - resistance(
            mind, decision.self_preservation
        )
        willingness = min(1, max(0, willingness + strength * surrender))
        willingness = min(1, willingness * (1 - 0.20 * level(mind.settings, "morale")))
        factor = min(1, factor * (1 + 0.20 * level(mind.settings, "morale")))
    elif mind.role == "civilian":
        willingness = min(
            1, max(0, willingness + strength * 0.09 * level(mind.settings, "compliance"))
        )
    result.update(recovery=factor, willingness=willingness)
    pause = (
        0.78
        + 0.62 * decision.hesitation
        + 0.42 * decision.appraisal.uncertainty
        + 0.30 * state.anger
        - 0.65 * willingness
        - 0.32 * decision.self_preservation
        - 0.18 * mind.practice
    )
    if mind.role == "suspect":
        pause += 0.25 * level(mind.settings, "hesitation")
    social_pause = (
        mind.social_prior * traits.social_susceptibility * (1 - decision.appraisal.control)
    )
    pause += strength * (
        social_pause
        + mind.pause_prior * (0.55 + decision.hesitation)
        + 0.35 * mind.freeze * decision.hesitation
        + 0.28 * decision.withdrawal
        - 0.20 * decision.appraisal.familiarity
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
        readiness = (
            willingness
            + decision.initiative
            - decision.avoidance
            - decision.withdrawal
            - decision.hesitation
            - mind.pause_prior * (1 - mind.practice)
        )
        if returning:
            pause -= 0.28 * state.composure
            readiness += 0.42 * state.composure
        elif mind.travelling:
            readiness -= 0.35 * max(0.0, routine)
        result["orient"] = 12 * strength * max(-1, min(1, readiness))
    result["pause"] = round(1000 * max(0.32, min(2.1, pause)))
    urgency = (
        decision.avoidance
        + state.fear
        + mind.social
        - decision.hesitation
        - state.composure
        + traits.affiliation
        - 0.5
    )
    result["help"] = 16 * strength * max(-1, min(1, mind.pause_prior - urgency - social_pause))
    if mind.can_cower:
        freeze = (
            decision.hesitation
            + state.fear
            + state.distress
            + mind.pressure * 0.5
            - decision.initiative
            - willingness
            + 0.25 * mind.freeze
            - (0.2 * level(mind.settings, "flight") if mind.role == "civilian" else 0)
        )
        result["cower"] = 20 * max(-1, min(1, freeze)) * strength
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
