local life = require("core/session")
local channel = life.channel
local orders = life.orders
local helpers = require("core/helpers")
local telemetry = require("core/telemetry")
local notifications = require("ui/notifications") --@debug
local motion = require("npc/movement")
local tuning = require("npc/tuning")
local coordination = require("swat/coordination")
local commandHooks = require("swat/commands")
local metrics = telemetry.metrics

local function readResponse(state, factor, face, blend, duration, willingness)
    factor, blend, duration, willingness =
        tonumber(factor), tonumber(blend), tonumber(duration), tonumber(willingness)
    if
        not factor
        or factor < 0
        or factor > 1
        or not blend
        or blend < 0.25
        or blend > 0.8
        or not duration
        or duration < 0.6
        or duration > 2
        or not willingness
        or willingness < 0
        or willingness > 1
    then
        return false
    end
    state.factor, state.face, state.blend = factor, tonumber(face), blend
    state.duration, state.willingness = duration, willingness
    return true
end

local function readShadow()
    --@reference
    local data
    do
        local stream <close> = io.open("semblance-shadow.txt", "r")
        if not stream then return end
        data = stream:read(65536)
    end
    --@end
    --[[@production
    local data = HFFrame()
    --]]
    --[[@development
    local data = HFDevelopmentFrame()
    --]]
    if not data or #data >= 65536 or data:sub(-1) ~= "\n" then return end
    local token, stamp, source, seq, body = data:match("^(%x+) (%d+) ([%d%-]+) (%d+)\n()")
    if not token or #token ~= 16 or #stamp > 12 or #seq > 12 then return end
    stamp, seq = tonumber(stamp), tonumber(seq)
    local states, stacks, assistance = {}, {}, {}
    local priorities = {} --@debug
    local actorCount = 0
    local omitted
    local diagnostic --@debug
    local auto --@reference
    for line in data:gmatch("[^\n]+", body) do
        if omitted then return end
        local prefix = line:sub(1, 2)
        --@reference
        if line == "A" and not auto then
            auto = true
        elseif prefix == "M " then
            --@end
            --[[@native
        if prefix == "M " then
        --]]
            local id, role, decision, pace, retreat, extra =
                line:match("^M (%d+) (%a+) (%d+) (%d+) (%d+)(.*)$")
            local state = states[tonumber(id)]
            pace, retreat = tonumber(pace), tonumber(retreat)
            if
                not state
                or state.pace
                or state.cower
                or pace > 19
                or retreat ~= 0
                or (role ~= "swat" and pace ~= 0)
            then
                return
            end
            if role == "swat" and decision == "0" and not state.decision then
                state.role = role
            elseif role ~= state.role or tonumber(decision) ~= state.decision then
                return
            end
            if role == "swat" then state.pace = pace end
            if extra ~= "" then
                local cower = tonumber(extra:match("^ (%-?%d+%.?%d*)$"))
                if role ~= "civilian" or not cower or cower < -20 or cower > 20 then return end
                state.cower = cower
            end
        elseif prefix == "C " then
            local sent, total = line:match("^C (%d+) (%d+)$")
            sent, total = tonumber(sent), tonumber(total)
            if sent ~= actorCount or actorCount == 0 or total <= sent or total > 512 then
                return
            end
            omitted = total - sent
        elseif prefix == "J " then
            local id, r, p, c, extra = line:match("^J (%d+) (%-?%d+) (%-?%d+) (%-?%d+)(.*)$")
            local state = states[tonumber(id)]
            r, p, c = tonumber(r), tonumber(p), tonumber(c)
            if state and state.role == "swat" then
                local scout = extra == "" and 0 or tonumber(extra:match("^ (%-?%d+)$"))
                if
                    not scout
                    or state.duties ~= nil
                    or math.min(r, p, c, scout) < -20
                    or math.max(r, p, c, scout) > 20
                then
                    state.duties = false
                else
                    state.duties = { restrain = r, report = p, collect = c, scout = scout }
                end
            end
        elseif prefix == "H " then
            local id, decision, pause, help, orient =
                line:match("^H (%d+) (%d+) (%d+) (%-?%d+%.?%d*) (%-?%d+%.?%d*)$")
            local state = states[tonumber(id)]
            pause, help, orient = tonumber(pause), tonumber(help), tonumber(orient)
            if
                not state
                or state.pause
                or not state.decision
                or state.decision ~= tonumber(decision)
                or not pause
                or not help
                or not orient
                or pause < 320
                or pause > 2100
                or help < -16
                or help > 16
                or orient < -12
                or orient > 12
                or (state.role ~= "civilian" and orient ~= 0)
            then
                return
            end
            state.pause, state.help = pause, help
            if state.role == "civilian" then state.orient = orient end
        elseif prefix == "K " or prefix == "R " then
            local id, decision, turn, settle, tracking, cone
            if prefix == "K " then
                id, turn, settle, tracking, cone = line:match(
                    "^K (%d+) (%-?%d+%.?%d*) (%-?%d+%.?%d*) (%-?%d+%.?%d*) (%-?%d+%.?%d*)$"
                )
            else
                id, decision, turn, settle, tracking =
                    line:match("^R (%d+) (%d+) (%-?%d+%.?%d*) (%-?%d+%.?%d*) (%-?%d+%.?%d*)$")
            end
            local state = states[tonumber(id)]
            if not state or state.turn then return end
            turn, settle, tracking = tonumber(turn), tonumber(settle), tonumber(tracking)
            if
                not turn
                or not settle
                or not tracking
                or turn < -20
                or turn > 17
                or settle < -16
                or settle > 38
                or tracking > 0
                or tracking < -18
            then
                return
            end
            if cone then
                cone = tonumber(cone)
                if
                    not cone
                    or (cone < 0 and cone ~= -1)
                    or cone > tuning.maxCone
                    or (state.role and state.role ~= "suspect")
                then
                    return
                end
                state.role, state.combatTiming = "suspect", true
                if cone >= 0 then state.cone = cone end
            elseif
                (state.role ~= "swat" and state.role ~= "suspect")
                or (state.decision or 0) ~= tonumber(decision)
            then
                return
            end
            state.turn, state.settle, state.tracking = turn, settle, tracking
        --@debug
        elseif prefix == "D " then
            local actor, details = line:match("^D %d+ %d+ (%d+) (.*)$")
            if not actor or diagnostic or #details > 1024 then return end
            diagnostic = { id = tonumber(actor), text = details:gsub("|", "\n") }
        --@end
        elseif prefix == "L " or prefix == "P " then
            local team, choice, count, probability =
                line:match("^[LP] (%a+) (%a+) (%d+) ([%d%.]+)$")
            count, probability = tonumber(count), tonumber(probability)
            if
                not count
                or count >= math.huge
                or not probability
                or probability < 0.70
                or probability > 1
            then
                return
            end
            if prefix == "L " then
                if
                    count < 5
                    or (team ~= "red" and team ~= "blue")
                    or assistance[team]
                    or (choice ~= "people" and choice ~= "evidence")
                then
                    return
                end
                assistance[team] = choice
                priorities[team] = { count = count, probability = probability } --@debug
            else
                if
                    count < 8
                    or (team ~= "red" and team ~= "blue" and team ~= "squad")
                    or stacks[team]
                    or not commandHooks.stackStyles[choice]
                then
                    return
                end
                stacks[team] = { style = choice, count = count, probability = probability }
            end
        else
            local id, profile, v, a, extra = line:match("^(%d+) (%w+) (%-?[%d%.]+) ([%d%.]+)(.*)$")
            id, v, a = tonumber(id), tonumber(v), tonumber(a)
            if
                not id
                or id < 1
                or id > 2147483647
                or states[id]
                or not v
                or not a
                or v < -1
                or v > 1
                or a > 1
            then
                return
            end
            actorCount = actorCount + 1
            local state = { profile = profile, arousal = a }
            state.valence = v --@debug
            states[id] = state
            if extra ~= "" then
                local role, decision, factor, face, blend, duration, willingness =
                    extra:match("^ (%a+) (%d+) ([%d%.]+) ([1345]) ([%d%.]+) ([%d%.]+) ([%d%.]+)$")
                decision = tonumber(decision)
                if
                    (role ~= "civilian" and role ~= "suspect")
                    or not decision
                    or decision < 1
                    or decision > seq
                    or not readResponse(state, factor, face, blend, duration, willingness)
                then
                    return
                end
                state.role, state.decision = role, decision
            end
        end
    end
    return {
        token = token,
        stamp = stamp,
        session = source,
        seq = seq,
        states = states,
        stacks = stacks,
        assistance = assistance,
        priorities = priorities, --@debug
        diagnostic = diagnostic, --@debug
        auto = auto, --@reference
        omitted = omitted,
    }
end

local function applyFrame(frame, pulse)
    local count = 0 --@debug
    for id, entry in pairs(life.previous) do
        local npc, state = entry.npc, frame and frame.states[id]
        if
            state
            and frame.seq >= (npc.requiredSeq or 1)
            and (not state.role or state.role == npc.role)
        then
            state.tick, state.frameSeq = pulse, frame.seq
            npc.shadow = state
            count = count + 1 --@debug
        else
            npc.shadow = nil
        end
    end
    --@debug
    if pulse and count > 0 then
        local delay = helpers.elapsed(pulse)
        telemetry.emit(
            "frameReceived",
            ",\"tickSeq\":"
                .. pulse.seq
                .. ",\"frameSeq\":"
                .. frame.seq
                .. ",\"actors\":"
                .. count
                .. ",\"roundTripGameMs\":"
                .. helpers.number(delay and delay * 1000)
        )
    end
    return count
    --@end
end

--@reference
LoopAsync(200, function()
    if not helpers.active() then return true end
    channel.candidate = helpers.attempt(readShadow)
    return false
end)
--@end

--@debug
local function setMode(value, manual)
    coordination.endSweep("mode changed")
    motion.releaseAll()
    channel.adaptive, channel.tick = value, nil
    if metrics.ready and life.session then
        telemetry.emit(
            "modeChanged",
            ",\"mode\":\"" .. channel.mode() .. "\",\"manual\":" .. tostring(manual == true)
        )
    end
    orders.stackIntent, orders.appliedStacks = nil, {}
    for _, last in pairs(life.previous) do
        last.npc.baseline, last.npc.shadow, last.npc.pending = nil, nil, nil
        last.npc.pendingDecision, last.npc.response = nil, nil
        last.npc.yieldUntil, last.npc.yieldEpisode, last.npc.probe = nil, nil, nil
    end
    notifications.notify(
        channel.adaptive and "Human Factor — Adaptive" or "Human Factor — Shadow"
    )
end
--@end

--@reference
local function shadowPoll()
    local now, frame = os.time(), channel.candidate
    local accepted = channel.accepted
    if not accepted or accepted.session ~= life.session then
        accepted = { session = life.session, retired = {} }
        channel.accepted = accepted
    end
    if frame and (frame.stamp > now or now - frame.stamp > 3) then frame = nil end
    local wake = false
    if
        frame
        and frame.session == "-"
        and frame.seq == 0
        and accepted.wake ~= frame.token
        and not accepted.retired[frame.token]
    then
        accepted.wake, wake = frame.token, true
    end
    if frame and frame.session == life.session and frame.seq > 0 and frame.seq <= life.sequence then
        local prior = accepted.frame
        if
            accepted.retired[frame.token]
            or (
                prior
                and (
                    frame.seq < prior.seq
                    or (prior.token == frame.token and frame.stamp < prior.stamp)
                )
            )
        then
            if not accepted.rejected then
                telemetry.emit("frameRejected", ",\"frameSeq\":" .. frame.seq)
            end
            accepted.rejected, frame = true, nil
        elseif prior and prior.token == frame.token and prior.seq == frame.seq then
            prior.stamp = frame.stamp
            frame = prior
        else
            if prior and prior.token ~= frame.token then accepted.retired[prior.token] = true end
            accepted.frame, accepted.rejected, accepted.wake = frame, nil, nil
        end
    else
        frame = nil
    end
    if frame then
        channel.incoming = frame
    elseif channel.connected then
        if life.session and metrics.ready then telemetry.emit("staleFrame") end
        print("[Human Factor] Semblance offline\n")
    end
    if not frame or channel.connected ~= frame.token then
        if channel.adaptive then
            setMode(false)
        else
            applyFrame()
        end
        if not frame then
            channel.disconnect()
            return wake
        end
        channel.connected, channel.reportedSession, channel.tick = frame.token, nil, nil
        print("[Human Factor] Semblance connected\n")
        return true
    end
    local pulse = channel.tick
    if
        pulse
        and (pulse.session ~= life.session or pulse.token ~= frame.token or now - pulse.time > 2)
    then
        if pulse.session == life.session and pulse.token == frame.token then
            telemetry.emit("staleFrame")
        end
        channel.tick, pulse = nil, nil
    elseif pulse and (frame.seq < pulse.seq or frame.stamp < pulse.time) then
        pulse = nil
    else
        channel.tick = nil
    end
    local count = applyFrame(frame, pulse)
    if
        count > 0
        and frame.auto
        and metrics.ready
        and channel.autoToken ~= frame.token
        and channel.manualShadow ~= frame.token
    then
        channel.autoToken = frame.token
        ModRef:SetSharedVariable("HumanFactor.AutoToken", channel.autoToken)
        if not channel.adaptive then setMode(true) end
    end
    if count > 0 then channel.reportedSession = life.session end
    return false
end

return {
    setMode = setMode,
    shadowPoll = shadowPoll,
}
--@end
--@include connect
