local life = require("core/session")
local channel, displayState, orders = life.channel, life.display, life.orders
local UEHelpers = require("UEHelpers")
local helpers = require("core/helpers")
local metrics = require("core/telemetry").metrics
local morale = require("ui/morale")
local edits = require("npc/restoration").edits

local overlayKey, visibleKey = "HumanFactor.DeveloperPanel", "HumanFactor.OverlayVisible"
displayState.overlayOn = ModRef:GetSharedVariable(visibleKey) ~= false

local mint = { R = 0.30, G = 0.91, B = 0.72, A = 1 }
local amber = { R = 1, G = 0.64, B = 0.24, A = 1 }
local blue = { R = 0.40, G = 0.76, B = 1, A = 1 }
local white = { R = 0.91, G = 0.95, B = 1, A = 1 }
local muted = { R = 0.60, G = 0.72, B = 0.83, A = 1 }
local rows = {
    "title",
    "session",
    "link",
    "counts",
    "rates",
    "totals",
    "warning",
    "identity",
    "native",
    "activity",
    "work",
    "model",
    "affect",
    "arousal",
    "context",
    "stimulus",
    "learning",
    "behavior",
    "proposal",
    "readback",
    "follow",
}
local headings =
    { identity = true, model = true, stimulus = true, learning = true, behavior = true }

local function detachPanel()
    local panel = displayState.panel
    displayState.inspect, displayState.panel = nil, nil
    if not panel then return end
    local function remove()
        if panel.root:IsValid() then panel.root:RemoveFromParent() end
        if ModRef:GetSharedVariable(overlayKey) == panel.name then
            ModRef:SetSharedVariable(overlayKey, nil)
        end
    end
    if IsInGameThread and not IsInGameThread() then
        ExecuteInGameThread(function() pcall(remove) end)
    else
        pcall(remove)
    end
end

local function attachPanel(hud)
    local tree, canvas = hud.WidgetTree, hud.CanvasPanel_Main
    assert(tree:IsValid() and canvas:IsValid(), "HUD canvas unavailable")
    local old = ModRef:GetSharedVariable(overlayKey)
    if old then
        for i = canvas:GetChildrenCount() - 1, 0, -1 do
            local child = canvas:GetChildAt(i)
            if child:IsValid() and child:GetFullName() == old then child:RemoveFromParent() end
        end
    end
    local function widget(name)
        local class = StaticFindObject("/Script/UMG." .. name)
        assert(class:IsValid(), name .. " unavailable")
        local item = StaticConstructObject(class, tree)
        assert(item:IsValid(), name .. " construction failed")
        return item
    end
    local root, card, box = widget("ScaleBox"), widget("Border"), widget("VerticalBox")
    root:SetVisibility(3) -- HitTestInvisible keeps children from intercepting input
    root:SetStretch(2)
    root:SetStretchDirection(1)
    local alignment = root:SetContent(card)
    assert(alignment:IsValid())
    alignment:SetHorizontalAlignment(1)
    alignment:SetVerticalAlignment(1)
    card:SetBrushColor({ R = 0.007, G = 0.014, B = 0.025, A = 0.82 })
    card:SetPadding({ Left = 13, Top = 10, Right = 13, Bottom = 10 })
    assert(card:SetContent(box):IsValid())
    local panel =
        { root = root, hud = hud, session = life.session, name = root:GetFullName(), labels = {} }
    for _, key in ipairs(rows) do
        local label = widget("TextBlock")
        pcall(function() label.Font.Size = key == "title" and 13 or 11 end)
        if key == "title" then label:SetMinDesiredWidth(335) end
        local slot = box:AddChildToVerticalBox(label)
        assert(slot:IsValid())
        if headings[key] then slot:SetPadding({ Left = 0, Top = 6, Right = 0, Bottom = 0 }) end
        panel.labels[key] = { label = label }
        if key == "arousal" then
            local track, bar = widget("SizeBox"), widget("ProgressBar")
            track:SetHeightOverride(4)
            assert(track:SetContent(bar):IsValid() and box:AddChildToVerticalBox(track):IsValid())
            panel.track, panel.bar = track, bar
        end
    end
    displayState.panel = panel
    local slot = canvas:AddChildToCanvas(root)
    assert(slot:IsValid())
    ModRef:SetSharedVariable(overlayKey, panel.name)
    slot:SetAnchors({ Minimum = { X = 0.015, Y = 0.12 }, Maximum = { X = 0.27, Y = 0.81 } })
    slot:SetOffsets({ Left = 0, Top = 0, Right = 0, Bottom = 0 })
    slot:SetZOrder(100)
    return panel
end

local function writeLabel(row, text, color)
    local label = row.label
    assert(label:IsValid())
    if row.text ~= text then
        if row.text == nil or (row.text == "") ~= (text == "") then
            label:SetVisibility(text == "" and 1 or 3)
        end
        if text ~= "" then label:SetText(FText(text)) end
        row.text = text
    end
    if text ~= "" and row.color ~= color then
        pcall(function() label:SetColorAndOpacity({ SpecifiedColor = color, ColorUseRule = 0 }) end)
        row.color = color
    end
end

local function draw(panel, lines, arousal)
    for _, key in ipairs(rows) do
        local line = lines[key]
        writeLabel(panel.labels[key], line and line[1] or "", line and line[2] or white)
    end
    local level = tonumber(arousal)
    local value = helpers.finite(level) and level >= 0 and level <= 1 and level or false
    if panel.value ~= value then
        assert(panel.track:IsValid() and panel.bar:IsValid())
        panel.track:SetVisibility(value and 3 or 1)
        if value then
            panel.bar:SetPercent(value)
            panel.bar:SetFillColorAndOpacity(value == 1 and amber or blue)
        end
        panel.value = value
    end
end

local function owner(hud, address)
    if
        not helpers.inWorld(hud, address)
        or hud:HasAnyFlags(helpers.templates)
        or not hud:IsVisible()
        or not (hud:IsInViewport() or hud:GetParent():IsValid())
    then
        return
    end
    local controller = hud:GetOwningPlayer()
    if not helpers.inWorld(controller, address) or controller:IsLocalPlayerController() ~= true then
        return
    end
    local character = hud.PlayerCharacter
    if character and character:IsValid() and not helpers.same(character, controller.Pawn) then
        return
    end
    if hud.WidgetTree:IsValid() and hud.CanvasPanel_Main:IsValid() then return controller end
end

local function getPanel(world, address)
    local panel = displayState.panel
    if panel then
        local controller = helpers.attempt(owner, panel.hud, address)
        if
            controller
            and panel.session == life.session
            and panel.root:IsValid()
            and helpers.same(panel.root:GetParent(), panel.hud.CanvasPanel_Main)
        then
            return panel, controller
        end
        detachPanel()
    end
    local hud = helpers.attempt(function()
        local mode = world.AuthorityGameMode
        if mode and mode:IsValid() then return mode.CharacterHUD end
    end)
    local controller = helpers.attempt(owner, hud, address)
    if controller then return attachPanel(hud), controller end
    if displayState.waiting == life.session and os.time() < displayState.retry then return end
    displayState.waiting, displayState.retry = life.session, os.time() + 2
    for _, candidate in ipairs(FindAllOf("W_HumanCharacter_HUD_V2_C") or {}) do
        controller = helpers.attempt(owner, candidate, address)
        if controller then
            displayState.waiting = nil
            return attachPanel(candidate), controller
        end
    end
end

local function visibleTarget(controller, address)
    local pawn, camera = controller.Pawn, controller.PlayerCameraManager
    if
        not helpers.inWorld(pawn, address)
        or not helpers.inWorld(camera, address)
        or pawn:IsDeadOrUnconscious() ~= false
        or not helpers.same(controller:GetViewTarget(), pawn)
    then
        return
    end
    local origin = camera:GetCameraLocation()
    local direction = UEHelpers.GetKismetMathLibrary():GetForwardVector(camera:GetCameraRotation())
    local endpoint = {
        X = origin.X + direction.X * 3000,
        Y = origin.Y + direction.Y * 3000,
        Z = origin.Z + direction.Z * 3000,
    }
    local hit, clear = {}, { R = 0, G = 0, B = 0, A = 0 }
    if
        UEHelpers.GetKismetSystemLibrary()
                :LineTraceSingle(
                    pawn,
                    origin,
                    endpoint,
                    0,
                    false,
                    {},
                    0,
                    hit,
                    true,
                    clear,
                    clear,
                    0
                )
            ~= true
        or hit.bBlockingHit ~= true
        or hit.bStartPenetrating == true
    then
        return
    end
    local actor = hit.HitObjectHandle.Actor:Get()
    if
        not helpers.inWorld(actor, address)
        or actor.bHidden ~= false
        or actor:WasRecentlyRendered(0.2) ~= true
        or controller:LineOfSightTo(actor, origin, false) ~= true
    then
        return
    end
    local npc = life.ids[helpers.pawnKey(actor)]
    local entry = npc and life.previous[npc.id]
    if
        entry
        and entry.npc == npc
        and helpers.same(entry.pawn, actor)
        and helpers.inWorld(entry.controller, address)
        and helpers.possesses(entry.controller, actor)
    then
        return entry
    end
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

local function diagnostics(id)
    local data = {}
    if HFDevelopmentFrame then
        local raw = helpers.attempt(HFDevelopmentFrame, id or 0)
        if type(raw) == "string" and #raw < 4096 then
            for k, v in raw:gmatch("(%a+)=([^\r\n]+)") do
                data[k] = v
            end
        end
        if data.session ~= life.session or tonumber(data.seq) ~= life.sequence then return {} end
    end
    return data
end

local function rates(panel, data)
    local now, scans, ticks = tonumber(data.time), tonumber(data.scans), tonumber(data.ticks)
    if not now or not scans or not ticks or not life.enabled then
        panel.start, panel.rates = nil, nil
        return "-"
    end
    if not panel.start or now - panel.start >= 4 then
        if panel.start then
            local dt = now - panel.start
            panel.rates = string.format(
                "%.1f / %.2f Hz",
                (scans - panel.scans) / dt,
                (ticks - panel.ticks) / dt
            )
        end
        panel.start, panel.scans, panel.ticks = now, scans, ticks
    end
    return panel.rates or "sampling"
end

local function compact(text, size)
    if not text or text == "" then return "-" end
    local value = tostring(text):gsub("%c", " ")
    local stop = utf8 and utf8.offset(value, size + 1)
    return stop and value:sub(1, stop - 1) .. "..." or value
end

local function number(value)
    return helpers.finite(value) and string.format("%.2f", value) or "-"
end

local function flag(value)
    if value == true then return "yes" end
    return value == false and "no" or "-"
end

local function summary(panel, data, synced, targeting)
    local enabled = life.enabled
    local census = enabled and displayState.census
    local mode = channel.adaptive and "Adaptive" or "Shadow"
    if synced then panel.connected = true end
    local connection = not enabled and "paused"
        or not metrics.ready and "submission failed"
        or synced and "connected"
        or channel.incoming and "stale"
        or panel.connected and "offline"
        or data.session and "initialized"
        or "awaiting frame"
    local recording = not enabled and "paused"
        or HFDevelopmentFrame and (data.trace or "-")
        or metrics.ready and "JSONL"
        or "failed"
    local active = { civilian = 0, suspect = 0, squad = 0, trailer = 0, other = 0 }
    local linked, total = 0, 0
    local missing, checked = 0, 0
    local warning
    if census then
        for _, entry in pairs(life.previous) do
            local npc, stage = entry.npc, entry.stage
            if stage and stage ~= "inactive" and stage ~= "surrendered" and stage ~= "unknown" then
                local kind = npc.role == "swat" and (npc.officerKind or "other") or npc.role
                active[kind] = active[kind] + 1
            end
            total = total + 1
            local status = entry.moraleStatus
            if npc.role ~= "swat" and status then
                checked = checked + 1
                if status ~= "available" then
                    missing = missing + 1
                    local role = npc.role:gsub("^%l", string.upper)
                    warning = string.format("Morale %s: %s #%d", status, role, npc.id)
                end
            end
            if synced and npc.shadow and npc.shadow.frameSeq == channel.incoming.seq then
                linked = linked + 1
            end
        end
    end
    local integration = not census and "-"
        or total == 0 and "no NPCs"
        or string.format("%d/%d linked", linked, total)
    if missing > 1 then
        warning = string.format("Morale incomplete: %d/%d NPCs", missing, checked)
    end
    local alert = not targeting and "Camera trace unavailable"
        or enabled and not census and "Incomplete scan"
        or data.trace == "write failed" and "Recording failed"
        or orders.orderHooks == false and "Command hooks unavailable"
        or warning
        or enabled and displayState.issue
        or (tonumber(data.dropped) or 0) > 0 and ("Dropped records  " .. data.dropped)
        or HFDevelopmentFrame and not data.session and "Diagnostics unavailable"
    local mission = (life.worldName or ""):match("%.([%w_]+)") or "-"
    mission =
        mission:gsub("^RoN_", ""):gsub("_BarricadedSuspects", ""):gsub("_Core$", ""):gsub("_", " ")
    if not panel.checked or os.time() - panel.checked >= 5 then
        panel.difficulty, panel.checked = helpers.attempt(difficulty), os.time()
    end
    return {
        title = { "HUMAN FACTOR   /   DEV  0.1.0      " .. mode, blue },
        session = {
            compact(mission, 26) .. "     Difficulty  " .. compact(panel.difficulty, 12),
            muted,
        },
        link = {
            "Semblance  " .. connection .. "     " .. integration,
            synced and linked > 0 and mint or amber,
        },
        counts = {
            census
                    and string.format(
                        "Active  %d suspect%s  %d civilian%s  %d squad  %d trailer%s%s",
                        active.suspect,
                        active.suspect == 1 and "" or "s",
                        active.civilian,
                        active.civilian == 1 and "" or "s",
                        active.squad,
                        active.trailer,
                        active.trailer == 1 and "" or "s",
                        active.other > 0 and ("  " .. active.other .. " other") or ""
                    )
                or "Active NPCs    -",
        },
        rates = {
            "Scan / sim  "
                .. rates(panel, data)
                .. "     JSONL  "
                .. recording
                .. "\nEvent "
                .. (data.cost or "-")
                .. " ms    HUD "
                .. (data.hud or "-")
                .. " ms    Learned "
                .. (data.learned or "-"),
            muted,
        },
        totals = {
            string.format(
                "Proposed  %s     Tried  %d     Confirmed  %d",
                data.proposals or "-",
                metrics.attempts,
                metrics.applied
            ),
        },
        warning = alert and { compact(alert, 43), amber } or nil,
    }
end

local function officer(npc)
    local job, duty = orders.sweep, npc.duty or {}
    local t = job and job.task
    local precedence = orders.menuOpen and "menu open"
        or job and job.cancel and "cancelled"
        or orders.lastCommand and string.format("%.1fs ago", life.gameSeconds - orders.lastCommand)
        or "-"
    local work = job and ((job.automatic and "Auto  " or "Assist  ") .. (job.phase or "-"))
        or "Assist idle"
    local lines = {
        work .. "     Command  " .. precedence,
        "Move  "
            .. (npc.work or "-")
            .. "     Duty  "
            .. (job and duty.state or "-")
            .. "     "
            .. (duty.specialty or "-"),
    }
    if t then
        lines[#lines + 1] = string.format(
            "Team  %s    Pick #%s    Owner %s    Try %s",
            t.kind,
            job.preferred or "-",
            t.owner == npc.id and "self" or t.owner and ("#" .. t.owner) or "-",
            t.tries or "-"
        )
        lines[#lines + 1] = string.format(
            "Range %s cm    Blocks %s    Learned pick %s",
            number(job.distance),
            t.failures or "-",
            flag(job.learningChanged)
        )
    end
    if job and job.recovery then lines[#lines + 1] = "Recovery  " .. compact(job.recovery, 30) end
    if job and job.unsupported and next(job.unsupported) then
        lines[#lines + 1] = "Unsupported  " .. next(job.unsupported)
    end
    local ledger = orders.coordinator and orders.coordinator.tasks
    local last
    for _, task in pairs(ledger and ledger.entries or {}) do
        if
            task.lastOwner == npc.id
            and task.previous
            and (not last or task.previous > last.previous)
        then
            last = task
        end
    end
    if last and last ~= t then
        local retry = last.state == "deferred"
                and string.format("   Retry %.0fs", math.max(0, last.ready - life.gameSeconds))
            or ""
        lines[#lines + 1] = compact(last.kind .. " / " .. last.state .. " / " .. last.reason, 36)
            .. retry
    end
    lines[#lines + 1] = string.format(
        "Verified  %s     Interrupted  %s",
        duty.completed or "-",
        duty.interrupted or "-"
    )
    if npc.lastActivity then lines[#lines + 1] = "Prior  " .. compact(npc.lastActivity, 37) end
    return table.concat(lines, "\n")
end

local function psychology(lines, data, state)
    if not data.profile then
        lines.model = {
            data.text or state and ("Semblance  " .. state.profile .. "    Valence " .. number(
                state.valence
            ) .. "    Arousal " .. number(state.arousal)) or "Semblance    unavailable",
            muted,
        }
        return state and state.arousal
    end
    lines.model = {
        string.format(
            "%s    %s %s    Resilience %s",
            data.profile,
            data.weaponSkill and "Skill" or "Practice",
            data.weaponSkill or data.practice or "-",
            data.resilience or "-"
        ),
        blue,
    }
    lines.affect = {
        string.format(
            "Agency %s    Affiliation %s    Caution %s\nFear  %s     Anger  %s     Distress  %s\nValence  %s     Composure  %s",
            data.agency or "-",
            data.affiliation or "-",
            data.caution or "-",
            data.fear or "-",
            data.anger or "-",
            data.distress or "-",
            data.valence or "-",
            data.calm or "-"
        ),
    }
    lines.arousal = {
        "Arousal  " .. (data.arousal or "-") .. "     Sustained demand  " .. (data.demand or "-"),
        data.arousal == "1.000" and amber or blue,
    }
    lines.context = {
        string.format(
            "Control  %s     Uncertainty  %s     Familiar  %s\nAdversity  %s     Pressure  %s     Social  %s",
            data.control or "-",
            data.uncertainty or "-",
            data.familiarity or "-",
            data.memory or "-",
            data.pressure or "-",
            data.social or "-"
        ),
    }
    local saturated = data.saturated == "true"
    lines.stimulus = {
        data.cue
                and string.format(
                    "Impulse   %s    %ss ago\nInput %s   Gain %s   Weight %s   Sens %s\nPre %s    Post %s    %s  %s/%s",
                    compact(data.cue, 21),
                    data.age or "-",
                    data.input or "-",
                    data.gain or "-",
                    data.weight or "-",
                    data.sensitivity or "-",
                    data.recovered or "-",
                    data.result or "-",
                    saturated and "SATURATED" or "Ceiling hits",
                    data.hits or "-",
                    data.window or "-"
                )
            or "Impulse    -",
        saturated and amber or muted,
    }
    lines.learning = {
        data.expectation
                and string.format(
                    "Learned   %s\nP  %s    Uncertainty  %s    Evidence  %s\nLast #%s   %s   %s\nPredicted  %s     Linked update  %s",
                    compact(data.expectation, 34),
                    data.probability or "-",
                    data.spread or "-",
                    data.support or "-",
                    data.observation or "-",
                    compact(data.last, 26),
                    data.outcome or "-",
                    data.prediction or "-",
                    data.origin ~= "0" and data.origin or "-"
                )
            or "Learning    -",
        blue,
    }
    lines.behavior = {
        (data.cooperate and string.format(
            "Cooperate %s    Hesitate %s    Withdraw %s\n",
            data.cooperate,
            data.hesitate or "-",
            data.withdraw or "-"
        ) or "") .. "C live     Offline only   A/B memory   B/C learning",
        muted,
    }
    return data.arousal
end

local function action(text)
    if not text then return "-" end
    return text:gsub("TurnDegreesPerSecond", "Turn deg/s")
        :gsub("RequiredTimeTrackingTarget", "Track time")
        :gsub("CivilianCowerActivityDuration", "Cower")
        :gsub("FocusTurnSpeed", "Focus turn")
        :gsub("%s+", " ")
end

local function character(lines, entry, synced, data)
    local npc = entry.npc
    local body = npc.condition or {}
    local eligibility = npc.role == "swat" and npc.officerKind ~= "squad" and "observe only"
        or npc.protected and "protected"
        or npc.manual and "manual trial"
        or entry.eligible and "eligible"
        or entry.stage == "unknown" and "unverified"
        or entry.eligible == false and "ineligible"
        or "-"
    lines.identity = {
        string.format(
            "%s  #%d     %s     %s",
            npc.role:upper(),
            npc.id,
            compact(npc.officerKind or npc.assetName or npc.assetLabel, 22),
            eligibility
        ),
        blue,
    }
    local moraleText = ""
    if npc.role ~= "swat" then
        moraleText = "     Morale  "
            .. (
                entry.morale == nil and compact(entry.moraleReason or "unknown", 26)
                or number(entry.morale)
            )
    end
    lines.native = {
        string.format(
            "%s    %s    Health %s/%s    Injury %s\nStress  %s%s     Sight  %s",
            entry.stage or "-",
            body.state or "-",
            body.health and string.format("%.4g", body.health) or "-",
            body.maximum and string.format("%.4g", body.maximum) or "-",
            flag(body.injured),
            number(entry.stress),
            moraleText,
            flag(npc.inSight)
        ),
    }
    if npc.role == "swat" then
        local duty = npc.officerKind == "squad" and officer(npc) or "Native duties"
        local sight = npc.sightError and compact(npc.sightError, 32)
            or npc.perception
            or "not sampled"
        lines.activity =
            { "Activity  " .. compact(helpers.attempt(morale.activity, entry), 36), muted }
        lines.work = {
            "Vision  " .. sight .. "\n" .. duty,
            (npc.sightError or npc.work == "stalled") and amber or white,
        }
    else
        lines.activity =
            { "Owned  " .. compact(npc.task or helpers.attempt(morale.activity, entry), 37), muted }
        local surrendered = helpers.attempt(function() return entry.pawn:IsSurrendered() end)
        lines.work = {
            "Surrender  "
                .. flag(surrendered)
                .. "     Hesitating  "
                .. flag(npc.hesitating)
                .. "     Down  "
                .. (body.upright and "no" or body.down and "yes" or "-")
                .. (
                    npc.noActions and "\nActions unavailable  /  " .. compact(npc.noActions, 23)
                    or ""
                ),
        }
    end
    local state = synced and npc.shadow
    if not synced or tonumber(data.id) ~= npc.id or data.role ~= npc.role then data = {} end
    local legacy = state and channel.incoming.diagnostic
    if not HFDevelopmentFrame and legacy and legacy.id == npc.id and legacy.text ~= "" then
        data.text = legacy.text
    end
    local value = psychology(lines, data, state)
    local proposal = state
            and state.turn
            and string.format(
                "Turn %+d%%    Settle %+d%%    Track %+d%%",
                state.turn,
                state.settle,
                state.tracking
            )
        or state
            and state.decision
            and string.format(
                "Face %s    Pause %s ms    Will %s",
                helpers.faces[state.face] or "-",
                state.pause or "-",
                number(state.willingness)
            )
    lines.proposal = {
        "Plan  " .. (proposal or "-") .. "\nLast proposed  " .. compact(action(npc.proposal), 32),
        amber,
    }
    local attempt = npc.failed and "Attempt  " .. compact(action(npc.failed), 36) .. "\n" or ""
    lines.readback = {
        attempt
            .. (npc.failed and "Last confirmed  " or "Attempt / readback  ")
            .. compact(action(npc.applied), 36),
        npc.failed and amber or npc.applied and mint or muted,
    }
    lines.follow = { "Follow-up  " .. compact(action(data.follow), 36), muted }
    if npc.role == "suspect" and (state and state.combatTiming or npc.coneReason) then
        local planned = state and state.cone and string.format("+%d%%", state.cone) or "vanilla"
        lines.proposal = { "Aim cone  " .. planned .. "\n" .. (proposal or "-"), amber }
        local changes = edits.responses[npc]
        local shot = changes and changes.HFShotConeScale
        if shot then
            lines.readback = {
                string.format(
                    "Base %.3fx    Applied %.3fx    Read %s",
                    shot.base,
                    shot.value,
                    helpers.display(npc.coneRead)
                ),
                mint,
            }
            lines.follow = {
                (shot.persisted and "Held" or "Checking") .. "   " .. shot.samples .. " samples",
                muted,
            }
        else
            lines.follow = {
                "Aim cone  "
                    .. (not channel.adaptive and "shadow" or npc.coneReason or "native")
                    .. "    Read "
                    .. helpers.display(npc.coneRead),
                muted,
            }
        end
    end
    return value
end

local function updatePanel()
    displayState.inspect = nil
    local world = UEHelpers.GetWorld()
    local key, address = helpers.worldKey(world)
    if not key or key ~= life.current then return detachPanel() end
    local panel, controller = getPanel(world, address)
    if not panel then return end
    local ok, entry = true, nil
    if life.enabled and displayState.census then
        ok, entry = pcall(visibleTarget, controller, address)
        if not ok then entry = nil end
    end
    displayState.inspect = entry and entry.npc.id
    local frame, now = channel.incoming, os.time()
    local synced = life.enabled
        and metrics.ready
        and frame
        and frame.stamp <= now
        and now - frame.stamp <= 3
        and frame.token == channel.connected
        and frame.session == life.session
        and frame.seq <= life.sequence
    local data = diagnostics(displayState.inspect)
    local lines = summary(panel, data, synced, ok)
    local value
    if entry then value = character(lines, entry, synced, data) end
    draw(panel, lines, value)
    if HFHealth then HFHealth("hud") end
end

local function refreshOverlay()
    if not displayState.overlayOn then return end
    if HFHealth then HFHealth("hudStart") end
    local ok, err = pcall(updatePanel)
    if ok then return end
    detachPanel()
    err = tostring(err)
    if metrics.reported.overlay ~= err then
        metrics.reported.overlay = err
        if HFHealth then HFHealth("hudError " .. err:sub(1, 160)) end
        print("[Human Factor] Overlay retry: " .. err .. "\n")
    end
end

local function toggle()
    displayState.overlayOn = not displayState.overlayOn
    ModRef:SetSharedVariable(visibleKey, displayState.overlayOn)
    if displayState.overlayOn then
        refreshOverlay()
    else
        detachPanel()
    end
end

ModRef.OnUnload = function()
    displayState.overlayOn = false
    detachPanel()
end

return { detachPanel = detachPanel, refreshOverlay = refreshOverlay, toggle = toggle }
