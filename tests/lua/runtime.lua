local scenario, fixtures = ...
if scenario == "combat" then
    local env, loaded, session, bridge =
        fixtures.env, fixtures.loaded, fixtures.session, fixtures.bridge
    local emit, suspect = fixtures.emit, fixtures.suspect
    local function mock(address)
        return setmetatable({
            GetAddress = function() return address end,
            GetFullName = function() return "mock" end,
            IsValid = function() return true end,
        }, {
            __index = function(_, key)
                if key:match("^Is") or key == "HasAnyFlags" then
                    return function() return false end
                end
            end,
        })
    end
    local c, p, a, move = mock(10), mock(11), mock(12), mock(13)
    c.Pawn, c.CurrentActivity, c.bStopDecisionMaking = p, move, false
    c.GetCombatActivity, c.IsSuspect = function() return a end, function() return true end
    p.Controller, p.bActionsLocked, p.bForceFiringEnabled, p.bIsFleeing = c, false, false, false
    p.bIsPlayingSurrenderAnim, p.bIsPairedInteractionPlaying, p.IsActiveForCombat =
        false, false, c.IsSuspect
    p.FocusTurnSpeed, p.TurnDegreesPerSecond = 10, 80
    a.CombatMoveActivity, a.CurrentScriptedFireAt, a.CurrentScriptedLookAt =
        move, { TimeRemaining = 0, bOverrideTargetedEnemy = false }, { TimeRemaining = 0 }
    a.IsA, c.IsA, p.IsA = c.IsSuspect, c.IsSuspect, c.IsSuspect
    for _, activity in ipairs({ a, move }) do
        activity.GetActivityStatus = function() return 2 end
        activity.GetOwningController, activity.GetCharacter =
            function() return c end, function() return p end
    end
    local world, gun = mock(14), mock(15)
    world.GameState = mock(16)
    session.current = loaded["core/helpers"].worldKey(world)
    a.HFShotConeScale = 1
    local registered = false
    local find = env.StaticFindObject
    env.HFCombatLayout = c.IsSuspect
    local ready = false
    env.PropertyTypes = { FloatProperty = {} }
    env.StaticFindObject = function(path)
        assert(path == "/Script/ReadyOrNot.BaseCombatActivity")
        if not ready then return end
        return {
            ForEachProperty = function(_, fn)
                fn({
                    GetFName = function()
                        return { ToString = function() return "CoverLandmarkEvaluationCooldown" end }
                    end,
                    GetOffset_Internal = function() return 0x344 end,
                })
            end,
        }
    end
    env.RegisterCustomProperty = function(prop)
        assert(
            not registered
                and prop.Name == "HFShotConeScale"
                and prop.OffsetInternal == 0x340
                and prop.Type == env.PropertyTypes.FloatProperty
                and prop.BelongsToClass == "/Script/ReadyOrNot.BaseCombatActivity"
        )
        registered = true
    end
    loaded["npc/interventions"].recoverResponse(c, p, suspect)
    assert(not registered)
    ready = true
    c.GetWorld = function() return world end
    p.GetWorld, gun.GetWorld = c.GetWorld, c.GetWorld
    p.GetEquippedWeapon = function() return gun end
    gun.IsA, gun.GetOwner = c.IsSuspect, a.GetCharacter
    suspect.eligible = true
    assert(loaded["npc/eligibility"].encounterStage(c, p) == "combat")
    emit("encounter", ",\"id\":3,\"role\":\"suspect\",\"stage\":\"combat\",\"eligible\":true")
    for t = 1, 61, 2 do
        session.gameSeconds = t
        emit("shadowTick", ",\"stages\":{\"3\":\"combat\"},\"eligibleIds\":[3]")
    end
    bridge.shadowPoll()
    local edits = loaded["npc/interventions"]
    assert(suspect.shadow.combatTiming and suspect.shadow.turn <= -6)
    assert(suspect.shadow.cone and suspect.shadow.cone >= 3)
    assert(edits.responsiveness(c, p, suspect) and suspect.influenced)
    assert(
        registered
            and a.HFShotConeScale > 1
            and a.HFShotConeScale < 1.101
            and gun.HFShotConeScale == nil
    )
    assert(
        math.abs(p.FocusTurnSpeed - 9.4) < 0.00001
            and math.abs(p.TurnDegreesPerSecond - 75.2) < 0.00001
    )
    edits.clearResponse(suspect)
    assert(p.FocusTurnSpeed == 10 and p.TurnDegreesPerSecond == 80 and a.HFShotConeScale == 1)
    local function apply()
        if not edits.responsiveness(c, p, suspect) then edits.clearResponse(suspect) end
        return a.HFShotConeScale
    end
    suspect.shadow.cone = 45
    session.channel.adaptive = false
    assert(apply() == 1)
    session.channel.adaptive = true
    p.IsPlayerControlled = c.IsSuspect
    assert(apply() == 1)
    p.IsPlayerControlled = nil
    c.IsSWAT = c.IsSuspect
    assert(apply() == 1)
    c.IsSWAT = nil
    c.GetAwarenessState = function() return 2 end
    a.HasAnyFlags = c.IsSuspect
    assert(apply() == 1)
    a.HasAnyFlags = nil
    local first = apply()
    assert(math.abs(first - 1.1) < 0.00001)
    for _ = 1, 40 do
        assert(apply() == first)
    end
    for _ = 1, 10 do
        session.gameSeconds = session.gameSeconds + 0.5
        apply()
    end
    assert(math.abs(apply() - 1.45) < 0.00001)
    local enemy, tracker = mock(20), mock(21)
    enemy.GetWorld = c.GetWorld
    p.GetVelocity = function() return { X = 0, Y = 0 } end
    enemy.GetVelocity = p.GetVelocity
    enemy.K2_GetActorLocation = function() return { X = 1000, Y = 0, Z = 0 } end
    tracker.GetTrackedTarget = function() return enemy end
    tracker.bCanSeeTarget, tracker.GetOwner = true, a.GetOwningController
    tracker.bHasLOSToTarget = true
    local officers = { [20] = enemy }
    session.sightCache = { [10] = { pawn = p, officers = officers } }
    c.TargetingComponent = tracker
    gun.GetClass = function()
        return {
            GetFName = function()
                return { ToString = function() return "gun" end }
            end,
        }
    end
    gun.SpreadPattern = { Pitch = 0, Yaw = 0 }
    p.TimeSinceLastShot = 1
    p.CachedHitScanResult =
        { TraceStart = { X = 0, Y = 0, Z = 0 }, TraceEnd = { X = 1000, Y = 0, Z = 0 } }
    local function sample()
        return loaded["npc/sampling"](
            { [3] = { npc = suspect, pawn = p, controller = c, stage = "combat", eligible = true } },
            { [3] = c },
            session.gameSeconds,
            true,
            false
        )
    end
    assert(not sample():find("aimErrorDeg"))
    p.TimeSinceLastShot = 0.15
    p.CachedHitScanResult.TraceEnd.Y = 1000
    session.gameSeconds = session.gameSeconds + 1
    local result = sample()
    if arg[2] == "1" then
        assert(
            result:find("\"aimErrorDeg\":45", 1, true) and result:find("\"shotConeSeq\":", 1, true)
        )
    else
        assert(not result:find("combatNative"))
    end
    assert(not sample():find("aimErrorDeg"))
    c.TargetingComponent = nil
    suspect.shadow.cone = 0
    for i = 1, 5 do
        session.gameSeconds = session.gameSeconds + 1
        assert(math.abs(apply() - math.max(1, 1.45 - 0.10 * i)) < 0.00001)
    end
    c.TargetingComponent = tracker
    tracker.LastKnownTrackingTime, tracker.TimeSinceLastSeenTarget = 9, 0
    tracker.RequiredTimeTrackingTarget, tracker.TimeTrackingTarget = 0.2, 1
    local distance, speed, facing, reads = 1000, 0, 1, 0
    p.K2_GetActorLocation = function() return { X = 0, Y = 0 } end
    p.GetActorForwardVector = function() return { X = facing, Y = 0 } end
    enemy.K2_GetActorLocation = function()
        reads = reads + 1
        return { X = distance, Y = 0, Z = 0 }
    end
    enemy.GetVelocity = function()
        reads = reads + 1
        return { X = 0, Y = speed }
    end
    local function poll(expected)
        session.gameSeconds = session.gameSeconds + 0.5
        local scale = apply()
        assert(scale >= 1 and scale <= 1.60001)
        if expected then assert(math.abs(scale - expected) < 0.00001, scale) end
        return scale
    end
    p.bIsMoving, p.bAimingAtTarget = false, true
    poll(1)
    facing = -1
    poll(1.1)
    poll(1.2)
    facing = 1
    poll(1.1)
    poll(1)
    tracker.TimeTrackingTarget = 0
    poll(1.1)
    officers[22] = mock(22)
    poll(1.2)
    officers[22] = nil
    p.bHasEverShot, p.TimeSinceLastShot, gun.FirstShotResetTime = true, 0.1, 0.4
    poll(1.15)
    p.TimeSinceLastShot = 0.5
    poll(1.1)
    tracker.TimeTrackingTarget = 2
    poll(1)
    p.bIsMoving = true
    poll(1)
    p.bIsMoving = false
    poll(1.1)
    poll(1)
    speed, distance = 230, 3000
    local far = poll()
    distance = 500
    local near = poll()
    assert(near > far and far > 1)
    speed = 0
    poll(1)
    p.SuppressionAmount = 1
    poll(1.1)
    poll(1.15)
    poll(1.15)
    p.SuppressionAmount = 0
    poll(1.05)
    poll(1)
    local before = reads
    tracker.bHasLOSToTarget = false
    poll(1.1)
    poll(1.2)
    tracker.TimeSinceLastSeenTarget = 90
    poll(1.3)
    poll(1.4)
    poll(1.4)
    sample()
    tracker.bHasLOSToTarget, tracker.bCanSeeTarget = true, false
    poll(1.4)
    tracker.bCanSeeTarget, officers[20] = true, nil
    for _ = 1, 4 do
        poll()
    end
    poll(1)
    assert(reads == before and reads > 0)
    officers[20] = enemy
    enemy.GetWorld = function() return mock(23) end
    poll(1)
    assert(reads == before)
    enemy.GetWorld = c.GetWorld
    poll(1)
    assert(reads > before)
    local velocity = enemy.GetVelocity
    enemy.GetVelocity = function() error("unavailable") end
    p.SuppressionAmount = 1
    poll(1.1)
    poll(1.15)
    assert(loaded["core/telemetry"].metrics.reported["failed target traverse"])
    enemy.GetVelocity = velocity
    edits.clearResponse(suspect)
    suspect.shadow.cone, p.SuppressionAmount = 60, 1
    for _ = 1, 8 do
        poll()
    end
    poll(1.6)
    local hard = mock(31)
    hard.OwningCombatActivity = a
    a.HardCoverCombatMove, a.CoverLandmarkEvaluationCooldown = hard, 2
    c.GetActivityQueueCount = function() return 0 end
    suspect.shadow.factor = 0.25
    poll(1.6)
    poll(1.6)
    assert(a.CoverLandmarkEvaluationCooldown == 2)
    c.CurrentActivity, a.CombatMoveActivity = a, nil
    poll(1.6)
    assert(a.CoverLandmarkEvaluationCooldown == 2)
    poll(1.6)
    assert(math.abs(a.CoverLandmarkEvaluationCooldown - 1.88) < 1e-5)
    p.CurrentCoverLandmarkInUse = mock(32)
    poll(1.6)
    assert(a.CoverLandmarkEvaluationCooldown == 2)
    p.CurrentCoverLandmarkInUse = nil
    c.GetActivityQueueCount = function() return 1 end
    poll(1.6)
    poll(1.6)
    assert(a.CoverLandmarkEvaluationCooldown == 2)
    c.GetActivityQueueCount = function() return 0 end
    suspect.inSight, p.SuppressionAmount, p.TimeSinceLastShot = true, 0, 0.5
    poll(1.6)
    poll(1.6)
    assert(a.CoverLandmarkEvaluationCooldown < 2)
    a.CoverLandmarkEvaluationCooldown = 1.5
    poll(1.6)
    assert(suspect.retired.CoverLandmarkEvaluationCooldown)
    assert(a.CoverLandmarkEvaluationCooldown == 1.5)
    c.CurrentActivity, a.CombatMoveActivity = move, move
    suspect.shadow.cone = nil
    poll(1)
    c.TargetingComponent, session.sightCache, p.SuppressionAmount = nil, nil, 0
    suspect.shadow.cone = 45
    assert(apply() == first)
    local old = gun
    gun = mock(17)
    gun.IsA, gun.GetOwner, gun.GetWorld = old.IsA, old.GetOwner, old.GetWorld
    assert(apply() == 1 and apply() == first)
    gun.GetOwner = function() return mock(18) end
    assert(apply() == 1 and old.HFShotConeScale == nil)
    gun = old
    assert(apply() == first)
    c.Pawn = env.CreateInvalidObject()
    assert(apply() == 1)
    c.Pawn = p
    assert(apply() == first)
    p.IsArrestedOrSurrendered = c.IsSuspect
    assert(apply() == 1)
    p.IsArrestedOrSurrendered = nil
    for _, state in ipairs({ "IsDeadOrUnconscious", "IsIncapacitated" }) do
        assert(apply() == first)
        p[state] = c.IsSuspect
        assert(apply() == 1)
        p[state] = nil
    end
    assert(apply() == first)
    gun.GetWorld = function() return mock(19) end
    assert(apply() == 1)
    gun.GetWorld = c.GetWorld
    a.HFShotConeScale = 0.85
    assert(apply() == 0.85)
    a.HFShotConeScale = 1
    assert(apply() == first)
    a.HFShotConeScale = 0.9
    assert(apply() == 0.9 and suspect.retired.HFShotConeScale)
    edits.clearResponse(suspect)
    assert(a.HFShotConeScale == 0.9)
    session.current = nil
    env.StaticFindObject = find
    return
end

if scenario == "diagnostics" then
    local env, loaded, session, bridge =
        fixtures.env, fixtures.loaded, fixtures.session, fixtures.bridge
    local object, yes, no, zero = fixtures.object, fixtures.yes, fixtures.no, fixtures.zero
    local emit, orders, helpers = fixtures.emit, fixtures.orders, fixtures.helpers
    local new, mission, toggle, loops =
        fixtures.new, fixtures.mission, fixtures.toggle, fixtures.loops
    local pre, post, health = fixtures.pre, fixtures.post, fixtures.health
    local callbacks, constructors = fixtures.callbacks, fixtures.constructors
    local possessPath, endPlayPath = fixtures.possessPath, fixtures.endPlayPath
    if arg[2] == "1" then
        local inspector, display = loaded["ui/inspector"], session.display
        local cinematic = fixtures.cinematic
        assert(
            display.overlayOn
                and toggle
                and cinematic
                and not display.cinematic
                and not display.panel
        )
        local function localObject(id)
            local item = object(id)
            item.GetWorld, item.GetFullName = new.GetWorld, function() return "obj" .. id end
            return item
        end
        local hud, canvas, tree = localObject(100), localObject(101), localObject(102)
        local created, writes, attached, traces = 0, 0, 0, 0
        local function noop() end
        env.FText = function(text) return text end
        env.FName = env.FText
        local viewport = { X = 1920, Y = 1080 }
        local fonts, fontReads, viewportReads = true, 0, 0
        local function viewportSize()
            viewportReads = viewportReads + 1
            return viewport
        end
        env.StaticFindObject = function(name)
            if name:match("^/Game/ReadyOrNot/Fonts/") then
                fontReads = fontReads + 1
                if not fonts then return { IsValid = no } end
                return { IsValid = yes, IsA = yes, name = name }
            end
            return { IsValid = yes, name = name, GetViewportSize = viewportSize }
        end
        env.StaticConstructObject = function(_, outer)
            assert(outer == tree)
            created = created + 1
            local item = localObject(200 + created)
            item.Font = {}
            for _, name in ipairs({
                "SetPadding",
                "SetBrushColor",
                "SetStretch",
                "SetStretchDirection",
                "SetVerticalAlignment",
                "SetMinDesiredWidth",
                "SetColorAndOpacity",
                "SetFillColorAndOpacity",
                "SetZOrder",
                "SetPercent",
            }) do
                item[name] = noop
            end
            item.SetVisibility = function(self, v) self.visibility = v end
            item.SetRenderOpacity = function(self, v) self.opacity = v end
            item.SetWidthOverride = function(self, v) self.width = v end
            item.SetHeightOverride = function(self, v) self.height = v end
            item.SetAnchors = function(self, v)
                self.anchors, self.offsets = v, nil
            end
            item.SetOffsets = function(self, v)
                assert(self.anchors)
                self.offsets = v
            end
            item.SetHorizontalAlignment = function(self, v) self.align = v end
            item.AddChildToOverlay = function(_, child) return child end
            item.AddChildToHorizontalBox = item.AddChildToOverlay
            item.AddChildToCanvas = item.AddChildToOverlay
            item.SetText = function(self, text)
                writes = writes + 1
                self.text = text
            end
            item.SetContent = function(self, child)
                self.content = child
                return item
            end
            item.AddChildToVerticalBox = function(self, child)
                self.children = self.children or {}
                table.insert(self.children, child)
                return item
            end
            item.GetParent = function(self) return self.parent end
            item.RemoveFromParent = function(self)
                if self.parent then
                    attached = attached - 1
                    self.parent = nil
                end
            end
            return item
        end
        local function mount(_, root)
            attached = attached + 1
            assert(attached == 1 and root.visibility == (display.cinematic and 1 or 3))
            root.parent = canvas
            return root
        end
        hud.HasAnyFlags, hud.IsVisible, hud.IsInViewport, hud.GetOwningPlayer =
            no, yes, yes, function() return new end
        hud.WidgetTree, hud.CanvasPanel_Main = tree, canvas
        mission.AuthorityGameMode.CharacterHUD = hud
        canvas.AddChildToCanvas = function(self, root)
            mount(self, root)
            error("partial attach")
        end
        loops[2]()
        assert(display.overlayOn and not display.panel and attached == 0)
        canvas.AddChildToCanvas = mount
        fontReads, viewportReads = 0, 0
        loops[2]()
        assert(display.panel and attached == 1 and fontReads == 3 and viewportReads == 1)
        local first = display.panel
        canvas = localObject(103)
        canvas.AddChildToCanvas, hud.CanvasPanel_Main = mount, canvas
        loops[2]()
        assert(first ~= display.panel and attached == 1 and not first.root.parent)
        local camera, localPawn = localObject(104), localObject(105)
        new.Pawn, new.PlayerCameraManager, new.GetViewTarget =
            localPawn, camera, function() return localPawn end
        localPawn.IsDeadOrUnconscious = no
        local function vector() return { X = 1, Y = 0, Z = 0 } end
        camera.GetCameraLocation, camera.GetCameraRotation = vector, vector
        helpers.GetKismetMathLibrary = function() return { GetForwardVector = vector } end
        local hit, clear, rendered = nil, true, true
        local component, distance
        local system = helpers.GetKismetSystemLibrary()
        system.LineTraceSingle = function(_, p, _, endpoint, channel, _, _, _, out, ignore)
            assert(p == localPawn and endpoint.X == 3001 and channel == 0 and ignore)
            traces = traces + 1
            out.bBlockingHit = hit ~= nil or component ~= nil
            out.bStartPenetrating = out.bBlockingHit
            out.Distance = distance or (out.bBlockingHit and 200 or 0)
            if component then
                out.Component = { Get = function() return component end }
            elseif hit then
                out.HitObjectHandle = { Actor = { Get = function() return hit end } }
            end
            return out.bBlockingHit
        end
        helpers.GetKismetSystemLibrary = function() return system end
        new.LineOfSightTo = function() return clear end
        local function target(id, role)
            local actor, controller = localObject(110 + id), localObject(120 + id)
            actor.bHidden, actor.WasRecentlyRendered, actor.Controller, controller.Pawn =
                false, function() return rendered end, controller, actor
            controller.GetTeam = function() return 2 end
            local record = { role = role, id = id, officerKind = role == "swat" and "squad" or nil }
            session.ids[loaded["core/helpers"].pawnKey(actor)] = record
            session.previous[id] = {
                npc = record,
                pawn = actor,
                controller = controller,
                stage = "calm",
                eligible = true,
            }
            emit(
                "character",
                string.format(
                    ",\"id\":%d,\"role\":\"%s\",\"eligible\":true,\"stage\":\"calm\"",
                    id,
                    role
                )
            )
            return actor
        end
        local one, two = target(1, "civilian"), target(2, "swat")
        session.gameSeconds = session.gameSeconds + 0.5
        emit("encounter", ",\"id\":1,\"role\":\"civilian\",\"stage\":\"alert\",\"eligible\":true")
        emit(
            "playerNoise",
            ",\"id\":1,\"role\":\"civilian\",\"localPlayer\":true,\"aggressive\":true"
        )
        bridge.shadowPoll()
        local refresh = inspector.refreshOverlay
        hit = one
        refresh()
        local panel = display.panel
        local nextPage, prevPage = fixtures.nextPage, fixtures.prevPage
        local function value(side, label)
            for _, line in ipairs(display.panel[side].labels) do
                if line.visible and (line.left.text == label or line.heading.text == label) then
                    return line.right.text
                end
            end
        end
        local function left(key) return value("left", key) end
        local function right(key) return value("right", key) end
        assert(display.inspect == 1 and panel.right.labels.identity.left.text == "CIVILIAN")
        assert(panel.left.labels.state.left.text == "OVERVIEW")
        assert(panel.left.labels.state.left.label.Font.FontObject.name:find("Rajdhani"))
        assert(panel.left.labels.identity.left.label.Font.FontObject.name:find("Sarpanch"))
        assert(panel.right.labels[1].left.label.Font.FontObject.name:find("Barlow"))
        assert(panel.right.labels[1].heading.label.Font.FontObject.name:find("Sarpanch"))
        assert(right("HEALTH / MAX") == "- / -" and right("AGGRESSIVE NOISE") == "")
        local built = created
        nextPage()
        assert(left("AROUSAL") and left("HALF-LIFE IN SECONDS") ~= "-" and right("DANGER") ~= "-")
        nextPage()
        assert(left("INPUT / GAIN") ~= "- / -" and right("AGGRESSIVE NOISE") == "")
        assert(right("OUTCOME") == "AGGRESSIVE" and tonumber(right("PENDING FORECASTS")) > 0)
        do
            local frame = HFDevelopmentFrame(1)
            env.HFDevelopmentFrame = function()
                local expanded = frame
                    :gsub("pending%d+=[^\n]+\n", "")
                    :gsub("pendingCount=%d+", "pendingCount=10")
                for i = 1, 10 do
                    expanded = expanded
                        .. string.format(
                            "pending%d=1 0.5 0.2 %.4f test forecast %d\n",
                            i,
                            session.gameSeconds + 3,
                            i
                        )
                end
                return expanded
            end
            refresh()
            assert(panel.parts == 2 and panel.part == 1)
            assert(right("MORE FORECASTS") == "CTRL + PGDN" and not right("TEST FORECAST 9"))
            nextPage()
            assert(display.page == 3 and panel.part == 2 and right("TEST FORECAST 10") == "")
            assert(right("TEST FORECAST 9") == "" and right("PENDING FORECASTS") == "CONTINUED")
            prevPage()
            assert(panel.part == 1 and right("OUTCOME") == "AGGRESSIVE")
            local expanded = env.HFDevelopmentFrame()
            env.HFDevelopmentFrame = function()
                return (expanded:gsub("pending1=1 0%.5", "pending1=1 1.1"))
            end
            refresh()
            assert(not right("TEST FORECAST 1") and right("TEST FORECAST 2") == "")
            env.HFDevelopmentFrame = function() return (frame:gsub("profile=%a+", "profile=other")) end
            refresh()
            assert(not right("OUTCOME") and panel.parts == 1)
            env.HFDevelopmentFrame = nil
        end
        nextPage()
        assert(left("PROPOSED RESPONSE") and right("ACTIVE FIELDS") == "NONE")
        assert(right("STRESS RECOVERY") == "0.000 / 0.050" and right("MORALE") == "0.000 / 0.020")
        do
            local n = session.previous[1].npc
            local edits = loaded["npc/restoration"].edits
            one.FocusTurnSpeed = 110
            edits.responses[n] = {
                FocusTurnSpeed = {
                    object = one,
                    base = 100,
                    value = 110,
                    seq = 3,
                    samples = 2,
                    persisted = true,
                },
            }
            n.applied, n.failed = "FocusTurnSpeed 100 -> 110", "face unconfirmed"
            refresh()
            assert(right("FOCUS TURN") == "100 > 110 / 110" and right("#3 / HELD") == "2 SAMPLES")
            assert(
                right("ATTEMPT") == "FACE UNCONFIRMED"
                    and right("CONFIRMED") == "FOCUS TURN 100 -> 110"
            )
            one.FocusTurnSpeed = 100
            refresh()
            assert(right("#3 / MISMATCH") == "2 SAMPLES" and one.FocusTurnSpeed == 100)
            one.FocusTurnSpeed = 110
            local change = edits.responses[n].FocusTurnSpeed
            change.key, change.marker = "test.response", "expired"
            refresh()
            assert(right("#3 / UNVERIFIED") == "2 SAMPLES" and not right("#3 / HELD"))
            edits.responses[n], one.FocusTurnSpeed, n.applied, n.failed = nil, nil, nil, nil
        end
        nextPage()
        assert(left("HEALTH / MAX") == "- / -" and right("MORALE"))
        nextPage()
        assert(left("ASSISTANCE") == "IDLE" and right("ROSTER") == "1 OFFICER")
        local requests = 0
        env.HFDevelopmentFrame = function() requests = requests + 1 end
        nextPage()
        env.HFDevelopmentFrame = nil
        assert(requests == 0 and left("REGIONS") == "-" and right("TASK LEDGER"))
        nextPage()
        assert(left("SUBMITTED / REJECTED") and panel.right.labels.state.left.text == "EVENT LOG")
        assert(panel.right.labels[2].left.text:match("PLAYER NOISE #1$"))
        nextPage()
        assert(display.page == 1 and panel == display.panel and created == built)
        prevPage()
        assert(display.page == 8)
        nextPage()
        for _, v in ipairs({
            { 1280, 720 },
            { 1920, 1080 },
            { 2560, 1440 },
            { 3840, 2160 },
            {
                3440,
                1440,
            },
        }) do
            viewport.X, viewport.Y = v[1], v[2]
            refresh()
            local a, b = panel.left.slot.anchors, panel.right.slot.anchors
            assert(a.Maximum.X < 0.25 and b.Minimum.X > 0.75)
            assert(math.abs(1 - a.Maximum.X - b.Minimum.X) < 0.0001)
        end
        viewport.X, viewport.Y = 1920, 1080
        component, hit = localObject(151), nil
        component.GetOwner = function() return one end
        refresh()
        assert(display.inspect == 1 and not left("MORALE"))
        distance = 0
        refresh()
        assert(not display.inspect and panel.right.labels.identity.left.text == "TARGET")
        distance = 0 / 0
        refresh()
        assert(not display.inspect)
        distance = nil
        component, hit = nil, one
        session.previous[1].moraleStatus = "unavailable"
        refresh()
        assert(left("MORALE") == "UNAVAILABLE / CIVILIAN #1")
        session.previous[1].moraleStatus = "available"
        refresh()
        assert(not left("MORALE"))
        local gameplay = HFDevelopmentFrame()
        local details = HFDevelopmentFrame(1)
        assert(
            details:find("hits=0\nwindow=1")
                and details:find("recovered=0.000")
                and details:find("support=1.00")
        )
        assert(gameplay:match("\n(.*)") == HFDevelopmentFrame():match("\n(.*)"))
        local before = writes
        refresh()
        assert(writes == before and display.panel == panel)
        do
            local label = panel.left.labels.state.left
            label.color = nil
            label.label.SetColorAndOpacity = function() error("tint unavailable") end
            refresh()
            assert(not label.color)
            label.label.SetColorAndOpacity = noop
            refresh()
            assert(label.color and writes == before)
        end
        clear = false
        refresh()
        assert(not display.inspect and not right("HEALTH / MAX") and not right("AGGRESSIVE NOISE"))
        clear, rendered = true, false
        refresh()
        assert(not display.inspect)
        rendered, hit = true, two
        refresh()
        assert(display.inspect == 2 and panel.right.labels.identity.left.text == "SWAT")
        assert(left("SQUAD ASSISTANCE") == "IDLE" and not right("MORALE") and right("STRESS"))
        assert(not right("AGGRESSIVE NOISE") and not right("OUTCOME"))
        two.bHidden = true
        refresh()
        assert(not display.inspect)
        two.bHidden = false
        orders.sweep = {
            phase = "waiting",
            task = { kind = "report", owner = 2, tries = 2, failures = 1 },
            learningChanged = true,
        }
        refresh()
        for i = 1, 5 do
            nextPage()
        end
        assert(left("OWNER") == "SELF" and left("LEARNING CHANGED PICK") == "YES")
        for i = 1, 3 do
            nextPage()
        end
        orders.sweep = nil
        for _ = 1, 24 do
            session.gameSeconds = session.gameSeconds + 1.1
            emit("aggressiveStimulus", ",\"id\":1,\"role\":\"civilian\",\"eligible\":true")
        end
        local function arousal(frame) return tonumber(frame:match("arousal=([%d.]+)")) end
        local peak = HFDevelopmentFrame(1)
        -- Remaining arousal capacity limits positive impulses
        assert(arousal(details) < arousal(peak) and arousal(peak) < 1)
        assert(peak:find("saturated=false\nhits=0\nwindow=16"))
        session.gameSeconds = session.gameSeconds + 2
        emit("shadowTick", ",\"stages\":{\"1\":\"alert\",\"2\":\"calm\"},\"eligibleIds\":[1,2]")
        emit("responseProposal", ",\"id\":1,\"field\":\"FocusTurnSpeed\"")
        emit("responseEnd", ",\"id\":1,\"field\":\"FocusTurnSpeed\",\"result\":\"native override\"")
        local recovered = HFDevelopmentFrame(1)
        assert(
            recovered:find("age=2.0")
                and recovered:find("proposals=1")
                and recovered:find("native override")
        )
        assert(arousal(recovered) < arousal(peak))
        assert(peak:match("hits=(%d+)") == recovered:match("hits=(%d+)"))
        local clock = 0
        env.os = setmetatable({ clock = function() return clock end }, { __index = os })
        local function advance(dt)
            clock = clock + dt
            local count = traces
            loops.animation()
            assert(count == traces)
        end
        local cue = emit(
            "visualContact",
            ",\"id\":1,\"role\":\"civilian\",\"eligible\":true,\"hesitating\":false"
        )
        session.gameSeconds = session.gameSeconds + 0.5
        emit(
            "earlyResponse",
            ",\"id\":1,\"role\":\"civilian\",\"eligible\":true,\"hesitating\":true,\"cueSeq\":"
                .. cue
        )
        bridge.shadowPoll()
        local gear = localObject(152)
        gear.GetAttachParentActor = function() return one end
        component, hit = localObject(153), nil
        component.GetOwner = function() return gear end
        session.previous[1].npc.inSight = true
        session.previous[1].npc.hesitating = true
        cinematic()
        local film = assert(display.panel)
        component, hit = nil, one
        local rows = film.labels
        assert(display.cinematic and attached == 1 and film.target == session.previous[1].npc)
        nextPage()
        assert(display.panel == film and display.page == 1)
        assert(
            not display.inspect
                and film.root.opacity == 0
                and rows.identity.left.text == "CIVILIAN"
                and rows.identity.id.text == "01"
                and rows.identity.right.text == ""
                and rows.state.left.text == "HESITATING"
                and rows.description.left.text == "An officer is in sight."
        )
        assert(rows.arousal.left.label.align == 1 and rows.arousal.right.label.align == 3)
        assert(rows.identity.left.label.Font.FontObject.name:find("Sarpanch"))
        assert(rows.state.left.label.Font.FontObject.name:find("Rajdhani"))
        assert(
            rows.state.left.label.Font.Size == 32
                and rows.state.left.label.Font.LetterSpacing == 100
        )
        assert(rows.fear.left.label.Font.FontObject.name:find("Barlow"))
        assert(rows.fear.left.label.Font.TypefaceFontName == "SemiBold")
        assert(rows.fear.left.label.Font.LetterSpacing == 200)
        assert(rows.model.group.children[2].height == 1 and rows.fear.group.children[2].height == 1)
        assert(
            rows.recentA.group.children[1].height == 30
                and rows.recentA.group.children[1].width == 384
        )
        assert(rows.withdraw.visible and rows.withdraw.right.text:match("^%d%.%d%d$"))
        assert(not rows.stressResponse.visible and rows.distress.visible)
        assert(rows.recentA.left.text == "VISUAL CONTACT" and rows.recentA.right.text == "00 SEC")
        assert(rows.recentB.left.text == "THREAT DETECTED" and rows.recentB.right.text == "02 SEC")
        assert(rows.recentC.left.text == "BECAME ALERT" and rows.recentC.right.text == "28 SEC")
        assert(rows.observed.right.text == "HESITATED")
        assert(rows.subject.left.text == "HESITATION AFTER CONTACT")
        assert(rows.prediction.right.text == "50.0%" and rows.posterior.right.text == "66.7%")
        advance(0.09)
        assert(film.root.opacity > 0 and film.root.opacity < 1)
        advance(1.5)
        assert(film.root.opacity == 1 and not loops.animation)
        local count, texts = created, writes
        local sizes =
            { { 1280, 720 }, { 1920, 1080 }, { 2560, 1440 }, { 3840, 2160 }, { 3440, 1440 } }
        for _, size in ipairs(sizes) do
            viewport.X, viewport.Y = size[1], size[2]
            refresh()
            local rect = film.slot.anchors
            assert(film.slot.offsets and film.slot.offsets.Right == 0)
            local width = (rect.Maximum.X - rect.Minimum.X) * viewport.X
            assert(rect.Minimum.X == 0.045 and rect.Minimum.Y == 0.115)
            assert(width >= 0.18 * viewport.X - 0.01 and width <= 0.22 * viewport.X + 0.01)
            if viewport.X == 1920 then assert(math.abs(width - 408) < 0.01) end
        end
        assert(created == count and writes == texts and not loops.animation)
        session.gameSeconds = session.gameSeconds + 0.5
        emit(
            "playerNoise",
            ",\"id\":1,\"role\":\"civilian\",\"localPlayer\":true,\"aggressive\":false"
        )
        bridge.shadowPoll()
        local latest = HFDevelopmentFrame(1)
        assert(#latest < 4096 and latest:find("expectation=hesitating at next contact sample"))
        assert(latest:find("last=aggressive noise") and latest:find("probability=0.667"))
        refresh()
        assert(rows.observed.right.text == "NONAGGRESSIVE" and rows.posterior.right.text == "49.4%")
        assert(rows.subject.left.text == "AGGRESSIVE PLAYER NOISE")
        assert(rows.recentA.right.text == "01 SEC")
        local function corrupt(pattern, replacement)
            env.HFDevelopmentFrame = function() return (latest:gsub(pattern, replacement)) end
            refresh()
        end
        corrupt("fear=[^\n]+", "fear=nan")
        assert(not rows.fear.visible and rows.calm.visible)
        corrupt("calm=[^\n]+", "calm=1.01")
        assert(not rows.calm.visible)
        corrupt("arousal=[^\n]+\n", "")
        assert(not rows.arousal.visible)
        corrupt("recentA=[^\n]+", "recentA=999999 visual encounter")
        assert(
            rows.recentA.left.text == "THREAT DETECTED" and rows.recentB.left.text == "BECAME ALERT"
        )
        corrupt("recentA=[^\n]+", "recentA=0 unknown")
        assert(rows.recentA.left.text == "THREAT DETECTED")
        corrupt("forecast=%d+", "forecast=0")
        assert(not rows.learning.visible and not rows.prediction.visible)
        corrupt("posterior=[^\n]+", "posterior=-1")
        assert(not rows.learning.visible)
        corrupt("profile=%a+\n", "")
        assert(not film.target)
        corrupt("id=1\n", "id=\nid=1\n")
        assert(not film.target)
        for _, pattern in ipairs({ "session=[^\n]+", "seq=%d+", "role=civilian", "id=1\n" }) do
            corrupt(pattern, "invalid=x\n")
            assert(not film.target and film.root.visibility == 1 and not loops.animation)
        end
        env.HFDevelopmentFrame = nil
        session.channel.adaptive = false
        refresh()
        assert(rows.identity.right.text == "SHADOW")
        session.channel.adaptive = true
        local retired = loops.animation
        hit = two
        refresh()
        clock = clock + 0.01
        retired()
        assert(loops.animation and film.root.opacity == 0)
        assert(
            display.panel == film
                and film.target == session.previous[2].npc
                and film.root.opacity == 0
        )
        assert(
            rows.team.right.text == "BLUE"
                and rows.identity.left.text == "OFFICER"
                and rows.identity.id.text == "02"
                and not rows.description.visible
                and not rows.learning.visible
                and not rows.fear.visible
        )
        assert(not rows.recent.visible and not rows.tendencies.visible)
        local officer, activity = session.previous[2].npc, localObject(142)
        activity.IsActivityComplete, activity.IsActivityPaused = no, no
        two.Controller.CurrentActivity, officer.activity = activity, activity
        officer.task, officer.movementPurpose, officer.work = "active", "collect", "working"
        refresh()
        assert(rows.state.left.text == "SECURING" and not rows.direction.visible)
        assert(rows.activity.right.text == "EVIDENCE COLLECTION")
        orders.intents[2] = {}
        officer.directive = {
            intent = orders.intents[2],
            purpose = "collect",
            side = 2,
            pawn = two,
            controller = two.Controller,
            activity = activity,
        }
        refresh()
        assert(rows.direction.right.text == "PLAYER ORDER" and rows.assignment.right.text == "")
        orders.intents[2], officer.directive = nil, nil
        local task = { owner = 2, side = 2, kind = "collect", sample = { activity = activity } }
        orders.sweep = { session = session.session, automatic = true, task = task }
        local job = ",\"targetId\":17,\"kind\":\"collect\""
        task.order = emit("adminOrder", job .. ",\"doneBefore\":false")
        job = job .. ",\"orderSeq\":" .. task.order
        emit("adminDispatched", job)
        emit("adminOwner", job .. ",\"selectedTeam\":true,\"officer\":2")
        refresh()
        assert(
            rows.assignment.right.text == "HUMAN FACTOR"
                and rows.direction.right.text == "AUTONOMOUS"
        )
        task.owner = 1
        refresh()
        assert(not rows.direction.visible)
        orders.sweep = nil
        session.gameSeconds = session.gameSeconds + 1
        emit("adminVerified", job .. ",\"observedOwner\":2")
        bridge.shadowPoll()
        refresh()
        assert(rows.observed.right.text == "COMPLETED" and rows.posterior.right.text == "33.3%")
        assert(rows.recentA.left.text == "TASK COMPLETED")
        session.gameSeconds = session.gameSeconds + 1
        emit(
            "socialSignal",
            ",\"id\":2,\"role\":\"swat\",\"sender\":1,\"episode\":1,\"expression\":\"flight\",\"sense\":\"sight\",\"influenced\":false"
        )
        bridge.shadowPoll()
        refresh()
        assert(rows.recentA.left.text == "WITNESSED FLIGHT")
        assert(rows.recentB.left.text == "TASK COMPLETED" and rows.recentB.right.text == "01 SEC")
        local emphasis = rows.posterior.right.color
        for _, native in ipairs({ 3, 4 }) do
            session.gameSeconds = session.gameSeconds + 3
            session.previous[2].stress = native
            emit("change", ",\"id\":2,\"role\":\"swat\",\"stage\":\"calm\",\"stress\":" .. native)
            bridge.shadowPoll()
            refresh()
            assert(rows.stressResponse.right.text == (native == 3 and "0%" or "50%"))
        end
        assert(rows.posterior.visible and rows.posterior.right.color ~= emphasis)
        session.gameSeconds = session.gameSeconds + 31
        emit("change", ",\"id\":2,\"role\":\"swat\",\"stage\":\"calm\",\"stress\":null")
        bridge.shadowPoll()
        refresh()
        assert(
            not rows.recent.visible
                and not rows.learning.visible
                and not rows.stressResponse.visible
        )
        advance(0.2)
        assert(not loops.animation)
        hit = nil
        refresh()
        advance(0.2)
        assert(film.root.opacity == 1)
        advance(0.15)
        assert(film.root.opacity > 0 and film.root.opacity < 1)
        advance(0.2)
        assert(not loops.animation and not film.target and film.root.visibility == 1)
        do
            local function place(actor, x, y)
                actor.K2_GetActorLocation = function() return { X = x, Y = y, Z = -50 } end
                actor.CapsuleComponent = {
                    IsValid = yes,
                    GetOwner = function() return actor end,
                    GetScaledCapsuleRadius = function() return 35 end,
                    GetScaledCapsuleHalfHeight = function() return 90 end,
                }
            end
            place(one, 501, 0)
            place(two, 201, 10)
            hit, distance = localObject(154), 150
            refresh()
            assert(not film.target and display.status == "waiting for target")
            distance, clear = 650, false
            refresh()
            assert(not film.target)
            clear, two.bHidden = true, true
            refresh()
            assert(not film.target)
            two.bHidden = false
            local timer = env.LoopInGameThreadWithDelay
            env.LoopInGameThreadWithDelay = function() error("timer unavailable") end
            local calls = traces
            refresh()
            assert(film.target == officer and traces == calls + 1)
            assert(film.root.opacity == 1 and film.root.visibility == 3 and not loops.animation)
            hit, distance = nil, nil
            place(two, 201, 60)
            refresh()
            assert(film.target == session.previous[1].npc and display.status == "cinematic")
            place(one, 501, 80)
            refresh()
            assert(not film.target and film.root.visibility == 1)
            env.LoopInGameThreadWithDelay = timer
            one.K2_GetActorLocation, two.K2_GetActorLocation = nil, nil
        end
        hit = one
        refresh()
        localPawn.IsDeadOrUnconscious = yes
        refresh()
        assert(not film.target and not loops.animation)
        localPawn.IsDeadOrUnconscious = no
        refresh()
        local trace = system.LineTraceSingle
        system.LineTraceSingle = function() error("trace unavailable") end
        refresh()
        assert(display.status == "trace failed" and not film.target and not loops.animation)
        system.LineTraceSingle = trace
        refresh()
        assert(display.status == "cinematic" and film.target)
        new.GetViewTarget = function() return two end
        refresh()
        assert(not film.target and not loops.animation)
        new.GetViewTarget = function() return localPawn end
        refresh()
        one.IsValid = no
        refresh()
        assert(not film.target and not loops.animation)
        one.IsValid = yes
        refresh()
        local n = session.previous[1].npc
        n.requiredSeq = session.sequence + 1
        refresh()
        assert(not film.target and not loops.animation)
        n.requiredSeq = nil
        refresh()
        assert(film.target == n)
        hit, one.Controller = nil, two.Controller
        refresh()
        assert(not film.target and not loops.animation)
        hit, one.Controller = one, session.previous[1].controller
        local beforeStale = traces
        session.channel.incoming.stamp = os.time() - 4
        refresh()
        assert(not film.target and not loops.animation and traces == beforeStale)
        bridge.shadowPoll()
        refresh()
        assert(film.target)
        toggle()
        assert(
            not display.cinematic and not loops.animation and attached == 1 and not film.root.parent
        )
        cinematic()
        cinematic()
        assert(
            not display.overlayOn
                and display.status == "off"
                and not loops.animation
                and attached == 0
        )
        do
            local eligibility, scanner = loaded["npc/eligibility"], loaded["core/lifecycle"]
            local react, sample, find = eligibility.canReact, scanner.sample, env.FindAllOf
            eligibility.canReact, scanner.sample = yes, noop
            one.HasAnyFlags, one.Controller.HasAnyFlags, one.Stress = no, no, 1
            one.DecreaseStress = function(p, amount) p.Stress = p.Stress - amount end
            one.IncreaseStress = function(p, amount) p.Stress = p.Stress + amount end
            local restore, scans = nil, 0
            env.FindAllOf = function(class)
                if class ~= scanner.classes.civilian then return find(class) end
                scans = scans + 1
                return { one.Controller }
            end
            env.ExecuteInGameThreadWithDelay = function(delay, fn)
                assert(delay == 10000)
                restore = fn
            end
            session.channel.incoming.stamp = os.time() + 30
            fixtures.stressTrial()
            assert(not restore and scans == 0)
            bridge.shadowPoll()
            fixtures.stressTrial()
            assert(restore and n.manual and n.reduced == one.Stress)
            restore()
            assert(scans == 1 and one.Stress == 1 and not n.manual and not n.trialSeq)
            restore()
            assert(one.Stress == 1)
            env.ModRef:SetSharedVariable("HumanFactor.StressTrial", nil)
            fixtures.stressTrial()
            assert(n.manual and one.Stress < 1)
            loaded["npc/movement"].releaseAll(true)
            assert(one.Stress == 1 and not n.manual)
            restore()
            assert(one.Stress == 1)
            eligibility.canReact, scanner.sample, env.FindAllOf = react, sample, find
            env.ExecuteInGameThreadWithDelay = nil
        end
        toggle()
        panel = display.panel
        env.os = nil
        env.HFDevelopmentFrame = function() return "session=wrong\nid=2\nprofile=stale\n" end
        refresh()
        assert(right("PSYCHOLOGY") ~= "STALE" and left("PROPOSALS") == "-")
        bridge.shadowPoll()
        refresh()
        assert(right("PSYCHOLOGY") == "UNAVAILABLE" and not session.channel.adaptive)
        env.HFDevelopmentFrame = nil
        hit = nil
        refresh()
        assert(not display.inspect and not right("ACTIVITY"))
        toggle()
        local calls = traces
        prevPage()
        assert(display.page == 1 and not display.panel)
        pre()
        post()
        post()
        loops[2]()
        assert(not display.overlayOn and attached == 0 and traces == calls and #loops == 2)
        toggle()
        assert(attached == 1)
        hud.IsVisible = no
        loops[2]()
        assert(not display.panel and attached == 0)
        hud.IsVisible = yes
        loops[2]()
        assert(display.panel and attached == 1)
        fonts = false
        cinematic()
        assert(display.panel.labels.state.left.label.Font.TypefaceFontName == "Bold")
        assert(display.panel.labels.arousal.left.label.Font.LetterSpacing == 200)
        pre()
        assert(not display.panel and attached == 0 and not loops.animation)
        post()
        loops[2]()
        assert(
            display.overlayOn and display.cinematic and attached == 1 and not display.panel.target
        )
        pre()
        post()
        assert(attached == 0)
    else
        assert(
            not loaded["ui/inspector"]
                and not loaded["ui/morale"]
                and not loaded["ui/cinematic"]
                and not loaded["ui/technical"]
                and not fixtures.nextPage
                and not fixtures.prevPage
                and not session.display
                and not toggle
                and not fixtures.cinematic
                and not fixtures.stressTrial
                and type(env.ModRef.OnUnload) == "function"
        )
    end
    do
        local controller, actor, component = object(11), object(12), object(13)
        local function named(name)
            return { ToString = function() return name end }
        end
        local function class(name)
            return function()
                return {
                    IsValid = yes,
                    GetFName = function() return named(name) end,
                    ForEachProperty = function(_, visit)
                        visit({ GetFName = function() return named("MoraleComponent") end })
                    end,
                }
            end
        end
        local function inherited(name, base)
            return function()
                local cls = class(name)()
                cls.ForEachProperty, cls.GetSuperStruct = function() end, base
                return cls
            end
        end
        local lookup, history, events = nil, {}, {}
        local function possess(c)
            controller = c
            c.Pawn, actor.Controller = actor, c
            c.GetClass, c.TimeSinceLastExposedToAggressiveStimulus =
                class("CyberneticController"), 9
            c.GetComponentByClass = function() return lookup end
        end
        possess(controller)
        actor.GetFullName, actor.GetClass = function() return "actor" end, class("SuspectCharacter")
        actor.Stress, actor.CombatState = 2, 1
        local function controllerOwner() return controller end
        local function pawnOwner() return actor end
        local pawnComponent
        actor.GetComponentByClass = function() return pawnComponent end
        component.GetOwner, component.OwnerCharacter = controllerOwner, actor
        component.HasAnyFlags, component.IsA, component.GetMorale = no, yes, zero
        component.HasAnyInternalFlags = no
        component.GetMoraleDamageHistory = function() return history end
        component.GetMoraleGainHistory = function() return {} end
        local function damage(name)
            history[{ get = function() return named(name) end }] = 1
        end
        local oldFind, oldSubmit = env.StaticFindObject, env.HFSubmit
        env.StaticFindObject = function() return object(14) end
        env.HFSubmit = function(line)
            events[#events + 1] = line
            return true
        end
        session.enabled, session.session, session.worldName = false, "1-2-3", "\"World .Gas\""
        session.ids, session.previous, session.nextId = {}, {}, 0
        local stale = object(20)
        stale.Pawn = actor
        assert(not loaded["npc/observation"].character(stale, 0, "swat", {}, false, {}, {}))
        assert(not next(session.ids) and #events == 0)
        local function scan(time, status, role)
            session.gameSeconds = time
            local seen = {}
            assert(
                loaded["npc/observation"].character(
                    controller,
                    0,
                    role or "suspect",
                    seen,
                    false,
                    {},
                    {}
                )
            )
            session.previous = seen
            if arg[2] == "1" then
                assert(seen[1].moraleStatus == status, tostring(seen[1].moraleStatus))
            end
            return seen[1]
        end
        assert(not scan(1, "unavailable").morale and events[1]:find("\"morale\":null"))
        local count = #health
        actor.Stress = 3
        scan(2, "unavailable")
        assert(#health == count and events[2]:find("\"stressSource\":\"native\""))
        scan(4, "unavailable")
        damage("Stun")
        controller.MoraleComponent = component
        assert(scan(5, "available").morale == 0)
        if arg[2] == "1" then assert(health[#health]:find("\"recovered\":true")) end
        damage("Yell")
        scan(6, "available")
        controller.MoraleComponent = nil
        scan(7, "unavailable")
        damage("Flash")
        lookup = component
        assert(scan(8, "available").component == component)
        scan(9, "available")
        component.GetOwner = pawnOwner
        assert(not scan(10, "unavailable").component)
        component.GetOwner = controllerOwner
        component.IsValid = no
        assert(not scan(11, "unavailable").component)
        component.IsValid = yes
        scan(12, "available")
        controller.IsValid = no
        assert(not loaded["npc/observation"].character(controller, 0, "suspect", {}, false, {}, {}))
        possess(object(15))
        damage("Impact")
        scan(13, "available")
        assert(events[#events]:find("\"controllerChanged\":true"))
        if arg[2] == "1" then assert(health[#health]:find("\"controllerReplaced\":true")) end
        actor.Controller = object(16)
        assert(not scan(14, "unavailable").component)
        actor.Controller = controller
        controller.GetComponentByClass = function() error("access denied") end
        scan(15, "unavailable")
        if arg[2] == "1" then assert(health[#health]:find("access failed")) end
        possess(object(18))
        lookup = nil
        controller.GetClass = inherited("WithoutMorale", function() end)
        scan(16, "unavailable")
        if arg[2] == "1" then assert(health[#health]:find("property absent")) end
        possess(object(19))
        controller.MoraleComponent = component
        scan(17, "available")
        history = nil
        scan(18, "history unavailable")
        history = {}
        damage("Reappeared")
        scan(19, "available")
        damage("Yell")
        scan(20, "available")
        do
            local eligibility = loaded["npc/eligibility"]
            local react, combat, find =
                eligibility.canReact, eligibility.combatActivity, helpers.FindOrAddFName
            eligibility.canReact, eligibility.combatActivity, helpers.FindOrAddFName =
                yes, no, named
            local state =
                { role = "suspect", decision = 7, frameSeq = 7, pause = 500, willingness = 0.5 }
            local channel = session.channel
            local incoming, adaptive, token = channel.incoming, channel.adaptive, channel.connected
            channel.connected = "0000000000000001"
            channel.incoming = {
                states = { state },
                token = channel.connected,
                session = session.session,
                seq = 7,
            }
            channel.adaptive = true
            local patient = {
                id = 1,
                role = "suspect",
                shadow = state,
                eligible = true,
                inSight = true,
                pressure = 7,
                moraleOverride = false,
            }
            actor.bIsFleeing, actor.bIsMoving, actor.WasRecentlyYelledAt = false, false, yes
            local value, calls = 0.5, 0
            component.GetMorale = function() return value end
            component.LowerMoraleOnCharacter = function(_, who, amount, reason)
                assert(who == actor and reason:ToString() == "HumanFactorCooperation")
                calls = calls + 1
                value = value - amount * 1.0372
            end
            local function challenge(t)
                session.gameSeconds = t
                patient.response = {
                    started = t - 1,
                    time = os.time(),
                    first = 7,
                    last = 7,
                    direct = true,
                    face = 1,
                }
                loaded["npc/expressions"].express(
                    controller,
                    actor,
                    patient,
                    component,
                    value,
                    true,
                    false
                )
            end
            controller.MoraleComponent = nil
            lookup = component
            challenge(21)
            assert(calls == 0)
            lookup = nil
            controller.MoraleComponent = component
            challenge(22)
            assert(calls == 1 and not patient.moraleBlocked and patient.moraleSpent <= 0.012)
            challenge(23)
            assert(calls == 1)
            challenge(29)
            assert(
                calls == 2
                    and not patient.moraleBlocked
                    and math.abs(patient.moraleSpent - (0.5 - value)) < 1e-7
                    and value >= 0.48
            )
            local function response(willingness, pause)
                patient.nextMorale, patient.moraleSpent = nil, nil
                value = 0.5
                state.willingness, state.pause = willingness, pause
                challenge(36)
                return 0.5 - value
            end
            assert(response(0.2, 1500) == 0)
            assert(response(0.2, 500) > 0)
            assert(response(0.2, 500) < response(0.5, 500))
            local oldSight, oldTarget = session.sightCache, controller.TargetingComponent
            local getWorld, distance = actor.GetWorld, actor.GetDistanceTo
            local world, first, second, target = object(71), object(72), object(73), object(74)
            first.GetWorld = function() return world end
            second.GetWorld, actor.GetWorld = first.GetWorld, first.GetWorld
            actor.GetDistanceTo = function() return 450 end
            local sight = { pawn = actor, officers = { first } }
            session.sightCache = { [controller:GetAddress()] = sight }
            controller.TargetingComponent, target.GetOwner = target, controllerOwner
            target.GetKnownFriendlyCount, target.GetTimeSinceLastSeenFriendly = zero, zero
            local alone = response(0.5, 500)
            sight.officers[2] = second
            local surrounded = response(0.5, 500)
            assert(surrounded > alone)
            actor.SuppressionAmount = 1
            assert(response(0.5, 500) > surrounded)
            actor.SuppressionAmount, actor.bAimingAtTarget = 0, true
            target.GetKnownFriendlyCount = function() return 1 end
            assert(response(0.5, 500) < alone)
            controller.TargetingComponent, session.sightCache = oldTarget, oldSight
            actor.GetWorld, actor.GetDistanceTo = getWorld, distance
            actor.SuppressionAmount, actor.bAimingAtTarget = nil, nil
            patient.role, state.role = "civilian", "civilian"
            response(0.8, 500)
            for t = 42, 72, 6 do
                challenge(t)
            end
            assert(value >= 0.48 and patient.moraleSpent <= 0.020001)
            patient.recent, patient.response.challenged = true, nil
            local sequence = session.sequence
            session.sequence = 8
            loaded["npc/expressions"].awaitResponse(patient)
            assert(patient.pending.first == 7 and patient.pending.last == 8)
            assert(patient.refreshForecast and patient.pending.started == 71)
            session.sequence = sequence
            channel.incoming, channel.adaptive, channel.connected = incoming, adaptive, token
            eligibility.canReact, eligibility.combatActivity, helpers.FindOrAddFName =
                react, combat, find
            component.GetMorale = zero
        end
        pre()
        if arg[2] == "1" then
            assert(health[#health - 1]:find("map travel") or health[#health]:find("map travel"))
        end
        local emitted = 0
        for _, line in ipairs(events) do
            if line:find("\"moraleHistory\"") then
                emitted = emitted + 1
                assert(line:find("\"Yell\""))
                assert(line:find("\"previousMorale\":0") and line:find("\"previousStress\":3"))
            end
        end
        assert(emitted == 1)
        post()
        session.session, session.nextId, session.worldName = "1-2-4", 0, "\"World .Gas\""
        lookup = nil
        possess(object(17))
        actor.GetClass = class("SuspectCharacter")
        controller.GetClass = inherited("SuspectController", controller.GetClass)
        scan(1, "unavailable")
        if arg[2] == "1" then
            assert(health[#health]:find("\"declaredBy\":\"CyberneticController\""))
        end
        if arg[2] == "1" then
            assert(events[#events]:find("\"moraleStatus\":\"unavailable\""))
            controller.IsA = function(_, cls)
                return cls == "/Script/ReadyOrNot.CyberneticController"
            end
            controller.HasAnyFlags, controller.GetFullName = no, function() return "controller" end
            component.GetOuter = function() return controller end
            component.GetFullName = function() return "morale" end
            local context = { get = function() return controller end }
            constructors[loaded["core/helpers"].moraleClass](component)
            assert(health[#health]:find("\"event\":\"constructed\""))
            local componentContext = { get = function() return component end }
            callbacks[endPlayPath](componentContext, { get = zero })
            assert(
                health[#health]:find("\"endPlayReason\":0")
                    and health[#health]:find("\"traceSequence\":")
            )
            callbacks[endPlayPath](componentContext, 2)
            assert(health[#health]:find("\"endPlayReason\":2"))
            callbacks[possessPath](context)
            assert(health[#health]:find("\"direct\":\"null\""))
            controller.MoraleComponent = component
            callbacks[possessPath .. " post"](context)
            assert(health[#health]:find("\"direct\":\"morale@d\""))
        end
        controller.MoraleComponent = component
        component.OwnerCharacter = nil
        assert(not scan(4.2, "unavailable").component)
        if arg[2] == "1" then
            count = #health
            controller.MoraleComponent = setmetatable(
                { GetAddress = function() return 31 end },
                { __index = component }
            )
            scan(4.3, "unavailable")
            scan(4.4, "unavailable")
            assert(#health == count + 1 and health[#health]:find("morale@1f"))
            controller.MoraleComponent = component
        end
        component.OwnerCharacter = actor
        assert(scan(5, "available").morale == 0)
        controller.MoraleComponent = { IsValid = no, GetAddress = function() return 28 end }
        lookup = component
        session.previous[1].npc.moraleCheck = 5
        assert(scan(6, "available").source == "component lookup")
        assert(not events[#events]:find("moraleProposalSeq"))
        controller.MoraleComponent = nil
        setmetatable(controller, {
            __index = function(_, key)
                if key == "MoraleComponent" then error("unreadable") end
            end,
        })
        assert(scan(7, "available").source == "component lookup")
        lookup = nil
        assert(scan(8, "unavailable").source == "property access failed")
        pawnComponent = component
        assert(not scan(9, "unavailable").component)
        component.GetOwner = pawnOwner
        assert(scan(10, "available").source == "pawn lookup")
        component.HasAnyInternalFlags = yes
        assert(not scan(11, "unavailable").component)
        if arg[2] == "1" then assert(health[#health - 1]:find("\"pendingKill\":true")) end
        pre()
        post()
        session.session, session.nextId, session.worldName = "1-2-5", 0, "\"World .Gas\""
        possess(object(21))
        controller.MoraleComponent = component
        component.HasAnyInternalFlags = no
        component.GetOwner = controllerOwner
        count = #health
        actor.IsA = function(_, name) return name == "/Script/ReadyOrNot.SWATCharacter" end
        actor.IsPlayerControlled, actor.HasAnyFlags = no, no
        controller.IsA, controller.HasAnyFlags = yes, no
        local officer = scan(1, nil, "swat")
        assert(not officer.component and not officer.morale and not officer.source)
        assert(
            not events[#events]:lower():find("morale") and not events[#events]:find("damageKeys")
        )
        if arg[2] == "1" then
            controller.IsA, controller.HasAnyFlags = yes, no
            constructors[loaded["core/helpers"].moraleClass](component)
            callbacks[possessPath]({ get = function() return controller end })
            assert(#health == count)
        end
        pre()
        post()
        env.StaticFindObject, env.HFSubmit, session.enabled = oldFind, oldSubmit, true
    end
    return
end

local root = os.getenv("HF_SCRIPTS") or (arg[0]:match("^(.*[/\\])") or "") .. "../../mod/Scripts"
local function noop() end
local function yes() return true end
local events, saved, loops, readers, keys, hooks = {}, {}, {}, {}, {}, {}
local loaders = {}
local beforeTravel
---@type table<string, table|function|boolean>
local loaded = { UEHelpers = {} }
local env = setmetatable({
    package = { loaded = loaded },
    print = noop,
    io = { open = function() return io.tmpfile() end },
    ModRef = {
        SetSharedVariable = function(_, k, v) saved[k] = v end,
        GetSharedVariable = function(_, k) return saved[k] end,
    },
    Key = {},
    ModifierKey = {},
    EObjectFlags = { RF_ClassDefaultObject = 1, RF_ArchetypeObject = 2 },
    RegisterHook = function(_, fn)
        hooks[#hooks + 1] = fn
        return #hooks, #hooks
    end,
    RegisterKeyBind = function(_, _, fn) keys[#keys + 1] = fn end,
    ExecuteInGameThread = function(fn) fn() end,
    LoopInGameThreadWithDelay = function(_, fn)
        loops[#loops + 1] = fn
        return #loops
    end,
    CancelDelayedAction = function(n) loops[n] = false end,
    LoopAsync = function(_, fn) readers[#readers + 1] = fn end,
    RegisterLoadMapPreHook = function(fn) beforeTravel = fn end,
    RegisterLoadMapPostHook = noop,
}, { __index = _G })
function env.require(name)
    if loaded[name] then return loaded[name] end
    if not loaders[name] then
        local f = assert(io.open(root .. "/" .. name .. ".lua"))
        local code = f:read("a")
        f:close()
        loaders[name] = assert(load("return function()\n" .. code .. "\nend", name, "t", env))()
    end
    loaded[name] = loaders[name]() or true
    return loaded[name]
end
local start = assert(loadfile(root .. "/main.lua", "t", env))
start()
local old = loaded["core/session"]
local oldMetrics = loaded["core/telemetry"].metrics
old.previous[1] = { npc = {} }
old.channel.candidate = { states = {} }
assert(#keys == 12 and #hooks == 6 and #readers == 1 and #loops == 1)
start()
loops[1]()
assert(not loops[1] and readers[1]() and loops[2] and old ~= loaded["core/session"])
assert(not oldMetrics.ready and not next(old.previous) and not old.channel.candidate)
local fields = loaded["npc/sampling"]({}, {}, 1, false, nil)
assert(fields:find("\"eligibleIds\":[]", 1, true))
do
    local reads = 0
    local pawn = {
        K2_GetActorLocation = function()
            reads = reads + 1
            return { X = 600, Y = 0, Z = 0 }
        end,
    }
    local seen = { { pawn = pawn, stage = "calm", npc = { role = "civilian" } } }
    local sample = loaded["npc/sampling"]
    loaded["core/session"].settings = { memory = 0 }
    assert(not sample(seen, {}, 1, false):find("\"places\"") and reads == 0)
    loaded["core/session"].settings = nil
    assert(sample(seen, {}, 2, false):find("1/0/0") and reads == 1)
end
local life, helpers, telemetry =
    loaded["core/session"], loaded["core/helpers"], loaded["core/telemetry"]
local channel, npc = life.channel, { role = "swat", id = 1, key = "pawn", retired = {} }
life.previous, life.sequence, life.session, life.gameSeconds = { { npc = npc } }, 20, "s", 10
channel.connected, channel.reportedSession, channel.adaptive = "t", "s", true
telemetry.emit = function(name) events[name] = (events[name] or 0) + 1 end
telemetry.interventionResult = noop
local function fixedKey() return "pawn" end
helpers.pawnKey = fixedKey
loaded["ui/notifications"].notify = noop
local poll = loaded["core/bridge"].shadowPoll
local function send(seq, token, session)
    channel.candidate = {
        seq = seq,
        token = token or "t",
        session = session or "s",
        stamp = os.time(),
        states = { { role = "swat" } },
    }
    poll()
end
channel.tick = { seq = 18, session = "s", token = "t", time = os.time(), started = 9 }
send(18)
assert(events.frameReceived == 1 and not channel.tick)
local first = npc.shadow
channel.incoming.stamp = os.time() - 2
send(18)
assert(npc.shadow == first and first.frameSeq == 18)
assert(channel.incoming.stamp == channel.candidate.stamp)
send(12)
assert(
    not channel.adaptive and not channel.incoming and not npc.shadow and events.frameRejected == 1
)
send(19, "new")
send(19, "new")
assert(npc.shadow.frameSeq == 19)
send(20)
assert(not npc.shadow)
life.session = "next"
send(1, "new", "next")
send(1, "new", "next")
assert(npc.shadow.frameSeq == 1)
channel.candidate = { seq = 0, token = "fresh", session = "-", stamp = os.time() }
assert(poll() and not channel.incoming and not channel.adaptive)
assert(not poll())
send(1, "fresh", "next")
send(1, "fresh", "next")
assert(npc.shadow.frameSeq == 1)
local edits = loaded["npc/interventions"]
local write, clear, recover = edits.responseField, edits.clearResponse, edits.recoverResponse
local value, ceiling = 100, 120
local object = setmetatable({
    IsValid = yes,
    HasAnyFlags = function() return false end,
    GetAddress = function() return 10 end,
}, {
    __index = function() return value end,
    __newindex = function(_, _, v) value = math.min(v, ceiling) end,
})
local function apply() write(npc, object, "FocusTurnSpeed", 10, yes) end
channel.adaptive = true
apply()
apply()
apply()
assert(value == 110 and not events.responseHeld)
life.gameSeconds = 11
apply()
life.gameSeconds = 12
apply()
clear(npc)
assert(
    events.responseHeld == 1
        and value == 100
        and not saved["HumanFactor.Response.pawn.FocusTurnSpeed"]
)
ceiling = 105
apply()
clear(npc)
local key = "HumanFactor.Response.pawn.FocusTurnSpeed"
assert(value == 105 and saved[key]:sub(1, 1) == "?" and events.responseUnresolved == 1)
local fresh = { role = "civilian" }
local controller = { Pawn = object, IsValid = yes, GetAddress = function() return 11 end }
rawset(object, "Controller", controller)
recover(controller, object, fresh)
assert(fresh.retired.FocusTurnSpeed and saved[key] and value == 105)
do
    local reads, current = 0, 100
    local delayed = setmetatable({ IsValid = yes, HasAnyFlags = function() return false end }, {
        __index = function()
            reads = reads + 1
            if reads == 3 then error("readback unavailable") end
            return current
        end,
        __newindex = function(_, _, v) current = v end,
    })
    local actor = { id = 42, role = "swat", shadow = npc.shadow, retired = {} }
    write(actor, delayed, "TurnDegreesPerSecond", 10, yes)
    assert(reads >= 4 and current == 100 and actor.retired.TurnDegreesPerSecond)
    assert(not saved["HumanFactor.Response.pawn.TurnDegreesPerSecond"])
end
local function no() return false end
local function actor(address)
    return setmetatable({
        IsValid = yes,
        HasAnyFlags = no,
        GetAddress = function() return address end,
        IsA = function(_, name)
            return name:match("Suspect") or name:match("BaseCombatActivity")
        end,
    }, {
        __index = function(_, name)
            if name:match("^Is") then return no end
        end,
    })
end
do
    local c, p, world = actor(80), actor(81), actor(82)
    c.Pawn, p.Controller = p, c
    c.IsA, p.IsA, p.IsDeadOrUnconscious = yes, yes, yes
    c.GetWorld = function() return world end
    p.GetWorld, p.Stress, p.CombatState = c.GetWorld, 2, 1
    local previous, emit, name = life.previous, telemetry.emit, life.worldName
    life.previous, life.worldName = {}, "\"Mission\""
    local lines = {}
    telemetry.emit = function(event, data) lines[#lines + 1] = event .. data end
    local function scan()
        local seen = {}
        assert(loaded["npc/observation"].character(c, 82, "swat", seen, false, {}, {}))
        life.previous = seen
    end
    scan()
    scan()
    assert(#lines == 1 and lines[1]:match("^character"))
    p.CombatState = 2
    scan()
    assert(#lines == 2 and lines[2]:find("\"combatState\":2"))
    assert(lines[2]:find("\"previousStress\":2") and not lines[2]:find("\"morale\""))
    life.previous, telemetry.emit, life.worldName = previous, emit, name
    life.ids, life.nextId = {}, 0
end
local function combatant(id)
    local c, p, a, t = actor(id), actor(id + 10), actor(id + 20), actor(id + 30)
    p.Controller, p.bActionsLocked, p.bIsPlayingSurrenderAnim, p.bIsPairedInteractionPlaying =
        c, false, false, false
    p.bForceFiringEnabled, p.bIsFleeing, p.IsActiveForCombat = false, false, yes
    p.FocusTurnSpeed, p.TurnDegreesPerSecond = 10, 80
    c.Pawn, c.IsSuspect, c.bStopDecisionMaking, c.CurrentActivity = p, yes, false, a
    c.TargetingComponent, c.GetCombatActivity = t, function() return a end
    a.GetActivityStatus, a.GetOwningController, a.GetCharacter =
        function() return 2 end, function() return c end, function() return p end
    a.CurrentScriptedFireAt, a.CurrentScriptedLookAt =
        { TimeRemaining = 0, bOverrideTargetedEnemy = false }, { TimeRemaining = 0 }
    t.GetOwner = a.GetOwningController
    t.RequiredTimeTrackingTarget, t.LastKnownTrackingTime = 0.1352, 26.208
    t.GetRequiredTrackingTime = function() return t.RequiredTimeTrackingTarget end
    t.GetLastKnownTrackingTimeConfig = function() return t.LastKnownTrackingTime end
    local state = {
        role = "suspect",
        combatTiming = true,
        frameSeq = 1,
        turn = -17,
        settle = 30,
        tracking = -12,
    }
    channel.incoming.states[id] = state
    return c,
        p,
        { id = id, role = "suspect", eligible = true, shadow = state, key = helpers.pawnKey(p) }
end
helpers.pawnKey = function(o) return tostring(o:GetAddress()) end
do
    local controller, pawn, suspect = combatant(8)
    controller.CurrentActivity = nil
    controller.GetAwarenessState = function() return 1 end
    local state = suspect.shadow
    suspect.inSight, state.combatTiming, state.decision = false, false, 2
    suspect.pending = { first = 2, last = 2, started = life.gameSeconds }
    assert(edits.responsiveness(controller, pawn, suspect))
    assert(pawn.FocusTurnSpeed < 10 and pawn.TurnDegreesPerSecond == 80)
    assert(controller.TargetingComponent.RequiredTimeTrackingTarget == 0.1352)
    clear(suspect)
    suspect.pending.started = life.gameSeconds - 4
    assert(not edits.responsiveness(controller, pawn, suspect))
    assert(pawn.FocusTurnSpeed == 10)
end
do
    local controller, pawn, suspect = combatant(9)
    local target = controller.TargetingComponent
    local state = suspect.shadow
    suspect.recoveryBlocked = true
    state.turn, state.settle, state.tracking = 0.25, 0.5, -0.75
    local function apply() assert(edits.responsiveness(controller, pawn, suspect)) end
    apply()
    apply()
    assert(math.abs(pawn.FocusTurnSpeed - 10.025) < 1e-6)
    assert(math.abs(pawn.TurnDegreesPerSecond - 80.2) < 1e-5)
    assert(math.abs(target.RequiredTimeTrackingTarget - 0.135876) < 1e-8)
    assert(math.abs(target.LastKnownTrackingTime - 26.208 * 0.9925) < 1e-6)
    state.turn = -0.5
    apply()
    assert(pawn.FocusTurnSpeed > 10)
    life.gameSeconds = life.gameSeconds + 1
    apply()
    assert(math.abs(pawn.FocusTurnSpeed - 9.95) < 1e-6)
    clear(suspect)
    assert(pawn.FocusTurnSpeed == 10 and target.RequiredTimeTrackingTarget == 0.1352)
    target.GetRequiredTrackingTime = function() error("missing getter") end
    pawn.TurnDegreesPerSecond = nil
    apply()
    assert(pawn.FocusTurnSpeed < 10 and not pawn.TurnDegreesPerSecond)
    assert(target.RequiredTimeTrackingTarget == 0.1352 and target.LastKnownTrackingTime < 26.208)
    clear(suspect)
    target.GetRequiredTrackingTime = function() return 0.1352 end
    apply()
    assert(
        target.RequiredTimeTrackingTarget == 0.1352 and suspect.retired.RequiredTimeTrackingTarget
    )
    clear(suspect)
end
local c, p, s = combatant(4)
local c2, p2, s2 = combatant(5)
do
    local controller, pawn, suspect = combatant(55)
    local target = controller.TargetingComponent
    suspect.helpAction = { IsValid = yes, OwningController = controller }
    controller.CallForHelpCoolDownDuration, suspect.shadow.help = 10, 10
    assert(edits.responsiveness(controller, pawn, suspect))
    assert(
        target.RequiredTimeTrackingTarget > 0.1352 and controller.CallForHelpCoolDownDuration == 11
    )
    pawn.Controller, controller.Pawn = nil, nil
    target.LastKnownTrackingTime = 19
    clear(suspect)
    assert(
        target.RequiredTimeTrackingTarget == 0.1352 and controller.CallForHelpCoolDownDuration == 10
    )
    assert(pawn.FocusTurnSpeed == 10 and target.LastKnownTrackingTime == 19)

    pawn.Controller, controller.Pawn = controller, pawn
    assert(edits.responsiveness(controller, pawn, suspect))
    local held = target.RequiredTimeTrackingTarget
    controller.Pawn = actor(90)
    clear(suspect)
    assert(held > 0.1352 and target.RequiredTimeTrackingTarget == held)
    assert(controller.CallForHelpCoolDownDuration == 11)
end
do
    local actorController, pawn, civilian = combatant(6)
    actorController.CurrentActivity, actorController.GetEscortedCharacterActivity = nil, noop
    pawn.bPreArrested, pawn.bMovementLocked, pawn.bIsMoving = false, false, false
    pawn.CivilianCowerActivityDuration = 10
    pawn.CivilianCowerActivities = {
        ForEach = function(_, visit)
            visit(1, { get = function() return pawn end })
        end,
    }
    civilian.role, civilian.cowerCount, civilian.hesitating = "civilian", 1, true
    civilian.shadow.role, civilian.shadow.cower = "civilian", 10
    civilian.pendingDecision, civilian.shadow.decision = 2, 2
    local move, restore = loaded["npc/movement"], loaded["npc/restoration"]
    local marker = "HumanFactor.Cower." .. civilian.key
    assert(move.cowerDuration(actorController, pawn, civilian, life.gameSeconds))
    assert(pawn.CivilianCowerActivityDuration == 11 and saved[marker] == "10 11")
    saved[marker] = "9 11"
    assert(not move.cowerDuration(actorController, pawn, civilian, life.gameSeconds))
    restore.releaseLimit(civilian, true)
    assert(civilian.cowerRetired and pawn.CivilianCowerActivityDuration == 11)
    assert(saved[marker] == "9 11" and not restore.edits.cowers[civilian])
    saved[marker] = "1e999 11"
    assert(not restore.restoreLimit(pawn, marker, true))
    assert(pawn.CivilianCowerActivityDuration == 11)
    saved[marker] = "10 11"
    assert(restore.restoreLimit(pawn, marker, true))
    assert(pawn.CivilianCowerActivityDuration == 10 and not saved[marker])
end
do
    local _, pawn, suspect = combatant(7)
    local marker = "HumanFactor.Response." .. suspect.key .. ".FocusTurnSpeed"
    suspect.retired = {}
    write(suspect, pawn, "FocusTurnSpeed", 6, yes)
    local held = pawn.FocusTurnSpeed
    assert(held > 10 and saved[marker])
    saved[marker] = "9 11 other"
    write(suspect, pawn, "FocusTurnSpeed", 6, yes)
    assert(suspect.retired.FocusTurnSpeed and pawn.FocusTurnSpeed == held)
    assert(saved[marker] == "9 11 other")

    local emit = telemetry.emit
    telemetry.emit = function(name)
        emit(name)
        if name == "responseProposal" then pawn.TurnDegreesPerSecond = 82 end
    end
    local attempts = events.responseAttempt
    write(suspect, pawn, "TurnDegreesPerSecond", 6, yes)
    telemetry.emit = emit
    assert(pawn.TurnDegreesPerSecond == 82 and attempts == events.responseAttempt)
    assert(not saved["HumanFactor.Response." .. suspect.key .. ".TurnDegreesPerSecond"])
end
local function respond()
    if not edits.responsiveness(c, p, s) then clear(s) end
end
local combatReads, getCombat = 0, c.GetCombatActivity
c.GetCombatActivity = function()
    combatReads = combatReads + 1
    return getCombat()
end
respond()
c.GetCombatActivity = getCombat
assert(combatReads == 2) -- Eligibility and the separate scripted fire check
assert(p.FocusTurnSpeed > 9.39 and p.FocusTurnSpeed < 9.41 and p2.FocusTurnSpeed == 10)
assert(
    c.TargetingComponent.RequiredTimeTrackingTarget > 0.143
        and math.abs(c.TargetingComponent.LastKnownTrackingTime - 26.208 * 0.94) < 1e-6
)
assert(edits.responsiveness(c2, p2, s2))
for _ = 1, 50 do
    respond()
end
assert(p.TurnDegreesPerSecond > 75.19 and c.TargetingComponent.LastKnownTrackingTime < 25)
life.gameSeconds = life.gameSeconds + 4
respond()
assert(p.FocusTurnSpeed > 8.79 and p.FocusTurnSpeed < 8.81 and p2.FocusTurnSpeed > 9.39)
p.FocusTurnSpeed = 11
respond()
assert(s.retired.FocusTurnSpeed and p.FocusTurnSpeed == 11)
c.CurrentActivity.CurrentScriptedFireAt.TimeRemaining = 1
respond()
assert(p.TurnDegreesPerSecond == 80 and p.FocusTurnSpeed == 11)
assert(
    c.TargetingComponent.RequiredTimeTrackingTarget == 0.1352
        and c.TargetingComponent.LastKnownTrackingTime == 26.208
)
c.CurrentActivity.CurrentScriptedFireAt.TimeRemaining = 0
s.shadow.combatTiming = nil
respond()
assert(p.TurnDegreesPerSecond == 80)
s.shadow.combatTiming = true
p.IsIncapacitated = yes
respond()
assert(p.TurnDegreesPerSecond == 80)
s2.helpAction = { IsValid = yes, OwningController = c2 }
c2.CallForHelpCoolDownDuration, s2.shadow.help = 10, 10
assert(edits.responsiveness(c2, p2, s2) and c2.CallForHelpCoolDownDuration == 11)
s2.shadow.help = nil
assert(edits.responsiveness(c2, p2, s2) and c2.CallForHelpCoolDownDuration == 10)
c2.IsValid = no
c2.Pawn = nil
clear(s2)
assert(p2.FocusTurnSpeed == 10 and p2.TurnDegreesPerSecond == 80)
local turnKey = "HumanFactor.Response." .. s2.key .. ".FocusTurnSpeed"
assert(not saved[turnKey])
saved[turnKey], p2.FocusTurnSpeed = "10 9 " .. s2.key, 9
local replacement = actor(99)
replacement.Pawn, p2.Controller = p2, replacement
assert(recover(replacement, p2, s2))
assert(p2.FocusTurnSpeed == 10 and p2.TurnDegreesPerSecond == 80)
do
    local move = loaded["npc/movement"]
    local function speed(pace)
        local controller, pawn, officer = combatant(8)
        officer.role, officer.officerKind, officer.activity =
            "swat", "squad", controller.CurrentActivity
        officer.shadow.role, officer.shadow.pace = "swat", pace
        controller.GetCombatActivity = noop
        controller.GetFallinActivity = function() return officer.activity end
        controller.GetActivityQueueCount = function() return 0 end
        controller.GetMoveStatus = function() return 3 end
        controller.IsMoving = yes
        pawn.IsActiveForMovement, pawn.bIsMoving, pawn.bIsCrouched = yes, true, false
        pawn.bMovementLocked, pawn.bIsWaiting = false, false
        local movement = actor(130)
        movement.GetCharacterOwner = function() return pawn end
        pawn.CharacterMovement = movement
        movement.MovementMode, movement.MaxWalkSpeed = 1, 400
        assert(move.modulate(controller, pawn, officer, "spacing", life.gameSeconds))
        local limit = movement.MaxWalkSpeed
        local restore = loaded["npc/restoration"]
        local key = "HumanFactor.Pace." .. officer.key
        local savedPace = saved[key]
        restore.releaseLimit(officer, false)
        assert(movement.MaxWalkSpeed == 400)
        local successor = actor(131)
        pawn.CharacterMovement, successor.MaxWalkSpeed = successor, limit
        successor.GetCharacterOwner, saved[key] = movement.GetCharacterOwner, savedPace
        assert(restore.restoreLimit(successor, key) and not saved[key])
        assert(successor.MaxWalkSpeed == limit)
        return limit
    end
    assert(speed(7) == 372 and speed(13) == 348 and speed(19) == 324)
end
local resets = {}
env.HFSettings = function(request)
    if request == "end" or request == "travel" then resets[#resets + 1] = request end
end
loaded["core/lifecycle"].travel()
beforeTravel()
assert(table.concat(resets, " ") == "end travel")
do
    local attempts = {}
    env.RegisterHook = function(path)
        local name = path:match(":(%w+)$")
        attempts[name] = (attempts[name] or 0) + 1
        if name == "DoCommand" and attempts[name] <= 5 then return -1 end
        if name == "GiveStackUpCommand" and attempts[name] == 1 then return nil end
        return 1
    end
    loaded["swat/commands"] = nil
    local commands = env.require("swat/commands")
    for _, seconds in ipairs({ 2, 6, 14, 30, 61 }) do
        commands.ensureHooks(seconds)
        assert(not life.orders.orderHooks)
    end
    commands.ensureHooks(62)
    assert(life.orders.orderHooks and attempts.DoCommand == 6)
    assert(attempts.OnOpen == 1 and attempts.GiveStackUpCommand == 2)
end
print("Ordered frames, reconnect, elapsed persistence, restoration and clamp quarantine passed")
