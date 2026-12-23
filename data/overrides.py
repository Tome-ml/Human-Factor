MODULES = {"timers": {"bombtimer": (1.12, 0), "astimebeforetargetingfirstcivilian": (1.15, 0),
                      "astimebetweentargetingcivilians": (1.18, 0)},
           "player": {"playerhealth": (1.075, 0), "damagecap": (0.92, 0), "bandages": (0, 4)}}
POPULATION_SCALE = {"suspects": 1.12, "civilians": 0.84, "no-traps": 0}

MAPPED = {
    "Characters/AI/BP_SWAT_GOAP_Controller": {
        "Hearing Config": {"HearingRange": 1.09, "LoSHearingRange": 1.09},
        "Sight Config": {"SightRadius": 1.05, "LoseSightRadius": 1.06},
    },
    "Characters/AI/CyberneticsSwat_V2": {
        "Default__CyberneticsSwat_V2_C": {
            "FocusTurnSpeed": 1.08, "TurnDegreesPerSecond": 1.07,
            "ActorRotationInterpStandingSpeed": 1.10, "ActorRotationInterpMovingSpeed": 1.06,
        },
        "CollisionCylinder": {"CapsuleRadius": 0.95},
    },
    "Items/ArmorSuspects/SuspectExplosiveVest": {
        "Default__SuspectExplosiveVest_C": {"bShouldExplodeOnHit": False, "ExplosionDamageDelay": 1.25},
    },
}

WEIGHTS = {
    "AP_Surrender": 1.32, "AP_Surrender_NoWeapon": 2.16, "AP_SurrenderExit": 1.87, "AP_HideExit": 2.83,
    "AP_Flee": 1.63, "AP_Startle_Alert": 1.87, "AP_Surrender_Precombat": 1.72,
    "AP_Noncompliant": 1.92, "AP_Return_To_Spawn": 1.28,
    "AP_CallforHelp": 2.13, "AP_Startle_Suspicious": 3.72, "AP_CowertoExplosion": 2.19,
    "AP_Hesitate": 1.35, "AP_HesitateMove": 1.52, "AP_Comply": 1.61,
    "AP_FleePrecombat": 2.17, "AP_WalkAway": 0.81, "AP_Roam": 0.53,
    "AP_Hide_Civilian": 1.68, "AP_CallforHelp_HostileCiv": 2.12,
    "AP_GiveUp": 1.76, "AP_WalkingSurrender_Civ": 1.59,
    "AP_HesitateMove_Civ": 1.61, "AP_Cover_Precombat": 3.18,
    "AP_Hardcover": 1.64, "AP_Fallback_to_Cover": 1.83,
    "AP_AvoidDanger": 1.96, "AP_Reposition": 1.61,
    "AP_Reposition_Suspicious": 1.26, "AP_Flank": 1.41,
    "AP_SuppressingFire": 1.12, "AP_StandingSurrender": 1.67,
    "AP_Face_Target": 1.62, "AP_FallbackToZone": 2.73, "AP_RegroupPreCombat": 2.16,
    "AP_Hide": 2.14, "AP_HideExit_Suspect": 2.10, "AP_HideExit_Civilian": 3.16,
    "AP_Rally": 1.78, "AP_Regroup": 2.29,
    "AP_Hesitate_Civ": 1.31, "AP_Hesitate_Scared": 0.28, "AP_SeekPlayer": 2.82,
}
TIMING_ONLY = {"AP_Investigate", "AP_InvestigateSameRoom", "AP_WorldAction",
               "AP_ReturnToSpawn_Unalert", "AP_Regroup_HostileCiv", "AP_Surrender_Civ", "AP_SurrenderExit_Civilian"}
COMMIT = {"AP_WorldAction": 1.08, "AP_InvestigateSameRoom": .87, "AP_Regroup": 1.08,
          "AP_Surrender_Civ": 1.09, "AP_ReturnToSpawn_Unalert": 1.11, "AP_Hide_Civilian": 1.08,
          "AP_Hesitate_Scared": 1.06, "AP_WalkingSurrender_Civ": 1.07, "AP_Roam": 1.06,
          "AP_Hesitate": 1.08, "AP_HesitateMove": 0.95, "AP_WalkAway": 1.06,
          "AP_Face_Target": 0.91, "AP_Hesitate_Civ": 0.93, "AP_FallbackToZone": 1.08,
          "AP_Hardcover": 1.14, "AP_Fallback_to_Cover": 1.12,
          "AP_Cover_Precombat": 1.08, "AP_HesitateMove_Civ": 0.84}
COOLDOWN = {"AP_Rally": 1.19, "AP_Investigate": 1.14, "AP_InvestigateSameRoom": 1.17,
            "AP_WorldAction": .89, "AP_HideExit_Suspect": 1.09, "AP_WalkingSurrender_Civ": 1.12,
            "AP_Regroup_HostileCiv": 1.13, "AP_SurrenderExit_Civilian": 1.12,
            "AP_SurrenderExit": 1.11, "AP_HideExit": 1.07, "AP_CowertoExplosion": 1.09,
            "AP_Startle_Alert": 1.16, "AP_Noncompliant": 1.09, "AP_Return_To_Spawn": 0.94,
            "AP_CallforHelp": 1.14, "AP_Startle_Suspicious": 1.12, "AP_Roam": 0.94,
            "AP_SeekPlayer": 1.13, "AP_RegroupPreCombat": 1.10, "AP_HideExit_Civilian": 0.92,
            "AP_Reposition": 0.89, "AP_Flank": 1.12, "AP_SuppressingFire": 1.22,
            "AP_GiveUp": 0.88, "AP_CallforHelp_HostileCiv": 1.16}
CONSIDERATIONS = {
    "AP_GiveUp": {"AC_RecentFriendlyDeath_C": 1.09, "AC_ExposedToAggressiveNoise_C": 1.06},
    "AP_HesitateMove_Civ": {"AC_ExposedToAggressiveNoise_C": 1.14},
}
