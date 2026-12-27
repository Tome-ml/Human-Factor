local helpers = require("core/helpers")

local function combatActivity(controller, pawn)
    local current = controller.CurrentActivity
    if not current or not current:IsValid() then return false end
    local combat = controller:GetCombatActivity()
    if
        not helpers.same(current, combat)
        and not current:IsA("/Script/ReadyOrNot.BaseCombatActivity")
    then
        -- CurrentActivity can show movement during combat
        if
            not combat
            or not combat:IsValid()
            or combat:HasAnyFlags(helpers.templates)
            or not controller:IsA("/Script/ReadyOrNot.SuspectController")
            or not combat:IsA("/Script/ReadyOrNot.BaseCombatActivity")
            or combat:GetActivityStatus() ~= 2
            or combat:IsActivityPaused() ~= false
            or not helpers.ownsActivity(combat, controller, pawn)
            or not helpers.same(combat.CombatMoveActivity, current)
        then
            return false
        end
    end
    if
        not current:HasAnyFlags(helpers.templates)
        and current:GetActivityStatus() == 2
        and current:IsActivityPaused() == false
        and helpers.ownsActivity(current, controller, pawn)
    then
        return true
    end
    return nil
end

local function ownedCombat(controller, pawn)
    local combat = controller:GetCombatActivity()
    return combat
        and combat:IsValid()
        and not combat:HasAnyFlags(helpers.templates)
        and combat:IsA("/Script/ReadyOrNot.BaseCombatActivity")
        and helpers.ownsActivity(combat, controller, pawn)
        and combat
end

local function freeToAim(controller, pawn)
    if
        not pawn:IsA("/Script/ReadyOrNot.SuspectCharacter")
        or not controller:IsA("/Script/ReadyOrNot.SuspectController")
        or controller:IsSuspect() ~= true
        or controller:IsSWAT() ~= false
        or pawn.bForceFiringEnabled ~= false
        or pawn.bIsFleeing ~= false
        or pawn:IsActiveForCombat() ~= true
    then
        return false
    end
    local combat = ownedCombat(controller, pawn)
    if not combat then return combat end
    local fire = combat.CurrentScriptedFireAt
    return fire.TimeRemaining <= 0
        and combat.CurrentScriptedLookAt.TimeRemaining <= 0
        and fire.bOverrideTargetedEnemy == false
end

local function encounterStage(controller, pawn, active)
    if pawn:IsDeadOrUnconscious() or pawn:IsIncapacitated() or pawn:IsArrested() then
        return "inactive"
    end
    if pawn:IsArrestedOrSurrendered() then
        if
            pawn:IsSurrendered()
            and pawn:IsSurrenderComplete()
            and pawn.bIsFakeSurrender == false
        then
            return "surrendered"
        end
        return "inactive"
    end
    if active == nil then active = combatActivity(controller, pawn) end
    if active == true then return "combat" end
    if active == nil then return "unknown" end
    local awareness = controller:GetAwarenessState()
    if awareness == 0 then return "calm" end
    if awareness == 1 then return "suspicious" end
    if awareness == 2 then return "alert" end
    return "unknown"
end

local function travelActivity(controller, pawn, activity)
    return activity
        and activity:IsValid()
        and helpers.ownsActivity(activity, controller, pawn)
        and activity:GetActivityStatus() == 2
        and activity:IsActivityPaused() == false
        and activity:IsNoMoveActivity() == false
        and (
            helpers.same(activity, controller:GetMoveToActivity())
            or helpers.same(activity, controller:GetAvoidanceMoveToActivity())
            or helpers.same(activity, controller:GetMoveActivity())
        )
end

local function civilianTravel(controller, pawn)
    return pawn.bIsMoving == true
        and pawn.bIsFleeing == false
        and travelActivity(controller, pawn, controller.CurrentActivity)
        and controller:GetMoveStatus() == 3
end

local function canReact(controller, pawn, role, allowCombat, active)
    if
        not controller:IsValid()
        or not pawn:IsValid()
        or controller.bStopDecisionMaking ~= false
        or pawn.bActionsLocked ~= false
    then
        return false
    end
    if role ~= "swat" then
        if active == nil then active = combatActivity(controller, pawn) end
        if active == nil or (active and (not allowCombat or pawn:IsActiveForCombat() ~= true)) then
            return false
        end
    end
    if role == "civilian" then
        local activity = controller.CurrentActivity
        if
            pawn.bPreArrested ~= false
            or pawn:IsEscorted() ~= false
            or pawn.bMovementLocked ~= false
            or pawn:IsBeginningHostageTake() ~= false
            or pawn:IsEndingHostageTake() ~= false
            or (pawn.TakenHostageBy and pawn.TakenHostageBy:IsValid())
            or (pawn.BeingRestrainedBy and pawn.BeingRestrainedBy:IsValid())
            or helpers.same(activity, controller:GetEscortedCharacterActivity())
        then
            return false
        end
        if activity and activity:IsValid() and not travelActivity(controller, pawn, activity) then
            if
                activity:HasAnyFlags(helpers.templates)
                or not helpers.ownsActivity(activity, controller, pawn)
                or activity:IsActivityComplete() ~= true
                or controller:GetActivityQueueCount() ~= 0
            then
                return false
            end
        end
    end
    local ready = controller:IsValid()
        and pawn:IsValid()
        and not controller:HasAnyFlags(helpers.templates)
        and not pawn:HasAnyFlags(helpers.templates)
        and helpers.possesses(controller, pawn)
        and pawn:IsDeadOrUnconscious() == false
        and pawn:IsIncapacitated() == false
        and pawn:IsDowned() == false
        and pawn:IsInRagdoll() == false
        and pawn:IsPlayingDead() == false
        and pawn:IsStunned() == false
        and pawn:IsBeingArrested() == false
        and pawn:IsArrestedOrSurrendered() == false
        and pawn:IsComplyingOrFakeComplying() == false
        and pawn:IsBeingTakenHostage() == false
        and pawn:IsTakingHostage() == false
        and pawn:IsFullBodyMontagePlaying() == false
        and pawn.bIsPlayingSurrenderAnim == false
        and pawn.bIsPairedInteractionPlaying == false
        and pawn:IsExitingSurrender() == false
    return ready, active
end

local function threat(target, pawn)
    if not target or not target:IsValid() then return false end
    if not helpers.same(target:GetWorld(), pawn:GetWorld()) then return false end
    if not target:IsA("/Script/ReadyOrNot.CyberneticCharacter") then return true end
    if target:IsA("/Script/ReadyOrNot.SWATCharacter") or target:IsArrested() then return false end
    if target:IsDeadOrUnconscious() or target:IsIncapacitated() then return false end
    return not (
        target:IsSurrendered()
        and target:IsSurrenderComplete()
        and target.bIsFakeSurrender == false
    )
end

local function officerStage(controller, pawn, entry)
    if pawn:IsDeadOrUnconscious() or pawn:IsIncapacitated() then return "inactive" end
    local combat = combatActivity(controller, pawn)
    if combat == nil then return "unknown" end
    if combat then return "combat" end
    local component = controller.TargetingComponent
    if
        not component
        or not component:IsValid()
        or component:HasAnyFlags(helpers.templates)
        or not helpers.same(component:GetOwner(), controller)
    then
        return "unknown"
    end
    local tracked = threat(component:GetTrackedTarget(), pawn)
    if tracked and component.bCanSeeTarget == true then
        entry.contact = true
        return "alert"
    end
    if not threat(component:GetLastKnownEnemy(), pawn) then
        return tracked and "alert" or "calm"
    end
    local age = component:GetTimeSinceLastSeenEnemy()
    if not helpers.finite(age) then return "unknown" end
    entry.recentEnemy = age >= 0 and age < 8
    if tracked or (entry.recentEnemy and age < 4) then return "alert" end
    return "calm"
end

return {
    canReact = canReact,
    combatActivity = combatActivity,
    encounterStage = encounterStage,
    officerStage = officerStage,
    travelActivity = travelActivity,
    civilianTravel = civilianTravel,
    ownedCombat = ownedCombat,
    freeToAim = freeToAim,
}
