#include "runtime.hpp"
#include "research.hpp"
#include "swat/coordination.hpp"
#ifdef HF_DEVELOPMENT
#include "health.hpp"
#endif
#include <atomic>
#include <chrono>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <format>
#include <iterator>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <utility>
#ifndef _WIN32
#define __declspec(x)
#endif
#include <Mod/CppUserModBase.hpp>
#include <LuaMadeSimple/LuaMadeSimple.hpp>
#ifdef _WIN32
#include <windows.h>
#endif

namespace {
using namespace hf;
using Lua = RC::LuaMadeSimple::Lua;
namespace fs = std::filesystem;

// Build 155543 does not expose cone scale via reflection
static bool supported_build() {
    bool supported = false;
#ifdef _WIN32
    auto image = reinterpret_cast<const char *>(GetModuleHandleW(nullptr));
    if (image) {
        auto dos = reinterpret_cast<const IMAGE_DOS_HEADER *>(image);
        auto nt = reinterpret_cast<const IMAGE_NT_HEADERS64 *>(image + dos->e_lfanew);
        // These ranges cover initial cone scaling and randomization
        supported = nt->FileHeader.TimeDateStamp == 0xfcc93679u &&
                    nt->OptionalHeader.SizeOfImage == 0x9722000 &&
                    crc({image + 0x4cf675c, 20}) == 0xd038d5a0u &&
                    crc({image + 0x4cfe4e0, 106}) == 0x64384f87u &&
                    crc({image + 0x4cfe72c, 146}) == 0x67cba6f3u;
    }
#endif
    return supported;
}

static int combat_layout(const Lua &lua) {
    lua.set_bool(supported_build());
    return 1;
}

class Mod final : public RC::CppUserModBase {
    static inline std::mutex callbacks;
    static inline Mod *current = nullptr;
    void detach() {
        std::lock_guard lock(callbacks);
        if (current == this) {
            current = nullptr;
            reset_study();
            study.flush_pending();
        }
    }
    std::chrono::steady_clock::time_point retry_after{};
    Runtime ordinary;
    std::unique_ptr<Runtime> trial;
    Runtime &active() { return trial ? *trial : ordinary; }
    Settings settings;
    Research study;
    Json effective;
    fs::path root;
    bool skip = false;
    void measure_sites() {
        if (study.measuring) {
            study.metrics.counts["knownSites"] = work.surveyed().known_sites();
            study.metrics.counts["visitedSites"] = work.surveyed().visited_sites();
        }
    }
    void detach_metrics() {
        auto &runtime = active();
        if (!runtime.metrics)
            return;
        runtime.metrics = nullptr;
        for (auto &[id, mind] : runtime.minds())
            mind.metrics = nullptr;
    }
    void reset_study() {
        measure_sites();
        study.end();
        study.restore = false;
        trial.reset();
        ordinary.metrics = nullptr;
        ordinary.clear_actors();
        stamp = 0;
        packet.clear();
    }
    string menu(const string &request) {
        if (request.starts_with("begin ")) {
            measure_sites();
            stamp = 0;
            packet.clear();
            effective = settings.values();
            if (!skip) {
                try {
                    effective = study.begin(request.substr(6), effective, supported_build());
                } catch (...) {
                    reset_study();
                }
            }
            skip = false;
            trial = study.controlled ? std::make_unique<Runtime>() : nullptr;
            auto &runtime = active();
            runtime.clear_actors();
            runtime.metrics = study.measuring ? &study.metrics : nullptr;
            work.configure(tables()["gameplay"]["modes"][effective["mode"].get<int>()]);
            work.set_initiative(effective["initiative"]);
            return controls(effective) + (study.measuring ? "metrics=1 " : "metrics=0 ") +
                   (study.controlled ? "controlled=1 " : "controlled=0 ") +
                   (study.running() ? "studying=1" : "studying=0");
        }
        if (request == "end" || request == "travel") {
            if (request == "travel")
                skip = false;
            reset_study();
            return {};
        }
        if (request == "get" || request == "cancel" || request == "apply" ||
            request.starts_with("set ") || request.starts_with("reset "))
            return settings.edit(request);
        if (request.starts_with("scored ") || request.starts_with("sample "))
            measure_sites();
        auto answer = study.command(request);
        if (answer.starts_with("approved=")) {
            if (!supported_build())
                answer.insert(0, "unsupported=1 ");
            else if (settings.values()["enabled"] != 1)
                answer.insert(0, "disabled=1 ");
        }
        if (!study.measuring)
            detach_metrics();
        if (study.restore && trial)
            skip = true;
        return answer;
    }
    static int configure_menu(const Lua &lua) {
        std::lock_guard guard(callbacks);
        try {
            if (!current || !lua.is_string())
                return 0;
            auto request = lua.get_string();
            if (request.size() > 1024)
                return 0;
            lua.set_string(current->menu(string(request)));
            return 1;
        } catch (...) {
            return 0;
        }
    }
    void persist() {
        if (!settings.dirty || root.empty())
            return;
        Json copy;
        {
            std::lock_guard guard(callbacks);
            copy = settings.document();
            settings.dirty = false;
        }
        try {
            atomic_write(root / "gameplay.json", copy.dump(2));
        } catch (...) {
            std::lock_guard guard(callbacks);
            settings.notice = "Could not write settings. Apply again to retry.";
        }
    }
    Coordination work;
    fs::path directory, preferences;
    std::mutex queue;
    string pending, errors;
    std::atomic_bool ready = false;
    unsigned failures = 0;
    std::time_t stamp = 0;
    string packet;
#ifdef HF_DEVELOPMENT
    Health health;
    Health::Clock::time_point hud_start;
    static int report(const Lua &lua) {
        std::lock_guard guard(callbacks);
        try {
            if (!current || !lua.is_string())
                return 0;
            auto stage = lua.get_string();
            if (stage == "hudStart")
                current->hud_start = Health::Clock::now();
            else
                current->health.mark(stage, 1, stage == "hud" ? elapsed(current->hud_start) : 0);
        } catch (...) {
            current->error("Health report unavailable");
        }
        return 0;
    }
    static double elapsed(Health::Clock::time_point start) {
        return std::chrono::duration<double, std::milli>(Health::Clock::now() - start).count();
    }
    string records;
#endif
    void error(std::string_view what) noexcept {
        try {
            std::lock_guard lock(queue);
            if (failures >= 12)
                return;
            ++failures;
            errors.append(what).push_back('\n');
            ready = true;
        } catch (...) {
        }
    }

    // Disk writes can stall Lua callbacks
    void flush(bool final = false) noexcept {
        using namespace std::chrono;
        if (!ready || directory.empty() || (!final && steady_clock::now() < retry_after))
            return;
        string data, log;
        try {
#ifdef HF_DEVELOPMENT
            string trace;
#endif
            fs::create_directories(directory);
            {
                std::lock_guard lock(queue);
                ready = false;
                data.swap(pending);
                log.swap(errors);
#ifdef HF_DEVELOPMENT
                trace.swap(records);
#endif
            }
            if (!log.empty()) {
                auto file = directory / "errors.log";
                std::error_code ec;
                std::ofstream(file, fs::file_size(file, ec) > 8192 && !ec ? std::ios::trunc
                                                                          : std::ios::app)
                    << log;
            }
#ifdef HF_DEVELOPMENT
            if (!trace.empty() && !health.append(directory, trace))
                error("Telemetry append failed");
#endif
            if (!data.empty())
                atomic_write(preferences, data);
        } catch (...) {
#ifdef HF_DEVELOPMENT
            health.mark("writeFailure local state");
#endif
            retry_after = steady_clock::now() + seconds(5);
            if (!data.empty()) {
                std::lock_guard lock(queue);
                if (pending.empty())
                    pending.swap(data);
                ready = true;
            }
            error("Unable to write local state");
        }
    }

    void load() {
        if (directory.empty())
            return;
        auto path = directory / "preferences.cbor";
        if (fs::exists(path)) {
            auto size = fs::file_size(path);
            if (size > Runtime::max_preference_bytes)
                throw std::runtime_error("preference size");
            std::ifstream stream(path, std::ios::binary);
            string data(static_cast<size_t>(size), '\0');
            if (!stream.read(data.data(), static_cast<std::streamsize>(size)) ||
                stream.peek() != std::char_traits<char>::eof() || stream.bad())
                throw std::runtime_error("incomplete preferences");
            ordinary.restore(data);
        }
        preferences = std::move(path);
    }

    static int submit(const Lua &lua) {
        std::lock_guard guard(callbacks);
        if (!current) {
            lua.set_bool(false);
            return 1;
        }
        auto &mod = *current;
        mod.packet.clear();
#ifdef HF_DEVELOPMENT
        mod.health.mark("produced");
        auto start = Health::Clock::now();
#endif
        try {
            if (!lua.is_string())
                throw std::invalid_argument("sample");
            auto line = lua.get_string();
            if (line.size() > Runtime::max_sample_bytes)
                throw std::length_error("sample");
            auto event = Json::parse(line);
            const auto &kind = text(event, "event");
            if (kind == "runtimeError") {
                auto operation = text(event, "operation").substr(0, 80);
                operation.resize(std::min(operation.size(), operation.find_first_of("\r\n")));
                mod.error("Unverified game interface " + operation);
            }
            // A rejected upload can stop collection between Lua callbacks
            if (!mod.study.measuring)
                mod.detach_metrics();
            auto &runtime = mod.active();
            if (!runtime.observe(event, &mod.effective))
                throw std::invalid_argument("invalid or stale sample");
            if (mod.study.measuring) {
                try {
                    mod.study.metrics.observe(event);
                } catch (...) {
                    mod.study.metrics.gap = true;
                }
            }
            mod.stamp = std::time(nullptr);
#ifdef HF_DEVELOPMENT
            mod.health.mark("submitted", 1, elapsed(start));
            start = Health::Clock::now();
#endif
            if (!mod.trial && !mod.preferences.empty() && runtime.dirty()) {
                auto saved = runtime.save();
                std::lock_guard lock(mod.queue);
                mod.pending = std::move(saved);
                mod.ready = true;
                runtime.saved();
            }
#ifdef HF_DEVELOPMENT
            try {
                if (kind == "snapshot" && !mod.effective.empty())
                    event["gameplay"] = mod.effective;
                runtime.annotate(event);
                if (kind == "shadowTick") {
                    mod.health.mark("ticks");
                    auto count = runtime.minds().size();
                    if (count)
                        mod.health.mark("evaluations", count);
                }
                if (event.contains("evaluated"))
                    mod.health.mark("evaluations");
                if (field(event, "model").contains("decision"))
                    mod.health.mark("decisions");
                if (kind == "reactionAttempt" || kind == "paceAttempt" ||
                    kind == "stressAdjustment" || kind == "responseAttempt") {
                    mod.health.mark("attempts");
                    if (field(event, "confirmed") == true)
                        mod.health.mark("confirmed");
                }
                auto record = event.dump();
                bool dropped;
                {
                    std::lock_guard lock(mod.queue);
                    dropped = mod.records.size() + record.size() + 1 > 4194304;
                    if (!dropped)
                        mod.records.append(record).push_back('\n');
                    mod.ready = true;
                }
                if (dropped)
                    mod.health.mark("dropped queue full");
                mod.health.mark("telemetry", 1, elapsed(start));
            } catch (...) {
                mod.health.mark("dropped serialization");
                mod.error("Telemetry unavailable");
            }
#endif
            lua.set_bool(true);
        } catch (...) {
            mod.stamp = 0;
#ifdef HF_DEVELOPMENT
            mod.health.mark("rejectedSubmission invalid, stale or malformed sample");
#endif
            mod.error("Sample rejected");
            lua.set_bool(false);
        }
        return 1;
    }

    static int frame(const Lua &lua) {
        std::lock_guard guard(callbacks);
        if (!current)
            return 0;
        auto &mod = *current;
        try {
#ifdef HF_DEVELOPMENT
            // Separate HUD requests reserve frame space for actors
            if (lua.is_integer()) {
                auto id = lua.get_integer();
                if (id < 0 || id > INT32_MAX)
                    return 0;
                lua.set_string(mod.health.inspection() + mod.active().inspection(int(id)));
                return 1;
            }
#endif
            if (!mod.stamp) {
                lua.set_string("", 0);
                return 1;
            }
            // Polls between submissions share the same simulation clock and sequence
            if (mod.packet.empty()) {
#ifdef HF_DEVELOPMENT
                auto start = Health::Clock::now();
#endif
                std::format_to(std::back_inserter(mod.packet), "0000000000000001 {} {}", mod.stamp,
                               mod.active().frame());
#ifdef HF_DEVELOPMENT
                mod.health.mark("generated", 1, elapsed(start));
#endif
            }
            lua.set_string(mod.packet);
#ifdef HF_DEVELOPMENT
            mod.health.mark("returned");
#endif
        } catch (...) {
            mod.packet.clear();
            mod.error("Frame unavailable");
            lua.set_string("", 0);
        }
        return 1;
    }

    static int schedule(const Lua &lua) {
        std::lock_guard guard(callbacks);
        if (!current)
            return 0;
        try {
            if (!lua.is_string())
                throw std::invalid_argument("task");
            lua.set_string(current->work.evaluate(lua.get_string()));
        } catch (...) {
            current->error("Scheduling unavailable");
            lua.set_string("", 0);
        }
        return 1;
    }

public:
    Mod() {
        ModName = STR("HumanFactor");
        ModAuthors = STR("Tome.ml");
        ModVersion = STR("0.2.1");
        try {
#ifdef _WIN32
#ifdef HF_DEVELOPMENT
            health.stats["pid"] = GetCurrentProcessId();
            health.stats["version"] = HF_VERSION;
            health.stats["semblanceVersion"] = HF_SEMBLANCE_VERSION;
#endif
            wchar_t buffer[32768];
            auto length = GetEnvironmentVariableW(L"LOCALAPPDATA", buffer, 32768);
            if (length && length < 32768)
                directory = fs::path(buffer) / "Tome.ml" / "HumanFactor";
#endif
            root = directory;
            settings.load(root);
        } catch (...) {
            error("Gameplay settings unavailable");
        }
        try {
#ifdef HF_DEVELOPMENT
            if (!directory.empty())
                directory /= "Development";
#endif
            load();
        } catch (...) {
            error("Preferences unavailable, changes will stay in memory");
        }
        try {
            study.open(directory);
        } catch (...) {
            error("Research storage unavailable");
        }
        register_on_lua_start(+[](CppUserModBase *mod, Lua &, Lua &main, Lua &, Lua *) {
            main.register_function("HFSubmit", submit);
            main.register_function("HFCombatLayout", combat_layout);
#ifdef HF_DEVELOPMENT
            main.register_function("HFDevelopmentFrame", frame);
            main.register_function("HFHealth", report);
#else
            main.register_function("HFFrame", frame);
#endif
            main.register_function("HFWork", schedule);
            main.register_function("HFSettings", configure_menu);
            std::lock_guard lock(callbacks);
            current = static_cast<Mod *>(mod);
        });
        register_on_lua_stop(+[](CppUserModBase *mod, Lua &, Lua &, Lua &, Lua *) {
#ifdef HF_DEVELOPMENT
            static_cast<Mod *>(mod)->health.mark("stopped");
#endif
            static_cast<Mod *>(mod)->detach();
        });
        register_on_ue4ss_update(+[](CppUserModBase *mod) {
            auto self = static_cast<Mod *>(mod);
            self->study.flush_pending();
            self->persist();
            self->flush();
#ifdef HF_DEVELOPMENT
            self->health.publish(self->directory, false);
#endif
        });
    }
    ~Mod() override {
        detach();
        persist();
        flush(true);
#ifdef HF_DEVELOPMENT
        health.publish(directory, true);
#endif
    }
};
} // namespace
extern "C" __declspec(dllexport) RC::CppUserModBase *start_mod() {
    try {
        return new Mod;
    } catch (...) {
        return nullptr;
    }
}
extern "C" __declspec(dllexport) void uninstall_mod(RC::CppUserModBase *mod) {
    delete mod;
}
