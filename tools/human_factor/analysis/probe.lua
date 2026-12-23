local prefix, targets = ...

local function path(obj)
    if obj and obj:IsValid() then return obj:GetFullName():match("^%S+ (.+)$") end
end

local function declared(cls, field)
    for _ = 1, 64 do
        local owner = path(cls)
        if not owner then return false end
        if owner == field.owner then
            local found = false
            cls:ForEachProperty(function(prop)
                if prop:GetFName():ToString() == field.name then
                    found = prop:IsA(PropertyTypes[field.kind])
                    return true
                end
            end)
            return found
        end
        cls = cls:GetSuperStruct()
    end
    return false
end

local function sample(target, obj, role, tick)
    local name = path(obj)
    if not name then return end
    local cls = obj:GetClass()
    if path(cls) ~= target.class then return end
    local sight, loss
    for _, field in ipairs(target.fields) do
        if not declared(cls, field) then
            print(prefix .. " unverified declaration " .. field.name .. "\n")
            return
        end
        local value = obj:GetPropertyValue(field.name)
        local text
        if field.kind == "BoolProperty" and type(value) == "boolean" then
            text = tostring(value)
        elseif
            field.kind == "FloatProperty"
            and type(value) == "number"
            and math.abs(value) < math.huge
        then
            text = string.format("%.17g", value)
        else
            print(prefix .. " unreadable " .. field.name .. "\n")
            return
        end
        if field.name == "SightRadius" then sight = value end
        if field.name == "LoseSightRadius" then loss = value end
        if field.expected ~= nil and value ~= field.expected then
            print(
                prefix
                    .. " mismatch "
                    .. name
                    .. " "
                    .. field.name
                    .. " expected "
                    .. tostring(field.expected)
                    .. " observed "
                    .. text
                    .. "\n"
            )
        end
        print(
            prefix
                .. " "
                .. table.concat({ role, name, field.owner, field.name, tick, text }, "\t")
                .. "\n"
        )
    end
    if sight and loss and not (sight > 0 and loss >= sight) then
        print(prefix .. " inconsistent sight thresholds " .. name .. "\n")
    end
end

local function inspect(target, tick)
    local class = StaticFindObject(target.generated)
    if path(class) ~= target.generated then return end
    local cdo = class:GetCDO()
    if path(cdo) ~= target.cdo then return end
    local obj = cdo
    if target.component then
        obj = StaticFindObject(target.path)
    end
    if path(obj) == target.path then sample(target, obj, "default", tick) end
    for _, actor in ipairs(FindAllOf(class:GetFName():ToString()) or {}) do
        local name = path(actor)
        if name and path(actor:GetClass()) == target.generated then
            local instance = actor
            if target.component then
                instance = StaticFindObject(name .. ":" .. target.component)
            end
            sample(target, instance, "instance", tick)
        end
    end
end

print(prefix .. " begin\n")
local function poll(tick)
    for _, target in ipairs(targets) do
        local ok, err = pcall(inspect, target, tick)
        if not ok then print(prefix .. " " .. tostring(err) .. "\n") end
    end
    if tick < 60 then ExecuteInGameThreadWithDelay(5000, function() poll(tick + 1) end) end
end
ExecuteInGameThread(function() poll(1) end)
