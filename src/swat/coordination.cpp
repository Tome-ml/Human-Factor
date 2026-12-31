#include "coordination.hpp"
#include <algorithm>
#include <cmath>
#include <fstream>
#include <optional>
#include <spanstream>
#include <tuple>
#include <utility>

namespace hf {
void Coordination::load_mode(const std::filesystem::path &directory) {
    mode = "autonomous";
    config = "directory unavailable";
    if (directory.empty())
        return;
    std::error_code ec;
    std::filesystem::create_directories(directory, ec);
    auto path = directory / "autonomy.txt";
    if (!std::filesystem::exists(path, ec) && !ec) {
        if (std::filesystem::is_directory(directory, ec))
            config = "missing";
        return;
    }
    std::ifstream file(path, std::ios::binary);
    char settings[32];
    file.read(settings, sizeof settings);
    if (file.bad() || (!file && !file.eof())) {
        mode = "player-directed";
        config = "unreadable";
    } else if (!file.eof()) {
        mode = "player-directed";
        config = "invalid";
    } else {
        configure(std::string(settings, static_cast<size_t>(file.gcount())));
    }
}

bool Coordination::configure(std::string value) {
    if (value.starts_with("\xef\xbb\xbf"))
        value.erase(0, 3);
    value.erase(value.find_last_not_of(" \t\r\n") + 1);
    if (value == "player-directed" || value == "assisted" || value == "autonomous") {
        mode = std::move(value);
        config = "valid";
        return true;
    }
    mode = "player-directed";
    config = value.empty() ? "empty" : "invalid";
    return false;
}

std::string Coordination::evaluate(std::string_view request) {
    std::ispanstream in(request);
    std::string op;
    double now;
    if (!(in >> op >> now) || !std::isfinite(now) || now < 0)
        return {};
    if (op == "reset") {
        Coordination fresh;
        fresh.initiative = initiative;
        fresh.mode = std::move(mode);
        fresh.config = std::move(config);
        *this = std::move(fresh);
        return {};
    }
    if (op == "mode")
        return mode;
    if (op == "config")
        return config;
    if (op == "survey" || op == "observe" || op == "obstruct" || op == "vacate" ||
        op == "recheck" || op == "door" || op == "access"
#ifdef HF_DEVELOPMENT
        || op == "coverage"
#endif
    )
        return mode == "autonomous" ? exploration.survey(op, now, in, routes) : std::string{};
    if (op == "idle")
        return mode == "player-directed" ? std::string{} : idle(now, in);
    if (op == "choose")
        return choose(now, in);
    return routes.update(op, now, in);
}

std::string Coordination::idle(double now, std::istream &in) {
    int active;
    if (!(in >> active) || active < 0 || (active > 2 && active != 5))
        return {};
    double command = -100;
    if (!(in >> std::ws).eof() && (!(in >> command) || !std::isfinite(command)))
        return {};
    if (active != team || now < last || now - last > 1.5) {
        samples = 1;
        since = now;
    } else if (now > last && samples < 5) {
        ++samples;
    }
    last = now;
    team = active;
    if (!active || samples < std::max(2, 3 - initiative) || now - since < 1 - .25 * initiative ||
        now < next || now - command < 2)
        return {};
    next = now + 2 - .4 * initiative;
    samples = 0;
    since = now;
    return "start";
}

std::string Coordination::choose(double now, std::istream &in) const {
    auto point = [&](RoutePosition &p) {
        if (!(in >> p.cell))
            return false;
        if (p.cell == "-")
            return true;
        return (in >> p.x >> p.y >> p.z) && std::isfinite(p.x) && std::isfinite(p.y) &&
               std::isfinite(p.z);
    };
    RoutePosition player{};
    auto crossing = [&](const RoutePosition &origin, const RoutePosition &goal) {
        if (goal.cell == "-" || player.cell == "-" || std::abs(origin.z - player.z) > 90 ||
            std::abs(goal.z - player.z) > 90)
            return 0.;
        double x = goal.x - origin.x, y = goal.y - origin.y;
        double length = x * x + y * y;
        if (length < 1)
            return 0.;
        double dx = player.x - origin.x, dy = player.y - origin.y;
        double t = (dx * x + dy * y) / length;
        if (t <= 0 || t >= 1)
            return 0.;
        dx -= x * t;
        dy -= y * t;
        return std::max(0., 115 - std::sqrt(dx * dx + dy * dy));
    };
    std::string preference, explicit_group, kind;
    if (!(in >> preference >> explicit_group) || !point(player))
        return {};
    using Candidate = std::tuple<double, int, int, int>;
    std::optional<Candidate> evidence, people;
    double cost, created, load;
    int task, officer, dependency, id, specialty, experience, last_owner, nearby;
    std::string cell, failed_from;
    RoutePosition goal{};
    while (in >> std::ws && !in.eof()) {
        if (!(in >> id >> kind >> task >> officer >> cost >> created >> dependency >> load >>
              specialty >> experience >> last_owner >> nearby >> cell >> failed_from) ||
            !point(goal) || !std::isfinite(cost) || !std::isfinite(created) || !std::isfinite(load))
            return {};
        cost += load * 58;
        cost -= specialty * 3.;
        cost -= std::min(4, experience) * 7.;
        if (last_owner == officer)
            cost += 110;
        if (auto from = routes.current(officer, now)) {
            double route = routes.estimate(from->cell, cell, now);
            if (failed_from == from->cell)
                route -= 125;
            cost += nearby * 38.;
            cost -= route;
            cost += crossing(*from, goal);
        }
        double score = cost - std::min(480., (now - created) * 14) - (dependency ? 120 : 0) -
                       (kind == "restrain" ? 40 : 0);
        Candidate candidate{score, task, officer, id};
        auto &best = kind == "collect" ? evidence : people;
        if (!best || candidate < *best)
            best = candidate;
    }
    if (!people && !evidence)
        return {};
    if (!people || !evidence)
        return std::to_string(std::get<3>(people ? *people : *evidence)) + " 0 0";

    const double people_cost = std::get<0>(*people), evidence_cost = std::get<0>(*evidence);
    bool select_people = people_cost <= evidence_cost;
    bool learned = false;
    if (explicit_group == "people" || explicit_group == "evidence") {
        select_people = explicit_group == "people";
    } else if (select_people && preference == "evidence" && evidence_cost <= people_cost + 100) {
        select_people = false;
        learned = true;
    } else if (!select_people && preference == "people" && people_cost <= evidence_cost + 100) {
        select_people = true;
        learned = true;
    }
    return std::to_string(std::get<3>(select_people ? *people : *evidence)) +
           (learned ? " 1 1" : " 1 0");
}
} // namespace hf
