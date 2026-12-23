local helpers = require("core/helpers")
local telemetry = require("core/telemetry")
local edits = { limits = {}, cowers = {}, responses = {} }

local function movementOwner(move)
    local pawn = helpers.attempt(function() return move:GetCharacterOwner() end)
    if not pawn or not pawn:IsValid() then pawn = move:GetPawnOwner() end
    if pawn and pawn:IsValid() and helpers.same(pawn.CharacterMovement, move) then return pawn end
end

local function persistence(change)
    return string.format(
        ",\"proposalSeq\":%d,\"heldSeconds\":%s,\"windowSeconds\":%s",
        change.proposal,
        helpers.number(change.held),
        helpers.number(helpers.elapsed(change))
    )
end

local function checkPose(npc, pawn)
    local pose = npc.pose
    if not pose then return end
    local face = pawn and helpers.attempt(function() return pawn.CurrentEmotion end)
    if face == pose.face then
        pose.held = helpers.elapsed(pose)
        local blend = helpers.attempt(function() return pawn.FacialAnimationBlend end)
        if blend and helpers.finite(blend) then pose.peak = math.max(pose.peak or blend, blend) end
        return
    end
    local reason = not face and "censored"
        or face ~= 0 and "replaced"
        or (pose.held or 0) >= pose.requested and "neutral after request"
        or "neutral between samples"
    telemetry.emit(
        "expressionEnd",
        ",\"endReason\":\""
            .. reason
            .. "\""
            .. ",\"id\":"
            .. npc.id
            .. persistence(pose)
            .. ",\"requestedSeconds\":"
            .. helpers.number(pose.requested)
            .. ",\"confirmedFace\":"
            .. helpers.number(pose.face)
            .. ",\"requestedBlend\":"
            .. helpers.number(pose.blend)
            .. ",\"interrupted\":"
            .. tostring(face ~= nil and face ~= 0)
            .. ",\"overrideReadback\":"
            .. helpers.number(pose.override)
            .. ",\"targetReadback\":"
            .. helpers.number(pose.target)
            .. ",\"peakSampledBlend\":"
            .. helpers.number(pose.peak)
            .. ",\"nextFace\":"
            .. helpers.number(face)
            .. ",\"censored\":"
            .. tostring(face == nil)
    )
    npc.pose = nil
end

local function restoreLimit(target, key, cower, npc)
    local saved = ModRef:GetSharedVariable(key)
    if not saved then return true end
    if saved:sub(1, 1) == "?" then return false end
    local before, cap, marker = saved:match("^(%S+) (%S+) ?(%a*)$")
    if not before or (marker ~= "" and marker ~= "MaxAcceleration") then return false end
    before, cap = tonumber(before), tonumber(cap)
    local field = cower and "CivilianCowerActivityDuration"
        or marker == "MaxAcceleration" and marker
        or "MaxWalkSpeed"
    local change = npc and (cower and edits.cowers or edits.limits)[npc]
    local result = "unavailable"
    if
        target:IsValid()
        and not target:HasAnyFlags(helpers.templates)
        and before
        and target[field] == cap
    then
        local pawn = cower and target or movementOwner(target)
        local prefix = cower and "HumanFactor.Cower." or "HumanFactor.Pace."
        if pawn and pawn:IsValid() and prefix .. helpers.pawnKey(pawn) == key then
            if change then change.held = helpers.elapsed(change) end
            target[field] = before
            result = target[field] == before and "restored" or "readback failed"
        end
    elseif target:IsValid() and target[field] ~= cap then
        result = "native override"
        if npc then
            if cower then
                npc.cowerRetired = true
            else
                npc.paceRetired = true
            end
        end
    end
    if npc then
        if result ~= "restored" then npc.lasting = true end
        telemetry.emit(
            "restoration",
            string.format(
                ",\"id\":%d,\"field\":\"%s\",\"result\":\"%s\",\"original\":%s,\"observed\":%s",
                npc.id,
                field,
                result,
                helpers.number(before),
                helpers.number(target:IsValid() and target[field])
            ) .. (change and persistence(change) or "")
        )
    end
    if result == "readback failed" or result == "unavailable" then
        if change then
            change.failed = (change.failed or 0) + 1
            if change.failed >= 2 then
                if cower then
                    npc.cowerRetired = true
                else
                    npc.paceRetired = true
                end
                return true
            end
        end
        return false
    end
    ModRef:SetSharedVariable(key, nil)
    return true
end

local function releaseLimit(npc, cower)
    local changes = cower and edits.cowers or edits.limits
    local change = changes[npc]
    if not change then return end
    local label = cower and "restore cower" or "restore pace"
    if
        not change.shadow
        and not telemetry.readField(
            label,
            restoreLimit,
            change.move or change.pawn,
            change.key,
            cower,
            npc
        )
    then
        return
    end
    changes[npc] = nil
    if not cower then npc.paceText = nil end --@debug
end

return {
    checkPose = checkPose,
    movementOwner = movementOwner,
    persistence = persistence,
    releaseLimit = releaseLimit,
    restoreLimit = restoreLimit,
    edits = edits,
}
