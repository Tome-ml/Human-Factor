#include "metrics.hpp"
#include <istream>

namespace hf {
void Metrics::interval(const string &key, double seconds) {
    if (seconds < 0 || seconds > 86400 || !std::isfinite(seconds))
        return;
    auto &[count, milliseconds] = intervals[key];
    ++count;
    milliseconds += std::llround(seconds * 1000);
}

void Metrics::resolved(double prediction, bool outcome, bool indirect) {
    auto &bin = bins[std::min(4, int(5 * prediction))];
    ++bin.forecasts;
    bin.outcomes += outcome;
    bin.expected += prediction;
    bin.squared += (prediction - outcome) * (prediction - outcome);
    ++counts[indirect ? "witnessed" : "direct"];
}

void Metrics::movement(const string &op, std::istream &in) {
    if (op == "stall") {
        string result;
        double elapsed;
        if (!(in >> result >> elapsed))
            return;
        ++counts["stalls"];
        interval("stall", elapsed);
        if (result != "watch")
            ++counts["recoveries"];
        if (result == "restored")
            ++counts["restoredProgress"];
    } else if (op == "exploration")
        ++counts["explorations"];
    else {
        ++counts["moves"];
        if (op == "rejected")
            ++counts["rejectedMoves"];
    }
}

void Metrics::observe(const Json &row) {
    const auto &event = text(row, "event");
    auto now = row.at("gameSeconds").get<double>();
    if (start < 0)
        start = now;
    int next = index(row, "seq");
    if (seq && (next != seq + 1 || now - last > 90)) {
        actors.clear();
        orders.clear();
        gap = true;
    }
    seq = next;
    last = now;
    int id = index(row, "id");
    if (event == "lost") {
        actors.erase(id);
        return;
    }
    if (event == "adminOrder" && field(row, "automatic") == true) {
        ++counts["automaticOrders"];
        if (orders.size() >= 64)
            orders.erase(orders.begin());
        orders[seq] = text(row, "kind");
    }
    if (event == "adminVerified" || event == "adminLateVerified") {
        auto task = orders.extract(index(row, "orderSeq"));
        if (task && task.mapped() == text(row, "kind")) {
            ++counts["verifiedOrders"];
            if (task.mapped() == "collect")
                ++counts["evidence"];
            if (task.mapped() == "restrain")
                ++counts["restraints"];
        }
    }
    if (event == "commandChoice" && text(row, "source") == "player" &&
        text(row, "action") == "explicit")
        ++counts["explicitStacks"];
    if (!id || event == "change")
        return;
    const auto &reported_role = text(row, "role");
    if (event == "character") {
        if ((reported_role == "suspect" || reported_role == "civilian") && actors.size() < 512)
            actors[id] = Actor{reported_role};
        return;
    }
    auto it = actors.find(id);
    if (it == actors.end())
        return;
    auto &actor = it->second;
    const auto &role = actor.role;
    if (event != "hesitationEdge" && reported_role != role)
        return;
    if (event == "encounter") {
        ++counts[role + "Encounters"];
        if (actor.encounter >= 0)
            ++counts[role + "Repeats"];
        if (role == "suspect" && text(row, "stage") == "combat") {
            ++counts["suspectCombat"];
            if (actor.encounter >= 0 && !actor.combat)
                interval("suspectCombat", now - actor.encounter);
            actor.combat = true;
        } else
            actor.combat = false;
        actor.encounter = actor.onset = now;
    } else if (event == "settled") {
        ++counts[role + "Settled"];
        if (actor.onset >= 0)
            interval(role + "Settled", now - actor.onset);
        actor.onset = -1;
    } else if (event == "resumed") {
        ++counts[role + "Resumed"];
    } else if (event == "nativeResponse") {
        const auto &cue = text(row, "expression");
        if (cue == "cooperation") {
            ++counts[role + "Cooperation"];
            if (actor.encounter >= 0)
                interval(role + "Cooperation", now - actor.encounter);
        }
        if (cue == "flight")
            ++counts[role + "Flight"];
        actor.encounter = -1;
    } else if (event == "hesitationEdge") {
        if (field(row, "active") == true && actor.hesitation < 0) {
            ++counts[role + "Hesitations"];
            actor.hesitation = now;
        } else if (field(row, "active") == false && actor.hesitation >= 0) {
            interval(role + "Hesitation", now - actor.hesitation);
            actor.hesitation = -1;
        }
    }
}

Json Metrics::summary() const {
    Json result;
    auto &schema = tables()["research"];
    for (auto &value : schema["counts"]) {
        auto key = value.get<string>();
        auto it = counts.find(key);
        result["counts"][key] = it == counts.end() ? 0 : it->second;
    }
    for (auto &value : schema["intervals"]) {
        auto key = value.get<string>();
        auto it = intervals.find(key);
        result["intervals"][key] = it == intervals.end()
                                       ? Json::array({0, nullptr})
                                       : Json::array({it->second.first, it->second.second});
    }
    for (const auto &bin : bins)
        result["calibration"].push_back({bin.forecasts, bin.outcomes,
                                         std::llround(bin.expected * 1e6),
                                         std::llround(bin.squared * 1e6)});
    result["swatKilled"] = swat_killed < 0 ? Json(nullptr) : Json(swat_killed);
    result["durationMs"] = std::llround((last - start) * 1000);
    result["deviation"] = gap ? "gap" : "none";
    return result;
}
} // namespace hf
