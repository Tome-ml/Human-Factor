local life = require("core/session")
local helpers = require("core/helpers")

local function archetype(pawn)
    local asset = helpers.attempt(function() return pawn:GetAIArchetype() end)
    local source = "GetAIArchetype"
    if not asset or not asset:IsValid() then
        asset, source = pawn.Archetype, "Archetype"
    end
    if
        asset
        and asset:IsValid()
        and not asset:HasAnyFlags(helpers.templates)
        and asset:IsA("/Script/ReadyOrNot.AIArchetypeData")
    then
        return asset, source
    end
end

--@debug
local actionNames = {
    [3] = "HardCover",
    [4] = "MoveToCover",
    [5] = "Hide",
    [6] = "HideExit",
    [7] = "Surrender",
    [12] = "Flee",
    [14] = "Flank",
    [18] = "Reposition",
}
local tunedPresets = {
    AP_WorldAction = true,
    AP_Rally = true,
    AP_Regroup = true,
    AP_Investigate = true,
    AP_InvestigateSameRoom = true,
    AP_SurrenderExit = true,
    AP_SurrenderExit_Civilian = true,
    AP_Regroup_HostileCiv = true,
    AP_ReturnToSpawn_Unalert = true,
    AP_Startle_Alert = true,
    AP_Surrender_Precombat = true,
    AP_Noncompliant = true,
    AP_Return_To_Spawn = true,
    AP_CallforHelp = true,
    AP_Startle_Suspicious = true,
    AP_CowertoExplosion = true,
    AP_Hesitate = true,
    AP_HesitateMove = true,
    AP_Comply = true,
    AP_WalkAway = true,
    AP_Roam = true,
    AP_Face_Target = true,
    AP_FallbackToZone = true,
    AP_RegroupPreCombat = true,
    AP_Hesitate_Civ = true,
    AP_Hesitate_Scared = true,
    AP_SeekPlayer = true,
    AP_SuppressingFire = true,
    AP_StandingSurrender = true,
    AP_HesitateMove_Civ = true,
    AP_CallforHelp_HostileCiv = true,
    AP_GiveUp = true,
    AP_WalkingSurrender_Civ = true,
}
local function actionSettings(containers)
    local entries, combat = {}, {}
    containers:ForEach(function(_, entry)
        local container = entry:get()
        local preset = container.Preset
        local data, source
        if preset and preset:IsValid() then
            data, source = preset.Action, preset:GetFullName()
        else
            data, source = container.Data, "inline"
        end
        local kind = data.ActionType
        local action = actionNames[kind]
        if source ~= "inline" and not action then
            local leaf = source:match("/ActionPresets/([^./]+)%.%1$")
            if tunedPresets[leaf] then action = leaf end
        end
        if action then
            local weights
            if
                source:find("AP_Cover_Precombat", 1, true)
                or source:find("AP_GiveUp", 1, true)
                or source:find("AP_HesitateMove_Civ", 1, true)
            then
                weights = {}
                local readable = pcall(function()
                    data.Considerations:ForEach(function(_, ref)
                        local value = ref:get()
                        weights[#weights + 1] = helpers.number(value.Weight)
                    end)
                end)
                if not readable then weights = nil end
            end
            local list = (
                kind == 3
                or kind == 4
                or kind == 14
                or kind == 18
                or action == "AP_SuppressingFire"
            )
                    and combat
                or entries
            list[#list + 1] = string.format(
                "{\"action\":\"%s\",\"source\":%s,\"weight\":%s,\"threshold\":%s,\"commitTime\":%s,\"cooldown\":%s,\"considerations\":%s,\"gates\":%s,\"commitUntilEnd\":%s,\"considerationWeights\":[%s]}",
                action,
                helpers.quote(source),
                helpers.number(data.Weight),
                helpers.number(data.ScoreThreshold),
                helpers.number(data.bCommitTimeFromConfig == false and data.CommitTime),
                helpers.number(
                    data.bUseCooldown and data.bCooldownFromConfig == false and data.Cooldown
                ),
                helpers.number(helpers.attempt(function() return #data.Considerations end)),
                helpers.number(helpers.attempt(function() return #data.Gates end)),
                type(data.bCommitUntilEnd) == "boolean" and tostring(data.bCommitUntilEnd) or "null",
                weights and table.concat(weights, ",") or ""
            )
        elseif not helpers.finite(kind) then
            error("unreadable action type")
        end
    end)
    return "[" .. table.concat(entries, ",") .. "]", "[" .. table.concat(combat, ",") .. "]"
end

--@end
local function nativeArchetype(pawn, npc, snapshot)
    local asset, source = archetype(pawn)
    if not asset then return end
    local path = asset:GetFullName()
    local leaf = asset:GetFName():ToString()
    npc.protected = npc.role ~= "swat"
        and (
            not path:find("/Game/Blueprints/AI/Archetypes/Core/", 1, true)
            or leaf:find("Training", 1, true) ~= nil
            or leaf == "Suspect_VIP"
            or leaf == "Suspect_Sentry"
            or leaf == "Suspect_ActiveShooter"
            or leaf == "Suspect_RoamingShooter"
            or leaf == "Civilian_Prisoner"
        )
    local name = helpers.attempt(function()
        local value = asset.Name
        return type(value) == "string" and value or value:ToString()
    end)
    if name == "" or name == "None" then name = nil end
    if npc.role ~= "swat" then
        npc.moraleOverride = helpers.attempt(function() return asset.bMoraleOverride end)
    end
    if
        not snapshot
        and path == npc.assetPath
        and name == npc.assetName
        and source == npc.assetSource
    then
        return npc.native, leaf
    end
    npc.assetPath, npc.assetName, npc.assetSource = path, name, source
    local assetKey = npc.role .. "/" .. source .. "/" .. asset:GetAddress()
    if life.archetypes[assetKey] then return life.archetypes[assetKey], leaf end
    local fields = {
        "\"source\":" .. helpers.quote(source),
        "\"asset\":" .. helpers.quote(path),
        "\"class\":" .. helpers.quote(asset:GetClass():GetFullName()),
        "\"name\":" .. (name and helpers.quote(name) or "null"),
    }
    local function flag(key)
        local value = helpers.attempt(function() return asset[key] end)
        fields[#fields + 1] = helpers.quote(key)
            .. ":"
            .. (type(value) == "boolean" and tostring(value) or "null")
    end
    flag("bAccuracyOverride")
    fields[#fields + 1] = "\"Accuracy\":"
        .. helpers.number(helpers.attempt(function() return asset.Accuracy end))
    --@debug
    for _, group in ipairs({
        "Unalert",
        "Suspicious",
        "Alert",
        "CombatMove",
        "Continuous",
        "Trait",
        "Squad",
    }) do
        local actions = group .. "Actions"
        flag("bEnable" .. actions)
        fields[#fields + 1] = helpers.quote(actions .. "Count")
            .. ":"
            .. helpers.number(helpers.attempt(function() return #asset[actions] end))
        if group ~= "Trait" then
            local ok, entries, combat = pcall(function() return actionSettings(asset[actions]) end)
            fields[#fields + 1] = helpers.quote(group .. "Noncombat")
                .. ":"
                .. (ok and entries or "null")
            fields[#fields + 1] = helpers.quote(group .. "Combat")
                .. ":"
                .. (ok and combat or "null")
        end
    end
    if npc.role ~= "swat" then
        flag("bMoraleOverride")
        for _, key in ipairs({ "MinMorale", "MaxMorale" }) do
            fields[#fields + 1] = helpers.quote(key)
                .. ":"
                .. helpers.number(helpers.attempt(function() return asset[key] end))
        end
    end
    --@end
    life.archetypes[assetKey] = "{" .. table.concat(fields, ",") .. "}"
    return life.archetypes[assetKey], leaf
end

local actionGroups = {
    "AlertActions",
    "SquadActions",
    "SuspiciousActions",
    "UnalertActions",
    "CombatMoveActions",
    "ContinuousActionsCache",
}

-- New actions can lack bindings
local function ownedActions(controller, pawn, visit, filter)
    assert(helpers.possesses(controller, pawn))
    local owned, classes = {}, {}
    controller.CustomActions:ForEach(function(_, ref)
        local action = ref:get()
        if
            not action
            or not action:IsValid()
            or action:HasAnyFlags(helpers.templates)
            or not helpers.same(action.OwningController, controller)
        then
            return
        end
        local class = action:GetClass()
        local name = class:GetFName():ToString()
        if not filter or filter[name] then
            owned[action:GetAddress()] = action
            classes[class:GetAddress()] = name
        end
    end)
    if not next(owned) then return not filter end
    local asset = assert(archetype(pawn))
    local function read(data)
        local kind = data.CustomActionClass
        local class = kind and kind:IsValid() and classes[kind:GetAddress()]
        if not class then return end
        -- Pawns can share action containers
        data.CustomActions:ForEach(function(key, value)
            local owner = key:get()
            if not helpers.same(owner, controller) and not helpers.same(owner, pawn) then return end
            local candidate = value:get()
            local address = candidate and candidate:IsValid() and candidate:GetAddress()
            local action = owned[address]
            if not action or not helpers.same(action:GetClass(), kind) then return end
            local count
            -- RunCount uses OwningController even for pawn actions
            data.RunCount:ForEach(function(k, v)
                if helpers.same(k:get(), controller) then
                    count = v:get()
                    return true
                end
            end)
            visit(action, class, data, count)
            owned[address] = nil
        end)
    end
    local function scan(_, ref)
        local container = ref:get()
        local preset = container.Preset
        if preset and preset:IsValid() then read(preset.Action) end
        if not next(owned) then return true end
        read(container.Data)
        if not next(owned) then return true end
    end
    for _, field in ipairs(actionGroups) do
        asset[field]:ForEach(scan)
        if not next(owned) then return true end
    end
    asset.TraitActions:ForEach(function(_, ref) ref:get().Actions:ForEach(scan) end)
    return not next(owned)
end

local watched = {
    AIAction_Startle_C = true,
    AIAction_HesitateStationary_C = true,
    AIAction_HesitateMove_C = true,
}
local function hesitationRuns(controller, pawn, npc)
    local current, last = {}, npc.runs
    local stationary, moving, total, priorCount, delta = false, false, 0, 0, 0
    local choice, helpAction, missing
    if last then
        for _ in pairs(last) do
            priorCount = priorCount + 1
        end
    end
    local complete = ownedActions(controller, pawn, function(action, class, data, count)
        local name = data.Name:ToString()
        if class == "AIAction_Startle_C" then
            if name == "Call for Help (Rally)" then helpAction = action end
            return
        end
        local still = class == "AIAction_HesitateStationary_C"
        if still then
            if name ~= "Hesitate" and name ~= "Hesitate - Stationary" then return end
            stationary = true
        else
            if name ~= "Hesitate (Moving)" and name ~= "Hesitate - Move Away" then return end
            moving = true
        end
        local key = action:GetAddress()
        if not helpers.finite(count) or count < 0 or count % 1 ~= 0 then
            missing = true
            return
        end
        current[key], total = count, total + 1
        if not last or not last[key] or count < last[key] then
            last = nil
        elseif count > last[key] then
            delta, choice = delta + count - last[key], still
        end
    end, watched)
    npc.helpAction = helpAction
    if not complete or missing then
        npc.runs = nil
        return nil, missing and "missing run count" or "unbound action"
    end
    npc.runs = current
    if stationary and moving and last and total == priorCount and delta == 1 then return choice end
end

local function cowerCount(pawn)
    local count = 0
    pawn.CivilianCowerActivities:ForEach(function(_, ref)
        local activity = ref:get()
        if activity and activity:IsValid() then count = count + 1 end
    end)
    return count
end

return {
    cowerCount = cowerCount,
    hesitationRuns = hesitationRuns,
    nativeArchetype = nativeArchetype,
    ownedActions = ownedActions, --@debug
}
