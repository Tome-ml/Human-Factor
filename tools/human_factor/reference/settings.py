import json
from importlib.resources import files

from human_factor import data

GAMEPLAY = json.loads(files(data).joinpath("gameplay.json").read_bytes())
RESEARCH = json.loads(files(data).joinpath("research.json").read_bytes())
DEFAULTS = {key: rule[0] for key, rule in GAMEPLAY["controls"].items()}


def effective(values: dict) -> dict[str, int]:
    if not isinstance(values, dict) or values.keys() - DEFAULTS.keys():
        raise ValueError("Unknown gameplay settings")
    for key, value in values.items():
        if type(value) is not int or not 0 <= value <= GAMEPLAY["controls"][key][1]:
            raise ValueError(f"Invalid {key}")
    return DEFAULTS | values


def level(settings: dict[str, int], name: str) -> int:
    return settings[name] - 2
