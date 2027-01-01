local Access = require("swat/access")
local Crew = require("swat/crew")
local Tasks = require("swat/tasks")

local Assistance = {}
Assistance.__index = Assistance

function Assistance.new(api)
    return setmetatable({ api = api, tasks = Tasks.new(api.emit), map = Access.new() }, Assistance)
end

function Assistance:start(job)
    self.job, job.map, job.unsupported = job, self.map, {}
    job.completed, job.nextSearch, job.phase, job.orders = 0, 0, "searching", 0
    self.api.emit(
        "adminStart",
        ",\"team\":" .. job.team .. ",\"persistent\":" .. tostring(job.persistent)
    )
    return job
end

local function finish(self, job, reason)
    local t = job.task
    if t then
        self.tasks:state(t, "cancelled", reason)
        Tasks.release(t)
        job.task, job.actor = nil, nil
    end
    self.api.emit(
        "adminEnd",
        ",\"reason\":\""
            .. reason
            .. "\",\"kind\":\""
            .. (t and t.kind or "search")
            .. "\",\"orderSeq\":"
            .. (t and t.previous or "null")
            .. ",\"remaining\":"
            .. self.tasks.remaining
    )
end

function Assistance:stop(reason)
    if not self.job then return end
    if self.job.wing then finish(self, self.job.wing, reason) end
    finish(self, self.job, reason)
    self.job = nil
end

local function assigned(job, side)
    if job.task then return job.task.side == side end
    if job.team ~= 5 then return job.team == side end
    return job.free and not job.free[3 - side]
end

function Assistance:interrupt(side)
    local job = self.job
    if not job then return end
    if side == 5 then return self:stop("player command") end
    if job.wing and assigned(job.wing, side) then
        finish(self, job.wing, "player command")
        job.wing = nil
    end
    if assigned(job, side) then
        finish(self, job, "player command")
        self.job = job.wing
    end
    if self.job then
        self.job.team, self.job.free = 3 - side, { [3 - side] = true }
    end
end

local function phase(api, job, name)
    if job.phase == name then return end
    job.phase = name
    api.emit("adminPhase", ",\"state\":\"" .. name .. "\"")
end

local function release(job, now)
    job.phase = job.task.state
    job.recovery = job.phase ~= "completed" and job.task.reason or nil --@debug
    job.distance = nil --@debug
    job.task, job.actor, job.released, job.follow = nil, nil, nil, nil
    job.nextSearch = now + 1
end

function Assistance:defer(job, reason, now, retry)
    if reason == "obstructed" and job.settings and job.settings.navigation == 0 then
        retry = false
    end
    self.tasks:interrupt(job.task, reason, now, retry)
    release(job, now)
end

local function unpaused(activity)
    return activity:IsActivityPaused() == false
end

local function distanceTo(pawn, actor)
    return pawn:GetDistanceTo(actor)
end

function Assistance:observeOwner(job, t, officer, now)
    local api = self.api
    local id, role = officer.id, officer.duty
    if not officer.selected or officer.side ~= t.side then t.external = true end
    if t.owner ~= id then
        if t.owner then t.handoff = true end
        if t.lastOwner and t.lastOwner ~= id or t.owner then
            api.emit(
                "adminReassigned",
                t.fields .. ",\"orderSeq\":" .. t.order .. ",\"officer\":" .. id
            )
        end
        t.owner, t.sample, t.since = id, nil, now
        role.load = role.load + 1
        api.emit(
            "adminOwner",
            t.fields
                .. ",\"orderSeq\":"
                .. t.order
                .. ",\"officer\":"
                .. id
                .. ",\"selectedTeam\":"
                .. tostring(not t.external)
        )
    end
    if job.released then t.handoff = true end
    job.released = nil
    t.activity, t.controller, t.pawn = officer.activity, officer.controller, officer.pawn
    local range = api.attempt(distanceTo, officer.pawn, job.actor)
    job.distance = range --@debug
    local status = api.attempt(Access.progress, t, officer, now, range) or "unobserved"
    t.engaged = status == "engaged"
    if
        status == "advancing"
        or status == "waiting"
        or status == "engaged" and job.phase ~= status
    then
        t.since = now
        if t.obstructed and status ~= "waiting" then
            api.emit(
                "adminProgressResumed",
                t.fields .. ",\"orderSeq\":" .. t.order .. ",\"officer\":" .. id
            )
            t.obstructed, t.blockedUntil, t.approach = nil, nil, nil
        end
    end
    if status ~= job.phase then
        api.emit(
            "adminProgress",
            t.fields
                .. ",\"orderSeq\":"
                .. t.order
                .. ",\"officer\":"
                .. id
                .. ",\"state\":\""
                .. status
                .. "\",\"distance\":"
                .. api.number(range)
        )
    end
    phase(api, job, status)
    -- Native tasks can finish during movement stalls
    if status == "obstructed" and not t.obstructed and not t.external then
        self.map:obstruction(t, officer.point and officer.point.cell, now)
        t.obstructed, t.blockedUntil = now, now + 20
        api.emit(
            "adminObstruction",
            t.fields
                .. ",\"orderSeq\":"
                .. t.order
                .. ",\"officer\":"
                .. id
                .. ",\"stationarySeconds\":"
                .. api.number(now - t.sample.since)
                .. ",\"distance\":"
                .. api.number(range)
        )
    end
    if
        status == "obstructed" and t.blockedUntil and now >= t.blockedUntil
        or now - t.since >= 120
        or now - t.assigned - (t.suspended or 0) >= 180
    then
        self:defer(job, t.obstructed and "obstructed" or "progress unknown", now, not t.external)
    else
        self.tasks:state(t, "active", status)
    end
end

function Assistance:observe(job, team, reserved, now, address)
    local t, actor, api = job.task, job.actor, self.api
    if not api.attempt(api.inWorld, actor, address) or api.attempt(api.key, actor) ~= t.key then
        return self:defer(job, "invalid destination", now, not t.external)
    end
    local officer = reserved[actor:GetAddress()]
    local owner = type(officer) == "table" and officer.kind == t.kind and officer or nil
    if
        owner
        and owner.id == t.owner
        and t.activity
        and (
            not api.same(t.activity, owner.activity)
            or not api.same(t.controller, owner.controller)
            or not api.same(t.pawn, owner.pawn)
        )
    then
        t.sample, t.handoff = nil, true
    end
    local done = api.attempt(Tasks.done, api, t.kind, actor)
    if done == true then
        local observed = owner
            and not owner.disabled
            and owner.id == t.owner
            and owner.side == t.side
            and owner.selected
            and t.sample
            and not job.released
            and api.attempt(unpaused, owner.activity)
            and not t.external
            and not t.handoff
            and owner
        if observed then
            if observed.point and t.cell then self.map:served(observed.point.cell, t.cell, now) end
            local duty = observed.duty
            duty.completed = duty.completed + 1
        end
        self.tasks:complete(t, now, observed and observed.id)
        job.completed = job.completed + 1
        if api.status then api.status(t.kind .. " completion confirmed", true) end
        release(job, now)
        api.notify("Local task verified / " .. t.kind) --@debug
    elseif done ~= false then
        self:defer(job, "outcome unavailable", now, not t.external)
    elseif owner then
        self:observeOwner(job, t, owner, now)
    elseif t.owner and team[t.owner] and team[t.owner].disabled then
        local duty = team[t.owner].duty --@debug
        duty.interrupted = duty.interrupted + 1 --@debug
        self:defer(job, "officer unavailable", now, not t.external)
    elseif officer then
        if t.owner then t.handoff = true end
        job.released = nil
        phase(api, job, "reserved")
        if now - t.assigned - (t.suspended or 0) > 120 then
            self:defer(job, "reservation unresolved", now, not t.external)
        end
    elseif not t.owner then
        if now - t.assigned - (t.suspended or 0) >= 9 then
            self:defer(job, "unacknowledged", now, job.automatic)
        end
    else
        if not job.released then
            job.released = now
            api.emit(
                "adminReleased",
                t.fields .. ",\"orderSeq\":" .. t.order .. ",\"officer\":" .. t.owner
            )
        end
        phase(api, job, "checking outcome")
        if now - job.released < 3 then return end
        local old = team[t.owner]
        if old then old.duty.interrupted = old.duty.interrupted + 1 end --@debug
        local reason = job.follow and job.follow.sent and "regrouping"
            or old and not old.disabled and (t.obstructed and "obstructed" or "activity released")
            or "officer unavailable"
        if not old or old.state ~= "available" or old.kind then t.engaged = false end
        self:defer(job, reason, now, not t.external)
    end
end

function Assistance:options(job, team, reserved, people, address, player, now, observeOnly)
    local api, tasks, choices, observed = self.api, self.tasks, {}, {}
    local other = self.job
    if other == job then other = job.wing end
    local assigned = other and other.task
    local surveyed, playerPoint = false, nil
    for _, o in pairs(team) do
        if not o.disabled and (o.state == "available" or o.activity) then
            local visible = api.attempt(api.sight, o.controller, o.npc)
            if visible then
                surveyed = true
            else
                o.state = "unavailable"
            end
            for _, actor in ipairs(visible or {}) do
                if
                    not api.attempt(api.inWorld, actor, address)
                    or actor:HasAnyFlags(api.templates)
                    or api.same(actor, player)
                then
                    goto continue
                end
                local addr = actor:GetAddress()
                local record = observed[addr]
                if
                    not record
                    and actor:IsA("/Script/ReadyOrNot.SuspectCharacter")
                    and api.attempt(api.threat, actor, o.pawn) ~= false
                then
                    return {}, true, "active enemy contact"
                end
                if record and (observeOnly or not record.task) then goto continue end
                local range = api.attempt(distanceTo, o.pawn, actor)
                local limit = job.automatic and job.guard == o.side and Crew.near or Crew.localRange
                if not (range and range > 0 and range <= limit) then goto continue end
                if not record then
                    record = tasks:observe(api, actor, people[addr], reserved[addr], now)
                    observed[addr] = record
                end
                if observeOnly then goto continue end
                local t = record.task
                if
                    not t
                    or job.automatic and not Crew.permits(
                        job.settings,
                        o.side,
                        t.kind,
                        player,
                        actor,
                        job.guard
                    )
                    or job.unsupported[t.kind]
                    or t.kind == "report" and not job.reportsAvailable
                    or t.reserved
                    or assigned and assigned.cell and assigned.cell == t.cell and t.kind ~= "restrain"
                    or o.state ~= "available"
                    or o.kind
                    or not Tasks.ready(t, o, now)
                then
                    goto continue
                end

                if #choices == 0 then playerPoint = Access.position(player) end
                local cost = range + (o.npc.condition and o.npc.condition.injured and 180 or 0)
                if o.side == job.guard then cost = cost + Crew.near end
                --@reference
                local cell = o.point and o.point.cell
                local route = self.map:estimate(cell, t.cell, now)
                if cell and t.approach == cell and t.failures > 0 then route = route - 125 end
                cost = Crew.cost(o, t, cost, team)
                    - route
                    + Access.crossing(o.point, record.point, playerPoint)
                --@end
                choices[#choices + 1] = {
                    task = t,
                    officer = o,
                    actor = actor,
                    subject = people[addr],
                    range = range,
                    limit = limit,
                    cost = cost,
                    --[[@native
                    point = record.point, team = team, player = playerPoint,
                    --]]
                }
                ::continue::
            end
        end
    end
    return choices, surveyed
end

local methods = {
    collect = "GiveCollectEvidenceCommand",
    report = "GiveReportTargetCommand",
    restrain = "GiveRestrainCommand",
}

function Assistance:choice(job, seen, address, player, now, target, kind)
    local team, reserved, hold, people = Crew.scan(self.api, job, seen, address, now)
    if hold then return end
    local options = self:options(job, team, reserved, people, address, player, now)
    local chosen, other
    for _, pair in ipairs(options) do
        local t = pair.task
        if job.manager[methods[t.kind]] then
            if t.kind == kind and self.api.same(pair.actor, target) then chosen = pair end
            if (kind == "collect") ~= (t.kind == "collect") then other = pair end
        end
    end
    if not chosen or not other then return end
    for _, pair in ipairs({ chosen, other }) do
        local length = Access.route(pair.officer, pair.actor, pair.task.cell, now)
        if type(length) ~= "number" or length > Crew.localRange then return end
    end
    return kind == "collect" and "evidence" or "people"
end

local function ownsJob(self, job)
    return self.job and (self.job == job or self.job.wing == job)
end

function Assistance:dispatch(job, pair, now, address, learned, frame)
    local api, actor, t, o = self.api, pair.actor, pair.task, pair.officer
    if
        not api.attempt(api.inWorld, actor, address)
        or api.attempt(api.key, actor) ~= t.key
        or api.attempt(Tasks.available, api, actor) ~= t.kind
        or api.attempt(Tasks.done, api, t.kind, actor) ~= false
    then
        t.ready = now + 4
        self.tasks:delay(t, "target changed")
        return
    end
    local visible = api.attempt(api.sight, o.controller, o.npc)
    local seen = false
    for _, candidate in ipairs(visible or {}) do
        if api.same(candidate, actor) then
            seen = true
            break
        end
    end
    if not seen or o.disabled or o.kind or t.reserved or not Tasks.ready(t, o, now) then
        Tasks.pause(pair, now)
        self.tasks:delay(t, "selection changed")
        return
    end
    local side = o.side
    if
        (side ~= 1 and side ~= 2)
        or (side ~= job.team and job.team ~= 5)
        or job.free and not job.free[side]
        or not api.possesses(o.controller, o.pawn)
        or o.controller:GetTeam() ~= side
        or o.controller:GetActivityQueueCount() ~= 0
        or api.combat(o.controller, o.pawn) ~= false
        or job.manager:CanGiveActivityToSWAT(o.pawn, side) ~= true
    then
        Tasks.pause(pair, now)
        self.tasks:delay(t, "officer unavailable")
        return
    end
    local ready, reason = api.ready(job, address, side)
    if not ready then return reason or "player command" end
    local method = methods[t.kind]
    if not api.attempt(function() return job.manager[method] end) then
        job.unsupported[t.kind] = true
        t.ready = now + 4
        if api.status then api.status(t.kind .. " command unavailable", true) end
        api.emit("adminCapabilityUnavailable", t.fields)
        self.tasks:delay(t, "command unavailable")
        return
    end
    if not ownsJob(self, job) then return "cancelled" end
    job.recovery = t.previous and "retry" or nil --@debug
    if t.previous then api.emit("adminResumed", t.fields .. ",\"orderSeq\":" .. t.previous) end
    -- Native requests target a fireteam. Only an untried side can exceed the retry limit
    if t.tries == 0 and job.automatic then
        t.alternate = 3 - side
    elseif side == t.alternate then
        t.alternate = nil
    end
    t.external, t.handoff = nil, nil
    t.tries, t.assigned, t.since = t.tries + 1, now, now
    t.suspended, t.dispatched, t.side = nil, nil, side
    job.actor, job.task = actor, t
    if o.support and t.kind == "collect" then job.follow = {} end
    job.learningChanged, job.preferred = learned, o.id --@debug
    self.tasks:state(t, "assigned", "awaiting owner")
    t.order = api.emit(
        "adminOrder",
        t.fields
            .. ",\"team\":"
            .. side
            .. ",\"preferredOfficer\":"
            .. o.id
            .. ",\"destination\":\""
            .. (t.cell or "")
            .. "\",\"pathLength\":"
            .. (pair.pathLength or "null")
            .. ",\"discoverySeconds\":"
            .. (now - t.created)
            .. ",\"automatic\":"
            .. tostring(job.automatic == true)
            .. ",\"opportunitySeconds\":"
            .. (job.opportunity and now - job.opportunity or "null")
            .. ",\"commandAge\":"
            .. (job.command and now - job.command or "null")
            .. ",\"doneBefore\":false,\"retry\":"
            .. tostring(t.previous ~= nil)
            .. ",\"previousOrder\":"
            .. (t.previous or "null")
            .. ",\"dependency\":"
            .. (t.dependency or "null")
            .. ",\"learnedChoice\":"
            .. tostring(learned == true)
            .. ",\"predictionSeq\":"
            .. frame.seq
    )
    phase(api, job, "awaiting owner")
    if not api.ready(job, address, side) or not ownsJob(self, job) then return "cancelled" end
    local order = t.order
    job.orders = job.orders + 1
    local ok, result = pcall(function()
        local manager = job.manager
        if t.kind == "restrain" then
            return manager[method](manager, actor, side, actor:K2_GetActorLocation())
        end
        return manager[method](manager, actor, side)
    end)
    ok = ok and result ~= false
    if ok and job.automatic and api.dispatched and ownsJob(self, job) then api.dispatched(side) end
    if pair.subject and t.kind == "restrain" then api.influence(pair.subject, order, ok) end
    if not ownsJob(self, job) then return end
    api.emit(
        ok and "adminDispatched" or "adminDispatchFailed",
        t.fields .. ",\"orderSeq\":" .. t.order
    )
    t.dispatched = ok
    if not ok then
        if api.status then api.status(t.kind .. " activity rejected", true) end
        self:defer(job, "dispatch failed", now, true)
    elseif api.status then
        api.status(nil)
    end
end

local function checkSeparation(api, job, officer, player, now)
    local follow = job.follow
    if follow.attempted then return end
    local range = officer and api.attempt(distanceTo, player, officer.pawn)
    if not range or not (range > Crew.localRange and range < math.huge) then
        follow.since = nil
        return
    end
    if
        not follow.since
        or now - follow.last > Crew.settle
        or range < follow.farthest - Access.progressDistance
    then
        follow.since, follow.farthest = now, range
    else
        follow.farthest = math.max(follow.farthest, range)
    end
    follow.last = now
    if now - follow.since < Crew.separation or now < (follow.retry or 0) then return end
    follow.retry = now + 4
    api.attempt(api.recall, job, officer, player, now)
    if follow.attempted and job.task then job.task.intervened = true end
end

function Assistance:advance(job, seen, address, now, player, frame)
    local api = self.api
    if job.cancel then return "player command" end
    if not player or not now or not api.active(job, frame) then return "unavailable" end
    if job.last and now < job.last then return "clock reset" end
    job.last = now
    local valid, reason = api.ready(job, address, job.task and job.task.side)
    if not valid then
        if reason == "waiting" then
            job.suspended = job.suspended or now
            phase(api, job, reason)
            return
        end
        return reason or "player command"
    end
    if job.suspended then
        local delay = now - job.suspended
        if job.started then job.started = job.started + delay end
        if job.task then
            job.task.since = job.task.since + delay
            if job.task.owner then job.task.handoff = true end
            job.task.sample, job.released = nil, nil
            job.task.suspended = (job.task.suspended or 0) + delay
        end
        job.suspended = nil
    end
    job.started = job.started or now
    if now < job.started or (not job.task and not job.persistent and now - job.started > 45) then
        return "timeout"
    end
    if not job.task and now < job.nextSearch then return end
    local team, reserved, hold, people = Crew.scan(api, job, seen, address, now)
    if not next(team) then return "team unavailable" end
    if job.task then self:observe(job, team, reserved, now, address) end
    local t = job.task
    if t and job.follow and t.dispatched and not t.external and not t.handoff then
        local observed = hold ~= "occupied" and t.sample and t.sample.at == now and not job.released
        checkSeparation(api, job, observed and team[t.owner], player, now)
        if job.task ~= t then return "cancelled" end
    end
    if job.automatic and job.completed > 0 then return "verified" end
    if not job.persistent and job.completed >= 3 then return "request complete" end
    if
        not job.task
        and (job.orders >= (job.persistent and 12 or 5) or now - job.started >= 600)
    then
        return "request limit"
    end
    if now < job.nextSearch then return end
    job.nextSearch = now + 1.5
    self.map:prune(now)
    if hold == "occupied" then
        if not job.task then phase(api, job, "suspended") end
        return
    end
    local options, surveyed, danger =
        self:options(job, team, reserved, people, address, player, now, job.task or hold)
    if surveyed then self.tasks:expire(now) end
    if job.task then return end
    if danger or hold then
        phase(api, job, danger or hold)
        return
    end
    local name = api.teams[job.team]
    if job.team == 5 and job.free and not (job.free[1] and job.free[2]) then
        name = api.teams[job.free[1] and 1 or 2]
    end
    local preference = frame.assistance and frame.assistance[name]
    local pair, both, learned = self.tasks:select(job, options, preference, now)
    local moved = not pair
        and surveyed
        and job.automatic
        and api.approach
        and api.approach(job, team, player, now)
    job.detour = nil
    if pair then
        if both and job.priority and not job.automatic and not job.feedback then
            api.emit(
                "adminChoice",
                ",\"explicit\":true,\"bothVisible\":true,\"team\":\""
                    .. name
                    .. "\",\"choice\":\""
                    .. job.priority
                    .. "\""
            )
            job.feedback = true
        end
        job.idle = nil
        return self:dispatch(job, pair, now, address, learned, frame)
    end
    if moved then return "local move" end
    if api.status then
        api.status(
            not surveyed and "sight unavailable"
                or #options > 0 and "navigation unavailable"
                or "no eligible tasks"
        )
    end
    if self.tasks.remaining == 0 then job.recovery = nil end --@debug
    job.idle = job.idle or now
    local exhausted = not job.persistent and now - job.idle >= 4
    local available = false
    for _, t in pairs(self.tasks.entries) do
        if exhausted and t.state == "deferred" and t.previous and t.ready > now then
            exhausted = false
        end
        if not t.closed and not job.unsupported[t.kind] and t.state ~= "unavailable" then
            available = true
        end
        if available and not exhausted then break end
    end
    phase(api, job, available and "waiting for access" or "local work exhausted")
    if exhausted then return "nothing eligible in sight" end
end

function Assistance:step(seen, address, now, player, frame)
    local job = self.job
    if not job then return end
    local wing = job.wing
    if wing then
        wing.cancel = job.cancel
        local reason = self:advance(wing, seen, address, now, player, frame)
        if self.job ~= job then return end
        if reason and job.wing == wing then
            finish(self, wing, reason)
            job.wing = nil
        end
    end
    local reason = self:advance(job, seen, address, now, player, frame)
    if self.job ~= job then return end
    if reason then
        if not job.wing then return reason end
        if
            reason == "verified"
            or reason == "local move"
            or reason == "player command"
            or reason == "timeout"
            or reason == "request limit"
            or reason == "team unavailable"
            or reason == "nothing eligible in sight"
        then
            finish(self, job, reason)
            self.job = job.wing
            return
        end
        return reason
    end
    -- The order reserves its target before the game selects an officer
    if
        job.automatic
        and job.team == 5
        and job.task
        and job.task.dispatched
        and not job.task.external
        and not job.wing
        and now >= (job.nextSplit or 0)
    then
        local side = job.task.side
        local other = 3 - side
        if not job.free[other] then return end
        job.free, job.split, job.nextSplit = { [side] = true }, side, now + 8
        job.wing = {
            team = 5,
            manager = job.manager,
            session = job.session,
            automatic = true,
            settings = job.settings,
            guard = job.guard,
            split = other,
            free = { [other] = true },
            opportunity = job.opportunity,
            command = job.command,
            map = self.map,
            unsupported = job.unsupported,
            orders = 0,
            completed = 0,
            nextSearch = now,
            persistent = false,
        }
    end
end

return Assistance
