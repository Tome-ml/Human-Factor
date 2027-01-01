local life = require("core/session")
local channel = life.channel
local orders = life.orders
local UEHelpers = require("UEHelpers")
local helpers = require("core/helpers")
local telemetry = require("core/telemetry")
local notifications = require("ui/notifications") --@debug
local coordination = require("swat/coordination")
local navigation = require("swat/navigation")
local metrics = telemetry.metrics

-- ESwatCommand and EStackUpStyle use different IDs
local styles = { [20] = "split", [21] = "left", [22] = "right" }
local stackStyles = { split = 1, left = 2, right = 3 }

--@debug
local function stackNote(reason, detail)
    if metrics.reported[reason] then return end
    metrics.reported[reason] = true
    print("[Human Factor] Stack-up: " .. reason .. (detail and " (" .. detail .. ")" or "") .. "\n")
end
--@end

local function frameNumber()
    local frame = UEHelpers.GetKismetSystemLibrary():GetFrameCount()
    assert(type(frame) == "number", "frame count unavailable")
    return frame
end

local function hasSquad(team, address)
    for _, entry in pairs(life.previous) do
        local c, pawn = entry.controller, entry.pawn
        if
            entry.npc.officerKind == "squad"
            and entry.stage ~= "inactive"
            and entry.stage ~= "unknown"
            and helpers.inWorld(c, address)
            and helpers.inWorld(pawn, address)
            and helpers.possesses(c, pawn)
            and (team == 5 or c:GetTeam() == team)
        then
            return true
        end
    end
    return false
end

local function commandOwner(widget)
    if not widget or not widget:IsValid() or widget:HasAnyFlags(helpers.templates) then
        stackNote("ignored: invalid command widget") --@debug
        return
    end
    local controller = widget:GetOwningPlayer()
    if not controller or not controller:IsValid() or controller:HasAnyFlags(helpers.templates) then
        stackNote("ignored: invalid widget owner") --@debug
        return
    end
    if controller:IsLocalPlayerController() ~= true then
        stackNote("ignored: widget owner is not local") --@debug
        return
    end
    local key, address = helpers.worldKey(controller:GetWorld())
    if not key or key ~= life.current then
        stackNote("ignored: owner mission mismatch") --@debug
        return
    end
    local pawn = controller.Pawn
    if not helpers.inWorld(pawn, address) or pawn:HasAnyFlags(helpers.templates) then
        stackNote("ignored: invalid owner pawn") --@debug
        return
    end
    if not helpers.same(pawn.Controller, controller) then
        stackNote("ignored: pawn controller mismatch") --@debug
        return
    end
    if not helpers.same(pawn.SwatCommandWidget, widget) then
        stackNote("ignored: different command widget") --@debug
        return
    end
    return controller, address
end

-- OnInputKey precedes selection and omits the key
local function sampleDefault(context)
    orders.selection = nil
    local widget = context:get()
    local controller, address = commandOwner(widget)
    if not controller then return end
    local team = widget:GetActiveTeam()
    if not coordination.teams[team] then return end
    orders.selection = {
        widget = widget:GetAddress(),
        session = life.session,
        frame = frameNumber(),
        team = team,
        controller = controller:GetAddress(),
    }
    local activeTeam, _, manager = coordination.commandState(address)
    if manager and activeTeam == team then
        orders.selection.native = styles[manager.CurrentDefaultCommand]
    end
end

local function stackTarget(widget, address)
    local actor = widget.LastContextActor
    if helpers.inWorld(actor, address) then return helpers.pawnKey(actor) end
end

local function localPress(controller, value)
    local binding = value.InputKey
    if not binding or not binding.KeyName or not controller.WasInputKeyJustPressed then
        return false
    end
    local name = binding.KeyName:ToString()
    return name ~= "" and name ~= "None" and controller:WasInputKeyJustPressed(binding) == true
end

local function prepareStack(widget, controller, address, team, frame)
    if
        not channel.adaptive
        or orders.lastChoiceFrame == frame
        or orders.appliedFrame == frame
        or widget.bHoldingQueueCommandKey ~= false
    then
        return
    end
    local target = stackTarget(widget, address)
    if not target then
        stackNote("native Auto: no confirmed target") --@debug
        return
    end
    orders.stackIntent = {
        session = life.session,
        frame = frame,
        team = team,
        target = target,
        controller = controller:GetAddress(),
        widget = widget:GetAddress(),
        token = channel.connected,
    }
end

local tasks =
    { DoCollectEvidence = "collect", DoArrestTarget = "restrain", DoReportTarget = "report" }

local function commandName(code)
    local commands = StaticFindObject("/Script/ReadyOrNot.ESwatCommand")
    if commands and commands:IsValid() then
        return commands:GetNameByValue(code):ToString():match("SC_(%w.*)$")
    end
end

local function interrupt(team, frame, code, queued)
    local intent = orders.intents[team == 5 and 1 or team]
    if intent and intent.frame == frame and intent.team == team and intent.command == code then
        return intent
    end
    if team == 5 then
        orders.lastCommand, orders.readyTeam = life.gameSeconds, nil
    else
        orders.commandAt[team] = life.gameSeconds
    end
    navigation.cancel(queued and "queued" or "player interruption", team)
    if orders.sweep then
        orders.coordinator:interrupt(team)
        orders.sweep = orders.coordinator.job
        if not orders.sweep then notifications.notify("Local tasks stopped for player command") end --@debug
    end
end

local function taskChoice(widget, controller, address, team, frame, code, kind, issued)
    if not channel.adaptive or team == 5 or widget.bHoldingQueueCommandKey ~= false then return end
    local target = widget.LastContextActor
    local prior = orders.choice
    if not prior or prior.frame ~= frame then
        prior = {
            team = team,
            frame = frame,
            code = code,
            target = target and target:IsValid() and target:GetAddress(),
            widget = widget:GetAddress(),
            controller = controller:GetAddress(),
            issued = issued,
            choice = helpers.attempt(
                coordination.choice,
                team,
                address,
                controller.Pawn,
                target,
                kind
            ),
        }
        orders.choice = prior
        return
    end
    if not prior.choice then return end
    if
        prior.code ~= code
        or prior.team ~= team
        or not target
        or not target:IsValid()
        or target:GetAddress() ~= prior.target
        or widget:GetAddress() ~= prior.widget
        or controller:GetAddress() ~= prior.controller
    then
        prior.choice = nil
        return
    end
    if prior.issued ~= issued then
        telemetry.emit(
            "adminChoice",
            ",\"explicit\":true,\"automatic\":false,\"bothVisible\":true,\"team\":\""
                .. coordination.teams[team]
                .. "\",\"choice\":\""
                .. prior.choice
                .. "\""
        )
        prior.choice = nil
    end
end

local function dispatch(context, command, queued, activeTeam)
    orders.stackIntent = nil
    local value = command:get()
    if value.bEnabled ~= true then return end
    local widget, team = context:get(), activeTeam:get()
    local controller, address = commandOwner(widget)
    if not controller or not coordination.teams[team] then return end
    local frame, code = frameNumber(), value.CommandType
    -- Acknowledgements and PC_ submenu entries do not issue officer orders
    if code == 0 or code >= 111 and code <= 135 or code == 146 then return end
    local pending = queued:get() ~= false
    -- DoCommand supplies the recipients even when the widget selection has changed
    local prior = interrupt(team, frame, code, pending)
    if pending or code == 103 or code == 9 then return end
    local pressed = helpers.attempt(localPress, controller, value)
    if not prior and life.gameSeconds then
        local name = helpers.attempt(commandName, code)
        if
            name
            and (
                name:match("^SwapWith")
                or name == "UnFocus_Individual"
                or name == "CancelEscort"
                or name == "MoveTo_Stop_Individual"
            )
        then
            return
        end
        local intent = {
            team = team,
            time = life.gameSeconds,
            frame = frame,
            command = code,
            name = name,
            target = widget.LastContextActor,
            manager = coordination.manager(address),
        }
        for side = 1, 2 do
            if team == side or team == 5 then orders.intents[side] = intent end
        end
        if pressed and tasks[name] then
            taskChoice(widget, controller, address, team, frame, code, tasks[name], false)
        end
    end
    if pressed and code == 19 then prepareStack(widget, controller, address, team, frame) end
end

local function commandIssued(context, index, command, fromDefault)
    orders.stackIntent = nil
    local value, default = command:get(), fromDefault:get()
    local code = value.CommandType
    assert(type(code) == "number" and type(default) == "boolean", "unreadable command")
    local style = styles[code]
    local widget = context:get()
    local controller, address = commandOwner(widget)
    if not controller then return end
    local team = widget:GetActiveTeam()
    if not coordination.teams[team] then
        stackNote("ignored: unknown team", tostring(team)) --@debug
        return
    end
    if not hasSquad(team, address) then
        stackNote("ignored: no verified squad members") --@debug
        return
    end
    if value.bEnabled ~= true then
        stackNote("ignored: disabled command") --@debug
        return
    end

    local frame = frameNumber()
    if not style and code ~= 19 and code ~= 103 then
        local kind = tasks[helpers.attempt(commandName, code)]
        if kind and not default and helpers.attempt(localPress, controller, value) then
            taskChoice(widget, controller, address, team, frame, code, kind, true)
        end
        return
    end
    local action = code == 103 and "cancel" or "generic"
    if style then action = default and "default" or "explicit" end
    if not default and not helpers.attempt(localPress, controller, value) then
        --@debug
        stackNote(
            "ignored: no matching local press for " .. action,
            "index " .. tostring(index:get())
        )
        --@end
        return
    end
    local native
    local selection = orders.selection
    if
        selection
        and selection.session == life.session
        and selection.frame == frame
        and selection.widget == widget:GetAddress()
    then
        if selection.controller ~= controller:GetAddress() then
            stackNote("ignored: widget owner changed during input") --@debug
            return
        end
        if selection.team ~= team then
            stackNote("ignored: team changed during input") --@debug
            return
        end
        native = selection.native
    end
    local correction
    if action == "explicit" then
        if orders.lastChoiceFrame == frame or orders.appliedFrame == frame then
            stackNote("ignored: duplicate callback") --@debug
            return
        end
        orders.lastChoiceFrame = frame
        local previousStack = orders.appliedStacks[team]
        if
            previousStack
            and previousStack.session == life.session
            and previousStack.style ~= style
            and previousStack.controller == controller:GetAddress()
            and previousStack.target == helpers.attempt(stackTarget, widget, address)
        then
            correction = previousStack.seq
        end
    end
    if orders.appliedFrame ~= frame then orders.appliedStacks[team] = nil end
    telemetry.emit(
        "commandChoice",
        string.format(
            ",\"team\":\"%s\",\"source\":\"%s\",\"action\":\"%s\",\"style\":%s,\"nativeDefault\":%s,\"correctionOf\":%s",
            coordination.teams[team],
            default and "native" or "player",
            action,
            style and helpers.quote(style) or "null",
            native and helpers.quote(native) or "null",
            helpers.number(correction)
        )
    )
    if action == "explicit" then
        orders.lastExplicit[team] = life.sequence
    elseif action == "generic" and not default then
        prepareStack(widget, controller, address, team, frame)
    end
end

local function open(context)
    local widget = context:get()
    if not commandOwner(widget) then return end
    local team = widget:GetActiveTeam()
    orders.menuWidget, orders.selection = widget, nil
    orders.menuOpen = coordination.teams[team] and team or 5
    navigation.cancel("menu", orders.menuOpen)
end

local function close(context)
    if context and not helpers.same(context:get(), orders.menuWidget) then return end
    orders.menuOpen, orders.menuWidget = nil, nil
end

local pending = {
    OnOpen = open,
    OnClose = close,
    OnInputKey = sampleDefault,
    OnCommandIssued = commandIssued,
    DoCommand = dispatch,
}

local function menuHook(name, callback)
    if name == "GiveStackUpCommand" then
        return RegisterHook("/Script/ReadyOrNot.SWATManager:GiveStackUpCommand", callback)
    end
    return RegisterHook("/Script/ReadyOrNot.SwatCommandWidget:" .. name, function(...)
        if not IsInGameThread() or life.loading or not helpers.active() then return end
        if not life.enabled or not life.session or life.settings and life.settings.enabled == 0 then
            return
        end
        local ok = pcall(callback, ...)
        if not ok then
            if name ~= "OnInputKey" then
                orders.callbackFault = name
                navigation.cancel("command unavailable")
                coordination.endSweep("command unavailable")
            end
            telemetry.readField(name, error, "command callback unavailable")
        elseif orders.callbackFault == name then
            orders.callbackFault = nil
        end
    end)
end

local function ensureHooks(now)
    if orders.menuWidget and not helpers.attempt(commandOwner, orders.menuWidget) then close() end
    if not next(pending) or now < (orders.retryHooks or 0) then return end
    local missing
    local attempts = math.min(5, (orders.hookAttempts or 0) + 1)
    for name, callback in pairs(pending) do
        local optional = name == "OnInputKey" or name == "GiveStackUpCommand"
        if not optional or (orders.hookAttempts or 0) < 5 then
            local ok, id = pcall(menuHook, name, callback)
            if ok and type(id) == "number" and id >= 0 then
                pending[name] = nil
            elseif not optional then
                missing = name
            elseif attempts == 5 then
                telemetry.autonomy("optional command hook unavailable / " .. name, true)
            end
        end
    end
    local ready = missing == nil
    if orders.orderHooks ~= ready then
        print(
            "[Human Factor] SWAT command hooks "
                .. (missing and "unavailable / " .. missing or "ready")
                .. "\n"
        )
    end
    orders.orderHooks = ready
    -- Required hooks can load late on the first map
    orders.hookAttempts = attempts
    orders.retryHooks = ready and attempts == 5 and math.huge or now + 2 ^ attempts
end

local function applyStack(context, target, teamParam, _, _, _, style)
    local intent = orders.stackIntent
    orders.stackIntent = nil
    if
        not intent
        or not life.enabled
        or not channel.adaptive
        or not metrics.ready
        or not helpers.active()
        or intent.session ~= life.session
        or intent.frame ~= frameNumber()
        or orders.appliedFrame == intent.frame
        or orders.lastChoiceFrame == intent.frame
        or style:get() ~= 0
        or teamParam:get() ~= intent.team
    then
        return
    end
    local manager, actor = context:get(), target:get()
    if not manager:IsValid() or manager:HasAnyFlags(helpers.templates) then return end
    local key, address = helpers.worldKey(manager:GetWorld())
    if
        key ~= life.current
        or manager.ActiveCommandTeam ~= intent.team
        or not hasSquad(intent.team, address)
        or not helpers.inWorld(actor, address)
        or helpers.pawnKey(actor) ~= intent.target
    then
        return
    end

    local frame, now = channel.incoming, os.time()
    if
        not frame
        or not channel.connected
        or intent.token ~= channel.connected
        or frame.token ~= channel.connected
        or frame.session ~= life.session
        or channel.reportedSession ~= life.session
        or frame.seq > life.sequence
        or frame.seq < (orders.lastExplicit[intent.team] or 1)
        or frame.stamp > now
        or now - frame.stamp > 1
    then
        return
    end
    local team = coordination.teams[intent.team]
    local choice = frame.stacks[team]
    if not choice then return end
    local replacement = stackStyles[choice.style]
    local fields = string.format(
        ",\"source\":\"mod\",\"team\":\"%s\",\"style\":\"%s\",\"priorCount\":%d,\"probability\":%s,\"predictionSeq\":%d",
        team,
        choice.style,
        choice.count,
        helpers.number(choice.probability),
        frame.seq
    )
    -- Redispatch would duplicate the Auto command
    local ok, changed = pcall(function()
        style:set(replacement)
        return style:get() == replacement
    end)
    if not ok or not changed then
        if not ok then
            pcall(function()
                if style:get() == replacement then style:set(0) end
            end)
        end
        stackNote("style argument write unconfirmed") --@debug
        return
    end
    orders.appliedFrame = intent.frame
    telemetry.emit("stackPreferenceApplied", fields)
    intent.seq, intent.style = life.sequence, choice.style
    orders.appliedStacks[intent.team] = intent
end

pending.GiveStackUpCommand = function(...)
    if not IsInGameThread() or life.loading or not helpers.active() then return end
    local ok, err = pcall(applyStack, ...)
    if not ok then stackNote("style override failed", tostring(err):sub(1, 240)) end --@debug
end
ensureHooks(0)

return {
    ensureHooks = ensureHooks,
    stackStyles = stackStyles,
}
