from typing import NamedTuple


# Native offsets use hundredths unless marked otherwise
class Native(NamedTuple):
    civilian_min: int
    civilian_max: int
    suspect_min: int
    suspect_max: int
    stress: int
    sight: int
    pause: int  # Tenths of a second
    flee: int
    cohesion: int  # Thousandths
    compliance: int  # Percent change in unarmed morale damage
    ambient: int  # Activity count


# Situation offsets use percentage points independently of native morale
class Situation(NamedTuple):
    control: float = 0
    uncertainty: float = 0
    reassurance: float = 0
    recovery: float = 0


class Mission(NamedTuple):
    key: str
    title: str
    native: Native
    civilian: Situation
    suspect: Situation

    @property
    def familiarity(self):
        return ROUTINE[self.key][0] / 100

    @property
    def occupation(self):
        return ROUTINE[self.key][1] / 100


N, S = Native, Situation
MISSIONS = (
    Mission("gas", "Thank You, Come Again",     N(-10, -2, -4, -3,  8,  3, -6, 12, -9,  13,  0), S(-10, 12, 18,  8), S(-12, 16, -6, -5)),
    Mission("streamer", "23 Megabytes a Second",N( -4,  6, -2,  1,  3, 13, 12,  6, -5,  -6,  2), S(  9, 23,  2, 14), S(  5, 19, -5,  4)),
    Mission("meth", "Twisted Nerve",            N(-14,  2, -7,  2, 11,  6,  9, 15, -6,  -9,  1), S( -6, 18, -9,-18), S(  8, 11,-15,-12)),
    Mission("agency", "The Spider",             N(-12,  3,  1,  2,  2,  9, 11,  3,  4,   8,  1), S(-12, 16, 12, -9), S( 15, -8,  3, 11)),
    Mission("datacenter", "Sinuous Trail",      N(  5,  3,  6,  3,  4, -4, -4, -8, 14,   4,  2), S( 18,-12,  7, 17), S( 14,-13, 14, 12)),
    Mission("beachfront", "Ends of the Earth",  N(  0,  0,-13, -4,  6,  0, 15, -6, 18,  15,  0), S( 10, 10, 12, -3), S(  8, 22, 20,-11)),
    Mission("penthouse", "Ides of March",       N(-13, -4,  2,  3, 13, -3,  3,-12, 16,   6, -1), S(-17, 10, 14,-14), S( 18,-14, 11,  5)),
    Mission("dealer", "Buy Cheap, Buy Twice",   N(  1,  5, -5,  2,  5,  8,  5, 11,  3,  -4,  2), S( 14,  9, -2, 13), S(  9,  8, -6,  1)),
    Mission("valley", "Valley of the Dolls",    N(-10,  8,  4,  2,  1, 14,  7, -5, 10,  -8,  3), S(  3, 21, 21,  5), S( 16, -4,  9,  8)),
    Mission("importer", "Greased Palms",        N( -5,  4, -3,  3,  7,  5, -2,  8, -3,   7,  3), S( 12, 14,  9,  9), S(  4, 14,-10, -2)),
    Mission("coyote", "Rust Belt",              N(-16, -6,  3,  1,  8, 10, 13,  5, 12,  10, -1), S(-21, 19,  5,-20), S( 15,  3,  7, -4)),
    Mission("club", "Neon Tomb",               N(-24,-11, -1,  2,  0, -9,  4,-10,  8,  18, -2), S(-25, 22, 13,-24), S(  6, -4,  6,-14)),
    Mission("hotel", "Hotel",                  N( -8,  4, -1,  1,  5, 10,  5,  9, -4,  -4,  1), S(-11, 19, 13,  4), S(  3, 13, -7,  6)),
    Mission("hospital", "Relapse",             N(-15,  1,  3,  2,  0, -6, -5, -7,  9,  12, -1), S( -8, 11, 23,-12), S( 10, -8, 12, -6)),
    Mission("campus", "Elephant",              N(-21, -7, -4,  1,  0,-10, -9,  4, -8,  19, -2), S(-19, 24, 19,-19), S( -5,  9,-13,-17)),
    Mission("farm", "Carriers of the Vine",    N( -4,  7,  5,  4,  3,  8, 14,-11, 20, -15,  2), S( 11,  8, -8, -5), S( 17, -7, 18,  7)),
    Mission("ridgeline", "A Lethal Obsession", N(  0,  0, -2,  2,  0,  0,  6,-13,  6, -12,  0), S(  0,  0,  0,  0), S( 19,  7,-19,-13)),
    Mission("sins", "Sins of the Father",      N( -7,  2, -1,  4,  0,  2, -3, -9, 13,   9,  0), S( -5, 13, 21,  3), S( 16,-15, 10, 10)),
    Mission("port", "Hide and Seek",           N(-20,  2,  2,  3,  6, 11, 16,  7,  8,   3,  1), S(-18, 24, -5,-22), S( 12,  6,  2, -5)),
    Mission("narcos", "Narcos",                N(-11,  3, -3,  2, 10, -2,  8,  2, 15,  -5,  0), S(  5, 17,-12,-14), S( 13,  2,  8, -8)),
    Mission("dorms", "Dorms",                  N(-13,  4, -8, -2,  4, 12, 17, 13,-12,  -7,  3), S( -9, 20,  1,-17), S( -7, 21, -7,-10)),
    Mission("lawmaker", "Lawmaker",            N(-18, -4, -6,  2, 14, -5,  6, 14,  1,  14, -1), S(-15, 17, 22,-16), S(-10, 18,  1, -7)),
    Mission("rig", "Leviathan",                N( -7,  5,  4,  3, 12, -7, -8, -6, 11,  11,  0), S(  7,  6, 17,  4), S(  9, -9, 13,  2)),
    Mission("boat", "Mirage at Sea",           N(-12,  6, -2,  2,  2, 15, 10, -4,  7,  -3,  2), S( -7, 22, 12, -2), S( 14,  5,  5,  6)),
    Mission("island", "3 Letter Triad",        N( -6, -1,  7,  4,  7,  4,  2,-14, 17, -10,  0), S(-13,  7, -3,-12), S( 21,-16, 15, 14)),
    Mission("fastfood", "Hunger Strike",       N(-14, -3, -9, -1, 10,  1, -3, 16, -4,  16,  0), S(-14, 13, 16, -6), S(-15, 17, -2,-13)),
    Mission("meth_apartments", "Stolen Valor", N( -8,  5, -4,  4,  5, 10,  8,  9, -8,  -3,  2), S(  8, 18, -4,  3), S(  3, 16,-11, -9)),
    Mission("pier", "No Good Deed",            N(-17,  2, -6,  1, 11, -8, -7, 10, -3,  12,  1), S(-16, 21, 17,-11), S( -6, 14,  2,-10)),
    Mission("bank", "All Gods Burn",           N(-19, -5,  2,  2, 15,  5, 12, -3, 12,  16, -1), S(-22, 14,  8,-18), S(  6, 11,  9,-12)),
    Mission("tower", "A New America",          N(-16, -2,  1,  4, 13, -4,  1,-13, 19,   8, -1), S(-14, 18, 11,-15), S( 12, -6, 16,-10)),
    Mission("throttle", "Overdrive",           N(-10,  2,  3,  1,  7,  7,  9,  4, 16,  -5,  1), S( -4, 17, -6,-11), S( 11,  6, 17,  1)),
    Mission("lantern", "No Reservations",      N(-18,  1, -5,  2,  0, -6,  5,  6,  5,   9,  0), S(-12, 23, 15,-13), S( -3, 17,  3,-15)),
    Mission("wetmarket", "Exodus",             N(-11,  1,  4,  2,  0,  3, 11, -8, 14,   2,  0), S(-10, 16,  4,-14), S( 14, -2,  6, -7)),
)

# Civilian familiarity with the area and engagement in routine tasks
ROUTINE = {
    "gas": (-24, 12), "streamer": (34, 42), "meth": (18, -13), "agency": (27, 24),
    "datacenter": (46, 53), "beachfront": (57, 8), "penthouse": (-31, -24),
    "dealer": (14, 37), "valley": (-16, 43), "importer": (33, 49),
    "coyote": (-48, -23), "club": (-34, -44), "hotel": (-29, 6),
    "hospital": (17, 36), "campus": (31, -39), "farm": (44, 21),
    "ridgeline": (0, 0), "sins": (-23, -12), "port": (-51, -34),
    "narcos": (48, -9), "dorms": (25, 14), "lawmaker": (29, -27),
    "rig": (52, 29), "boat": (-28, 33), "island": (-21, -16),
    "fastfood": (-17, 19), "meth_apartments": (39, 26), "pier": (-38, 13),
    "bank": (-32, -36), "tower": (13, -31), "throttle": (26, 32),
    "lantern": (-27, 23), "wetmarket": (9, 38),
}
BY_KEY = {m.key: m for m in MISSIONS}
if ROUTINE.keys() != BY_KEY.keys() or any(abs(v) > 60 for pair in ROUTINE.values() for v in pair):
    raise ValueError("Invalid civilian mission coverage")
if len(BY_KEY) != len(MISSIONS) or len({m.title for m in MISSIONS}) != len(MISSIONS):
    raise ValueError("Duplicate mission")
for m in MISSIONS:
    if (not all(type(v) is int and abs(v) <= limit for v, limit in
                zip(m.native, (25, 15, 15, 10, 20, 15, 20, 20, 20, 20, 3), strict=True))
            or not all(abs(v) <= 25 for v in m.civilian + m.suspect)):
        raise ValueError(m.key)

DIRECTORIES = {
    "gas": "/game/readyornot/level/ron_gas/levels",
    "streamer": "/game/readyornot/level/ron_streamer/levels/editable",
    "meth": "/game/readyornot/level/ron_meth/levels/editable",
    "agency": "/game/readyornot/level/ron_agency/level/editable",
    "datacenter": "/game/readyornot/level/ron_datacenter/levels/editable",
    "beachfront": "/game/readyornot/level/ron_beachfront/levels/editable",
    "penthouse": "/game/readyornot/level/ron_penthouse/level",
    "dealer": "/game/readyornot/level/ron_dealer/levels/editable",
    "valley": "/game/readyornot/level/ron_valley/levels/editable",
    "importer": "/game/readyornot/level/ron_importer/levels/editable",
    "coyote": "/game/readyornot/level/ron_coyote/levels/editable",
    "club": "/game/readyornot/level/ron_club/levels/editable",
    "hospital": "/game/readyornot/level/ron_hospital/levels/editable",
    "campus": "/game/readyornot/level/ron_school/levels/editable",
    "farm": "/game/readyornot/level/ron_farm/levels/editable",
    "ridgeline": "/game/readyornot/level/ron_ridgeline/level",
    "sins": "/game/readyornot/level/ron_sins/levels/editable",
    "port": "/game/readyornot/level/ron_port/editable",
    "narcos": "/game/readyornot/level/dlc_01_home/narcos/levels",
    "dorms": "/game/readyornot/level/dlc_01_home/dorms/level",
    "lawmaker": "/game/readyornot/level/dlc_01_home/lawmaker/levels",
    "rig": "/readyornotdlc2/level/ron_rig/level",
    "boat": "/readyornotdlc2/level/ron_boat/level",
    "island": "/readyornotdlc2/level/ron_island/levels",
    "fastfood": "/readyornotdlc3/level/ron_fastfood/level",
    "meth_apartments": "/readyornotdlc3/level/ron_apartments/level",
    "pier": "/readyornotdlc4/level/ron_pier/level",
    "bank": "/readyornotdlc4/level/ron_bank/level",
    "tower": "/readyornotdlc4/level/ron_tower/level",
    "throttle": "/readyornotdlc5/level/ron_throttle/level",
    "lantern": "/readyornotdlc5/level/ron_lantern/level",
    "wetmarket": "/readyornotdlc5/level/ron_wetmarket",
}
# Hotel has difficulty settings but no confirmed package path
if DIRECTORIES.keys() != BY_KEY.keys() - {"hotel"}:
    raise ValueError("Mission directory mismatch")
ALIASES = {}
for key, directory in DIRECTORIES.items():
    scenario_dir = directory + ("/missions" if key in ("streamer", "lawmaker") else "")
    level = "ron_" + key
    suffix = "_new" if key == "port" else ""
    scenario_name = "_barricaded" if key == "datacenter" else "_barricadedsuspects"
    core = scenario_dir + ("/dev" if key == "port" else "")
    for path in (f"{directory}/{level}_core{suffix}", f"{scenario_dir}/{level}{scenario_name}{suffix}",
                 f"{core}/{level}_barricadedsuspects_core"):
        if path in ALIASES:
            raise ValueError(path)
        ALIASES[path] = BY_KEY[key]


SCENARIOS = {f"ron_{key}_barricadedsuspects_core": mission for key, mission in BY_KEY.items()}
SCENARIOS["ron_hospital_bombthreat_core"] = Mission(
    "hospital", "Relapse", N(-11, 2, 1, 1, 0, -4, -3, -4, 6, 8, -1),
    S(-12, 17, 21, -16), S(8, -3, 16, -10))
SCENARIOS["ron_hotel_raid_core"] = Mission(
    "hotel", "Hotel", N(-6, 2, 2, 1, 0, 6, 3, 5, 7, -2, -1),
    S(-14, 21, 8, -7), S(11, 4, 10, -4))


LEGACY = {path.rsplit("/", 1)[1]: mission for path, mission in ALIASES.items()}


NAMES = {key.removesuffix("_core"): value for key, value in SCENARIOS.items()} | LEGACY | SCENARIOS
for name, mission in list(NAMES.items()):
    for suffix, alias in (("barricadedsuspects", "barricaded_suspects"), ("bombthreat", "bomb_threat")):
        if name.endswith(("_" + suffix, "_" + suffix + "_core")):
            NAMES[name.replace(suffix, alias)] = mission


def scenario(section):
    return NAMES.get(section.strip().casefold())


def resolve(world):
    if not isinstance(world, str):
        return None
    package, _, obj = world.strip().casefold().removeprefix("world ").partition(".")
    leaf = package.rsplit("/", 1)[-1]
    if obj and obj != leaf:
        return None
    if "/" not in package:
        return NAMES.get(leaf)
    if package in ALIASES:
        return ALIASES[package]
    mission = NAMES.get(leaf)
    if mission:
        root = DIRECTORIES.get(mission.key)
        if root and package.startswith(root + "/") and ".." not in package.split("/") and "//" not in package:
            return mission
    return None
