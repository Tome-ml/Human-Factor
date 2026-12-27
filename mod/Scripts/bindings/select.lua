local Tasks = ... --@reference
local Access = require("swat/access") --@reference

function Tasks:choose(options, preference, explicit, now, checkedOnly)
    if #options == 0 then return end
    local records = {
        "choose "
            .. now
            .. " "
            .. (preference or "-")
            .. " "
            .. (explicit or "-")
            .. " "
            .. Access.routePoint(options[1].player),
    }
    for index, pair in ipairs(options) do
        local t, o = pair.task, pair.officer
        if (not checkedOnly or pair.pathLength) and Tasks.ready(t, o, now) then
            local nearby = 0
            if o.point then
                for _, other in pairs(pair.team) do
                    if o ~= other and other.point and other.point.cell == t.cell then
                        nearby = nearby + 1
                    end
                end
            end
            records[#records + 1] = string.format(
                "%d %s %d %d %.17g %.17g %d %.17g %d %d %d %d %s %s %s",
                index,
                t.kind,
                t.id,
                o.id,
                pair.cost,
                t.created,
                t.dependency and 1 or 0,
                o.duty.load,
                o.scores and o.scores[t.kind] or 0,
                o.duty.experience[t.kind] or 0,
                t.lastOwner or 0,
                nearby,
                t.cell or "-",
                t.failures > 0 and t.approach or "-",
                Access.routePoint(pair.point)
            )
        end
    end
    if #records == 1 then return end
    local id, both, learned = HFWork(table.concat(records, " ")):match("^(%d+) (%d) (%d)$")
    if id then return options[tonumber(id)], both == "1", learned == "1" end
end

return Tasks
