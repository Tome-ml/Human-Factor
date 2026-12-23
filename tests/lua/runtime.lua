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
    env.PropertyTypes = { FloatProperty = {} }
    env.StaticFindObject = function(path)
        assert(path == "/Script/ReadyOrNot.BaseCombatActivity")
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
        assert(display.overlayOn and toggle and not display.panel)
        local function localObject(id)
            local item = object(id)
            item.GetWorld, item.GetFullName = new.GetWorld, function() return "obj" .. id end
            return item
        end
        local hud, canvas, tree = localObject(100), localObject(101), localObject(102)
        local created, writes, attached, traces = 0, 0, 0, 0
        local function noop() end
        env.FText = function(text) return text end
        env.StaticFindObject = function(name) return { IsValid = yes, name = name } end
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
                "SetHorizontalAlignment",
                "SetVerticalAlignment",
                "SetMinDesiredWidth",
                "SetHeightOverride",
                "SetColorAndOpacity",
                "SetFillColorAndOpacity",
                "SetAnchors",
                "SetOffsets",
                "SetZOrder",
                "SetPercent",
            }) do
                item[name] = noop
            end
            item.SetVisibility = function(self, v) self.visibility = v end
            item.SetText = function(self, text)
                writes = writes + 1
                self.text = text
            end
            item.SetContent, item.AddChildToVerticalBox =
                function() return item end, function() return item end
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
            assert(attached == 1 and root.visibility == 3)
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
        loops[2]()
        assert(display.panel and attached == 1)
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
        local system = helpers.GetKismetSystemLibrary()
        system.LineTraceSingle = function(_, p, _, endpoint, channel, _, _, _, out, ignore)
            assert(p == localPawn and endpoint.X == 3001 and channel == 0 and ignore)
            traces = traces + 1
            out.bBlockingHit, out.HitObjectHandle =
                true, { Actor = { Get = function() return hit end } }
            return hit ~= nil
        end
        helpers.GetKismetSystemLibrary = function() return system end
        new.LineOfSightTo = function() return clear end
        local function target(id, role)
            local actor, controller = localObject(110 + id), localObject(120 + id)
            actor.bHidden, actor.WasRecentlyRendered, actor.Controller, controller.Pawn =
                false, function() return rendered end, controller, actor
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
        local panel = display.panel.labels
        assert(
            display.inspect == 1
                and panel.identity.text:find("CIVILIAN")
                and panel.native.text:find("Health %-/%-")
        )
        assert(panel.stimulus.text:find("Gain") and panel.learning.text:find("aggressive noise"))
        session.previous[1].moraleStatus = "unavailable"
        refresh()
        assert(panel.warning.text == "Morale unavailable: Civilian #1")
        session.previous[1].moraleStatus = "available"
        refresh()
        assert(panel.warning.text == "")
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
        assert(writes == before and display.panel.labels == panel)
        clear = false
        refresh()
        assert(
            not display.inspect
                and panel.identity.text == ""
                and display.panel.track.visibility == 1
        )
        clear, rendered = true, false
        refresh()
        assert(not display.inspect)
        rendered, hit = true, two
        refresh()
        assert(
            display.inspect == 2
                and panel.identity.text:find("SWAT")
                and panel.work.text:find("Assist idle")
        )
        assert(not panel.native.text:find("Morale") and panel.native.text:find("Stress"))
        assert(
            not panel.stimulus.text:find("Gain")
                and not panel.learning.text:find("aggressive noise")
        )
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
        assert(panel.work.text:find("Owner self") and panel.work.text:find("Learned pick yes"))
        orders.sweep = nil
        for _ = 1, 24 do
            session.gameSeconds = session.gameSeconds + 1.1
            emit("aggressiveStimulus", ",\"id\":1,\"role\":\"civilian\",\"eligible\":true")
        end
        local peak = HFDevelopmentFrame(1)
        assert(
            peak:find("window=16")
                and peak:find("saturated=true")
                and tonumber(peak:match("hits=(%d+)")) > 0
        )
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
        assert(peak:match("hits=(%d+)") == recovered:match("hits=(%d+)"))
        env.HFDevelopmentFrame = function() return "session=wrong\nid=2\nprofile=stale\n" end
        refresh()
        assert(not panel.model.text:find("stale") and panel.totals.text:find("Proposed  %-"))
        bridge.shadowPoll()
        refresh()
        assert(panel.model.text:find("unavailable") and not session.channel.adaptive)
        env.HFDevelopmentFrame = nil
        hit = nil
        refresh()
        assert(not display.inspect and panel.work.text == "")
        toggle()
        local calls = traces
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
        pre()
        assert(not display.panel and attached == 0)
        post()
        loops[2]()
        assert(display.overlayOn and attached == 1)
        env.ModRef.OnUnload()
        assert(attached == 0)
    else
        assert(
            not loaded["ui/inspector"]
                and not loaded["ui/morale"]
                and not session.display
                and not toggle
                and not env.ModRef.OnUnload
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
            local incoming, adaptive = channel.incoming, channel.adaptive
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
            channel.incoming, channel.adaptive = incoming, adaptive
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
            end
        end
        assert(emitted == 1)
        session.session, session.nextId = "1-2-4", 0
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
        session.session, session.nextId = "1-2-5", 0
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
        env.StaticFindObject, env.HFSubmit, session.enabled = oldFind, oldSubmit, true
    end
    return
end

local root = os.getenv("HF_SCRIPTS") or (arg[0]:match("^(.*[/\\])") or "") .. "../../mod/Scripts"
local function noop() end
local function yes() return true end
local events, saved, loops, readers, keys, hooks = {}, {}, {}, {}, {}, {}
local loaders = {}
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
    RegisterHook = function(_, fn) hooks[#hooks + 1] = fn end,
    RegisterKeyBind = function(_, _, fn) keys[#keys + 1] = fn end,
    ExecuteInGameThread = function(fn) fn() end,
    LoopInGameThreadWithDelay = function(_, fn)
        loops[#loops + 1] = fn
        return #loops
    end,
    CancelDelayedAction = function(n) loops[n] = false end,
    LoopAsync = function(_, fn) readers[#readers + 1] = fn end,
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
assert(#keys == 9 and #hooks == 6 and #readers == 1 and #loops == 1)
start()
loops[1]()
assert(not loops[1] and readers[1]() and loops[2] and old ~= loaded["core/session"])
local fields = loaded["npc/sampling"]({}, {}, 1, false, nil)
assert(fields:find("\"eligibleIds\":[]", 1, true))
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
send(18)
local first = npc.shadow
send(18)
assert(npc.shadow == first and first.frameSeq == 18)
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
local c, p, s = combatant(4)
local c2, p2, s2 = combatant(5)
local function respond()
    if not edits.responsiveness(c, p, s) then clear(s) end
end
respond()
assert(p.FocusTurnSpeed > 9.39 and p.FocusTurnSpeed < 9.41 and p2.FocusTurnSpeed == 10)
assert(
    c.TargetingComponent.RequiredTimeTrackingTarget > 0.143
        and c.TargetingComponent.LastKnownTrackingTime == 26.208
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
assert(p2.FocusTurnSpeed < 10 and s2.retired.FocusTurnSpeed)
local replacement = actor(99)
replacement.Pawn, p2.Controller = p2, replacement
assert(recover(replacement, p2, s2))
assert(p2.FocusTurnSpeed == 10 and p2.TurnDegreesPerSecond == 80)
print("Ordered frames, reconnect, elapsed persistence, restoration and clamp quarantine passed")
