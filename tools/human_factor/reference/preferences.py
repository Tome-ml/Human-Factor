import json

from semblance import PreferenceLearner

from .learning import RETENTION

PREFERENCE_VERSION = 2
STYLES = ("split", "left", "right")
FIRETEAMS = ("red", "blue")
TEAMS = (*FIRETEAMS, "squad")
PRIORITIES = ("people", "evidence")


def load_preferences(path, retention):
    return open_preferences(path, retention)[1]


def open_preferences(path, retention):
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        if (
            not isinstance(data, dict)
            or type(data.get("version")) is not int
            or data["version"] != PREFERENCE_VERSION
        ):
            raise ValueError("unsupported preference format")
        preferences = PreferenceLearner(STYLES, retention=data.get("retention"))
        teams = data.get("teams")
        if not isinstance(teams, dict) or not teams.keys() <= set(TEAMS):
            raise ValueError("invalid teams")
        recent = {}
        for team, entry in teams.items():
            preferences.restore(team, "stackUp", entry)
            last = entry.get("last")
            if last not in STYLES or entry["weights"][last] < 1:
                raise ValueError("invalid last choice")
            recent[team] = last
        if retention is not None:
            preferences.retention = retention
        assistance = PreferenceLearner(PRIORITIES, retention=RETENTION)
        priorities = data.get("priorities", {})
        if not isinstance(priorities, dict) or not priorities.keys() <= set(FIRETEAMS):
            raise ValueError("invalid assistance teams")
        for team, entry in priorities.items():
            assistance.restore(team, "priority", entry)
        return path, (preferences, recent, assistance)
    except FileNotFoundError:
        pass
    except (OSError, ValueError, RecursionError) as error:
        print(f"Semblance | preferences in memory only: {error}", flush=True)
        path = None
    return path, (
        PreferenceLearner(STYLES, retention=1.0 if retention is None else retention),
        {},
        PreferenceLearner(PRIORITIES, retention=RETENTION),
    )


def save_preferences(path, token, preferences, recent, assistance):
    teams = {
        team: dict(preferences.state(team, "stackUp"), last=last) for team, last in recent.items()
    }
    priorities = {
        team: state
        for team in FIRETEAMS
        if (state := assistance.state(team, "priority"))["observations"]
    }
    data = dict(
        version=PREFERENCE_VERSION,
        retention=preferences.retention,
        teams=teams,
        priorities=priorities,
    )
    temp = path.with_suffix(f".{token}.tmp")
    try:
        temp.write_text(json.dumps(data, allow_nan=False), encoding="utf-8")
        temp.replace(path)
    finally:
        temp.unlink(missing_ok=True)


def predicted_style(prediction):
    # Initial ties favor split
    return max(STYLES, key=prediction.probabilities.get)


def recommendations(stacks, priorities):
    for tag, teams, model, context, minimum in (
        ("P", TEAMS, stacks, "stackUp", 8),
        ("L", FIRETEAMS, priorities, "priority", 4),
    ):
        for team in teams:
            prediction = model.predict(team, context)
            choice = max(prediction.probabilities, key=prediction.probabilities.get)
            probability = prediction.probabilities[choice]
            if prediction.evidence >= minimum and probability >= 0.70:
                yield f"{tag} {team} {choice} {prediction.observations} {probability:.8f}"


def score_priority(row, assistance):
    team, choice = row.get("team"), row.get("choice")
    if (
        team not in FIRETEAMS
        or choice not in PRIORITIES
        or row.get("explicit") is not True
        or row.get("bothVisible") is not True
        or (row.get("automatic") is not None and row["automatic"] is not False)
    ):
        return None
    prior = assistance.observe(team, "priority", choice)
    return dict(
        session=row["session"],
        seq=row["seq"],
        source="adminChoice",
        team=team,
        choice=choice,
        before=prior.probabilities,
        n=prior.observations,
    )


def show_team(team, preferences, recent, saved=""):
    prediction = preferences.predict(team, "stackUp")
    choice = predicted_style(prediction)
    probability = prediction.probabilities[choice]
    if prediction.evidence < 5:
        status = "insufficient"
    elif prediction.majority_lower_bound(choice) < 0.5:
        status = "mixed"
    else:
        status = "leaning"
    print(
        f"{team.title():<6} {choice:<5} {probability:4.0%} {prediction.observations:>5} "
        f"{recent.get(team, '-'):<5} {status:<12} {saved}",
        flush=True,
    )


def score_stack(row, preferences, recent):
    team, choice = row.get("team"), row.get("style")
    if (
        row.get("source") != "player"
        or row.get("action") != "explicit"
        or (row.get("automatic") is not None and row["automatic"] is not False)
        or team not in TEAMS
        or choice not in STYLES
    ):
        return None

    prior = preferences.observe(team, "stackUp", choice)
    predicted = predicted_style(prior)
    recent[team] = choice
    return dict(
        session=row["session"],
        seq=row["seq"],
        utc=row.get("utc"),
        source="stackUp",
        team=team,
        style=choice,
        priorCount=prior.observations,
        predicted=predicted,
        probabilities=prior.probabilities,
        uncertainty=prior.uncertainty(predicted),
        nextPredicted=predicted_style(preferences.predict(team, "stackUp")),
    )
