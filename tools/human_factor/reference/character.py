import re
from dataclasses import asdict, replace
from math import expm1, log
from random import Random
from zlib import crc32

from human_factor.data.missions import Situation
from human_factor.data.missions import resolve as resolve_mission
from human_factor.data.psychology import (
    CONDITION,
    CONTEXT,
    DEMAND,
    ENCOUNTERS,
    ONSET,
    SOCIAL,
    TRAINING,
)
from semblance import Appraisal, Character, Experience, SocialSignal

from .learning import (
    ATTEMPTS,
    DIRECTION,
    EXPRESSION,
    EXPRESSIONS,
    FREEZE,
    PAUSE_TARGETS,
    PAUSES,
    PLAYER,
    RESPONSE,
    STRESS_CUES,
    WITNESS,
    evidence,
)
from .observations import (
    PROFILES,
    STAGES,
    UNAVAILABLE,
    adjusted,
    native_context,
    reading,
    translate,
    valid_index,
)
from .settings import DEFAULTS, level


class Mind:
    def __init__(self, identity, role, profile, settings=None):
        self.role, self.profile = role, profile
        self.settings = settings or DEFAULTS
        self.recall = bool(self.settings["memory"])
        traits = PROFILES[profile]
        background = Random("background/" + identity)
        self.practice = background.betavariate(3, 2 if role == "swat" else 3)
        self.resilience = background.betavariate(3, 3)
        self.context = self.mission = self.arrival = None
        self.weapon_skill = -1.0
        self.observation_only = False
        self.scene = Situation()
        self.can_cower = False
        if role in CONTEXT:
            rng = Random("traits/" + identity)
            self.tolerance = rng.uniform(0.2, 0.8)
            traits = replace(
                traits,
                valence_sensitivity=traits.valence_sensitivity * rng.uniform(0.85, 1.15),
                arousal_sensitivity=traits.arousal_sensitivity * rng.uniform(0.85, 1.15),
                recovery_half_life_seconds=traits.recovery_half_life_seconds
                * rng.uniform(0.8, 1.2),
                agency=rng.uniform(0.15, 0.85),
                affiliation=rng.uniform(0.15, 0.85),
                caution=rng.uniform(0.15, 0.85),
                social_susceptibility=rng.uniform(0.15, 0.85),
            )
        else:
            self.tolerance = 0.5
            seed = crc32(("traits/" + identity).encode())
            traits = replace(
                traits,
                agency=0.3 + 0.4 * (seed & 255) / 255,
                affiliation=0.3 + 0.4 * ((seed >> 8) & 255) / 255,
                caution=0.25 + 0.5 * ((seed >> 16) & 255) / 255,
                social_susceptibility=0.5 * traits.arousal_sensitivity,
            )
        spread = level(self.settings, "variation")
        if spread:

            def scale(value):
                return min(1.0, max(0.0, 0.5 + (value - 0.5) * (1 + 0.2 * spread)))

            self.tolerance = scale(self.tolerance)
            traits = replace(
                traits,
                **{
                    name: scale(getattr(traits, name))
                    for name in ("agency", "affiliation", "caution")
                },
            )
        if role != "swat":
            sensitivity = level(self.settings, "stress" if role == "suspect" else "panic")
            if sensitivity:
                traits = replace(
                    traits,
                    arousal_sensitivity=traits.arousal_sensitivity * (1 + 0.15 * sensitivity),
                )
            if role == "civilian":
                traits = replace(
                    traits,
                    recovery_half_life_seconds=traits.recovery_half_life_seconds
                    / (1 + 0.18 * level(self.settings, "recovery")),
                )
        self.character = Character(
            identity, traits, learning=bool(self.settings["learning"]), memory_limit=96
        )
        self.body_demand = 0.0
        self.place = self.place_pressure = self.occupation = self.local_knowledge = 0.0
        self.patience = Random("patience/" + identity).betavariate(3, 3)
        self.travelling, self.interrupted = False, None
        self.forecasts = {}
        self.eligible = None
        self.protected = False
        self.pause_prior = 0.0
        self.social_prior = 0.0
        self.anchor = None
        self.injury = self.freeze = 0.0
        self.last_action = 0
        self.accepted = 0
        self.bias = 0.0
        self.updates = {}
        self.last_witness = None
        self.last_update = None
        self.influenced = self.lasting = self.recovered = False
        self.temporary = {}
        self.restored_at = None
        self.witnessed_distress = {}
        self.expressed = False
        self.face_proposal = None
        self.evidence_seq = 0
        self.witnessed = {}
        self.last_cue = {}
        self.strain = 0.0
        self.seen = set()
        self.last_threat = float("-inf")
        self.previous_response = None
        self.decision = None
        self.labels, self.budget_time, self.remaining = {}, None, 0.35
        self.world = None
        self.clock = self.stress_floor = None
        self.stage, self.stage_since = None, None
        self.demand, self.valid_until = 0.0, float("-inf")
        self.engaged_until = self.contact_until = float("-inf")
        self.pressure = self.stress_context = self.social = 0.0

    def discontinuity(self, moment):
        self.forecasts.clear()
        self.witnessed_distress.clear()
        if self.influenced:
            self.lasting = True
        self.travelling, self.interrupted = False, None
        self.engaged_until = self.contact_until = float("-inf")
        self.stress_floor = None
        self.stress_context = self.place = self.place_pressure = self.strain = 0.0
        self.valid_until = moment
        self.demand = self.body_demand = 0.0
        if self.stage not in UNAVAILABLE:
            self.stage = None
        self.anchor = self.eligible = self.decision = self.previous_response = None

    def sample_scene(self, mission):
        if self.role == "swat":
            center = Situation(*(0.2 * (a + b) for a, b in zip(mission.civilian, mission.suspect)))
        elif self.role in ("civilian", "suspect"):
            center = getattr(mission, self.role)
        else:
            return Situation()
        rng = Random(f"scene/{mission.key}/{self.character.character_id}")
        spread = 7 + min(6, abs(center.uncertainty) / 3)
        return Situation(*((v + rng.triangular(-spread, spread, 0)) / 100 for v in center))

    def identify(self, row, now):
        self.world = row.get("world")
        context = native_context(self.role, row.get("nativeArchetype"))
        if self.arrival is None:
            self.arrival = now
        if self.mission is None and (mission := resolve_mission(self.world)):
            self.mission, self.scene, self.arrival = mission, self.sample_scene(mission), now
            if self.role == "civilian":
                rng = Random("routine/" + self.character.character_id)
                self.local_knowledge = mission.familiarity + rng.uniform(-0.23, 0.23)
                self.occupation = mission.occupation + rng.uniform(-0.18, 0.18)
        self.protected = row.get("protected") is True
        # Older recordings omit officerKind
        self.observation_only = (
            self.role == "swat" and "officerKind" in row and row["officerKind"] != "squad"
        )
        self.weapon_skill = -1.0
        if self.role == "suspect" and context and context != "noncompliant":
            native = row["nativeArchetype"]
            accuracy = native.get("Accuracy")
            skill = 0.5 + 0.7 * (self.practice - 0.5) + TRAINING.get(context, 0.0)
            if (
                native.get("bAccuracyOverride") is True
                and type(accuracy) in (float, int)
                and 0 <= accuracy <= 180
            ):
                skill += 0.08 * max(-1.0, 1 - accuracy / 3.5)
            self.weapon_skill = min(1.0, max(0.0, skill))
        if self.context != context:
            self.context, self.decision, self.previous_response = context, None, None

    def process(self, row, now, actor, sender=None, *, details=True):
        event = row["event"]
        if event in ("character", "cowerAvailability"):
            self.can_cower = self.role == "civilian" and valid_index(row.get("cowerActivities"))
            if event == "cowerAvailability":
                return None, None, None
            self.identify(row, now)
        # Surrendered actors still perceive events
        if self.stage in ("inactive", "unknown") and (
            event
            in (
                "playerNoise",
                "socialSignal",
                "moraleHistory",
                "nativeResponse",
                "earlyResponse",
                "hesitationChoice",
            )
            or (event in ENCOUNTERS and event not in ("settled", "resumed"))
        ):
            return None, None, {"updated": False, "rejection": "inactive observer"}
        experience = decision = rejection = None
        if event == "socialSignal":
            if not self.settings["social"]:
                return None, None, None
            episode = row.get("episode")
            if (
                row.get("influenced") is not False
                or not sender
                or sender == self.character.character_id
                or row.get("sense") != "sight"
                or not valid_index(episode)
                or episode <= self.witnessed.get(sender, 0)
                or not isinstance(row.get("expression"), str)
                or row["expression"] not in SOCIAL
            ):
                return None, None, {"updated": False, "rejection": "duplicate or invalid witness"}
            cue = row["expression"]
            if cue == "settledFace":
                if (
                    not valid_index(row.get("priorEpisode"))
                    or self.witnessed_distress.get(sender) != row["priorEpisode"]
                ):
                    return (
                        None,
                        None,
                        {"updated": False, "rejection": "unmatched witnessed recovery"},
                    )
                del self.witnessed_distress[sender]
            elif cue in ("afraidFace", "distressFace"):
                self.witnessed_distress[sender] = episode
            self.witnessed[sender] = episode
        elif event in ENCOUNTERS:
            if self.last_cue.get(event) == now:
                return None, None, {"updated": False, "rejection": "duplicate encounter"}
            self.last_cue[event] = now
            experience = Experience(now, *ENCOUNTERS[event])
        elif event == "encounter":
            stage = row.get("stage")
            if not isinstance(stage, str) or stage not in ONSET:
                return None, None, None
            experience = Experience(now, *ONSET[stage])
        elif event == "moraleHistory":
            experience = translate(row, now)
        advance = event not in ATTEMPTS and event not in (
            "playerNoise",
            "nativeResponse",
            "hesitationChoice",
            "restoration",
            "responseEnd",
            "cleanBaseline",
        )
        if advance:
            self.advance(now, row, actor)
        elif event in ("nativeResponse", "hesitationChoice") and type(row.get("eligible")) is bool:
            self.eligible = row["eligible"]
        if event == "socialSignal":
            self.freeze = self.character.expectation(FREEZE).influence
            decision = self._receive(row, now, sender, details)
        elif event in ("moraleHistory", "encounter") or event in ENCOUNTERS:
            try:
                decision, rejection = self.respond(row, experience, now, details=details)
            except ValueError:
                self.decision = None
                rejection = "invalid or out-of-order experience"
        # Earlier learning would bias this appraisal
        update = evidence(self, row, now)
        if update and update.get("updated"):
            if update["witnessed"]:
                self.last_witness = update["target"], now
            if update["target"] == FREEZE:
                self.freeze = self.character.expectation(FREEZE).influence
                self.evidence_seq = row["seq"]
            if (
                update["target"] in PAUSES
                and self.decision
                and self.decision[0] == update["forecastSeq"]
            ):
                self.pause_prior = self.character.expectation(update["target"]).influence
                update["reconsiderSeq"] = self.decision[0]
                self.evidence_seq = row["seq"]
        if event == "moraleHistory":
            update = update or {"updated": False}
            update.setdefault("rejection", rejection or "history key without linked outcome")
        elif rejection:
            update = update or {"updated": False}
            update["appraisalSkipped"] = rejection
        return experience, decision, update

    def advance(self, now, row, actor):
        if self.clock is not None and self.clock < self.valid_until < now:
            self.integrate(self.valid_until)
        if now > self.valid_until:
            self.contact_until = float("-inf")
            if self.stage not in UNAVAILABLE:
                self.stage = None
            self.demand = self.body_demand = 0.0
            self.eligible = None
        self.integrate(now)
        event = row["event"]
        eligible = row.get("eligible")
        if type(eligible) is bool:
            self.eligible = eligible
        elif event == "character":
            self.eligible = None
        if event == "shadowTick":
            self._tick(now, row, actor)
        elif event == "visualContact":
            self.contact_until = min(now + 3, self.valid_until)
        elif event == "settled":
            self.contact_until = float("-inf")
            self.stage, self.demand = "surrendered", 0.0
            self.body_demand = 0.0
        elif event in ("character", "change", "encounter"):
            stage = row.get("stage")
            if stage in STAGES and stage != self.stage:
                self.stage, self.stage_since = stage, now
                self.demand, self.valid_until = DEMAND.get(stage, 0), now + 3
                self.body_demand = self.demand
                if stage in UNAVAILABLE:
                    self.contact_until = float("-inf")
                    self.decision = None
            if event == "encounter":
                return
            stress = row.get("stress")
            if adjusted(row) or not reading(stress) or stress < 0:
                self.anchor = None
                self.stress_floor, self.stress_context = None, 0.0
            else:
                self.anchor = stress
                self.stress_floor = (
                    stress if self.stress_floor is None else min(self.stress_floor, stress)
                )
                rise = stress - self.stress_floor
                self.stress_context = rise / (1 + rise)

    def _tick(self, now, row, actor):
        def sampled(name):
            ids = row.get(name)
            if isinstance(ids, set):
                return actor in ids
            if isinstance(ids, list):
                return any(type(value) is int and value == actor for value in ids)

        key = str(actor)
        self.eligible = sampled("eligibleIds")
        exposed = sampled("exposed")
        self.engaged_until = now + 3 if sampled("engaged") else float("-inf")
        self.contact_until = now + 3 if sampled("contactIds") else float("-inf")
        stages = row.get("stages")
        stage = stages.get(key) if isinstance(stages, dict) else None
        if stage not in STAGES:
            stage = self.stage if self.stage in UNAVAILABLE else None
        health = row.get("health")
        fraction = health.get(key) if isinstance(health, dict) else None
        self.injury = 1 - fraction if type(fraction) in (int, float) and 0 <= fraction <= 1 else 0.0
        if stage != self.stage:
            self.stage, self.stage_since = stage, now
            if stage in UNAVAILABLE:
                self.decision = None
                self.eligible = False
        demand = DEMAND.get(stage, 0.0)
        if stage in ("suspicious", "alert"):
            demand *= 0.5 ** ((now - self.stage_since) / 18)
        # Physical demand excludes learned expectations
        self.body_demand = demand
        if exposed and stage not in ("inactive", "surrendered"):
            if stage != "unknown":
                self.body_demand = max(demand, 0.68)
            expectation = self.character.expectation(STRESS_CUES["aggressiveStimulus"])
            demand = max(demand, 0.68 + 0.12 * expectation.influence)
        if demand:
            expectation = self.character.expectation(DIRECTION)
            demand *= 1 + 0.12 * expectation.influence
        if self.role == "civilian":
            places = row.get("places")
            here = places.get(key) if isinstance(places, dict) else None
            if (
                self.recall
                and stage not in ("inactive", "unknown")
                and isinstance(here, str)
                and re.fullmatch(r"-?[0-9]{1,7}/-?[0-9]{1,7}/-?[0-9]{1,7}", here)
            ):
                self.place, self.place_pressure = self.character.context(
                    here, now, self.body_demand
                )
            else:
                self.place = self.place_pressure = 0.0
            moving = bool(sampled("travel"))
            if self.travelling and not moving and stage in DEMAND:
                self.interrupted = now
            if stage in UNAVAILABLE or (
                self.interrupted is not None and now - self.interrupted > 35
            ):
                self.interrupted = None
            self.travelling = moving
        self.demand, self.valid_until = demand, now + 3
        if stage == "combat" or exposed:
            self.evidence_seq = max(
                self.evidence_seq,
                self.updates.get(DIRECTION, 0),
                self.updates.get(STRESS_CUES["aggressiveStimulus"], 0),
            )

    def scene_weight(self, now):
        if self.mission is None:
            return 0.0
        history = self.character.experience_count
        return 0.5 ** ((now - self.arrival) / 240) / (1 + history / 5)

    def starting_context(self, scene):
        control, uncertainty = CONTEXT.get(self.role, {}).get(self.context, (0, 0))
        weight = 1 / (1 + self.character.experience_count / 4)
        scene_bias = 0.5 * scene if control or uncertainty else scene
        control = control * weight + self.scene.control * scene_bias
        uncertainty = uncertainty * weight + self.scene.uncertainty * scene_bias
        if self.role == "civilian":
            control += 0.18 * self.local_knowledge * scene + 0.10 * self.place
            uncertainty += (
                0.17 * self.occupation * scene + 0.16 * self.place_pressure - 0.09 * self.place
            )
        return control, uncertainty

    def integrate(self, now):
        if self.clock is None:
            self.character.advance(now)
            self.clock = now
            return
        dt = now - self.clock
        self.clock = now
        if dt <= 0:
            return
        demand, body_demand = self.demand, self.body_demand
        if self.stage in ("alert", "suspicious") and 0 < body_demand <= DEMAND[self.stage]:
            # Demand uses the interval mean
            x = dt * log(2) / 18
            loss = -expm1(-x)
            demand *= loss / x
            self.demand *= 1 - loss
            self.body_demand *= 1 - loss
        half_life = 90 / (1 + self.scene.recovery * self.scene_weight(now))
        decay = 0.5 ** (dt / half_life)
        rate_time = dt * log(2) / half_life
        residual = demand + (self.pressure - demand) * (-expm1(-rate_time) / rate_time)
        rate = (1 - residual * (0.45 + 0.15 * self.stress_context)) * (
            1 - 0.25 * residual * self.strain
        )
        self.character.advance(now, min(1, rate), demand=demand)
        self.pressure = demand + (self.pressure - demand) * decay
        self.social *= 0.5 ** (dt / 25)

    def appraisal(self, now, emotion):
        agency = self.character.personality.agency
        if not self.decision:
            if self.role == "swat":
                return Appraisal(agency, 0.5, 0.0, 0.0, self.demand * 0.55)
            control, uncertainty = self.starting_context(self.scene_weight(now))
            return Appraisal(
                min(1, max(0, agency + control)),
                min(1, max(0, 0.5 + (0.5 - self.tolerance) * 0.5 + uncertainty)),
                0.0,
                0.0,
                self.demand * 0.55,
            )
        _, when, decision = self.decision
        a = decision.appraisal
        remaining = 0.5 ** ((now - when) / 30)
        danger = a.danger * remaining
        load = self.pressure * emotion.distress
        control = a.control if self.role == "swat" else agency + (a.control - agency) * remaining
        return replace(
            a,
            danger=danger + (1 - danger) * self.demand * 0.55,
            control=control * (1 - 0.45 * load),
            uncertainty=0.5 + (a.uncertainty - 0.5) * remaining,
        )

    def current(self, now, emotion):
        appraisal = self.appraisal(now, emotion)
        response = self.character.tendencies(appraisal, emotion)
        if not self.previous_response or not self.recall:
            return self.adjust(response)
        then, previous = self.previous_response
        inertia = (
            (0.12 + 0.15 * self.practice + 0.19 * self.patience)
            * (1 - appraisal.danger)
            * 0.5 ** ((now - then) / 5)
        )
        return self.adjust(
            replace(
                response,
                **{
                    field: (1 - inertia) * getattr(response, field)
                    + inertia * getattr(previous, field)
                    for field in ("hesitation", "cooperation", "withdrawal", "initiative")
                },
            )
        )

    def adjust(self, decision):
        def offset(value, key, step):
            return min(1.0, max(0.0, value + step * level(self.settings, key)))

        if self.role == "suspect":
            return replace(
                decision,
                self_preservation=offset(decision.self_preservation, "preservation", 0.11),
                hesitation=offset(decision.hesitation, "hesitation", 0.10),
            )
        if self.role == "civilian":
            return replace(decision, withdrawal=offset(decision.withdrawal, "flight", 0.14))
        return decision

    def influence(self, now, emotion):
        if not self.decision:
            return 0
        strength = max(
            0.5 ** ((now - self.decision[1]) / 10),
            2 * max(emotion.arousal, emotion.distress, emotion.fear, emotion.anger),
            self.pressure,
            abs(self.social),
        )
        if now <= self.engaged_until:
            strength = max(strength, 0.6)
        return min(1, strength) if strength >= 0.05 else 0

    def remember(self, seq, now, response):
        self.previous_response = self.decision[1:] if self.decision else None
        self.decision = seq, now, response
        self.evidence_seq = 0

    def _receive(self, row, now, source, details):
        cue, episode = row["expression"], row["episode"]
        expression, intensity = SOCIAL[cue]
        modifier = self.scene.reassurance if expression == "reassurance" else self.scene.uncertainty
        affinity = self.character.personality.affiliation if row.get("squad") is True else 0
        intensity = min(
            1,
            intensity
            * (1 + modifier * self.scene_weight(now))
            * (1 + 0.32 * affinity - 0.20 * self.practice)
            * (1 + 0.22 * level(self.settings, "influence") if self.role == "civilian" else 1),
        )
        signal = SocialSignal(
            now, f"{source}/{episode}", source, self.character.character_id, expression, intensity
        )
        target = EXPRESSION if cue in EXPRESSIONS else WITNESS
        predicted = target == EXPRESSION or cue in ("flight", "cooperation")
        prior = self.character.expectation(target, witnessed=True) if predicted else None
        response = self.character.receive(signal, recall=self.recall, expectation=prior)
        if response is None:
            return None
        weight = self.character.latest.weight
        direction = {"alarm": 1, "ambiguity": 0.5, "reassurance": -1}[expression]
        self.social += weight * (direction - self.social)
        self.strain = 0.0
        key = self.pause_expectation(row)
        self.social_prior = prior.influence if prior else 0.0
        self.bias = 2 * prior.probability - 1 if prior else 0.0
        if direction < 0:
            self.pressure *= 1 - weight
        else:
            self.pressure += (1 - self.pressure) * weight * direction * 0.25
        self.remember(row["seq"], now, response)
        self.evidence_seq = max(
            self.updates.get(k, 0) for k in (target if prior else None, FREEZE, key)
        )
        if not details:
            return None
        return dict(
            signal=asdict(signal),
            composure=response.emotion.composure,
            expectationSeq=self.updates.get(target) if prior else None,
            **asdict(response),
        )

    def pause_expectation(self, row):
        targets = PAUSE_TARGETS.get(row["event"])
        reading = row.get("hesitating")
        key = targets[reading] if targets and type(reading) is bool else None
        self.pause_prior = self.character.expectation(key).influence if key else 0.0
        return key

    def respond(self, row, event, now, *, details=True):
        cue = row["event"]
        if cue == "moraleHistory":
            key = row.get("kind"), row.get("reasonKey")
            if key == ("damage", "Hesitate"):
                return None, "native response, not a new stimulus"
        if not event:
            return None, "unsupported observation"
        if event.time_seconds > now:
            self.decision = None
            return None, "unsupported or invalid observation"
        if cue == "moraleHistory":
            if key in self.seen:
                return None, "history key already observed"
            self.seen.add(key)
        if adjusted(row):
            return None, "intervention or mixed source"
        if cue == "aggressiveStimulus":
            self.last_threat = now
        elif cue == "moraleHistory" and now - self.last_threat <= 2:
            return None, "possible duplicate of recent perceived threat"

        if self.budget_time is not None:
            self.remaining = min(0.35, self.remaining + 0.35 * (now - self.budget_time))
        self.budget_time = now
        if now - self.labels.get(event.label, float("-inf")) < 1 or self.remaining <= 0:
            return None, "duplicate stimulus or burst limit"
        before = self.character.emotion_at(event.time_seconds)
        intensity = max(abs(event.valence_delta), abs(event.arousal_delta))
        available = self.remaining / intensity
        scale = min(1.0, available)
        if event.valence_delta:
            room = 1 - before.valence if event.valence_delta > 0 else 1 + before.valence
            scale = min(scale, room / abs(event.valence_delta))
        # Valence can change at peak arousal
        elif event.arousal_delta > 0:
            scale = min(scale, (1 - before.arousal) / event.arousal_delta)
        if scale <= 0:
            return None, "no emotional headroom"
        self.labels[event.label] = now
        scene = self.scene_weight(now)
        control, uncertainty = self.starting_context(scene)
        if event.arousal_delta > 0:
            sensitivity = 1 + scene * self.scene.uncertainty * (1 - self.resilience)
            scale = min(available, scale * sensitivity)
        self.remaining = max(0, self.remaining - intensity * scale)
        target = STRESS_CUES.get(cue)
        if cue == "visualContact" and row.get("localPlayer") is True:
            target = PLAYER
        prior = self.character.expectation(target) if target else None
        if (cue in STRESS_CUES or cue == "encounter") and (not prior or not prior.observations):
            direction = self.character.expectation(DIRECTION)
            if direction.observations:
                target, prior = DIRECTION, direction
        self.freeze = self.character.expectation(FREEZE).influence
        if cue in ("separation", "reunion"):
            scale *= (0.45 + self.character.personality.affiliation) * (1 - 0.25 * self.practice)
        pause_target = self.pause_expectation(row)
        self.strain = prior.influence if prior else 0.0
        self.bias = 2 * prior.probability - 1 if prior else 0.0
        encounter = cue in ENCOUNTERS or cue == "encounter"
        witness_seq = None
        self.social_prior = 0.0
        uses_response = (
            encounter
            and cue not in CONDITION
            and cue not in ("settled", "resumed", "separation", "reunion")
        )
        if uses_response:
            response = self.character.expectation(RESPONSE)
            self.strain += 0.25 * (1 - abs(self.strain)) * response.influence
            if not prior or not prior.observations:
                self.bias = 2 * response.probability - 1
                if not response.observations and self.last_witness:
                    witnessed, when = self.last_witness
                    if 0 < now - when <= 90:
                        social = self.character.expectation(witnessed, witnessed=True)
                        decay = 0.5 ** ((now - when) / 30)
                        self.bias = (social.probability - 0.5) * decay
                        self.social_prior = social.influence * decay
                        witness_seq = self.updates[witnessed]
        stimulus = replace(
            event,
            valence_delta=event.valence_delta * scale,
            arousal_delta=event.arousal_delta * scale,
            danger=max(0, -event.valence_delta),
            control=min(1, max(0, event.control + control - 0.15 * self.strain)),
            uncertainty=min(
                1,
                max(
                    0,
                    event.uncertainty
                    + (0.5 - self.tolerance) * 0.5
                    + uncertainty
                    + 0.2 * self.social,
                ),
            ),
        )
        response = self.character.respond(stimulus, recall=self.recall, expectation=prior)
        load = max(0, -stimulus.valence_delta, stimulus.arousal_delta)
        self.pressure += (1 - self.pressure) * load * (1 - 0.5 * response.appraisal.familiarity)
        self.remember(row["seq"], event.time_seconds, response)
        self.evidence_seq = max(
            witness_seq or 0,
            self.updates.get(FREEZE, 0),
            self.updates.get(target, 0),
            self.updates.get(pause_target, 0),
            self.updates.get(RESPONSE, 0) if uses_response else 0,
        )
        if not details:
            return None, None
        inputs = asdict(stimulus)
        if not stimulus.adaptation_id:
            inputs.pop("adaptation_id")
        if stimulus.stimulus is None:
            inputs.pop("stimulus")
        return dict(
            inputs=inputs,
            composure=response.emotion.composure,
            witnessSeq=witness_seq,
            expectationSeq=self.updates.get(target),
            responseSeq=self.updates.get(RESPONSE) if encounter else None,
            observedControl=None,
            observedDanger=None,
            observedUncertainty=None,
            nativeTime=row.get("eventTime"),
            **asdict(response),
        ), None
