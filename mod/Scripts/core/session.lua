local owner = "HumanFactor.Generation"
local generation = (ModRef:GetSharedVariable(owner) or 0) + 1
ModRef:SetSharedVariable(owner, generation)
local life = {
    generation = generation,
    run = os.time() .. "-" .. generation,
    enabled = true,
    mission = 0,
    sequence = 0,
    ids = {},
    previous = {},
    nextId = 0,
    sightCache = {},
    archetypes = {},
}
local channel = {
    adaptive = false,
    autoToken = ModRef:GetSharedVariable("HumanFactor.AutoToken"), --@debug
    manualShadow = ModRef:GetSharedVariable("HumanFactor.ManualShadow"), --@debug
}

function channel.accepts(npc)
    local frame = channel.incoming
    return frame
        and frame.session == life.session
        and frame.token == channel.connected
        and frame.states[npc.id] == npc.shadow
        and not npc.blocked
        and not npc.manual --@debug
end

function channel.mode()
    if not channel.adaptive then return "shadow" end --@debug
    return "adaptive"
end

life.channel = channel
life.display = {} --@debug
life.orders = {}
function life.resetOrders()
    local orders = life.orders
    local mode, hooks, menu = orders.mode, orders.orderHooks, orders.inMenu
    for key in pairs(orders) do
        orders[key] = nil
    end
    orders.mode, orders.orderHooks, orders.inMenu = mode or "autonomous", hooks, menu
    orders.trips, orders.intents, orders.appliedStacks, orders.lastExplicit = {}, {}, {}, {}
end
life.resetOrders()
function life.orders.inMenu(side)
    return life.orders.menuOpen == 5 or life.orders.menuOpen == side
end
return life
