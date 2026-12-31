#include "research.hpp"
#include <spanstream>
#include <sstream>

namespace hf {
static constexpr size_t capacity = 24;
static constexpr int expiry = 30 * 86400;

static const Json &versions() {
    return tables()["research"]["version"];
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

static bool has_credentials(const Json &profile) {
    return text(profile, "participant").size() == 32 && text(profile, "secret").size() == 64 &&
           text(profile, "revision").size() == 32;
}

static bool participating(const Json &profile) {
    return field(profile, "withdrawn") == false && field(profile, "adult") == true &&
           field(profile, "version") == versions() && has_credentials(profile) &&
           field(profile, "statistics").is_boolean() && field(profile, "surveys").is_boolean() &&
           field(profile, "experiments").is_boolean();
}

static bool permitted(const Json &profile, const Json &record) {
    for (const auto &[key, value] : versions().items())
        if (field(record, key) != value)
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
            if (field(state, "action") != "" && (profile.empty() || (!removing && !updating))) {
                state["action"] = "";
                revoke("");
                message = "Unknown research request. Sharing has stopped.";
            } else if (removing) {
                if (not_withdrawn)
                    revoke(action);
            } else if (not_withdrawn && (field(profile, "version") != versions() ||
                                         field(state, "notice") != versions()["consent"])) {
                revoke("withdraw");
                message = "Terms changed. Participation has stopped.";
            } else if ((updating || not_withdrawn) && !participating(profile)) {
                revoke("");
                message = "Local consent is incomplete. Sharing has stopped.";
            }
            if (updating && !state["queue"].empty()) {
                state["queue"].clear();
                changed = true;
            }
            if (state.contains("inProgress")) {
                if (state["action"] == "" && text(state["inProgress"], "kind") == "mission" &&
                    permitted(profile, state["inProgress"]))
                    enqueue(state["inProgress"]);
                state.erase("inProgress");
                changed = true;
            }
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
        stopped = true;
        ++generation;
    }
    wake.notify_one();
    if (thread.joinable())
        thread.join();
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

Json Research::begin(const string &world, const Json &ordinary, bool compatible) {
    std::lock_guard lock(mutex);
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
        state["inProgress"] = header;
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

void Research::enqueue(Json record) {
    auto &queue = state["queue"];
    if (queue.size() >= capacity) {
        message = "Queue full. This submission was not saved.";
        return;
    }
    queue.push_back({{"created", std::time(nullptr)}, {"record", std::move(record)}});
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

void Research::cancel_pending() {
    probe = joining = confirming = false;
    restore = restore || controlled;
    controlled = measuring = false;
    mission = survey = nullptr;
    state.erase("inProgress");
    state["queue"].clear();
    state["invited"] = true;
    save(true);
}

void Research::revoke(const string &action) {
    cancel_pending();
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

string Research::status() const {
    const auto &profile = state.at("profile");
    bool active = !confirming && state["action"] == "" && participating(profile);
    auto flag = [&](const char *name) { return int(active && profile.value(name, false)); };
    bool online = available > std::time(nullptr);
    bool approved = false;
#ifdef HF_RESEARCH_APPROVED
    approved = thread.joinable();
#endif
    std::ostringstream out;
    out << "approved=" << approved << " online=" << online
        << " invite=" << (approved && !probe && state["invited"] == false && profile.empty())
        << " participating=" << active << " statistics=" << flag("statistics")
        << " experiments=" << flag("experiments") << " surveys=" << flag("surveys")
        << " frequency=" << state["frequency"] << " pending=" << state["queue"].size()
        << " survey=" << !survey.is_null() << " restore=" << restore.load()
        << " key=" << !profile.empty() << " busy=" << (probe || confirming || state["action"] != "")
        << " archived=" << state.contains("archivedKey") << "\n";
    if (!message.empty())
        out << message << " ";
    else if (online && profile.empty())
        out << "Enrollment is open.";
    if (state["action"] != "") {
        out << "Pending request (" << text(state, "action") << ").";
        if (!approved)
            out << " Use the research-enabled player build to send it.";
    } else if (!approved) {
#ifdef HF_RESEARCH_APPROVED
        out << "Local research storage is unavailable. You can still play offline.";
#else
        out << "This build is offline. Use the research-enabled player build to join.";
#endif
    } else if (!active && !profile.empty())
        out << "Sharing is off on this computer. You can still request deletion.";
    return std::move(out).str();
}

void Research::consent(int adult, int stats, int trials, int frequency) {
    auto &profile = state["profile"];
    if (probe || confirming || adult != 1 || (stats != 0 && stats != 1) ||
        (trials != 0 && trials != 1) || (frequency != 0 && frequency != 1 && frequency != 5) ||
        (trials && !stats && !frequency) || available <= std::time(nullptr) ||
        state["action"] != "" || (!profile.empty() && !participating(profile)))
        return;
    bool first = profile.empty();
    auto next = profile;
    if (first) {
        next["participant"] = random_hex(16);
        next["secret"] = random_hex(32);
        next["first"] = random_hex(1)[0] < '8' ? "A" : "B";
    }
    next["previous"] = text(profile, "revision");
    next["revision"] = random_hex(16);
    next["version"] = versions();
    next["adult"] = true;
    next["statistics"] = bool(stats);
    next["experiments"] = bool(trials);
    next["surveys"] = frequency != 0;
    next["withdrawn"] = false;
    cancel_pending();
    profile = std::move(next);
    state["notice"] = versions()["consent"];
    state["eligible"] = 0;
    state["frequency"] = frequency;
    state["action"] = first ? "enroll" : "consent";
    message.clear();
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
    } else if (op == "check" || request == "accept 1" || request == "join 1") {
#ifdef HF_RESEARCH_APPROVED
        if (thread.joinable() && !probe && !confirming && state["action"] == "" &&
            (op == "check" || (profile.empty() && (op == "join" || state["invited"] == false)))) {
            joining = op != "check";
            if (joining) {
                state["invited"] = true;
                save();
            }
            probe = true;
            available = 0;
            message = "Checking availability...";
            wake.notify_one();
        }
#endif
    } else if (op == "decline" && profile.empty() && !joining) {
        state["invited"] = true;
        save();
    } else if (op == "stopTrials" || op == "stopStats" || op == "stopSurveys") {
        if (!confirming && state["action"] == "" && participating(profile)) {
            auto next = profile;
            next["previous"] = profile.at("revision");
            next["revision"] = random_hex(16);
            if (op == "stopStats")
                next["statistics"] = false;
            if (op == "stopSurveys") {
                next["surveys"] = false;
                state["frequency"] = 0;
            }
            if (op == "stopTrials" || (next["statistics"] == false && state["frequency"] == 0))
                next["experiments"] = false;
            cancel_pending();
            profile = std::move(next);
            state["action"] = "consent";
            message.clear();
        }
    } else if (op == "consent") {
        int adult, stats, trials, frequency;
        if (in >> adult >> stats >> trials >> frequency)
            consent(adult, stats, trials, frequency);
    } else if (op == "withdraw" || op == "delete") {
        if (state["action"] != "delete")
            revoke(op);
        message.clear();
    } else if (op == "erase") {
        cancel_pending();
        state = empty_state();
        state["invited"] = true;
        message = "Local research data removed. The private key is gone.";
    } else if (op == "clear") {
        state["queue"].clear();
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
    } else if (op == "skip" || op == "never") {
        survey = nullptr;
        if (op == "never") {
            state["frequency"] = 0;
            save();
        }
    } else if (op == "submit" && !survey.is_null()) {
        submit(in);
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
                if (created.is_number_integer() && created >= now - expiry &&
                    permitted(state["profile"], field(entry, "record")))
                    break;
                queue.erase(queue.begin());
                state["tries"] = state["retry"] = 0;
                changed = true;
            }
            if (changed) {
                auto copy = state;
                changed = false;
                lock.unlock();
                store_private(file, copy);
                lock.lock();
                if (changed)
                    continue;
                if (std::exchange(confirming, false))
                    message = "Research preferences saved.";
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
                else
                    wake.wait_for(lock, 60s);
                continue;
            }
            const auto profile = state["profile"];
            Json body;
            bool upload = action == "mission" || action == "survey";
            if (upload)
                body = queue.front()["record"];
            else if (action != "protocol") {
                body = {{"participant", profile.at("participant")}};
                if (action == "enroll" || action == "consent") {
                    body.update(versions());
                    for (auto key :
                         {"revision", "previous", "statistics", "experiments", "surveys"})
                        body[key] = profile.at(key);
                    body["adult"] = profile.at("adult");
                }
            }
            unsigned stamp = generation;
            lock.unlock();
            auto response = send(action, profile, body, generation, stamp);
            lock.lock();
            // Withdrawal or a change of consent invalidates replies in flight
            if (stamp != generation || stopped)
                continue;
            bool ok = response.status == 200 && field(response.body, "ok") == true;
            if (action == "protocol") {
                probe = false;
                const bool accepted = std::exchange(joining, false);
                ok = ok && field(response.body, "version") == versions() &&
                     field(response.body, "months") == tables()["research"]["months"];
                available = ok ? now + 900 : 0;
                message = ok ? "" : "Research unavailable. Try again in Human Factor settings.";
                if (accepted && ok && state["profile"].empty())
                    consent(1, 1, 0, 0);
                continue;
            }
            if (ok && (!upload || field(response.body, "id") == body["id"])) {
                if (upload)
                    queue.erase(queue.begin());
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
                    queue.erase(queue.begin());
                    state["tries"] = state["retry"] = 0;
                    message = "Could not send this submission. Removed it from the queue.";
                }
            }
            changed = true;
        } catch (...) {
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
