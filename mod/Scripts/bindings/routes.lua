local Access = ... --@reference
function Access.new()
    return setmetatable({}, Access)
end

function Access:visit(id, point, now, waiting)
    local cell = point
            and string.format("%s %.17g %.17g %.17g", point.cell, point.x, point.y, point.z)
        or "- 0 0 0"
    HFWork("visit " .. now .. " " .. id .. " " .. cell .. " " .. (waiting and 1 or 0))
end

function Access:prune(now)
    HFWork("prune " .. now)
end

function Access:block(from, goal, now)
    HFWork("block " .. now .. " " .. from .. " " .. goal)
end

function Access:served(from, goal, now)
    HFWork("served " .. now .. " " .. from .. " " .. goal)
end
