local life = require("core/session")
local helpers = require("core/helpers")
local metrics = require("core/telemetry").metrics
local edits = require("npc/restoration").edits
local tuning = require("npc/tuning")
local cinematic = require("ui/cinematic")
local morale = require("ui/morale")
local channel, orders, display = life.channel, life.orders, life.display

local capacity = 25
local titles = {
    "OVERVIEW",
    "PSYCHOLOGY",
    "LEARNING",
    "INTERVENTIONS",
    "NATIVE STATE",
    "SQUAD",
    "COVERAGE",
    "RUNTIME",
}
local teams = require("swat/coordination").teams
local Crew = require("swat/crew")

local function text(value)
    if value == nil then return "-" end
    if type(value) == "boolean" then return value and "YES" or "NO" end
    if type(value) == "number" and not helpers.finite(value) then return "-" end
    return tostring(value):gsub("[%c%s]+", " "):upper()
end

local function num(value, pattern)
    return helpers.finite(value) and string.format(pattern or "%.3f", value) or "-"
end

local function elapsed(time)
    if helpers.finite(time) and life.gameSeconds and time <= life.gameSeconds then
        return num(life.gameSeconds - time, "%.1f S")
    end
end

local function pair(a, b)
    return text(a) .. " / " .. text(b)
end

local function ref(id)
    return id and "#" .. id or "-"
end

local function names(set)
    local list = {}
    for k, v in pairs(set or {}) do
        if v then list[#list + 1] = k end
    end
    table.sort(list)
    return #list > 0 and table.concat(list, " / ") or nil
end

local function row(card, label, value, kind)
    card[#card + 1] = { text(label), text(value), kind = kind or "spec" }
end

local function section(card, label, tag)
    row(card, label, tag or "", "section")
end

local function event(card, label, value)
    row(card, label, value, "event")
end

local function action(value)
    if not value then return end
    return (
        value
            :gsub("TurnDegreesPerSecond", "Turn deg/s")
            :gsub("RequiredTimeTrackingTarget", "Track time")
            :gsub("LastKnownTrackingTime", "Last target time")
            :gsub("CivilianCowerActivityDuration", "Cower")
            :gsub("CallForHelpCoolDownDuration", "Help cooldown")
            :gsub("FocusTurnSpeed", "Focus turn")
            :gsub("HFShotConeScale", "Aim cone")
            :gsub("CoverLandmarkEvaluationCooldown", "Cover interval")
            :gsub("MaxWalkSpeed", "Walk speed")
    )
end

local function difficulty()
    local library = StaticFindObject("/Script/Engine.Default__SubsystemBlueprintLibrary")
    local class = StaticFindObject("/Script/ReadyOrNot.DifficultySubsystem")
    if not library:IsValid() or not class:IsValid() then return end
    local subsystem = library:GetEngineSubsystem(class)
    if subsystem:IsValid() then
        return subsystem.CurrentDifficulty.TagName:ToString():match("^Difficulty%.(.+)")
    end
end

local function rates(panel, data)
    local now, scans, ticks = tonumber(data.time), tonumber(data.scans), tonumber(data.ticks)
    if
        not life.enabled
        or not helpers.finite(now)
        or not helpers.finite(scans)
        or not helpers.finite(ticks)
        or scans < 0
        or ticks < 0
    then
        panel.start, panel.rates = nil, nil
        return "-"
    end
    if panel.start and (now < panel.start or scans < panel.scans or ticks < panel.ticks) then
        panel.start, panel.rates = nil, nil
    end
    if not panel.start or now - panel.start >= 4 then
        if panel.start then
            local dt = now - panel.start
            panel.rates = string.format(
                "%.1f / %.2f HZ",
                (scans - panel.scans) / dt,
                (ticks - panel.ticks) / dt
            )
        end
        panel.start, panel.scans, panel.ticks = now, scans, ticks
    end
    return panel.rates or "SAMPLING"
end

local function connection(panel, data, synced)
    if synced then panel.connected = true end
    return not life.enabled and "PAUSED"
        or not metrics.ready and "SUBMISSION FAILED"
        or synced and "CONNECTED"
        or channel.incoming and "STALE"
        or panel.connected and "OFFLINE"
        or data.session and "INITIALIZED"
        or "AWAITING FRAME"
end

local function summary(panel, left, data, synced, trace)
    local now = os.time()
    if not panel.checked or now < panel.checked or now - panel.checked >= 5 then
        panel.difficulty, panel.checked = helpers.attempt(difficulty), now
    end
    local mission = (life.worldName or ""):match("%.([%w_]+)") or "-"
    mission =
        mission:gsub("^RoN_", ""):gsub("_BarricadedSuspects", ""):gsub("_Core$", ""):gsub("_", " ")
    local census = life.enabled and display.census
    local active = { suspect = 0, civilian = 0, squad = 0, trailer = 0, other = 0 }
    local total, linked, eligible, influenced, missing, checked = 0, 0, 0, 0, 0, 0
    local warning
    if census then
        for _, entry in pairs(life.previous) do
            local npc, stage = entry.npc, entry.stage
            if stage and stage ~= "inactive" and stage ~= "surrendered" and stage ~= "unknown" then
                local kind = npc.role == "swat" and (npc.officerKind or "other") or npc.role
                active[kind] = active[kind] + 1
            end
            total = total + 1
            if entry.eligible then eligible = eligible + 1 end
            if npc.influenced then influenced = influenced + 1 end
            if synced and npc.shadow and channel.incoming.states[npc.id] == npc.shadow then
                linked = linked + 1
            end
            if npc.role ~= "swat" and entry.moraleStatus then
                checked = checked + 1
                if entry.moraleStatus ~= "available" then
                    missing = missing + 1
                    warning = entry.moraleStatus .. " / " .. npc.role .. " " .. ref(npc.id)
                end
            end
        end
    end
    section(left, "MISSION", panel.difficulty)
    row(left, "LOCATION", mission)
    row(left, "GAME CLOCK", num(life.gameSeconds, "%.1f S"))
    row(left, "SEMBLANCE", connection(panel, data, synced))
    row(left, "LINKED / TRACKED", census and pair(linked, total))
    row(left, "SCAN / SIMULATION", panel.rate)
    row(left, "JSONL", not life.enabled and "PAUSED" or data.trace)
    section(left, "ACTIVE CHARACTERS")
    row(left, "SUSPECTS / CIVILIANS", census and pair(active.suspect, active.civilian))
    row(left, "SQUAD / TRAILERS", census and pair(active.squad, active.trailer))
    if active.other > 0 then row(left, "OTHER OFFICERS", active.other) end
    row(left, "ELIGIBLE / INFLUENCED", census and pair(eligible, influenced))
    section(left, "MISSION TOTALS")
    row(left, "PROPOSALS", data.proposals)
    row(left, "TRIED / CONFIRMED", pair(metrics.attempts, metrics.applied))
    row(left, "LEARNED UPDATES", data.learned)
    row(left, "SQUAD ASSISTANCE", orders.sweep and orders.sweep.phase or "IDLE")
    if not life.enabled then
        event(left, "OBSERVATION", "CTRL + F8 TO RESUME")
    elseif not census then
        event(left, "SCAN", "INCOMPLETE")
    elseif trace then
        event(left, "CAMERA", trace)
    end
    if not data.session then event(left, "DIAGNOSTICS", "UNAVAILABLE") end
    if data.trace == "write failed" then event(left, "RECORDING", "FAILED") end
    if orders.orderHooks == false then event(left, "COMMAND HOOKS", "UNAVAILABLE") end
    if warning then
        event(left, "MORALE", missing > 1 and pair(missing, checked) .. " INCOMPLETE" or warning)
    end
    if life.enabled and display.issue then event(left, "READ ERROR", display.issue) end
    if (tonumber(data.dropped) or 0) > 0 then event(left, "DROPPED RECORDS", data.dropped) end
    if synced and channel.incoming.omitted then
        event(left, "OMITTED ACTORS", channel.incoming.omitted)
    end
end

local function eligibility(entry)
    local n = entry.npc
    return n.role == "swat" and n.officerKind ~= "squad" and "OBSERVE ONLY"
        or n.protected and "PROTECTED"
        or n.manual and "MANUAL TRIAL"
        or n.blocked and "BLOCKED"
        or entry.eligible and "ELIGIBLE"
        or entry.stage == "unknown" and "UNVERIFIED"
        or entry.eligible == false and "INELIGIBLE"
        or "-"
end

local function results(card, n, d)
    section(card, "INTERVENTIONS", "LAST RESULTS")
    row(card, "PROPOSED", action(n.proposal))
    if n.failed then event(card, "ATTEMPT", action(n.failed)) end
    row(card, "CONFIRMED", action(n.applied), n.applied and "event")
    row(card, "FOLLOW-UP", action(d.follow))
end

local function overview(card, entry, d, s)
    local n, body = entry.npc, entry.npc.condition or {}
    section(card, "OBSERVATION", eligibility(entry))
    row(card, "ACTIVITY", n.task or helpers.attempt(morale.activity, entry))
    row(card, "HEALTH / MAX", pair(body.health, body.maximum))
    row(card, "STRESS", num(entry.stress))
    if n.role == "swat" then
        row(card, "DUTY", n.movementPurpose or n.work)
    else
        row(card, "MORALE", entry.morale == nil and entry.moraleReason or num(entry.morale))
        row(card, "HESITATING", n.hesitating)
    end
    row(card, "IN SIGHT", n.inSight)
    section(card, "PSYCHOLOGY", d.profile or s.profile or "UNAVAILABLE")
    row(card, "FEAR / ANGER", pair(d.fear, d.anger))
    row(card, "AROUSAL / VALENCE", pair(d.arousal or num(s.arousal), d.valence or num(s.valence)))
    row(card, "DISTRESS / COMPOSURE", pair(d.distress, d.calm))
    row(card, "LAST IMPULSE", d.cue)
    row(card, "COOPERATE / HESITATE", pair(d.cooperate, d.hesitate))
    row(card, "WITHDRAW", d.withdraw)
    results(card, n, d)
    local _, outcome, previous, updated, seconds = cinematic.learning(d, true)
    if outcome then
        section(card, "LAST LEARNING", num(seconds, "%.1f S AGO"))
        row(card, d.last, "")
        event(card, outcome, num(previous) .. " > " .. num(updated))
    end
    if d.legacy then row(card, d.legacy, "") end
end

local function psychology(left, right, d)
    section(left, "TRAITS", d.profile)
    row(left, "PRACTICE", d.practice)
    row(left, "WEAPON SKILL", d.weaponSkill)
    row(left, "RESILIENCE", d.resilience)
    row(left, "PATIENCE", d.patience)
    row(left, "TOLERANCE", d.tolerance)
    row(left, "AGENCY", d.agency)
    row(left, "AFFILIATION", d.affiliation)
    row(left, "CAUTION", d.caution)
    row(left, "SOCIAL SUSCEPTIBILITY", d.susceptibility)
    row(left, "VALENCE SENSITIVITY", d.valenceGain)
    row(left, "AROUSAL SENSITIVITY", d.arousalGain)
    row(left, "HALF-LIFE IN SECONDS", d.halfLife)
    section(left, "EMOTION")
    row(left, "VALENCE", d.valence)
    row(left, "AROUSAL", d.arousal)
    row(left, "FEAR", d.fear)
    row(left, "ANGER", d.anger)
    row(left, "DISTRESS", d.distress)
    row(left, "COMPOSURE", d.calm)
    row(left, "STRESS RESPONSE", d.stressResponse)
    row(left, "BODY ACTIVATION", d.activation)
    row(left, "INJURY", d.injury)
    row(left, "BODY DEMAND", d.bodyDemand)
    row(left, "SUSTAINED DEMAND", d.demand)
    section(right, "APPRAISAL")
    row(right, "DANGER", d.danger)
    row(right, "CONTROL", d.control)
    row(right, "UNCERTAINTY", d.uncertainty)
    row(right, "FAMILIARITY", d.familiarity)
    row(right, "REMEMBERED ADVERSITY", d.memory)
    row(right, "PRESSURE", d.pressure)
    row(right, "SOCIAL INFLUENCE", d.social)
    row(right, "KNOWLEDGE / OCCUPATION", pair(d.knowledge, d.occupation))
    row(right, "PLACE / PRESSURE", pair(d.place, d.placePressure))
    section(right, "MODEL SCORES", ref(d.intent))
    row(right, "COOPERATION", d.cooperate)
    row(right, "HESITATION", d.hesitate)
    row(right, "WITHDRAWAL", d.withdraw)
    row(right, "INITIATIVE", d.initiative)
    row(right, "AVOIDANCE", d.avoidance)
    row(right, "SELF-PRESERVATION", d.preservation)
    if d.load then
        section(right, "PERFORMANCE")
        row(right, "LOAD", d.load)
        row(right, "MOTOR STABILITY", d.motor)
        row(right, "ATTENTION STABILITY", d.attention)
        row(right, "LATENCY COST", d.latency)
    end
end

local function learning(left, right, d)
    section(left, "MEMORY", d.experiences and d.experiences .. " EXPERIENCES")
    row(left, "ACCEPTED FORECASTS", d.accepted)
    for _, key in ipairs(cinematic.memories) do
        local name, seconds = cinematic.recent(d[key])
        if name then event(left, name, num(seconds, "%.1f S")) end
    end
    section(left, "LAST IMPULSE", d.age and d.age .. " S AGO")
    row(left, "STIMULUS", d.cue)
    row(left, "INPUT / GAIN", pair(d.input, d.gain))
    row(left, "WEIGHT / SENSITIVITY", pair(d.weight, d.sensitivity))
    row(left, "PRE / POST AROUSAL", pair(d.recovered, d.result))
    row(left, "CEILING HITS / WINDOW", pair(d.hits, d.window))
    row(left, "SATURATED", d.saturated)
    section(left, "LEARNED INFLUENCE")
    row(left, "BIAS / STRAIN", pair(d.bias, d.strain))
    row(left, "STILLNESS", d.stationary)
    row(left, "PAUSE / SOCIAL PRIOR", pair(d.pausePrior, d.socialPrior))
    section(
        left,
        "CURRENT EXPECTATION",
        d.origin and d.origin ~= "0" and ref(d.origin) or "UNLINKED"
    )
    row(left, d.expectation or "NO ESTIMATE", "")
    row(left, "PROBABILITY", d.probability)
    row(left, "UNCERTAINTY", d.spread)
    row(left, "EVIDENCE", d.support)
    local _, outcome, before, after, since = cinematic.learning(d, true)
    section(right, "LAST UPDATE", since and num(since, "%.1f S AGO"))
    if outcome then
        row(right, d.last, "")
        row(right, "FORECAST / OBSERVATION", pair(ref(d.forecast), ref(d.observation)))
        row(right, "WITNESSED / ELIGIBLE", pair(d.witnessed, d.wasEligible))
        event(right, "OUTCOME", outcome)
        row(right, "PROBABILITY", num(before) .. " > " .. num(after))
        row(right, "UNCERTAINTY", text(d.spreadBefore) .. " > " .. text(d.spreadAfter))
    else
        row(right, "VERIFIED OUTCOME", "NONE")
    end
    local count = math.tointeger(tonumber(d.pendingCount))
    if count and count < 0 then count = nil end
    section(right, "PENDING FORECASTS", count)
    for i = 1, count or 0 do
        local issued, p, spread, deadline, target = (d["pending" .. i] or ""):match(
            "^(%d+) (%S+) (%S+) (%S+) (.+)$"
        )
        if not issued then break end
        local expires, uncertainty = tonumber(deadline), tonumber(spread)
        local remaining = helpers.finite(expires)
            and helpers.finite(life.gameSeconds)
            and expires - life.gameSeconds
        issued = tonumber(issued)
        if
            remaining
            and remaining >= 0
            and issued > 0
            and issued <= life.sequence
            and cinematic.unit(p)
            and helpers.finite(uncertainty)
            and uncertainty >= 0
        then
            if #right % capacity == capacity - 1 then
                row(right, "MORE FORECASTS", "CTRL + PGDN")
            end
            if #right % capacity == 0 then section(right, "PENDING FORECASTS", "CONTINUED") end
            row(right, target, "")
            row(
                right,
                ref(issued) .. " / " .. num(remaining, "%.1f S"),
                "P " .. p .. " / UNC. " .. spread
            )
        end
    end
end

local function signed(value)
    return num(value, "%+.4g%%")
end

local responseFields = {
    "TurnDegreesPerSecond",
    "FocusTurnSpeed",
    "RequiredTimeTrackingTarget",
    "LastKnownTrackingTime",
    "HFShotConeScale",
    "CoverLandmarkEvaluationCooldown",
    "CallForHelpCoolDownDuration",
}

local function interventions(left, right, entry, d, s)
    local n = entry.npc
    section(left, "RESPONSE GATES", eligibility(entry))
    row(left, "MODE", channel.mode())
    row(left, "SOURCE FRAME", ref(s.frameSeq))
    row(left, "REQUIRED FRAME", ref(n.requiredSeq))
    row(left, "PENDING DECISION", ref(n.pendingDecision))
    row(left, "HISTORY CHANGED", n.fresh)
    row(left, "INFLUENCED / LASTING", pair(n.influenced == true, n.lasting == true))
    row(left, "CLEAN BASELINE", elapsed(n.cleanSince))
    row(left, "PROBE", n.probe and ref(n.probe.seq) or "NONE")
    section(left, "PROPOSED RESPONSE", ref(s.decision))
    if n.role ~= "swat" then
        row(left, "FACE", helpers.faces[s.face])
        row(left, "BLEND / SECONDS", pair(num(s.blend), num(s.duration)))
        row(left, "PAUSE IN MS", s.pause)
        row(left, "WILLINGNESS", num(s.willingness))
        row(left, "RECOVERY FACTOR", num(s.factor))
        row(left, "HELP COOLDOWN", signed(s.help))
        if n.role == "civilian" then
            row(left, "ORIENTATION", signed(s.orient))
            row(left, "COWER DURATION", signed(s.cower))
        end
    else
        local duties = s.duties or {}
        row(left, "PACE REDUCTION", s.pace and signed(-s.pace))
        row(left, "RESTRAIN SCORE", duties.restrain)
        row(left, "REPORT SCORE", duties.report)
        row(left, "COLLECT SCORE", duties.collect)
    end
    if n.role ~= "civilian" then
        row(left, "TURN SPEED", signed(s.turn))
        row(left, "SETTLE TIME", signed(s.settle))
        row(left, "TRACKING", signed(s.tracking))
        if n.role == "suspect" then
            row(left, "COMBAT TIMING", s.frameSeq and (s.combatTiming == true and "YES" or "NO"))
            row(left, "AIM CONE", signed(s.cone))
        end
    end
    row(left, "RETIRED FIELDS", action(names(n.retired)))
    row(left, "PACE / COWER RETIRED", pair(n.paceRetired == true, n.cowerRetired == true))

    results(right, n, d)
    section(right, "TRACKED CHANGES", "BASE > PLAN / READ")
    local function change(field, c)
        if not c then return end
        local ok, current, owned = pcall(cinematic.readback, entry, field, c)
        if not ok then current = nil end
        local expected = c.value
        local state = c.shadow and "SHADOW"
            or not owned and "UNVERIFIED"
            or current ~= expected and "MISMATCH"
            or c.persisted and "HELD"
            or "MATCH"
        event(
            right,
            action(field),
            num(c.base, "%.5g") .. " > " .. num(expected, "%.5g") .. " / " .. num(current, "%.5g")
        )
        row(
            right,
            ref(c.seq or c.proposal) .. " / " .. state,
            c.samples and c.samples .. " SAMPLES" or num(c.held, "%.2f S")
        )
    end
    local changes, cower, limit = edits.responses[n], edits.cowers[n], edits.limits[n]
    if changes then
        for _, field in ipairs(responseFields) do
            change(field, changes[field])
        end
    end
    if cower then change(cower.field, cower) end
    if limit then change(limit.field, limit) end
    if not (changes and next(changes) or limit or cower) then
        row(right, "ACTIVE FIELDS", "NONE")
    end
    if n.pose then
        local pose = n.pose
        section(right, "EXPRESSION", ref(pose.proposal))
        row(right, helpers.faces[pose.face], pair(num(pose.held), num(pose.requested)) .. " S")
        row(right, "BLEND / PEAK", pair(num(pose.blend), num(pose.peak)))
        row(right, "OVERRIDE / TARGET", pair(num(pose.override), num(pose.target)))
    end
    if n.role ~= "swat" then
        section(right, "ADJUSTMENTS", "SPENT / BUDGET")
        row(right, "STRESS RECOVERY", pair(num(n.spent or 0), num(tuning.stressBudget)))
        row(right, "MORALE", pair(num(n.moraleSpent or 0), num(tuning.moraleBudget)))
        row(right, "RECOVERY USES", n.recoveries or 0)
        row(right, "QUIET TIME", num(n.quiet, "%.1f S"))
        local function delay(untilTime)
            if untilTime and life.gameSeconds then
                return num(math.max(0, untilTime - life.gameSeconds), "%.1f S")
            end
        end
        row(right, "STRESS COOLDOWN", delay(n.nextRecovery))
        row(right, "MORALE COOLDOWN", delay(n.nextMorale))
        row(right, "FACE COOLDOWN", delay(n.nextFace))
    end
end

local function native(left, right, entry, d)
    local n = entry.npc
    local body = n.condition or {}
    section(left, "CHARACTER", eligibility(entry))
    row(left, "ARCHETYPE", n.assetName or n.assetLabel)
    row(left, "SOURCE", n.assetSource)
    if n.role == "swat" then row(left, "OFFICER TYPE", n.officerKind) end
    row(left, "NATIVE STAGE", entry.stage)
    row(left, "COMBAT STATE", entry.combatState)
    row(left, "ACTIVITY", helpers.attempt(morale.activity, entry))
    row(left, "TASK", n.task)
    row(left, "PRIOR ACTIVITY", n.lastActivity)
    row(left, "CONDITION", body.state)
    row(left, "HEALTH / MAX", pair(body.health, body.maximum))
    row(left, "INJURED", body.injured)
    row(left, "DOWN / UPRIGHT", pair(body.down, body.upright))
    row(left, "STRESS", num(entry.stress))
    section(left, "PERCEPTION", n.perception)
    row(left, "IN SIGHT", n.inSight)
    row(left, "FRIENDLY CONTACT", n.friendly)
    row(left, "SIGHT ERROR", n.sightError)
    if n.role ~= "swat" then
        row(left, "SURRENDERED", helpers.attempt(function() return entry.pawn:IsSurrendered() end))
        row(left, "HESITATING", n.hesitating)
        row(left, "EXPRESSION", n.expression)
        row(left, "SIGNAL EPISODE", n.episode)
        row(left, "COWER ACTIONS", n.cowerCount)
        row(left, "ACTION READ ERROR", n.noActions)
        row(left, "MORALE OVERRIDE", n.moraleOverride)
        row(left, "MORALE BLOCKED", n.moraleBlocked == true)
        section(right, "MORALE", entry.moraleStatus)
        row(right, "VALUE", num(entry.morale))
        row(right, "SOURCE", entry.moraleReason or entry.source)
        row(right, "DAMAGE / GAIN HISTORY", pair(entry.damageRead, entry.gainRead))
        row(right, "PENDING CHECK", ref(n.moraleCheck))
    end
    if n.role == "suspect" then
        local sample = n.combatSample
        local age = sample and elapsed(sample.time)
        section(right, "COMBAT SAMPLE", age and age .. " AGO" or "UNAVAILABLE")
        row(right, "CONE STATUS", n.coneReason)
        if
            not age
            or life.gameSeconds - sample.time > 3
            or n.protected
            or (entry.stage ~= "alert" and entry.stage ~= "combat")
        then
            return
        end
        local function both(a, b) return pair(num(a), num(b)) end
        row(right, "EQUIPPED", sample.weapon)
        row(right, "AIM FREE / VISIBLE", pair(sample.freeToAim, sample.visible))
        row(right, "CONE SCALE", num(sample.coneScale))
        row(right, "TURN / FOCUS", both(sample.TurnDegreesPerSecond, sample.FocusTurnSpeed))
        row(
            right,
            "TRACK / LAST KNOWN",
            both(sample.RequiredTimeTrackingTarget, sample.LastKnownTrackingTime)
        )
        row(right, "TIME TRACKING", num(sample.trackingSeconds))
        row(right, "AIM INTERPOLATION", num(sample.aimInterpolation))
        row(right, "SUPPRESSION", num(sample.suppression))
        row(right, "SHOT TIMER", num(sample.shotTimer))
        row(right, "SPREAD PITCH / YAW", both(sample.spreadPitch, sample.spreadYaw))
        row(right, "FIRST SHOT SPREAD", num(sample.firstShotSpread))
        row(right, "VELOCITY MULTIPLIER", num(sample.velocitySpreadMultiplier))
        row(right, "SPEED / TARGET", both(sample.speed, sample.targetSpeed))
        row(right, "RANGE IN METERS", num(sample.rangeM))
        row(right, "AIM ERROR IN DEGREES", num(sample.aimErrorDeg))
        row(
            right,
            "RAY SOURCE",
            sample.baseRay and "BASELINE" or sample.shotConeSeq and ref(sample.shotConeSeq)
        )
    else
        results(right, n, d)
    end
end

local function point(v)
    if v and helpers.finite(v.X) and helpers.finite(v.Y) and helpers.finite(v.Z) then
        return string.format("%.0f / %.0f / %.0f", v.X, v.Y, v.Z)
    end
end

local function officer(right, entry)
    local n = entry.npc
    local duty = n.duty or {}
    local ok, team, activity, source, route, control = pcall(cinematic.officer, entry)
    section(right, "ASSIGNMENT", ok and team or nil)
    row(right, "CONTROL", control)
    row(right, "SOURCE", source)
    row(right, "ACTIVITY", activity and activity[2] or n.task)
    row(right, "PREVIOUS", n.lastActivity)
    row(right, "MOVEMENT", n.work)
    row(right, "PURPOSE", n.movementPurpose)
    row(right, "DUTY / SPECIALTY", pair(duty.state, duty.specialty))
    row(right, "LOAD", num(duty.load))
    row(right, "VERIFIED / INTERRUPTED", pair(duty.completed, duty.interrupted))
    local ledger = orders.coordinator and orders.coordinator.tasks
    local last
    for _, task in pairs(ledger and ledger.entries or {}) do
        if
            task.lastOwner == n.id
            and task.previous
            and (not last or task.previous > last.previous)
        then
            last = task
        end
    end
    if last then
        row(right, "PRIOR ASSIGNMENT", pair(last.kind, last.state))
        row(right, "REASON", last.reason)
        if last.state == "deferred" and last.ready then
            row(right, "RETRY IN", num(math.max(0, last.ready - life.gameSeconds), "%.1f S"))
        end
    end
    local trip
    for _, t in pairs(orders.trips) do
        if t.id == n.id and t.session == life.session and helpers.same(t.pawn, entry.pawn) then
            trip = t
        end
    end
    local t = n.recovery or trip or n.watch or {}
    section(right, "NAVIGATION", route)
    row(right, "PHASE", t.phase)
    row(right, "RECOVERY ACCEPTED", n.recovery and n.recovery.accepted)
    row(right, "ORDER / EPISODE", pair(t.order, t.episode))
    row(right, "ORIGIN", point(t.origin))
    row(right, "DESTINATION", point(t.destination))
    row(right, "WAYPOINT", point(t.goal))
    row(right, "SEGMENT", point(t.segment))
    row(right, "DISTANCE TO PLAYER", num(t.playerDistance, "%.0f CM"))
    row(
        right,
        "DISPLACEMENT / GAIN",
        pair(num(t.displacement, "%.0f"), num(t.gain, "%.0f")) .. " CM"
    )
    row(right, "SEGMENT GAIN", num(t.segmentGain, "%.0f CM"))
    row(right, "STALL DURATION", elapsed(t.stall))
end

local function squad(left, right, entry)
    local job = life.enabled and orders.sweep or nil
    local task = job and job.task
    section(left, "COMMANDS", Crew.role(life.settings, 1) .. " / " .. Crew.role(life.settings, 2))
    row(left, "COMMAND HOOKS", orders.orderHooks)
    row(left, "MENU OPEN", teams[orders.menuOpen] or "NO")
    row(left, "LAST COMMAND", elapsed(orders.lastCommand))
    row(left, "ACTIVE TEAM", teams[orders.commandTeam])
    row(left, "QUEUED", orders.commandCount)
    for side = 1, 2 do
        local intent = orders.intents[side]
        row(left, teams[side] .. " ORDER", intent and (intent.name or intent.command))
    end
    section(left, "ASSISTANCE", job and (job.automatic and "AUTO" or "REQUESTED") or "IDLE")
    if job then
        row(left, "TEAM / PHASE", pair(teams[job.team], job.phase))
        row(left, "ORDERS / COMPLETED", pair(job.orders, job.completed))
        row(left, "CANCELLED", job.cancel == true)
        row(left, "RECOVERY", job.recovery)
        row(left, "UNSUPPORTED", names(job.unsupported))
    end
    if task then
        section(left, "CURRENT TASK", task.kind)
        row(left, "TARGET / ORDER", pair(ref(task.id), ref(task.order)))
        row(left, "STATUS", task.state)
        row(left, "REASON", task.reason)
        row(left, "PREFERRED", ref(job.preferred))
        event(left, "OWNER", entry and task.owner == entry.npc.id and "SELF" or ref(task.owner))
        row(left, "TRIES / BLOCKS", pair(task.tries, task.failures))
        row(left, "DISTANCE", num(job.distance, "%.0f CM"))
        row(left, "LEARNING CHANGED PICK", job.learningChanged)
    end
    if entry and entry.npc.role == "swat" then
        officer(right, entry)
    else
        right.role, right.id, right.title = "SWAT", "", "OFFICERS"
        right.description = "Aim at an officer for duty and route details."
        if not life.enabled or not display.census then return end
        local ids = {}
        for id, e in pairs(life.previous) do
            if e.npc.role == "swat" then ids[#ids + 1] = id end
        end
        table.sort(ids)
        section(right, "ROSTER", #ids .. (#ids == 1 and " OFFICER" or " OFFICERS"))
        for _, id in ipairs(ids) do
            local e = life.previous[id]
            local n = e.npc
            row(right, ref(id) .. " " .. text(n.officerKind), n.task or n.work or e.stage)
        end
    end
end

local function coverage(left, right, frame)
    local c = orders.coverage or {}
    section(left, "SPATIAL SURVEY", elapsed(orders.coverageAt) or "NO SAMPLE")
    row(left, "REGIONS", c.regions)
    row(left, "PARTIAL / EXPLORED", pair(c.partial, c.explored))
    row(left, "GAPS", c.gaps)
    row(left, "VISITED", c.visited)
    row(left, "FRONTIERS", c.frontiers)
    row(left, "BLOCKED", c.blocked)
    row(left, "CONNECTIONS", c.connections)
    row(left, "UNROOFED", c.unroofed)
    row(left, "MEASURED", c.measured)
    row(left, "CONNECTORS", c.connectors)
    row(left, "SLOPE DIRECTIONS", c.slopeDirections)
    row(left, "EXTERIOR / UNCERTAIN", pair(c.exterior, c.uncertain))
    row(left, "TRANSITIONS", c.transitions)
    section(left, "INTERIOR SURVEY")
    row(left, "SURVEYED / BUILDINGS", pair(c.surveyedBuildings, c.buildings))
    row(left, "CONFLICT DIRECTIONS", c.conflictDirections)
    row(left, "DISAGREEMENTS", c.disagreements)
    row(left, "RECONCILED", c.reconciled)
    row(left, "REOPENED", c.reopened)
    row(left, "RETRY DUE", c.retryDue)
    row(left, "CAPACITY REACHED", c.capacityReached)
    row(left, "KNOWN INTERIOR COMPLETE", c.knownInteriorComplete)
    right.role, right.id, right.title = "SWAT", "", "PREFERENCES"
    right.description = "Learned choices and confirmed stack changes."
    local stacks = frame and frame.stacks or {}
    local priorities = frame and frame.assistance or {}
    for _, side in ipairs({ 1, 2, 5 }) do
        local team = teams[side]
        local choice, applied = stacks[team], orders.appliedStacks[side]
        section(right, team)
        row(right, "PREFERRED STACK", choice and choice.style)
        row(right, "SAMPLES", choice and choice.count)
        row(right, "PROBABILITY", choice and num(choice.probability))
        if side ~= 5 then
            local p = frame and frame.priorities and frame.priorities[team]
            row(right, "ASSISTANCE PRIORITY", priorities[team])
            row(right, "SAMPLES / PROBABILITY", p and pair(p.count, num(p.probability)))
        end
        row(right, "LAST APPLIED", applied and pair(applied.style, ref(applied.seq)))
    end
    local ledger = orders.coordinator and orders.coordinator.tasks
    section(right, "TASK LEDGER")
    row(right, "TRACKED / REMAINING", ledger and pair(ledger.size, ledger.remaining))
end

local function runtime(left, panel, d, synced, trace)
    local frame = channel.incoming
    section(left, "SESSION", life.session)
    row(left, "MODE", channel.mode())
    row(left, "BRIDGE", connection(panel, d, synced))
    row(left, "EVENT / FRAME", pair(life.sequence, frame and frame.seq))
    row(left, "FRAME AGE", frame and num(os.time() - frame.stamp, "%d S"))
    row(left, "OMITTED ACTORS", frame and (frame.omitted or 0))
    row(left, "SCAN / SIMULATION", panel.rate)
    row(
        left,
        "CAMERA",
        not life.enabled and "PAUSED" or not display.census and "NO SCAN" or trace or "READY"
    )
    row(left, "FIELD ERROR", display.issue)
    section(left, "RUNTIME TOTALS", d.trace)
    row(left, "SCANS / TICKS", pair(d.scans, d.ticks))
    row(left, "SUBMITTED / REJECTED", pair(d.submissions, d.rejected))
    row(left, "EVALUATIONS", d.evaluations)
    row(left, "DECISIONS", d.decisions)
    row(left, "FRAMES GENERATED", d.frames)
    row(left, "WRITES / FAILURES", pair(d.writes, d.writeFailures))
    row(left, "DROPPED RECORDS", d.dropped)
    row(left, "SCAN / HUD ERRORS", pair(d.scanErrors, d.hudErrors))
    section(left, "AVERAGE COST", "MS")
    row(left, "SUBMIT / GENERATE", pair(d.cost, d.frameCost))
    row(left, "TRACE / WRITE", pair(d.traceCost, d.writeCost))
    row(left, "SCAN / SQUAD", pair(num(metrics.pollMs), num(metrics.squadMs)))
    row(left, "HUD", d.hud)
end

local function events(card, d, count)
    if count < 1 or not d.event1 then return end
    section(card, "EVENT / ACTOR", "DETAIL")
    for i = 1, count do
        local seq, id, name, detail = (d["event" .. i] or ""):match("^(%d+) (%d+) (%S+)%s*(.*)$")
        if not seq then break end
        name = name:gsub("(%l)(%u)", "%1 %2")
        local title = seq .. "  " .. name .. (id ~= "0" and " " .. ref(id) or "")
        row(card, title, action(detail), i == 1 and "event" or "spec")
    end
end

local function update(panel, entry, frame, trace, diagnostics, version)
    local page = display.page or 1
    local left = {
        role = "HUMAN FACTOR",
        id = version,
        tag = string.format("%02d / %02d", page, #titles),
        title = titles[page],
        description = "Ctrl + PgUp / PgDn    Change view",
    }
    local right = {
        role = "TARGET",
        id = "",
        tag = text(channel.mode()),
        title = "NO TARGET",
        description = "Aim at a visible character within 30 meters.",
    }
    local n = page < 7 and entry and entry.npc or nil
    local d, s, actor
    if page ~= 7 then
        d, s, actor = diagnostics(n, frame)
        panel.rate = rates(panel, d)
    elseif not life.enabled then
        panel.start, panel.rates = nil, nil
    end
    if n then
        s, actor = s or {}, actor or {}
        local legacy = not HFDevelopmentFrame and frame and frame.diagnostic
        if legacy and legacy.id == n.id then actor.legacy = legacy.text end
        right.role, right.id = text(n.role), ref(n.id)
        right.title = text(entry.stage or "UNKNOWN")
        right.description = actor.profile
                and text(n.officerKind or n.assetName or n.assetLabel or n.role) .. "   /   " .. text(
                    actor.profile
                )
            or "Model diagnostics unavailable."
    end
    if page == 8 then
        runtime(left, panel, d, frame, trace)
        right.role, right.id, right.title = "MISSION", "", "EVENT LOG"
        right.description = "Latest events by sequence and character ID."
        events(right, d, 20)
    elseif page == 7 then
        coverage(left, right, frame)
    elseif page == 6 then
        squad(left, right, entry)
    elseif not entry then
        summary(panel, left, d, frame, trace)
        right.description = not life.enabled and "Observation paused. Press Ctrl + F8 to resume."
            or not display.census and "Waiting for a complete character scan."
            or trace and "Camera trace unavailable."
            or right.description
        section(right, "INSPECTOR VIEWS", "CTRL + PGUP / PGDN")
        for i, title in ipairs(titles) do
            row(right, string.format("%02d", i), title, i == page and "event" or "spec")
        end
        section(right, "CONTROLS")
        row(right, "TECHNICAL", "CTRL + F9")
        row(right, "CINEMATIC", "SHIFT + F9")
        row(right, "OBSERVATION", "CTRL + F8")
        row(right, "SNAPSHOT", "CTRL + F7")
        row(right, "ADAPTIVE / SHADOW", "CTRL + F5")
    elseif page == 1 then
        summary(panel, left, d, frame, trace)
        overview(right, entry, actor, s)
    elseif page == 2 then
        psychology(left, right, actor)
    elseif page == 3 then
        learning(left, right, actor)
    elseif page == 4 then
        interventions(left, right, entry, actor, s)
    elseif page == 5 then
        native(left, right, entry, actor)
    end
    if page == 1 then events(left, d, math.min(5, capacity - #left - 1)) end

    if panel.subject ~= n then
        panel.subject, panel.part = n, 1
    end
    panel.parts = math.ceil(math.max(#left, #right, 1) / capacity)
    panel.part = math.min(panel.part or 1, panel.parts)
    if panel.parts > 1 then
        left.description =
            string.format("Ctrl + PgUp / PgDn    Part %d of %d", panel.part, panel.parts)
        for _, card in ipairs({ left, right }) do
            if #card > capacity then card.offset = (panel.part - 1) * capacity end
        end
    end
    return left, right
end

return { update = update, capacity = capacity, pages = #titles }
