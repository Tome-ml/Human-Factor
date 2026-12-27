local life = require("core/session")
local helpers = require("core/helpers")
local restoration = require("npc/restoration")
local edits = restoration.edits
local assignment = require("swat/navigation").assignment
local channel, orders = life.channel, life.orders

local memories = { "recentA", "recentB", "recentC" }

local function rows(row)
    row("assignment", "section")
    row("team")
    row("direction")
    row("activity")
    row("navigation")
    row("model", "section")
    row("stressResponse")
    row("fear")
    row("calm")
    row("arousal")
    row("distress")
    row("tendencies", "section")
    row("cooperate")
    row("hesitate")
    row("withdraw")
    row("turn")
    row("recent", "section")
    for _, key in ipairs(memories) do
        row(key, "event")
    end
    row("learning", "section")
    row("subject", "event")
    row("observed", "event")
    row("prediction", "event")
    row("posterior", "event")
end

local function unit(value)
    local n = tonumber(value)
    if helpers.finite(n) and n >= 0 and n <= 1 then return n end
end

local function age(stamp)
    local t = tonumber(stamp)
    if not helpers.finite(life.gameSeconds) then return end
    if helpers.finite(t) and t >= 0 and t <= life.gameSeconds + 0.00005 then
        return math.max(0, life.gameSeconds - t)
    end
end

local function recent(value)
    if not value then return end
    local stamp, name = value:match("^(%S+) (.+)$")
    local seconds = age(stamp)
    if seconds and seconds <= 30 then return name, seconds end
end

local function elapsed(seconds)
    return string.format("%02d SEC", math.floor(seconds))
end

local experiences = {
    ["visual encounter"] = "VISUAL CONTACT",
    ["perceived threat"] = "THREAT DETECTED",
    ["social pressure"] = "SHOUT HEARD",
    ["lost friendly contact"] = "SEPARATION",
    ["renewed friendly contact"] = "REUNION",
    ["physical distress"] = "CONDITION WORSENED",
    ["physical relief"] = "CONDITION IMPROVED",
    ["completed surrender"] = "SURRENDERED",
    ["resumed encounter"] = "SURRENDER ENDED",
    ["heightened alert"] = "BECAME ALERT",
    ["acute conflict"] = "ENTERED COMBAT",
    anticipation = "BECAME SUSPICIOUS",
    ["unfinished interaction"] = "TASK INTERRUPTED",
    ["resolved interaction"] = "TASK COMPLETED",
    ["physical impact"] = "PHYSICAL IMPACT",
    ["sudden shock"] = "SUDDEN SHOCK",
    injury = "BULLET INJURY",
    ["sensory overload"] = "FLASHBANG",
    disorientation = "STUNNED",
    ["sustained threat"] = "SUPPRESSION",
    ["sudden threat"] = "GUNFIRE",
    flight = "WITNESSED FLIGHT",
    cooperation = "WITNESSED COMPLIANCE",
    downed = "SAW SOMEONE GO DOWN",
    afraidFace = "SAW SIGNS OF FEAR",
    distressFace = "SAW SIGNS OF DISTRESS",
    settledFace = "SAW SOMEONE SETTLE",
    hesitation = "WITNESSED HESITATION",
    stillHesitation = "SAW CONTINUED HESITATION",
    surrenderAnimation = "SAW A SURRENDER GESTURE",
}

local lessons = {
    ["aggressive noise"] = { "AGGRESSIVE PLAYER NOISE", "AGGRESSIVE", "NONAGGRESSIVE" },
    ["next active stress change"] = { "RISE IN STRESS", "STRESS ROSE", "STRESS FELL" },
    ["exposure rise"] = { "STRESS RISE BETWEEN THREATS", "STRESS ROSE", "STRESS FELL" },
    ["pressure rise"] = { "STRESS RISE BETWEEN SHOUTS", "STRESS ROSE", "STRESS FELL" },
    ["own flight"] = { "FLIGHT VS. COOPERATION", "FLED", "COOPERATED" },
    ["seen flight"] = { "SEEING FLIGHT VS. COOPERATION", "SAW FLIGHT", "SAW COOPERATION" },
    ["seen distress vs hesitation"] = {
        "SEEING DISTRESS VS. HESITATION",
        "SAW DISTRESS",
        "SAW HESITATION",
    },
    ["stationary vs moving hesitation"] = { "STILLNESS DURING HESITATION", "STOOD STILL", "MOVED" },
    ["interruption restrain"] = { "RESTRAINT INTERRUPTED", "INTERRUPTED", "COMPLETED" },
    ["interruption report"] = { "REPORT INTERRUPTED", "INTERRUPTED", "COMPLETED" },
    ["interruption collect"] = { "EVIDENCE PICKUP INTERRUPTED", "INTERRUPTED", "COMPLETED" },
}
for event, context in pairs({
    visualContact = "CONTACT",
    aggressiveStimulus = "A THREAT",
    officerPressure = "A SHOUT",
    socialSignal = "A SOCIAL CUE",
    encounter = "AN ENCOUNTER",
}) do
    local suffix = event == "visualContact" and "" or " after " .. event
    lessons["hesitating at next contact sample" .. suffix] =
        { "HESITATION AFTER " .. context, "HESITATED", "NO HESITATION" }
    lessons["still hesitating at next sample" .. suffix] =
        { "STILL HESITANT AFTER " .. context, "STILL HESITANT", "HESITATION ENDED" }
end

local function learning(data, history)
    local lesson = lessons[data.last]
    local issued, resolved = tonumber(data.forecast), tonumber(data.observation)
    local before, after = unit(data.prediction), unit(data.posterior)
    local seconds = age(data.learnedAt)
    if
        not lesson
        or not seconds
        or (not history and seconds > 18)
        or not before
        or not after
        or not issued
        or not resolved
        or issued % 1 ~= 0
        or resolved % 1 ~= 0
        or issued < 1
        or issued >= resolved
        or resolved > life.sequence
        or (data.outcome ~= "true" and data.outcome ~= "false")
    then
        return
    end
    return lesson[1], lesson[data.outcome == "true" and 2 or 3], before, after, seconds
end

local roles = { swat = "OFFICER", civilian = "CIVILIAN", suspect = "SUSPECT" }
local stages = {
    calm = "CALM",
    suspicious = "SUSPICIOUS",
    alert = "ALERT",
    combat = "ENGAGED",
    surrendered = "SURRENDERED",
}
local profiles = { default = "STANDARD", steady = "STEADY", sensitive = "SENSITIVE" }
local duties = {
    formation = { "FALLING IN", "FALL IN" },
    move = { "REPOSITIONING", "MOVEMENT" },
    report = { "REPORTING", "REPORT" },
    restrain = { "RESTRAINING", "RESTRAINT" },
    collect = { "SECURING", "EVIDENCE COLLECTION" },
    door = { "DOOR DUTY", "DOOR OPERATION" },
    clearing = { "CLEARING", "ROOM CLEARANCE" },
    stack = { "STACKING UP", "STACK UP" },
    landmark = { "SEARCHING", "AREA SEARCH" },
    search = { "SEARCHING", "SEARCH AND SECURE" },
    explore = { "EXPLORING", "EXPLORATION" },
    approach = { "REPOSITIONING", "APPROACH" },
    yield = { "REPOSITIONING", "MAKING ROOM" },
}
local routes = { travel = "MOVING", waiting = "WAITING", stalled = "POSSIBLE DELAY" }
local teams = require("swat/coordination").teams

local function officer(entry)
    local npc, c = entry.npc, entry.controller
    local side = helpers.attempt(function() return c:GetTeam() end)
    local team = (side == 1 or side == 2) and teams[side]:upper()
        or npc.officerKind == "trailer" and "TRAILER"
        or nil
    local a = c.CurrentActivity
    if
        npc.officerKind ~= "squad"
        or not npc.task
        or not helpers.same(npc.activity, a)
        or a:IsActivityComplete() ~= false
        or a:IsActivityPaused() ~= false
    then
        return team
    end
    local task = assignment(npc)
    local control
    local trip, order = orders.trips[side], npc.directive
    local purpose = npc.movementPurpose
    local activity, source, route = duties[purpose], nil, routes[npc.work]
    if
        channel.adaptive
        and trip
        and trip.id == npc.id
        and trip.session == life.session
        and trip.goal
        and not trip.door
        and helpers.same(a, trip.activity)
        and helpers.same(trip.pawn, entry.pawn)
        and c:GetMoveStatus() == 3
    then
        activity, source = duties[trip.purpose], "HUMAN FACTOR"
        control = trip.purpose == "explore" and "AUTONOMOUS" or "ASSISTED"
        route = "MOVING"
    elseif
        channel.adaptive
        and task
        and task.kind == purpose
        and task.side == side
        and task.sample
        and helpers.same(a, task.sample.activity)
        and orders.sweep.session == life.session
    then
        source = "HUMAN FACTOR"
        control = orders.sweep.automatic and "AUTONOMOUS" or "PLAYER REQUEST"
    elseif
        order
        and not order.ended
        and order.intent
        and order.intent == orders.intents[side]
        and order.purpose == purpose
        and order.side == side
        and helpers.same(order.pawn, entry.pawn)
        and helpers.same(order.controller, c)
        and helpers.same(a, order.activity)
    then
        control = "PLAYER ORDER"
    end
    local recovery = npc.recovery
    if
        channel.adaptive
        and recovery
        and recovery.accepted
        and helpers.same(recovery.activity, a)
    then
        route = "RECOVERING"
    end
    return team, activity, source, route, control
end

local function readback(entry, field, change)
    local object = change.object
    if not object:IsValid() or (change.owned and not change.owned()) then return end
    if edits.limits[entry.npc] == change then
        if not helpers.same(restoration.movementOwner(object), entry.pawn) then return end
    elseif not change.owned and not helpers.same(object, entry.pawn) then
        return
    end
    local value = object[field]
    if not helpers.finite(value) then return end
    return value, not change.marker or ModRef:GetSharedVariable(change.key) == change.marker
end

local function turnSpeed(entry, state)
    local npc = entry.npc
    if npc.role ~= "suspect" or not entry.eligible then return end
    local responses = edits.responses[npc]
    local change = responses and responses.TurnDegreesPerSecond
    if
        channel.adaptive
        and change
        and change.persisted
        and helpers.same(change.object, entry.pawn)
        and helpers.finite(change.base)
        and change.base > 0
        and helpers.finite(change.value)
    then
        local ok, current, owned = pcall(readback, entry, "TurnDegreesPerSecond", change)
        local percent = (change.value / change.base - 1) * 100
        if ok and owned and current == change.value and percent >= -20.01 and percent <= 17.01 then
            return "APPLIED TURN SPEED", string.format("%+.0f%%", percent)
        end
    end
    local turn = state.turn
    if
        channel.accepts(npc)
        and state.role == npc.role
        and state.frameSeq == channel.incoming.seq
        and helpers.finite(turn)
        and turn >= -20
        and turn <= 17
        and math.abs(turn) >= 3
    then
        return "SUGGESTED TURN SPEED", string.format("%+d%%", turn)
    end
end

local function ease(t)
    t = math.min(1, math.max(0, t))
    return t * t * (3 - 2 * t)
end

local function stop(panel)
    local timer = panel.timer
    panel.timer, panel.animate = nil, nil
    if timer then pcall(CancelDelayedAction, timer) end
end

local function clear(panel)
    stop(panel)
    if panel.target then
        panel.root:SetVisibility(1)
        panel.target, panel.lost = nil, nil
    end
end

local function animate(panel, now)
    local opacity = panel.lost and 1 - ease((now - panel.lost - 0.20) / 0.20)
        or ease((now - panel.entered) / 0.15)
    if panel.lost and opacity == 0 then return clear(panel) end
    if opacity ~= panel.opacity then
        panel.root:SetRenderOpacity(opacity)
        panel.opacity = opacity
    end
    return panel.lost or opacity < 1
end

local function transition(panel, now, detach)
    if panel.timer and not IsValidDelayedActionHandle(panel.timer) then stop(panel) end
    if not animate(panel, now) or panel.timer then return end
    local function tick()
        if life.display.panel ~= panel or panel.animate ~= tick then return end
        if not helpers.active() or panel.session ~= life.session then return detach() end
        local ok, running = pcall(animate, panel, os.clock())
        if not ok then
            if HFHealth then HFHealth("hudError " .. tostring(running):sub(1, 160)) end
            return detach()
        end
        if not running then stop(panel) end
    end
    local handle = helpers.attempt(LoopInGameThreadWithDelay, 16, tick)
    if handle and IsValidDelayedActionHandle(handle) then
        panel.timer, panel.animate = handle, tick
    else
        -- A failed timer can leave the panel invisible
        animate(panel, math.huge)
    end
end

local function update(panel, entry, state, data, style, detach)
    if not state then return clear(panel) end
    local now = os.clock()
    if not entry then
        panel.lost = panel.lost or now
        return transition(panel, now, detach)
    end
    local npc, labels = entry.npc, panel.labels
    if not data or not roles[npc.role] then return clear(panel) end
    if panel.target ~= npc then
        clear(panel)
        panel.target, panel.entered = npc, now
        panel.root:SetVisibility(3)
    end
    panel.lost = nil
    local white, gray, muted, red = style.white, style.gray, style.muted, style.red
    local function line(key, left, right, color, accent)
        local r = labels[key]
        if style.visible(r, left ~= nil) then
            style.write(r.left, left, color or white)
            if r.right then style.write(r.right, right or "", accent or gray) end
        end
    end

    local swat = npc.role == "swat"
    local heading, description = stages[entry.stage], nil
    local team, activity, source, route, control
    if swat then
        team, activity, source, route, control = officer(entry)
        if activity and entry.stage ~= "combat" then
            heading = npc.work == "travel" and npc.movementPurpose == "collect" and "REPOSITIONING"
                or activity[1]
        end
        if route == "RECOVERING" then
            description = "Human Factor is restoring the route."
        elseif control == "AUTONOMOUS" then
            description = "Carrying out an autonomous assignment."
        elseif control == "PLAYER ORDER" then
            description = "Following a player order."
        end
    else
        if entry.stage ~= "surrendered" then
            heading = npc.expression == "flight" and "FLEEING"
                or npc.expression == "surrenderAnimation" and "SURRENDERING"
                or npc.expression == "cooperation" and "COMPLYING"
                or npc.hesitating == true and "HESITATING"
                or heading
        end
        if npc.inSight == true then description = "An officer is in sight." end
    end
    style.identity(
        labels,
        roles[npc.role],
        string.format("%02d", npc.id),
        channel.adaptive and "" or "SHADOW"
    )
    line("state", heading)
    line("description", description)
    line("assignment", (team or activity or route or control) and "ASSIGNMENT", source, muted)
    line("team", team and "TEAM", team)
    line("direction", control and "CONTROL", control)
    line("activity", activity and "ACTIVITY", activity and activity[2])
    line("navigation", route and "NAVIGATION", route)

    local any = false
    local function measure(key, name, enabled)
        local value = enabled and unit(data[key]) or nil
        line(key, value and name, value and string.format("%.0f%%", 100 * value))
        if value then any = true end
        return value
    end
    local stress = measure(
        "stressResponse",
        "STRESS RESPONSE",
        helpers.finite(entry.stress) and entry.stress >= 0
    )
    measure("fear", "FEAR", not swat)
    measure("calm", "COMPOSURE", true)
    measure("arousal", "AROUSAL", true)
    measure("distress", "DISTRESS", not swat and not stress)
    line("model", any and "PSYCHOLOGY" or nil, profiles[data.profile], muted)

    local deciding = not swat and entry.eligible == true and entry.stage ~= "surrendered"
    local function score(key, name)
        local value = deciding and unit(data[key]) or nil
        line(key, value and name, value and string.format("%.2f", value))
        return value
    end
    local cooperation = score("cooperate", "COOPERATION")
    local hesitation = score("hesitate", "HESITATION")
    local withdrawal = score("withdraw", "WITHDRAWAL")
    local turn, value = turnSpeed(entry, state)
    local scores = cooperation or hesitation or withdrawal
    line("tendencies", (scores or turn) and "BEHAVIOR", scores and "MODEL SCORES", muted)
    line("turn", turn, value)

    local youngest, count = 0, 0
    for _, key in ipairs(memories) do
        local label, seconds = recent(data[key])
        local cue = experiences[label]
        if cue and seconds >= youngest then
            count, youngest = count + 1, seconds
            line(memories[count], cue, elapsed(seconds), white, red)
        end
    end
    for i = count + 1, #memories do
        line(memories[i])
    end
    line(
        "recent",
        count > 0 and (swat and "RECENT ACTIVITY" or "RECENT EXPERIENCE") or nil,
        nil,
        muted
    )

    local subject, outcome, before, after, since = learning(data)
    line("learning", subject and "LEARNING", subject and elapsed(since), muted)
    line("subject", subject)
    line("observed", outcome and "OBSERVED", outcome)
    line(
        "prediction",
        subject and "PREVIOUS ESTIMATE",
        before and string.format("%.1f%%", 100 * before)
    )
    line(
        "posterior",
        subject and "UPDATED ESTIMATE",
        after and string.format("%.1f%%", 100 * after),
        white,
        since and since < 5 and red or white
    )
    transition(panel, now, detach)
end

return {
    rows = rows,
    update = update,
    stop = stop,
    learning = learning,
    readback = readback,
    officer = officer,
    memories = memories,
    recent = recent,
    unit = unit,
}
