import json
from typing import NamedTuple

from human_factor.data.psychology import CONDITION, CONTEXT, DEMAND, ENCOUNTERS
from semblance import Expectation

from .behavior import duties
from .observations import DUTIES, reading, valid_index

STRESS_CUES = {"aggressiveStimulus": "exposure rise", "officerPressure": "pressure rise"}
PLAYER, RESPONSE, WITNESS = "aggressive noise", "own flight", "seen flight"
DIRECTION = "next active stress change"
FREEZE = "stationary vs moving hesitation"
ONSET_PAUSE = "hesitating at next contact sample"
HOLD_PAUSE = "still hesitating at next sample"
PAUSE_CUES = ("visualContact", "officerPressure", "aggressiveStimulus", "encounter", "socialSignal")
PAUSE_TARGETS = {
    cue: tuple(
        label + ("" if cue == "visualContact" else " after " + cue)
        for label in (ONSET_PAUSE, HOLD_PAUSE)
    )
    for cue in PAUSE_CUES
}
PAUSES = tuple(key for pair in PAUSE_TARGETS.values() for key in pair)
_WINDOWS = (
    dict.fromkeys(PAUSES, 1)
    | dict.fromkeys(STRESS_CUES.values(), 30)
    | {DIRECTION: 6, RESPONSE: 12}
)
EXPRESSION = "seen distress vs hesitation"
EXPRESSIONS = {
    "afraidFace": True,
    "distressFace": True,
    "hesitation": False,
    "stillHesitation": False,
}
ATTEMPTS = {"adminAttempt", "stressAdjustment", "reactionAttempt", "paceAttempt", "responseAttempt"}
RETENTION = 0.95  # Decay per resolved observation


class Forecast(NamedTuple):
    seq: int
    prior: Expectation
    anchor: float | None
    issued: float
    window: float
    clock: float | None

    def elapsed(self, now, clock):
        if clock is not None and self.clock is not None:
            return clock - self.clock
        return now - self.issued


def horizon(key):
    return _WINDOWS.get(key, 90)


def evidence(mind, row, now):
    event, seq = row["event"], row["seq"]
    if event in ("responseEnd", "restoration"):
        proposal = row.get("proposalSeq")
        if (
            type(proposal) is not int
            or proposal not in mind.temporary
            or mind.temporary[proposal] != row.get("field")
        ):
            mind.lasting = True
            return {"updated": False, "rejection": "unverified restoration"}
        del mind.temporary[proposal]
        if row.get("result") == "restored":
            mind.restored_at = now
        elif row.get("result") != "revised":
            mind.lasting = True
        return None
    if event == "cleanBaseline":
        if (
            mind.lasting
            or not mind.influenced
            or mind.temporary
            or mind.restored_at is None
            or now - mind.restored_at < 7.9999
            or mind.stage != "calm"
            or mind.eligible is not True
            or type(row.get("quietSeconds")) not in (int, float)
            or not 8 <= row["quietSeconds"] < float("inf")
        ):
            return {"updated": False, "rejection": "unverified baseline"}
        mind.influenced, mind.recovered = False, True
        mind.restored_at = None
        cancelled = list(mind.forecasts)
        mind.forecasts.clear()
        return {"updated": False, "cancelled": cancelled, "baselineRestored": True}
    attempt = event in ATTEMPTS
    if attempt and row.get("unchanged") is True and row.get("confirmed") is False:
        return {"updated": False, "rejection": "verified unchanged"}
    if (
        attempt
        or row.get("adjustmentSeq") is not None
        or row.get("stressSource") not in (None, "native")
        or (event == "character" and row.get("influenced") is True)
    ):
        action, proposal = row.get("action"), row.get("proposalSeq")
        if action == "face":
            mind.expressed = True
            mind.face_proposal = proposal if valid_index(proposal) else None
        else:
            if (event in ("responseAttempt", "paceAttempt") or action == "cowerDuration") and (
                row.get("callOk") is True and row.get("confirmed") is True and valid_index(proposal)
            ):
                mind.temporary[proposal] = (
                    "MaxWalkSpeed"
                    if event == "paceAttempt"
                    else "CivilianCowerActivityDuration"
                    if action == "cowerDuration"
                    else action
                )
            elif event != "character" or not mind.influenced:
                mind.lasting = True
            mind.influenced = True
        cancelled = [k for k in mind.forecasts if k not in (PLAYER, WITNESS, EXPRESSION)]
        for key in cancelled:
            del mind.forecasts[key]
        return {"updated": False, "rejection": "intervention", "cancelled": cancelled}

    result = {"updated": False}
    expired = [
        key
        for key, pending in mind.forecasts.items()
        if now - pending.issued > pending.window + 1e-6
    ]
    if expired:
        result["expired"] = expired
        for key in expired:
            del mind.forecasts[key]

    if mind.stage in ("inactive", "unknown") or mind.protected:
        cancelled = list(mind.forecasts)
        mind.forecasts.clear()
        if cancelled:
            result["cancelled"] = cancelled
        return result if len(result) > 1 else None
    if mind.stage == "surrendered" and event != "nativeResponse":
        result["cancelled"] = [k for k in mind.forecasts if k != RESPONSE]
        for key in result["cancelled"]:
            del mind.forecasts[key]
        return result if result["cancelled"] or result.get("expired") else None

    issued = {}
    clock = row.get("gameSeconds")
    if not reading(clock):
        clock = None

    def finish(rejection=None):
        if issued:
            result["forecasts"] = issued
        if rejection:
            result["rejection"] = rejection
        return result if len(result) > 1 else None

    def forecast(key, anchor=None):
        if key not in mind.forecasts:
            prior = mind.character.expectation(key, witnessed=key in (WITNESS, EXPRESSION))
            window = horizon(key)
            mind.forecasts[key] = Forecast(seq, prior, anchor, now, window, clock)
            issued[key] = dict(
                p=prior.probability, sd=prior.uncertainty, anchor=anchor, windowSeconds=window
            )

    def cancel(key):
        if mind.forecasts.pop(key, None):
            result.setdefault("cancelled", []).append(key)

    def resolve(key, outcome):
        pending = mind.forecasts.pop(key, None)
        if not pending or pending.seq >= seq:
            result["rejection"] = "no preceding forecast"
            return
        prior = pending.prior
        elapsed = pending.elapsed(now, clock)
        if (clock is None) != (pending.clock is None) or not 0 < elapsed <= pending.window + 1e-6:
            result.setdefault("cancelled", []).append(key)
            result["rejection"] = "outside observation window"
            return
        indirect = key in (WITNESS, EXPRESSION)
        if indirect:
            result.update(sender=row.get("sender"), episode=row.get("episode"))
        posterior = mind.character.learn(
            key, outcome, witnessed=indirect, retention=RETENTION, weight=0.5 if indirect else 1.0
        )
        if not mind.character.learning:
            return
        p = prior.probability
        mind.accepted += 1
        mind.updates[key] = seq
        mind.last_update = key, p, posterior
        result.update(
            updated=True,
            target=key,
            forecastSeq=pending.seq,
            witnessed=indirect,
            prediction=p,
            uncertainty=prior.uncertainty,
            outcome=outcome,
            elapsed=elapsed,
            clock="game" if clock is not None else "legacy UTC",
            windowSeconds=pending.window,
            eligible=mind.eligible,
            afterRestoration=mind.recovered,
            coldStart=prior.observations == 0,
            stage=mind.stage,
            priorCount=prior.observations,
            posterior=posterior.probability,
            posteriorUncertainty=posterior.uncertainty,
            observations=posterior.observations,
            evidence=posterior.support,
        )

    eligible = row.get("eligible") is True
    if event == "earlyResponse":
        cue = row.get("cueSeq")
        if not valid_index(cue):
            return finish("censored or duplicate response")
        for key in PAUSES:
            pending = mind.forecasts.get(key)
            if pending and cue == pending.seq:
                if (
                    not mind.influenced
                    and eligible
                    and clock is not None
                    and pending.clock is not None
                    and 0.2499 <= clock - pending.clock <= 1.0001
                    and type(row.get("hesitating")) is bool
                ):
                    resolve(key, row["hesitating"])
                    return result
                cancel(key)
        return finish("censored or duplicate response")

    if (
        event in PAUSE_TARGETS
        and not mind.influenced
        and clock is not None
        and eligible
        and type(row.get("hesitating")) is bool
    ):
        key = PAUSE_TARGETS[event][row["hesitating"]]
        cancel(key)
        forecast(key)

    def anticipate_change():
        if mind.role in CONTEXT and not mind.influenced and mind.anchor:
            forecast(DIRECTION, mind.anchor)

    if event in ("character", "shadowTick"):
        pending = mind.forecasts.get(DIRECTION)
        if event == "character" and mind.forecasts:
            result["cancelled"] = list(mind.forecasts)
            mind.forecasts.clear()
        elif pending and (mind.stage not in DEMAND or now - pending.issued > pending.window):
            cancel(DIRECTION)
        if mind.role in CONTEXT:
            forecast(PLAYER)
            if not mind.influenced:
                forecast(FREEZE)
        forecast(WITNESS)
        forecast(EXPRESSION)
        if event == "shadowTick" and mind.stage in DEMAND:
            anticipate_change()
    elif event == "encounter":
        anticipate_change()
        if mind.role in CONTEXT and not mind.influenced:
            forecast(RESPONSE)
    elif event == "change" and (pending := mind.forecasts.get(DIRECTION)):
        anchor = pending.anchor
        before = row.get("previousStress")
        stage = row.get("stage", mind.stage)
        if (
            row.get("stressSource") == "native"
            and mind.anchor is not None
            and mind.anchor != anchor
            and reading(before)
            and before == anchor
            and isinstance(stage, str)
            and stage in DEMAND
            and eligible
            and 0 < pending.elapsed(now, clock) <= pending.window
            and now - pending.issued <= pending.window
        ):
            resolve(DIRECTION, mind.anchor > anchor)
            result.update(before=anchor, after=mind.anchor)
        elif mind.anchor != anchor or not eligible:
            cancel(DIRECTION)
    elif event == "hesitationChoice":
        episode = row.get("episode")
        if (
            mind.influenced
            or not eligible
            or not valid_index(episode)
            or episode <= mind.last_action
            or type(row.get("stationary")) is not bool
        ):
            return finish("ambiguous or repeated action")
        mind.last_action = episode
        resolve(FREEZE, row["stationary"])
        forecast(FREEZE)
    elif event == "playerNoise":
        if row.get("localPlayer") is not True or type(row.get("aggressive")) is not bool:
            return finish("unattributed noise")
        resolve(PLAYER, row["aggressive"])
        forecast(PLAYER)
    elif event in ("socialSignal", "nativeResponse"):
        cue = row.get("expression")
        witnessed_expression = event == "socialSignal" and cue in EXPRESSIONS
        if not witnessed_expression and cue not in ("flight", "cooperation"):
            return finish()
        if event == "socialSignal":
            if row.get("sense") != "sight" or row.get("influenced") is not False:
                return finish("unverified or influenced witness source")
            key = EXPRESSION if witnessed_expression else WITNESS
            resolve(key, EXPRESSIONS[cue] if witnessed_expression else cue == "flight")
            forecast(key)
        elif mind.influenced or row.get("influenced") is not False:
            return finish("prior native intervention")
        else:
            resolve(RESPONSE, cue == "flight")
    elif event in ("settled", "resumed"):
        for key in (DIRECTION, RESPONSE, *STRESS_CUES.values()):
            cancel(key)
    elif event in CONDITION:
        return result if len(result) > 1 else None
    elif event in ENCOUNTERS and mind.role in CONTEXT:
        if mind.influenced:
            return finish("prior native intervention")
        forecast(RESPONSE)
        key = STRESS_CUES.get(event)
        if key or event == "visualContact":
            anticipate_change()
        if key:
            for other in STRESS_CUES.values():
                if other != key:
                    cancel(other)
            stress = row.get("stress")
            if not reading(stress) or stress < 0:
                cancel(key)
                result["rejection"] = "invalid stress anchor"
            else:
                if pending := mind.forecasts.get(key):
                    anchor = pending.anchor
                    if abs(stress - anchor) <= 1e-5:
                        cancel(key)
                        result["rejection"] = "unchanged stress"
                    else:
                        resolve(key, stress > anchor)
                        result.update(before=anchor, after=stress)
                if stress > 0:
                    forecast(key, stress)
                elif not result["updated"]:
                    result["rejection"] = "stress at floor"
    return finish()


def work_outcome(state, row, log=None):
    event, session, index = row["event"], state.name, state.seq
    if not event.startswith("admin"):
        return row
    actors, observed = state.actors, state.clock.now
    if event == "adminOrder":
        if (
            len(state.assignments) < 2
            and row.get("kind") in DUTIES
            and valid_index(row.get("targetId"))
            and row.get("doneBefore") is False
        ):
            state.assignments[index] = dict(
                orderSeq=index, kind=row["kind"], targetId=row["targetId"]
            )
        return None
    order = row.get("orderSeq")
    if not valid_index(order) or order not in state.assignments:
        return row if event == "adminAttempt" else None
    assignment = state.assignments[order]
    if event in ("adminEnd", "adminDispatchFailed", "adminUnverified", "adminReassigned"):
        # Handoffs obscure individual credit
        if event != "adminReassigned" or "id" in assignment:
            del state.assignments[order]
        return None
    if event not in ("adminDispatched", "adminOwner", "adminInterrupted", "adminVerified"):
        return row
    if (
        row.get("kind") != assignment["kind"]
        or event == "adminDispatched"
        and assignment.get("dispatched")
        or not valid_index(row.get("targetId"))
        or row["targetId"] != assignment["targetId"]
    ):
        del state.assignments[order]
        return None
    if event == "adminDispatched":
        assignment["dispatched"] = True
        return None
    actor = row.get("observedOwner" if event == "adminVerified" else "officer")
    mind = actors.get(actor) if type(actor) is int else None
    if (
        not assignment.get("dispatched")
        or mind is None
        or mind.role != "swat"
        or mind.protected
        or mind.observation_only
        or (event != "adminVerified" and row.get("selectedTeam") is not True)
    ):
        del state.assignments[order]
        return None
    key = "interruption " + assignment["kind"]
    if event == "adminOwner" and "id" not in assignment:
        prior = mind.character.expectation(key)
        assignment.update(
            id=actor, forecastSeq=index, probability=prior.probability, issued=observed
        )
        if log is not None:
            forecast = dict(
                session=session,
                seq=index,
                source="adminForecast",
                **assignment,
                duties=duties(mind, observed),
            )
            log.write(json.dumps(forecast) + "\n")
        return None
    del state.assignments[order]
    interrupted = event == "adminInterrupted"
    if (
        actor != assignment.get("id")
        or event == "adminOwner"
        or observed <= assignment["issued"]
        or interrupted
        and row.get("reason") not in ("activity released", "obstructed")
    ):
        return None
    mind.character.learn(key, interrupted, retention=RETENTION)
    if log is not None:
        outcome = dict(
            session=session, seq=index, source="adminOutcome", **assignment, interrupted=interrupted
        )
        log.write(json.dumps(outcome) + "\n")
    event = "workInterrupted" if interrupted else "workResolved"
    return dict(row, event=event, id=actor, role="swat")
