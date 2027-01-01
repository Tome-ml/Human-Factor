local Access = {}
Access.__index = Access

local function cell(x, y, z)
    return math.floor(x / 180) .. "/" .. math.floor(y / 180) .. "/" .. math.floor(z / 100)
end

function Access.cell(v)
    return cell(v.X, v.Y, v.Z)
end

--@reference
function Access.new()
    return setmetatable({ nodes = {}, tracks = {}, size = 0 }, Access)
end
--@end
--@include routes

local function position(actor, location)
    local v = location or actor:K2_GetActorLocation()
    local x, y, z = v.X, v.Y, v.Z
    if math.abs(x) < math.huge and math.abs(y) < math.huge and math.abs(z) < math.huge then
        return { x = x, y = y, z = z, cell = cell(x, y, z) }
    end
end

function Access.position(actor, location)
    local ok, point = pcall(position, actor, location)
    if ok then return point end
end

function Access.distance(p, q)
    return math.sqrt((p.X - q.X) ^ 2 + (p.Y - q.Y) ^ 2 + (p.Z - q.Z) ^ 2)
end

local function congested(path, goal, now, origin, needEndpoint)
    local cells = { Access.cell(origin) }
    local x, y, z
    path.PathPoints:ForEach(function(_, ref)
        local v = ref:get()
        x, y, z = v.X, v.Y, v.Z
        cells[#cells + 1] = cell(x, y, z)
        if #cells >= 16 then return true end
    end)
    local query = "avoid " .. now .. " " .. goal .. " " .. table.concat(cells, " ")
    if HFWork(query) == "yes" then return true end
    -- Longer paths still need the full endpoint walk
    if needEndpoint and x and #cells < 16 then return false, { X = x, Y = y, Z = z } end
end

local function endpoint(path, segment)
    local x, y, z, corner
    path.PathPoints:ForEach(function(_, ref)
        local v = ref:get()
        x, y, z = v.X, v.Y, v.Z
        if corner and not corner.next then corner.next = { X = x, Y = y, Z = z } end
        if
            segment and (x - segment.X) ^ 2 + (y - segment.Y) ^ 2 + (z - segment.Z) ^ 2 <= 15 ^ 2
        then
            corner = { X = x, Y = y, Z = z }
        end
    end)
    if not x then return nil, "empty path" end
    return { X = x, Y = y, Z = z }, nil, corner
end

local nativeFunction = 0x400
function Access.signature(name, expected, typesOnly)
    local fn = StaticFindObject("/Script/ReadyOrNot." .. name)
    if not fn or not fn:IsValid() or fn:GetFunctionFlags() & nativeFunction == 0 then
        return false
    end
    local fields = {}
    fn:ForEachProperty(function(p)
        local kind = "?"
        if p:IsA(PropertyTypes.StructProperty) then
            kind = p:GetStruct():GetFName():ToString()
        elseif PropertyTypes.ClassProperty and p:IsA(PropertyTypes.ClassProperty) then
            kind = "class"
        elseif p:IsA(PropertyTypes.ObjectProperty) then
            kind = p:GetPropertyClass():GetFName():ToString()
        elseif p:IsA(PropertyTypes.EnumProperty) then
            kind = p:GetEnum():GetFName():ToString()
        elseif p:IsA(PropertyTypes.BoolProperty) then
            kind = "bool"
        end
        fields[#fields + 1] = typesOnly and kind or p:GetFName():ToString() .. ":" .. kind
    end)
    return table.concat(fields, " ") == expected
end

function Access.destination(controller, segment)
    local lib = StaticFindObject("/Script/AIModule.Default__AIBlueprintHelperLibrary")
    if not lib or not lib:IsValid() then return nil, "path unavailable" end
    local path = lib:GetCurrentPath(controller)
    if not path or not path:IsValid() then return nil, "invalid path" end
    local partial = path:IsPartial()
    if partial ~= false then return nil, partial and "partial" or "path unavailable" end
    return endpoint(path, segment)
end

-- The capsule center can sit above the navmesh query extent
local function feet(pawn, position, half)
    if not half then
        local capsule = pawn.CapsuleComponent
        if not capsule or not capsule:IsValid() then return position end
        half = capsule:GetScaledCapsuleHalfHeight()
    end
    return { X = position.X, Y = position.Y, Z = position.Z - half }
end

local navigationSystem = "/Script/NavigationSystem.Default__NavigationSystemV1"
function Access.path(officer, destination, goal, now, nav, origin, needEndpoint, half)
    nav = nav or StaticFindObject(navigationSystem)
    if not nav or not nav:IsValid() then return end
    origin = origin or officer.pawn:K2_GetActorLocation()
    local path = nav:FindPathToLocationSynchronously(
        officer.pawn,
        feet(officer.pawn, origin, half),
        destination,
        officer.controller,
        nil
    )
    if not path or not path:IsValid() then return "no path" end
    local partial = path:IsPartial()
    if partial == true then return "partial" end
    local length = path:GetPathLength()
    if partial == false and type(length) == "number" and length < math.huge then
        if length <= 0 then return "no path" end
        if HFWork and goal then
            local ok, avoid, finish = pcall(congested, path, goal, now, origin, needEndpoint)
            if ok and avoid then return "busy approach" end
            if finish then return length, path, nav, finish end
        end
        return length, path, nav
    end
end

function Access.route(officer, target, goal, now)
    local destination = target:K2_GetActorLocation()
    if
        target:IsA("/Script/ReadyOrNot.CyberneticCharacter")
        or target:IsA("/Script/ReadyOrNot.ReadyOrNotCharacter")
    then
        destination = feet(target, destination)
    end
    return Access.path(officer, destination, goal, now)
end

function Access.dimensions(pawn)
    local capsule = pawn.CapsuleComponent
    if not capsule or not capsule:IsValid() then error("missing movement capsule") end
    local owner = capsule:GetOwner()
    if not owner or not owner:IsValid() or owner:GetAddress() ~= pawn:GetAddress() then return end
    local radius, half = capsule:GetScaledCapsuleRadius(), capsule:GetScaledCapsuleHalfHeight()
    if not (radius > 0 and half >= radius and half < math.huge) then return end
    return radius, half
end

local clear = { R = 0, G = 0, B = 0, A = 0 }
local function trace(system, pawn, a, b, r)
    local hit = {}
    local contact =
        system:SphereTraceSingle(pawn, a, b, r, 0, false, {}, 0, hit, true, clear, clear, 0)
    return contact, hit
end

function Access.approach(
    officer,
    destination,
    now,
    system,
    precise,
    navigation,
    sweptFrom,
    radius,
    half
)
    local pawn = officer.pawn
    if not sweptFrom then
        radius, half = Access.dimensions(pawn)
    end
    if not radius then return nil, "invalid capsule" end
    local origin = sweptFrom or pawn:K2_GetActorLocation()
    local start = feet(pawn, origin, half)
    local goal = feet(pawn, destination, half)
    local length, path, nav, finish =
        Access.path(officer, goal, Access.cell(destination), now, navigation, origin, true, half)
    if type(length) ~= "number" then return nil, length or "path unavailable" end
    if length > 650 or length < (precise and radius / 4 or radius) then
        return nil, "invalid distance"
    end
    -- Navmesh paths can cross closed doors
    finish = finish or endpoint(path)
    if
        not finish
        or math.abs(finish.Z - goal.Z) > radius
        or length > Access.distance(finish, start) + radius
        or (finish.X - goal.X) ^ 2 + (finish.Y - goal.Y) ^ 2 > radius ^ 2
        or nav:NavigationRaycast(pawn, start, finish, {}, nil, officer.controller) ~= false
    then
        return nil, "invalid destination"
    end
    local center = { X = finish.X, Y = finish.Y, Z = finish.Z + half }
    if
        not sweptFrom
        or center.X ~= destination.X
        or center.Y ~= destination.Y
        or center.Z ~= destination.Z
    then
        if trace(system, pawn, origin, center, radius) ~= false then return nil, "obstructed" end
    end
    return finish, radius, half, nav
end

local function owner(hit)
    local part = hit.Component and hit.Component:Get()
    if part and part:IsValid() and part.GetOwner then
        local actor = part:GetOwner()
        if actor and actor:IsValid() then return actor end
    end
end
Access.hitOwner = owner --@debug

function Access.queuedDoor(order)
    -- The hit is not authoritative if the game will resolve the target later
    if
        order.Command.bGrabContextualDataOnExecute ~= false
        or order.Command.bUseSecondaryContextData ~= false
    then
        return
    end
    local actor = owner(order.ContextualData)
    if actor and actor:IsA("/Script/ReadyOrNot.Door") then return actor end
end

-- Closed doors sometimes register as walls
local staticMobility
local function fixed(hit)
    if hit.bBlockingHit ~= true or hit.bStartPenetrating ~= false or not hit.Component then
        return false
    end
    local part = hit.Component:Get()
    if not part or not part:IsValid() then return false end
    local value = part.Mobility
    if type(value) ~= "number" then return false end
    if staticMobility then return value == staticMobility end
    local mobility = StaticFindObject("/Script/Engine.EComponentMobility")
    if not mobility or not mobility:IsValid() then return false end
    if mobility:GetNameByValue(value):ToString():match("([^:]+)$") ~= "Static" then
        return false
    end
    staticMobility = value
    return true
end

local function wall(system, pawn, p, q, r)
    local contact, hit = trace(system, pawn, p, q, r)
    if contact and fixed(hit) and hit.ImpactNormal and math.abs(hit.ImpactNormal.Z) <= 0.25 then
        return hit.Distance or 0
    end
end

-- A shared room group does not guarantee a passage
local function roomGroup(pawn)
    if not pawn.GetOverlappingActors then return end
    local class = StaticFindObject("/Script/ReadyOrNot.RoomVolume")
    if not class or not class:IsValid() then return end
    local volumes = {}
    pawn:GetOverlappingActors(volumes, class)
    local volume = volumes[1]
    if
        #volumes == 1
        and volume:IsValid()
        and volume:IsA("/Script/ReadyOrNot.RoomVolume")
        and pawn:GetWorld():GetAddress() == volume:GetWorld():GetAddress()
        and pawn:IsOverlappingActor(volume)
    then
        local id = volume.RoomGroupID
        if math.type(id) == "integer" and id > 0 then return id end
    end
end

local function obstruction(hit, seen)
    local actor = owner(hit)
    if not actor then return end
    if actor:IsA("/Script/ReadyOrNot.Door") then
        local v = hit.ImpactPoint
        return "door", nil, { actor = actor, hit = v and { X = v.X, Y = v.Y, Z = v.Z } }
    end
    for id, other in pairs(seen) do
        if
            other.npc.officerKind == "squad"
            and other.pawn:IsValid()
            and actor:GetAddress() == other.pawn:GetAddress()
        then
            return "busy", id
        end
    end
end

local sides = { -1, 1 }
local offsets = { 1, 2, 0.5, 1.5 }
local function shifted(v, x, y)
    return { X = v.X + x, Y = v.Y + y, Z = v.Z }
end
Access.shifted = shifted

local function doorOffset(doors, p, dx, dy, r, h, span)
    if not doors then return end
    for _, item in ipairs(doors) do
        local c = item.center
        if c and math.abs(c.z - p.Z) <= h then
            local u, v = c.x - p.X, c.y - p.Y
            local along, side = u * dx + v * dy, (v * dx - u * dy) / (r * span)
            if along > 0 and along < span * span and math.abs(side) <= 2 then return side end
        end
    end
end

local function crossing(p, q, x, y)
    local dx, dy = q.X - p.X, q.Y - p.Y
    -- Short sidesteps can fall inside the arrival radius
    if x * x + y * y < (dx * dx + dy * dy) / 64 then
        return shifted(p, x + dx / 8, y + dy / 8), shifted(q, x - dx / 8, y - dy / 8)
    end
    return shifted(p, x, y), shifted(q, x, y)
end

local function probe(entry, system, p, q, r, h, now, seen, anchor, outdoors, doors, nav)
    local pawn = entry.pawn
    if not nav or not nav:IsValid() then return "blocked" end
    local target = anchor and { X = q.X, Y = q.Y, Z = q.Z }
    local floor = {}
    local projected = nav.K2_ProjectPointToNavigation
        and nav:K2_ProjectPointToNavigation(
            pawn,
            { X = q.X, Y = q.Y, Z = p.Z - h },
            floor,
            nil,
            nil,
            { X = r, Y = r, Z = 4 * r }
        )
    if projected then
        -- Projection near a closed door can shift the goal sideways
        projected = type(floor.Z) == "number"
            and type(floor.X) == "number"
            and type(floor.Y) == "number"
            and (q.X - floor.X) ^ 2 + (q.Y - floor.Y) ^ 2 <= r * r
            and math.abs(floor.Z + h - p.Z) <= 4 * r
        if projected then
            q.X, q.Y, q.Z = floor.X, floor.Y, floor.Z + h
        end
    end
    local dx, dy = q.X - p.X, q.Y - p.Y
    local span = math.sqrt(dx * dx + dy * dy)
    if span <= r or math.abs(q.Z - p.Z) > span then return "blocked" end
    local x, y = -dy * r / span, dx * r / span
    local contact, hit = trace(system, pawn, p, q, r)
    if contact then
        local ok, reason, id, door = pcall(obstruction, hit, seen)
        if ok and reason then return reason, id, door end
        if not fixed(hit) or not hit.ImpactNormal or math.abs(hit.ImpactNormal.Z) > 0.25 then
            return "blocked"
        end
        -- Door pivots only suggest where to check for clearance
        local hint = doorOffset(doors, p, dx, dy, r, h, span)
        local jamb = false
        for _, sign in ipairs(sides) do
            local a, b = shifted(p, x * sign, y * sign), shifted(q, x * sign, y * sign)
            a.Z, b.Z = a.Z + h - r, b.Z + h - r
            local towardDoor = hint and sign * hint > 0
            if towardDoor or not wall(system, pawn, a, b, r / 4) then
                jamb = true
                for i = towardDoor and 0 or 1, #offsets do
                    local scale = i == 0 and hint or sign * offsets[i]
                    local start, finish = crossing(p, q, x * scale, y * scale)
                    local blocked, side = trace(system, pawn, start, finish, r)
                    if blocked == false then
                        blocked, side = trace(system, pawn, p, start, r)
                    end
                    if blocked == false then
                        blocked, side = trace(system, pawn, finish, q, r)
                    end
                    if blocked == false then
                        if projected == false then return "inaccessible" end
                        local goal = { X = q.X, Y = q.Y, Z = q.Z - h }
                        local length = Access.path(entry, goal, nil, nil, nav, p, false, h)
                        if type(length) ~= "number" then return "inaccessible" end
                        return "passage", nil, nil, scale * r
                    end
                    local read, kind, who, targetDoor = pcall(obstruction, side, seen)
                    if read and kind then return kind, who, targetDoor end
                    if not blocked or not fixed(side) then return "blocked" end
                end
            end
        end
        return jamb and "jamb" or "wall"
    end
    if contact ~= false then return "blocked" end
    if projected == false then return "inaccessible" end
    local finish, reason = Access.approach(entry, q, now, system, false, nav, p, r, h)
    if not finish then
        if reason == "partial" or reason == "no path" or reason == "invalid destination" then
            return "inaccessible"
        end
        return "blocked"
    end
    q.X, q.Y, q.Z = finish.X, finish.Y, finish.Z + h
    if anchor then
        -- Stopping short can skew the reverse probe
        if
            (q.X - target.X) ^ 2 + (q.Y - target.Y) ^ 2 + (q.Z - target.Z) ^ 2 > r * r
            or trace(system, pawn, anchor, target, r) ~= false
        then
            return "blocked"
        end
        p, q = anchor, target
        dx, dy = q.X - p.X, q.Y - p.Y
        span = math.sqrt(dx * dx + dy * dy)
        if span <= r then return "blocked" end
        x, y = -dy * r / span, dx * r / span
    end
    local function narrow(t)
        for _, sign in ipairs(sides) do
            local u, v = x * sign, y * sign
            local a, b
            if t then
                a = { X = p.X + t * dx, Y = p.Y + t * dy, Z = p.Z + t * (q.Z - p.Z) }
                b = shifted(a, 4 * u, 4 * v)
            else
                -- Angled traces can miss both jambs
                a, b = shifted(p, 3 * u, 3 * v), shifted(q, 3 * u, 3 * v)
            end
            if not wall(system, pawn, a, b, r / 4) then return false end
        end
        return true
    end
    -- A single width check also catches narrow corridors
    local near, far = narrow(0), narrow(1)
    if
        math.abs(p.Z - q.Z) > r
        or near ~= far
        or not near and (narrow(0.5) or narrow(0.25) or narrow(0.75) or narrow())
    then
        return "threshold"
    end
    if outdoors then
        local function face(sign)
            local reach = 16 * h / span
            local a = shifted(p, 3 * x * sign, 3 * y * sign)
            return wall(system, pawn, a, shifted(a, reach * dx, reach * dy), r / 4)
        end
        local center, left, right = face(0), face(-1), face(1)
        if left and right and (not center or center > math.max(left, right) + r) then
            return "entrance"
        end
        if center or left or right then return "frontage" end
        for _, sign in ipairs(sides) do
            if wall(system, pawn, q, shifted(q, 5 * x * sign, 5 * y * sign), r / 4) then
                return "frontage"
            end
        end
    end
    return "open"
end

Access.explorationRange = 1200

-- Long probes can skip turns or cross floors
local function extend(entry, system, p, q, r, h, now, nav, leader, far)
    local dx, dy = far.X - p.X, far.Y - p.Y
    local span = math.sqrt(dx * dx + dy * dy)
    if span <= r or math.abs(q.Z - p.Z) > r / 2 then return end
    for _, sign in ipairs(sides) do
        local offset = sign * 3 * r / span
        local a, b = shifted(p, -dy * offset, dx * offset), shifted(far, -dy * offset, dx * offset)
        if trace(system, entry.pawn, a, b, r) ~= false then return end
    end
    local finish = Access.approach(entry, far, now, system, false, nav)
    if finish and math.abs(finish.Z + h - p.Z) <= r / 2 then
        local target = { X = finish.X, Y = finish.Y, Z = finish.Z + h }
        if Access.distance(target, leader) <= Access.explorationRange then
            q.X, q.Y, q.Z = target.X, target.Y, target.Z
        end
    end
    return true
end

function Access.survey(entry, now, system, heading, seen, doors, player, policy)
    local pawn = entry.pawn
    local r, h = Access.dimensions(pawn)
    if not r then return end
    local p = pawn:K2_GetActorLocation()
    local request =
        string.format("survey %s %d %.17g %.17g %.17g %.17g", now, entry.npc.id, p.X, p.Y, p.Z, r)
    local found, group = pcall(roomGroup, pawn)
    if not found then group = nil end
    local leader = player and player:K2_GetActorLocation()
    request = request .. " " .. (heading or -1) .. " " .. (group or 0)
    if leader then
        request = request
            .. string.format(
                " %.17g %.17g %.17g %d",
                leader.X,
                leader.Y,
                leader.Z,
                Access.explorationRange
            )
    end
    local roof, measured, nav, extended
    for _ = 1, 2 do
        local plan = HFWork(request)
        if plan == "" then return nil, nil, nil, nil, measured end
        local action, site, d, x, y, z, extra =
            plan:match("^(%a+) (%d+) (%d+) (%S+) (%S+) (%S+)%s*(.*)$")
        local q = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
        local leg = entry.npc.id .. " " .. site .. " " .. d
        if action == "go" or action == "via" then
            local shift = tonumber(extra)
            if shift then
                local dx, dy = q.X - p.X, q.Y - p.Y
                local scale = shift / math.sqrt(dx * dx + dy * dy)
                local start, finish = crossing(p, q, -dy * scale, dx * scale)
                start.next, finish.next, q = finish, q, start
            end
            return q, leg, action == "via", d, measured
        end
        local anchor
        local fx, fy = extra:match("^extend (%S+) (%S+)$")
        if extra ~= "" and not fx then
            local ax, ay, az = extra:match("^(%S+) (%S+) (%S+)$")
            anchor = { X = tonumber(ax), Y = tonumber(ay), Z = tonumber(az) }
        end
        if action == "check" then
            local contact, hit = trace(system, pawn, anchor, q, r)
            local available = false
            local checkPath = contact == false
            if contact then
                local ok, reason, _, door = pcall(obstruction, hit, seen)
                if ok and reason == "door" and door then
                    local locked = door.actor:IsLocked()
                    available = door.actor:IsClosed() == true
                        and (locked == false or locked == true and (policy == 1 or policy == 2))
                else
                    checkPath = fixed(hit)
                end
            end
            if checkPath then
                local floor = { X = q.X, Y = q.Y, Z = q.Z - h }
                available = type(Access.path(entry, floor, nil, nil, nav, p, false, h)) == "number"
            end
            HFWork("access " .. now .. " " .. leg .. " " .. (available and 1 or 0))
            return nil, "sampling", nil, nil, measured
        end
        if not roof then
            -- Atrium roofs need longer traces
            local top = { X = p.X, Y = p.Y, Z = p.Z + 128 * h }
            local contact, hit = trace(system, pawn, p, top, r / 4)
            roof = contact == false and 0 or 2
            if contact and fixed(hit) and hit.ImpactNormal and hit.ImpactNormal.Z < 0 then
                roof = 1
            end
        end
        nav = nav or StaticFindObject(navigationSystem)
        local result, id, door, shift =
            probe(entry, system, p, q, r, h, now, seen, anchor, roof == 0, doors, nav)
        -- Both survey attempts share one extra path query for a longer route
        if fx and not extended and (result == "open" or result == "frontage") then
            local far = { X = tonumber(fx), Y = tonumber(fy), Z = q.Z }
            extended = extend(entry, system, p, q, r, h, now, nav, leader, far)
        end
        local status = result .. " " .. roof .. (id and " " .. id or "")
        local reply = HFWork(
            string.format(
                "observe %s %s %s %.17g %.17g %.17g %.17g",
                now,
                leg,
                status,
                q.X,
                q.Y,
                q.Z,
                r
            ) .. (shift and " " .. shift or "")
        )
        if reply == "" then return end
        if door then return q, leg, false, d, measured, door end
        if HFHealth and reply == "passable" then entry.npc.passable = true end --@debug
        measured = measured or reply == "measured" or reply == "passable"
    end
    return nil, "sampling", nil, nil, measured
end

--@reference
function Access:forget(key)
    self.nodes[key] = nil
    self.size = self.size - 1
    for _, node in pairs(self.nodes) do
        node.edges[key] = nil
    end
end

function Access:visit(id, point, now, waiting)
    local prev = self.tracks[id]
    if not point then
        self.tracks[id] = nil
        return
    end
    local key = point.cell
    if not self.nodes[key] then
        if self.size >= 128 then
            local oldest
            for k, n in pairs(self.nodes) do
                if
                    not oldest
                    or n.time < self.nodes[oldest].time
                    or n.time == self.nodes[oldest].time and k < oldest
                then
                    oldest = k
                end
            end
            self:forget(oldest)
        end
        self.nodes[key] = { edges = {}, avoid = {} }
        self.size = self.size + 1
    end
    local here = self.nodes[key]
    here.time = now
    if waiting then here.review = now + 4 end
    if
        prev
        and prev.cell ~= key
        and now > prev.at
        and now - prev.at <= 2
        and math.abs(prev.z - point.z) < 90
        and (prev.x - point.x) ^ 2 + (prev.y - point.y) ^ 2 + (prev.z - point.z) ^ 2 <= 350 ^ 2
    then
        local node = self.nodes[prev.cell]
        if node then
            node.edges[key], node.avoid[key], node.review = now, nil, nil
        end
    end
    point.at = now
    self.tracks[id] = point
end

function Access:prune(now)
    for id, p in pairs(self.tracks) do
        if now - p.at > 4 then self.tracks[id] = nil end
    end
    for key, n in pairs(self.nodes) do
        if now - n.time > 120 then
            self:forget(key)
        else
            for goal, untilTime in pairs(n.avoid) do
                if untilTime <= now then n.avoid[goal] = nil end
            end
        end
    end
end

local function blocked(node, goal, now)
    return (node.review or 0) > now or (node.avoid[goal] or 0) > now
end

function Access:estimate(from, goal, now)
    local origin = self.nodes[from]
    if not origin or not goal then return 0 end
    if blocked(origin, goal, now) then return -70 end
    if from == goal or origin.destination == goal and now - origin.served < 50 then return 30 end
    if not self.nodes[goal] then return 0 end
    local queue, depth = { from }, { [from] = 0 }
    local delayed = false
    for i = 1, 24 do
        local key = queue[i]
        if not key then break end
        if key == goal then return 30 - depth[key] * 4 end
        local node = self.nodes[key]
        if node and depth[key] < 5 then
            local keys = {}
            for k in pairs(node.edges) do
                keys[#keys + 1] = k
            end
            table.sort(keys)
            for _, k in ipairs(keys) do
                if blocked(node, k, now) then
                    if k == goal then delayed = true end
                elseif now - node.edges[k] < 50 and not depth[k] and #queue < 24 then
                    depth[k] = depth[key] + 1
                    queue[#queue + 1] = k
                end
            end
        end
    end
    return delayed and -70 or 0
end

function Access.crossing(origin, goal, player)
    if
        not origin
        or not goal
        or not player
        or math.abs(origin.z - player.z) > 90
        or math.abs(goal.z - player.z) > 90
    then
        return 0
    end
    local x, y = goal.x - origin.x, goal.y - origin.y
    local length = x * x + y * y
    if length < 1 then return 0 end
    local dx, dy = player.x - origin.x, player.y - origin.y
    local t = (dx * x + dy * y) / length
    if t <= 0 or t >= 1 then return 0 end
    return math.max(0, 115 - math.sqrt((dx - x * t) ^ 2 + (dy - y * t) ^ 2))
end

function Access:served(from, goal, now)
    local node = self.nodes[from]
    if node and from ~= goal then
        node.destination, node.served, node.avoid[goal] = goal, now, nil
    end
end

function Access:block(from, goal, now)
    local node = self.nodes[from]
    if not node or from == goal then return end
    local count = 0
    for _ in pairs(node.avoid) do
        count = count + 1
    end
    if count < 16 or node.avoid[goal] then node.avoid[goal] = now + 20 end
end
--@end

function Access:obstruction(task, from, now)
    task.failures = task.failures + 1
    task.approach = from
    if from and task.cell then self:block(from, task.cell, now) end
end

Access.progressDistance = 18

function Access.progress(task, officer, now, range)
    local activity = officer.activity
    local paused = activity:IsActivityPaused()
    if paused or officer.work == "waiting" then
        task.sample = nil
        return "waiting"
    end
    local phase = activity:GetActiveStateID()
    local progress = activity:GetProgressState()
    if paused ~= false or phase == nil or progress == nil then
        task.sample = nil
        return "unobserved"
    end
    local prior, point = task.sample, officer.point
    if
        not prior
        or now - prior.at > 1.5
        or phase ~= prior.phase
        or progress ~= prior.progress
        or (range and prior.range and range < prior.range - Access.progressDistance)
    then
        task.sample = {
            activity = activity,
            at = now,
            since = now,
            point = point,
            phase = phase,
            progress = progress,
            range = range,
        }
        return prior and now - prior.at <= 1.5 and "advancing" or "observing"
    end
    prior.at = now
    if
        officer.work ~= "stalled"
        or not point
        or not range
        or not prior.point
        or not prior.range
    then
        prior.blocked = nil
        if officer.work == "working" and activity:IsProgressActivity() == true then
            return "engaged"
        end
        return "observing"
    end
    prior.blocked = prior.blocked or now
    if now - prior.blocked >= 9 and now - prior.since >= 12 then return "obstructed" end
    return "blocked"
end

return Access
