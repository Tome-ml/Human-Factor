local Access = require("swat/access")
local Crew = {}

local function read(pawn, method)
    return pawn[method](pawn)
end

local function sample(pawn, method)
    local ok, result = pcall(read, pawn, method)
    if ok then return result end
end

function Crew.observe(entry, now, snapshot, sources, emit)
    local npc, pawn = entry.npc, entry.pawn
    if
        not now
        or (
            not snapshot
            and npc.checkHealth
            and now < npc.checkHealth
            and npc.conditionStage == entry.stage
        )
    then
        return
    end
    npc.checkHealth, npc.conditionStage = now + 2, entry.stage
    local health, maximum = sample(pawn, "GetCurrentHealth"), sample(pawn, "GetMaxHealth")
    local injury, incapacitated, downed =
        sample(pawn, "IsInjured"), sample(pawn, "IsIncapacitated"), sample(pawn, "IsDowned")
    if
        type(health) ~= "number"
        or type(maximum) ~= "number"
        or not (maximum > 0 and maximum < math.huge and health >= 0 and health <= maximum)
    then
        health, maximum = nil, nil
    end
    if type(injury) ~= "boolean" then injury = nil end
    local previous = npc.condition
    local down = incapacitated == true or downed == true
    local upright = incapacitated == false and downed == false
    local state = incapacitated == true and "incapacitated"
        or down and "downed"
        or health == 0 and "inactive"
        or injury and "injured"
        or upright and injury == false and "stable"
        or "unknown"
    if
        previous
        and previous.health == health
        and previous.state == state
        and previous.upright == upright
        and previous.maximum == maximum
        and previous.injured == injury
    then
        return
    end
    npc.condition = {
        health = health,
        maximum = maximum,
        state = state,
        injured = injury,
        unavailable = down or health == 0,
        upright = upright,
        down = down,
    }
    local known = not snapshot and previous
    local comparable = known and health and previous.health and previous.maximum == maximum
    local fell = known and previous.upright and down
    local decline = fell
        or (comparable and health < previous.health)
        or (known and injury and previous.injured == false)
    local recovery = known
        and not decline
        and (
            (comparable and health > previous.health)
            or (previous.injured and injury == false)
            or (previous.down and upright)
        )
    local event = decline and "conditionLoss" or recovery and "conditionRecovery" or "condition"
    local seq = emit(
        event,
        string.format(
            ",\"id\":%d,\"role\":\"%s\",\"state\":\"%s\",\"health\":%s,\"maximum\":%s,\"injured\":%s",
            npc.id,
            npc.role,
            state,
            health or "null",
            maximum or "null",
            injury == nil and "null" or tostring(injury)
        )
    )
    if not decline and not recovery then return end
    if not npc.protected then npc.requiredSeq = seq end
    if not fell or npc.protected or npc.influenced then return end
    local address = pawn:GetAddress()
    if not sources[address] then
        npc.serial = (npc.serial or 0) + 1
        sources[address] = {
            id = npc.id,
            episode = npc.serial,
            witnesses = {},
            expression = "downed",
            officerKind = npc.officerKind,
        }
    end
end

function Crew.available(api, entry, manager, team)
    local c, pawn, npc = entry.controller, entry.pawn, entry.npc
    if entry.stage == "inactive" or (npc.condition and npc.condition.unavailable) then
        return "unavailable"
    end
    if entry.stage ~= "calm" or api.combat(c, pawn) ~= false then return "engaged" end
    if entry.eligible ~= true then return "unavailable" end
    if
        c:GetActivityQueueCount() ~= 0
        or pawn.bIsWaiting ~= false
        or pawn:IsPlayingCarryAnims() ~= false
    then
        return "waiting"
    end
    local track = c.TargetingComponent
    if
        not track
        or not track:IsValid()
        or not api.same(track:GetOwner(), c)
        or track:GetTrackedTarget():IsValid()
        or (track:GetLastKnownEnemy():IsValid() and track:GetTimeSinceLastSeenEnemy() < 8)
    then
        return "engaged"
    end
    if manager:CanGiveActivityToSWAT(pawn, team) ~= true then return "unavailable" end
    return "available"
end

local function activity(api, entry, reports, following)
    local c, pawn = entry.controller, entry.pawn
    local a = c.CurrentActivity
    if not a or not a:IsValid() then return end
    if
        a:HasAnyFlags(api.templates)
        or not api.same(a:GetOwningController(), c)
        or not api.same(a:GetCharacter(), pawn)
    then
        return "unknown"
    end
    local complete = a:IsActivityComplete()
    if complete == true then return end
    if complete ~= false then return "unknown" end
    if api.same(a, c:GetArrestTargetActivity()) then return "restrain", a.ArrestTarget, a end
    if api.same(a, c:GetCollectEvidenceActivity()) then return "collect", a.EvidenceItem, a end
    if api.same(a, c:GetReportTargetActivity()) then
        return "report", reports[pawn:GetAddress()], a
    end
    if
        api.same(a, c:GetFallinActivity())
        and a:IsActivityPaused() == false
        and (c:IsActivelyMovingOnPath() == false or following and entry.npc.work == "travel")
    then
        return
    end
    return "occupied"
end

function Crew.scan(api, job, seen, address, now)
    local team, reserved, reports = {}, {}, {}
    local queue = job.manager.ReportQueue
    local n = 0
    if #queue > 0 then
        queue:ForEach(function(k, v)
            local actor, pawn = k:get(), v:get()
            if not api.inWorld(actor, address) or not api.inWorld(pawn, address) then return end
            local id = pawn:GetAddress()
            reports[id] = reports[id] == nil and actor or false
            reserved[actor:GetAddress()] = true
            n = n + 1
        end)
        if n ~= #queue then return nil end
    end
    local hold, people, ready = nil, {}, false
    for id, entry in pairs(seen) do
        local npc, pawn = entry.npc, entry.pawn
        if npc.role ~= "swat" then
            if npc.protected == false then people[pawn:GetAddress()] = npc end
        elseif npc.officerKind == "squad" then
            local membership = entry.controller:GetTeam()
            if type(membership) ~= "number" then return nil end
            local selected = (
                membership == job.team or job.team == 5 and (membership == 1 or membership == 2)
            ) and (not job.free or job.free[membership] == true)
            if selected and job.team == 5 and not job.free then
                selected = job.manager:IsSWATTeamHoldingPosition(membership) == false
            end
            local kind, target, a =
                activity(api, entry, reports, job.automatic and (selected or job.autonomous))
            if kind == "unknown" then return nil end
            if not kind and n > 0 and reports[pawn:GetAddress()] ~= nil then
                kind = "occupied"
            end
            local role = npc.duty
            if not role then
                role = { experience = {}, completed = 0, load = 0 }
                role.interrupted = 0 --@debug
                npc.duty = role
            elseif role.time ~= now then
                role.load = role.load * 0.5 ^ ((now - role.time) / 35)
            end
            role.time = now
            local o = {
                id = id,
                side = membership,
                npc = npc,
                duty = role,
                pawn = pawn,
                controller = entry.controller,
                selected = selected,
                disabled = entry.stage == "inactive"
                    or (npc.condition and npc.condition.unavailable),
                work = npc.work,
                activity = a,
                kind = kind,
                scores = npc.shadow and npc.shadow.duties,
            }
            if target and api.inWorld(target, address) then
                local key = target:GetAddress()
                if type(reserved[key]) == "table" then return nil end
                reserved[key] = o
            elseif a and not o.disabled then
                hold = "occupied"
            end
            if not o.disabled and entry.stage ~= "calm" then hold = "occupied" end
            if selected then
                o.point = Access.position(pawn)
                job.map:visit(id, o.point, now, npc.passage and npc.passage.at == now)
                team[id] = o
                o.state = Crew.available(api, entry, job.manager, membership)
                if o.state == "available" and not kind then ready = true end
                --@debug
                role.state = o.disabled and "unavailable" or kind or o.state
                role.specialty = nil
                if o.scores then
                    role.specialty = "report"
                    for _, k in ipairs({ "collect", "restrain" }) do
                        if o.scores[k] > o.scores[role.specialty] then role.specialty = k end
                    end
                end
                --@end
                if not o.disabled then
                    if kind == "occupied" or o.state == "engaged" then
                        hold = "occupied"
                    elseif not hold and (kind or o.state == "waiting") then
                        hold = kind or o.state
                    end
                end
            else --@debug
                role.state, role.specialty = "other team", nil --@debug
            end
        end
    end
    return team, reserved, hold or (not ready and "unavailable"), people
end

--@reference
function Crew.cost(officer, task, range, team)
    local duty, kind = officer.duty, task.kind
    local specialty = officer.scores and officer.scores[kind] or 0
    local familiarity = math.min(4, duty.experience[kind] or 0)
    local cost = range + duty.load * 58 - specialty * 3 - familiarity * 7
    if task.lastOwner == officer.id then cost = cost + 110 end
    if officer.point then
        for _, other in pairs(team) do
            if other ~= officer and other.point and other.point.cell == task.cell then
                cost = cost + 38
            end
        end
    end
    return cost
end
--@end

return Crew
