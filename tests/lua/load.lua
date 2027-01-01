local saved, loops, keys, hooks = {}, {}, 0, 0
local toggle, cinematic, nextPage, prevPage, stressTrial
local callbacks, pre, post, health = {}, nil, nil, {}
local endPlay
local constructors, possessPath = {}, "/Script/Engine.Controller:Possess"
local endPlayPath = "/Script/Engine.ActorComponent:ReceiveEndPlay"
local env = setmetatable({
    ModRef = {
        SetSharedVariable = function(_, k, v) saved[k] = v end,
        GetSharedVariable = function(_, k) return saved[k] end,
    },
    Key = { F6 = 6, F9 = 9, F10 = 10, F11 = 11, PAGE_UP = 33, PAGE_DOWN = 34 },
    ModifierKey = { CONTROL = 1, SHIFT = 2 },
    EObjectFlags = { RF_ClassDefaultObject = 1, RF_ArchetypeObject = 2 },
    EInternalObjectFlags = { PendingKill = 4 },
    ExecuteInGameThread = function(fn) fn() end,
    RegisterHook = function(name, fn, after)
        hooks = hooks + 1
        callbacks[name], callbacks[name .. " post"] = fn, after
        return hooks * 2, hooks * 2 + 1
    end,
    StaticFindObject = function(name)
        if name == possessPath or name == endPlayPath then
            return { IsValid = function() return true end }
        end
    end,
    NotifyOnNewObject = function(class, fn) constructors[class] = fn end,
    IsInGameThread = function() return true end,
    RegisterKeyBind = function(key, mods, fn)
        assert(key ~= 10 and key ~= 11, "SWAT task shortcut registered")
        keys = keys + 1
        if key == 33 or key == 34 then
            assert(mods[1] == 1)
            if key == 33 then
                prevPage = fn
            else
                nextPage = fn
            end
        elseif key == 6 then
            assert(mods[1] == 1)
            stressTrial = fn
        elseif key == 9 then
            if mods[1] == 1 then
                toggle = fn
            else
                assert(mods[1] == 2)
                cinematic = fn
            end
        end
    end,
    LoopInGameThreadWithDelay = function(delay, fn)
        if delay == 16 then
            assert(not loops.animation)
            loops.animation = fn
            return "animation"
        end
        assert(delay == 500)
        loops[#loops + 1] = fn
        return #loops
    end,
    CancelDelayedAction = function(n) loops[n] = false end,
    IsValidDelayedActionHandle = function(n) return not not loops[n] end,
    RegisterLoadMapPreHook = function(fn) pre = fn end,
    RegisterLoadMapPostHook = function(fn) post = fn end,
    RegisterEndPlayPreHook = function(fn) endPlay = fn end,
    HFSettings = function(request)
        if request:match("^begin ") then
            return "enabled=1 redTeam=1 blueTeam=0 explore=1 metrics=0 studying=0"
        end
        return ""
    end,
    HFHealth = function(value) health[#health + 1] = value end,
    CreateInvalidObject = function()
        return { IsValid = function() return false end }
    end,
}, { __index = _G })
local start = assert(loadfile(arg[1], "b", env))
local function launch()
    local modules
    debug.sethook(function()
        if debug.getinfo(2, "f").func ~= start then return end
        for i = 1, 6 do
            local _, v = debug.getlocal(2, i)
            if type(v) == "table" and type(v["core/session"]) == "table" then modules = v end
        end
    end, "r")
    start()
    debug.sethook()
    return assert(modules)
end
local loaded = launch()
assert(#loops == 1 and hooks == (arg[2] == "1" and 8 or 6) and keys == (arg[2] == "1" and 8 or 0))
assert((next(constructors) ~= nil) == (arg[2] == "1"))
local session, bridge = loaded["core/session"], loaded["core/bridge"]
local emit = loaded["core/telemetry"].emit
local function returns(value)
    return function() return value end
end
local function noop() end
local yes, no, zero = returns(true), returns(false), returns(0)
local world = { IsValid = yes, GetAddress = zero }
---@return table
local function object(id)
    return {
        IsValid = yes,
        GetAddress = function() return id end,
        GetWorld = function()
            return world
        end,
    }
end
local orders = session.orders
local function scenario(suite, name, fixtures)
    local folder = arg[0]:match("^(.*[/\\])") or ""
    fixtures.env, fixtures.loaded, fixtures.session, fixtures.bridge = env, loaded, session, bridge
    fixtures.object, fixtures.yes, fixtures.no, fixtures.zero = object, yes, no, zero
    fixtures.emit, fixtures.orders = emit, orders
    assert(loadfile(folder .. suite .. ".lua", "t"))(name, fixtures)
end

local npc = { role = "civilian", id = 1 }
session.previous, session.gameSeconds, session.session = { { npc = npc } }, 0.5, "299-2-1"
emit("character", ",\"id\":1,\"role\":\"civilian\",\"eligible\":true,\"stage\":\"calm\"")
assert(bridge.shadowPoll() and session.channel.adaptive)
emit(
    "encounter",
    ",\"id\":1,\"role\":\"civilian\",\"eligible\":true,\"stage\":\"alert\",\"hesitating\":false"
)
bridge.shadowPoll()
assert(npc.shadow and npc.shadow.decision == 2 and npc.shadow.pause >= 320 and npc.shadow.orient)
session.gameSeconds = 1
emit(
    "earlyResponse",
    ",\"id\":1,\"role\":\"civilian\",\"cueSeq\":2,\"eligible\":true,\"hesitating\":true"
)
npc.refreshForecast = true
bridge.refresh()
assert(npc.shadow and npc.shadow.frameSeq == session.sequence)
do
    local name = arg[2] == "1" and "HFDevelopmentFrame" or "HFFrame"
    local native = env[name]
    local header =
        string.format("0000000000000001 %d %s %d\n", os.time(), session.session, session.sequence)
    env[name] = returns(header .. "2 calm 0 0\n")
    bridge.shadowPoll()
    assert(not npc.shadow and not session.channel.accepts(npc))
    env[name] = returns(header .. "1 calm -9223372036854775808 0\n")
    assert(bridge.shadowPoll() and not session.channel.incoming)
    env[name] = native
    assert(bridge.shadowPoll() and npc.shadow)
end
session.sequence = session.sequence + 1
bridge.shadowPoll()
assert(not session.channel.adaptive and not npc.shadow)
emit("shadowTick", ",\"stages\":{\"1\":\"calm\"}")
bridge.shadowPoll()
assert(session.channel.adaptive and not npc.shadow.decision)
local swat = { role = "swat", id = 2 }
session.previous[2] = { npc = swat }
emit("character", ",\"id\":2,\"role\":\"swat\",\"eligible\":true,\"stage\":\"calm\"")
bridge.shadowPoll()
assert(swat.shadow and swat.shadow.turn and swat.shadow.settle and swat.shadow.tracking)
do
    local name = arg[2] == "1" and "HFDevelopmentFrame" or "HFFrame"
    local native, data = env[name], env[name]()
    assert(swat.shadow.duties.scout)
    env[name] = returns((data:gsub("J 2 [^\n]+\n", "J 2 2 3 4\n")))
    bridge.shadowPoll()
    assert(swat.shadow.duties.collect == 4 and swat.shadow.duties.scout == 0)
    for _, replacement in ipairs({ "", "J 2 21 0 0\n", "J 2 0 0 0 -21\n", "J 2 invalid\n" }) do
        env[name] = returns((data:gsub("J 2 [^\n]+\n", replacement)))
        bridge.shadowPoll()
        assert(session.channel.adaptive and swat.shadow.turn and not swat.shadow.duties)
    end
    env[name] = native
end
local suspect = { role = "suspect", id = 3 }
session.previous[3] = { npc = suspect }
emit(
    "character",
    ",\"id\":3,\"role\":\"suspect\",\"eligible\":true,\"stage\":\"combat\",\"nativeArchetype\":{\"source\":\"Archetype\",\"asset\":\"/Game/Blueprints/AI/Archetypes/Core/Suspect_Common.Suspect_Common\"}"
)
bridge.shadowPoll()
assert(suspect.shadow.combatTiming and not suspect.shadow.decision)
assert(suspect.shadow.cone > 0 and suspect.shadow.cone < 10 and suspect.shadow.cone % 1 ~= 0)
do
    local name = arg[2] == "1" and "HFDevelopmentFrame" or "HFFrame"
    local native, data = env[name], env[name]()
    for _, value in ipairs({ "-0.5", "60.01", "0.1.0" }) do
        env[name] = returns((data:gsub("(K 3 [^\n]+ )%S+\n", "%1" .. value .. "\n")))
        assert(bridge.shadowPoll() and not session.channel.incoming)
    end
    env[name] = native
    assert(bridge.shadowPoll() and session.channel.adaptive)
end
emit("change", ",\"id\":3,\"role\":\"suspect\",\"stage\":\"alert\",\"eligible\":true")
emit("visualContact", ",\"id\":3,\"role\":\"suspect\",\"localPlayer\":true")
suspect.refreshForecast = true
bridge.refresh()
assert(suspect.shadow.combatTiming and suspect.shadow.decision == session.sequence)
emit("shadowTick", ",\"stages\":{\"3\":\"alert\"},\"eligibleIds\":[3]")
bridge.shadowPoll()
assert(not suspect.shadow.combatTiming)
emit("shadowTick", ",\"stages\":{\"3\":\"alert\"},\"eligibleIds\":[3],\"contactIds\":[3]")
bridge.shadowPoll()
assert(suspect.shadow.combatTiming and suspect.shadow.tracking <= 0)
scenario("runtime", "combat", { suspect = suspect })
emit("shadowTick", ",\"stages\":{\"3\":\"inactive\"},\"eligibleIds\":[]")
bridge.shadowPoll()
assert(not suspect.shadow.combatTiming and not suspect.shadow.turn)

local map = loaded["swat/access"].new()
map:visit(2, { x = 0, y = 0, z = 0, cell = "A" }, 1, false)
map:visit(2, { x = 180, y = 0, z = 0, cell = "B" }, 2, false)
assert(HFWork("route 2 A B") == "26")
map:obstruction({ cell = "B", failures = 0 }, "A", 3)
assert(HFWork("route 4 A B") == "-70")
local function pair(id, kind, cost)
    return {
        officer = { id = id, duty = { load = 0 } },
        cost = cost,
        task = { id = id, kind = kind, created = 0, ready = 0, failures = 0 },
    }
end
local options = { pair(1, "collect", 50), pair(2, "report", 20) }
local selected, both, learned = loaded["swat/tasks"].new(emit):choose(options, "evidence", nil, 5)
assert(selected == options[1] and both and learned)

local ledger = loaded["swat/tasks"].new(emit)
local origin = { x = -100, y = 0, z = 0, cell = "D" }
map:visit(1, origin, 5, false)
local task = options[1]
task.officer.point, task.team, task.point = origin, {}, { x = 100, y = 0, z = 0, cell = "E" }
task.player = { x = 0, y = 0, z = 0, cell = "P" }
assert(ledger:choose(options, "evidence", nil, 5) == options[2])
task.player = nil
task.officer.scores = { collect = 12 }
assert(ledger:choose(options, nil, nil, 5) == options[1])
task.officer.duty.load = 1
assert(ledger:choose(options, nil, nil, 5) == options[2])
assert(ledger:choose(options, nil, "evidence", 5) == options[1])
options[2].pathLength = 60
assert(ledger:choose(options, nil, "evidence", 5, true) == options[2])
options[2].task.partial = { [2] = 9 }
assert(not ledger:choose(options, nil, nil, 5, true))
assert(ledger:choose(options, nil, nil, 9, true) == options[2])

do
    local awaitResponse = loaded["npc/expressions"].awaitResponse
    local observer, seq = {}, session.sequence
    awaitResponse(observer, seq - 1)
    assert(observer.pending.direct and observer.pending.first == seq - 1)
    assert(observer.pending.last == seq and observer.requiredSeq == seq)
    awaitResponse(observer)
    assert(not observer.pending.direct and observer.pending.first == seq)
    assert(observer.pending.last == seq and observer.pending.started == session.gameSeconds)
end
do
    local sample = loaded["npc/sampling"]
    local stale = { eligible = true, stage = "combat", npc = { role = "suspect", cleanSince = 1 } }
    local fields = sample({ stale }, { true }, 3, false, true)
    assert(
        fields:find("\"eligibleIds\":%[%]")
            and fields:find("\"1\":\"unknown\"")
            and not stale.npc.cleanSince
    )
    local active = {
        eligible = true,
        stage = "alert",
        pawn = { IsStunned = yes },
        npc = { id = 1, role = "suspect", inSight = true },
    }
    fields = sample({ active }, { true }, 3, true, false)
    assert(
        fields:find(
            ",\"eligibleIds\":[1],\"travel\":[],\"stages\":{\"1\":\"alert\"},\"exposed\":[1],\"engaged\":[1],\"contactIds\":[1]",
            1,
            true
        )
    )
end
do
    local api = loaded["npc/archetypes"]
    local controller, pawn, other, asset = object(1), object(2), object(3), object(4)
    controller.Pawn, pawn.Controller, pawn.Archetype = pawn, controller, asset
    asset.IsA, asset.HasAnyFlags = yes, no
    local function ref(value)
        return { get = function() return value end }
    end
    local function list(t)
        return {
            ForEach = function(_, fn)
                for k, v in pairs(t) do
                    if fn(ref(k), ref(v)) then break end
                end
            end,
        }
    end
    local function name(s)
        return { ToString = function() return s end }
    end
    local actions, records, counts = {}, {}, {}
    controller.CustomActions, asset.AlertActions = list(actions), list(records)
    for _, field in ipairs({
        "SquadActions",
        "SuspiciousActions",
        "UnalertActions",
        "CombatMoveActions",
        "ContinuousActionsCache",
        "TraitActions",
    }) do
        asset[field] = list({})
    end
    local function add(id, kind, label)
        local action, class = object(id), object(id + 10)
        class.GetFName = function() return name("AIAction_" .. kind .. "_C") end
        action.GetClass, action.HasAnyFlags, action.OwningController =
            function() return class end, no, controller
        action.GetActionData, action.GetActionRunCount = error, error
        local bindings = { [other] = action }
        counts[id] = { [other] = 50, [controller] = 0 }
        local data = {
            CustomActionClass = class,
            Name = name(label),
            CustomActions = list(bindings),
            RunCount = list(counts[id]),
        }
        actions[#actions + 1], records[#records + 1] = action, { Data = data }
        return bindings
    end
    local still = add(5, "HesitateStationary", "Hesitate")
    local move = add(6, "HesitateMove", "Hesitate (Moving)")
    local help = add(7, "Startle", "Call for Help (Rally)")
    records[3] = { Preset = { IsValid = yes, Action = records[3].Data }, Data = {} }
    local actor = {}
    local function sample() return api.hesitationRuns(controller, pawn, actor) end
    assert(select(2, sample()) == "unbound action" and not actor.helpAction)
    still[pawn], move[controller], help[controller] = actions[1], actions[2], actions[3]
    counts[5][pawn] = 9
    assert(sample() == nil and actor.helpAction == actions[3] and actor.runs[5] == 0)
    counts[5][controller] = 1
    assert(sample() == true)
    counts[6][controller] = 1
    assert(sample() == false)
    counts[5][controller] = nil
    assert(select(2, sample()) == "missing run count" and not actor.runs)
    counts[5][controller] = 3
    assert(sample() == nil)
    actions[3].OwningController = other
    assert(sample() == nil and not actor.helpAction)
    pawn.Controller = other
    assert(not pcall(sample))
end
local function checkFloorCoverage()
    HFWork("reset 0")
    local function plan(x, y, z, now, id)
        return HFWork(
            string.format("survey %d %d %d %d %d 35", now or 1, id or 1, x, y or 0, z or 90)
        )
    end
    local function inspect(x, y, z, links, roof)
        for d = 0, 7 do
            local i, dir = plan(x, y, z):match("^probe (%d+) (%d+)")
            assert(tonumber(dir) == d)
            assert(
                HFWork(
                    "observe 1 1 "
                        .. i
                        .. " "
                        .. dir
                        .. " "
                        .. (links[d] or ("wall " .. (roof or 1)))
                ) ~= ""
            )
        end
        HFWork("vacate 1 1")
    end
    local function counts(regions, partial, full)
        if arg[2] == "1" then
            local summary = HFWork("coverage 1")
            assert(summary:match("^" .. regions .. " " .. partial .. " " .. full .. " "), summary)
        end
    end
    local function corridor(heights, outside)
        for i, h in ipairs(heights) do
            local roof = outside and i >= outside and 0 or 1
            local links = {}
            for _, step in ipairs({ -1, 1 }) do
                local z = heights[i + step]
                if z then
                    local crossing = z ~= h or outside and math.max(i, i + step) == outside
                    links[step == 1 and 0 or 2] = string.format(
                        "%s %d %d 0 %d 35",
                        crossing and "threshold" or "open",
                        roof,
                        140 * (i + step - 1),
                        z
                    )
                end
            end
            inspect(140 * (i - 1), 0, h, links, roof)
        end
    end
    corridor({ 90, 90, 160, 230, 300, 370, 370 })
    counts(3, 0, 3)
    if arg[2] == "1" then assert(HFWork("coverage 1"):match(" 1$")) end
    HFWork("reset 0")
    corridor({ 90, 136, 182, 229, 276, 323, 370 })
    counts(3, 0, 3)
    HFWork("reset 0")
    corridor({ 90, 90, 90, 90 }, 3)
    counts(2, 1, 1)
    if arg[2] == "1" then assert(HFWork("coverage 1"):match(" 1$")) end
    HFWork("reset 0")
    corridor({ 90, 90, 160, 230, 230, 300, 370, 370 })
    if arg[2] == "1" then assert(HFWork("coverage 1"):match(" 1$")) end
    HFWork("reset 0")
    assert(plan(0):match("^probe 0 "))
    assert(plan(0, 0, 90, 1, 2) == "")
    counts(1, 1, 0)
    inspect(0, 0, 90, { [0] = "open 1 140 0 90 35", [1] = "threshold 1 0 140 90 35" })
    counts(1, 1, 0)
    assert(plan(0):match("^go 0 0 "))
    inspect(140, 0, 90, { [2] = "open 1 0 0 90 35", [1] = "threshold 1 140 140 90 35" })
    counts(1, 1, 0)
    inspect(140, 140, 90, { [3] = "threshold 1 140 0 90 35", [2] = "open 1 0 140 90 35" })
    inspect(0, 140, 90, { [3] = "threshold 1 0 0 90 35", [0] = "open 1 140 140 90 35" })
    counts(2, 0, 2)
    assert(plan(0) == "")
    if arg[2] == "1" then assert(HFWork("coverage 1"):match(" 1$")) end
    inspect(0, 0, 390, { [1] = "blocked 1" })
    counts(3, 1, 2)
    if arg[2] == "1" then assert(HFWork("coverage 1"):match(" 0$")) end
    assert(plan(0, 0, 390, 20) == "")
    assert(plan(0, 0, 390, 21):match("^probe 4 1 "))
    HFWork("door 22 0 0 90 35")
    counts(3, 3, 0)
    assert(plan(0, 0, 90, 23) == "")
    assert(plan(0, 0, 90, 26):match("^probe 0 1 "))
    HFWork("reset 0")
    counts(0, 0, 0)
    inspect(0, 0, 90, { [0] = "open 1 140 0 90 35", [1] = "open 1 0 140 90 35" })
    inspect(140, 0, 90, { [2] = "open 1 0 0 90 35" })
    assert(plan(140):match("^via 1 2 "))
    assert(plan(0):match("^go 0 1 "))
    HFWork("reset 0")

    inspect(0, 0, 90, { [0] = "open 1 140 0 90 35" })
    inspect(140, 0, 90, { [2] = "threshold 1 0 0 90 35" })
    counts(2, 2, 0)
    assert(plan(0, 0, 90, 5):match("^probe 0 0 "))
    assert(HFWork("observe 5 1 0 0 threshold 1 140 0 90 35") == "ok")
    if arg[2] == "1" then assert(HFWork("coverage 5"):match(" 0 1 1 0 0 0 0$")) end
    HFWork("reset 0")

    inspect(0, 0, 90, { [0] = "open 1 140 0 90 35", [1] = "blocked 1" })
    inspect(140, 0, 90, { [2] = "open 1 0 0 90 35" })
    for _, t in ipairs({ 21, 61 }) do
        assert(plan(0, 0, 90, t):match("^probe 0 1 "))
        HFWork("observe " .. t .. " 1 0 1 blocked 1")
    end
    assert(plan(140, 0, 90, 120, 2) == "")
    assert(plan(140, 0, 90, 240, 2):match("^via 1 2 "))
    assert(plan(0, 0, 90, 241, 2):match("^probe 0 1 "))
    assert(HFWork("observe 241 2 0 1 threshold 1 0 140 190 35") == "measured")
    assert(plan(0, 0, 90, 242, 2):match("^go 0 1 0 140 190"))
    assert(plan(140, 0, 90, 242, 1) == "")
    HFWork("reset 0")
    inspect(0, 0, 90, { [0] = "busy 1 2" })
    assert(plan(0, 0, 90, 2) == "")
    HFWork("visit 2 2 A 120 0 90 0")
    HFWork("visit 3 2 B 320 0 90 0")
    assert(plan(0, 0, 90, 3):match("^probe 0 0 "))
    HFWork("reset 0")
    inspect(0, 0, 90, { [0] = "open 1 140 30 90 35" })
    inspect(0, 60, 90, { [0] = "open 1 140 30 90 35" })
    inspect(140, 30, 90, { [2] = "open 1 0 0 90 35" })
    assert(plan(140, 30, 90, 1200):match("^probe 1 8 0 60 90 "))
    assert(HFWork("observe 1200 1 1 8 open 1 0 60 90 35") == "measured")
    counts(1, 0, 1)
    assert(plan(140, 30, 90, 1201) == "")
    if arg[2] == "1" then assert(HFWork("coverage 1201"):match("^1 0 1 0 3 0 0 0 0 24 ")) end
    HFWork("reset 0")
end
checkFloorCoverage()

local player, pawn, c, manager, a = object(1), object(2), object(3), object(4), object(5)
player.GetVelocity = function() return { X = 0, Y = 0 } end
player.GetDistanceTo = zero
player.IsDeadOrUnconscious = no
pawn.Controller, pawn.bIsWaiting, pawn.IsPlayingCarryAnims, pawn.IsPlayerControlled =
    c, false, no, no
pawn.bIsPairedInteractionPlaying, pawn.IsFullBodyMontagePlaying = false, no
c.Pawn, c.CurrentActivity, c.GetTeam = pawn, a, function() return 1 end
c.GetFallinActivity, c.GetCombatActivity = function() return a end, function() return nil end
c.GetActivityQueueCount, c.IsActivelyMovingOnPath, c.bStopDecisionMaking = zero, no, false
a.IsA, a.HasAnyFlags, a.IsActivityPaused = no, no, no
a.GetActivityStatus, a.IsActivityComplete, a.IsProgressActivity = function() return 2 end, no, no
a.bSearchingPath, a.bLastRequestedLocationWaitingForRepath = false, false
a.GetOwningController, a.GetCharacter = function() return c end, function() return pawn end
manager.ActiveCommandTeam, manager.QueuedSwatCommandMap, manager.ReportQueue, manager.ClearingQueue =
    1, {}, {}, {}
manager.CanGiveActivityToSWAT, manager.IsSWATTeamHoldingPosition = yes, no
manager.HasAnyFlags = no
orders.cachedManager = manager
local seen = {
    {
        controller = c,
        pawn = pawn,
        stage = "calm",
        eligible = true,
        npc = {
            role = "swat",
            officerKind = "squad",
        },
    },
    { stage = "combat", npc = { role = "swat", officerKind = "trailer" } },
}
session.settings = { enabled = 1, redTeam = 2, blueTeam = 2, explore = 1 }
local opportunity = loaded["swat/coordination"].opportunity
manager.ActiveCommandTeam = 5
do
    local officer, controller = object(7), object(8)
    officer.Controller, controller.Pawn = controller, officer
    controller.GetTeam, controller.IsActivelyMovingOnPath = c.GetTeam, no
    controller.GetFallinActivity = noop
    local missing = {
        pawn = officer,
        controller = controller,
        npc = { officerKind = "squad" },
        stage = "calm",
        eligible = true,
    }
    opportunity({ missing, seen[1] }, 0, 0, player)
    assert(orders.readySides == 1 and not missing.idle)
    controller.GetActivityQueueCount, controller.CurrentActivity = zero, object(9)
    missing.npc.work = "working"
    orders.intents[1] = { name = "DoArrestTarget", time = 0, frame = 1 }
    seen[1].npc.formedAfter = 1
    opportunity({ seen[1] }, 0, 0, player)
    assert(orders.readySides == 1)
    opportunity({ seen[1], missing }, 0, 0, player)
    assert(orders.readySides == 0, "A free partner must not override a player assignment")
    orders.intents[1], seen[1].npc.formedAfter = nil, nil
end
seen[1].npc.work = "waiting"
for t = 0, 1, 0.5 do
    opportunity(seen, 0, t, player)
    assert(not orders.sweep)
end
orders.lastCommand = 1
seen[1].npc.work = nil
for t = 1.5, 2.5, 0.5 do
    opportunity(seen, 0, t, player)
    assert(not orders.sweep)
end
opportunity(seen, 0, 3, player)
assert(orders.sweep.team == 5 and orders.sweep.free[1] and not orders.sweep.free[2])
assert(orders.sweep.opportunity == 1.5 and orders.sweep.command == 1)
manager.ActiveCommandTeam = 1
assert(orders.sweep and orders.sweep.automatic)
local function command(side, code, name, target, flags)
    flags = flags or {}
    local function ref(v)
        return { get = function() return v end }
    end
    local function label(s)
        return { ToString = function() return s end }
    end
    local controller, widget = object(81), object(82)
    world.GameState, world.GetFullName = manager, function() return "world" end
    session.current = loaded["core/helpers"].worldKey(world)
    controller.Pawn, player.Controller, player.SwatCommandWidget = player, controller, widget
    player.HasAnyFlags, widget.HasAnyFlags, controller.HasAnyFlags = no, no, no
    controller.IsLocalPlayerController = yes
    widget.GetOwningPlayer, widget.GetActiveTeam =
        function() return controller end, function() return flags.selected or side end
    widget.LastContextActor, widget.bHoldingQueueCommandKey = target, flags.queued or false
    local binding = { KeyName = label("One") }
    controller.WasInputKeyJustPressed = function(_, key)
        return key == binding and not flags.automatic
    end
    local value = ref({ CommandType = code, bEnabled = true, InputKey = binding })
    local sys, find = loaded.UEHelpers.GetKismetSystemLibrary, env.StaticFindObject
    manager.ActiveCommandTeam = side
    local frame = (orders.testFrame or 0) + 1
    orders.testFrame = frame
    loaded.UEHelpers.GetKismetSystemLibrary = function()
        return { GetFrameCount = function() return frame end }
    end
    env.StaticFindObject = function(key)
        if key == "/Script/ReadyOrNot.ESwatCommand" then
            return {
                IsValid = yes,
                GetNameByValue = function(_, n)
                    assert(n == code)
                    return label("ESwatCommand::SC_" .. name)
                end,
            }
        end
        return find(key)
    end
    local function call(event, ...)
        callbacks["/Script/ReadyOrNot.SwatCommandWidget:" .. event](ref(widget), ...)
        assert(not loaded["core/telemetry"].metrics.reported[event .. " failed"], event)
    end
    local function issued() call("OnCommandIssued", ref(1), value, ref(flags.default or false)) end
    if flags.menu then
        call("OnOpen")
        call("OnInputKey")
    end
    if flags.reverse then issued() end
    call("DoCommand", value, ref(flags.queued or false), ref(side))
    if not flags.reverse then issued() end
    if flags.style then
        callbacks["/Script/ReadyOrNot.SWATManager:GiveStackUpCommand"](
            ref(manager),
            ref(target),
            ref(side),
            nil,
            nil,
            nil,
            flags.style
        )
    end
    if flags.duplicate then issued() end
    if flags.menu then call("OnClose") end
    loaded.UEHelpers.GetKismetSystemLibrary, env.StaticFindObject = sys, find
end
seen[1].npc.id, session.previous[2] = 2, seen[1]
command(1, 103, "Cancel")
assert(not orders.sweep)
command(5, 19, "StackUp")
local stack = orders.intents[1]
command(1, 111, "Roger")
command(1, 131, "FallIn")
assert(orders.intents[1] == stack and orders.intents[2] == stack)
command(2, 8, "Hold", nil, { selected = 1 })
assert(stack and orders.intents[1] == stack and orders.intents[2].name == "Hold")
command(2, 9, "Resume")
assert(orders.intents[1] == stack and not orders.intents[2])
command(2, 79, "SwapWithAlpha")
assert(orders.intents[1] == stack and not orders.intents[2])
command(5, 103, "Cancel", nil, { selected = 1 })
assert(not next(orders.intents))
do
    local prefix = "/Script/ReadyOrNot.SwatCommandWidget:"
    local widget = player.SwatCommandWidget
    local current = { get = returns(widget) }
    local other = { get = returns(object(83)) }
    callbacks[prefix .. "OnOpen"](current)
    assert(orders.menuOpen == 1)
    callbacks[prefix .. "OnClose"](other)
    assert(orders.menuOpen == 1, "A different widget closed the active command menu")
    player.SwatCommandWidget = other:get()
    loaded["swat/commands"].ensureHooks(session.gameSeconds)
    assert(not orders.menuOpen, "A replaced widget left the command menu open")
    player.SwatCommandWidget = widget
end

do
    local target, frame = object(9), session.channel.incoming
    target.GetFullName = returns("door")
    frame.stamp = os.time()
    frame.stacks.red = { style = "left", count = 8, probability = 0.9 }
    local style = { value = 0, get = function(self) return self.value end }
    function style:set(value) self.value = value == 2 and 3 or value end
    command(1, 19, "StackUp", target, { style = style })
    assert(style.value == 3 and not orders.appliedStacks[1])
    frame.stacks.red = nil
    loaded["swat/navigation"].cancel()
end

scenario("assistance", "navigation", {
    a = a,
    c = c,
    pawn = pawn,
    player = player,
    manager = manager,
    seen = seen,
    command = command,
    opportunity = opportunity,
    ledger = ledger,
    pair = pair,
    returns = returns,
})

local helpers = loaded.UEHelpers
local findWorld, findPlayer = helpers.GetWorld, helpers.GetPlayerController
---@type number?
local seconds = 10
local standalone = yes
world.GameState, world.GetFullName = manager, function() return "world" end
helpers.GetWorld = returns(world)
helpers.GetPlayerController = noop
helpers.GetKismetSystemLibrary = function()
    return { IsStandalone = standalone, GetGameTimeInSeconds = function() return seconds end }
end
env.FindAllOf = returns({})
local transitions, settingsRequest = {}, env.HFSettings
env.HFSettings = function(request)
    if request:match("^begin ") then
        transitions[#transitions + 1] = "begin"
        return "enabled=1 redTeam=1 blueTeam=0 explore=1 metrics=1 studying=1"
    end
    if request == "end" or request == "travel" then
        transitions[#transitions + 1] = request
    elseif request:match("^sample ") then
        transitions.sample = request
    end
    return settingsRequest(request)
end
loops[1]()
loops[1]()
assert(session.channel.adaptive and session.mission == 1)
assert(transitions.sample == "sample 10.0000 -1")
local nativeSubmit = env.HFSubmit
local submitted
env.HFSubmit = function(line)
    submitted = line
    return false
end
loaded["core/telemetry"].emit("commands")
assert((submitted:find("\"utc\":", 1, true) ~= nil) == (arg[2] == "1"))
env.HFSubmit = nativeSubmit
loaded["core/telemetry"].emit("commands")
assert(not session.channel.adaptive and not loaded["core/telemetry"].metrics.ready)
loops[1]()
loops[1]()
assert(session.channel.adaptive and session.mission == 1)
orders.selection, orders.stackIntent, orders.choice, orders.intents[1] = {}, {}, {}, {}
session.previous = { { npc = npc } }
helpers.GetWorld = returns(nil)
loops[1]()
assert(not session.session and not session.channel.adaptive and not next(session.previous))
assert(not orders.selection and not orders.stackIntent and not orders.cachedManager)
assert(not next(orders.intents) and not orders.choice and not orders.doors)
helpers.GetWorld = returns(world)
loops[1]()
loops[1]()
assert(session.channel.adaptive and session.mission == 1)
assert(table.concat(transitions, " ") == "end begin", table.concat(transitions, " "))
local function checkPerception()
    local function actor(id, name)
        local value = object(id)
        value.IsA = function(_, cls)
            return cls ~= "/Script/ReadyOrNot.TrailerSWATCharacter" or name == "trailer"
        end
        value.HasAnyFlags, value.HasAnyInternalFlags, value.IsPlayerControlled = no, no, no
        value.IsDeadOrUnconscious, value.IsIncapacitated, value.IsArrested = no, no, no
        value.GetFullName = returns(name)
        value.GetFName = function() return { ToString = value.GetFullName } end
        value.GetClass = returns(value)
        value.Stress, value.CombatState, value.type = 0, 0, returns("UObject")
        return value
    end
    local function possess(id, p)
        local controller = actor(id, "GOAP")
        controller.Pawn, p.Controller, controller.bDisableSensePerception = p, controller, false
        return controller
    end
    local function list(...)
        local items = { ... }
        return {
            ForEach = function(_, visit)
                for i, v in ipairs(items) do
                    visit(i, { get = function() return v end })
                end
            end,
        }
    end
    local member, trailer, other, localPawn =
        actor(201, "member"), actor(202, "trailer"), actor(203, "other"), actor(204, "player")
    local memberController, trailerController = possess(211, member), possess(212, trailer)
    local otherController, localController = possess(213, other), possess(214, localPawn)
    localController.IsLocalPlayerController, localPawn.IsPlayerControlled = yes, yes
    helpers.GetPlayerController = returns(localController)
    manager.HasAnyFlags, manager.SquadLeader = no, localPawn
    manager.SwatAI, manager.SwatTrailers = list(member, trailer, localPawn), list(trailer)
    local controllers = { memberController, trailerController, otherController, localController }
    local find = env.FindAllOf
    env.FindAllOf = function(name)
        if name == "SWATManager" then return { manager } end
        if name == "SWATController" or name == "BP_SWAT_GOAP_Controller_C" then
            return controllers
        end
        return {}
    end
    local scan = loaded["core/lifecycle"].sample
    scan(true)
    local api, reads = loaded["core/helpers"], 0
    local pawnKey = api.pawnKey
    api.pawnKey = function(pawn)
        if pawn == member then reads = reads + 1 end
        return pawnKey(pawn)
    end
    scan(true)
    api.pawnKey = pawnKey
    assert(reads == 1 and not session.sightCache)
    local function record(p) return session.ids[loaded["core/helpers"].pawnKey(p)] end
    local officer = assert(record(member))
    assert(session.nextId == 3 and not record(localPawn) and officer.officerKind == "squad")
    assert(record(trailer).officerKind == "trailer" and record(other).officerKind == "other")
    local replacement = possess(215, member)
    controllers[5] = replacement
    scan(true)
    assert(
        record(member) == officer
            and session.previous[officer.id].controller == replacement
            and session.nextId == 3
    )
    local sight = loaded["npc/perception"]
    local component = actor(216, "perception")
    component.GetOwner = returns(trailerController)
    component.DominantSense = actor(217, "ReadyOrNotAISense_Sight")
    trailerController.AIPerceptionComponent = component
    local function query(perceive)
        if perceive then component.GetCurrentlyPerceivedActors = perceive end
        session.sightCache = {}
        return sight.sightActors(trailerController, record(trailer))
    end
    trailerController.bDisableSensePerception = true
    local found, status = query()
    assert(not found and status == "disabled")
    trailerController.bDisableSensePerception = nil
    assert(select(2, query()) == "flag unavailable")
    trailerController.bDisableSensePerception = false
    trailerController.GetAIPerceptionComponent = function() return component end
    component.GetOwner = returns(memberController)
    assert(select(2, query()) == "component unavailable")
    component.GetOwner = returns(trailerController)
    local sense = component.DominantSense
    component.DominantSense, component.SensesConfig = nil, list()
    assert(select(2, query()) == "no visual sense")
    component.DominantSense = sense
    assert(select(2, query(function() error("native sight failure") end)) == "failed")
    local seq = session.sequence
    assert(select(2, query()) == "failed" and session.sequence == seq)
    if arg[2] == "1" then assert(record(trailer).sightError:find("native sight failure")) end
    found, status = query(noop)
    assert(#found == 0 and status == "empty" and not record(trailer).sightError)
    trailerController.AIPerceptionComponent =
        { IsValid = function() error("expired direct reference") end }
    assert(select(2, query()) == "empty")
    if arg[2] == "1" then assert(record(trailer).sightError:find("expired direct reference")) end
    trailerController.AIPerceptionComponent = component
    local gone = actor(218, "destroyed")
    gone.IsValid = no
    found, status = query(function(_, impl, out)
        assert(impl == sense)
        out[1], out[2] =
            gone,
            { type = function() return "RemoteUnrealParam" end, get = function() return member end }
    end)
    assert(status == "partial" and #found == 1 and found[1] == member)
    local source = { id = officer.id, witnesses = {}, expression = "downed", episode = 1 }
    local witnesses = { [201] = source }
    for _ = 1, 2 do
        assert(
            sight.observeExpressions(
                trailerController,
                record(trailer),
                witnesses,
                {},
                0,
                seconds,
                localPawn
            )
        )
    end
    assert(source.witnesses[record(trailer).id])
    assert(select(2, query(returns("unexpected"))) == "failed")
    component.GetCurrentlyPerceivedActors = function(_, _, out) out[1] = trailer end
    replacement.AIPerceptionComponent = component
    component.GetOwner = returns(replacement)
    session.sightCache = {}
    assert(select(2, sight.sightActors(replacement, officer)) == "available")
    local witness = { role = "civilian", id = 40, fresh = true }
    assert(
        sight.observeExpressions(replacement, witness, {}, { [202] = true }, 0, seconds, localPawn)
    )
    assert(witness.inSight)
    local settings = session.settings
    session.settings = { social = 0, learning = 0 }
    local alert = { role = "suspect", id = 41, eligible = true, hesitating = false }
    local cue = { id = 42, witnesses = {}, expression = "flight", episode = 1 }
    local allies = { [202] = true }
    assert(
        sight.observeExpressions(replacement, alert, { [202] = cue }, allies, 0, seconds, localPawn)
    )
    assert(
        not cue.witnesses[41] and alert.contactSeen and alert.refreshForecast and not alert.probe
    )
    session.settings.social = 1
    local direct = { role = "suspect", id = 43, eligible = true, hesitating = false }
    local sources = { [202] = cue }
    assert(sight.observeExpressions(replacement, direct, sources, allies, 0, seconds, localPawn))
    local perceived = session.sightCache[replacement:GetAddress()]
    assert(direct.contactSeen and direct.refreshForecast and not cue.witnesses[43])
    assert(perceived.officers[202] == trailer and not perceived.officers[201])
    direct.fresh = nil
    assert(sight.observeExpressions(replacement, direct, sources, allies, 0, seconds, localPawn))
    assert(cue.witnesses[43])
    session.settings.controlled = 1
    assert(sight.watchHesitation(alert) ~= "" and alert.probe)
    session.settings = settings
    session.sightCache = {}
    component.GetCurrentlyPerceivedActors = noop
    assert(
        sight.observeExpressions(replacement, witness, {}, { [202] = true }, 0, seconds, localPawn)
    )
    assert(witness.inSight == false)
    replacement.IsValid = no
    assert(select(2, sight.sightActors(replacement, officer)) == "invalid owner")
    endPlay({ get = returns(member) })
    assert(officer.expired and not record(member))
    local respawned = actor(201, "member")
    controllers[1], controllers[5] = possess(211, respawned), nil
    scan(true)
    local successor = assert(record(respawned))
    assert(successor.id > officer.id and not session.previous[officer.id])
    scan(true)
    assert(record(respawned) == successor)
    env.FindAllOf, helpers.GetPlayerController = find, noop
    env.HFSubmit = function(line)
        if line:find("\"event\":\"lost\"", 1, true) then return false end
        return nativeSubmit(line)
    end
    scan(true)
    env.HFSubmit = nativeSubmit
    assert(not next(session.ids) and not loaded["core/telemetry"].metrics.ready)
    loops[1]()
    loops[1]()
    local frame = HFDevelopmentFrame or HFFrame
    assert(session.channel.adaptive and not frame():find("\n%d+ "))
end
checkPerception()
seconds = nil
loops[1]()
assert(not session.session and not session.channel.incoming and not session.channel.adaptive)
local mission = object(81)
mission.GameState, mission.GetFullName = object(82), function() return "mission" end
local old, new = object(85), object(86)
old.IsLocalPlayerController, old.IsPlayerController = no, yes
new.GetWorld, new.IsLocalPlayerController = function() return mission end, yes
local current = mission
env.FindFirstOf = function()
    return { IsValid = yes, GetWorld = function() return current end }
end
env.FindAllOf = function(k)
    if k == "PlayerController" then return { old, new } end
    return {}
end
helpers.GetWorld, helpers.GetPlayerController = findWorld, findPlayer
standalone = function(_, w) return w == world end
local owner = object(88)
owner.PlayerController = new
local players = {
    owner,
    ForEach = function(self, fn)
        fn(1, { get = function() return self[1] end })
    end,
}
mission.OwningGameInstance = { IsValid = yes, IsA = yes, SessionType = 1, LocalPlayers = players }
mission.AuthorityGameMode = object(87)
mission.GameState.bPvPMode = false
new.HasAnyFlags = no
local allowed = loaded["core/helpers"].singlePlayer
assert(allowed(mission))
for _, mode in ipairs({ 0, 2, 3, 4 }) do
    mission.OwningGameInstance.SessionType = mode
    assert(not allowed(mission))
end
mission.OwningGameInstance.SessionType = 1
mission.AuthorityGameMode.IsValid = no
assert(not allowed(mission))
mission.AuthorityGameMode.IsValid = yes
mission.GameState.bPvPMode = true
assert(not allowed(mission))
mission.GameState.bPvPMode = false
old.GetWorld, old.HasAnyFlags = new.GetWorld, no
old.IsLocalPlayerController = yes
assert(allowed(mission) and findPlayer() == new)
players[2] = object(89)
assert(not allowed(mission))
players[2] = nil
local driver = object(91)
mission.NetDriver, driver.ClientConnections = driver, { object(92) }
assert(not allowed(mission))
mission.DemoNetDriver = driver
assert(allowed(mission))
mission.DemoNetDriver, driver.ClientConnections, driver.ServerConnection = nil, {}, object(93)
assert(not allowed(mission))
driver.ServerConnection = nil
assert(allowed(mission))
old.GetWorld = function() return world end
seconds = 1
world.GameState = nil
loops[1]()
loops[1]()
assert(session.mission == 2 and session.channel.adaptive and findPlayer() == new)
local priorSeq = session.sequence
new.Pawn = object(90)
loops[1]()
assert(session.mission == 2 and session.sequence >= priorSeq)
seconds = 0
loops[1]()
loops[1]()
assert(session.mission == 3 and session.channel.adaptive)
assert(pre and post)
pre()
loops[1]()
loaded["core/lifecycle"].sample(true)
assert(not session.session and not session.channel.incoming)
world.GameState, current = manager, world
post()
post()
loops[1]()
loops[1]()
assert(#loops == 1 and session.mission == 4 and session.channel.adaptive)
pre()
current = mission
local expired = loops[1]
loops[1] = false
post()
post()
expired()
assert(not session.session)
loops[2]()
loops[2]()
assert(#loops == 2 and session.mission == 5 and session.channel.adaptive)
local sequence = table.concat(transitions, " ")
assert(sequence == "end begin end begin end begin travel begin travel begin", sequence)
current = object(83)
current.GetFullName = returns("MainMenu")
loops[2]()
assert(not session.session and transitions[#transitions] == "end")
current = mission
env.HFSettings = settingsRequest
do
    local settings, attempts = env.HFSettings, 0
    env.HFSettings = function(request)
        if request:match("^begin ") then attempts = attempts + 1 end
    end
    pre()
    post()
    loops[2]()
    loops[2]()
    assert(attempts == 1 and session.settings.enabled == 0)
    assert(not session.channel.adaptive and not orders.sweep and not next(orders.trips))
    env.HFSettings = settings
    pre()
    post()
    loops[2]()
    loops[2]()
    assert(session.settings.enabled == 1 and session.channel.adaptive)
    orders.intents[1], orders.trips[2] = { name = "Hold" }, { side = 2, id = 99 }
    orders.guard, orders.returning[1] = 1, 300
    env.HFSettings = function(request)
        if request:match("^begin ") then
            return "enabled=0 redTeam=3 blueTeam=2 explore=0 metrics=0 studying=0"
        end
        return settings(request)
    end
    session.restoreGameplay = true
    loops[2]()
    assert(session.settings.enabled == 0 and not session.channel.adaptive)
    assert(not next(orders.intents) and not next(orders.trips) and not orders.cachedManager)
    assert(not orders.guard and not next(orders.returning))
    env.HFSettings, session.restoreGameplay = settings, true
    loops[2]()
    loops[2]()
    assert(session.settings.redTeam == 1 and session.settings.blueTeam == 0)
end
assert((#health > 0) == (arg[2] == "1"))
scenario("runtime", "diagnostics", {
    helpers = helpers,
    new = new,
    mission = mission,
    toggle = toggle,
    stressTrial = stressTrial,
    cinematic = cinematic,
    nextPage = nextPage,
    prevPage = prevPage,
    loops = loops,
    pre = pre,
    post = post,
    health = health,
    callbacks = callbacks,
    constructors = constructors,
    possessPath = possessPath,
    endPlayPath = endPlayPath,
})
do
    local frame = HFDevelopmentFrame or HFFrame
    assert(not HFSubmit("{"))
    local sample = [[{"event":"snapshot","session":"812-5-0","seq":1,"gameSeconds":1}]]
    sample = string.rep(" ", 262144 - #sample) .. sample
    assert(not HFSubmit(" " .. sample))
    assert(HFSubmit(sample))
    for test, first in ipairs({ 501, 2147483136 }) do
        local key = "812-5-" .. test
        local seq = test == 1 and 100000 or 2147482000
        local function submit(event, fields)
            seq = seq + 1
            assert(
                HFSubmit(
                    string.format(
                        "{\"event\":\"%s\",\"session\":\"%s\",\"seq\":%d,\"gameSeconds\":1%s}",
                        event,
                        key,
                        seq,
                        fields
                    )
                )
            )
        end
        for i = 0, 511 do
            local role = test == 1 and "suspect"
                or i >= 508 and "swat"
                or i % 2 == 0 and "civilian"
                or "suspect"
            local actor = string.format(
                ",\"id\":%d,\"role\":\"%s\",\"stage\":\"alert\",\"eligible\":true",
                first + i,
                role
            )
            submit("character", actor .. ",\"cowerActivities\":1")
            if role ~= "swat" then submit("encounter", actor .. ",\"hesitating\":false") end
        end
        submit("character", ",\"id\":1,\"role\":\"civilian\",\"stage\":\"alert\"")
        local received = {}
        session.previous, session.session, session.gameSeconds = {}, key, 1
        for _ = 1, 6 do
            submit("snapshot", "")
            session.sequence = seq
            local data = frame()
            assert(#data < 65536 and #data > 60000 and data:match("C %d+ 512\n$"), #data)
            bridge.shadowPoll()
            local incoming = assert(session.channel.incoming)
            assert(not incoming.states[1])
            local count = 0
            for id, state in pairs(incoming.states) do
                assert(state.pace and state.duties or state.decision and state.pause)
                count, received[id] = count + 1, true
            end
            assert(count + incoming.omitted == 512 and incoming.omitted > 0)
            if test == 2 then assert(incoming.states[2147483647].duties) end
        end
        for i = 0, 511 do
            assert(received[first + i], i)
        end
    end
end
local retired, unload = loops[2], env.ModRef.OnUnload
session.previous[1] = { npc = { id = 1 } }
orders.cachedManager = manager
local removed = false
if session.display then
    session.display.panel = {
        root = { IsValid = yes, RemoveFromParent = function() removed = true end },
    }
end
local register, attempts = env.RegisterHook, {}
env.RegisterHook = function(path, ...)
    attempts[path] = (attempts[path] or 0) + 1
    if path:match(":OnInputKey$") then error("optional") end
    if path:match(":DoCommand$") and attempts[path] < 3 then return nil end
    return register(path, ...)
end
local replacement = launch()
local retry = replacement["swat/commands"].ensureHooks
local newer = replacement["core/session"].orders
assert(not newer.orderHooks)
retry(1)
retry(2)
assert(not newer.orderHooks)
retry(6)
assert(newer.orderHooks)
for i = 7, 100 do
    retry(i)
end
local prefix = "/Script/ReadyOrNot.SwatCommandWidget:"
assert(attempts[prefix .. "DoCommand"] == 3 and attempts[prefix .. "OnOpen"] == 1)
assert(attempts[prefix .. "OnInputKey"] == 5)
env.RegisterHook = register
HFWork("visit 10 1 a 0 0 0 0")
HFWork("visit 11 1 b 180 0 0 0")
retired()
unload()
assert(removed == (arg[2] == "1"))
assert(not loops[2] and loops[3] and not session.session and not session.channel.incoming)
assert(not next(session.previous) and not orders.cachedManager and HFWork("route 11 a b") == "26")
local queued
env.IsInGameThread = no
env.ExecuteInGameThread = function(fn) queued = fn end
env.ModRef.OnUnload()
env.ModRef.OnUnload()
assert(queued and not loops[3])
env.IsInGameThread = yes
queued()
post()
assert(not loops[4] and HFWork("route 11 a b") == "0")
env.HFFrame, env.HFDevelopmentFrame = false, false
assert(not pcall(start))

HFWork("reset 0")
env.require = function(name) return assert(loaded[name], name) end
assert(loadfile(arg[3], "t", env))()
