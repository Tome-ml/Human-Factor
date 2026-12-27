#include "navigation.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <istream>
#include <utility>

namespace hf {
void Navigation::remove(decltype(nodes)::iterator old) {
    for (auto &[_, node] : nodes)
        node.paths.erase(old->first);
    nodes.erase(old);
}

int Navigation::estimate(const std::string &start, const std::string &goal, double now) const {
    auto it = nodes.find(start);
    if (it == nodes.end())
        return 0;
    const auto &origin = it->second;
    if (origin.blocked(goal, now))
        return -70;
    if (start == goal || (origin.destination == goal && now - origin.served < 50))
        return 30;
    if (!nodes.contains(goal))
        return 0;
    struct Step {
        const std::string *cell;
        int depth;
    };
    std::array<Step, 24> queue;
    queue[0] = {&start, 0};
    size_t count = 1;
    bool delayed = false;
    for (size_t i = 0; i < count; ++i) {
        auto [key, depth] = queue[i];
        if (depth >= 5)
            continue;
        const auto &node = i == 0 ? origin : nodes.at(*key);
        for (const auto &[cell, edge] : node.paths) {
            if (node.blocked(cell, now)) {
                if (cell == goal)
                    delayed = true;
                continue;
            }
            if (now - edge >= 50 || count == queue.size())
                continue;
            if (cell == goal)
                return 30 - (depth + 1) * 4;
            auto seen = [&](const Step &step) { return *step.cell == cell; };
            if (std::none_of(queue.begin(), queue.begin() + count, seen))
                queue[count++] = {&cell, depth + 1};
        }
    }
    return delayed ? -70 : 0;
}

const RoutePosition *Navigation::current(int officer, double now) const {
    auto it = tracks.find(officer);
    return it != tracks.end() && it->second.at == now ? &it->second : nullptr;
}

bool Navigation::moved(int obstruction, double observed) const {
    auto it = relocated.find(obstruction);
    return it != relocated.end() && it->second > observed;
}

std::string Navigation::update(const std::string &op, double now, std::istream &in) {
    if (op == "prune" || (op == "visit" && now >= cleanup)) {
        cleanup = now + 4;
        std::erase_if(tracks, [&](auto &p) { return now - p.second.at > 4; });
        for (auto it = nodes.begin(); it != nodes.end();) {
            auto old = it++;
            if (now - old->second.seen > 120)
                remove(old);
            else
                std::erase_if(old->second.avoid, [now](const auto &e) { return e.second <= now; });
        }
    }
    if (op == "visit") {
        int id, waiting;
        RoutePosition p{};
        if (!(in >> id >> p.cell >> p.x >> p.y >> p.z >> waiting) || id <= 0)
            return {};
        if (p.cell == "-") {
            tracks.erase(id);
            return {};
        }
        if (!std::isfinite(p.x) || !std::isfinite(p.y) || !std::isfinite(p.z))
            return {};
        auto node = nodes.find(p.cell);
        if (node == nodes.end() && nodes.size() >= 128) {
            auto oldest = std::min_element(nodes.begin(), nodes.end(), [](auto &a, auto &b) {
                return a.second.seen < b.second.seen;
            });
            remove(oldest);
        }
        auto &here = node == nodes.end() ? nodes[p.cell] : node->second;
        here.seen = now;
        if (waiting)
            here.review = now + 4;
        auto [it, inserted] = tracks.try_emplace(id);
        auto &old = it->second;
        if (!inserted && old.cell != p.cell) {
            relocated[id] = now;
            double x = p.x - old.x, y = p.y - old.y, z = p.z - old.z;
            if (now > old.at && now - old.at <= 2 && std::abs(z) < 90 &&
                x * x + y * y + z * z <= 350 * 350) {
                auto from = nodes.find(old.cell);
                if (from != nodes.end())
                    from->second.connect(p.cell, now);
            }
        }
        p.at = now;
        old = std::move(p);
    } else if (op == "passage") {
        std::string from, to;
        if (!(in >> from >> to) || from == to)
            return {};
        auto a = nodes.find(from), b = nodes.find(to);
        if (a != nodes.end() && b != nodes.end() && now - a->second.seen <= 3 &&
            b->second.seen == now)
            a->second.connect(to, now);
    } else if (op == "avoid") {
        std::string goal, cell;
        if (!(in >> goal))
            return {};
        while (in >> cell) {
            auto node = nodes.find(cell);
            if (node != nodes.end() && node->second.blocked(goal, now))
                return "yes";
        }
    } else if (op == "route" || op == "block" || op == "served") {
        std::string from, to;
        if (!(in >> from >> to))
            return {};
        if (op == "route")
            return std::to_string(estimate(from, to, now));
        if (auto it = nodes.find(from); it != nodes.end() && from != to) {
            auto &node = it->second;
            if (op == "served") {
                // Officers can finish tasks from adjacent cells
                node.destination = to;
                node.served = now;
                node.avoid.erase(to);
                return {};
            }
            if (node.avoid.size() < 16 || node.avoid.contains(to))
                node.avoid[to] = now + 20;
        }
    }
    return {};
}
} // namespace hf
