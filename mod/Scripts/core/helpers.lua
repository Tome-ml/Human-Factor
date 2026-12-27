local life = require("core/session")
local UEHelpers = require("UEHelpers")

local templates = EObjectFlags.RF_ClassDefaultObject + EObjectFlags.RF_ArchetypeObject

local function attempt(fn, ...)
    local ok, value = pcall(fn, ...)
    if ok then return value end
    return nil
end

local function finite(value)
    return type(value) == "number" and math.abs(value) < math.huge
end

local function number(value)
    return finite(value) and tostring(value) or "null"
end

--@debug
local faces = { [1] = "angry", [3] = "sad", [4] = "afraid", [5] = "alert" }
local function display(value)
    return finite(value) and string.format("%.4f", value) or "-"
end
--@end

local function inWorld(object, address)
    if not object or not object:IsValid() then return false end
    local world = object:GetWorld()
    return world and world:IsValid() and world:GetAddress() == address
end

local function escape(c)
    return string.format("\\u%04x", c:byte())
end

local function quote(text)
    return "\"" .. text:gsub("[%c\"\\]", escape) .. "\""
end

local cooperationReason = "HumanFactorCooperation"

local function same(a, b)
    return a and b and a:IsValid() and b:IsValid() and a:GetAddress() == b:GetAddress()
end

local function possesses(controller, pawn)
    return same(controller.Pawn, pawn) and same(pawn.Controller, controller)
end

local function ownsActivity(activity, controller, pawn)
    return same(activity:GetOwningController(), controller) and same(activity:GetCharacter(), pawn)
end

local function fallingIn(activity, controller, pawn)
    return same(activity, controller:GetFallinActivity())
        and not activity:HasAnyFlags(templates)
        and ownsActivity(activity, controller, pawn)
        and activity:GetActivityStatus() == 2
        and activity:IsActivityPaused() == false
        and activity:IsActivityComplete() == false
        and activity:IsProgressActivity() == false
        and activity.bSearchingPath == false
        and activity.bLastRequestedLocationWaitingForRepath == false
end

local moraleClass = "/Script/ReadyOrNot.MoraleComponent"
local destroying = (EObjectFlags.RF_BeginDestroyed or 0) + (EObjectFlags.RF_FinishDestroyed or 0)
local pendingKill = EInternalObjectFlags and EInternalObjectFlags.PendingKill

local function resolve(owner, pawn, class)
    local component
    if class then
        component = owner:GetComponentByClass(class)
    else
        component = owner.MoraleComponent
    end
    if not component or not component:IsValid() then
        if component and component:GetAddress() ~= 0 then return nil, "invalid reference" end
        return nil
    end
    if
        component:HasAnyFlags(templates + destroying)
        or (pendingKill and component:HasAnyInternalFlags(pendingKill))
        or not component:IsA(moraleClass)
    then
        return nil, "invalid component", component
    end
    if not same(component:GetOwner(), owner) then return nil, "wrong owner", component end
    local character = component.OwnerCharacter
    if not character or not character:IsValid() then return nil, "unbound component", component end
    if not same(character, pawn) then return nil, "wrong character", component end
    return component
end

local function moraleComponent(controller, pawn)
    if not controller:IsValid() then return nil, "invalid controller" end
    if not pawn:IsValid() then return nil, "invalid pawn" end
    local owner = pawn.Controller
    if not same(owner, controller) then
        if owner and owner:IsValid() and same(owner.Pawn, pawn) then
            return nil, "superseded controller"
        end
        return nil, "possession mismatch"
    end
    if not same(controller.Pawn, pawn) then return nil, "possession mismatch" end
    local ok, component, reason, rejected = pcall(resolve, controller, pawn)
    if not ok then
        reason = "property access failed"
    elseif component then
        return component, "property"
    end

    -- Reflection can lag behind component swaps
    local class = StaticFindObject(moraleClass)
    if not class or not class:IsValid() then return nil, reason or "class unavailable", rejected end
    for index = 1, 2 do
        local actor = index == 1 and controller or pawn
        local read, candidate, why, invalid = pcall(resolve, actor, pawn, class)
        if not read then
            reason = reason or "lookup access failed"
        elseif candidate then
            return candidate, index == 1 and "component lookup" or "pawn lookup"
        else
            reason, rejected = reason or why, rejected or invalid
        end
    end
    return nil, reason or "null", rejected
end

local function pawnKey(pawn)
    return pawn:GetFullName() .. "@" .. pawn:GetAddress()
end

local function groundSpeed(pawn)
    local v = pawn:GetVelocity()
    local x, y = v.X, v.Y
    if type(x) ~= "number" then x = x:get() end
    if type(y) ~= "number" then y = y:get() end
    return math.sqrt(x * x + y * y)
end

local function worldKey(world)
    if not world or not world:IsValid() then return end
    local game = world.GameState
    if not game or not game:IsValid() then return end
    local address, name = world:GetAddress(), world:GetFullName()
    return name .. "@" .. address .. "/" .. game:GetAddress(), address, name
end

local function sessionMode(world)
    local system = UEHelpers.GetKismetSystemLibrary()
    local standalone = system:IsStandalone(world)
    if standalone == true then return true, "standalone", system end
    if standalone ~= false then return false, "net mode unavailable" end
    -- Solo Commander sessions can use network travel
    local instance = world.OwningGameInstance
    if
        not instance
        or not instance:IsValid()
        or not instance:IsA("/Script/ReadyOrNot.ReadyOrNotGameInstance")
    then
        return false, "game instance unavailable"
    end
    -- ST_SinglePlayer is 1 in build 155543
    local mode = instance.SessionType
    if mode ~= 1 then return false, "session type " .. tostring(mode) end
    local authority = world.AuthorityGameMode
    if not authority or not authority:IsValid() then return false, "no game authority" end
    if world.GameState.bPvPMode ~= false then return false, "PvP or unverified mode" end
    -- Replay controllers are excluded from local counts
    if #instance.LocalPlayers ~= 1 then return false, "waiting for one local player" end
    local driver = world.NetDriver
    if driver and driver:IsValid() and not same(driver, world.DemoNetDriver) then
        local server = driver.ServerConnection
        if (server and server:IsValid()) or #driver.ClientConnections > 0 then
            return false, "network peers"
        end
    end
    return true, "single player", system
end

local function singlePlayer(world)
    local ok, allowed, reason, system = pcall(sessionMode, world)
    if not ok then return false, "session check failed " .. tostring(allowed):sub(1, 120) end
    return allowed, reason, system
end

--@debug
local function missionKey()
    local world = UEHelpers.GetWorld()
    local key, address = worldKey(world)
    if key and key == life.current and singlePlayer(world) then return key, address end
end
--@end

local function elapsed(change)
    local start = change.start or change.started
    if life.gameSeconds and start and life.gameSeconds >= start then
        return life.gameSeconds - start
    end
end

local function active(generation)
    generation = generation or life.generation
    return generation and ModRef:GetSharedVariable("HumanFactor.Generation") == generation
end

return {
    active = active,
    attempt = attempt,
    cooperationReason = cooperationReason,
    display = display, --@debug
    elapsed = elapsed,
    faces = faces, --@debug
    finite = finite,
    groundSpeed = groundSpeed,
    inWorld = inWorld,
    missionKey = missionKey, --@debug
    singlePlayer = singlePlayer,
    moraleClass = moraleClass, --@debug
    moraleComponent = moraleComponent,
    number = number,
    pawnKey = pawnKey,
    possesses = possesses,
    ownsActivity = ownsActivity,
    fallingIn = fallingIn,
    quote = quote,
    same = same,
    templates = templates,
    worldKey = worldKey,
}
