#include "exploration.hpp"
#include "navigation.hpp"
#include <algorithm>
#include <cmath>
#include <sstream>
#include <utility>

namespace hf {
int Exploration::locate(double x, double y, double z, double radius) {
    int nearest = -1;
    double best = 3 * radius * radius;
    for (int i = 0; i < static_cast<int>(sites.size()); ++i) {
        const auto &s = sites[i];
        double dx = s.x - x, dy = s.y - y, dz = s.z - z;
        if (std::abs(dz) > radius)
            continue;
        double horizontal = dx * dx + dy * dy;
        double distance = horizontal + dz * dz;
        if (horizontal <= radius * radius && distance < best) {
            nearest = i;
            best = distance;
            if (!best)
                break;
        }
    }
    // Recentering can push sites through walls
    if (nearest >= 0)
        return nearest;
    if (sites.size() >= 16384) {
#ifdef HF_DEVELOPMENT
        if (!capacity)
            invalidate_regions();
        capacity = true;
#endif
        return blocked;
    }
    sites.emplace_back(x, y, z);
    invalidate_regions();
    return static_cast<int>(sites.size()) - 1;
}

#ifdef HF_DEVELOPMENT
void Exploration::regions() {
    areas.resize(sites.size());
    for (auto &s : sites) {
        s.region = -1;
        bool up = false, down = false;
        for (const auto &e : s.edges) {
            if (!e.slope || e.conflict || !sites[e.to].visited)
                continue;
            up |= sites[e.to].z > s.z;
            down |= sites[e.to].z < s.z;
        }
        s.connector = up && down;
    }
    std::vector<int> queue;
    std::vector<std::pair<int, int>> passages;
    for (int i = 0; i < static_cast<int>(sites.size()); ++i) {
        if (!sites[i].visited || sites[i].region >= 0)
            continue;
        sites[i].region = i;
        auto &area = areas[i];
        area.building = i;
        queue.assign(1, i);
        for (size_t j = 0; j < queue.size(); ++j) {
            auto &s = sites[queue[j]];
            ++area.samples;
            area.roof = s.roof;
            area.connector = s.connector;
            area.arrived |= s.arrived;
            area.volume |= s.volume != 0;
            for (int d = 0; d < static_cast<int>(s.edges.size()); ++d) {
                const auto &e = s.edges[d];
                if (e.to == wall) {
                    if (d < 8 && !e.jamb)
                        ++area.faces;
                    if (d < 4)
                        area.perimeter |= 1 << d;
                    continue;
                }
                if (e.to < 0 || !sites[e.to].visited) {
                    ++area.gaps;
                    continue;
                }
                auto &other = sites[e.to];
                auto back = std::ranges::find(other.edges, queue[j], &Edge::to);
                if (back == other.edges.end() || e.conflict || back->conflict) {
                    ++area.gaps;
                } else if (s.boundary(other) || s.connector != other.connector ||
                           (e.threshold && !(s.connector && e.slope && !e.door))) {
                    if (queue[j] < e.to)
                        passages.emplace_back(queue[j], e.to);
                    if (other.roof == 0 && d < 4)
                        area.sky_sides |= 1 << d;
                    area.landing |= e.slope && other.connector;
                    if (!area.exits)
                        area.first_exit = e.to;
                    area.through |= area.first_exit != e.to;
                    ++area.exits;
                    if (d < 4)
                        area.perimeter |= 1 << d;
                } else if (other.region < 0) {
                    other.region = i;
                    queue.push_back(e.to);
                }
            }
        }
    }

    auto root = [&](int i) {
        while (areas[i].building != i) {
            areas[i].building = areas[areas[i].building].building;
            i = areas[i].building;
        }
        return i;
    };
    for (auto [from, to] : passages) {
        auto i = sites[from].region, j = sites[to].region;
        if (!areas[i].indoor())
            std::swap(i, j);
        if (!areas[i].indoor())
            continue;
        // A shared courtyard does not join buildings
        if (areas[j].indoor()) {
            auto a = root(i), b = root(j);
            areas[std::max(a, b)].building = std::min(a, b);
        } else {
            areas[i].transition = true;
            areas[i].pending |= !areas[j].exterior();
        }
    }
    for (const auto &area : areas) {
        if (area.indoor() && (area.pending || !area.explored()))
            areas[root(area.building)].pending = true;
    }
    buildings = surveyed = 0;
    for (int i = 0; i < static_cast<int>(areas.size()); ++i) {
        if (!areas[i].indoor() || areas[i].building != i)
            continue;
        ++buildings;
        surveyed += !capacity && !areas[i].pending;
    }
}

std::string Exploration::coverage(double now, const Navigation &routes) {
    if (areas.empty())
        regions();
    int conflicts = 0, ready = 0, connectors = 0, exterior = 0, uncertain = 0, slopes = 0,
        transitions = 0;
    int total = 0, full = 0, gaps = 0, outside = 0, links = 0, visited = 0, closed = 0, pending = 0,
        measured = 0;
    for (const auto &a : areas) {
        if (!a.samples)
            continue;
        ++total;
        full += a.explored();
        visited += a.samples;
        links += a.exits;
        gaps += a.gaps;
        outside += a.roof == 0;
        exterior += a.exterior();
        uncertain += a.roof != 1 && !a.exterior();
        connectors += a.connector || (a.samples == 1 && (a.through || a.landing));
        transitions += a.transition || a.canopy();
    }
    std::vector<bool> counted(sites.size());
    for (auto &s : sites) {
        if (!s.visited)
            continue;
        for (size_t d = 0; d < s.edges.size(); ++d) {
            auto &e = s.edges[d];
            closed += e.to == blocked;
            slopes += e.slope;
            conflicts += e.conflict;
            ready += due(e, now, routes);
            measured += d < 8 && (e.to == wall || e.to >= 0);
            if (e.to >= 0 && !sites[e.to].visited && !counted[e.to]) {
                counted[e.to] = true;
                ++pending;
            }
        }
    }
    std::ostringstream out;
    out << total << ' ' << total - full << ' ' << full << ' ' << gaps << ' ' << visited << ' '
        << pending << ' ' << closed << ' ' << links << ' ' << outside << ' ' << measured << ' '
        << connectors << ' ' << slopes << ' ' << exterior << ' ' << uncertain << ' ' << transitions
        << ' ' << buildings << ' ' << surveyed << ' ' << conflicts << ' ' << disagreements << ' '
        << reconciled << ' ' << reopened << ' ' << ready << ' ' << capacity << ' '
        << (buildings && buildings == surveyed);
    return std::move(out).str();
}
#endif

bool Exploration::due(const Edge &e, double now, const Navigation &routes) {
    return (e.to == blocked || e.conflict) &&
           (e.retry <= now || (e.obstruction && routes.moved(e.obstruction, e.observed)));
}

bool Exploration::Reach::contains(double px, double py, double pz) const {
    if (!radius)
        return true;
    double dx = x - px, dy = y - py, dz = z - pz;
    return dx * dx + dy * dy + dz * dz <= radius * radius;
}

std::string Exploration::survey(const std::string &op, double now, std::istream &in,
                                const Navigation &routes) {
#ifdef HF_DEVELOPMENT
    if (op == "coverage")
        return coverage(now, routes);
#endif
    auto valid = [&](int i) { return i >= 0 && i < static_cast<int>(sites.size()); };
    auto point = [](std::istream &input, double &x, double &y, double &z, double &r) {
        return (input >> x >> y >> z >> r) && std::isfinite(x) && std::isfinite(y) &&
               std::isfinite(z) && std::isfinite(r) && r > 0 && r < 650;
    };
    double x, y, z, r;
    if (op == "door") {
        // An open door still needs a clearance check
        if (!point(in, x, y, z, r))
            return {};
        for (auto &s : sites) {
            if (!s.visited || std::abs(s.z - z) > 4 * r || std::hypot(s.x - x, s.y - y) > 6 * r)
                continue;
            for (auto &e : s.edges) {
                if (e.to == blocked || e.door || e.jamb || (e.threshold && !e.slope) ||
                    e.conflict) {
                    e.defer(e.to >= 0 ? e.to : e.sample, now + 4);
                    invalidate_regions();
                }
            }
        }
        return {};
    }
    int officer;
    if (!(in >> officer) || officer <= 0)
        return {};
    auto owned = [&](int i, int d) {
        return valid(i) && d >= 0 && d < static_cast<int>(sites[i].edges.size()) &&
               sites[i].officer == officer;
    };
    int i, d;
    if (op == "vacate") {
        if (in >> i >> d && owned(i, d)) {
            auto &e = sites[i].edges[d];
            if (e.to >= 0 && !e.conflict && sites[e.to].officer == officer) {
                e.failures = 0;
                if (!sites[e.to].arrived) {
                    sites[e.to].arrived = true;
                    invalidate_regions();
                }
            }
        }
        for (auto &s : sites)
            if (s.officer == officer)
                s.officer = 0;
        return {};
    }
    if (op != "survey" && (!(in >> i >> d) || !owned(i, d)))
        return {};
    if (op == "access" || op == "recheck") {
        auto &edge = sites[i].edges[d];
        if (edge.to != blocked)
            return {};
        if (op == "recheck") {
            if (edge.door)
                edge.retry = now;
            return {};
        }
        int available;
        if (!(in >> available))
            return {};
        edge.retry = available ? now : now + 60;
        if (available)
            edge.failures = 0;
        sites[i].officer = 0;
        return "ok";
    }
    if (op == "observe" || op == "obstruct") {
        auto old = sites[i].edges[d];
        Edge edge;
        std::string result;
        int roof;
        if (op == "observe") {
            if (!(in >> result >> roof) || roof < 0 || roof > 2)
                return {};
            if (result == "open" || result == "threshold" || result == "frontage" ||
                result == "entrance" || result == "passage") {
                edge.frontage = result == "frontage";
                edge.entrance = result == "entrance";
                if (!point(in, x, y, z, r))
                    return {};
                if (result == "passage" && (!(in >> edge.shift) || !std::isfinite(edge.shift) ||
                                            std::abs(edge.shift) > 2 * r))
                    return {};
                edge.to = locate(x, y, z, r);
                if (edge.to == i || (old.sample >= 0 && edge.to != old.sample))
                    edge.to = blocked;
                if (edge.to >= 0)
                    edge.failures = old.failures;
                const double rise = edge.to >= 0 ? std::abs(sites[i].z - sites[edge.to].z) : 0;
                edge.slope = rise > r / 2;
                edge.door = old.door || result == "passage";
                edge.threshold = edge.door || result == "threshold" || rise > r;
            } else if (result == "wall" || result == "jamb") {
                // Offset probes can hit walls beside clear paths
                if (!old.offset())
                    edge.to = wall;
                edge.door = old.door;
                edge.jamb = result == "jamb";
            } else if (result == "busy") {
                if (!(in >> edge.obstruction) || edge.obstruction <= 0)
                    return {};
            } else if (result == "inaccessible")
                edge.inaccessible = true;
            else if (result != "blocked" && result != "door")
                return {};
            if (sites[i].roof != roof) {
                sites[i].roof = roof;
                invalidate_regions();
            }
            sites[i].overhead = now + 20;
        }
        if (edge.to >= 0 && old.offset()) {
            auto &edges = sites[i].edges;
            edges[d].failures++;
            edges[d].retry = now + 20;
            if (std::ranges::find(edges, edge.to, &Edge::to) != edges.end())
                return "ok";
            d = static_cast<int>(edges.size());
            edges.emplace_back();
            old = Edge{};
            old.sample = edge.to;
        }
        if (edge.to == unknown || edge.to == blocked) {
            edge.to = blocked;
            edge.door = result == "door" || old.door;
            edge.observed = now;
            edge.failures = std::min(old.failures + 1, 5);
            const int delay = edge.obstruction ? 4 : result == "door" ? 10 : 20;
            edge.retry = now + delay * (1 << (edge.failures - 1));
        }
        edge.sample = old.sample;
        const int previous = old.to >= 0 ? old.to : old.sample;
        if (previous >= 0 && previous != edge.to) {
            auto &target = sites[previous];
            if (target.officer == officer)
                target.officer = 0;
            for (auto &back : target.edges)
                if (back.to == i) {
                    back.defer(i, now + 20);
                    invalidate_regions();
                }
        }
        if (edge.to >= 0) {
            auto &target = sites[edge.to];
            auto &source = sites[i];
            if (!target.visited && (source.roof == 0 || source.roof == 2)) {
                int steps = std::max(0, source.approach) + 1;
                if (target.approach < 0 || steps < target.approach)
                    target.approach = steps;
            }
            // A bearing alone cannot identify the return path
            constexpr int reverse[] = {2, 3, 0, 1, 6, 7, 4, 5};
            auto back_to_source = std::ranges::find_if(
                target.edges, [i](auto &e) { return e.to == i || e.sample == i; });
            if (back_to_source == target.edges.end()) {
                if (d < 8 && target.edges[reverse[d]].to < 0 && target.edges[reverse[d]].sample < 0)
                    back_to_source = target.edges.begin() + reverse[d];
                else {
                    target.edges.emplace_back();
                    back_to_source = target.edges.end() - 1;
                }
                back_to_source->sample = i;
            }
            if (back_to_source->to == wall) {
                back_to_source->to = blocked;
                back_to_source->retry = now + 4;
                invalidate_regions();
            }
            for (auto &back : target.edges) {
                if (back.to != i)
                    continue;
                if (back.door || edge.door) {
                    // Open doors still mark room boundaries
                    back.door = edge.door = back.threshold = edge.threshold = true;
                }
                if (edge.threshold != back.threshold) {
                    edge.conflict = back.conflict = true;
                    edge.failures = std::min(5, (old.conflict ? old.failures : 0) + 1);
                    edge.retry = now + (4 << edge.failures);
                    if (!back.retry)
                        back.retry = now + 4;
#ifdef HF_DEVELOPMENT
                    if (!old.conflict)
                        ++disagreements;
#endif
                } else if (back.conflict) {
                    back.conflict = false;
                    back.retry = 0;
                    back.failures = 0;
#ifdef HF_DEVELOPMENT
                    invalidate_regions();
                    ++reconciled;
#endif
                }
            }
            if (old.to != edge.to && target.visited)
                for (auto &e : target.edges)
                    if (e.to == blocked)
                        e.retry = std::min(e.retry, now + 4);
        }
#ifdef HF_DEVELOPMENT
        if (old.to == blocked && edge.to >= 0)
            ++reopened;
        if (old.to != edge.to || old.jamb != edge.jamb || old.slope != edge.slope ||
            old.threshold != edge.threshold || old.conflict != edge.conflict ||
            old.door != edge.door)
            invalidate_regions();
#endif
        sites[i].edges[d] = edge;
        if (old.door && old.to == blocked && edge.to >= 0)
            return "passable";
        return edge.to != blocked && (old.to == unknown || old.to == blocked) ? "measured" : "ok";
    }
    if (op != "survey" || !point(in, x, y, z, r))
        return {};
    int heading = -1, volume = 0;
    if (!(in >> std::ws).eof() && (!(in >> heading) || heading < -1))
        return {};
    if (!(in >> std::ws).eof() && (!(in >> volume) || volume < 0))
        return {};
    Reach reach;
    if (!(in >> std::ws).eof() &&
        (!(in >> reach.x >> reach.y >> reach.z >> reach.radius) || !std::isfinite(reach.x) ||
         !std::isfinite(reach.y) || !std::isfinite(reach.z) || !std::isfinite(reach.radius) ||
         reach.radius <= 0))
        return {};
    int start = locate(x, y, z, r);
    if (start < 0)
        return {};
    if (volume && volume != sites[start].volume) {
        sites[start].volume = volume;
        invalidate_regions();
    }
    return plan(start, officer, now, r, heading < 8 ? heading : -1, reach, routes);
}

std::string Exploration::plan(int start, int officer, double now, double r, int heading,
                              const Reach &reach, const Navigation &routes) {
    auto available = [&](const Site &s) {
        return (!s.officer || s.officer == officer || s.until <= now) &&
               reach.contains(s.x, s.y, s.z);
    };
    auto reserve = [&](Site &s) {
        s.officer = officer;
        s.until = now + 16; // The approach timeout is 15 seconds
    };
    auto &here = sites[start];
    if (here.officer && here.officer != officer && here.until > now)
        return {};
    if (!here.visited) {
        here.visited = true;
        invalidate_regions();
    }
    reserve(here);
    auto request = [&](int d, bool probe, int check = -1) {
        constexpr int dx[] = {1, 0, -1, 0, 1, -1, -1, 1}, dy[] = {0, 1, 0, -1, 1, 1, -1, -1};
        std::ostringstream out;
        out.precision(17);
        const auto &origin = check < 0 ? here : sites[check];
        const auto &edge = origin.edges[d];
        if (probe) {
            out << (check < 0 ? "probe " : "check ") << (check < 0 ? start : check) << ' ' << d
                << ' ';
            if (edge.conflict || edge.sample >= 0) {
                const auto &other = sites[edge.conflict ? edge.to : edge.sample];
                out << other.x << ' ' << other.y << ' ' << other.z;
            } else {
                // Side probes can reveal landings around corners
                int shift = edge.offset();
                out << origin.x + (4 * dx[d] - shift * dy[d]) * r << ' '
                    << origin.y + (4 * dy[d] + shift * dx[d]) * r << ' ' << origin.z;
            }
            if (check >= 0 || edge.conflict || edge.sample >= 0)
                out << ' ' << origin.x << ' ' << origin.y << ' ' << origin.z;
            else if (reach.radius && edge.to == unknown) {
                // Aim for four metres without shifting the grid on the return trip
                const double step = 4 * r * (d < 4 ? 1 : std::sqrt(2.));
                int cells = static_cast<int>(std::min(6., std::round(400 / step)));
                for (; cells >= 2; --cells) {
                    const double x = origin.x + cells * 4 * r * dx[d];
                    const double y = origin.y + cells * 4 * r * dy[d];
                    if (reach.contains(x, y, origin.z)) {
                        out << " extend " << x << ' ' << y;
                        break;
                    }
                }
            }
        } else {
            auto &target = sites[edge.to];
            reserve(target);
            out << (target.visited ? "via " : "go ") << start << ' ' << d << ' ' << target.x << ' '
                << target.y << ' ' << target.z;
            if (edge.shift)
                out << ' ' << edge.shift;
        }
        return std::move(out).str();
    };
    for (int d = 0; d < static_cast<int>(here.edges.size()); ++d)
        if (due(here.edges[d], now, routes))
            return request(d, true);

    for (int d = 0; d < 8; ++d) {
        const auto &e = here.edges[d];
        if (e.door && e.to >= 0 && !sites[e.to].visited && available(sites[e.to]))
            return request(d, false);
    }

    if (heading >= 0) {
        auto &ahead = here.edges[heading];
        if (ahead.to == unknown)
            return request(heading, true);
        if ((here.roof == 1 || here.volume || reach.radius) && ahead.to >= 0 && !ahead.threshold &&
            !ahead.conflict && !sites[ahead.to].visited && available(sites[ahead.to]))
            return request(heading, false);
    }
    for (int d = 0; d < static_cast<int>(here.edges.size()); ++d)
        if (here.edges[d].to == unknown)
            return request(d, true);
    if (here.roof == 2 && here.overhead <= now)
        return request(0, true);

    frontier.clear();
    frontier.push_back({start, -1});
    seen.assign(sites.size(), false);
    seen[start] = true;
    int retry = -1, revisit = -1, return_leg = -1, check = -1;
    double oldest = 0;
    for (size_t i = 0; i < frontier.size(); ++i) {
        auto [at, first] = frontier[i];
        auto &s = sites[at];
        // Starting in an alcove leaves no entry record
        if (first >= 0 && return_leg < 0 && !s.arrived && !s.volume && s.roof == 1 &&
            std::ranges::count(s.edges, wall, &Edge::to) == 7) {
            for (const auto &e : s.edges)
                if (e.to >= 0 && e.threshold && !e.slope && !e.conflict) {
                    return_leg = first;
                    break;
                }
        }
        const bool outside = s.roof != 1 && !s.volume;
        if (s.roof == 2 && s.overhead <= now && (retry < 0 || s.overhead < oldest)) {
            retry = first;
            revisit = at;
            check = -1;
            oldest = s.overhead;
        }
        auto route = [&](int leg) {
            reserve(s);
            return request(leg, false);
        };
        for (int pass = 0; pass < (outside ? 3 : 2); ++pass) {
            for (int d = 0; d < static_cast<int>(s.edges.size()); ++d) {
                auto &e = s.edges[d];
                if (!pass && e.to == unknown)
                    return route(first);
                if (!pass && due(e, now, routes) && (retry < 0 || e.retry < oldest)) {
                    retry = first;
                    revisit = at;
                    check = e.to == blocked && e.failures >= (e.inaccessible || e.door ? 3 : 4)
                                ? d
                                : -1;
                    oldest = e.retry;
                }
                if (e.to < 0 || seen[e.to])
                    continue;
                auto &to = sites[e.to];
                bool exit = e.threshold || e.conflict || (to.visited && s.boundary(to));
                int rank = outside ? (e.entrance || exit ? 0 : e.frontage ? 1 : 2) : int(exit);
                if (rank != pass || !available(to))
                    continue;
                int leg = at == start ? d : first;
                if (!to.visited) {
                    if (outside && !reach.radius && s.approach >= (rank == 2 ? 1 : 16))
                        continue;
                    if (at == start)
                        return request(d, false);
                    reserve(to);
                    return route(leg);
                }
                seen[e.to] = true;
                frontier.push_back({e.to, leg});
            }
        }
    }
    if (return_leg >= 0)
        return request(return_leg, false);
    if (retry >= 0) {
        reserve(sites[revisit]);
        if (check >= 0)
            return request(check, true, revisit);
        return request(retry, false);
    }
    return {};
}
} // namespace hf
