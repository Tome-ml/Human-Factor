local Access = require("swat/access")
local Crew = { roles = { "Support", "Search", "Flexible", "Directed" } }

-- Centimeters and game seconds, sampled on the existing squad poll
Crew.near = 350
Crew.localRange = 650
Crew.moving = 180
Crew.settle = 1.5
Crew.separation = 2

function Crew.role(settings, side)
    if not settings or settings.enabled == 0 then return "Directed" end
    local value = side == 1 and settings.redTeam or side == 2 and settings.blueTeam
    return value and Crew.roles[value + 1] or "Directed"
end

function Crew.canSearch(settings, side)
    local role = Crew.role(settings, side)
    return role == "Search" or role == "Flexible"
end

-- Keep the same companion while both teams remain in range
function Crew.guard(settings, ranges, current)
    local best, priority
    for side = 1, 2 do
        local role, range = Crew.role(settings, side), ranges[side]
        if range and (role == "Support" or role == "Flexible") then
            local rank = (range <= Crew.localRange and 0 or 2) + (role == "Support" and 0 or 1)
            if
                not best
                or rank < priority
                or rank == priority
                    and (side == current or best ~= current and range < ranges[best])
            then
                best, priority = side, rank
            end
        end
    end
    return best
end

function Crew.supports(settings, side, guard)
    local role = Crew.role(settings, side)
    return role == "Support" or role == "Flexible" and guard == side
end

function Crew.permits(settings, side, kind, player, target, guard)
    if kind == "explore" then
        return Crew.canSearch(settings, side) and settings.explore == 1
    end
    local role = Crew.role(settings, side)
    if role == "Directed" then return false end
    if not target then return true end
    if settings[kind] == 0 then return false end
    if side == guard then return player:GetDistanceTo(target) <= Crew.near end
    return role ~= "Support" or player:GetDistanceTo(target) <= Crew.localRange
end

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

-- Both SWAT queues are keyed by ETeamType. Unknown keys can include our side.
function Crew.queued(queue, side)
    if #queue == 0 then return false end
    local count, blocked = 0, false
    if not queue.ForEach then return true end
    queue:ForEach(function(key)
        count = count + 1
        local team = key:get()
        if team ~= 3 - side then blocked = true end
    end)
    return blocked or count ~= #queue
end

-- Team commands also affect officers outside the current task
function Crew.roster(manager, known, side, owner)
    local present, complete, count = {}, true, 0
    manager.SwatAI:ForEach(function(_, ref)
        local pawn = ref:get()
        local id = pawn:IsValid() and pawn:GetAddress()
        if not known[id] or present[id] then complete = false end
        present[id] = true
        count = count + 1
    end)
    if #manager.ReportQueue > 0 then
        manager.ReportQueue:ForEach(function(_, ref)
            if known[ref:get():GetAddress()] ~= 3 - side then complete = false end
        end)
    end
    for id, team in pairs(known) do
        if team == side and not present[id] then return false end
    end
    return complete and count == #manager.SwatAI and known[owner:GetAddress()] == side
end

function Crew.busy(manager, side, clearing)
    return manager:IsSWATTeamHoldingPosition(side) ~= false
        or Crew.queued(manager.QueuedSwatCommandMap, side)
        or not clearing and Crew.queued(manager.ClearingQueue, side)
end

function Crew.unavailable(entry)
    local condition = entry.npc.condition
    return entry.stage == "inactive" or condition and condition.unavailable
end

function Crew.contact(entry)
    return entry.contact or entry.stage == "combat" and not Crew.unavailable(entry)
end

function Crew.available(api, entry, manager, team)
    local controller, pawn = entry.controller, entry.pawn
    if Crew.unavailable(entry) then return "unavailable" end
    if entry.stage ~= "calm" or entry.recentEnemy or api.combat(controller, pawn) ~= false then
        return "engaged"
    end
    if entry.eligible ~= true then return "unavailable" end
    if
        controller:GetActivityQueueCount() ~= 0
        or pawn.bIsWaiting ~= false
        or pawn:IsPlayingCarryAnims() ~= false
    then
        return "waiting"
    end
    if manager:CanGiveActivityToSWAT(pawn, team) ~= true then return "unavailable" end
    return "available"
end

local function currentActivity(api, entry, reports, following)
    local controller, pawn = entry.controller, entry.pawn
    local activity = controller.CurrentActivity
    if not activity or not activity:IsValid() then return end
    if
        activity:HasAnyFlags(api.templates)
        or not api.same(activity:GetOwningController(), controller)
        or not api.same(activity:GetCharacter(), pawn)
    then
        return "unknown"
    end
    local complete = activity:IsActivityComplete()
    if complete == true then return end
    if complete ~= false then return "unknown" end
    if
        api.same(activity, sample(controller, "GetFallinActivity"))
        and activity:IsActivityPaused() == false
        and (
            controller:IsActivelyMovingOnPath() == false
            or following and entry.npc.work == "travel"
        )
    then
        return
    end
    if api.same(activity, sample(controller, "GetArrestTargetActivity")) then
        return "restrain", activity.ArrestTarget, activity
    end
    if api.same(activity, sample(controller, "GetCollectEvidenceActivity")) then
        return "collect", activity.EvidenceItem, activity
    end
    if api.same(activity, sample(controller, "GetReportTargetActivity")) then
        return "report", reports[pawn:GetAddress()], activity
    end
    return "occupied"
end

local function sideOf(entry)
    return entry.controller:GetTeam()
end

local function readReports(api, manager, address, reserved, reports)
    local queue = manager.ReportQueue
    local count = 0
    if #queue > 0 then
        queue:ForEach(function(k, v)
            count = count + 1
            local actor, pawn = k:get(), v:get()
            if not api.attempt(api.inWorld, actor, address) then return end
            if not api.attempt(api.inWorld, pawn, address) then return end
            reserved[actor:GetAddress()] = true
            local id = pawn:GetAddress()
            reports[id] = reports[id] == nil and actor or false
        end)
    end
    return count == #queue
end

function Crew.scan(api, job, seen, address, now)
    local team, reserved, reports = {}, {}, {}
    job.reportsAvailable = api.attempt(readReports, api, job.manager, address, reserved, reports)
    if not job.reportsAvailable and api.status then api.status("report queue unavailable", true) end
    local hold, people, ready = nil, {}, false
    for id, entry in pairs(seen) do
        local npc, pawn = entry.npc, entry.pawn
        if npc.role ~= "swat" then
            if pawn and pawn:IsValid() then
                people[pawn:GetAddress()] = npc.protected == false and npc or false
            end
        elseif npc.officerKind == "squad" then
            if Crew.contact(entry) then hold = "occupied" end
            local membership = api.attempt(sideOf, entry)
            if membership ~= 1 and membership ~= 2 then goto continue end
            local selected = (membership == job.team or job.team == 5)
                and (not job.free or job.free[membership] == true)
                and (not job.automatic or Crew.permits(job.settings, membership))
            if selected and job.team == 5 and not job.free then
                selected = job.manager:IsSWATTeamHoldingPosition(membership) == false
            end
            local ok, kind, target, activity =
                pcall(currentActivity, api, entry, reports, job.automatic)
            if not ok then kind = "unknown" end
            local report = reports[pawn:GetAddress()]
            if
                not kind
                and (report == false or report and sample(report, "HasBeenReported") ~= true)
            then
                kind = "occupied"
            end
            local duty = npc.duty
            if not duty then
                duty = { completed = 0, load = 0 }
                duty.interrupted = 0 --@debug
                npc.duty = duty
            elseif duty.time ~= now then
                duty.load = duty.load * 0.5 ^ ((now - duty.time) / 35)
            end
            duty.time = now
            local officer = {
                id = id,
                side = membership,
                npc = npc,
                duty = duty,
                pawn = pawn,
                controller = entry.controller,
                selected = selected,
                disabled = Crew.unavailable(entry)
                    or not api.attempt(api.possesses, entry.controller, pawn),
                work = npc.work,
                activity = activity,
                kind = kind,
                scores = job.automatic and not npc.expired and npc.shadow and npc.shadow.duties,
            }
            -- A downed officer can retain an old activity even after control is lost
            if
                target
                and not Crew.unavailable(entry)
                and api.attempt(api.inWorld, target, address)
            then
                local key = target:GetAddress()
                if
                    officer.disabled
                    or reserved[key] and (kind ~= "report" or type(reserved[key]) == "table")
                then
                    reserved[key] = true
                else
                    reserved[key] = officer
                end
            end
            if selected then
                local support = job.automatic and Crew.supports(job.settings, membership, job.guard)
                officer.support = support
                local separated = support
                    and entry.formationRange
                    and entry.formationRange > Crew.localRange
                -- Player commands can arrive between polls and need a fresh position
                officer.point = job.automatic and entry.routePoint
                if not officer.point then
                    officer.point = Access.position(pawn)
                    job.map:visit(id, officer.point, now, npc.passage and npc.passage.at == now)
                end
                team[id] = officer
                officer.state = (separated or job.automatic and entry.idle == false)
                        and "unavailable"
                    or api.attempt(Crew.available, api, entry, job.manager, membership)
                    or "unavailable"
                if not officer.disabled and officer.state == "available" and not kind then
                    ready = true
                end
                --@debug
                duty.state = officer.disabled and "unavailable" or kind or officer.state
                duty.specialty = nil
                if officer.scores then
                    duty.specialty = "report"
                    for _, k in ipairs({ "collect", "restrain" }) do
                        if officer.scores[k] > officer.scores[duty.specialty] then
                            duty.specialty = k
                        end
                    end
                end
                --@end
            else --@debug
                duty.state, duty.specialty = "other team", nil --@debug
            end
        end
        ::continue::
    end
    return team, reserved, hold or (not ready and "unavailable"), people
end

function Crew.effort(officer, kind)
    local load = officer.duty and officer.duty.load or 0
    local score = officer.scores and officer.scores[kind] or 0
    return load * 58 - score * 3
end

--@reference
function Crew.cost(officer, task, range, team)
    local cost = range + Crew.effort(officer, task.kind)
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
