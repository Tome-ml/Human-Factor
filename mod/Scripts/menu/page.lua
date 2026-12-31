local View = require("menu/widgets")
local helpers = require("core/helpers")
local Page = setmetatable({}, { __index = View })
Page.__index = Page

local id = "HumanFactor"
local title = "Human Factor"
local base = "/Game/Blueprints/Widgets/"
local buttonPath = base .. "Common/W_Button.W_Button_C:BP_OnClicked"
local listening, hooked, backHook, cancelHook

-- Dispatch only after Slate has finished routing the click
local function clicked(context)
    local page = listening
    if not page or not page.open or not helpers.active() then return end
    local widget = context:get()
    if not widget or not widget:IsValid() then return end
    local button = page.buttons[widget:GetAddress()]
    if button and helpers.same(button.widget, widget) and not button.queued then
        button.queued = true
        table.insert(page.clicks, button)
    end
end

local function listen(page)
    if not hooked then
        local ok, pre, post = pcall(RegisterHook, buttonPath, clicked)
        hooked = ok and (type(pre) == "number" and pre >= 0 or type(post) == "number" and post >= 0)
        if not hooked then
            print("[Human Factor] Options / native button event unavailable, using selection\n")
        end
    end
    listening = page
end

local function class(path)
    local asset = StaticFindObject(base .. path .. "." .. path:match("[^/]+$") .. "_C")
    assert(asset and asset:IsValid(), "Missing " .. path)
    return asset
end

local function selected(header)
    local name = header.SelectedNavOption:ToString()
    if name == "None" then name = header.PageHeaderNav.LastSelectedOption:ToString() end
    if name:lower() == id:lower() then return id end
    return name
end

-- AddHeaderNavOption leaves the visible buttons unchanged
local function rebuild(nav, name)
    nav:PopulateButtons()
    if name ~= "None" then nav:OptionSelected(FName(name)) end
end

local function findButton(box)
    for i = box:GetChildrenCount() - 1, 0, -1 do
        local button = box:GetChildAt(i)
        local label = helpers.attempt(function() return button.ButtonLabelText:ToString() end)
        if label and label:lower() == title:lower() and button:IsVisible() then return button end
    end
end

function Page.attach(host)
    local header, parent = host.OptionsPageWrapper, host.SettingsSwitcher
    if not header or not parent or not header:IsValid() or not parent:IsValid() then return end
    local nav = header.PageHeaderNav
    if not nav or not nav:IsValid() then return end
    local box = nav.HB_Buttons
    if not box or not box:IsValid() or box:GetChildrenCount() == 0 then return end
    local self = setmetatable({
        host = host,
        kind = "options",
        parent = parent,
        header = header,
        nav = nav,
        last = selected(header),
        inputs = {},
        classes = {},
        style = { TextBlock = host.DescriptionText },
        library = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary"),
        buttons = {},
        clicks = {},
        container = class("Menus/Options/W_OptionsContainer_UE5"),
        toggle = class("Menus/W_OnOffButton"),
        carousel = class("Menus/W_CommonCarousel"),
        headerClass = class("Common/W_Header"),
        buttonClass = class("Common/W_Button"),
        actionStyle = class("Styles/Buttons/SettingsButtonStyle"),
        sectionStyle = class("Styles/Buttons/SubnavButtonStyle"),
    }, Page)
    assert(self.library and self.library:IsValid())
    self.root = self:make("VerticalBox")
    self.mount = self:make("VerticalBox")
    self.sections = self:make("HorizontalBox")
    self.scroll = self:make("ScrollBox")
    self.footer = self:make("VerticalBox")
    local source = helpers.attempt(function() return host.W_Options_Gameplay.Tab_Game end)
    if source and source:IsValid() then
        for _, key in ipairs({
            "WidgetStyle",
            "WidgetBarStyle",
            "ScrollbarThickness",
            "ScrollbarPadding",
        }) do
            pcall(function() self.scroll[key] = source[key] end)
        end
    end
    assert(self.scroll:AddChild(self.root):IsValid())
    assert(self.mount:AddChild(self.sections):IsValid())
    self.mount:AddChild(self.scroll):SetSize({ SizeRule = 1, Value = 1 })
    assert(self.mount:AddChild(self.footer):IsValid())
    assert(parent:AddChild(self.mount):IsValid())
    return self
end

function Page:register()
    local name = selected(self.header)
    local box = self.nav.HB_Buttons
    local before = box:GetChildrenCount()
    self.header:AddHeaderNavOption(FName(id), FText(title), false)
    rebuild(self.nav, name)
    local after = box:GetChildrenCount()
    self.tabButton = findButton(box)
    self.headerSize = after
    if self.tabButton then
        print("[Human Factor] Options / Human Factor tab attached\n")
    else
        local message = "[Human Factor] Options / tab label unconfirmed (%d to %d header widgets)\n"
        print(message:format(before, after))
    end
end

function Page:alive()
    if self.kind == "invite" then
        return self.host:IsValid()
            and self.host:IsInViewport()
            and self.host:IsActivated()
            and self.menu:IsValid()
            and self.menu:IsActivated()
    end
    return View.alive(self)
        and helpers.same(self.header, self.host.OptionsPageWrapper)
        and helpers.same(self.nav, self.header.PageHeaderNav)
        and helpers.same(self.parent, self.host.SettingsSwitcher)
end

function Page:sync()
    -- A late native header rebuild can replace every button
    local box, button = self.nav.HB_Buttons, self.tabButton
    local detached = button and (not button:IsValid() or not helpers.same(button:GetParent(), box))
    local size = box:GetChildrenCount()
    if detached or size < self.headerSize then
        self.headerSize = size
        self.tabButton = findButton(box)
        if not self.tabButton then self:register() end
    end
    local name = selected(self.header)
    if name == "None" then return false end
    if name ~= id then
        self.last = name
        if self.open then
            self.open, self.status = false, nil
            self:clear()
        end
        return false
    end
    if self.open then return false end
    listen(self)
    self.previous = self.parent:GetActiveWidget()
    self.open = true
    self.parent:SetActiveWidget(self.mount)
    self.header:UpdateHeader(FText(""), FText(title))
    self.host:ToggleResetButton(false)
    self.host:ToggleApplyButton(false)
    self.host:ToggleGamepadButton(false)
    self.host.DescriptionText:SetText(FText(""))
    print("[Human Factor] Options / Human Factor tab selected\n")
    return true
end

local function unregister(self, superseded)
    if not self.header:IsValid() or not helpers.same(self.nav, self.header.PageHeaderNav) then
        return
    end
    if superseded and not helpers.same(self.tabButton, findButton(self.nav.HB_Buttons)) then
        return
    end
    local name = selected(self.header)
    if name == id and self.last ~= id and self.last ~= "None" then
        name = self.last
        helpers.attempt(function() self.header:SetHeaderNavSelection(FName(name)) end)
    end
    self.header:RemoveHeaderNavOption(FName(id))
    if self.nav.HB_Buttons:IsValid() then rebuild(self.nav, name == id and "None" or name) end
end

local function restorePage(self)
    if
        self.parent:IsValid()
        and self.previous
        and self.previous:IsValid()
        and helpers.same(self.previous:GetParent(), self.parent)
        and helpers.same(self.parent:GetActiveWidget(), self.mount)
    then
        self.parent:SetActiveWidget(self.previous)
    end
end

function Page:remove(superseded)
    if listening == self then listening = nil end
    if self.kind == "invite" then
        self.open = false
        if self.host:IsValid() then
            helpers.attempt(function() self.host:DeactivateWidget() end)
            self.host:RemoveFromParent()
        end
        if not superseded and self.previous:IsValid() and self.menu:IsActivated() then
            self.previous:SetUserFocus(self.owner)
        end
        return
    end
    helpers.attempt(unregister, self, superseded)
    helpers.attempt(restorePage, self)
    View.remove(self)
end

function Page:create(kind)
    local widget = self.library:Create(self.host, kind, self.host:GetOwningPlayer())
    assert(widget and widget:IsValid(), "Could not create settings control")
    return widget
end

function Page:clear()
    self.buttons, self.clicks, self.actions = {}, {}, {}
    View.clear(self)
    self.sections:ClearChildren()
    self.footer:ClearChildren()
    self.scroll:ScrollToStart()
end

local function spacing(top, bottom, side)
    return { Left = side, Right = side, Top = top, top = top, Bottom = bottom, bottom = bottom }
end

function Page:heading(label)
    local item = self:create(self.headerClass)
    item.LabelText = FText(label)
    item.bIsButton = false
    -- W_Header uses the light display font on dark backgrounds
    if self.kind == "invite" then item.UseDarkStyle = true end
    local gap = self.root:GetChildrenCount() > 0 and 20 or 0
    self.root:AddChild(item):SetPadding(spacing(gap, 10, 0))
    item:SetLabel(FText(label))
    item:SetVisibility(3)
end

function Page:setValue(input, value)
    input.value = value
    if input.choices then
        input.widget:SetActiveByIndex(value)
    else
        input.widget:SetCheckedState(value == 1)
    end
end

function Page:updateRow(input, value, disabled, tip)
    if input.value ~= value then self:setValue(input, value) end
    if input.disabled ~= disabled then
        input.disabled = disabled
        input.widget:SetIsEnabled(not disabled)
        input.line:SetToolTipText(FText(disabled or ""))
    end
    local text = disabled or tip or ""
    if input.tip ~= text then
        input.tip = text
        input.widget.DescriptionText = FText(text)
    end
end

function Page:row(label, options, value, action, disabled, tip)
    local line = self:create(self.container)
    line.InputBindText = FText(label)
    local widget = self:create(options and self.carousel or self.toggle)
    if options then
        local items = {}
        for i, option in ipairs(options) do
            items[i] = FText(option)
        end
        widget.OptionsAsText = items
        widget.OptionsValueAsStrings = options
    end
    assert(line.SettingsContent:SetContent(widget):IsValid())
    assert(self.root:AddChild(line):IsValid())
    widget.DescriptionWidget = self.host.DescriptionText
    if options and widget.Carousel:GetChildrenCount() ~= #options then
        widget:CreateCarouselDefaultItems()
    end
    local input = {
        line = line,
        widget = widget,
        choices = options,
        label = label,
        action = action,
        focus = options and widget.FocusButton or widget.btn_Toggle,
    }
    self:updateRow(input, value, disabled, tip)
    self.inputs[#self.inputs + 1] = input
    return input
end

function Page:button(label, action, disabled, group, selected, row)
    local widget = self:create(self.buttonClass)
    local isSection = selected ~= nil
    local style = isSection and self.sectionStyle or self.actionStyle
    local caption = FText(label)
    widget.ButtonLabelText = caption
    widget.bShouldSelectUponReceivingFocus = false
    local slot
    if row then
        local line = self:create(self.container)
        line.InputBindText = FText(row)
        slot = line.SettingsContent:SetContent(widget)
        assert(self.root:AddChild(line):IsValid())
        if disabled then line:SetToolTipText(FText(disabled)) end
    else
        slot = (group or self.root):AddChild(widget)
    end
    assert(slot:IsValid())
    if group then slot:SetSize({ SizeRule = 1, Value = 1 }) end
    if not row then
        slot:SetPadding(isSection and spacing(0, 10, 0) or spacing(2, 2, group and 2 or 0))
    end
    widget:SetStyle(style)
    widget:SetButtonText(caption)
    widget:SetIsSelectable(isSection or not hooked)
    widget:SetIsToggleable(false)
    if selected then widget:SetIsSelected(true, false) end
    if disabled then
        widget:SetIsEnabled(false)
        widget:SetToolTipText(FText(disabled))
    elseif not selected then
        local button = { widget = widget, label = row or label, action = action }
        self.buttons[widget:GetAddress()] = button
        self.actions[#self.actions + 1] = button
    end
    return widget
end

function Page:command(label, verb, action, disabled)
    self:button(verb, action, disabled, nil, nil, label)
end

function Page:tabs(labels, current, select)
    for _, label in ipairs(labels) do
        self:button(label, function() select(label) end, nil, self.sections, label == current)
    end
end

function Page:toolbar(items)
    local group = self:make("HorizontalBox")
    self.footer:AddChild(group):SetPadding(spacing(8, 0, 0))
    for _, item in ipairs(items) do
        self:button(item[1], item[2], nil, group)
    end
end

function Page:focus(label)
    for _, button in ipairs(self.actions) do
        if button.label == label then
            button.widget:SetUserFocus(self.host:GetOwningPlayer())
            return
        end
    end
    View.focus(self, label)
end

function Page:poll()
    if self.kind == "invite" then
        if self.cancel then
            self.cancel = false
            return self.back()
        end
        if not self.armed then
            self.clicks = {}
            for _, button in ipairs(self.actions) do
                button.queued = nil
            end
            local owner = self.host:GetOwningPlayer()
            for _, key in ipairs({
                "Enter",
                "SpaceBar",
                "LeftMouseButton",
                "Gamepad_FaceButton_Bottom",
            }) do
                if owner:IsInputKeyDown({ KeyName = FName(key) }) then return end
            end
            self.armed = true
            return
        end
    elseif not self.open or not helpers.same(self.parent:GetActiveWidget(), self.mount) then
        return
    end
    -- Apply and tab changes need the last input even if it arrived in this poll
    for _, input in ipairs(self.inputs) do
        local widget = input.widget
        if not widget:IsValid() then error("menu rebuilt") end
        local value = input.choices and widget.ActiveWidgetIndexInternal
            or (widget.IsActive and 1 or 0)
        if
            not input.disabled
            and value ~= input.value
            and (not input.choices or (value >= 0 and value < #input.choices))
        then
            input.value = value
            input.action(value)
        end
    end
    local button = table.remove(self.clicks, 1)
    if not hooked then
        for _, action in ipairs(self.actions) do
            if action.widget:GetSelected() then
                action.widget:SetIsSelected(false, false)
                button = action
                break
            end
        end
    end
    if button and button.widget:IsValid() and button.widget:GetIsEnabled() then
        button.queued = nil
        button.action()
    end
end

local function cancelModal(context)
    local page = listening
    if
        page
        and page.kind == "invite"
        and helpers.active()
        and helpers.same(context:get(), page.host)
    then
        page.cancel = true
    end
end

local function bindCancel(event)
    local path = base .. "Common/W_StandardModal.W_StandardModal_C:" .. event
    local pre, post = RegisterHook(path, cancelModal)
    return type(pre) == "number" and pre >= 0 or type(post) == "number" and post >= 0
end

function Page.notice(menu, owner)
    local library = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    local modal = library:Create(menu, class("Common/W_StandardModal"), owner)
    assert(modal and modal:IsValid())
    backHook = backHook or bindCancel("BP_OnHandleBackAction")
    cancelHook = cancelHook
        or bindCancel(
            "BndEvt__W_StandardModal_btn_Cancel_K2Node_ComponentBoundEvent_7_CommonButtonBaseClicked__DelegateSignature"
        )
    assert(backHook and cancelHook, "Native modal dismissal unavailable")
    local previous = menu.SinglePlayerButton
    for _, name in ipairs({
        "SinglePlayerButton",
        "MultiPlayerButton",
        "SettingsButton",
        "ModsButton",
        "CreditsButton",
        "ExitGameButton",
        "ReplayButton",
        "StatsButton",
        "MissionBuilderButton",
        "ContinueButton",
    }) do
        local button = menu[name]
        if
            button
            and button:IsValid()
            and (button:HasUserFocus(owner) or button:HasUserFocusedDescendants(owner))
        then
            previous = button
            break
        end
    end
    local self = setmetatable({
        kind = "invite",
        host = modal,
        menu = menu,
        owner = owner,
        previous = previous,
        library = library,
        buttonClass = class("Common/W_Button"),
        actionStyle = class("Styles/Buttons/SimpleButtonStyle"),
        inputs = {},
        classes = {},
        style = {},
        buttons = {},
        clicks = {},
        actions = {},
    }, Page)
    listen(self)
    assert(hooked, "Native click event unavailable")
    return self
end

local function mountNotice(self, text, cancel)
    local modal = self.host
    local layout = StaticFindObject("/Script/UMG.Default__WidgetLayoutLibrary")
    local size = layout:GetViewportSize(self.menu)
    local scale = layout:GetViewportScale(self.menu)
    assert(scale > 0 and size.X > 0 and size.Y > 0)

    -- Use the DLC notice's panel without running its purchase acknowledgement logic
    local popup = self:create(class("Common/W_Popup_Base"))
    local styles = StaticFindObject(base .. "RichTextStyles/TutorialTextStyle.TutorialTextStyle")
    assert(styles and styles:IsValid(), "Missing notice text styles")
    popup.bIsModal, popup.bSupportsActivationFocus = false, false
    popup.UpperSlot:SetVisibility(1)
    local wrapper = modal.W_PageWrapper
    wrapper.bUseFixedAspect = false
    modal.ModalDescription = FText(text)
    modal.CancelButtonText = FText(cancel)
    modal.ShowOkButton, modal.ShowApplyButton, modal.ShowCancelButton = false, false, true
    local description = modal.rtxt_Description
    description.TextStyleSet = styles
    description.Justification = 0
    -- W_Popup_Base has a 460-unit card with 20 units of padding on either side
    description.WrapTextAt = 420
    modal:AddToViewport(1)
    modal:ActivateWidget()

    -- Keep the modal's input bindings and move its controls after Blueprint construction
    local body, footer = modal.SB_DescriptionBox, modal.btn_Cancel:GetParent()
    self.group = modal.btn_Ok:GetParent()
    body:RemoveFromParent()
    footer:RemoveFromParent()
    body:SetMaxDesiredHeight(math.min(520, size.Y / scale * 0.65))
    assert(popup.ContentSlot:SetContent(body):IsValid())
    assert(popup.FooterSlot:SetContent(footer):IsValid())
    modal.btn_Cancel:SetStyle(self.actionStyle)
    wrapper:HideRedLine()
    wrapper.BackgroundContainer:SetVisibility(1)
    assert(wrapper.PageContent:SetContent(popup):IsValid())
    modal:SetVisibility(0)
    wrapper:SetVisibility(0)
    self.open = true
end

local function mountDetails(self, sections)
    local description = self.host.rtxt_Description
    self.headerClass = class("Common/W_Header")
    self.root = self:make("VerticalBox")
    for _, section in ipairs(sections) do
        self:heading(section.title:upper())
        local body = self:make("RichTextBlock")
        body.TextStyleSet = description.TextStyleSet
        body.WrapTextAt = description.WrapTextAt
        body.AutoWrapText = true
        body:SetText(FText(section.text))
        assert(self.root:AddChild(body):IsValid())
    end
    assert(self.host.ScrollBox_TextBlock:AddChild(self.root):IsValid())
end

function Page:present(text, cancel, back, actions, focus)
    local modal = self.host
    if not self.open then mountNotice(self, text, cancel) end
    for _, button in ipairs(self.actions) do
        button.widget:RemoveFromParent()
    end
    self.buttons, self.clicks, self.actions = {}, {}, {}
    self.armed, self.cancel, self.back = false, false, back
    local details = type(text) == "table"
    if details and not self.root then mountDetails(self, text) end
    if self.root then self.root:SetVisibility(details and 4 or 1) end
    modal.rtxt_Description:SetVisibility(details and 1 or 3)
    if not details then modal:SetDescriptionText(FText(text)) end
    modal.ScrollBox_TextBlock:ScrollToStart()
    modal.btn_Cancel:SetButtonText(FText(cancel))
    self.group:SetVisibility(actions and 4 or 1)
    for _, item in ipairs(actions or {}) do
        self:button(item[1], item[2], nil, self.group)
    end
    if focus then
        self:focus(focus)
    else
        modal.btn_Cancel:SetUserFocus(modal:GetOwningPlayer())
    end
end

return Page
