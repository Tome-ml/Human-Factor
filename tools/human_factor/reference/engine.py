import json
import time

from .bridge import follow, publish
from .learning import work_outcome
from .observations import index_tick
from .preferences import (
    TEAMS,
    load_preferences,
    save_preferences,
    score_priority,
    score_stack,
    show_team,
)
from .session import Session


def run(
    path,
    profiles,
    token,
    retention=None,
    *,
    adaptive_start=False,
    launched=False,
    initial=None,
    stream=None,
    seed=None,
):
    memory = path.with_name("semblance-preferences.json")
    preferences, recent, assistance = load_preferences(memory, retention)

    def persist():
        try:
            save_preferences(memory, token, preferences, recent, assistance)
            return "saved"
        except OSError as error:
            print(f"Semblance | preferences in memory only: {error}", flush=True)
            return "unsaved"

    if not memory.exists():
        persist()
    output = path.with_name("semblance-shadow.txt")
    state = Session(profiles, seed)
    last_publish = last_input = float("-inf")
    started = time.monotonic()
    dirty = False
    if launched:
        mode = "Adaptive" if adaptive_start else "Shadow"
        print(f"Human Factor | {mode} | waiting for Ready or Not", flush=True)
    else:
        print(f"Semblance | {path} | waiting for new telemetry", flush=True)
        print("Team   Next     P     N Last  Evidence")
        for team in TEAMS:
            show_team(team, preferences, recent)
    with path.with_name("semblance-shadow.jsonl").open("a", encoding="utf-8") as log:
        if launched:
            log.write(
                json.dumps(dict(source="runtimeStart", locked=True, adaptive=adaptive_start)) + "\n"
            )
            log.flush()
        replaying = stream is not None
        if not replaying:
            stream = follow(path, initial)
        tick_start = None
        for row in stream:
            if row is None:
                now = time.monotonic()
                if not dirty and (replaying or now - last_publish < 1):
                    continue
                if launched and now - max(started, last_input) > 30:
                    from ..environment import running

                    if not running():
                        return
                    started = now
                fresh = state.wall is not None and (replaying or now - last_input < 5)
                stamp = int(state.wall) if fresh else (0 if replaying else int(time.time()))
                if not publish(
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
                    continue
                tick_start = None
                log.flush()
                last_publish, dirty = now, False
                continue

            previous = state.name
            if not state.accept(row):
                continue
            session, observed = state.name, state.clock.now
            if previous != session:
                tick_start = None
                print(
                    "Human Factor connected" if launched else f"Semblance | session {session}",
                    flush=True,
                )
            last_input, dirty = time.monotonic(), True
            event = row["event"]
            if event in ("commandChoice", "adminChoice"):
                stack = event == "commandChoice"
                score = (
                    score_stack(row, preferences, recent)
                    if stack
                    else score_priority(row, assistance)
                )
                if not score:
                    continue
                if stack:
                    state.choices += 1
                log.write(json.dumps(score) + "\n")
                saved = persist()
                if stack and not launched:
                    show_team(score["team"], preferences, recent, saved)
                continue
            if event.startswith("admin"):
                row = work_outcome(state, row, log)
                if row is None:
                    continue
            if event == "shadowTick":
                tick_start = tick_start or time.perf_counter()
                row = index_tick(row)
            targets, source = state.targets(row)
            for actor in targets:
                mind = state.actors[actor]
                experience, decision, prediction = mind.process(row, observed, actor, source)
                if prediction and prediction["updated"]:
                    state.outcomes += 1
                trace(log, state, row, actor, experience, decision, prediction, launched, seed)


def trace(log, state, row, actor, experience, decision, prediction, launched, seed):
    session, seq, observed, inspect = state.name, state.seq, state.clock.now, state.inspect
    event, mind = row["event"], state.actors[actor]
    if (
        event == "shadowTick"
        and launched
        and not prediction
        and actor != inspect
        and mind.stage in ("calm", "inactive")
    ):
        return
    emotion = mind.character.emotion_at(observed)
    log.write(
        json.dumps(
            dict(
                session=session,
                seq=seq,
                utc=row.get("utc"),
                id=actor,
                role=mind.role,
                profile=mind.profile,
                mission=mind.mission.key if mind.mission else None,
                world=mind.world,
                stage=mind.stage,
                source=event,
                experience=experience.label if experience else None,
                nativeContext=mind.context,
                valence=emotion.valence,
                arousal=emotion.arousal,
                learning=dict(update=prediction),
                **(
                    dict(
                        demand=mind.demand,
                        pressure=mind.pressure,
                        distress=emotion.distress,
                        composure=emotion.composure,
                    )
                    if event == "shadowTick"
                    else {}
                ),
                eligible=mind.eligible,
                observedSeconds=observed,
                gameSeconds=row.get("gameSeconds"),
                **(
                    dict(practice=mind.practice, resilience=mind.resilience, traitSeed=seed)
                    if event == "character"
                    else {}
                ),
                **({"decision": decision} if decision else {}),
            ),
            separators=(",", ":"),
        )
        + "\n"
    )
