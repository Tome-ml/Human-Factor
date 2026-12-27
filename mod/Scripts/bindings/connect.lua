--@reference
local life, channel, orders, metrics, helpers, telemetry, coordination, motion, readShadow, applyFrame, setMode =
    ...
--@end
local announced
local function current(frame, now)
    return frame
        and frame.session == life.session
        and frame.seq == life.sequence
        and now >= frame.stamp
        and now - frame.stamp <= 3
end

local function shadowPoll()
    local frame = metrics.ready and helpers.attempt(readShadow)
    local now = os.time()
    local first = not channel.connected
    local valid = current(frame, now)
    -- A lost event can be missed while submissions are offline
    if valid and (first or frame.omitted) then
        for id in pairs(frame.states) do
            if id <= life.nextId and not life.previous[id] then
                telemetry.emit("lost", ",\"id\":" .. id)
                frame.states[id] = nil
            end
        end
    end
    if not valid or not metrics.ready then
        telemetry.autonomy(
            metrics.ready and "adaptive frame unavailable" or "native submission unavailable"
        )
        --@debug
        if HFHealth then
            local reason = not metrics.ready and "submission"
                or not frame and "missing or malformed"
                or frame.session ~= life.session and "session"
                or frame.seq ~= life.sequence and "sequence"
                or "stale"
            HFHealth("rejected " .. reason)
        end
        --@end
        channel.disconnect()
        applyFrame()
        if not first then
            orders.stackIntent, orders.appliedStacks = nil, {}
            coordination.endSweep("stale frame")
            motion.releaseAll(true)
        end
        return life.session ~= nil
    end
    --@debug
    if HFHealth then HFHealth("accepted") end
    if HFHealth and frame.omitted then HFHealth("capacity " .. frame.omitted) end
    --@end
    channel.incoming, channel.connected, channel.reportedSession = frame, frame.token, life.session
    if first then channel.adaptive = not channel.manualShadow end --@debug
    --[[@production
    if first then channel.adaptive = true end
    --]]
    if channel.adaptive and not announced then
        print("[Human Factor] Semblance adaptive frame received\n")
        announced = true
    end
    local pulse = channel.tick
    channel.tick = nil
    if
        pulse
        and (
            pulse.session ~= life.session
            or pulse.token ~= frame.token
            or now - pulse.time > 2
            or frame.seq < pulse.seq
            or frame.stamp < pulse.time
        )
    then
        pulse = nil
    end
    local count = applyFrame(frame, pulse)
    --@debug
    if pulse and count > 0 then
        telemetry.emit(
            "frameReceived",
            ",\"tickSeq\":"
                .. pulse.seq
                .. ",\"frameSeq\":"
                .. frame.seq
                .. ",\"actors\":"
                .. count
                .. ",\"roundTripGameMs\":"
                .. helpers.number((life.gameSeconds - pulse.started) * 1000)
        )
    end
    --@end
    return first
end

local function refresh()
    if not channel.connected or not metrics.ready then return end
    local frame = helpers.attempt(readShadow)
    if not current(frame, os.time()) or frame.token ~= channel.connected then return end
    for id, entry in pairs(life.previous) do
        local npc, state = entry.npc, frame.states[id]
        if
            npc.refreshForecast
            and state
            and frame.seq >= (npc.requiredSeq or 1)
            and state.role == npc.role
        then
            state.frameSeq = frame.seq
            npc.shadow = state
        end
        npc.refreshForecast = nil
        -- Unchanged actors keep their recovery tick
        frame.states[id] = npc.shadow
    end
    channel.incoming = frame
end

return {
    shadowPoll = shadowPoll,
    refresh = refresh,
    setMode = setMode, --@debug
}
