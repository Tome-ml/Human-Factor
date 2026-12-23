local UEHelpers = ... --@reference
-- Controllers from the previous level can survive travel
local function instanceWorld()
    local ok, instance = pcall(UEHelpers.GetGameInstance)
    if ok and instance and instance:IsValid() then
        local world = instance:GetWorld()
        if world and world:IsValid() then return world end
    end
end

function UEHelpers.GetPlayerController()
    local current = instanceWorld()
    if current then
        local instance = current.OwningGameInstance
        if instance and instance:IsValid() and #instance.LocalPlayers == 1 then
            local owner
            instance.LocalPlayers:ForEach(function(_, ref) owner = ref:get() end)
            local player = owner and owner:IsValid() and owner.PlayerController
            if player and player:IsValid() and player:IsLocalPlayerController() then
                local world = player:GetWorld()
                if world and world:IsValid() and current:GetAddress() == world:GetAddress() then
                    return player
                end
            end
            return CreateInvalidObject()
        end
    end
    for _, player in ipairs(FindAllOf("PlayerController") or FindAllOf("Controller") or {}) do
        if player:IsValid() and player:IsLocalPlayerController() then
            local world = player:GetWorld()
            if
                world
                and world:IsValid()
                and (not current or current:GetAddress() == world:GetAddress())
            then
                return player
            end
        end
    end
    return CreateInvalidObject()
end

function UEHelpers.GetWorld()
    local world = instanceWorld()
    if world then return world end
    local player = UEHelpers.GetPlayerController()
    if player:IsValid() then return player:GetWorld() end
    return CreateInvalidObject()
end
