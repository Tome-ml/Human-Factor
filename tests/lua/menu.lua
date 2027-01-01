package.path = "mod/Scripts/?.lua;../../mod/Scripts/?.lua;" .. package.path
local path = arg[0]:gsub("tests[/\\]lua[/\\]menu.lua$", "mod/Scripts/?.lua")
package.path = path .. ";" .. package.path
local content = require("menu/content")
assert(#content.questions == 5)
assert(#content.questions[1][2] == 7 and #content.questions[5][2] == 6)
local values = { enabled = 1, redTeam = 1, blueTeam = 0, social = 0, explore = 1 }
assert(content.reason(values, "influence"))
for red = 0, 3 do
    for blue = 0, 3 do
        values.redTeam, values.blueTeam = red, blue
        local explore = red == 1 or red == 2 or blue == 1 or blue == 2
        assert(not content.reason(values, "explore") == explore)
        assert(not content.reason(values, "doorPolicy") == explore)
        for _, key in ipairs({ "collect", "restrain", "initiative" }) do
            assert(not content.reason(values, key) == (red ~= 3 or blue ~= 3))
        end
        assert(not content.reason(values, "navigation"))
    end
end
values.explore = 0
assert(content.reason(values, "doorPolicy"))
values.enabled = 0
assert(content.reason(values, "redTeam") and not content.reason(values, "enabled"))

local calls, inputs, screen, timer = {}, {}, nil, nil
local world =
    { IsValid = function() return true end, GetFullName = function() return "MainMenu" end }
local session = { generation = 1, current = "mission" }
package.loaded["core/session"] = session
package.loaded["UEHelpers"] = { GetWorld = function() return world end }
package.loaded["core/helpers"] = {
    same = function(a, b) return a == b end,
    active = function() return true end,
    worldKey = function(w) return w.key or "mission" end,
    attempt = function(f, ...)
        local ok, value = pcall(f, ...)
        if ok then return value end
    end,
}

local Widget = {}
Widget.__index = Widget
local nextAddress, onClick = 0, nil
local modal, onBack, onCancel, held, blocker, main
local offline, online = true, false
local function new(kind)
    nextAddress = nextAddress + 1
    return setmetatable(
        { kind = kind, address = nextAddress, children = {}, enabled = true },
        Widget
    )
end
function Widget:IsValid() return true end
function Widget:GetAddress() return self.address end
function Widget:ClearChildren()
    while #self.children > 0 do
        self.children[1]:RemoveFromParent()
    end
end
function Widget:ScrollToStart() self.offset = 0 end
function Widget:ScrollWidgetIntoView(widget) self.last = widget end
function Widget:SetLabel(label) self.LabelText = label end
function Widget:SetButtonText(text) self.ButtonLabelText = text end
function Widget:SetStyle(style) self.style = style.kind end
function Widget:SetIsSelectable(value) self.selectable = value end
function Widget:SetIsToggleable(value) self.toggleable = value end
function Widget:SetIsSelected(value, feedback)
    assert(not feedback)
    self.selected = value
end
function Widget:GetSelected() return self.selected end
function Widget:CreateCarouselDefaultItems()
    self.Carousel:ClearChildren()
    for _ in ipairs(self.OptionsAsText) do
        self.Carousel:AddChild(new("Item"))
    end
end
RegisterHook = function(path, callback)
    if path:find("W_StandardModal", 1, true) then
        if path:find("BP_OnHandleBackAction", 1, true) then
            onBack = callback
        else
            assert(path:find("btn_Cancel", 1, true))
            onCancel = callback
        end
        return 2, 2
    end
    assert(path == "/Game/Blueprints/Widgets/Common/W_Button.W_Button_C:BP_OnClicked")
    assert(not onClick)
    onClick = callback
    return 1, 1
end
local function sendClick(w)
    onClick({ get = function() return w end })
end
function Widget:HasAnyFlags() return false end
function Widget:IsVisible() return not self.hidden end
function Widget:GetIsEnabled() return self.enabled end
function Widget:SetIsEnabled(enabled) self.enabled = enabled end
function Widget:IsA(name)
    if self == main then return name == "/Script/ReadyOrNot.MainMenu_V3" end
    return name == "/Script/UMG." .. self.kind
end
function Widget:IsInViewport() return not self.detached end
function Widget:GetOwningPlayer() return self.owner or self end
function Widget:IsLocalPlayerController() return self.localPlayer end
function Widget:GetWorld() return self.world end
function Widget:GetWidget() return self.widget end
function Widget:GetParent() return self.parent end
function Widget:GetChildrenCount() return #self.children end
function Widget:GetChildAt(i) return self.children[i + 1] end
function Widget:AddChild(child)
    assert(not child.parent)
    self.children[#self.children + 1] = child
    child.parent = self
    return new("Slot")
end
function Widget:RemoveFromParent()
    if self == modal then
        modal = nil
        return
    end
    for i, child in ipairs(self.parent.children) do
        if child == self then
            table.remove(self.parent.children, i)
            self.parent = nil
            return
        end
    end
    error("missing child")
end
function Widget:SetContent(child)
    self:ClearChildren()
    return self:AddChild(child)
end
function Widget:SetText(text)
    if self.kind == "TextBlock" then assert(not text:find("<EmphasisYellow>", 1, true)) end
    self.text = text
end
function Widget:SetVisibility(value) self.hidden = value == 1 end
function Widget:SetToolTipText(text) self.tip = text end
function Widget:SetAutoWrapText() end
function Widget:SetMaxDesiredHeight(height) self.maxHeight = height end
function Widget:HideRedLine()
    assert(self.kind == "W_PageWrapper_C")
    self.redLineHidden = true
end
function Widget:SetPadding() end
function Widget:SetSize(size) assert(size.SizeRule == 1 and size.Value == 1) end
function Widget:SetUserFocus() self.focused = true end
function Widget:HasUserFocus() return self.focused end
function Widget:HasUserFocusedDescendants() return false end
function Widget:IsInputKeyDown(key) return key.KeyName:ToString() == held end
function Widget:AddToViewport(order)
    assert(not modal and order == 1 and self.ShowCancelButton and not self.ShowOkButton)
    assert(self.rtxt_Description.TextStyleSet.kind == "TutorialTextStyle")
    assert(self.rtxt_Description.Justification == 0 and self.rtxt_Description.WrapTextAt == 420)
    modal = self
end
function Widget:SetDescriptionText(text) self.description = text end
function Widget:ActivateWidget() self.activated = true end
function Widget:DeactivateWidget() self.activated = false end
function Widget:IsActivated() return self.activated end
function Widget:GetViewportSize() return { X = 3440, Y = 1440 } end
function Widget:GetViewportScale() return 1.25 end
function Widget:GetActiveWidget() return self.active end
function Widget:SetActiveWidget(w)
    assert(w.parent == self)
    self.active = w
end
function Widget:SetActiveByIndex(n)
    assert(self.OptionsAsText[n + 1] and #self.OptionsValueAsStrings == #self.OptionsAsText)
    self.ActiveWidgetIndexInternal = n
end
function Widget:SetCheckedState(state) self.IsActive = state end
function Widget:ToggleResetButton(state) self.reset = state end
function Widget:ToggleApplyButton(state) self.apply = state end
function Widget:ToggleGamepadButton(state) self.gamepad = state end
function Widget:UpdateHeader(_, title) self.title = title end
function Widget:SetHeaderNavSelection(name)
    self.SelectedNavOption = name
    self.PageHeaderNav:OptionSelected(name)
end
function Widget:AddHeaderNavOption(name, title, select)
    assert(not select and title == "Human Factor")
    self.item = name:ToString()
    self.PageHeaderNav.extra = self.item
end
function Widget:RemoveHeaderNavOption(name)
    assert(self.item == name:ToString())
    self.item = nil
    self.PageHeaderNav.extra = nil
end

-- The carousel builds its buttons separately from the wrapper's option map
function Widget:PopulateButtons()
    self.builds = (self.builds or 0) + 1
    local box = self.HB_Buttons
    while #box.children > 0 do
        box.children[1]:RemoveFromParent()
    end
    self.buttons = {}
    local ids = { "game", "graphics", "audio", "keyboard", "accessibility", "gamepad", self.extra }
    for i, key in ipairs(ids) do
        if i > 1 then box:AddChild(new("Spacer")) end
        local button = new("W_Button_C")
        button.ButtonLabelText = FName(key == "HumanFactor" and "Human Factor" or key)
        button.id = key
        self.buttons[key] = button
        box:AddChild(button)
    end
end
function Widget:OptionSelected(name)
    self.ActiveButton = assert(self.buttons[name:ToString()])
    self.LastSelectedOption = name
end

FName = function(s)
    return { ToString = function() return s end }
end
FText = function(s) return s end
local host, header, switcher = new("UserWidget"), new("Header"), new("WidgetSwitcher")
host.OptionsPageWrapper, host.SettingsSwitcher = header, switcher
local nav = new("W_PageHeader_Carousel_C")
header.PageHeaderNav = nav
nav.HB_Buttons = new("HorizontalBox")
nav:PopulateButtons()
host.DescriptionText = new("TextBlock")
host:AddChild(switcher)
local game, audio = new("Gameplay"), new("Audio")
host.W_Options_Gameplay = game
game.Tab_Game = new("ScrollBox")
game:AddChild(game.Tab_Game)
switcher:AddChild(game)
switcher:AddChild(audio)
switcher:SetActiveWidget(game)
header:SetHeaderNavSelection(FName("game"))
local library = new("Library")
function library:Create(owner, class, player)
    if class.kind == "W_Popup_Base_C" then
        assert(owner.kind == "W_StandardModal_C" and not modal)
    else
        assert(owner == host or owner == main or owner == modal)
    end
    assert(player == (owner == main and main.controller or owner:GetOwningPlayer()))
    local w = new(class.kind)
    if w.kind == "W_StandardModal_C" then
        w.owner = player
        local wrapper, panel = new("W_PageWrapper_C"), new("Overlay")
        w.W_PageWrapper = wrapper
        w.WidgetTree = { RootWidget = wrapper }
        w:AddChild(wrapper)
        wrapper.PageContent, wrapper.BackgroundContainer = new("NamedSlot"), new("Overlay")
        wrapper:AddChild(wrapper.PageContent)
        wrapper.PageContent:SetContent(panel)
        w.SB_DescriptionBox = new("SizeBox")
        w.rtxt_Description, w.ScrollBox_TextBlock = new("RichTextBlock"), new("ScrollBox")
        w.ScrollBox_TextBlock:AddChild(w.rtxt_Description)
        w.SB_DescriptionBox:SetContent(w.ScrollBox_TextBlock)
        panel:AddChild(w.SB_DescriptionBox)
        w.btn_Cancel, w.btn_Ok = new("Cancel"), new("OK")
        local group, footer = new("HorizontalBox"), new("VerticalBox")
        group:AddChild(w.btn_Ok)
        footer:AddChild(group)
        footer:AddChild(w.btn_Cancel)
        panel:AddChild(footer)
    elseif w.kind == "W_Popup_Base_C" then
        w.bIsModal, w.bSupportsActivationFocus = true, true
        for _, name in ipairs({ "UpperSlot", "ContentSlot", "FooterSlot" }) do
            w[name] = new("NamedSlot")
            w:AddChild(w[name])
        end
    elseif w.kind == "W_OptionsContainer_UE5_C" then
        w.SettingsContent = new("NamedSlot")
    elseif w.kind == "W_OnOffButton_C" then
        w.btn_Toggle = new("Button")
        w.IsActive = false
    elseif w.kind == "W_CommonCarousel_C" then
        w.FocusButton = new("Button")
        w.Carousel = new("WidgetSwitcher")
    else
        assert(w.kind == "W_Button_C" or w.kind == "W_Header_C")
    end
    return w
end
local classes, lookups = {}, {}
StaticFindObject = function(name)
    if name == "/Script/UMG.Default__WidgetBlueprintLibrary" then return library end
    local kind = name:match("%.([^%.]+)$")
    lookups[kind] = (lookups[kind] or 0) + 1
    classes[kind] = new(kind)
    return classes[kind]
end
StaticConstructObject = function(class)
    assert(class.kind ~= "CheckBox" and class.kind ~= "ComboBoxString")
    return new(class.kind)
end
local dialog, actor = new("UserWidget")
FindAllOf = function(name)
    assert(name ~= "W_Options_Gameplay_UE5_C")
    if name == "W_Options_UE5_C" then return { host } end
    if name == "MainMenuActor_C" and actor then return { actor } end
    if name == "W_MainMenu_Wrapper_C" and main then return { main.wrapper } end
    if name == blocker then return { dialog } end
    if name == "W_StandardModal_C" and modal then return { modal } end
end
local now, dirty = 0, 0
os.time = function()
    now = now + 1
    return now
end
local settings =
    { enabled = 1, social = 1, learning = 1, preset = 0, redTeam = 1, blueTeam = 0, explore = 1 }
local enrollment, failedRead, failedWrite
local availability = ""
local surveys = false
local function report(invite, stats, trials, frequency, message)
    local member = enrollment ~= nil
    local pending = enrollment == "pending"
    local function bit(value) return value and 1 or 0 end
    return (
        "approved=%d online=%d busy=%d key=%d archived=1 participating=%d pending=0 "
        .. "invite=%d statistics=%d experiments=%d surveys=%d frequency=%d "
        .. "adult=%d muted=0 verifying=%d epoch=%d restore=0 survey=0\n%s"
    ):format(
        bit(not offline),
        bit(online),
        bit(pending),
        bit(member),
        bit(member and not pending),
        bit(invite),
        stats,
        trials,
        bit(frequency > 0),
        frequency,
        bit(member),
        bit(pending),
        bit(member),
        message or ""
    )
end

HFSettings = function(req)
    calls[req] = (calls[req] or 0) + 1
    if req == "research" and failedRead then return "approved=1 pending=0" end
    local result = ""
    if req:match("^consent ") then
        if failedWrite then return nil end
        if enrollment then
            assert(req == "consent 1 1 0 5")
            return "unchanged=1 " .. report(false, 1, 0, 5, "No changes to save.")
        end
        assert(req == "consent 1 1 0 0")
        enrollment = "pending"
        result = "saved=1 "
    end
    if req == "stopSurveys" then surveys = false end
    if req == "check" or req == "research" or req == "stopSurveys" or result ~= "" then
        return result .. availability .. report(false, enrollment and 1 or 0, 0, surveys and 5 or 0)
    end
    local key, n = req:match("^set (%w+) (%d+)$")
    if key then
        settings[key] = tonumber(n)
        dirty = 1
    end
    if req == "cancel" then settings.preset = 0 end
    if req == "cancel" or req == "apply" then dirty = 0 end
    local text = "dirty=" .. dirty .. " "
    for _, page in pairs(content.pages) do
        for _, row in ipairs(page) do
            text = text .. row[1] .. "=" .. (settings[row[1]] or 0) .. " "
        end
    end
    return text
end
LoopInGameThreadWithDelay = function(_, fn)
    assert(not timer)
    timer = fn
    return 1
end
CancelDelayedAction = function() timer = nil end
local menu = require("menu/options")

local function find(label, parent)
    for _, w in ipairs(parent.children) do
        if w.InputBindText == label then return w.SettingsContent:GetChildAt(0) end
        if w.ButtonLabelText == label or w.LabelText == label or w.text == label then return w end
        local child = find(label, w)
        if child then return child end
    end
end
local function control(label) return assert(find(label, switcher.active), label) end
local function click(label, index)
    local w = control(label)
    assert(w.enabled)
    if index then
        w:SetActiveByIndex(index)
    elseif w.kind == "W_Button_C" then
        assert(not w.toggleable)
        sendClick(w)
    else
        assert(w.kind == "W_OnOffButton_C")
        w:SetCheckedState(not w.IsActive)
    end
    timer()
end
local function enter()
    local button = assert(nav.buttons.HumanFactor, "missing Human Factor header button")
    assert(button.parent == nav.HB_Buttons and button:IsVisible())
    header:SetHeaderNavSelection(FName(button.id))
    timer()
    assert(header.title == "Human Factor" and switcher.active.kind == "VerticalBox")
    assert(host.reset == false and host.apply == false and host.gamepad == false)
end
menu.tick()
menu.tick()
menu.tick()
timer()
assert(header.item == "HumanFactor" and switcher.active == game)
assert(lookups.VerticalBox == 1 and lookups.HorizontalBox == 1)
assert(nav.HB_Buttons:GetChildrenCount() == 13, "the six-tab header was never rebuilt")
assert(nav.ActiveButton == nav.buttons.game and nav.builds == 2)
-- The game can restore its six default tabs after Options opens
nav.extra = nil
nav:PopulateButtons()
timer()
assert(nav.buttons.HumanFactor and nav.ActiveButton == nav.buttons.game)
local rebuilt = nav.builds
timer()
assert(rebuilt == nav.builds and nav.HB_Buttons:GetChildrenCount() == 13)
assert(switcher:GetChildrenCount() == 3 and game.Tab_Game:GetChildrenCount() == 0 and not calls.get)
enter()
local toggle = control("Enable Human Factor")
assert(toggle.IsActive and toggle.DescriptionText:find("next mission"))
assert(toggle.DescriptionWidget == host.DescriptionText)
local preset = control("Behavioral preset")
assert(preset.OptionsAsText[1] == "Recommended")
local applyButton, cancelButton = control("Apply"), control("Cancel")
assert(applyButton.parent == cancelButton.parent and applyButton.kind == "W_Button_C")
assert(applyButton.style == "SettingsButtonStyle_C" and not applyButton.selectable)
assert(control("Research").style == "SubnavButtonStyle_C" and control("General").selected)
assert(not find("Category", switcher.active) and control("Behavior").kind == "W_Header_C")
assert(switcher.active:GetChildAt(1).kind == "ScrollBox")
assert(applyButton.parent.parent == switcher.active:GetChildAt(2))
sendClick(nav.buttons.game)
timer()
assert(not calls.apply and not calls.cancel)
click("Behavioral preset", 1)
assert(calls["set preset 1"] == 1)
assert(control("Behavioral preset") == preset and preset.DescriptionText:find("cautiously"))
assert(host.DescriptionText.text == preset.DescriptionText)
assert(control("Enable Human Factor") == toggle)
header:SetHeaderNavSelection(FName("audio"))
switcher:SetActiveWidget(audio)
timer()
assert(switcher.active == audio and dirty == 1 and not calls.apply and not calls.cancel)
local prior = lookups.HorizontalBox
classes.HorizontalBox.IsValid = function() return false end
enter()
assert(lookups.HorizontalBox == prior + 1)
assert(control("Behavioral preset").ActiveWidgetIndexInternal == 1)
sendClick(applyButton)
timer()
assert(not calls.apply)
click("Cancel")
assert(not calls.cancel and not calls.apply and not calls["reset all"])
click("Confirm")
assert(dirty == 0 and calls.cancel == 1)
local learning = control("Adaptive learning")
click("Enable Human Factor")
assert(not learning.enabled and learning.DescriptionText == "Enable Human Factor first.")
click("Enable Human Factor")
learning:SetCheckedState(false)
sendClick(control("Apply"))
timer()
assert(calls["set learning 0"] == 1 and dirty == 0 and calls.cancel == 1)
assert(calls.apply == 1 and control("Adaptive learning") == learning and learning.enabled)
assert(not calls["reset all"] and not calls["reset General"])
click("Cancel")
assert(calls.apply == 1 and calls.cancel == 1)
click("Research")
assert(control("Participation") and control("Research information"))
assert(not find("Apply", switcher.active) and not find("Cancel", switcher.active))
assert(not find("Share mission statistics", switcher.active))
click("Research information")
assert(control("Notice").kind == "W_Header_C" and not find("Privacy", switcher.active))
click("Back")
offline = false
for _, pair in ipairs({
    { "Suspects", "Aggression" },
    { "Civilians", "Compliance" },
    { "SWAT", "Red Team" },
    { "Research", "Research enrollment" },
}) do
    click(pair[1])
    assert(control(pair[2]) and control(pair[1]).selected)
    if pair[1] == "SWAT" then
        assert(control("Blue Team") and not find("Autonomy", switcher.active))
        assert(control("Door interactions"))
    end
end
local adult = "I am at least 18 and agree to the research notice"
local trials = "Participate in controlled behavioral experiments"
local stats = "Share mission statistics"
local survey = "Post-mission surveys"
local rate = "Survey frequency"
local save = "Save Preferences"
local permissions = "Research permissions"
assert(not calls.check and control(permissions).ButtonLabelText == "Join")
assert(
    control("Request deletion of submitted data")
        and not find("Withdraw participation", switcher.active)
)
click(permissions)
assert(not control(adult).IsActive and not control(stats).IsActive)
assert(not control(trials).IsActive and not control(survey).IsActive)
click(adult)
click("View Research Notice")
assert(control("Notice").kind == "W_Header_C" and control("Privacy").kind == "W_Header_C")
click("Back")
assert(control(adult).IsActive and not calls.check)
click("Cancel")
click("Research enrollment")
click("Back")
assert(not calls.check)
click("Research enrollment")
click("Confirm")
assert(calls.check == 1)
online = true
local reads = calls.research
menu.tick()
assert(calls.research == reads + 1)
assert(not find("Research enrollment", switcher.active))
click(permissions)
assert(not control(adult).IsActive)
click(rate, 2)
assert(control(survey).IsActive)
click(survey)
assert(control(rate).ActiveWidgetIndexInternal == 0)
click(survey)
assert(control(rate).ActiveWidgetIndexInternal == 1)
click(rate, 0)
assert(not control(survey).IsActive)
click(save)
assert(not enrollment)
click(adult)
click(save)
assert(not enrollment)
click(trials)
click(save)
assert(not enrollment)
click(trials)
control(stats):SetCheckedState(true)
failedRead = true
click(save)
assert(not calls["consent 1 1 0 0"] and control(stats).IsActive)
failedRead, failedWrite = false, true
click(save)
assert(not enrollment and control(stats).IsActive)
failedWrite = false
sendClick(control(save))
sendClick(control(save))
timer()
assert(enrollment == "pending" and not control(permissions).enabled)
sendClick(control(permissions))
timer()
assert(not find(save, switcher.active) and control("Retry verification"))
enrollment = "saved"
availability = "disabled=1 "
menu.tick()
assert(control("Enrollment verified. Research is paused while Human Factor is disabled."))
assert(control("Mission statistics  |  On"))
availability = "unsupported=1 "
menu.tick()
assert(control("Enrollment verified. Research requires a supported game build."))
availability = ""
menu.tick()
assert(control("Research active. Your choices apply to eligible missions."))
assert(control(permissions).enabled and control("Withdraw participation"))
assert(control("Stop sharing mission statistics") and not find("Stop surveys", switcher.active))
assert(calls["consent 1 1 0 0"] == 2 and calls.check == 1 and calls.apply == 1)
click(permissions)
assert(control(adult).IsActive and control(stats).IsActive and not control(trials).IsActive)
assert(not control(survey).IsActive and control(rate).ActiveWidgetIndexInternal == 0)
click(stats)
click(rate, 1)
click("Cancel")
surveys = true
menu.tick()
assert(control("Stop surveys"))
click(permissions)
assert(control(stats).IsActive and control(survey).IsActive)
assert(control(rate).ActiveWidgetIndexInternal == 2)
click(save)
assert(calls["consent 1 1 0 5"] == 1 and control(stats).IsActive)
click("Cancel")
failedRead = true
menu.tick()
assert(
    not find(permissions, switcher.active) and not find("Withdraw participation", switcher.active)
)
failedRead = false
menu.tick()
assert(control(permissions).enabled)
click("Stop surveys")
assert(not calls.stopSurveys)
click("Confirm")
assert(calls.stopSurveys == 1 and not calls.never and not find("Stop surveys", switcher.active))
do
    local seen = {}
    for _, category in ipairs({ "General", "Suspects", "Civilians", "SWAT" }) do
        click(category)
        for _, row in ipairs(content.pages[category]) do
            local key, label, choices = table.unpack(row)
            assert(not seen[key])
            seen[key] = true
            local before = settings[key] or 0
            local after = choices and #choices - 1 or 1 - before
            click(label, choices and after)
            assert(settings[key] == after and calls["set " .. key .. " " .. after])
            click(label, choices and before)
            assert(settings[key] == before)
        end
        click("Reset " .. category)
        assert(calls["reset " .. category])
    end
    click("General")
    session.settings = { enabled = 1, controlled = 1 }
    click("Enable Human Factor")
    click("Apply")
    assert(session.restoreGameplay)
    session.settings, session.restoreGameplay = nil, nil
end
menu.close(true)
assert(not nav.buttons.HumanFactor and nav.HB_Buttons:GetChildrenCount() == 11)
assert(nav.ActiveButton == nav.buttons.audio)
assert(
    not timer and not header.item and switcher.active == audio and switcher:GetChildrenCount() == 2
)
world.GetFullName = function() return "FrontEnd" end
header.SelectedNavOption = FName("None")
menu.tick()
assert(header.item and timer and nav.buttons.HumanFactor)
assert(nav.ActiveButton == nav.buttons.audio)
host.hidden = true
timer()
assert(
    not timer
        and not header.item
        and not nav.buttons.HumanFactor
        and switcher:GetChildrenCount() == 2
)

world.GetFullName = function() return "MainMenuV3" end
main = new("Menu")
main.localPlayer, main.world = true, world
main.wrapper = new("UserWidget")
main.wrapper.WidgetStack = { GetActiveWidget = function() return main end }
main.MainMenuOverlay = new("UserWidget")
main.MainMenuOverlay.WidgetStack = new("Stack")
main.SinglePlayerButton, main.SettingsButton = new("Single"), new("Settings")
main.SettingsButton.focused = true
main:ActivateWidget()
HFCombatLayout = function() return false end
main.LoginComplete = false
local solo, invited, accepted, dismissed = true, false, 0, 0
package.loaded["core/helpers"].singlePlayer = function() return solo end
local chosen
enrollment = nil
HFSettings = function(command)
    if command:match("^consent ") then
        assert(not invited and not enrollment)
        accepted, invited = accepted + 1, true
        chosen, enrollment = command, "pending"
        local a, b, f = command:match("^consent 1 (%d) (%d) (%d)$")
        return "saved=1 "
            .. report(false, tonumber(a), tonumber(b), tonumber(f), "Awaiting verification.")
    elseif command == "decline" then
        dismissed, invited = dismissed + 1, true
        return "saved=1 " .. report(false, 0, 0, 0)
    elseif command == "research" and enrollment then
        return report(false, 1, 1, 5, "Research preferences saved.")
    else
        assert(command == "research" or command == "cancel")
    end
    return report(not invited, 0, 0, 0)
end
local function waitMenu()
    menu.tick()
    menu.tick()
    assert(not modal)
end
waitMenu()
main.bShowMouseCursor = true
main.SinglePlayerButton.enabled = false
waitMenu()
main.SinglePlayerButton.enabled = true
main.SinglePlayerButton.hidden = true
waitMenu()
main.SinglePlayerButton.hidden = false
main.Searching = true
waitMenu()
main.Searching = false
main.MultiplayerActive = true
waitMenu()
main.MultiplayerActive = false
solo = false
waitMenu()
solo = true
main.MainMenuOverlay.WidgetStack.active = new("Popup")
waitMenu()
main.MainMenuOverlay.hidden = true
for _, name in ipairs({ "W_ShaderCompilation_C", "W_DLC_Acknowledgement_C", "W_StandardModal_C" }) do
    blocker = name
    waitMenu()
end
dialog.hidden = true
local function card()
    return modal.ScrollBox_TextBlock:GetChildAt(1)
end
local function choice(label)
    for i, child in ipairs(card().children) do
        if child.text and child.text:find("<EmphasisYellow>" .. label .. "</>", 1, true) then
            return card():GetChildAt(i)
        end
    end
    error(label)
end
local function press(label)
    sendClick(find(label, modal) or choice(label))
    timer()
end
local function show()
    invited, enrollment = false, nil
    menu.tick()
    assert(not modal)
    menu.tick()
    local wrapper = modal.W_PageWrapper
    local popup = wrapper.PageContent:GetChildAt(0)
    assert(popup.kind == "W_Popup_Base_C")
    assert(not popup.bIsModal and not popup.bSupportsActivationFocus)
    assert(wrapper.redLineHidden)
    assert(wrapper.BackgroundContainer.hidden and not wrapper.bUseFixedAspect)
    assert(popup.UpperSlot.hidden and popup.UpperSlot:GetChildrenCount() == 0)
    assert(popup.ContentSlot:GetChildAt(0) == modal.SB_DescriptionBox)
    assert(modal.SB_DescriptionBox.maxHeight == 520)
    assert(popup.FooterSlot:GetChildAt(0) == modal.btn_Cancel:GetParent())
    assert(modal.rtxt_Description.hidden and card():GetChildAt(0).text == content.invitation)
    assert(content.invitation:find("<EmphasisYellow>HUMAN FACTOR</>", 1, true))
    assert(find("Accept All", popup).style == "SimpleButtonStyle_C")
    assert(find("View Research Notice", popup).style == modal.btn_Cancel.style)
    assert(
        find(save, popup)
            and modal.btn_Cancel.ButtonLabelText == "Decline"
            and modal.btn_Cancel.focused
    )
    for _, name in ipairs({ adult, stats, trials, survey }) do
        assert(choice(name).ButtonLabelText == "Off")
    end
    assert(choice(rate).ButtonLabelText == "Never")
    main.SettingsButton.focused = false
end
local context = { get = function() return modal end }
show()
modal:DeactivateWidget()
timer()
assert(not modal and not invited and not timer)
main.wrapper = nil
main.detached, main.bShowMouseCursor = true, false
actor = new("MainMenuActor")
actor.Widget = new("WidgetComponent")
actor.Widget.widget = main
actor.Widget.bReceiveHardwareInput = true
main.controller = new("Controller")
main.controller.localPlayer, main.controller.world = true, world
main.MainMenuOverlay.owner = main.controller
waitMenu()
actor.world = world
main.MainMenuOverlay.detached = true
waitMenu()
main.MainMenuOverlay.detached = false
main.controller.localPlayer = false
waitMenu()
main.controller.localPlayer = true
show()
dialog.hidden = false
blocker = "W_DLC_Acknowledgement_C"
menu.tick()
assert(not modal and not invited and not timer)
main.SettingsButton.focused = true
blocker = nil
show()
menu.tick()
held = "Gamepad_FaceButton_Bottom"
sendClick(find("Accept All", modal))
timer()
held = nil
timer()
assert(accepted == 0)
press("Accept All")
assert(accepted == 0 and modal.ScrollBox_TextBlock.last.text:find("Confirm your age"))
press(adult)
press(save)
assert(not invited and modal.ScrollBox_TextBlock.last.text:find("Decline"))
press(trials)
press(save)
assert(not invited and modal.ScrollBox_TextBlock.last.text:find("Experiments require"))
press(rate)
press(rate)
assert(
    choice(survey).ButtonLabelText == "On" and choice(rate).ButtonLabelText == "Every five missions"
)
press("View Research Notice")
local details = card()
assert(modal.rtxt_Description.hidden and not details.hidden and not invited)
assert(details:GetChildrenCount() == 4)
for i, title in ipairs({ "NOTICE", "PRIVACY" }) do
    local heading = details:GetChildAt(2 * i - 2)
    local body = details:GetChildAt(2 * i - 1)
    assert(heading.kind == "W_Header_C" and heading.LabelText == title)
    assert(not heading.bIsButton and heading.UseDarkStyle == true)
    assert(body.kind == "RichTextBlock" and body.text == content.notice[i].text)
    assert(body.TextStyleSet == modal.rtxt_Description.TextStyleSet)
    assert(not body.text:find("Ages 18 and up", 1, true))
end
onBack(context)
timer()
assert(choice(adult).ButtonLabelText == "On" and choice(trials).ButtonLabelText == "On")
assert(choice(rate).ButtonLabelText == "Every five missions")
assert(find("View Research Notice", modal).focused and not invited)
onCancel(context)
timer()
assert(not modal and dismissed == 1 and main.SettingsButton.focused)
waitMenu()
show()
onBack(context)
timer()
assert(not modal and dismissed == 2 and accepted == 0)
show()
timer()
press(adult)
sendClick(find("Accept All", modal))
sendClick(find("Accept All", modal))
timer()
assert(accepted == 1 and chosen == "consent 1 1 1 5")
assert(card():GetChildAt(0).text:find("Awaiting verification"))
enrollment = "saved"
menu.tick()
assert(card():GetChildAt(0).text:find("Research active"))
onBack(context)
timer()
assert(not timer and not modal and dismissed == 2 and main.SettingsButton.focused)
waitMenu()
for _, case in ipairs({
    { "consent 1 1 0 0", stats },
    { "consent 1 0 0 1", survey },
    { "consent 1 0 1 1", trials, rate },
}) do
    show()
    timer()
    press(adult)
    for i = 2, #case do
        press(case[i])
    end
    press(save)
    assert(chosen == case[1])
    onBack(context)
    timer()
    assert(not modal and not timer)
    waitMenu()
end
world.GetFullName = function() return "FrontEnd" end

-- Selection still needs to work when the native click hook fails
host.hidden = false
package.loaded["menu/page"] = nil
RegisterHook = function() return -1, -1 end
local page = assert(require("menu/page").attach(host))
page:register()
header:SetHeaderNavSelection(FName("HumanFactor"))
assert(page:sync())
page:clear()
local picked = 0
page:tabs({ "General", "Research" }, "General", function(label) assert(label == "Research") end)
page:toolbar({
    { "Cancel", function() error("wrong action") end },
    { "Apply", function() picked = picked + 1 end },
})
page:poll()
assert(picked == 0 and control("Apply").selectable)
control("Apply"):SetIsSelected(true, false)
page:poll()
page:poll()
assert(picked == 1 and not control("Apply").selected)
local replacement = assert(require("menu/page").attach(host))
replacement:register()
page:remove(true)
RegisterHook = function() error("hook unavailable") end
assert(replacement:sync())
assert(nav.buttons.HumanFactor and switcher:GetChildrenCount() == 3)
replacement:remove()
assert(not nav.buttons.HumanFactor and switcher:GetChildrenCount() == 2)
host.hidden = true

local view = require("menu/widgets")
local delayed, due
view.attach = function(_, kind)
    if delayed then return end
    assert(not screen)
    screen = {
        kind = kind,
        clear = function() inputs = {} end,
        text = function() end,
        focus = function() end,
        button = function(_, label, fn) inputs[label] = fn end,
        row = function(_, label, _, _, fn) inputs[label] = fn end,
        alive = function() return not session.loading end,
        remove = function() screen = nil end,
    }
    return screen
end
world.GetFullName = function() return "Mission" end
package.loaded.UEHelpers.GetGameplayStatics = function()
    return { IsGamePaused = function() return false end }
end
local score = { IsValid = function() return true end }
world.GameState = { ScoringManager = score, KilledSWATCharacters = { {} } }
view.find = function(name)
    assert(name ~= "W_MissionScore_ScorePanel_C")
    if name == "W_MissionOptions_C" then return host end
end
HFSettings = function(req)
    calls[req] = (calls[req] or 0) + 1
    if req:match("^scored ") then due = true end
    if req:match("^submit ") or req == "skip" or req == "never" then due = false end
    return due and "survey=1" or "survey=0"
end
local function debrief(failed)
    session.session, session.studying = "1-1-1", true
    score.bCachedMissionFailed, score.bCachedHasClearedMission = false, false
    menu.tick()
    assert(not screen)
    score.bCachedMissionFailed, score.bCachedHasClearedMission = failed, not failed
    world.key = "other"
    menu.tick()
    menu.tick()
    assert(not due and not screen)
    world.key = nil
    menu.tick()
    assert(due and not screen)
    delayed = true
    menu.tick()
    assert(due and not screen)
    delayed = false
    menu.tick()
    assert(screen and screen.kind == "survey" and not session.studying)
end
debrief(true)
inputs[content.questions[1][1]](6)
inputs[content.questions[5][1]](3)
inputs.Submit()
menu.tick()
menu.tick()
assert(not screen and not timer and calls["submit 6 0 0 0 3"] == 1)
assert(calls["scored failed 1"] == 1)
debrief(false)
local skipped = calls.skip or 0
inputs.Skip()
assert(calls.skip == skipped + 1)
assert(not screen and not timer and calls["scored completed 1"] == 1)
debrief(false)
inputs["Don't ask again"]()
assert(not screen and not timer and calls.never == 1)
debrief(false)
local previous = calls.skip
session.session = "1-1-2"
timer()
assert(not screen and not timer and calls.skip == previous)
menu.close(true)
