# Valence sensitivity, arousal sensitivity and recovery half-life in seconds
PROFILE_TRAITS = {
    "steady": (0.7, 0.7, 30),
    "default": (),
    "sensitive": (1.3, 1.3, 90),
}

# Valence and arousal changes before appraisal
EFFECTS = {
    ("damage", "Yell"): ("social pressure", -0.10, 0.15),
    ("damage", "Suppression"): ("sustained threat", -0.20, 0.25),
    ("damage", "Stun"): ("disorientation", -0.20, 0.20),
    ("damage", "Flashbang"): ("sensory overload", -0.20, 0.30),
    ("damage", "Grenade Detonation"): ("sudden shock", -0.20, 0.30),
    ("damage", "Weapon Fired"): ("sudden threat", -0.15, 0.20),
    ("damage", "Breaching Shotgun"): ("sudden shock", -0.20, 0.30),
    ("damage", "Bullet Damage"): ("injury", -0.35, 0.35),
    ("damage", "Bash"): ("physical impact", -0.20, 0.20),
}

SOCIAL = {"downed": ("alarm", 0.48), "settledFace": ("reassurance", 0.19), "flight": ("alarm", 0.60), "afraidFace": ("alarm", 0.40),
          "distressFace": ("alarm", 0.28), "stillHesitation": ("ambiguity", 0.40),
          "hesitation": ("ambiguity", 0.25), "surrenderAnimation": ("ambiguity", 0.35),
          "cooperation": ("reassurance", 0.45)}
CONDITION = {
    "conditionLoss": ("physical distress", -0.065, 0.105),
    "conditionRecovery": ("physical relief", 0.035, -0.045),
    "workInterrupted": ("unfinished interaction", -0.03, 0.05),
    "workResolved": ("resolved interaction", 0.035, -0.025),
}
ENCOUNTERS = {
    **CONDITION,
    "separation": ("lost friendly contact", -0.035, 0.06),
    "reunion": ("renewed friendly contact", 0.055, -0.04),
    "settled": ("completed surrender", 0.06, -0.07),
    "resumed": ("resumed encounter", -0.025, 0.055),
    "officerPressure": EFFECTS["damage", "Yell"],
    "visualContact": ("visual encounter", 0.0, 0.09),
    "aggressiveStimulus": ("perceived threat", -0.10, 0.16),
}
ONSET = {"suspicious": ("anticipation", -0.025, 0.065),
         "alert": ("heightened alert", -0.05, 0.095),
         "combat": ("acute conflict", -0.12, 0.18)}
DEMAND = {"suspicious": 0.06, "alert": 0.12, "combat": 0.58}

TRAINING = {"professional": .30, "tactical": .24}

# Percentage points per unit of Semblance task cost or reaction setting
COMBAT = {"motor": 20, "latency": 36, "attention": 18, "cone": 60, "reaction": 6}

# Initial control and uncertainty offsets
CONTEXT = {
    "suspect": {
        "common": (0, 0), "sneaky": (0, 0.04), "cowardly": (-0.14, 0.12),
        "irrational": (0, 0.07), "professional": (0.16, -0.12), "terrorist": (0, 0),
        "twitchy": (-0.06, 0.10), "tactical": (0.14, -0.10), "noncompliant": (0, 0),
    },
    "civilian": {
        "scared": (-0.09, 0.08), "noncompliant": (0, 0), "unaware": (0, 0.12),
        "threatened": (-0.10, 0.09), "hostage": (-0.06, 0), "prisoner": (-0.04, 0),
    },
}

# Core assets can share display names
CORE_NAMES = {
    "civilian_scared": "common civilian", "civilian_noncompliant": "hostile civilian",
    "civilian_prisoner": "hostage civilian", "suspect_common": "standard suspect",
    "suspect_noncompliant": "unarmed suspect",
}
