local helpers = require("core/helpers")
local life = require("core/session")

local function className(object)
    return object:GetClass():GetFName():ToString()
end

local function activity(entry)
    local a = entry.controller.CurrentActivity
    if not a or not a:IsValid() then return end
    if
        a:HasAnyFlags(helpers.templates)
        or not helpers.ownsActivity(a, entry.controller, entry.pawn)
    then
        return "owner unverified"
    end
    return className(a)
end

local function declaration(controller, npc)
    local class = controller:GetClass()
    local chain = {}
    while class and class:IsValid() do
        local name = class:GetFName():ToString()
        chain[#chain + 1] = name
        local found
        class:ForEachProperty(function(prop)
            if prop:GetFName():ToString() == "MoraleComponent" then
                found = true
                return true
            end
        end)
        if found then
            npc.moraleChain = table.concat(chain, " -> ")
            return name
        end
        class = class:GetSuperStruct()
    end
    return "absent"
end

local function valid(object)
    return object and object:IsValid() or false
end

local function fullName(object)
    if valid(object) then return object:GetFullName() end
end

local sequence = 0
local function emit(channel, fields)
    sequence = sequence + 1
    fields.traceSequence = sequence
    local parts = {}
    for key, value in pairs(fields) do
        parts[#parts + 1] = helpers.quote(key)
            .. ":"
            .. (type(value) == "string" and helpers.quote(value) or tostring(value))
    end
    local line = channel .. " {" .. table.concat(parts, ",") .. "}"
    if HFHealth then
        HFHealth(line)
    else
        print("[Human Factor] " .. line .. "\n")
    end
end

local function identity(object)
    local address = object and object:GetAddress()
    if not address or address == 0 then return "null" end
    return string.format("%s@%x", fullName(object) or "invalid", address)
end

local function template(controller)
    local default = controller:GetClass():GetCDO()
    if valid(default) then return identity(default.MoraleComponent) end
end

local function inventorySource()
    local class = StaticFindObject(helpers.moraleClass)
    if not valid(class) then return end
    for _, method in ipairs({ "K2_GetComponentsByClass", "GetComponentsByClass" }) do
        if valid(StaticFindObject("/Script/Engine.Actor:" .. method)) then return class, method end
    end
    return class
end

local function inventory(actor, class, method)
    if not valid(actor) or not valid(class) then return "unavailable" end
    if method then
        local components = actor[method](actor, class)
        local names = {}
        if type(components) == "table" then
            for _, item in ipairs(components) do
                local kind = item:type()
                if kind == "LocalUnrealParam" or kind == "RemoteUnrealParam" then
                    item = item:get()
                end
                names[#names + 1] = identity(item)
            end
        else
            components:ForEach(function(_, item) names[#names + 1] = identity(item:get()) end)
        end
        return #names == 0 and "empty" or table.concat(names, ", ")
    end
    return "single lookup: " .. identity(actor:GetComponentByClass(class))
end

local function describe(fields, controller, pawn, component)
    local ok, class, method
    if controller or pawn then
        ok, class, method = pcall(inventorySource)
    end
    if helpers.attempt(valid, controller) then
        fields.controllerId = helpers.attempt(identity, controller)
        fields.possessed = helpers.attempt(function() return identity(controller.Pawn) end)
        fields.direct = helpers.attempt(function() return identity(controller.MoraleComponent) end)
            or "access failed"
        fields.controllerComponents = ok and helpers.attempt(inventory, controller, class, method)
            or "access failed"
    end
    if helpers.attempt(valid, pawn) then
        fields.pawnId = helpers.attempt(identity, pawn)
        fields.possessor = helpers.attempt(function() return identity(pawn.Controller) end)
        fields.pawnComponents = ok and helpers.attempt(inventory, pawn, class, method)
            or "access failed"
    end
    if not component then return end
    fields.component = helpers.attempt(identity, component)
    fields.componentValid = helpers.attempt(valid, component)
    if not fields.componentValid then return end
    fields.outer = helpers.attempt(function() return identity(component:GetOuter()) end)
    fields.beginDestroyed = helpers.attempt(
        function() return component:HasAnyFlags(EObjectFlags.RF_BeginDestroyed) end
    )
    fields.finishDestroyed = helpers.attempt(
        function() return component:HasAnyFlags(EObjectFlags.RF_FinishDestroyed) end
    )
    fields.pendingKill = helpers.attempt(
        function() return component:HasAnyInternalFlags(EInternalObjectFlags.PendingKill) end
    )
    if fields.beginDestroyed or fields.finishDestroyed or fields.pendingKill then return end
    fields.owner = helpers.attempt(function() return identity(component:GetOwner()) end)
    fields.ownerCharacter = helpers.attempt(
        function() return identity(component.OwnerCharacter) end
    )
    fields.registered = helpers.attempt(function()
        if valid(StaticFindObject("/Script/Engine.ActorComponent:IsRegistered")) then
            return component:IsRegistered()
        end
    end)
    if fields.registered == nil then fields.registered = "unknown" end
end

local controllerClass = "/Script/ReadyOrNot.CyberneticController"
local function tracked(object, class)
    if not valid(object) or object:HasAnyFlags(helpers.templates) or not object:IsA(class) then
        return false
    end
    local actor = object
    if class == helpers.moraleClass then actor = object:GetOuter() end
    return valid(actor)
        and not actor:IsA("/Script/ReadyOrNot.SWATController")
        and not actor:IsA("/Script/ReadyOrNot.SWATCharacter")
end

-- Objects can vanish before the first tick
local function constructed(object, class)
    if not IsInGameThread() then return end
    if not helpers.active() then return true end
    helpers.attempt(function()
        if not tracked(object, class) then return end
        local fields = {
            event = "constructed",
            session = life.session,
            object = identity(object),
            outer = helpers.attempt(function() return identity(object:GetOuter()) end),
        }
        if class == controllerClass then
            fields.direct = helpers.attempt(function() return identity(object.MoraleComponent) end)
                or "access failed"
            fields.possessed = helpers.attempt(function() return identity(object.Pawn) end)
        end
        emit("moraleLifecycle", fields)
    end)
end

local endPlay = "/Script/Engine.ActorComponent:ReceiveEndPlay"
local function snapshot(event, class, context, argument)
    local object = context:get()
    if not tracked(object, class) then return end
    local fields = { event = event, session = life.session, object = identity(object) }
    if class == controllerClass then
        if argument then
            fields.argument = helpers.attempt(function() return identity(argument:get()) end)
        end
        describe(
            fields,
            object,
            object.Pawn,
            helpers.attempt(function() return object.MoraleComponent end)
        )
    else
        if event == endPlay then
            local reason = helpers.attempt(function()
                return type(argument) == "number" and argument or argument:get()
            end)
            fields.endPlayReason = helpers.finite(reason) and reason or "unknown"
        end
        describe(fields, nil, nil, object)
    end
    emit("moraleLifecycle", fields)
end

-- Unreal sometimes skips hooks or delays destruction
local function hook(path, class, both)
    if not valid(StaticFindObject(path)) then return false end
    local function capture(phase)
        return function(...)
            if IsInGameThread() and helpers.active() then
                helpers.attempt(snapshot, path .. phase, class, ...)
            end
        end
    end
    if both then
        RegisterHook(path, capture(" pre"), capture(" post"))
    else
        RegisterHook(path, capture(""))
    end
    return true
end

if HFHealth then
    ---@type table<string, string|boolean>
    local hooks = { event = "hooks" }
    for _, class in ipairs({
        controllerClass,
        "/Script/ReadyOrNot.CyberneticCharacter",
        helpers.moraleClass,
    }) do
        hooks[class] = pcall(
            NotifyOnNewObject,
            class,
            function(object) return constructed(object, class) end
        )
    end
    for _, name in ipairs({ "Possess", "UnPossess", "ReceivePossess", "ReceiveUnPossess" }) do
        hooks[name] = helpers.attempt(
            hook,
            "/Script/Engine.Controller:" .. name,
            controllerClass,
            name == "Possess" or name == "UnPossess"
        ) or false
    end
    for _, name in ipairs({ "K2_DestroyComponent", "ReceiveBeginPlay", "ReceiveEndPlay" }) do
        hooks[name] = helpers.attempt(
            hook,
            "/Script/Engine.ActorComponent:" .. name,
            helpers.moraleClass,
            name == "K2_DestroyComponent"
        ) or false
    end
    emit("moraleLifecycle", hooks)
end

local function report(entry, status, reason, replaced, recovered, rejected, previous)
    local npc = entry.npc
    local fields = {
        session = life.session,
        mission = life.worldName:match("%.([%w_]+)") or life.worldName,
        id = npc.id,
        role = npc.role,
        character = npc.characterClass,
        controller = npc.controllerClass,
        archetype = npc.assetPath or "none",
        stage = entry.stage,
        activity = status ~= "ended" and helpers.attempt(activity, entry) or "none",
        controllerValid = helpers.attempt(valid, entry.controller) == true,
        pawnValid = helpers.attempt(valid, entry.pawn) == true,
        controllerPath = helpers.attempt(fullName, entry.controller),
        pawnPath = helpers.attempt(fullName, entry.pawn),
        declaredBy = npc.declaredBy,
        inheritance = npc.moraleChain,
        template = npc.moraleTemplate,
        status = status,
        reason = reason,
        gameSeconds = life.gameSeconds,
        available = status ~= "ended" and entry.morale ~= nil,
        controllerReplaced = replaced == true,
        recovered = recovered == true,
    }
    if status ~= "ended" then
        describe(fields, entry.controller, entry.pawn, entry.component or rejected)
    end
    if previous and not helpers.same(previous, entry.component) then
        local prior = { event = "previous binding", session = life.session, id = npc.id }
        describe(prior, nil, nil, previous)
        emit("moraleLifecycle", prior)
    end
    emit("morale", fields)
end

local function observe(entry, last, source, rejected, replaced)
    local npc, controller = entry.npc, entry.controller
    if not npc.declaredBy or replaced then
        npc.controllerClass = helpers.attempt(className, controller)
        npc.characterClass = helpers.attempt(className, entry.pawn)
        npc.moraleChain = nil
        npc.declaredBy = helpers.attempt(declaration, controller, npc) or "unknown"
        npc.moraleTemplate = helpers.attempt(template, controller) or "unknown"
    end
    local status = "unavailable"
    if entry.morale ~= nil then
        status = entry.damageRead and entry.gainRead and "available" or "history unavailable"
    elseif source == "null" and npc.declaredBy == "absent" then
        source = "property absent"
    elseif source == "null" then
        source = "no component found"
    end
    entry.moraleStatus, entry.moraleReason = status, source
    -- The same failure may belong to a different component
    local rejectedId = rejected and helpers.attempt(function() return rejected:GetAddress() end)
    if
        replaced
        or npc.rejectedMoraleId ~= rejectedId
        or npc.moraleStatus ~= status
        or npc.moraleSource ~= source
        or (
            last
            and (last.component or entry.component)
            and not helpers.same(last.component, entry.component)
        )
    then
        local recovered = (
            npc.moraleStatus == "unavailable" or npc.moraleStatus == "history unavailable"
        ) and status == "available"
        report(entry, status, source, replaced, recovered, rejected, last and last.component)
        npc.rejectedMoraleId = rejectedId
        npc.moraleStatus, npc.moraleSource = status, source
        npc.moraleFields = ",\"moraleStatus\":"
            .. helpers.quote(status)
            .. ",\"moraleSource\":"
            .. helpers.quote(source)
    end
    return npc.moraleFields
end

local function finish(entry, reason)
    if entry.npc.moraleStatus then
        report(entry, "ended", reason)
        entry.npc.moraleStatus, entry.moraleStatus = nil, nil
    end
end

return { observe = observe, finish = finish, activity = activity }
