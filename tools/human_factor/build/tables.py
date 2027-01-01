import json
import sys
from pathlib import Path

from human_factor.data import missions, psychology

from human_factor.build.acquire import write_changed
from human_factor.reference import learning as learn
from human_factor.reference import observations as obs
from human_factor.reference.settings import GAMEPLAY, RESEARCH


def generate(output):
    names = missions.NAMES | missions.ALIASES
    data = {
        "gameplay": GAMEPLAY,
        "research": RESEARCH,
        "profiles": {
            name: [
                p.valence_sensitivity,
                p.arousal_sensitivity,
                p.recovery_half_life_seconds,
                p.agency,
                p.affiliation,
                p.caution,
                p.social_susceptibility,
            ]
            for name, p in obs.PROFILES.items()
        },
        "order": list(obs.PROFILES),
        "contexts": psychology.CONTEXT,
        "training": psychology.TRAINING,
        "combat": psychology.COMBAT,
        "core": psychology.CORE_NAMES,
        "onsets": psychology.ONSET,
        "effects": {k: v for (kind, k), v in psychology.EFFECTS.items() if kind == "damage"},
        "encounters": psychology.ENCOUNTERS,
        "social": psychology.SOCIAL,
        "demand": psychology.DEMAND,
        "duties": obs.DUTIES,
        "condition": list(psychology.CONDITION),
        "expressions": learn.EXPRESSIONS,
        "attempts": sorted(learn.ATTEMPTS),
        "targets": learn.PAUSE_TARGETS,
        "stress": learn.STRESS_CUES,
        "retention": learn.RETENTION,
        "missions": {
            k: [m.key, m.civilian, m.suspect, m.familiarity, m.occupation] for k, m in names.items()
        },
        "roots": missions.DIRECTORIES,
    }
    encoded = json.dumps(data, separators=(",", ":"), sort_keys=True)
    chunks = (f'R"HF({encoded[i : i + 8000]})HF"' for i in range(0, len(encoded), 8000))
    write_changed(output, "constexpr char table_data[] =\n" + "\n".join(chunks) + ";\n")


if __name__ == "__main__":
    generate(Path(sys.argv[1]))
