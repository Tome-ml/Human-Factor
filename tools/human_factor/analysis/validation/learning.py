from bisect import bisect_left
from collections import Counter, defaultdict
from statistics import fmean

from human_factor.data.psychology import DEMAND, SOCIAL
from semblance import Expectation

from human_factor.reference import learning as learn
from human_factor.reference import observations

from .report import finite, summary


def valid_model(row):
    if not isinstance(row.get("source"), str):
        return False
    if row["source"] == "publishedFrame":
        return (
            type(row.get("seq")) is int
            and isinstance(row.get("session"), str)
            and type(row.get("actors")) is int
            and row["actors"] >= 0
        )
    if "learning" not in row:
        return True
    if (
        not isinstance(row["learning"], dict)
        or type(row.get("id")) is not int
        or row.get("mission") is not None
        and not isinstance(row["mission"], str)
        or row.get("eligible") is not None
        and type(row["eligible"]) is not bool
        or any(row.get(k) is not None and not finite(row[k]) for k in ("gameSeconds", "practice"))
        or "distress" in row
        and not finite(row["distress"])
        or "practice" in row
        and not finite(row.get("resilience"))
    ):
        return False
    u = row["learning"].get("update")
    if u is None:
        return True
    if (
        not isinstance(u, dict)
        or not isinstance(u.get("forecasts", {}), dict)
        or any(type(u[k]) is not bool for k in ("updated", "witnessed", "coldStart") if k in u)
        or not all(
            isinstance(p, dict) and finite(p.get("p")) and 0 <= p["p"] <= 1
            for p in u.get("forecasts", {}).values()
        )
        or not all(
            isinstance(u[k], list) and all(isinstance(x, str) for x in u[k])
            for k in ("cancelled", "expired")
            if k in u
        )
        or u.get("target") is not None
        and not isinstance(u["target"], str)
    ):
        return False
    return not u.get("updated") or (
        isinstance(u.get("target"), str)
        and type(u.get("outcome")) is bool
        and finite(u.get("prediction"))
    )


def native_outcome(actor, raw, target, start, origin, prior):
    outcome = None
    cue = raw.get("expression")
    if (
        raw.get("adjustmentSeq") is not None
        or raw.get("stressSource") not in (None, "native")
        or raw.get("stage") in ("inactive", "unknown")
        or raw["event"] == "nativeResponse"
        and raw.get("influenced") is not False
    ):
        return None
    if raw["event"] == "socialSignal" and target == learn.EXPRESSION:
        outcome = learn.EXPRESSIONS.get(cue)
    elif (raw["event"] == "socialSignal" and target == learn.WITNESS) or (
        raw["event"] == "nativeResponse" and target == learn.RESPONSE
    ):
        if cue in ("flight", "cooperation") and not raw.get("influenced"):
            outcome = cue == "flight"
    elif (
        target == learn.PLAYER and raw["event"] == "playerNoise" and raw.get("localPlayer") is True
    ):
        outcome = raw.get("aggressive")
    elif (
        target == learn.FREEZE
        and raw["event"] == "hesitationChoice"
        and raw.get("eligible") is True
    ):
        outcome = raw.get("stationary")
    elif target in learn.PAUSES and raw["event"] == "earlyResponse" and raw.get("cueSeq") == start:
        source = origin.get("event")
        initial = origin.get("hesitating")
        if (
            source in learn.PAUSE_TARGETS
            and type(initial) is bool
            and target == learn.PAUSE_TARGETS[source][initial]
            and raw.get("eligible") is True
            and origin.get("eligible") is True
            and finite(raw.get("gameSeconds"))
            and finite(origin.get("gameSeconds"))
            and 0.2499 <= raw["gameSeconds"] - origin["gameSeconds"] <= 1.0001
            and (
                source != "socialSignal"
                or origin.get("sense") == "sight"
                and origin.get("influenced") is False
                and origin.get("sender") not in (actor, None)
            )
        ):
            outcome = raw.get("hesitating")
    elif (
        target == learn.DIRECTION
        and raw["event"] == "change"
        and raw.get("stressSource") == "native"
    ) or learn.STRESS_CUES.get(raw["event"]) == target:
        before, after = prior.get("anchor"), raw.get("stress")
        if not finite(before) or not finite(after) or before <= 0 or after < 0:
            return None
        if target == learn.DIRECTION:
            if (
                raw.get("eligible") is True
                and raw.get("previousStress") == before
                and raw.get("stage") in DEMAND
                and before != after
            ):
                outcome = after > before
        elif (
            origin.get("stress") == before
            and origin.get("event") == raw["event"]
            and abs(before - after) > 1e-5
        ):
            outcome = after > before
    return outcome


class Learning:
    def __init__(self):
        self.learning = Counter()
        self.outcomes = defaultdict(Counter)
        self.predictions = {}
        self.witnesses = set()
        self.observed_episodes, self.closed = set(), set()
        self.sequence = {}
        self.missions, self.variants, self.traits = set(), set(), set()
        self.begin_world(None)

    def begin_world(self, name):
        self.current = name
        self.highwater = 0
        self.posterior = {}
        self.seen, self.first, self.learned, self.emotional = set(), {}, {}, {}
        self.forecasts, self.accepted, self.awaiting = {}, {}, {}

    def officer_forecast(self, row, admin, metrics):
        world, index, prior = row.get("session"), row.get("seq"), row.get("forecastSeq")
        probability = row.get("probability")
        link = row.get("orderSeq"), row.get("targetId"), row.get("id"), row.get("kind")
        if (
            not isinstance(world, str)
            or type(index) is not int
            or type(prior) is not int
            or not finite(probability)
            or not 0 <= probability <= 1
        ):
            metrics.errors["invalid administrative forecast"] += 1
        elif (
            row["source"] == "adminForecast"
            and prior == index
            and admin.evidence.get((world, prior)) == ("adminOwner", *link)
            and (world, prior) not in self.predictions
        ):
            self.predictions[world, prior] = link, probability
            admin.counts["officer forecasts"] += 1
        elif (
            row["source"] == "adminOutcome"
            and prior < index
            and type(row.get("interrupted")) is bool
            and admin.evidence.get((world, index))
            == ("adminInterrupted" if row["interrupted"] else "adminVerified", *link)
            and self.predictions.get((world, prior)) == (link, probability)
        ):
            self.predictions[world, prior] = None
            admin.counts["linked officer outcomes"] += 1
        else:
            metrics.errors["unlinked administrative forecast"] += 1

    def observe(self, row, native, metrics):
        if not valid_model(row):
            metrics.errors["invalid model observation"] += 1
            return
        source = row["source"]
        if source in ("adminForecast", "adminOutcome"):
            self.officer_forecast(row, native.admin, metrics)
            return
        if source == "oversizeFrame":
            metrics.errors["oversize frame"] += 1
        if source == "publishedFrame":
            metrics.measure("pythonTickToPublishMs", row.get("processingMs"))
            metrics.counts["empty frames"] += row.get("actors") == 0
            return
        if source == "runtimeStart":
            metrics.counts["runtime lock acquired"] += int(row.get("locked") is True)
        if "learning" not in row:
            return
        if not isinstance(row.get("session"), str) or type(row.get("seq")) is not int:
            metrics.errors["invalid model observation"] += 1
            return
        actor, now = row["id"], row.get("gameSeconds")
        current = row["session"]
        if self.current != current:
            self.closed.add(self.current)
            self.begin_world(current)
        key = current, actor
        if (
            current in self.closed
            or row["seq"] < self.highwater
            or row["seq"] <= self.sequence.get(key, 0)
        ):
            metrics.errors["invalid prediction order"] += 1
            return
        self.highwater = row["seq"]
        self.sequence[key] = row["seq"]
        if current not in native.worlds:
            metrics.errors["unmatched model world"] += 1
            return
        if actor not in self.seen:
            self.seen.add(actor)
            metrics.counts["characters"] += 1
            metrics.counts["resolved archetypes"] += int(bool(row.get("nativeContext")))
            if row.get("role") in ("civilian", "suspect") and not row.get("nativeContext"):
                metrics.counts["fallback archetypes"] += 1
            metrics.counts["unknown mission"] += int(not row.get("mission"))
            if now is not None:
                self.first[actor] = now
        if isinstance(row.get("world"), str):
            self.variants.add(row["world"])
        if row.get("mission"):
            self.missions.add(row["mission"])
        if "practice" in row:
            self.traits.add((row["practice"], row["resilience"]))
        if source == "socialSignal" and row.get("decision"):
            metrics.counts["witnessed cues"] += 1
        if source == "shadowTick":
            metrics.counts["actor ticks"] += 1
        if "distress" in row:
            before = self.emotional.get(actor)
            if before is not None:
                metrics.counts["distress falling"] += int(row["distress"] < before)
                metrics.counts["sustained distress"] += int(before > 0 and row["distress"] > 0)
            self.emotional[actor] = row["distress"]
        if row.get("decision"):
            self.decision(row, metrics)
        update = row["learning"].get("update")
        if update:
            self.update(row, update, native, metrics)

    def decision(self, row, metrics):
        actor, now = row["id"], row.get("gameSeconds")
        metrics.stages["decisions"] += 1
        learned = actor in self.learned and self.learned[actor] < row["seq"]
        eligible = row.get("eligible") is True
        if eligible:
            metrics.stages["model with eligible pawn"] += 1
            if learned:
                self.learning["later eligible decisions"] += 1
                if actor in self.awaiting and now is not None:
                    metrics.measure(
                        "updateToEligibleDecisionSeconds", now - self.awaiting.pop(actor)
                    )

    def update(self, row, update, native, metrics):
        current, actor, now = row["session"], row["id"], row.get("gameSeconds")
        if update.get("baselineRestored"):
            self.learning["reopened after restoration"] += 1
        for cause in ("expired", "cancelled"):
            for label in update.get(cause, ()):
                self.forecasts.pop((actor, label), None)
                self.outcomes[label][cause] += 1
        target = update.get("target")
        token = actor, target
        prediction = self.forecasts.pop(token, None) if update.get("updated") else None
        for label, prior in update.get("forecasts", {}).items():
            if (actor, label) in self.forecasts:
                self.outcomes[label]["superseded"] += 1
            self.forecasts[actor, label] = row["seq"], prior, row["source"]
            self.outcomes[label]["forecast"] += 1
        self.learning["cancelled forecasts"] += len(update.get("cancelled", ()))
        self.learning["expired forecasts"] += len(update.get("expired", ()))
        if not update.get("updated"):
            self.check_forecasts(actor, update, metrics)
            if update.get("rejection"):
                self.learning["rejected"] += 1
                self.learning["reason " + str(update["rejection"])] += 1
                if update.get("rejection") in (
                    "intervention",
                    "verified unchanged",
                    "prior native intervention",
                    "censored or duplicate response",
                    "unverified or influenced witness source",
                ):
                    self.learning[update["rejection"]] += 1
            return
        start = update.get("forecastSeq")
        if type(start) is not int or start >= row["seq"]:
            metrics.errors["invalid prediction order"] += 1
            return
        if start <= self.accepted.get(token, 0):
            metrics.errors["duplicate update"] += 1
            return
        if not prediction or prediction[0] != start or prediction[1]["p"] != update["prediction"]:
            metrics.errors["unmatched prediction"] += 1
            return
        raw = native.native_outcomes.get((current, actor, row["seq"]))
        if not raw or raw["event"] != row["source"]:
            metrics.errors["unmatched native outcome"] += 1
            return
        source = native.sources.get((current, start))
        _, _, end, game, edit, boundary = native.sources[current, row["seq"]]
        if (
            not source
            or start < boundary
            or source[0] != prediction[2]
            or source[1] != (None if source[0] == "shadowTick" else actor)
            or edit > start
            and target not in (learn.PLAYER, learn.WITNESS, learn.EXPRESSION)
        ):
            metrics.errors["unmatched prediction"] += 1
            return
        when = source[2]
        if (
            when is None
            or end is None
            or source[3] != game
            or game
            and row.get("gameSeconds") != end
            or not 0 < end - when <= learn.horizon(target) + 1e-6
            or not finite(update.get("elapsed"))
            or abs(end - when - update["elapsed"]) > 1e-5
        ):
            metrics.errors["invalid prediction order"] += 1
            return
        origin = native.native_outcomes.get((current, actor, start), {})
        outcome = native_outcome(actor, raw, target, start, origin, prediction[1])
        if outcome is not update["outcome"] or bool(update.get("witnessed")) != (
            raw["event"] == "socialSignal"
        ):
            metrics.errors["unmatched native outcome"] += 1
            return
        prior = self.posterior.get(token, Expectation())
        after = prior.updated(outcome, learn.RETENTION, 0.5 if update.get("witnessed") else 1.0)
        expected = dict(
            prediction=prior.probability,
            uncertainty=prior.uncertainty,
            posterior=after.probability,
            posteriorUncertainty=after.uncertainty,
            observations=after.observations,
            evidence=after.support,
        )
        if (
            any(not finite(update.get(k)) or abs(update[k] - v) > 1e-8 for k, v in expected.items())
            or not finite(prediction[1].get("sd"))
            or abs(prediction[1]["sd"] - prior.uncertainty) > 1e-8
            or update.get("priorCount", prior.observations) != prior.observations
            or update.get("coldStart", prior.observations == 0) != (prior.observations == 0)
        ):
            metrics.errors["unmatched prediction"] += 1
            return
        if update.get("witnessed"):
            episode = current, raw.get("sender"), raw.get("episode")
            if (
                episode[1:] != (update.get("sender"), update.get("episode"))
                or raw.get("influenced") is not False
                or raw.get("sense") != "sight"
            ):
                metrics.errors["unverified witness"] += 1
                return
            if (
                type(episode[1]) is not int
                or episode[1] == actor
                or type(episode[2]) is not int
                or episode[2] <= 0
                or (actor, episode) in self.observed_episodes
            ):
                metrics.errors["unverified witness"] += 1
                return
            self.learning["repeated witnesses"] += episode in self.witnesses
            self.witnesses.add(episode)
            self.observed_episodes.add((actor, episode))
        self.posterior[token] = after
        self.check_forecasts(actor, update, metrics)
        self.outcomes[target]["accepted"] += 1
        self.outcomes[target]["after restoration"] += update.get("afterRestoration") is True
        self.outcomes[target][
            {True: "eligible", False: "ineligible", None: "unknown"}[row.get("eligible")]
        ] += 1
        if isinstance(row.get("stage"), str):
            self.outcomes[target]["stage " + row["stage"]] += 1
        self.accepted[token] = start
        if actor not in self.learned:
            self.learning["characters"] += 1
            if actor in self.first and now is not None:
                metrics.measure("firstUpdateSeconds", now - self.first[actor])
        self.learned[actor] = row["seq"]
        if now is not None:
            self.awaiting[actor] = now
        self.learning["accepted"] += 1
        self.learning["cold start"] += prior.observations == 0
        self.learning[
            {True: "eligible", False: "ineligible", None: "eligibility unknown"}[
                row.get("eligible")
            ]
        ] += 1

    def check_forecasts(self, actor, update, metrics):
        for label, issued in update.get("forecasts", {}).items():
            token = actor, label
            prior = self.posterior.get(token, Expectation())
            expected = dict(
                p=prior.probability, sd=prior.uncertainty, windowSeconds=learn.horizon(label)
            )
            if any(
                not finite(issued.get(k)) or abs(issued[k] - v) > 1e-8 for k, v in expected.items()
            ):
                self.forecasts.pop(token, None)
                metrics.errors["unmatched prediction"] += 1

    def summarize(self):
        self.learning["distinct witnessed episodes"] = len(self.witnesses)
        issued = sum(counts["forecast"] for counts in self.outcomes.values())
        self.learning["issued"] = issued
        self.learning["unresolved"] = issued - self.learning["accepted"]
        self.learning["coverage"] = self.learning["accepted"] / issued if issued else None


ROLES = ("civilian", "suspect", "swat")
STATES = (
    "fear",
    "anger",
    "distress",
    "composure",
    "valence",
    "arousal",
    "activation",
    "control",
    "selfPreservation",
)


def research(rows, behavior, issues):
    people, decisions, forecasts, outcomes, social = {}, [], {}, [], []
    unpaired = []
    rejected, points, active, previous = Counter(), defaultdict(list), {}, {}
    native_ticks = evaluations = ticks = adaptive_ticks = frames = 0
    complete_ticks = True
    detailed = False
    signals, awaiting_response = Counter(), {}
    resolved = set()
    boundary = last_seq = 0
    for row in rows:
        seq, event, actor, now = row["seq"], row["event"], row.get("id"), row["gameSeconds"]
        if seq != last_seq + 1:
            boundary = seq
            previous.clear()
        last_seq = seq
        if prior := row.get("ownerPrediction"):
            forecasts[prior["id"], prior["target"], seq] = dict(prior, issuedAt=now)
        if event in ("character", "change", "lost", "shadowTick"):
            for key in active if event == "shadowTick" else (actor,):
                if active.get(key) and key in previous and now - previous[key] <= 4:
                    people[key]["activeSeconds"] += now - previous[key]
                previous[key] = now
        if event in ("character", "change", "moraleHistory") and actor and row.get("role") in ROLES:
            if actor not in people:
                people[actor] = dict(
                    role=row["role"],
                    observations=0,
                    activeSeconds=0.0,
                    decisions=0,
                    recalls=0,
                    labels=Counter(),
                    updates=0,
                    effects=[],
                )
            person = people[actor]
            person["observations"] += 1
            if row["role"] == "swat" and event == "character":
                person["officerKind"] = row.get("officerKind", "unclassified")
                person["pawnClass"] = row.get("pawnClass")
                person["controllerClass"] = row.get("controllerClass")
            if row["role"] != "swat" and event != "moraleHistory" and "morale" in row:
                status = (
                    row.get("moraleStatus", "readable") if finite(row["morale"]) else "unavailable"
                )
                if status not in ("available", "readable"):
                    person.setdefault("moraleGaps", Counter())[
                        row.get("moraleSource") or "unknown"
                    ] += 1
                person["moraleStatus"] = status
                person["moraleSource"] = row.get("moraleSource")
            for key in observations.native_fields(row):
                if finite(row.get(key)):
                    points[key].append(row[key])
            if event != "moraleHistory":
                active[actor] = row.get("stage") not in (None, "inactive", "surrendered", "unknown")
        if actor in people and row.get("sight") and event in ("perceptionStatus", "runtimeError"):
            people[actor]["sight"] = row["sight"]
            if row.get("exception"):
                people[actor].setdefault("perceptionErrors", []).append(
                    dict(seq=seq, operation=row["operation"], exception=row["exception"])
                )
        if event == "lost":
            active.pop(actor, None)
            previous.pop(actor, None)
        if event == "socialSignal":
            signals["witnessed"] += 1
        if event == "shadowTick":
            ticks += 1
            adaptive_ticks += row.get("mode") == "adaptive"
            complete_ticks &= "diagnostic" in row
            samples = row.get("diagnostic") or {}
            native_ticks += len(samples)
        else:
            frames += event == "frameReceived"
            samples = {row.get("modelActor", actor): row["model"]} if row.get("model") else {}
            evaluations += int(row.get("evaluated") is True)
        for key, data in samples.items():
            key = int(key)
            if key not in people or not isinstance(data, dict) or "fear" not in data:
                continue
            detailed = True
            person = people[key]
            decision = data.get("decision", {})
            for name in STATES:
                value = data.get(name, decision.get(name))
                if finite(value):
                    points[name].append(value)
            if "arousal" in person and person["arousal"] > data["arousal"]:
                points["arousalRecovery"].append(person["arousal"] - data["arousal"])
            person["arousal"] = data["arousal"]
            person["peakFear"] = max(person.get("peakFear", 0), data["fear"])
            if decision:
                label = decision["experience"]
                recalled = decision["familiarity"] > 0 or decision["rememberedAdversity"] != 0
                person["decisions"] += 1
                person["labels"][label] += 1
                person["recalls"] += int(recalled)
                decisions.append(dict(id=key, seq=seq, recalled=recalled, **decision))
                if signal := awaiting_response.pop(key, None):
                    signal["nextHesitationChange"] = decision["hesitation"] - signal["hesitation"]
                if event == "socialSignal":
                    kind = SOCIAL[row["expression"]][0]
                    signals[kind] += 1
                    social.append(
                        dict(
                            id=key,
                            seq=seq,
                            cue=row["expression"],
                            kind=kind,
                            distress=data["distress"],
                            hesitation=decision["hesitation"],
                        )
                    )
                    awaiting_response[key] = social[-1]
            for update in data.get("learning", []):
                target = update["target"]
                if "issued" in update:
                    forecasts[key, target, seq] = dict(id=key, issuedAt=now, **update)
                elif "rejected" in update:
                    rejected[update["rejected"]] += 1
                elif "posterior" in update:
                    token = key, target, update["forecastSeq"]
                    prior = forecasts.get(token)
                    paired = bool(
                        prior
                        and token not in resolved
                        and boundary <= prior["issued"] == token[2] < seq
                        and prior["issuedAt"] < now
                        and prior["prediction"] == update["prediction"]
                        and update.get("seq") == seq
                        and type(update.get("outcome")) is bool
                    )
                    resolved.add(token)
                    record = dict(id=key, paired=paired, observedAt=now, **update)
                    if not paired:
                        unpaired.append(record)
                        continue
                    outcomes.append(record)
                    person["updates"] += 1

    for _, actor, proposal, field in sorted(behavior.confirmed_edits):
        if actor in people:
            people[actor]["effects"].append(dict(proposal=proposal, field=field))
    recorded = dict(
        actorTicks=native_ticks if ticks and complete_ticks else None,
        modelObservations=native_ticks + evaluations if detailed else None,
        actorFrames=frames,
        adaptiveTicks=adaptive_ticks,
    )
    roles = {}
    for role in ROLES:
        group = [p for p in people.values() if p["role"] == role]
        roles[role] = dict(
            characters=len(group),
            observations=sum(p["observations"] for p in group),
            activeSeconds=sum(p["activeSeconds"] for p in group),
            decisions=sum(p["decisions"] for p in group) if detailed else None,
            influenced=sum(bool(p["effects"]) for p in group),
        )
    output = dict(
        recorded=recorded,
        roles=roles,
        characters=people,
        native={k: summary(points[k]) for k in ("morale", "stress")},
    )
    if not detailed:
        return output
    labels = sum(len(p["labels"]) for p in people.values())
    signals["accepted"] = len(social)
    signals["rejected"] = signals["witnessed"] - len(social)
    by_target = defaultdict(list)
    for update in outcomes:
        by_target[update["target"]].append(update)
    targets = {}
    for target, observations_for_target in sorted(by_target.items()):
        losses, baseline, times, positives = [], [], [], [0]
        for u in observations_for_target:
            outcome = u["outcome"]
            losses.append((u["prediction"] - outcome) ** 2)
            # The baseline excludes outcomes unknown at forecast time
            issued = forecasts[u["id"], target, u["forecastSeq"]]["issuedAt"]
            n = bisect_left(times, issued)
            baseline.append(((positives[n] + 1) / (n + 2) - outcome) ** 2)
            times.append(u["observedAt"])
            positives.append(positives[-1] + outcome)
        targets[target] = dict(
            n=len(losses),
            positive=positives[-1],
            brier=fmean(losses),
            priorRateBrier=fmean(baseline),
            neutralBrier=0.25,
        )
    output.update(
        psychology={k: summary(points[k]) for k in (*STATES, "arousalRecovery")},
        saturation=sum(
            v >= 0.99 for k in ("fear", "anger", "distress", "arousal") for v in points[k]
        ),
        individualPeakFear=summary([p["peakFear"] for p in people.values() if "peakFear" in p]),
        memory=dict(
            experiences=len(decisions),
            distinctCharacterLabels=labels,
            repeated=len(decisions) - labels,
            recalls=sum(d["recalled"] for d in decisions),
            characters=sum(p["recalls"] > 0 for p in people.values()),
            duplicateRecords=issues["duplicate or unordered"],
            decisions=decisions,
        ),
        learning=dict(
            accepted=len(outcomes),
            characters=sum(p["updates"] > 0 for p in people.values()),
            witnessed=sum(u["witnessed"] for u in outcomes),
            targets=Counter(u["target"] for u in outcomes),
            predictions=list(forecasts.values()),
            updates=outcomes,
            unpaired=unpaired,
            rejections=rejected,
            scores=targets,
            eligibleOpportunities=sum(p["eligible"] for p in forecasts.values()),
            eligibleOutcomes=sum(u["eligible"] for u in outcomes),
        ),
        social=dict(counts=signals, responses=social),
    )
    return output


def combat_step(target, before, limit):
    if abs(target) < 3:
        target = 0
    elif abs(target - before) < 3:
        return before
    return max(before - limit, min(before + limit, target))


def linked_edits(rows, behavior, differences, updates):
    # Face IDs reveal neither blend nor duration
    channels = {
        "face": ("face",),
        "morale": ("cooperation", "hesitationMs"),
        "CivilianCowerActivityDuration": ("cower",),
        "stress": ("stress",),
        "FocusTurnSpeed": ("turn", "orientation"),
        "TurnDegreesPerSecond": ("turn",),
        "RequiredTimeTrackingTarget": ("settle",),
        "LastKnownTrackingTime": ("tracking",),
        "HFShotConeScale": ("cone",),
        "CallForHelpCoolDownDuration": ("help",),
        "MaxWalkSpeed": ("pace",),
        "MaxAcceleration": ("pace",),
    }
    changed = {(d["seq"], d["id"]): d["BC"] for d in differences if d["BC"]}
    indexed = {r["seq"]: r for r in rows}
    accepted = {(u["id"], u["seq"]) for u in updates if u.get("paired") is True}
    ends = {
        (r.get("id"), r.get("proposalSeq"), r.get("field")): r.get("result")
        for r in rows
        if r["event"] in ("responseEnd", "restoration")
    }
    linked = []
    for session, actor, seq, field in sorted(behavior.confirmed_edits):
        proposal = indexed[seq]
        frame = proposal.get("frameSeq") or proposal.get("tickSeq")
        source = indexed.get(frame, {})
        sample = (source.get("diagnostic") or {}).get(str(actor))
        if not sample and source.get("modelActor", source.get("id")) == actor:
            sample = source.get("model")
        if not sample:
            continue
        evidence = sample.get("evidenceSeq")
        delta = changed.get((frame, actor), {})
        channel = next((k for k in channels.get(field, ()) if k in delta), None)
        if channel == "face" and proposal.get("face") != delta[channel][1]:
            continue
        if channel == "pace" and proposal.get("context") in ("task spacing", "player spacing"):
            b, c = (min(19, value + 4) for value in delta[channel])
            if b == c:
                continue
        if channel and proposal.get("combatTiming"):
            before = proposal.get("previousPercent")
            if not finite(before):
                continue
            limit = 10 if channel == "cone" else 6
            b, c = (combat_step(target, before, limit) for target in delta[channel])
            if b == c or c != proposal.get("appliedPercent"):
                continue
        if channel and (actor, evidence) in accepted and evidence <= frame < seq:
            linked.append(
                dict(
                    id=actor,
                    field=field,
                    proposal=seq,
                    frame=frame,
                    evidence=evidence,
                    channel=channel,
                    BC=delta[channel],
                    original=proposal.get("original"),
                    requested=proposal.get("requested"),
                    persisted=(session, actor, seq, field) in behavior.held,
                    end=ends.get((actor, seq, field)),
                )
            )
    return linked
