from collections import deque
from zlib import crc32

from human_factor.data.psychology import CONDITION, ENCOUNTERS

from .character import Mind
from .learning import ATTEMPTS, EXPRESSIONS
from .observations import ObservationClock, timestamp, valid_header, valid_index
from .settings import DEFAULTS, effective


class Session:
    def __init__(self, profiles, seed=None):
        self.profiles = profiles
        self.seed = seed
        self.settings = DEFAULTS
        self.retired = deque(maxlen=64)
        self.begin("-", ObservationClock())

    def begin(self, name, clock):
        self.name = name
        self.seq = self.choices = self.outcomes = 0
        self.clock = clock
        self.wall = self.inspect = None
        self.assignments = {}
        self.actors = {}

    def accept(self, row):
        if not valid_header(row):
            return False
        current, index = row["session"], row["seq"]
        if current != self.name:
            if current in self.retired:
                return False
            clock = ObservationClock()
            if clock.read(row) is None:
                return False
            settings = effective(row.get("gameplay", {}))
            self.retired.append(self.name)
            self.begin(current, clock)
            self.settings = settings
        else:
            previous = self.clock.now
            if index <= self.seq or (moment := self.clock.read(row)) is None:
                return False
            if index != self.seq + 1 or moment - previous > 90:
                self.assignments.clear()
                for mind in self.actors.values():
                    mind.discontinuity(moment)
        self.seq = index
        self.wall = self.clock.now if self.clock.game is None else timestamp(row.get("utc"))
        return True

    def release_work(self, actor):
        for order in tuple(self.assignments):
            if self.assignments[order].get("id") == actor:
                del self.assignments[order]

    def forget(self, actor):
        self.release_work(actor)
        gone = self.actors.pop(actor, None)
        if gone:
            for mind in self.actors.values():
                mind.witnessed.pop(gone.character.character_id, None)
                mind.witnessed_distress.pop(gone.character.character_id, None)

    def register(self, actor, role):
        identity = f"{self.name if self.seed is None else self.seed}/{actor}"
        profile = self.profiles[crc32(identity.encode()) % len(self.profiles)]
        self.actors[actor] = Mind(identity, role, profile, self.settings)

    def targets(self, row):
        if not self.settings["enabled"]:
            return (), None
        event, actor = row["event"], row.get("id")
        actors = self.actors
        if event == "shadowTick":
            target = row.get("inspect")
            self.inspect = target if type(target) is int and 0 <= target <= 2**31 - 1 else None
            return sorted(actors), None
        if not valid_index(actor):
            return (), None
        if event in ("character", "change", "moraleHistory"):
            role = row.get("role")
            if role not in ("suspect", "civilian", "swat") or (
                role == "swat" and event == "moraleHistory"
            ):
                return (), None
            if actor not in actors:
                if len(actors) >= 512:
                    return (), None
                self.register(actor, role)
            elif actors[actor].role != role:
                self.forget(actor)
                return (), None
            if event == "character" and row.get("controllerChanged") is True:
                self.release_work(actor)
                actors[actor].discontinuity(self.clock.now)
            return [actor], None
        mind = actors.get(actor)
        if mind is None:
            return (), None
        if event == "lost":
            self.forget(actor)
            return (), None
        if event == "expressionEnd":
            if (
                valid_index(row.get("proposalSeq"))
                and row["proposalSeq"] == mind.face_proposal
                and row.get("endReason") in ("neutral after request", "neutral between samples")
                and row.get("censored") is False
            ):
                mind.expressed, mind.face_proposal = False, None
            return (), None
        if event in ATTEMPTS or event in ("responseEnd", "restoration", "cleanBaseline"):
            return [actor], None
        role = mind.role
        if role != row.get("role"):
            return (), None
        if event == "socialSignal":
            sender, expression = row.get("sender"), row.get("expression")
            if (
                type(sender) is not int
                or sender == actor
                or sender not in actors
                or not isinstance(expression, str)
            ):
                return (), None
            source = actors[sender]
            if source.role == "swat" and expression != "downed":
                return (), None
            if source.influenced or (source.expressed and expression in EXPRESSIONS):
                return (), None
            return [actor], source.character.character_id
        if event not in ENCOUNTERS and event not in (
            "earlyResponse",
            "cowerAvailability",
            "playerNoise",
            "nativeResponse",
            "encounter",
            "hesitationChoice",
        ):
            return (), None
        if (
            role == "swat"
            and event not in CONDITION
            and event not in ("encounter", "separation", "reunion")
        ):
            return (), None
        return [actor], None
