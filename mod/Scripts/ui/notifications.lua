local UEHelpers = require("UEHelpers")
local helpers = require("core/helpers")
local life = require("core/session")

local function toast(message)
    local world = UEHelpers.GetWorld()
    if not world or not world:IsValid() then return end
    local address = world:GetAddress()
    local panel = life.display.panel
    if
        panel
        and panel.session == life.session
        and helpers.attempt(helpers.inWorld, panel.hud, address)
    then
        panel.hud:AddToast(message)
        return true
    end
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
