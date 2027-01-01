import json
import time

from human_factor.data.psychology import CONTEXT

from .behavior import combat_timing, duties, proposal, responsiveness, task_performance
from .learning import EXPRESSION, WITNESS
from .observations import UNAVAILABLE
from .preferences import recommendations
from .settings import level


def follow(path, initial=None):
    try:
        if initial is None:
            stat = path.stat()
            inode, offset = stat.st_ino, stat.st_size
        else:
            inode, offset = initial
    except FileNotFoundError:
        inode, offset = None, 0
    while True:
        try:
            stat = path.stat()
            if stat.st_ino != inode or stat.st_size < offset:
                inode, offset = stat.st_ino, 0
            if stat.st_size > offset:
                with path.open("rb") as stream:
                    stream.seek(offset)
                    while line := stream.readline():
                        if not line.endswith(b"\n"):
                            break
                        offset += len(line)
                        try:
                            row = json.loads(line)
                        except ValueError:
                            continue
                        if isinstance(row, dict):
                            yield row
        except (FileNotFoundError, PermissionError):
            pass
        yield None
        time.sleep(0.1)


def frame(mind, actor, now):
    state = mind.character.emotion_at(now)
    line = f"{actor} {mind.profile} {state.valence:.8f} {state.arousal:.8f}"
    if mind.protected or mind.observation_only or mind.stage in UNAVAILABLE:
        return line
    if mind.role == "swat":
        strength = mind.influence(now, state)
        yield_pct = max(
            1,
            round(8 + 10 * mind.character.personality.affiliation)
            + 3 * level(mind.settings, "spacing"),
        )
        if strength:
            yield_pct += round(4 * mind.decision[2].hesitation * state.composure * strength)
        decision = mind.current(now, state)
        task = task_performance(mind, now, state, appraisal=decision.appraisal)
        timing = responsiveness(mind, now, state, task=task)
        scores = " ".join(map(str, duties(mind, now, state, decision, task).values()))
        return (
            line
            + f"\nM {actor} swat 0 {min(19, yield_pct)} 0\nJ {actor} {scores}"
            + f"\nR {actor} 0 {timing['turn']:.2f} {timing['settle']:.2f} {timing['tracking']:.2f}"
        )
    p = proposal(mind, now, state)
    if p:
        seq = mind.decision[0]
        line += (
            f" {mind.role} {seq} {p['recovery']:.8f} {p['face']} {p['blend']:.6f}"
            f" {p['duration']:.6f} {p['willingness']:.6f}"
        )
        if "cower" in p:
            line += f"\nM {actor} {mind.role} {seq} 0 0 {p['cower']:.2f}"
        line += f"\nH {actor} {seq} {p['pause']} {p['help']:.2f} {p.get('orient', 0):.2f}"
        if mind.role != "civilian" and "cone" not in p:
            line += f"\nR {actor} {seq} {p['turn']:.2f} {p['settle']:.2f} {p['tracking']:.2f}"
    timing = p or combat_timing(mind, now, state)
    if timing and "cone" in timing:
        line += (
            f"\nK {actor} {timing['turn']:.2f} {timing['settle']:.2f}"
            f" {timing['tracking']:.2f} {timing['cone']:.2f}"
        )
    return line


def inspection(mind, now):
    def display(value):
        return "<0.01" if 0 < value < 0.005 else f"{value:.2f}"

    e = mind.character.emotion_at(now)
    p = mind.character.personality
    memory = mind.character.memory
    lines = [
        f"TRAITS   {mind.profile}   agency {p.agency:.2f}   affiliation {p.affiliation:.2f}   caution {p.caution:.2f}",
        f"Sensitivity V/A {p.valence_sensitivity:.2f}/{p.arousal_sensitivity:.2f}   recovery {p.recovery_half_life_seconds:.0f}s",
        f"Social sensitivity {p.social_susceptibility:.2f}   uncertainty tolerance {mind.tolerance:.2f}",
        f"Valence {e.valence:+.2f}   arousal {display(e.arousal)}   composure {display(e.composure)}",
        f"Fear {display(e.fear)}   anger {display(e.anger)}   distress {display(e.distress)}   residue {display(mind.pressure)}",
        f"Memory {mind.character.experience_count}   "
        + (" / ".join(x.label for x in memory[-2:]) or "-"),
    ]
    if mind.role in CONTEXT:
        lines.insert(
            3, f"Model demand {mind.demand:.2f}   residual strain {mind.pressure * e.distress:.2f}"
        )
    if mind.role in ("swat", "suspect"):
        timing = combat_timing(mind, now, e) or responsiveness(mind, now, e)
        lines.insert(
            2,
            f"Practice {mind.practice:.2f}   resilience {mind.resilience:.2f}   "
            f"turn {timing['turn']:+.2f}%   settle {timing['settle']:+.2f}%   "
            f"tracking {timing['tracking']:+.2f}%",
        )
    social = next((x for x in reversed(memory) if x.signal), None)
    lines.append(
        f"Social   {social.signal.expression}   weight {social.weight:.2f}   "
        f"{now - social.time_seconds:.0f}s ago"
        if social
        else "Social   -"
    )
    if mind.influence(now, e):
        when = mind.decision[1]
        d = mind.current(now, e)
        tendency = max(
            ("cooperation", "hesitation", "avoidance", "withdrawal", "initiative"),
            key=lambda key: getattr(d, key),
        )
        lines.extend(
            (
                f"Tendency   {tendency}   input {now - when:.0f}s ago   control {d.appraisal.control:.2f}",
                f"Cooperate {d.cooperation:.2f}   hesitate {d.hesitation:.2f}",
                f"Preservation {d.self_preservation:.2f}   uncertainty {d.appraisal.uncertainty:.2f}",
                f"Avoid {d.avoidance:.2f}   withdraw {d.withdrawal:.2f}   initiate {d.initiative:.2f}",
            )
        )
    else:
        lines.append("Decision   -")
    if mind.last_update:
        key, old, new = mind.last_update
        estimates = []
        for label in mind.updates:
            if label == key:
                continue
            estimate = mind.character.expectation(label, witnessed=label in (WITNESS, EXPRESSION))
            if estimate.observations:
                estimates.append(f"{label} {estimate.probability:.2f}")
        lines.append(
            f"LEARNED {mind.accepted}   last {key} {old:.2f} -> {new.probability:.2f}"
            f"   SD {new.uncertainty:.2f}   n={new.observations}"
        )
        if estimates:
            lines.append("P   " + "   ".join(estimates))
    else:
        lines.append("LEARNED 0   prior only")
    return "|".join(lines)


def publish(
    output,
    token,
    state,
    stamp,
    fresh,
    adaptive_start,
    preferences,
    assistance,
    dirty,
    log,
    tick_start,
    replaying,
):
    """Permission errors and Windows sharing violations return False"""
    session, seq = state.name, state.seq
    actors, inspect, observed = state.actors, state.inspect, state.clock.now
    temp = output.with_suffix(f".{token}.tmp")
    lines = [f"{token} {stamp} {session if fresh else '-'} {seq if fresh else 0}"]
    if fresh:
        if adaptive_start:
            lines.append("A")
        if state.settings["learning"] and state.settings["enabled"]:
            lines.extend(recommendations(preferences, assistance))
        for actor in sorted(actors):
            lines.append(frame(actors[actor], actor, observed))
        if inspect is not None:
            details = inspection(actors[inspect], observed) if inspect in actors else ""
            lines.append(f"D {state.choices} {state.outcomes} {inspect} {details[:1024]}")
    try:
        payload = ("\n".join(lines) + "\n").encode("ascii")
        oversized = len(payload) >= 65536
        if oversized:
            if dirty:
                log.write(
                    json.dumps(
                        dict(source="oversizeFrame", session=session, seq=seq, size=len(payload))
                    )
                    + "\n"
                )
            payload = f"{token} {stamp} - 0\n".encode("ascii")
        temp.write_bytes(payload)
        temp.replace(output)
    except PermissionError:
        return False
    if dirty and fresh and not oversized and tick_start is not None:
        sample = dict(
            source="publishedFrame", session=session, seq=seq, actors=len(actors), size=len(payload)
        )
        if not replaying:
            sample["processingMs"] = (time.perf_counter() - tick_start) * 1000
        log.write(json.dumps(sample) + "\n")
    return True
