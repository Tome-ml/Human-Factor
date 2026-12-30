import re
from datetime import datetime
from sys import float_info

from human_factor.data.psychology import CONTEXT, CORE_NAMES, DEMAND, EFFECTS, PROFILE_TRAITS
from semblance import Experience, Personality

LIMITS = (("valence", -1), ("valence", 1), ("arousal", 0), ("arousal", 1))
PROFILES = {name: Personality(*traits) for name, traits in PROFILE_TRAITS.items()}
DUTIES = ("restrain", "report", "collect")
UNAVAILABLE = ("inactive", "surrendered", "unknown")
STAGES = ("calm", *DEMAND, *UNAVAILABLE)
TICK_LISTS = ("eligibleIds", "exposed", "engaged", "contactIds", "travel")


def valid_index(value):
    return type(value) is int and 0 < value <= 2**31 - 1


def index_tick(row):
    sample = row.copy()
    for name in TICK_LISTS:
        values = row.get(name)
        if isinstance(values, list):
            sample[name] = {value for value in values if valid_index(value)}
    return sample


def valid_session(value):
    return (
        isinstance(value, str)
        and len(value) <= 64
        and re.fullmatch(r"[0-9]+-[0-9]+-[0-9]+", value) is not None
    )


def valid_header(row):
    return (
        isinstance(row, dict)
        and isinstance(row.get("event"), str)
        and bool(row["event"])
        and valid_session(row.get("session"))
        and valid_index(row.get("seq"))
        and (row.get("role") is None or isinstance(row["role"], str))
    )


def timestamp(value):
    if isinstance(value, str):
        try:
            parsed = datetime.fromisoformat(value)
            if parsed.tzinfo is not None:
                return parsed.timestamp()
        except (OverflowError, OSError, ValueError):
            pass
    return None


def reading(value):
    return type(value) in (int, float) and -float_info.max <= value <= float_info.max


class ObservationClock:
    """UTC applies until the first game timestamp"""

    def __init__(self):
        self.now = self.game = None

    def read(self, row):
        game = row.get("gameSeconds")
        if reading(game) and game >= 0:
            if self.game is not None and game < self.game:
                return None
            if self.game is None:
                self.now = game if self.now is None else self.now
            else:
                self.now += game - self.game
            self.game = game
        elif game is not None or self.game is not None:
            return None
        else:
            utc = timestamp(row.get("utc"))
            if utc is None or self.now is not None and utc < self.now:
                return None
            self.now = utc
        return self.now


def adjusted(row):
    return row.get("adjustmentSeq") is not None or row.get("stressSource") not in (None, "native")


def native_fields(row):
    return ("stress",) if row.get("role") == "swat" else ("morale", "stress")


def translate(row, observed=None):
    if row.get("event") != "moraleHistory" or row.get("role") == "swat":
        return None
    kind, reason = row.get("kind"), row.get("reasonKey")
    if not isinstance(kind, str) or not isinstance(reason, str):
        return None
    effect = EFFECTS.get((kind, reason))
    if not effect:
        return None
    native = timestamp(row.get("eventTime"))
    when = observed if observed is not None else row.get("gameSeconds")
    if not reading(when):
        when = native if native is not None else timestamp(row.get("utc"))
    elif native is not None and (utc := timestamp(row.get("utc"))) is not None:
        when += native - utc
    if when is not None:
        return Experience(when, *effect)


def native_context(role, native):
    if role not in CONTEXT or not isinstance(native, dict):
        return None
    path = native.get("asset")
    if not isinstance(path, str) or native.get("source") not in ("GetAIArchetype", "Archetype"):
        return None
    package, _, leaf = path.strip(" \n\r\t").casefold().rpartition(".")
    if package.rpartition(" ")[-1] != "/game/blueprints/ai/archetypes/core/" + leaf:
        return None
    prefix = role + "_"
    name = native.get("name")
    if not leaf.startswith(prefix):
        return None
    key = leaf[len(prefix) :]
    if key not in CONTEXT[role]:
        return None
    if name is None:
        return key
    labels = (key, leaf, f"{key} {role}", f"{role} {key}", CORE_NAMES.get(leaf))
    return key if isinstance(name, str) and name.strip().casefold() in labels else None
