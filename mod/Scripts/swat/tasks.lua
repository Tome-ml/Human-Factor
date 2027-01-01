local Access = require("swat/access")
local Crew = require("swat/crew")

local Tasks = {}
Tasks.__index = Tasks

function Tasks.done(api, kind, target)
    if kind == "report" then return target:HasBeenReported() end
    if kind == "restrain" then return target:IsArrested() end
    local evidence = target.EvidenceComponent
    if evidence and evidence:IsValid() and api.same(evidence:GetOwner(), target) then
        return evidence:IsEvidenceCollected()
    end
end

function Tasks.available(api, actor)
    if actor:IsA("/Script/ReadyOrNot.CyberneticCharacter") then
        if
            actor:IsA("/Script/ReadyOrNot.SWATCharacter")
            or actor.bPreArrested ~= false
            or actor:IsExplosiveVestBeingDisarmed() ~= false
            or actor:IsBeingArrested() ~= false
            or actor.bIsPairedInteractionPlaying ~= false
            or actor:IsBeingTakenHostage() ~= false
            or actor:IsPlayingDead() ~= false
        then
            return
        end
        local dead, incapacitated, arrested =
            actor:IsDeadOrUnconscious(), actor:IsIncapacitated(), actor:IsArrested()
        if
            dead == false
            and incapacitated == false
            and arrested == false
            and actor.bIsFakeSurrender == false
            and actor:IsSurrendered() == true
            and actor:IsSurrenderComplete() == true
            and actor:CanArrest() == true
        then
            return "restrain"
        end
        if
            (arrested == true or dead == true or incapacitated == true)
            and actor:HasBeenReported() == false
        then
            return "report"
        end
    elseif
        actor:IsA("/Script/ReadyOrNot.EvidenceActor") or actor:IsA("/Script/ReadyOrNot.BaseItem")
    then
        local component = actor.EvidenceComponent
        local parent = actor:GetAttachParentActor()
        if
            not component
            or not component:IsValid()
            or not api.same(component:GetOwner(), actor)
            or parent and parent:IsValid()
            or component:IsEvidenceCollected() ~= false
        then
            return
        end
        local state = component:GetEvidenceState()
        if state == 0 or state == 3 then return "collect" end
    end
end

function Tasks.new(emit)
    return setmetatable({ emit = emit, entries = {}, size = 0, remaining = 0 }, Tasks)
end

function Tasks:state(task, state, reason)
    if task.state == state and task.reason == reason then return end
    if state == "completed" or state == "expired" or state == "cancelled" then
        if not task.closed then self.remaining = self.remaining - 1 end
        task.closed = true
    end
    task.state, task.reason = state, reason
    self.emit(
        "adminTask",
        task.fields
            .. ",\"state\":\""
            .. state
            .. "\",\"reason\":\""
            .. reason
            .. "\",\"remaining\":"
            .. self.remaining
    )
end

function Tasks:discover(kind, key, cell, now, reserved)
    local identity = kind .. "/" .. key
    local t = self.entries[identity]
    if t then
        if
            t.state == "completed"
            or t.reason == "player cancelled"
            or t.reason == "no longer eligible"
        then
            return
        end
        if t.order then
            t.seen = now
            return t
        end
        if t.closed and reserved then return end
        local moved = cell and t.cell and t.cell ~= cell
        local rediscovered = t.state == "expired"
        if moved or rediscovered then
            t.approach, t.blockedUntil, t.partial, t.stages = nil, nil, nil, nil
            t.failures = 0
            if t.state == "unavailable" or rediscovered then
                t.tries, t.external, t.alternate = 0, nil, nil
                if not t.closed then self:state(t, "deferred", "destination changed") end
            end
        end
        if t.closed then
            -- A queued native command can outlive our observation
            if t.external or t.tries >= 3 or t.failures >= 2 then return end
            t.closed, t.ready = nil, math.max(t.ready, now + 4)
            self.remaining = self.remaining + 1
            self:state(t, "deferred", "checking previous assignment")
        end
        t.seen, t.cell = now, cell or t.cell
        if t.blockedUntil and now >= t.blockedUntil then
            t.approach, t.blockedUntil = nil, nil
        end
        return t
    end
    if self.size >= 96 then
        local oldest
        for _, item in pairs(self.entries) do
            -- Eviction can duplicate pending commands
            if
                item.closed
                and (item.tries == 0 or item.state == "completed" or item.dispatched == false)
                and (
                    not oldest
                    or item.seen < oldest.seen
                    or item.seen == oldest.seen and item.id < oldest.id
                )
            then
                oldest = item
            end
        end
        if not oldest then return end
        self.entries[oldest.identity] = nil
        self.size = self.size - 1
    end
    self.size = self.size + 1
    self.remaining = self.remaining + 1
    local id = self.emit(
        "adminDiscovered",
        ",\"kind\":\"" .. kind .. "\",\"remaining\":" .. self.remaining
    )
    t = {
        identity = identity,
        key = key,
        id = id,
        kind = kind,
        cell = cell,
        created = now,
        seen = now,
        tries = 0,
        failures = 0,
        ready = now,
        fields = ",\"kind\":\"" .. kind .. "\",\"targetId\":" .. id,
    }
    self.entries[identity] = t
    self:state(t, "pending", "observed")
    return t
end

local kinds = { "restrain", "report", "collect" }

local function reportable(actor)
    return actor:IsPlayerControlled() == false
        and (
            actor:IsA("/Script/ReadyOrNot.SuspectCharacter")
            or actor:IsA("/Script/ReadyOrNot.CivilianCharacter")
        )
end

function Tasks:observe(api, actor, person, reserved, now)
    local key = api.key(actor)
    local restraint
    for _, kind in ipairs(kinds) do
        local old = self.entries[kind .. "/" .. key]
        if kind == "restrain" then restraint = old end
        if
            old
            and not old.order
            and (not old.closed or old.state == "cancelled" or old.state == "expired")
            and api.attempt(Tasks.done, api, kind, actor) == true
        then
            self:complete(old, now)
        end
    end
    local kind = api.attempt(Tasks.available, api, actor)
    if not kind or kind == "restrain" and not person or kind == "report" and person == false then
        return {}
    end
    -- A reportable casualty can outlive its AI controller
    if kind == "report" and not person and not api.attempt(reportable, actor) then
        return {}
    end
    local point = Access.position(actor)
    local t = self:discover(kind, key, point and point.cell, now, reserved)
    if kind == "report" and restraint then
        if not restraint.order and not restraint.closed then
            self:state(restraint, "cancelled", "no longer eligible")
        end
        if t and restraint.state == "completed" then t.dependency = restraint.id end
    end
    if t and not t.order then
        if reserved and not t.reserved then self.emit("adminDuplicatePrevented", t.fields) end
        t.reserved = reserved ~= nil
    end
    return { task = t, point = point }
end

function Tasks:expire(now)
    for _, t in pairs(self.entries) do
        if not t.closed and not t.order and now - t.seen > 90 then
            self:state(t, "expired", "no recent sight")
        end
    end
end

function Tasks.release(t)
    t.previous, t.lastOwner = t.order, t.owner
    t.order, t.owner, t.sample, t.obstructed = nil, nil, nil, nil
    t.activity, t.controller, t.pawn = nil, nil, nil
    t.intervened, t.engaged = nil, nil
end

function Tasks:interrupt(t, reason, now, retry)
    if t.owner then
        self.emit(
            "adminInterrupted",
            t.fields
                .. ",\"orderSeq\":"
                .. t.order
                .. ",\"officer\":"
                .. t.owner
                .. ",\"reason\":\""
                .. reason
                .. "\",\"selectedTeam\":"
                .. tostring(not t.external and not t.handoff)
                .. ",\"engaged\":"
                .. tostring(t.engaged == true)
                .. ",\"intervened\":"
                .. tostring(t.intervened == true)
        )
        self:state(t, "interrupted", reason)
    end
    self.emit(
        "adminUnverified",
        t.fields .. ",\"orderSeq\":" .. t.order .. ",\"reason\":\"" .. reason .. "\""
    )
    t.ready = (reason == "obstructed" and t.obstructed or now) + 4 * 2 ^ t.tries
    Tasks.release(t)
    if not retry then t.alternate = nil end
    if not retry or t.tries >= 3 or t.failures >= 2 then
        self:state(t, "unavailable", reason)
    else
        self:state(t, "deferred", reason)
    end
end

function Tasks:complete(t, now, owner)
    if t.closed and t.state ~= "cancelled" and t.state ~= "expired" then return end
    local order = t.order or t.previous
    if order and t.dispatched then
        self.emit(
            t.order and "adminVerified" or "adminLateVerified",
            t.fields
                .. ",\"orderSeq\":"
                .. order
                .. ",\"completedBy\":null,\"observedOwner\":"
                .. (owner or "null")
                .. ",\"intervened\":"
                .. tostring(t.intervened == true)
                .. ",\"latency\":"
                .. (now - t.assigned)
        )
    else
        self.emit("adminObservedComplete", t.fields)
    end
    Tasks.release(t)
    self:state(t, "completed", "verified")
end

function Tasks.ready(t, officer, now)
    return not t.closed
        and not t.order
        and (t.state ~= "unavailable" or t.alternate and t.alternate == officer.side)
        and now >= t.ready
        and (not t.partial or (t.partial[officer.id] or 0) <= now)
end

function Tasks:delay(task, reason)
    self:state(task, task.state == "unavailable" and "unavailable" or "deferred", reason)
end

function Tasks.pause(pair, now)
    local task = pair.task
    task.partial = task.partial or {}
    task.partial[pair.officer.id] = now + 4
end

function Tasks:select(job, options, preference, now)
    -- Synchronous queries block the game thread
    for _ = 1, 3 do
        local pair, both, learned = self:choose(options, preference, job.priority, now)
        if not pair then return end
        if pair.pathLength then return pair, both, learned end
        local task = pair.task
        local ok, length = pcall(Access.route, pair.officer, pair.actor, task.cell, now)
        --@debug
        if HFHealth then
            self.emit(
                "adminRouteCheck",
                task.fields .. ",\"known\":" .. tostring(ok and length ~= nil)
            )
        end
        --@end
        if not ok or length == nil then
            if not self.pathUnavailable then
                self.pathUnavailable = true
                self.emit(
                    "adminPathUnavailable",
                    task.fields .. ",\"queryError\":" .. tostring(not ok)
                )
            end
            if not job.automatic then return pair, both, learned end
            Tasks.pause(pair, now)
        elseif
            type(length) == "number"
            and (not job.automatic or length <= (pair.limit or Crew.localRange))
        then
            --@debug
            if HFHealth and not task.opportunity then
                task.opportunity = now
                self.emit("adminEligible", task.fields .. ",\"officer\":" .. pair.officer.id)
            end
            --@end
            pair.pathLength = length
            if length <= pair.range then return pair, both, learned end
            pair.cost = pair.cost + length - pair.range
        else
            if
                job.automatic
                and not pair.officer.support
                and not job.detour
                and (length == "partial" or length == "busy approach" or length == "no path")
            then
                job.detour = pair
            end
            Tasks.pause(pair, now)
            local reason = type(length) == "string" and length or "long detour"
            self.emit(
                "adminRouteDeferred",
                task.fields
                    .. ",\"officer\":"
                    .. pair.officer.id
                    .. ",\"reason\":\""
                    .. reason
                    .. "\""
            )
        end
    end
    return self:choose(options, preference, job.priority, now, true)
end

--@reference
function Tasks:choose(options, preference, explicit, now, checkedOnly)
    local groups = {}
    for _, pair in ipairs(options) do
        local t = pair.task
        if (not checkedOnly or pair.pathLength) and Tasks.ready(t, pair.officer, now) then
            local group = t.kind == "collect" and "evidence" or "people"
            local best = groups[group]
            local score = pair.cost - math.min(480, (now - t.created) * 14)
            if t.dependency then score = score - 120 end
            if t.kind == "restrain" then score = score - 40 end
            if
                not best
                or score < best.score
                or (
                    score == best.score
                    and (
                        t.id < best.task.id
                        or (t.id == best.task.id and pair.officer.id < best.officer.id)
                    )
                )
            then
                pair.score = score
                groups[group] = pair
            end
        end
    end
    local people, evidence = groups.people, groups.evidence
    if not people or not evidence then return people or evidence, false, false end
    if explicit then return groups[explicit], true, false end
    local best = people.score <= evidence.score and people or evidence
    local preferred = groups[preference]
    if preferred and preferred.score <= best.score + 100 then
        return preferred, true, preferred ~= best
    end
    return best, true, false
end

return Tasks
--@end
--@include select
