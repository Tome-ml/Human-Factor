from collections import Counter, defaultdict
from math import isclose

from human_factor.analysis.replay import frame_values
from human_factor.reference.observations import timestamp

from .administration import Administration
from .report import STEPS, finite, summary

ALIASES = {"pace": "MaxWalkSpeed", "cowerDuration": "CivilianCowerActivityDuration"}
RESPONSE_FIELDS = {
    "FocusTurnSpeed",
    "TurnDegreesPerSecond",
    "RequiredTimeTrackingTarget",
    "LastKnownTrackingTime",
    "CallForHelpCoolDownDuration",
    "HFShotConeScale",
    "CoverLandmarkEvaluationCooldown",
}
ATTEMPTS = {
    "reactionAttempt": ("reactionProposal", ("face", "morale", "CivilianCowerActivityDuration")),
    "stressAdjustment": ("stressProposal", ("stress",)),
    "paceAttempt": ("paceProposal", ("MaxWalkSpeed", "MaxAcceleration")),
    "responseAttempt": ("responseProposal", RESPONSE_FIELDS),
}
PROPOSALS = {proposal for proposal, _ in ATTEMPTS.values()}
CHANNELS = {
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


def observe_presets(archetype, expected, observed, errors):
    if not isinstance(archetype, dict):
        return
    for group, actions in archetype.items():
        if not group.endswith(("Noncombat", "Combat")) or not isinstance(actions, list):
            continue
        for action in actions:
            if not isinstance(action, dict) or not isinstance(action.get("source"), str):
                continue
            path = action["source"]
            name = path.rpartition(".")[2]
            if name not in expected or not path.endswith(f"/ActionPresets/{name}.{name}"):
                continue
            for field, goal in expected[name].items():
                value = action.get(field)
                if field.startswith("consideration."):
                    values = action.get("considerationWeights")
                    index = int(field.split(".")[1])
                    if isinstance(values, list) and index < len(values):
                        value = values[index]
                if type(value) not in (float, int):
                    continue
                key = name + "." + field
                if observed.get(key) == "mismatch":
                    continue
                if isclose(value, goal, rel_tol=1e-5, abs_tol=1e-6):
                    observed[key] = "matched"
                else:
                    errors["preset mismatch"] += 1
                    observed[key] = "mismatch"


def confirmed_readback(proposal, attempt, action):
    """None means missing evidence and False means failure"""
    if (
        attempt.get("confirmed") is not True
        or attempt.get("callOk") is False
        or attempt.get("unchanged") is True
    ):
        return False
    if attempt.get("callOk") is not True:
        return None
    if action in ("stress", "morale"):
        stress = action == "stress"
        before = attempt.get("originalStress" if stress else "before")
        after = attempt.get("observedStress" if stress else "after")
        delta = proposal.get("requestedDelta" if stress else "moraleDelta")
        if not all(finite(v) for v in (before, after, delta)):
            return None
        if not stress and "moraleInput" in proposal:
            amount = proposal["moraleInput"]
            return (
                finite(amount)
                and amount > 0
                and 0 < -delta <= min(0.012, before * 0.05, before - 0.1) + 1e-6
                and isclose(amount * 1.15115, -delta, abs_tol=1e-7)
                and after < before
                and amount * 0.70118 - 1e-6 <= before - after <= -delta + 1e-6
            )
        return (
            delta < 0
            and 0 <= after < before
            and before - after <= -delta + 1e-5
            and (
                not stress
                or (
                    proposal.get("originalStress") == before
                    and attempt.get("requestedDelta") == delta
                )
            )
        )
    field = {
        "face": "face",
        "CivilianCowerActivityDuration": "cowerDuration",
        "MaxWalkSpeed": "cap",
        "MaxAcceleration": "cap",
    }.get(action, "requested")
    expected, after = proposal.get(field), attempt.get("after")
    if not finite(expected) or not finite(after):
        return None
    if action == "face":
        return expected in (1, 3, 4, 5) and after == expected and attempt.get("before") == 0
    return (
        expected > 0
        and expected != proposal.get("original")
        and isclose(after, expected, rel_tol=1e-7, abs_tol=1e-7)
    )


class Behavior:
    def __init__(self, presets, *, index_sources=True):
        self.presets = presets
        self.observed = {
            name + "." + field: "unobserved" for name, values in presets.items() for field in values
        }
        self.admin = Administration()
        self.movement, self.effects = Counter(), Counter()
        self.opportunities = Counter()
        self.systems = defaultdict(Counter)
        self.worlds = set()
        self.manual_switch = False
        self.native_outcomes = {}
        self.sources = {} if index_sources else None
        self.edits = {}
        self.break_at, self.lost = 0, {}
        self.held, self.confirmed_edits, self.attempts = set(), set(), {}
        self.readbacks, self.started = {}, {}
        self.pending = set()
        self.eligible, self.trials, self.proposals, self.recent = {}, {}, {}, {}

    def close_intervals(self, now, metrics):
        if now is not None:
            for start in self.eligible.values():
                if now >= start:
                    metrics.measure("eligibleIntervalSeconds", now - start)
        self.eligible.clear()

    def close_world(self, metrics):
        metrics.counts["unclosed temporary edits"] += len(self.pending)
        metrics.counts["unlinked manual cleanup"] += len(self.trials)
        self.break_at = 0
        self.edits.clear()
        self.lost.clear()
        self.pending.clear()
        self.trials.clear()
        self.proposals.clear()
        self.recent.clear()
        self.readbacks.clear()
        self.started.clear()

    def index_source(self, row):
        event, current, index = row["event"], row["session"], row["seq"]
        actor = row.get("id")
        if event in ATTEMPTS or event in ("adminAttempt", "lost"):
            if not (row.get("unchanged") is True and row.get("confirmed") is False):
                self.edits[actor] = index
        if event == "lost":
            self.lost[actor] = index
        boundary = max(self.break_at, self.lost.get(actor, 0))
        clock = row.get("gameSeconds")
        moment = clock if clock is not None else timestamp(row.get("utc"))
        self.sources[current, index] = (
            event,
            actor,
            moment,
            clock is not None,
            self.edits.get(actor, 0),
            boundary,
        )
        if event in (
            "socialSignal",
            "nativeResponse",
            "playerNoise",
            "earlyResponse",
            "hesitationChoice",
            "change",
            "aggressiveStimulus",
            "officerPressure",
            "visualContact",
            "encounter",
        ):
            self.native_outcomes[current, actor, index] = {
                k: row[k]
                for k in (
                    "event",
                    "expression",
                    "influenced",
                    "localPlayer",
                    "aggressive",
                    "eligible",
                    "stationary",
                    "cueSeq",
                    "hesitating",
                    "stressSource",
                    "stress",
                    "previousStress",
                    "sender",
                    "episode",
                    "sense",
                    "gameSeconds",
                    "adjustmentSeq",
                    "stage",
                )
                if k in row
            }

    def observe(self, row, current_mode, metrics):
        if self.sources is not None:
            self.index_source(row)
        event, actor, index = row["event"], row.get("id"), row["seq"]
        counts, errors = metrics.counts, metrics.errors
        if event == "character" and self.presets:
            observe_presets(row.get("nativeArchetype"), self.presets, self.observed, errors)
        self.activity(row, current_mode, metrics)
        if event in ("character", "change", "lost"):
            clock = row.get("gameSeconds")
            for field, link in (("morale", "moraleProposalSeq"), ("stress", "adjustmentSeq")):
                check = self.readbacks.pop((actor, field), None)
                if not check or row.get(link) != check[0] or not finite(clock) or clock <= check[1]:
                    continue
                if finite(row.get(field)):
                    self.systems[field]["resampled"] += 1
                    if row[field] == check[2]:
                        self.held.add(check[3])
                        self.systems[field]["persisted"] += 1
                        metrics.stages["persisted"] += 1
                        metrics.measure("persistenceSeconds", clock - check[1])
        trial_cleanup = event in ("stressAdjustment", "manualEnd") and self.manual(
            row, current_mode, metrics
        )
        if event in ("runtimeError", "staleFrame", "frameRejected"):
            counts[event] += 1
            errors[row.get("operation") or event] += 1
        if event == "officerActivity":
            counts["officer " + (row.get("state") or "unknown")] += 1
        if current_mode == "shadow" and not trial_cleanup:
            if (
                event in ATTEMPTS
                or event in ("adminOrder", "stackPreferenceApplied", "adminDispatched")
                or event == "navigation"
                and row.get("state") == "attempted"
            ):
                errors["shadow intervention"] += 1
        if event.startswith("admin") and not self.admin.observe(row, metrics):
            return
        if event in ("adminOrder", "adminVerified", "adminUnverified", "adminLateVerified"):
            self.systems["admin " + (row.get("kind") or "unknown")][event] += 1
        if event == "stackPreferenceApplied":
            counts["stack preference applied"] += 1
        if event == "adminOrder" and row.get("retry"):
            counts["admin retry"] += 1
        if event in (
            "adminStart",
            "adminEnd",
            "adminResumed",
            "adminUnverified",
            "adminOrder",
            "adminOwner",
            "adminVerified",
            "adminReleased",
            "adminObstruction",
        ):
            counts[event] += 1
        if event in PROPOSALS:
            if event == "paceProposal":
                self.movement["eligible"] += 1
            metrics.stages["eligible proposals"] += 1
            self.proposals[index] = row
            if len(self.proposals) > 256:
                del self.proposals[next(iter(self.proposals))]
        elif event in ATTEMPTS:
            self.attempt(row, metrics)
        elif event in ("responseEnd", "restoration", "responseHeld", "paceHeld", "expressionEnd"):
            self.persistence(row, metrics)
        elif event == "spacingCandidate":
            self.movement["proposed"] += 1

    def activity(self, row, current_mode, metrics):
        event, actor = row["event"], row.get("id")
        now = row.get("gameSeconds")
        counts, errors = metrics.counts, metrics.errors
        if event in (
            "visualContact",
            "encounter",
            "hesitationChoice",
            "officerPressure",
            "aggressiveStimulus",
            "moraleHistory",
            "socialSignal",
            "playerNoise",
            "spacingCandidate",
        ):
            self.opportunities[event] += 1
        if event in ("character", "change", "lost") and actor:
            if row.get("eligible") is True and now is not None:
                self.eligible.setdefault(actor, now)
            elif actor in self.eligible and (event == "lost" or row.get("eligible") is False):
                start = self.eligible.pop(actor)
                if now is not None:
                    metrics.measure("eligibleIntervalSeconds", now - start)
        if event in ("character", "cowerAvailability") and row.get("role") == "civilian":
            n = row.get("cowerActivities")
            counts[
                "cower unknown" if n is None else "cower available" if n > 0 else "cower absent"
            ] += 1
        if event == "shadowTick":
            if isinstance(row.get("eligibleIds"), list) and now is not None:
                present = set(row["eligibleIds"])
                for subject in self.eligible.keys() - present:
                    metrics.measure("eligibleIntervalSeconds", now - self.eligible.pop(subject))
                for subject in present:
                    self.eligible.setdefault(subject, now)
            counts[current_mode + " ticks"] += 1
            metrics.measure("luaMeanPollMs", row.get("meanPollMs"))
        if event == "ownedActions" and isinstance(row.get("actions"), list):
            counts["owned action snapshots"] += 1
            for action in row["actions"]:
                if (
                    isinstance(action, dict)
                    and isinstance(action.get("class"), str)
                    and finite(action.get("runs"))
                ):
                    item = self.systems["owned " + action["class"]]
                    item["samples"] += 1
                    item["positive run counts"] += action["runs"] > 0
        if event in ("responseUnresolved", "actionObservationUnavailable"):
            counts[event] += 1
            if event == "responseUnresolved":
                errors["cleanup"] += 1
        if event == "frameReceived":
            metrics.measure("roundTripGameMs", row.get("roundTripGameMs"))
            counts["received frames"] += 1
        if event in ("nativeResponse", "hesitationEdge", "resumed", "settled"):
            cue = row.get("expression", event)
            if event == "hesitationEdge":
                if type(row.get("active")) is not bool:
                    errors["invalid hesitation edge"] += 1
                    return
                cue = "hesitation began" if row["active"] else "hesitation ended"
            self.effects[cue or "unknown"] += 1
            if actor in self.recent and now is not None:
                when = self.recent[actor]
                if 0 < now - when <= 6:
                    self.effects["following confirmed edit"] += 1
                    del self.recent[actor]
        if event == "lost":
            self.recent.pop(actor, None)

    def manual(self, row, current_mode, metrics):
        event, actor = row["event"], row.get("id")
        counts, errors = metrics.counts, metrics.errors
        trial_cleanup = False
        if event == "stressAdjustment" and actor is not None:
            if (
                row.get("source") == "manual"
                and current_mode == "adaptive"
                and row.get("confirmed") is True
            ):
                self.trials[actor] = row
            elif row.get("source") == "restore":
                trial = self.trials.pop(actor, None)
                trial_cleanup = bool(
                    trial
                    and trial["seq"] == row.get("trialSeq")
                    and trial.get("observedStress") == row.get("originalStress")
                    and trial.get("callOk") is True
                )
                if row.get("trialSeq") is None:
                    counts["unlinked manual cleanup"] += 1
                elif (
                    not trial_cleanup
                    or row.get("confirmed") is not True
                    or row.get("callOk") is not True
                    or not finite(row.get("observedStress"))
                    or not finite(trial.get("originalStress"))
                    or abs(row["observedStress"] - trial["originalStress"]) > 1e-5
                ):
                    errors["cleanup"] += 1
        if event == "manualEnd":
            if self.trials.pop(actor, None):
                counts["unlinked manual cleanup"] += 1
            counts["manual " + (row.get("result") or "unknown")] += 1
        return trial_cleanup

    def attempt(self, row, metrics):
        event, current = row["event"], row["session"]
        actor, now = row.get("id"), row.get("gameSeconds")
        stages, counts, errors = metrics.stages, metrics.counts, metrics.errors
        if event == "stressAdjustment" and row.get("source") != "adaptive":
            counts["manual adjustments"] += 1
            return
        action = row.get("action") or ("pace" if event == "paceAttempt" else "stress")
        action = ALIASES.get(action, action)
        proposal = self.proposals.get(row.get("proposalSeq"))
        if event == "paceAttempt" and proposal:
            action = proposal.get("field") or action
        expected, supported = ATTEMPTS[event]
        valid = (
            action in supported
            and proposal
            and actor is not None
            and proposal.get("id") == actor
            and proposal.get("event") == expected
            and proposal.get("field", action) == action
        )
        identity = current, actor, row.get("proposalSeq"), action
        if identity in self.attempts:
            errors["duplicate attempt"] += 1
            return
        rejected = row.get("callOk") is False or row.get("unchanged") is True
        self.attempts[identity] = False if rejected else row.get("callOk")
        self.systems[action]["attempted"] += 1
        if rejected:
            self.systems[action]["rejected"] += 1
            stages["rejected"] += 1
        if event == "paceAttempt":
            self.movement["attempted"] += 1
        if not valid:
            errors["unlinked attempt"] += 1
        readback = confirmed_readback(proposal, row, action) if valid else False
        stages["attempts"] += 1
        stages["calls succeeded"] += int(row.get("callOk") is True)
        if readback:
            self.confirmed_edits.add(identity)
            self.started[identity] = now
            if action in ("morale", "stress") and finite(now):
                link = row["seq"] if action == "stress" else row["proposalSeq"]
                value = row["observedStress" if action == "stress" else "after"]
                self.readbacks[actor, action] = link, now, value, identity
            if event == "paceAttempt":
                self.movement["confirmed"] += 1
            self.systems[action]["confirmed"] += 1
            stages["confirmed"] += 1
            if action != "face" and now is not None:
                self.recent[actor] = now
        else:
            if readback is None:
                counts["missing readback evidence"] += 1
            else:
                errors["unconfirmed readback"] += 1
        if (
            valid
            and action not in ("face", "morale", "stress")
            and (readback or row.get("unchanged") is not True)
        ):
            self.pending.add((actor, action, row["proposalSeq"]))

    def persistence(self, row, metrics):
        event, current, actor = row["event"], row["session"], row.get("id")
        stages, counts, errors = metrics.stages, metrics.counts, metrics.errors
        if event in ("responseEnd", "restoration"):
            field = row.get("field")
            token = actor, field, row.get("proposalSeq")
            if row.get("proposalSeq") is None:
                counts["restorations without proposal ID"] += 1
                return
            if token not in self.pending:
                errors["unlinked restoration"] += 1
                return
            result = row.get("result") or "unknown"
            if result in ("restored", "revised", "native override", "expired"):
                self.pending.remove(token)
            else:
                errors["cleanup"] += 1
            if field in ("MaxWalkSpeed", "MaxAcceleration"):
                self.movement["superseded" if result == "native override" else result] += 1
            stages[result] += 1
            self.systems[field][result] += 1
        if event in ("responseHeld", "paceHeld") or (
            event in ("expressionEnd", "restoration")
            and row.get("field") not in ("MaxWalkSpeed", "MaxAcceleration")
            and (row.get("heldSeconds") or 0) > 0
        ):
            field = row.get("field", "MaxWalkSpeed" if event == "paceHeld" else "face")
            identity = current, actor, row.get("proposalSeq"), field
            start, end = self.started.get(identity), row.get("gameSeconds")
            if (
                not finite(row.get("heldSeconds"))
                or row["heldSeconds"] <= 0
                or not finite(start)
                or not finite(end)
                or end <= start
                or row["heldSeconds"] > end - start + 0.00011
                or identity in self.held
            ):
                counts["unverified persistence"] += 1
            elif (
                event in ("paceHeld", "responseHeld")
                and (actor, field, row.get("proposalSeq")) not in self.pending
            ):
                errors["unlinked persistence"] += 1
            else:
                self.held.add(identity)
                if event == "paceHeld":
                    self.movement["persisted"] += 1
                metrics.measure("persistenceSeconds", row.get("heldSeconds"))
                self.systems[field]["persisted"] += 1
                stages["persisted"] += 1
        if event == "expressionEnd":
            counts[row.get("endReason") or "unclassified face end"] += 1
            if (current, actor, row.get("proposalSeq"), "face") not in self.confirmed_edits:
                counts["unlinked face sample"] += 1
                return
            blend, target = row.get("requestedBlend"), row.get("targetReadback")
            if finite(blend) and finite(target):
                metrics.measure("faceBlendTargetError", abs(blend - target))
            held, end, requested = (
                row.get(k) for k in ("heldSeconds", "windowSeconds", "requestedSeconds")
            )
            metrics.measure("observedFaceLowerBoundSeconds", held)
            metrics.measure("requestedFaceSeconds", requested)
            if (
                row.get("censored") is False
                and row.get("interrupted") is False
                and all(map(finite, (held, end, requested)))
                and 0 <= held <= end
                and requested > 0
            ):
                timing = (
                    "shorter"
                    if end < requested
                    else "longer"
                    if held > requested
                    else "within sample interval"
                )
                counts["face duration " + timing] += 1


FIELDS = (
    "face",
    "morale",
    "stress",
    "MaxWalkSpeed",
    "MaxAcceleration",
    "CivilianCowerActivityDuration",
    *sorted(RESPONSE_FIELDS),
)


def proposals(row):
    match row["event"]:
        case "reactionProposal":
            return [
                name
                for key, name in (
                    ("face", "face"),
                    ("moraleDelta", "morale"),
                    ("cowerDuration", "CivilianCowerActivityDuration"),
                )
                if finite(row.get(key))
            ]
        case "responseProposal":
            return [row.get("field")]
        case "paceProposal":
            return [row.get("field", "MaxWalkSpeed")]
        case "stressProposal":
            return ["stress"]
    return []


def effects(rows, behavior):
    table = {name: dict.fromkeys(STEPS, 0) for name in FIELDS}
    sampled = False
    for row in rows:
        if row["event"] in PROPOSALS:
            for name in proposals(row):
                if name in table:
                    table[name]["eligible"] += 1
        samples = row.get("diagnostic")
        if not isinstance(samples, dict):
            if not row.get("model"):
                continue
            samples = {row.get("id"): row["model"]}
        for sample in samples.values():
            if not isinstance(sample, dict) or not isinstance(sample.get("proposal"), str):
                continue
            try:
                values = frame_values(sample["proposal"])
            except (ValueError, IndexError):
                continue
            sampled = True
            for name, channels in CHANNELS.items():
                # Hesitation gates morale changes but cannot request one on its own
                if name != "MaxAcceleration" and any(
                    values.get(k) for k in channels if k != "hesitationMs"
                ):
                    table[name]["proposed"] += 1
    for name, cells in table.items():
        if not sampled or name not in CHANNELS or name == "MaxAcceleration":
            cells["proposed"] = None
        counts = behavior.systems[name]
        for key in ("attempted", "confirmed", "persisted", "rejected"):
            cells[key] = counts[key]
        cells["overridden"] = (
            None if name in ("morale", "stress", "face") else counts["native override"]
        )
        if name in ("morale", "stress") and not counts["resampled"]:
            cells["persisted"] = None
        cells["unconfirmed"] = cells["attempted"] - cells["confirmed"]
    return table


def combat_psychology(rows, native):
    actors, previous, proposals = {}, {}, {}
    baselines, attempts, closures = defaultdict(list), Counter(), Counter()
    cone, groups = Counter(), defaultdict(lambda: {False: [], True: []})
    last_seq = None
    sampled = False
    for row in rows:
        event, actor, now = row["event"], row.get("id"), row["gameSeconds"]
        if last_seq is not None and last_seq + 1 != row["seq"]:
            previous.clear()
        last_seq = row["seq"]
        if event == "character" and row.get("role") == "suspect":
            asset = row.get("nativeArchetype") or {}
            actors.setdefault(
                actor,
                dict(
                    seconds=0.0,
                    samples=0,
                    contactSamples=0,
                    timingFrames=0,
                    archetype=asset.get("asset"),
                    archetypeAccuracy=asset.get("Accuracy"),
                    override=asset.get("bAccuracyOverride"),
                    baselines={},
                    performance=[],
                    native=[],
                    recovery=[],
                    proposals=[],
                ),
            )
        if (
            actor in actors
            and event in ("lost", "change", "character")
            and row.get("stage") != "combat"
        ):
            previous.pop(actor, None)
        if event == "shadowTick":
            active = {}
            contacts = set(row.get("contactIds") or ())
            diagnostic = row.get("diagnostic") or {}
            combat = row.get("combatNative") or {}
            sampled |= bool(contacts or combat)
            for key, stage in (row.get("stages") or {}).items():
                if not key.isdecimal():
                    continue
                i = int(key)
                person = actors.get(i)
                if person is None:
                    continue
                sample = diagnostic.get(key, {})
                perf = sample.get("performance")
                sampled |= bool(perf)
                if stage == "combat":
                    person["samples"] += 1
                    if i in previous and 0 <= now - previous[i] <= 3:
                        person["seconds"] += now - previous[i]
                    active[i] = now
                elif stage == "alert" and i in contacts:
                    person["contactSamples"] += 1
                elif person["samples"] and stage in ("calm", "suspicious") and perf:
                    person["recovery"].append(dict(perf, time=now))
                if stage in ("combat", "alert") and (view := combat.get(key)):
                    person["native"].append(dict(view, time=now))
                    if all(
                        finite(view.get(k))
                        for k in ("aimErrorDeg", "speed", "targetSpeed", "rangeM", "coneScale")
                    ):
                        identity = row["session"], i, view.get("shotConeSeq"), "HFShotConeScale"
                        applied = identity in native.confirmed_edits and view["coneScale"] > 1
                        if applied or (
                            view.get("baseRay")
                            and view["coneScale"] == 1
                            and not view.get("coneSeq")
                        ):
                            band = 5 * int(view["rangeM"] // 5)
                            motion = (
                                "moving"
                                if max(view["speed"], view["targetSpeed"]) > 10
                                else "still"
                            )
                            group = f"#{i} {view.get('weapon')} {band}-{band + 5}m {motion}"
                            groups[group][applied].append(view["aimErrorDeg"])
                if "\nK " in sample.get("proposal", ""):
                    try:
                        requested = frame_values(sample["proposal"])
                    except (ValueError, IndexError):
                        continue
                    person["timingFrames"] += 1
                    person["proposals"].append(
                        dict(
                            time=now,
                            stage=stage,
                            **{
                                k: requested[k]
                                for k in ("turn", "settle", "tracking", "cone")
                                if k in requested
                            },
                        )
                    )
                if perf and (stage == "combat" or (stage == "alert" and i in contacts)):
                    person["performance"].append(dict(perf, time=now, stage=stage))
            previous = active
        if event == "responseProposal" and actor in actors and row.get("combatTiming") is True:
            field = row.get("field")
            proposals[row["seq"]] = (actor, field)
            if finite(row.get("original")):
                actors[actor]["baselines"].setdefault(field, row["original"])
        token = row.get("proposalSeq")
        if event == "responseEnd" and proposals.get(token) == (actor, row.get("field")):
            closures[row.get("result", "unknown")] += 1
            if row["field"] == "HFShotConeScale":
                cone[row.get("result", "unknown")] += 1
    for person in actors.values():
        for field, base in person["baselines"].items():
            baselines[field].append(base)
        for name in ("pressure", "load", "motor", "attention", "latency"):
            person[name] = summary([r[name] for r in person["performance"] if finite(r.get(name))])
        person["combatPressure"] = summary(
            [
                r["pressure"]
                for r in person["performance"]
                if r["stage"] == "combat" and finite(r.get("pressure"))
            ]
        )
        person["recoveredMotor"] = summary(
            [r["motor"] for r in person["recovery"] if finite(r.get("motor"))]
        )

    def linked(records):
        return sum(proposals.get(seq) == (actor, field) for _, actor, seq, field in records)

    attempts.update(
        eligible=len(proposals),
        attempted=linked(native.attempts),
        rejected=linked(key for key, ok in native.attempts.items() if ok is False),
        confirmed=linked(native.confirmed_edits),
        persisted=linked(native.held),
        overridden=closures["native override"],
    )

    def scales(records):
        return linked(key for key in records if key[-1] == "HFShotConeScale")

    cone.update(
        attempted=scales(native.attempts),
        confirmed=scales(native.confirmed_edits),
        persisted=scales(native.held),
    )
    rays = {
        group: {"base": summary(errors[False]), "applied": summary(errors[True])}
        for group, errors in groups.items()
    }
    return dict(
        actors=actors,
        confirmedCombat=sum(p["samples"] > 0 for p in actors.values()),
        exposureSeconds=sum(p["seconds"] for p in actors.values()),
        contacts=sum(p["contactSamples"] for p in actors.values()) if sampled else None,
        timingFrames=sum(p["timingFrames"] for p in actors.values()),
        adjustments=attempts,
        baselines={k: summary(v) for k, v in baselines.items()},
        closures=closures,
        cone=cone,
        aimErrorDeg=rays,
        dispersionEdited=bool(cone["confirmed"]),
        observedAccuracy=None,
    )
