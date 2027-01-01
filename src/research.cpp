#include "research.hpp"
#include <spanstream>
#include <sstream>

namespace hf {
static constexpr size_t capacity = 24;
static constexpr int expiry = 30 * 86400;

static const Json &versions() {
    return tables()["research"]["version"];
}

static bool compatible_version(const Json &version) {
    return version == versions() ||
           std::ranges::contains(tables()["research"]["compatibleVersions"], version);
}

static Json empty_state() {
    return {{"notice", versions()["consent"]},
            {"invited", false},
            {"action", ""},
            {"queue", Json::array()},
            {"eligible", 0},
            {"position", 0},
            {"frequency", 0},
            {"profile", Json::object()},
            {"tries", 0},
            {"retry", 0}};
}

static bool identifier(const string &value, size_t length = 32) {
    return value.size() == length && value.find_first_not_of("0123456789abcdef") == string::npos;
}

static bool has_credentials(const Json &profile) {
    return identifier(text(profile, "participant")) && identifier(text(profile, "secret"), 64);
}

static bool participating(const Json &profile) {
    const auto &first = text(profile, "first");
    const auto &previous = field(profile, "previous");
    return field(profile, "withdrawn") == false && field(profile, "adult") == true &&
           compatible_version(field(profile, "version")) && has_credentials(profile) &&
           identifier(text(profile, "revision")) && (first == "A" || first == "B") &&
           (previous == "" ||
            (identifier(text(profile, "previous")) && previous != profile["revision"])) &&
           field(profile, "statistics").is_boolean() && field(profile, "surveys").is_boolean() &&
           field(profile, "experiments").is_boolean() &&
           ((profile["experiments"] == false && previous != "") || profile["statistics"] == true ||
            profile["surveys"] == true);
}

static bool valid_schedule(const Json &state) {
    const auto &rate = field(state, "frequency");
    for (auto key : {"eligible", "position"}) {
        const auto &value = field(state, key);
        if (!value.is_number_integer() || value < 0 || value > 1'000'000)
            return false;
    }
    return rate.is_number_integer() &&
           (rate == 0 || ((rate == 1 || rate == 5) && field(state["profile"], "surveys") == true));
}

static bool permitted(const Json &profile, const Json &record) {
    Json version;
    for (const auto &[key, value] : versions().items())
        version[key] = field(record, key);
    if (!compatible_version(version))
        return false;
    auto &kind = text(record, "kind");
    const auto &arm = text(record, "condition");
    return participating(profile) && field(record, "participant") == profile["participant"] &&
           field(record, "revision") == profile["revision"] &&
           (profile["experiments"] == true ? arm == "A" || arm == "B" : arm == "observational") &&
           ((kind == "mission" && profile["statistics"] == true &&
             (field(record, "surveyDue") == false || profile["surveys"] == true)) ||
            (kind == "survey" && profile["surveys"] == true));
}

void Research::open(const std::filesystem::path &root) {
    state = empty_state();
    if (root.empty())
        return;
    file = root / "Research" / "state.bin";
    try {
#ifndef HF_RESEARCH_APPROVED
        if (!std::filesystem::exists(file))
            return;
#endif
        auto loaded = read_private(file);
        if (!loaded.is_null() || std::filesystem::exists(file)) {
            if (!loaded.is_object() || !loaded.at("queue").is_array() ||
                loaded.at("queue").size() > capacity || !loaded.at("profile").is_object())
                throw std::invalid_argument("local data");
            state = std::move(loaded);
            auto &profile = state["profile"];
            const auto action = text(state, "action");
            bool removing = action == "delete" || action == "withdraw";
            bool updating = action == "enroll" || action == "consent";
            bool not_withdrawn = !profile.empty() && field(profile, "withdrawn") != true;
            if (!field(state, "invited").is_boolean() ||
                !field(state, "tries").is_number_integer() ||
                !field(state, "retry").is_number_integer() || state["tries"] < 0 ||
                state["tries"] > 12 || state["retry"] < 0)
                throw std::invalid_argument("local data");
            if (field(state, "action") != "" &&
                (!has_credentials(profile) || (!removing && !updating))) {
                state["action"] = "";
                revoke("");
                message = "Unknown research request. Sharing has stopped.";
            } else if (removing) {
                if (not_withdrawn)
                    revoke(action);
            } else if (not_withdrawn && (!compatible_version(field(profile, "version")) ||
                                         field(state, "notice") != versions()["consent"])) {
                revoke(has_credentials(profile) ? "withdraw" : "");
                message = "The study changed. You must consent again to participate.";
            } else if ((updating || not_withdrawn) &&
                       (!participating(profile) || !valid_schedule(state) ||
                        (action == "enroll" && profile["previous"] != "") ||
                        (action == "consent" && profile["previous"] == ""))) {
                revoke("");
                message = "Local consent is incomplete. Sharing has stopped.";
            }
            if (updating && !state["queue"].empty()) {
                state["queue"].clear();
                changed = true;
            }
            recover();
            retire_archived_profile();
        }
    } catch (...) {
        state = empty_state();
        state["invited"] = true;
        message = "Local research data is unreadable. The deletion key may be lost.";
        return;
    }
    thread = std::jthread([this] { process(); });
}

Research::~Research() {
    {
        std::lock_guard lock(mutex);
        finish("interrupted");
        stopped = true;
        ++generation;
    }
    wake.notify_one();
    flush_pending();
    if (thread.joinable())
        thread.join();
}

// The UE4SS update callback can persist changes while WinHTTP occupies the sender
void Research::flush_pending() {
    if (!sending)
        return;
    std::unique_lock lock(mutex);
    if (!sending || !changed)
        return;
    try {
        persist(lock);
    } catch (...) {
        message = "Could not save research data. Will retry.";
    }
}

void Research::persist(std::unique_lock<std::mutex> &lock) {
    auto copy = state;
    std::unique_lock writer(disk);
    changed = false;
    lock.unlock();
    try {
        store_private(file, copy);
    } catch (...) {
        writer.unlock();
        lock.lock();
        changed = true;
        throw;
    }
    writer.unlock();
    lock.lock();
}

bool Research::save_preferences(Json next) {
    try {
        std::lock_guard writer(disk);
        store_private(file, next);
    } catch (const std::exception &) {
        return false;
    }
    state = std::move(next);
    changed = false;
    return true;
}

void Research::save(bool cancel) {
    changed = true;
    if (cancel) {
        ++generation;
        state["tries"] = state["retry"] = 0;
    }
    wake.notify_one();
}

static string condition(const string &first, int position) {
    if (!position)
        return "observational";
    if (position % 2)
        return first;
    return first == "A" ? "B" : "A";
}

static bool valid_checkpoint(const Json &row, const Json &profile) {
    const auto &schema = tables()["research"];
    const auto &id = text(row, "id");
    auto gameplay = field(row, "gameplay");
    // Door permissions stay local and are absent from all mission records
    if (!gameplay.is_object() || gameplay.contains("doorPolicy"))
        return false;
    gameplay["doorPolicy"] = 0;
    bool legacy = gameplay.contains("mode");
    if (!permitted(profile, row) || text(row, "kind") != "mission" ||
        row.size() != versions().size() + schema["common"].size() + schema["mission"].size() ||
        !identifier(id) || text(row, "mission") != id || field(row, "surveyDue") != false ||
        text(row, "outcome") != "interrupted" || field(row, "build") != schema["build"] ||
        !has(schema["missions"], text(row, "map")) ||
        (legacy && (field(row, "schema") != 1 || !migrate_mode(gameplay))) ||
        !valid_controls(gameplay) || gameplay["enabled"] != 1)
        return false;
    for (const auto *group : {"common", "mission"})
        for (const auto &key : schema[group])
            if (!row.contains(key.get<string>()))
                return false;
    auto bounded = [](const Json &n, int64_t limit = 1'000'000) {
        return n.is_number_integer() && n >= 0 && n <= limit;
    };
    if (!bounded(row["position"]) || !row["first"].is_string() ||
        (!row["swatKilled"].is_null() && !bounded(row["swatKilled"], 512)))
        return false;
    int position = row["position"];
    const auto &first = text(row, "first");
    if (position) {
        auto expected = defaults();
        if (legacy)
            expected["redTeam"] = expected["blueTeam"] = 2;
        expected["learning"] = int(row["condition"] == "B");
        if ((first != "A" && first != "B") || first != text(profile, "first") ||
            row["condition"] != condition(first, position) || gameplay != expected)
            return false;
    } else if (!first.empty() || row["condition"] != "observational")
        return false;

    const auto &counts = row["counts"], &times = row["intervals"], &bins = row["calibration"];
    if (row["deviation"] == "shutdown")
        return row["durationMs"].is_null() && row["swatKilled"].is_null() && counts.is_null() &&
               times.is_null() && bins.is_null();
    if ((row["deviation"] != "none" && row["deviation"] != "gap") ||
        !bounded(row["durationMs"], 86'400'000) || counts.size() != schema["counts"].size() ||
        times.size() != schema["intervals"].size() || !bins.is_array() || bins.size() != 5)
        return false;
    for (const auto &key : schema["counts"])
        if (!bounded(field(counts, key.get<string>())))
            return false;
    for (const auto &key : schema["intervals"]) {
        const auto &pair = field(times, key.get<string>());
        if (!pair.is_array() || pair.size() != 2 || !bounded(pair[0]) ||
            (pair[0] == 0 ? !pair[1].is_null()
                          : !bounded(pair[1], pair[0].get<int64_t>() * 86'400'000)))
            return false;
    }
    int resolved = 0;
    for (const auto &bin : bins) {
        if (!bin.is_array() || bin.size() != 4 || !bounded(bin[0]))
            return false;
        int64_t n = bin[0];
        if (!bounded(bin[1], n) || !bounded(bin[2], n * 1'000'000) ||
            !bounded(bin[3], n * 1'000'000))
            return false;
        resolved += int(n);
    }
    return resolved == counts["direct"].get<int>() + counts["witnessed"].get<int>() &&
           resolved <= counts["forecasts"] &&
           counts["verifiedOrders"] <= counts["automaticOrders"] &&
           counts["evidence"].get<int>() + counts["restraints"].get<int>() <=
               counts["verifiedOrders"] &&
           counts["rejectedMoves"] <= counts["moves"] &&
           counts["visitedSites"] <= counts["knownSites"] &&
           counts["restoredProgress"] <= counts["recoveries"] &&
           counts["recoveries"] <= counts["stalls"];
}

void Research::recover() {
    if (!state.contains("inProgress"))
        return;
    auto &row = state["inProgress"];
    const auto &queue = state["queue"];
    const auto now = std::time(nullptr);
    // Older builds saved only a header with no timestamp
    const auto &saved = field(state, "checkpointAt");
    bool legacy = !state.contains("checkpointAt") && text(row, "deviation") == "shutdown";
    if (state["action"] == "" && valid_checkpoint(row, state["profile"]) &&
        (legacy || (saved.is_number_integer() && saved >= now - expiry && saved <= now)) &&
        !std::ranges::any_of(queue, [&](const Json &entry) {
            return text(field(entry, "record"), "id") == text(row, "id");
        })) {
        if (queue.size() >= capacity)
            return;
        if (row["deviation"] == "none")
            row["deviation"] = "gap";
        enqueue(std::move(row), legacy ? now : saved.get<std::time_t>());
    }
    state.erase("inProgress");
    state.erase("checkpointAt");
    changed = true;
}

Json Research::begin(const string &world, const Json &ordinary, bool compatible) {
    std::lock_guard lock(mutex);
    finish("interrupted");
    restore = controlled = measuring = false;
    mission = survey = nullptr;
    auto &profile = state["profile"];
#ifndef HF_RESEARCH_APPROVED
    compatible = false;
#endif
    if (!compatible || !thread.joinable() || ordinary["enabled"] != 1 || confirming ||
        state["action"] != "" || !participating(profile))
        return ordinary;
    const auto &map = resolve(world);
    if (!map.is_array() || !has(tables()["research"]["missions"], map[0].get<string>()))
        return ordinary;
    bool statistics = profile.at("statistics");
    bool feedback = profile.at("surveys") && state["frequency"] != 0;
    if (!statistics && !feedback)
        return ordinary;
    if (state["queue"].size() >= capacity) {
        message = "Queue full. Research paused for this mission.";
        return ordinary;
    }
    auto id = random_hex(16);
    bool experiment = profile.at("experiments");
    int position = experiment ? state.at("position").get<int>() + 1 : 0;
    string first = experiment ? text(profile, "first") : "";
    string arm = condition(first, position);
    Json selected = experiment ? defaults() : ordinary;
    if (experiment)
        selected["learning"] = int(arm == "B");
    Json header = versions();
    header.update({{"participant", profile["participant"]},
                   {"revision", profile["revision"]},
                   {"mission", id},
                   {"id", id},
                   {"kind", "mission"},
                   {"first", first},
                   {"condition", arm},
                   {"position", position}});
    if (statistics) {
        header.update({{"map", map[0]},
                       {"build", tables()["research"]["build"]},
                       {"gameplay", selected},
                       {"durationMs", nullptr},
                       {"swatKilled", nullptr},
                       {"outcome", "interrupted"},
                       {"surveyDue", false},
                       {"counts", nullptr},
                       {"intervals", nullptr},
                       {"calibration", nullptr},
                       {"deviation", "shutdown"}});
        header["gameplay"].erase("doorPolicy");
        state["inProgress"] = header;
        state["checkpointAt"] = std::time(nullptr);
        next_checkpoint = 0;
    }
    if (experiment)
        state["position"] = position;
    if (experiment || statistics)
        save();
    mission = std::move(header);
    metrics = {};
    controlled = experiment;
    measuring = statistics;
    return selected;
}

void Research::enqueue(Json record, std::time_t created) {
    auto &queue = state["queue"];
    if (queue.size() >= capacity) {
        message = "Queue full. This submission was not saved.";
        return;
    }
    queue.push_back({{"created", created}, {"record", std::move(record)}});
    save();
}

void Research::finish(const string &outcome) {
    if (mission.is_null())
        return;
    auto record = std::exchange(mission, Json{});
    auto &profile = state["profile"];
    if (profile.empty() || profile["revision"] != record["revision"] || state["action"] != "")
        return;
    int frequency = state["frequency"];
    bool due = false;
    if (outcome != "interrupted" && profile.at("surveys") && frequency) {
        auto eligible = state["eligible"].get<int>() + 1;
        state["eligible"] = eligible;
        due = eligible % frequency == 0;
    }
    if (due) {
        survey = versions();
        for (auto &key : tables()["research"]["common"]) {
            auto name = key.get<string>();
            survey[name] = record.at(name);
        }
        survey["id"] = "s-" + text(record, "mission");
        survey["kind"] = "survey";
        survey["linked"] = measuring && state["queue"].size() < capacity;
    }
    if (measuring) {
        if (metrics.start >= 0)
            record.update(metrics.summary());
        else {
            record["deviation"] = "gap";
            if (metrics.swat_killed >= 0)
                record["swatKilled"] = metrics.swat_killed;
        }
        record["surveyDue"] = due;
        record["outcome"] = outcome;
        enqueue(std::move(record));
        state.erase("inProgress");
        state.erase("checkpointAt");
    }
    save();
}

void Research::end() {
    std::lock_guard lock(mutex);
    finish("interrupted");
    measuring = controlled = false;
    survey = nullptr;
    metrics = {};
}

static void discard_pending(Json &state) {
    state.erase("inProgress");
    state.erase("checkpointAt");
    state["queue"].clear();
    state["invited"] = true;
    state["tries"] = state["retry"] = 0;
}

void Research::cancel_pending() {
    probe = confirming = false;
    restore = restore || controlled;
    controlled = measuring = false;
    mission = survey = nullptr;
    ++generation;
    wake.notify_one();
}

void Research::revoke(const string &action) {
    cancel_pending();
    discard_pending(state);
    changed = true;
    state["frequency"] = 0;
    auto &profile = state["profile"];
    if (action == "delete" && profile.empty() && state.contains("archivedKey")) {
        profile = std::move(state["archivedKey"]);
        state.erase("archivedKey");
    }
    if (!profile.empty()) {
        profile["withdrawn"] = true;
        state["action"] = action;
    }
}

void Research::retire_archived_profile() {
    const auto &profile = state.at("profile");
    if (state.at("action") != "" || state.contains("archivedKey") ||
        field(profile, "withdrawn") != true || !has_credentials(profile) ||
        !std::ranges::contains(tables()["research"]["archivedVersions"], field(profile, "version")))
        return;

    // The retired study's deletion key must not occupy the current enrollment slot
    auto next = empty_state();
    next["archivedKey"] = {{"participant", profile.at("participant")},
                           {"secret", profile.at("secret")}};
    state = std::move(next);
    changed = true;
}

string Research::status(std::string_view result, std::string_view feedback) const {
    const auto &profile = state.at("profile");
    const auto &action = state.at("action");
    bool saved = participating(profile);
    bool verifying = confirming || action == "enroll" || action == "consent";
    bool online = available > std::time(nullptr);
    bool approved = false;
#ifdef HF_RESEARCH_APPROVED
    approved = thread.joinable();
#endif
    bool stats = saved && profile["statistics"] == true;
    bool surveys = saved && profile["surveys"] == true;
    bool muted = surveys && state["frequency"] == 0;
    bool active = approved && !verifying && action == "" && (stats || (surveys && !muted)) &&
                  (state["queue"].size() < capacity || !mission.is_null());
    std::ostringstream out;
    out << "approved=" << approved << " online=" << online
        << " invite=" << (approved && !probe && state["invited"] == false && profile.empty())
        << " participating=" << active << " statistics=" << stats
        << " experiments=" << (saved && profile["experiments"] == true)
        << " surveys=" << (surveys && !muted)
        << " frequency=" << (saved ? state["frequency"] : Json(0))
        << " pending=" << state["queue"].size() << " survey=" << !survey.is_null()
        << " restore=" << restore.load() << " key=" << !profile.empty()
        << " busy=" << (probe || confirming || action != "")
        << " archived=" << state.contains("archivedKey") << " adult=" << saved << " muted=" << muted
        << " verifying=" << verifying << " epoch=" << generation.load() << " " << result << "\n";
    if (!feedback.empty()) {
        out << feedback;
        return std::move(out).str();
    }
    if (!message.empty())
        out << message << " ";
    else if (online && profile.empty())
        out << "Enrollment is open.";
    if (verifying)
        out << "Preferences saved. Awaiting verification. Sharing is paused.";
    else if (action != "")
        out << (action == "delete" ? "Deletion requested." : "Withdrawal requested.");
    else if (approved && !profile.empty() && !saved) {
        if (!compatible_version(field(profile, "version")) ||
            field(state, "notice") != versions()["consent"])
            out << "The study changed. Renew consent before sharing again.";
        else
            out << "Participation withdrawn. You can still request deletion.";
    }
    if (!approved) {
#ifdef HF_RESEARCH_APPROVED
        out << "Local research storage is unavailable. You can still play offline.";
#else
        out << "This build is offline. Use the research-enabled player build to join.";
#endif
    }
    return std::move(out).str();
}

string Research::consent(int adult, int stats, int trials, int frequency, bool stopping) {
    const auto &profile = state.at("profile");
    bool first = profile.empty();
    if (adult != 1 || (stats != 0 && stats != 1) || (trials != 0 && trials != 1) ||
        (frequency != 0 && frequency != 1 && frequency != 5) ||
        (!stats && !frequency && (trials || first || !stopping)))
        return status("rejected=1", "Confirm your age and choose statistics or surveys.");
    if (!first && !participating(profile))
        return status("rejected=1", "Participation has stopped. Review Research in settings.");
    bool same =
        !first && profile["statistics"] == bool(stats) && profile["experiments"] == bool(trials);
    // Older players could silence prompts without revoking survey consent
    if (same && !stopping && state["frequency"] == frequency)
        return status("unchanged=1", "No changes to save.");
    same = same && profile["surveys"] == bool(frequency);
    if (same && state["frequency"] == frequency)
        return status("unchanged=1", "No changes to save.");
#ifndef HF_RESEARCH_APPROVED
    return status("rejected=1", "This build is offline.");
#else
    if (!thread.joinable() || confirming || state["action"] != "")
        return status("rejected=1", "Cannot change preferences now. Check your research status.");
    auto next = state;
    next["frequency"] = frequency;
    if (!same) {
        auto &updated = next["profile"];
        if (first) {
            updated["participant"] = random_hex(16);
            updated["secret"] = random_hex(32);
            updated["first"] = random_hex(1)[0] < '8' ? "A" : "B";
        }
        updated["previous"] = text(profile, "revision");
        updated["revision"] = random_hex(16);
        updated["version"] = versions();
        updated["adult"] = true;
        updated["statistics"] = bool(stats);
        updated["experiments"] = bool(trials);
        updated["surveys"] = frequency != 0;
        updated["withdrawn"] = false;
        next["notice"] = versions()["consent"];
        next["eligible"] = 0;
        next["action"] = first ? "enroll" : "consent";
        discard_pending(next);
    }
    if (!save_preferences(std::move(next)))
        return status("rejected=1", "Could not save research preferences. Check local storage.");
    if (!same) {
        cancel_pending();
        message.clear();
    } else {
        message = "Survey frequency saved.";
    }
    return status("saved=1");
#endif
}

void Research::submit(std::istream &in) {
    Json answers;
    bool any = false;
    for (const auto &question : tables()["research"]["questions"]) {
        int value;
        if (!(in >> value) || value < 0 || value > 6 ||
            (value == 6 && (question == "overall" || question == "immersion")))
            return;
        answers[question.get<string>()] = !value       ? Json(nullptr)
                                          : value == 6 ? Json("na")
                                                       : Json(value);
        any |= value > 0 && value < 6;
    }
    if (!any || state["queue"].size() >= capacity)
        return;
    survey["answers"] = std::move(answers);
    enqueue(std::exchange(survey, Json{}));
}

string Research::command(const string &request) {
    std::lock_guard lock(mutex);
    if (request == "research")
        return status();
    std::ispanstream in(request);
    string op;
    in >> op;
    auto &profile = state["profile"];
    if (op == "scored") {
        string result;
        int killed;
        if (in >> result && has(tables()["research"]["outcomes"], result)) {
            if (measuring && in >> killed && killed >= 0 && killed <= 512)
                metrics.swat_killed = killed;
            finish(result);
            measuring = false;
        }
    } else if (op == "check") {
#ifdef HF_RESEARCH_APPROVED
        if (thread.joinable() && !probe && !confirming && state["action"] == "") {
            probe = true;
            available = 0;
            message = "Checking availability...";
            wake.notify_one();
        } else if ((state["action"] == "enroll" || state["action"] == "consent") &&
                   state["retry"] > 0) {
            state["retry"] = 0;
            message.clear();
            save();
        }
#endif
    } else if (op == "decline" && profile.empty()) {
        auto next = state;
        next["invited"] = true;
        if (!thread.joinable() || !save_preferences(std::move(next)))
            return status("rejected=1", "Could not save your decision. Research is off.");
        return status("saved=1");
    } else if (op == "stopTrials" || op == "stopStats" || op == "stopSurveys") {
        if (participating(profile)) {
            bool stats = op != "stopStats" && profile["statistics"] == true;
            int frequency = op == "stopSurveys" ? 0 : state.at("frequency").get<int>();
            bool trials =
                op != "stopTrials" && profile["experiments"] == true && (stats || frequency);
            return consent(1, stats, trials, frequency, true);
        }
    } else if (op == "consent") {
        int adult, stats, trials, frequency;
        if (in >> adult >> stats >> trials >> frequency && (in >> std::ws).eof())
            return consent(adult, stats, trials, frequency);
        return status("rejected=1", "Could not read the selected permissions.");
    } else if (op == "withdraw" || op == "delete") {
        if (state["action"] != "delete")
            revoke(op);
        message.clear();
    } else if (op == "erase") {
        cancel_pending();
        state = empty_state();
        state["invited"] = true;
        save();
        message = "Local research data removed. The private key is gone.";
    } else if (op == "clear") {
        state["queue"].clear();
        if (mission.is_null()) {
            state.erase("inProgress");
            state.erase("checkpointAt");
        }
        if (!survey.is_null())
            survey["linked"] = false;
        message = "Pending submissions cleared.";
        save(true);
    } else if (op == "preview") {
        unsigned i = 0;
        in >> i;
        if (i < state["queue"].size())
            return state["queue"][i]["record"].dump(1);
        return "There are no pending submissions.";
    } else if ((op == "skip" || op == "never") && !survey.is_null()) {
        survey = nullptr;
        if (op == "never") {
            state["frequency"] = 0;
            save();
        }
    } else if (op == "submit" && !survey.is_null() && state["action"] == "" &&
               state["frequency"] != 0 && permitted(profile, survey)) {
        submit(in);
    } else if (op == "sample") {
        double now;
        int killed;
        if (measuring && in >> now >> killed && std::isfinite(now) && now >= metrics.last &&
            metrics.start >= 0) {
            if (killed >= 0 && killed <= 512)
                metrics.swat_killed = killed;
            metrics.last = now;
            if (!next_checkpoint)
                next_checkpoint = metrics.start + 5;
            if (now >= next_checkpoint) {
                state["inProgress"].update(metrics.summary());
                state["checkpointAt"] = std::time(nullptr);
                next_checkpoint = now + 5;
                save();
            }
        }
        return {};
    } else if (measuring &&
               (op == "move" || op == "rejected" || op == "exploration" || op == "stall")) {
        metrics.movement(op, in);
        return {};
    }
    return status();
}

void Research::process() {
    using namespace std::chrono_literals;
    std::unique_lock lock(mutex);
    for (;;) {
        try {
            auto now = std::time(nullptr);
            auto &queue = state.at("queue");
            while (!queue.empty()) {
                const auto &entry = queue.front();
                const auto &created = field(entry, "created");
                if (created.is_number_integer() && created >= now - expiry && created <= now &&
                    permitted(state["profile"], field(entry, "record")))
                    break;
                queue.erase(queue.begin());
                state["tries"] = state["retry"] = 0;
                changed = true;
            }
            if (mission.is_null() && state.contains("inProgress"))
                recover();
            if (changed) {
                persist(lock);
                if (!changed && std::exchange(confirming, false))
                    message = "Research preferences saved.";
                continue;
            }
            if (stopped)
                return;
            string action = text(state, "action");
            if (action.empty() && !queue.empty())
                action = text(queue.front()["record"], "kind");
#ifndef HF_RESEARCH_APPROVED
            action.clear();
#endif
            if (probe) {
                action = "protocol";
            } else if (action.empty() || state["retry"] > now) {
                if (action.empty() && queue.empty())
                    wake.wait(lock);
                else if (!action.empty())
                    wake.wait_until(lock, std::chrono::system_clock::from_time_t(
                                              state["retry"].get<std::time_t>()));
                else
                    wake.wait_for(lock, 60s);
                continue;
            }
            bool verifying = action == "enroll" || action == "consent";
            if (available <= now && (verifying || action == "mission" || action == "survey"))
                action = "protocol";
            const auto profile = state["profile"];
            Json body;
            bool upload = action == "mission" || action == "survey";
            if (upload)
                body = queue.front()["record"];
            else if (action != "protocol") {
                body = {{"participant", profile.at("participant")}};
                if (action == "enroll" || action == "consent") {
                    // A retry must match the original request even after a client upgrade
                    body.update(profile.at("version"));
                    for (auto key :
                         {"revision", "previous", "statistics", "experiments", "surveys"})
                        body[key] = profile.at(key);
                    body["adult"] = profile.at("adult");
                }
            }
            unsigned stamp = generation;
            sending = true;
            lock.unlock();
            auto response = send(action, profile, body, generation, stamp);
            sending = false;
            lock.lock();
            // Withdrawal or a change of consent invalidates replies in flight
            if (stamp != generation || stopped)
                continue;
            bool ok = response.status == 200 && field(response.body, "ok") == true;
            if (action == "protocol") {
                bool manual = std::exchange(probe, false);
                ok = ok && field(response.body, "version") == versions() &&
                     field(response.body, "months") == tables()["research"]["months"];
                available = ok ? now + 900 : 0;
                if (ok) {
                    message.clear();
                } else {
                    message = response.status == 200 ? "Study version mismatch. Check for updates."
                                                     : "Verification temporarily unavailable.";
                    if (!manual) {
                        state["retry"] = now + 60;
                        message += " Human Factor will try again later.";
                        changed = true;
                    }
                }
                continue;
            }
            auto &remaining = state["queue"];
            if (ok && (!upload || field(response.body, "id") == body["id"])) {
                if (upload)
                    remaining.erase(remaining.begin());
                else
                    state["action"] = "";
                confirming = action == "enroll" || action == "consent";
                message = upload ? "Submission received." : "";
                if (action == "delete") {
                    if (state.contains("archivedKey")) {
                        state["profile"].clear();
                        revoke("delete");
                    } else {
                        state = empty_state();
                        state["invited"] = true;
                        message = "Submitted records deleted.";
                    }
                }
                if (action == "withdraw") {
                    retire_archived_profile();
                    message = "Withdrawal confirmed.";
                }
                state["tries"] = state["retry"] = 0;
            } else {
                int tries = std::min(12, state["tries"].get<int>() + 1);
                state["tries"] = tries;
                state["retry"] = now + std::min(21600, 15 << tries);
                message = "Research service unavailable. Human Factor will try again later.";
                bool rejected =
                    response.status == 400 || response.status == 409 || response.status == 413;
                if (response.status == 401 || response.status == 403 || response.status == 410 ||
                    response.status == 426 || (rejected && !upload)) {
                    revoke("");
                    if (action == "enroll" && tries == 1) {
                        state["profile"] = Json::object();
                        available = 0;
                        message = "Enrollment rejected. Try again in Human Factor settings.";
                    } else if (action == "delete" || action == "withdraw")
                        message = "Request unconfirmed. Keep the local key and try again.";
                    else
                        message = "Sharing stopped. Check the consent version and your local key.";
                } else if (upload && (tries >= 12 || rejected)) {
                    remaining.erase(remaining.begin());
                    state["tries"] = state["retry"] = 0;
                    message = "Could not send this submission. Removed it from the queue.";
                }
            }
            changed = true;
        } catch (...) {
            sending = false;
            if (!lock.owns_lock())
                lock.lock();
            if (stopped)
                return;
            changed = true;
            message = "Could not save or send research data. Sharing paused.";
            wake.wait_for(lock, 60s);
        }
    }
}
} // namespace hf
