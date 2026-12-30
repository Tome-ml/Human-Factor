local helpers = require("core/helpers")
local View = {}
View.__index = View

local function valid(widget)
    return widget and widget:IsValid() and not widget:HasAnyFlags(helpers.templates)
end

local function visible(widget)
    for _ = 1, 32 do
        if not valid(widget) or not widget:IsVisible() or not widget:GetIsEnabled() then
            return false
        end
        if widget:IsA("/Script/UMG.UserWidget") and widget:IsInViewport() then return true end
        local parent = widget:GetParent()
        if not valid(parent) then
            local tree = widget:GetOuter()
            if not valid(tree) or not tree:IsA("/Script/UMG.WidgetTree") then return false end
            parent = tree:GetOuter()
        elseif
            parent:IsA("/Script/UMG.WidgetSwitcher")
            and not helpers.same(parent:GetActiveWidget(), widget)
        then
            return false
        end
        widget = parent
    end
    return false
end

function View.find(name)
    for _, host in ipairs(FindAllOf(name) or {}) do
        if helpers.attempt(visible, host) then return host end
    end
end

local styleFields = {
    TextBlock = { "Font", "ColorAndOpacity" },
    CheckBox = { "WidgetStyle" },
    ComboBoxString = { "WidgetStyle", "ItemStyle", "Font", "ForegroundColor" },
}

-- Only the invitation and debrief share a panel with their host
local function dialogLayout(host)
    local samples, best, rank, visited = {}, nil, 0, 0
    local function walk(widget, depth)
        if depth > 18 or visited >= 480 or not valid(widget) or not widget:IsVisible() then
            return
        end
        visited = visited + 1
        for kind in pairs(styleFields) do
            if not samples[kind] and widget:IsA("/Script/UMG." .. kind) then
                samples[kind] = widget
            end
        end
        if widget:IsA("/Script/UMG.UserWidget") then
            local tree = widget.WidgetTree
            if valid(tree) then walk(tree.RootWidget, depth + 1) end
        elseif widget:IsA("/Script/UMG.PanelWidget") then
            local size = widget:GetChildrenCount()
            local score = 0
            if widget:IsA("/Script/UMG.ScrollBox") then
                score = 100 - depth
            elseif widget:IsA("/Script/UMG.VerticalBox") then
                score = 40 - depth + math.min(10, size)
            end
            if score > rank and widget:GetIsEnabled() and widget:GetVisibility() ~= 3 then
                best, rank = widget, score
            end
            if widget:IsA("/Script/UMG.WidgetSwitcher") then
                walk(widget:GetActiveWidget(), depth + 1)
            else
                for i = 0, size - 1 do
                    walk(widget:GetChildAt(i), depth + 1)
                end
            end
        end
    end
    walk(host.WidgetTree.RootWidget, 0)
    return best, samples
end

function View:make(kind)
    local class = self.classes[kind]
    if not class or not class:IsValid() then
        class = StaticFindObject("/Script/UMG." .. kind)
        assert(class and class:IsValid())
        self.classes[kind] = class
    end
    local widget = StaticConstructObject(class, self.host.WidgetTree)
    assert(valid(widget))
    local source = self.style[kind]
    if valid(source) then
        for _, field in ipairs(styleFields[kind]) do
            pcall(function() widget[field] = source[field] end)
        end
    end
    return widget
end

function View.attach(host, kind)
    assert(kind == "invite" or kind == "survey")
    local parent, style = dialogLayout(host)
    if not parent then return end
    local self = setmetatable(
        { host = host, parent = parent, style = style, kind = kind, inputs = {}, classes = {} },
        View
    )
    self.root = self:make("VerticalBox")
    self.mount = self.root
    if parent:IsA("/Script/UMG.VerticalBox") then
        self.mount = self:make("SizeBox")
        self.mount:SetMaxDesiredHeight(420)
        local scroll = self:make("ScrollBox")
        assert(scroll:AddChild(self.root):IsValid())
        assert(self.mount:AddChild(scroll):IsValid())
    end
    assert(parent:AddChild(self.mount):IsValid())
    return self
end

function View:alive()
    return visible(self.host)
        and visible(self.parent)
        and valid(self.root)
        and valid(self.mount)
        and helpers.same(self.mount:GetParent(), self.parent)
end

function View:remove()
    if valid(self.mount) then self.mount:RemoveFromParent() end
end

function View:clear()
    self.root:ClearChildren()
    self.inputs = {}
end

local function add(parent, widget)
    local slot = parent:AddChild(widget)
    assert(slot:IsValid())
    pcall(function() slot:SetPadding({ Left = 8, Right = 8, Top = 4, Bottom = 4 }) end)
end

function View:text(label, parent)
    local widget = self:make("TextBlock")
    widget:SetText(FText(label))
    widget:SetAutoWrapText(true)
    add(parent or self.root, widget)
    return widget
end

function View:row(label, options, value, action)
    local widget
    if options then
        local line = self:make("HorizontalBox")
        add(self.root, line)
        self:text(label, line)
        widget = self:make("ComboBoxString")
        widget.bIsFocusable = true
        widget.EnableGamepadNavigationMode = true
        for _, item in ipairs(options) do
            widget:AddOption(item)
        end
        add(line, widget)
    else
        widget = self:make("CheckBox")
        widget.IsFocusable = true
        self:text(label, widget)
        add(self.root, widget)
    end
    local input = { widget = widget, choices = options, action = action, label = label }
    self:setValue(input, value)
    self.inputs[#self.inputs + 1] = input
    return input
end

function View:setValue(input, value)
    input.value = value
    if input.choices then
        input.widget:SetSelectedIndex(value)
    else
        input.widget:SetIsChecked(value == 1)
    end
end

function View:button(label, action)
    return self:row(label, nil, 0, action)
end

function View:focus(label)
    for _, input in ipairs(self.inputs) do
        if input.label == label then
            local owner = self.host:GetOwningPlayer()
            local focus = input.focus or input.widget
            if valid(owner) and valid(focus) then focus:SetUserFocus(owner) end
            return
        end
    end
end

function View:poll()
    for _, input in ipairs(self.inputs) do
        local widget = input.widget
        if not valid(widget) then error("menu rebuilt") end
        local value = input.choices and widget:GetSelectedIndex() or (widget:IsChecked() and 1 or 0)
        if value >= 0 and value ~= input.value then
            input.value = value
            input.action(value, self, input)
            return
        end
    end
end

return View
