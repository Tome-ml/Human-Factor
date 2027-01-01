import re
from pathlib import Path

from human_factor.data.missions import BY_KEY, SCENARIOS, scenario
from human_factor.data.overrides import MODULES, POPULATION_SCALE

from .verification import DISABLED, MISSING, PENDING, SAME, SKIP, record

OPTIONS = ("player", "suspects", "civilians", "no-traps", "timers", "collision")
CONFIG = Path("ReadyOrNot/Config/Difficulties")
MODE_BY_MISSION = {mission: mode for mode, mission in SCENARIOS.items()}


POPULATION = re.compile(
    r"(min|max)(suspects|civilians|traps(?:preplaced)?)(?:_?group_?([0-9]+)|_group_([a-z][a-z0-9_]*))?",
    re.I,
)
ASSIGNMENT = re.compile(r"^[ \t]*([\w.]+)[ \t]*=[ \t]*([^;\r\n]+?)[ \t]*(?=;|\r?$)", re.M)


def settings(text):
    values = {}
    for key, value in ASSIGNMENT.findall(text):
        values.setdefault(key.casefold(), []).append(value)
    return values


def population(values):
    for field in values:
        match = POPULATION.fullmatch(field)
        if match:
            opposite = ("min" if match[1] == "max" else "max") + field[3:]
            if not match[4] or opposite in values:
                yield field, match[2], bool(match[3] or match[4])


def counts(values, section, local, options=()):
    use_groups = values.get("usespawngroups", ("true",))[-1].casefold() != "false"
    for field, group, grouped in population(values):
        if grouped and not use_groups:
            continue
        for raw in values[field]:
            if not re.fullmatch(r"[0-9]+(?:\.0+)?", raw):
                raise ValueError(f"{section}: invalid count {field}={raw}")
        maximum = "max" + field[3:]
        if not field.startswith("min") or maximum not in values:
            continue
        if float(values[field][-1]) <= float(values[maximum][-1]):
            continue
        if (
            (field in local and maximum in local)
            or group in options
            or ("no-traps" in options and group.startswith("traps"))
        ):
            raise ValueError(f"{section}: {field} exceeds {maximum}")


def encounter_settings(local, defaults, mission, options, inherited, plan, additions):
    control = mission.suspect.control / 100 if mission else 0
    uncertainty = mission.suspect.uncertainty / 100 if mission else 0
    civilian = mission.civilian.uncertainty / 100 if mission else 0
    cohesion = mission.suspect.reassurance / 100 if mission else 0
    recovery = mission.suspect.recovery / 100 if mission else 0
    occupation = mission.occupation if mission else 0
    familiar = mission.familiarity if mission else 0
    modifiers = {
        "UnalertedSightRange": (0.87 + 0.28 * control, 0),
        "SuspiciousSightRange": (0.95 - 0.16 * uncertainty, 0),
        "AlertedSightRange": (0.93 + 0.18 * control, 0),
        "SightDetectionAccuracy": (0.65, 0),
        "LOSConeDegrees": (1.5, 0),
        "SuspectSightReactionTimeIncreasePerTwentyMeters": (1.25 - 0.32 * control, 0),
        "SuspectStartleAtSightOfEnemyChance": (1.02 + 0.61 * uncertainty - 0.45 * control, 0),
        "SuspectTimeWithWeaponUpBeforeFiring": (1.2, 0),
        "SuspectRequiredTimeSpentOnTarget": (1 + 0.45 * uncertainty, 0.10),
        "SuspectEngagementTimeResetOnLOSLossTime": (0.5 + 0.32 * control, 0),
        "SuspectSightStimulusReactionTime": (0.9 + 0.52 * uncertainty - 0.32 * control, 0.18),
        "SuspectDamageStimulusReactionTime": (1.18, 0.018),
        "SuspectAlertReactionTimeMultiplier": (0.8 - 0.32 * control, 0),
        "SuspectSuspiciousReactionTimeMultiplier": (1.2 + 0.28 * uncertainty, 0),
        "CivilianSoundStimulusReactionTime": (1.19 + 0.70 * civilian + 0.32 * occupation, 0.025),
        "CivilianDamageStimulusReactionTime": (1.22, 0.022),
        "CivilianAlertReactionTimeMultiplier": (0.97 + 0.48 * civilian - 0.19 * familiar, 0),
        "SwatDamageStimulusReactionTime": (0.94, 0),
        "GunShotReactionTime": (1.24, 0.045),
        "DoorKickHearingRange": (1.12, 0),
        "DoorKickStress": (1.07 + 0.55 * uncertainty, 0),
        "ComplianceYellStress": (0.91 - 0.32 * cohesion, 0),
        "AIKilledMorale.Damage": (1.04 + 0.45 * cohesion, 0),
        "FlashlightForgetTime": (1.14, 0),
        "GunShotForgetTime": (0.20, 0),
        "FlashlightSeenReactionTime": (1.11, 0),
        "GeneralExplosionReactionTime": (1.08, 0),
        "HesitationTimeArmed": (0.93 + 0.72 * uncertainty, 0),
        "HesitationChanceArmed": (1.09 + 0.86 * uncertainty - 0.53 * control, 0),
        "SurrenderExitMinTime": (1.09 - 0.56 * control, 0),
        "HitAnimationChanceMultiplier": (1.04 - 0.32 * recovery, 0),
        "HitAnimationRepeatChance": (0.72, 0),
        "AIStunDuration": (0.92 - 0.28 * recovery, 0),
        "AccuracyPenaltyRecovery": (1.03 + 0.49 * recovery, 0),
        "MoraleDamageRate": (1 - 0.31 * control, 0),
        "RepeatBreachDamageFactor": (0.78, 0),
        "PlayerYellMorale.Damage": (1.13 + 0.47 * uncertainty, 0),
        "AIYellMorale.Damage": (1.18, 0),
        "SuspectNonCompliantMorale.Gain": (0.89 + 0.61 * cohesion, 0),
        "CivilianNonCompliantMorale.Gain": (0.96 + 0.42 * civilian + 0.22 * familiar, 0),
        "FriendlyKilledStress": (1.03 + 0.48 * cohesion, 0),
        "SquadMemberKilledStress": (1.09 + 0.52 * cohesion, 0),
        "DamageStress": (1.05 - 0.55 * recovery, 0),
        "StunStress": (1.18, 0),
        "ChanceToPlayVoicelineWhenHeardSwat": (0.83 + 0.45 * cohesion, 0),
        "SuspectSoundStimulusReactionTime": (1.2, 0.15 + uncertainty * 0.10),
        "SuspectAccuracy": (1.04 - 0.20 * control, 0),
        "SuspectAccuracyLostPerMeterSecond": (1, 0.20 + uncertainty * 0.07),
        "SuspectAccuracyLostPerTenMetersToTarget": (1, 0),
        "SuspectTrackLastKnownPositionTime": (0.10 + control * 0.08, 0),
        "SuspectCoverEvaluationCooldown": (0.71 + uncertainty * 0.28, 0),
        "CoverLandmarkSearchExtent": (1.06 + 0.25 * control, 0),
        "CoverLandmarkExitChanceOnYell": (1.05 + 0.58 * uncertainty - 0.24 * control, 0),
        "CoverSearchExtent": (1.10, 0),
        "CoverSearchExclusionRadiusAroundInstigator": (0.88, 0),
        "PerpetualCoverFireTime": (0.05, 0),
        "SuspectGlobalPushCooldown": (1.19 + uncertainty * 0.3, 0),
        "SuspectGlobalFlankCooldown": (0.91 - control * 0.28, 0),
        "SuspectGlobalInvestigationCooldown": (0.85, 0),
        "SuspectSuppressingFirechance": (0.72 + control * 0.32, 0),
        "SuppressionMorale.Damage": (1.36, 0),
        "ChanceToSurrenderWithItem": (1.75 + uncertainty, 0),
        "KickDoorMorale.Damage": (1.32, 0),
        "BatteringRamMorale.Damage": (1.12, 0),
        "BreachingShotgunMorale.Damage": (1.14, 0),
        "C2DetonateMorale.Damage": (1.08, 0),
        "GrenadeDetonateMorale.Damage": (1.13, 0),
        "SuicideChance": (0.64 - control * 0.32, 0),
        "SWATRequiredTimeSpentOnTarget": (1.16, 0),
        "SwatHealth": (0.94, 0),
        "SwatAccuracy": (0.84, 0),
        "SwatAccuracyLostPerMeterSecond": (1.21, 0),
        "SwatSightStimulusReactionTime": (0.83, 0),
        "SwatSightReactionTimeIncreasePerTwentyMeters": (0.88, 0),
        "SwatSoundStimulusReactionTime": (0.81, 0),
        "SwatTrackLastKnownPositionTime": (1.56, 0),
    }
    # Some missions already slow distant follow-up shots by a factor of five
    if not mission:
        modifiers.update(
            SuspectRifleSemiAutoFireRateMultiplierEnd=(1.25, 0),
            SuspectSMGSemiAutoFireRateMultiplierEnd=(1.5, 0),
            SuspectLMGSemiAutoFireRateMultiplierEnd=(1.35, 0),
        )
    effective = defaults | local
    optional = {}
    for module, properties in MODULES.items():
        for key, rule in properties.items():
            if module in options:
                optional[key] = rule
            elif key in local:
                plan[key] = None
    use_groups = effective.get("usespawngroups", ("true",))[-1].lower() != "false"
    for key, group, grouped in population(effective):
        if key not in local:
            continue
        module = "no-traps" if group.startswith("traps") else group
        if module not in options or grouped and not use_groups:
            plan[key] = None
            continue
        optional[key] = (POPULATION_SCALE[module], 0)
    modifiers.update(optional)

    def count(field, fallback):
        values = effective.get(field.casefold())
        if not values:
            return fallback
        value = float(values[-1])
        if not value.is_integer() or value < 0:
            raise ValueError(f"Invalid count {field}")
        return int(value)

    civilians = count("MaxRoamingCivilians", 0)
    if mission and civilian > 0.1 and civilians > max(1, count("MinRoamingCivilians", 0)):
        modifiers["MaxRoamingCivilians"] = (1, -1)
    roaming = count("MaxRoamingSuspects", None)
    if roaming is None:
        raise ValueError("Missing MaxRoamingSuspects")
    if mission and mission.native.ambient >= 1 and roaming > max(1, count("MinRoamingSuspects", 0)):
        modifiers["MaxRoamingSuspects"] = (1, -1)
    for field, (scale, offset) in modifiers.items():
        key = field.casefold()
        originals = local.get(key)
        if field in optional and not originals:
            continue
        candidates = set(defaults.get(key, ()))
        if (
            field not in optional
            and len(candidates) != 1
            and not (field == "MaxRoamingCivilians" and not candidates)
        ):
            raise ValueError(f"Missing or conflicting global property: {field}")
        # Agency on Hard requires both cover exclusions in order
        results = plan[key] = []
        for original in originals or candidates:
            if field.startswith("SuspectGlobal"):
                pair = re.fullmatch(
                    r"\(\s*x\s*=\s*([\d.]+)\s*,\s*y\s*=\s*([\d.]+)\s*\)", original, re.I
                )
                if not pair or not 0 <= float(pair[1]) <= float(pair[2]) <= 300:
                    raise ValueError(f"Invalid cooldown {field}: {original}")
                result = re.sub(
                    r"[\d.]+",
                    lambda m: f"{float(m[0]) * scale:.5f}".rstrip("0").rstrip("."),
                    original,
                )
            else:
                base = float(original)
                # Hard uses negative degrees per 10 m to tighten aim at range
                if field == "SuspectAccuracyLostPerTenMetersToTarget" and -0.3 <= base <= 0:
                    base = 0.04
                # Zero disables the response
                if base == 0:
                    if originals:
                        results.append(original)
                    continue
                value = round(scale * base + offset, 5)
                # Both Casual multipliers start at 1.3 despite the documented unit interval
                if field == "SuspectAlertReactionTimeMultiplier":
                    value = min(value, 0.8)
                elif field == "SuspectSuspiciousReactionTimeMultiplier":
                    value = min(value, 0.95)
                if (
                    field in optional
                    and field.startswith(("min", "max"))
                    and (base < 0 or not base.is_integer())
                ):
                    raise ValueError(f"Unexpected count {field}={original}")
                if POPULATION.fullmatch(field) and "traps" not in field:
                    value = max(1, round(value))
                if field in MODULES["timers"]:
                    value = round(value)
                bounded = "chance" in field.lower() and not field.endswith("Multiplier")
                bounded |= field.endswith((".Damage", ".Gain"))
                if bounded and 0 <= base <= 1:
                    value = min(value, 1)
                maximum = 1 if bounded else 100000
                unlimited = field == "bandages" and base == -1
                if (
                    not (unlimited or 0 <= base <= maximum)
                    or not 0 <= value <= maximum
                    or (value == 0 and scale)
                ):
                    raise ValueError(f"{field}: {value}")
                result = str(value).removesuffix(".0")
            if not originals:
                if inherited and inherited[key][0] == result:
                    continue
                additions.append(f"{field} = {result}")
            results.append(result)
    if inherited:
        resolved = inherited | {key: plan.get(key) or values for key, values in local.items()}
        for field, group, _ in population(resolved):
            if field.startswith("min") and field not in local and group in options:
                high = "max" + field[3:]
                if high in optional and float(resolved[field][-1]) > float(resolved[high][-1]):
                    cap = resolved[high][-1]
                    additions.append(f"Min{high[3:].capitalize()} = {cap}")
                    plan[field] = [cap]


def mission_settings(local, defaults, mission, key, plan, additions):
    n = mission.native
    changes = {
        "CivilianMinMorale": n.civilian_min / 100,
        "CivilianMaxMorale": n.civilian_max / 100,
        "SuspectMinMorale": n.suspect_min / 100,
        "SuspectMaxMorale": n.suspect_max / 100,
        "SuspectStartingStress": n.stress / 100,
        "CivilianSightStimulusReactionTime": n.sight / 100,
        "HesitationTimeUnarmed": n.pause / 10,
        "SuspectFleeChance": n.flee / 100,
        "SuspectFriendlySpottedMorale.Gain": n.cohesion / 1000,
        "UnarmedMoraleDamageRate": n.compliance / 100,
        "MaxWorldBuildingActivities": n.ambient,
    }
    values = {}
    for field, delta in changes.items():
        name = field.casefold()
        if len(defaults.get(name, ())) != 1:
            raise ValueError(f"Missing or conflicting global property: {field}")
        originals = local.get(name)
        if originals and len(originals) > 1:
            raise ValueError(f"Duplicate {field} in {key}")
        base = float((originals or defaults[name])[0])
        if field == "MaxWorldBuildingActivities" and not base.is_integer():
            raise ValueError(f"{key}: invalid activity count")
        if base == 0 and field != "SuspectStartingStress":
            delta = 0
        elif field == "UnarmedMoraleDamageRate":
            delta *= base
        elif field == "SuspectStartingStress" and 0 < base <= 1:
            delta *= (1 - base) * 0.5
        value = values[field] = round(base + delta, 6)
        if value == base:
            if originals:
                plan[name] = originals
            continue
        maximum = {"HesitationTimeUnarmed": 8, "MaxWorldBuildingActivities": 6}.get(field, 1)
        if not 0 < value <= maximum:
            raise ValueError(f"{key} {field}: {value}")
        result = f"{value:g}"
        plan[name] = [result]
        if not originals:
            additions.append(f"{field} = {result}")
    for role in ("Civilian", "Suspect"):
        if not 0 <= values[role + "MinMorale"] < values[role + "MaxMorale"] <= 1:
            raise ValueError(f"{key}: invalid {role} morale range")


def apply_settings(part, local, plan, additions):
    updates = {key: iter(values) for key, values in plan.items() if values and key in local}

    def replace(match):
        values = updates.get(match[1].casefold())
        if not values:
            return match[0]
        return (
            part[match.start() : match.start(2)] + next(values) + part[match.end(2) : match.end()]
        )

    part = ASSIGNMENT.sub(replace, part)
    if not additions:
        return part
    eol = "\r\n" if "\r\n" in part else "\n"
    header, _, body = part.partition("\n")
    return header + "\n" + "".join(line + eol for line in additions) + body


def tune(text, options=(), coverage=None, audit=None):
    body = text.lstrip("\ufeff")
    before = re.split(r"(?m)^(?=\[)", body)
    parts = before.copy()
    keys = [
        m[1].strip().casefold() if (m := re.match(r"\[([^]\r\n]+)\]", part)) else ""
        for part in parts
    ]
    if keys.count("global") != 1:
        raise ValueError("Expected one [Global] section")
    originals = [settings(part) for part in parts]
    index = keys.index("global")
    original_global = originals[index]
    plans, additions = {"global": {}}, []
    encounter_settings(
        original_global, original_global, None, options, None, plans["global"], additions
    )
    parts[index] = apply_settings(parts[index], original_global, plans["global"], additions)
    after_global = settings(parts[index])
    seen, canonical = {}, {}
    for i, key in enumerate(keys):
        mission = scenario(key)
        if not mission:
            if audit is not None and key.startswith("ron_"):
                audit["preserved"].append(key)
            continue
        mode = MODE_BY_MISSION[mission]
        if mode in canonical:
            raise ValueError(f"Duplicate mission mode: {key} and {canonical[mode]}")
        canonical[mode] = key
        seen[key] = mission.key
        plan = plans[key] = {}
        local, additions = originals[i], []
        mission_settings(local, original_global, mission, key, plan, additions)
        encounter_settings(local, original_global, mission, options, after_global, plan, additions)
        parts[i] = apply_settings(parts[i], local, plan, additions)
    if not seen:
        raise ValueError("No supported mission sections")
    if coverage is not None:
        coverage.update(seen.values())
    if audit is not None:
        audit["sections"] = seen
        audit["modes"] = {key: "explicit" if key in SCENARIOS else "alias" for key in seen}
        audit["missingModes"] = sorted(SCENARIOS.keys() - canonical.keys())
        audit["absent"] = sorted(BY_KEY.keys() - set(seen.values()))
    for i, key in enumerate(keys):
        prior = originals[i]
        if i == index:
            actual = after_global
        else:
            actual = settings(parts[i]) if parts[i] != before[i] else prior
        for rate in actual.get("moraledamagerate", ()):
            if not 0.70118 <= float(rate) <= 1.15115:
                raise ValueError(f"{key}: MoraleDamageRate outside the runtime intervention bounds")
        if key not in plans:
            if parts[i] != before[i]:
                raise ValueError(f"Unplanned section change {key}")
            continue
        counts(original_global | prior, key, prior)
        counts(after_global | actual, key, actual, options)
        if audit is not None:
            population_keys = {field for field, *_ in population(prior)}
            for field, values in prior.items():
                if (
                    re.match(r"^(min|max)(suspects|civilians|traps)", field)
                    and field not in population_keys
                ):
                    record(
                        audit,
                        f"{key}.{field}",
                        SKIP,
                        original=values,
                        reason="unsupported_population_group",
                    )
                if field in plans[key] and len(values) > 1:
                    audit.setdefault("duplicates", []).append(
                        dict(path=f"{key}.{field}", values=values, conflict=len(set(values)) > 1)
                    )
            if key != "global":
                audit.setdefault("inherited", {})[key] = sorted(
                    field
                    for field in plans["global"]
                    if field not in actual and field in after_global
                )
        expected = prior.copy()
        for field, goal in plans[key].items():
            original = prior.get(field, original_global.get(field))
            if goal:
                expected[field] = goal
            elif field not in prior:
                continue
            if audit is not None:
                status = DISABLED if goal is None else SAME if goal == original else PENDING
                record(
                    audit,
                    f"{key}.{field}",
                    status,
                    goal is not None,
                    original,
                    goal,
                    serialized=actual.get(field),
                    inherited=field not in prior,
                )
        if actual != expected:
            fields = [k for k in actual.keys() | expected if expected.get(k) != actual.get(k)]
            raise ValueError(f"Unexpected INI changes {key}: {fields}")
    if audit is not None:
        requested = {key for module in options for key in MODULES.get(module, {})}
        present = {prop["path"].split(".", 1)[1] for prop in audit["properties"]}
        for field in sorted(requested - present):
            record(audit, field, MISSING)
        for option in ("suspects", "civilians", "no-traps"):
            group = "traps" if option == "no-traps" else option
            if option in options and not any(
                POPULATION.fullmatch(k) and group in k for k in present
            ):
                record(audit, option, MISSING)
    return text[: len(text) - len(body)] + "".join(parts), len(seen)


def check_modes(config):
    modes = set()
    for key, mission in config["sections"].items():
        profile = scenario(key)
        if not profile or profile.key != mission:
            raise ValueError(f"Invalid mission identity: {key}")
        modes.add(MODE_BY_MISSION[profile])
    if len(modes) != len(config["sections"]) or config.get("missingModes") != sorted(
        SCENARIOS.keys() - modes
    ):
        raise ValueError(f"{config['level']}: inconsistent mission coverage")
    missing = sorted({MODE_BY_MISSION[p] for key, p in BY_KEY.items() if key != "hotel"} - modes)
    if missing:
        raise ValueError(f"{config['level']}: missing base scenarios {missing}")
