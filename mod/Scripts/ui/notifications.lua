local UEHelpers = require("UEHelpers")
local helpers = require("core/helpers")

local function toast(message)
    local world = UEHelpers.GetWorld()
    if not world or not world:IsValid() then return end
    local address = world:GetAddress()
    for _, hud in ipairs(FindAllOf("W_HumanCharacter_HUD_V2_C") or {}) do
        if helpers.attempt(helpers.inWorld, hud, address) then
            hud:AddToast(message)
            return true
        end
    end
end

local function notify(message)
    print("[Human Factor] " .. message .. "\n")
    return helpers.attempt(toast, message)
end

return {
    notify = notify,
    toast = toast,
}
