local helpers = require("core/helpers")
local telemetry = require("core/telemetry")
local edits = { limits = {}, cowers = {}, responses = {} }

local function scaledFloat(base, percent)
    -- Readback and reload markers must match the exact Unreal float
    return (string.unpack("f", string.pack("f", base * (1 + percent / 100))))
end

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

local function clearMarker(key, marker)
    if ModRef:GetSharedVariable(key) == marker then ModRef:SetSharedVariable(key, nil) end
end

local function readFloat(object, field)
    local value = object[field]
    if helpers.finite(value) then return value end
end

local function writeFloat(object, field, before, value, key, marker, previous)
    ModRef:SetSharedVariable(key, marker)
    local ok = pcall(function() object[field] = value end)
    local after = helpers.attempt(readFloat, object, field)
    if ModRef:GetSharedVariable(key) ~= marker then return ok, after, false end
    -- Preserve the claim for a guarded restore if the first readback failed
    if after == before then
        ModRef:SetSharedVariable(key, previous)
    elseif after and after ~= value then
        ModRef:SetSharedVariable(key, "?" .. marker .. " " .. helpers.number(after))
    end
    return ok, after, ok and after == value
end

local function held(change, current)
    if change.shadow then return current == change.base end
    return current == change.value and ModRef:GetSharedVariable(change.key) == change.marker
end

local function restoreLimit(target, key, cower, npc)
    local change = npc and (cower and edits.cowers or edits.limits)[npc]
    local saved = ModRef:GetSharedVariable(key)
    local field, before, cap
    if change then
        field, before, cap = change.field, change.base, change.value
    else
        if saved == nil then return true end
        if type(saved) ~= "string" then return false end
        local old, value, marker = saved:match("^(%S+) (%S+) ?(.*)$")
        if marker and marker:sub(1, 1) == "@" and not cower then
            if not target or not target:IsValid() then return false end
            if marker ~= "@" .. helpers.pawnKey(target) then
                clearMarker(key, saved)
                return true
            end
            marker = ""
        end
        if marker ~= "" and (cower or marker ~= "MaxAcceleration") then return false end
        before, cap = tonumber(old), tonumber(value)
        if not helpers.finite(before) or not helpers.finite(cap) then return false end
        field = cower and "CivilianCowerActivityDuration"
            or marker == "MaxAcceleration" and marker
            or "MaxWalkSpeed"
    end
    local result, observed = "unavailable"
    if change and change.marker ~= saved then
        result = "owner changed"
    elseif change and (npc.expired or not target:IsValid()) then
        result = "expired"
    elseif change and not cower and change.component ~= helpers.pawnKey(target) then
        result = "expired"
    elseif target and target:IsValid() and not target:HasAnyFlags(helpers.templates) then
        local pawn = cower and target or movementOwner(target)
        local prefix = cower and "HumanFactor.Cower." or "HumanFactor.Pace."
        if pawn and pawn:IsValid() and prefix .. helpers.pawnKey(pawn) == key then
            observed = target[field]
            if observed == cap then
                if change then change.held = helpers.elapsed(change) end
                target[field] = before
                observed = target[field]
                result = observed == before and "restored" or "readback failed"
            elseif helpers.finite(observed) then
                result = "native override"
            end
        end
    end
    if change then
        if result ~= "restored" then npc.lasting = true end
        telemetry.emit(
            "restoration",
            string.format(
                ",\"id\":%d,\"field\":\"%s\",\"result\":\"%s\",\"original\":%s,\"observed\":%s",
                npc.id,
                field,
                result,
                helpers.number(before),
                helpers.number(observed)
            ) .. persistence(change)
        )
    end
    if result == "unavailable" or result == "readback failed" then return false end
    if result ~= "owner changed" then clearMarker(key, saved) end
    if npc and result ~= "restored" then
        npc[cower and "cowerRetired" or "paceRetired"] = true
    end
    return true
end

local function releaseLimit(npc, cower)
    local changes = cower and edits.cowers or edits.limits
    local change = changes[npc]
    if not change then return end
    local label = cower and "restore cower" or "restore pace"
    if
        not change.shadow
        and not telemetry.readField(label, restoreLimit, change.object, change.key, cower, npc)
    then
        if not change.retried then
            change.retried = true
            return
        end
        npc[cower and "cowerRetired" or "paceRetired"] = true
        npc.lasting = true
    end
    changes[npc] = nil
end

return {
    checkPose = checkPose,
    readFloat = readFloat,
    writeFloat = writeFloat,
    held = held,
    scaledFloat = scaledFloat,
    clearMarker = clearMarker,
    movementOwner = movementOwner,
    persistence = persistence,
    releaseLimit = releaseLimit,
    restoreLimit = restoreLimit,
    edits = edits,
}
