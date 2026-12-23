#pragma once

#include <chrono>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <format>
#include <mutex>
#include <sstream>
#include "runtime.hpp"

namespace hf {
struct Health {
    using Clock = std::chrono::steady_clock;
    Clock::time_point next{};
    std::mutex mutex;
    Json stats = {{"started", std::time(nullptr)}, {"actors", 0}, {"morale", Json::object()}};
    std::deque<Json> changes;
    std::deque<Json> morale_history;
    std::deque<Json> morale_lifecycle;
    unsigned discarded = 0;
    string last_reason;
    bool write_failed = false;

    string inspection() {
        std::lock_guard guard(mutex);
        auto &stages = field(stats, "stages");
        auto count = [&](const char *key) { return index(field(stages, key), "count"); };
        auto mean = [&](const char *key) {
            int n = count(key);
            return n ? std::format("{:.3f}", field(stages, key).at("ms").get<double>() / n) : "-";
        };
        auto trace =
            write_failed       ? "write failed"
            : !count("writes") ? "pending"
            : std::time(nullptr) - field(stages, "writes").at("last").get<std::time_t>() > 5
                ? "idle"
                : "writing";
        return std::format(
            "time={:.3f}\nscans={}\nticks={}\ncost={}\nhud={}\ntrace={}\ndropped={}\n",
            std::chrono::duration<double>(Clock::now().time_since_epoch()).count(),
            count("scanned"), count("ticks"), mean("submitted"), mean("hud"), trace,
            count("dropped"));
    }

    void archive(Json &record, Json end) {
        record["end"] = std::move(end);
        if (morale_history.size() == 128) {
            morale_history.pop_front();
            ++discarded;
        }
        morale_history.push_back(std::move(record));
    }

    void mark(const string &message, size_t count = 1, double ms = 0) noexcept {
        try {
            auto split = message.find(' ');
            auto name = message.substr(0, split);
            auto now = std::time(nullptr);
            std::lock_guard guard(mutex);
            if (name == "morale" || name == "moraleLifecycle") {
                auto record = Json::parse(message.substr(split + 1));
                record["monotonicSeconds"] =
                    std::chrono::duration<double>(Clock::now().time_since_epoch()).count();
                if (name == "moraleLifecycle") {
                    if (text(record, "event") == "hooks")
                        stats["moraleHooks"] = std::move(record);
                    else {
                        if (morale_lifecycle.size() == 256) {
                            morale_lifecycle.pop_front();
                            ++discarded;
                        }
                        morale_lifecycle.push_back(std::move(record));
                    }
                    return;
                }
                auto key = std::to_string(index(record, "id"));
                auto &active = stats["morale"];
                if (active.contains(key)) {
                    archive(active[key], record);
                    active.erase(key);
                }
                if (text(record, "status") != "ended") {
                    record["first"] = now;
                    record["last"] = now;
                    active[key] = std::move(record);
                }
                return;
            }
            auto detail = split == string::npos ? "" : message.substr(split + 1, 200);
            if (name == "writeFailure")
                write_failed = true;
            if (name == "writes")
                write_failed = false;
            auto &stages = stats["stages"];
            if (!stages.contains(name) && stages.size() >= 48)
                return;
            auto &s = stages[name];
            if (s.is_null())
                s = {{"count", 0}, {"ms", 0.}};
            s["count"] = s["count"].get<uint64_t>() + count;
            s["ms"] = s["ms"].get<double>() + ms;
            s["last"] = now;
            if (name == "scanned") {
                for (auto &record : stats["morale"])
                    record["last"] = now;
                unsigned c, p, w;
                if (std::istringstream(detail) >> c >> p >> w) {
                    stats["roles"] = {{"civilian", c}, {"suspect", p}, {"swat", w}};
                    stats["actors"] = c + p + w;
                }
                return;
            }
            if (name == "created")
                stats["session"] = detail.substr(0, detail.find(' '));
            if (name == "loading" || name == "unavailable" || name == "retired" ||
                name == "created" || name == "shutdown" || name == "paused" ||
                name == "scanError") {
                stats["actors"] = 0;
                stats.erase("roles");
                if (name == "created" || name == "retired" || name == "shutdown") {
                    for (auto &record : stats["morale"])
                        archive(record, {{"reason", name}, {"time", now}});
                    stats["morale"].clear();
                }
            }
            if (name == "valid" || name == "loading" || name == "unavailable" || name == "loaded" ||
                name == "paused" || name == "shutdown" || name == "stopped" || name == "scanError")
                stats["state"] = name;
            if (!detail.empty())
                s["detail"] = detail;
            if (detail.empty() && name != "registered" && name != "loading" && name != "loaded" &&
                name != "shutdown" && name != "stopped" && name != "scanError")
                return;
            if (name == "unavailable" && last_reason == message)
                return;
            last_reason = message;
            if (changes.size() == 48)
                changes.pop_front();
            changes.push_back({{"time", now}, {"event", name}, {"detail", detail}});
        } catch (...) {
        }
    }

    bool append(const std::filesystem::path &dir, const string &trace) {
        auto start = Clock::now();
        std::ofstream file(dir / "human-factor.jsonl", std::ios::app);
        file << trace;
        file.close();
        if (file)
            mark("writes", 1,
                 std::chrono::duration<double, std::milli>(Clock::now() - start).count());
        else
            mark("writeFailure trace append");
        return bool(file);
    }

    // The heartbeat must continue if Lua or tracing stalls
    void publish(const std::filesystem::path &dir, bool final) noexcept {
        if (dir.empty() || (!final && Clock::now() < next))
            return;
        next = Clock::now() + std::chrono::seconds(2);
        try {
            if (final)
                mark("shutdown");
            Json report;
            {
                std::lock_guard guard(mutex);
                report = stats;
                report["transitions"] = changes;
                report["moraleHistory"] = morale_history;
                report["moraleLifecycle"] = morale_lifecycle;
                report["moraleDiscarded"] = discarded;
            }
            report["updated"] = std::time(nullptr);
            std::filesystem::create_directories(dir);
            auto tmp = dir / "health.tmp";
            std::ofstream file(tmp);
            file.exceptions(std::ios::failbit | std::ios::badbit);
            file << report.dump(-1, ' ', false, Json::error_handler_t::replace);
            file.close();
            std::filesystem::rename(tmp, dir / "health.json");
        } catch (...) {
            mark("healthFailure");
        }
    }
};
} // namespace hf
