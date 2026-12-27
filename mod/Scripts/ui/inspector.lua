local life = require("core/session")
local channel, displayState, orders = life.channel, life.display, life.orders
local UEHelpers = require("UEHelpers")
local helpers = require("core/helpers")
local metrics = require("core/telemetry").metrics
local technical = require("ui/technical")
local cinematic = require("ui/cinematic")
local access = require("swat/access")

local overlayKey, visibleKey = "HumanFactor.DeveloperPanel", "HumanFactor.OverlayVisible"
displayState.overlayOn = ModRef:GetSharedVariable(visibleKey) ~= false
displayState.cinematic = false

local function linear(hex, alpha)
    local function component(value)
        local s = (value & 255) / 255
        if s <= 0.04045 then return s / 12.92 end
        return ((s + 0.055) / 1.055) ^ 2.4
    end
    return { R = component(hex >> 16), G = component(hex >> 8), B = component(hex), A = alpha or 1 }
end

local white, gray, muted = linear(0xDDDAD2), linear(0xB8B4AE), linear(0x99948C)
local red, charcoal = linear(0xC23836), linear(0x292727, 0.98)
local rule, thin = linear(0xA6A39E), linear(0x343130)
local background, transparent = linear(0x0D090A, 0.88), linear(0, 0)

local function detachPanel()
    local panel = displayState.panel
    displayState.inspect, displayState.panel = nil, nil
    if not panel then return end
    local function remove()
        cinematic.stop(panel)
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

-- UE4SS requires exact casing for cooked FMargin fields
local function padding(x, y, bottom)
    return { Left = x, Right = x, Top = y, top = y, Bottom = bottom, bottom = bottom }
end

local function loadedFont(path)
    local font = StaticFindObject("/Game/ReadyOrNot/Fonts/" .. path)
    if font and font:IsValid() and font:IsA("/Script/Engine.Font") then return font end
end

local function buildCard(panel, widget, card, box, film, fonts)
    card:SetBrushColor(background)
    card:SetPadding(padding(12, 12, 14))

    local barlow, sarpanch, rajdhani = fonts.barlow, fonts.sarpanch, fonts.rajdhani
    local function label(font, face, size, tracking)
        local item = widget("TextBlock")
        pcall(function()
            local style = item.Font
            style.Size = size
            style.LetterSpacing = tracking
            if font then style.FontObject = font end
            style.TypefaceFontName = FName(font and face or (size == 32 and "Bold" or "Regular"))
        end)
        return { label = item }
    end
    local function add(parent, child, gap)
        local slot = parent:AddChildToVerticalBox(child)
        if gap > 0 then slot:SetPadding(padding(0, gap, 0)) end
    end
    local function sized(child, height)
        local size = widget("SizeBox")
        size:SetWidthOverride(384)
        size:SetHeightOverride(height)
        assert(size:SetContent(child):IsValid())
        return size
    end
    local function fill(color)
        local border = widget("Border")
        border:SetPadding(padding(0, 0, 0))
        border:SetBrushColor(color)
        return border
    end
    local function place(parent, child, side, inset)
        local slot = parent:AddChildToOverlay(child)
        slot:SetHorizontalAlignment(side)
        slot:SetVerticalAlignment(2)
        if inset then slot:SetPadding(padding(5, 0, 0)) end
    end

    local header, identity = widget("Overlay"), widget("HorizontalBox")
    local role = label(sarpanch, "Bold", 10, 200)
    local id = label(sarpanch, "Medium", 10, 200)
    local mode = label(sarpanch, "Medium", 10, 100)
    identity:AddChildToHorizontalBox(role.label):SetVerticalAlignment(2)
    local slot = identity:AddChildToHorizontalBox(id.label)
    slot:SetPadding({ Left = 5 })
    slot:SetVerticalAlignment(2)
    place(header, identity, 1)
    place(header, mode.label, 3)
    add(box, sized(header, 17), 0)
    panel.labels.identity = { left = role, id = id, right = mode }

    local function fitted(text, side)
        local fit = widget("ScaleBox")
        fit:SetStretch(2)
        fit:SetStretchDirection(1)
        local align = fit:SetContent(text.label)
        align:SetHorizontalAlignment(side)
        align:SetVerticalAlignment(2)
        return fit
    end
    local function headline(key, font, size, spacing, height)
        local text = label(font, "SemiBold", size, spacing)
        local fit = fitted(text, 1)
        local group = sized(fit, height)
        add(box, group, 0)
        panel.labels[key] = { group = group, left = text }
    end
    headline("state", rajdhani, 32, 100, 53)
    headline("description", barlow, 11, 0, 22)

    if not film then
        local function cell(line, text, side)
            local cellSlot = line:AddChildToOverlay(fitted(text, side))
            cellSlot:SetHorizontalAlignment(0)
            cellSlot:SetVerticalAlignment(0)
            return cellSlot
        end
        for i = 1, technical.capacity do
            local line, surface, edge = widget("Overlay"), fill(thin), fill(thin)
            local left = label(barlow, "SemiBold", 10, 160)
            local right = label(barlow, "SemiBold", 10, 140)
            local heading = label(sarpanch, "Medium", 10, 100)
            left.slot, right.slot = cell(line, left, 1), cell(line, right, 3)
            heading.slot = cell(line, heading, 1)
            assert(surface:SetContent(line):IsValid())
            local group = widget("VerticalBox")
            add(group, sized(surface, 26), 0)
            add(group, sized(edge, 1), 0)
            add(box, group, 0)
            panel.labels[i] = {
                group = group,
                left = left,
                right = right,
                heading = heading,
                surface = surface,
                edge = edge,
            }
        end
        return
    end

    local function row(key, kind)
        local section, event = kind == "section", kind == "event"
        local group, line = widget("VerticalBox"), widget("Overlay")
        local left = section and label(sarpanch, "Medium", 10, 100)
            or label(barlow, "SemiBold", 10, 200)
        local right = label(barlow, "SemiBold", 10, 200)
        place(line, left.label, 1, not section)
        place(line, right.label, 3, not section)
        if event then
            local surface = fill(charcoal)
            assert(surface:SetContent(line):IsValid())
            line = surface
        end
        add(group, sized(line, section and 20 or event and 30 or 27), 0)
        if not event then add(group, sized(fill(section and rule or thin), 1), 0) end
        add(box, group, section and 11 or event and 4 or 0)
        panel.labels[key] = { group = group, left = left, right = right }
    end
    cinematic.rows(row)
end

local function viewport(layout, hud)
    local v = layout:GetViewportSize(hud)
    return v.X, v.Y
end

local function position(panel)
    local ok, width, height = pcall(viewport, panel.layout, panel.hud)
    if
        not ok
        or not helpers.finite(width)
        or not helpers.finite(height)
        or width <= 0
        or height <= 0
    then
        width, height = 1920, 1080
    end
    local span = math.min(0.22, math.max(0.18, 408 * height / (1080 * width), 282 / width))
    if panel.span == span then return end
    if panel.right then
        for i, card in ipairs({ panel.left, panel.right }) do
            local x = i == 1 and 0.025 or 0.975 - span
            card.slot:SetAnchors({
                Minimum = { X = x, Y = 0.09 },
                Maximum = { X = x + span, Y = 0.91 },
            })
            card.slot:SetOffsets(padding(0, 0, 0))
        end
        panel.span = span
        return
    end
    panel.slot:SetAnchors({
        Minimum = { X = 0.045, Y = 0.115 },
        Maximum = { X = 0.045 + span, Y = 0.895 },
    })
    panel.slot:SetOffsets(padding(0, 0, 0))
    panel.span = span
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
    local classes = {}
    local function widget(name)
        local class = classes[name] or StaticFindObject("/Script/UMG." .. name)
        assert(class:IsValid(), name .. " unavailable")
        classes[name] = class
        local item = StaticConstructObject(class, tree)
        assert(item:IsValid(), name .. " construction failed")
        return item
    end
    -- Matches W_LoadoutInformationBox and W_LoadoutInformationElement
    local fonts = {
        barlow = helpers.attempt(loadedFont, "Barlow/Barlow.Barlow"),
        sarpanch = helpers.attempt(loadedFont, "Sarpanch/Sarpanch.Sarpanch"),
        rajdhani = helpers.attempt(loadedFont, "Rajdhani/rajdhani.rajdhani"),
    }
    local film = displayState.cinematic
    local root = widget(film and "ScaleBox" or "CanvasPanel")
    root:SetVisibility(film and 1 or 3)
    local panel = {
        root = root,
        hud = hud,
        session = life.session,
        name = root:GetFullName(),
        layout = StaticFindObject("/Script/UMG.Default__WidgetLayoutLibrary"),
    }
    local function build(scale, side)
        local card, box = widget("Border"), widget("VerticalBox")
        scale:SetStretch(2)
        scale:SetStretchDirection(0)
        local alignment = scale:SetContent(card)
        assert(alignment:IsValid())
        alignment:SetHorizontalAlignment(side)
        alignment:SetVerticalAlignment(1)
        assert(card:SetContent(box):IsValid())
        local part = film and panel or { slot = root:AddChildToCanvas(scale) }
        part.labels = {}
        buildCard(part, widget, card, box, film, fonts)
        return part
    end
    if film then
        build(root, 1)
    else
        panel.left = build(widget("ScaleBox"), 1)
        panel.right = build(widget("ScaleBox"), 3)
    end
    displayState.panel = panel
    local slot = canvas:AddChildToCanvas(root)
    assert(slot:IsValid())
    ModRef:SetSharedVariable(overlayKey, panel.name)
    panel.slot = slot
    if not film then
        slot:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 1, Y = 1 } })
        slot:SetOffsets(padding(0, 0, 0))
    end
    slot:SetZOrder(100)
    return panel
end

local function tint(label, color)
    label:SetColorAndOpacity({ SpecifiedColor = color, ColorUseRule = 0 })
end

local function writeLabel(row, text, color)
    if row.text == text and (text == "" or row.color == color) then return end
    local label = row.label
    assert(label:IsValid())
    if row.text ~= text then
        if row.text == nil or (row.text == "") ~= (text == "") then
            label:SetVisibility(text == "" and 1 or 3)
        end
        if text ~= "" then label:SetText(FText(text)) end
        row.text = text
    end
    if text ~= "" and row.color ~= color and pcall(tint, label, color) then row.color = color end
end

local function identity(labels, role, id, tag)
    writeLabel(labels.identity.left, role, red)
    writeLabel(labels.identity.id, id, muted)
    writeLabel(labels.identity.right, tag, red)
end

local function visible(row, show)
    if row.visible ~= show then
        row.group:SetVisibility(show and 3 or 1)
        row.visible = show
    end
    return show
end

local style = {
    white = white,
    gray = gray,
    muted = muted,
    red = red,
    write = writeLabel,
    identity = identity,
    visible = visible,
}

local function draw(card, view)
    local labels = card.labels
    identity(labels, view.role, view.id, view.tag)
    writeLabel(labels.state.left, view.title, white)
    writeLabel(labels.description.left, view.description, gray)
    local offset = view.offset or 0
    for i = 1, technical.capacity do
        local row, item = labels[i], view[i + offset]
        if visible(row, item ~= nil) then
            local kind = item.kind
            if row.kind ~= kind then
                row.surface:SetBrushColor(kind == "event" and charcoal or transparent)
                row.edge:SetBrushColor(kind == "section" and rule or thin)
                row.kind = kind
            end
            local split = item[2] == "" and 384 or math.min(250, 16 + #item[1] * 11)
            if split ~= row.split then
                row.left.slot:SetPadding({ Left = 5, Right = 384 - split })
                row.heading.slot:SetPadding({ Left = 0, Right = 384 - split })
                row.right.slot:SetPadding({ Left = split, Right = 5 })
                row.split = split
            end
            writeLabel(row.heading, kind == "section" and item[1] or "", muted)
            writeLabel(row.left, kind ~= "section" and item[1] or "", white)
            writeLabel(row.right, item[2], kind == "event" and red or gray)
        end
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

local function tracked(actor)
    if not actor or not actor:IsValid() then return end
    local npc = life.ids[helpers.pawnKey(actor)]
    local entry = npc and life.previous[npc.id]
    if entry and entry.npc == npc and helpers.same(entry.pawn, actor) then return entry end
end

local function hitTarget(hit, address)
    local actor = helpers.attempt(access.hitOwner, hit)
    if not actor then
        local handle = hit.HitObjectHandle
        actor = handle and handle.Actor and handle.Actor:Get()
    end
    if not helpers.inWorld(actor, address) then return end
    local entry = tracked(actor)
    if entry then return entry end
    -- Attached gear can block the camera ray
    if actor.GetAttachParentActor then return tracked(actor:GetAttachParentActor()) end
end

local function capsuleDepth(pawn, origin, direction, horizontal, limit)
    if not pawn:IsValid() then return end
    local p = pawn:K2_GetActorLocation()
    local x, y = p.X - origin.X, p.Y - origin.Y
    local t = (x * direction.X + y * direction.Y) / horizontal
    if t <= 0 or t >= limit then return end
    local lateral = (x - t * direction.X) ^ 2 + (y - t * direction.Y) ^ 2
    if lateral > 100 ^ 2 then return end
    local radius, half = access.dimensions(pawn)
    if not radius then return end
    local z = math.abs(p.Z - origin.Z - t * direction.Z)
    local cap = math.max(0, z - (half - radius))
    if lateral + cap ^ 2 <= radius ^ 2 then return t end
end

-- Some meshes ignore Visibility traces
local function aimedPawn(origin, direction, limit)
    local horizontal = direction.X ^ 2 + direction.Y ^ 2
    if horizontal < 0.0001 then return end
    local nearest
    for _, entry in pairs(life.previous) do
        local depth =
            helpers.attempt(capsuleDepth, entry.pawn, origin, direction, horizontal, limit)
        if depth then
            nearest, limit = entry, depth
        end
    end
    return nearest
end

local function owned(entry, address)
    return helpers.inWorld(entry.pawn, address)
        and helpers.inWorld(entry.controller, address)
        and helpers.possesses(entry.controller, entry.pawn)
        and entry.pawn.bHidden == false
end

local function visibleTarget(controller, address)
    local pawn, camera = controller.Pawn, controller.PlayerCameraManager
    if
        not helpers.inWorld(pawn, address)
        or not helpers.inWorld(camera, address)
        or pawn:IsDeadOrUnconscious() ~= false
        or not helpers.same(controller:GetViewTarget(), pawn)
    then
        return nil, true
    end
    local origin = camera:GetCameraLocation()
    local direction = UEHelpers.GetKismetMathLibrary():GetForwardVector(camera:GetCameraRotation())
    local endpoint = {
        X = origin.X + direction.X * 3000,
        Y = origin.Y + direction.Y * 3000,
        Z = origin.Z + direction.Z * 3000,
    }
    local hit = {}
    local system = UEHelpers.GetKismetSystemLibrary()
    local blocked = system:LineTraceSingle(
        pawn,
        origin,
        endpoint,
        0,
        false,
        {},
        0,
        hit,
        true,
        transparent,
        transparent,
        0
    )
    local entry, limit = nil, 3000
    if blocked == true then
        -- UE4SS reads both FHitResult flags as one byte
        limit = hit.Distance
        if not helpers.finite(limit) or limit <= 0 or limit > 3000 then return end
        entry = hitTarget(hit, address)
    elseif blocked ~= false then
        return nil, true
    end
    if not entry then
        entry = aimedPawn(origin, direction, limit)
        if not entry or tracked(entry.pawn) ~= entry then return end
    end
    local actor = entry.pawn
    if
        owned(entry, address)
        and actor:WasRecentlyRendered(0.2) == true
        and controller:LineOfSightTo(actor, origin, false) == true
    then
        return entry
    end
end

local function readDiagnostics(id)
    local data = {}
    if HFDevelopmentFrame then
        local raw = helpers.attempt(HFDevelopmentFrame, id or 0)
        if type(raw) ~= "string" or #raw >= 4096 or raw:sub(-1) ~= "\n" then return {} end
        for line in raw:gmatch("[^\n]+") do
            local k, v = line:match("^(%a%w*)=([^\r]*)$")
            if not k or data[k] then return {} end
            data[k] = v
        end
        for key, value in pairs(data) do
            if value == "" then data[key] = nil end
        end
        if data.session ~= life.session or tonumber(data.seq) ~= life.sequence then return {} end
    end
    return data
end

local function synchronized()
    local frame, now = channel.incoming, os.time()
    return life.enabled
        and metrics.ready
        and life.session
        and channel.connected
        and channel.reportedSession == life.session
        and frame
        and frame.token == channel.connected
        and frame.session == life.session
        and frame.stamp <= now
        and now - frame.stamp <= 3
        and frame.seq >= 1
        and frame.seq <= life.sequence
        and frame
end

local function model(npc, frame, data)
    local state = frame and frame.states[npc.id]
    if
        not state
        or state ~= npc.shadow
        or state.role and state.role ~= npc.role
        or not state.frameSeq
        or state.frameSeq < (npc.requiredSeq or 1)
        or state.frameSeq > frame.seq
        or data and data.profile and data.profile ~= state.profile
    then
        return
    end
    if data and data.profile and tonumber(data.id) == npc.id and data.role == npc.role then
        return state, data
    end
    return state
end

local function diagnostics(npc, frame)
    local data = readDiagnostics(npc and npc.id)
    if not npc then return data end
    return data, model(npc, frame, data)
end

local function filmTarget(panel, entry, frame, address)
    if not frame or not helpers.finite(life.gameSeconds) then return end
    local current = entry or panel.target and life.previous[panel.target.id]
    if not current or current.stage == "inactive" or current.npc.manual then return end
    if entry then return model(entry.npc, frame, readDiagnostics(entry.npc.id)) end
    if
        current.npc == panel.target
        and tracked(current.pawn) == current
        and owned(current, address)
    then
        return model(current.npc, frame)
    end
end

local function status(detail)
    if HFHealth and detail ~= displayState.status then
        displayState.status = detail
        HFHealth("inspector " .. detail)
    end
end

local function updatePanel()
    displayState.inspect = nil
    local world = UEHelpers.GetWorld()
    local key, address = helpers.worldKey(world)
    if not key or key ~= life.current then return detachPanel() end
    local panel, controller = getPanel(world, address)
    if not panel then return status("waiting for HUD") end
    local frame = synchronized()
    local film = displayState.cinematic
    local ok, entry, invalid = true, nil, true
    if life.enabled and displayState.census and (not film or frame and not orders.menuOpen) then
        ok, entry, invalid = pcall(visibleTarget, controller, address)
        if not ok then
            local message = tostring(entry):sub(1, 160)
            if metrics.reported.trace ~= message then
                metrics.reported.trace = message
                if HFHealth then HFHealth("hudError " .. message) end
                print("[Human Factor] Inspector trace failed: " .. message .. "\n")
            end
            entry = nil
        end
    end
    position(panel)
    if film then
        local state, data = filmTarget(panel, entry, ok and not invalid and frame, address)
        cinematic.update(panel, entry, state, data, style, detachPanel)
        status(
            not life.enabled and "observation disabled"
                or not displayState.census and "incomplete scan"
                or not frame and "waiting for Semblance"
                or not ok and "trace failed"
                or orders.menuOpen and "menu open"
                or invalid and "invalid camera"
                or not entry and "waiting for target"
                or not panel.target and "unverified character data"
                or "cinematic"
        )
    else
        status("technical")
        displayState.inspect = entry and entry.npc.id
        local trace = not ok and "trace failed" or invalid and "invalid camera" or nil
        local left, right = technical.update(panel, entry, frame, trace, diagnostics, "DEV  0.1.2")
        draw(panel.left, left)
        draw(panel.right, right)
    end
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

local function toggle(film)
    detachPanel()
    local requested = film == true
    displayState.overlayOn = not displayState.overlayOn or displayState.cinematic ~= requested
    displayState.cinematic = displayState.overlayOn and requested
    ModRef:SetSharedVariable(visibleKey, displayState.overlayOn and not requested)
    if displayState.overlayOn then
        refreshOverlay()
    else
        status("off")
    end
end

local function page(step)
    if not displayState.overlayOn or displayState.cinematic then return end
    local panel = displayState.panel
    local part = panel and (panel.part or 1) + step
    if panel and part >= 1 and part <= (panel.parts or 1) then
        panel.part = part
    else
        if panel then panel.part = 1 end
        displayState.page = ((displayState.page or 1) - 1 + step) % technical.pages + 1
    end
    refreshOverlay()
end

return {
    detachPanel = detachPanel,
    refreshOverlay = refreshOverlay,
    toggle = toggle,
    page = page,
    synchronized = synchronized,
    tracked = tracked,
}
