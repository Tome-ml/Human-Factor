#include "research.hpp"
#include <chrono>
#include <ctime>
#include <fstream>
#include <iostream>
#include <source_location>
#include <stdexcept>

using namespace hf;
using namespace std::chrono_literals;
namespace fs = std::filesystem;
static std::atomic_int calls, submissions;
static std::atomic_bool offline, reject_update, reject_join, outdated, hold_join;
static std::atomic_int enrollments, deletions;

static void require(bool condition, std::source_location loc = std::source_location::current()) {
    if (!condition)
        throw std::runtime_error("study invariant at line " + std::to_string(loc.line()));
}

static Reply synthetic(const string &route, const Json &, const Json &body,
                       const std::atomic_uint &, unsigned) {
    ++calls;
    if (offline)
        return {};
    if (reject_update && (route == "consent" || route == "delete"))
        return {409, {}};
    auto &schema = tables()["research"];
    if (route == "protocol" && outdated)
        return {200,
                {{"ok", true},
                 {"version", schema["archivedVersions"][0]},
                 {"months", schema["months"]}}};
    if (route == "enroll") {
        ++enrollments;
        require(body.at("adult") == true);
        if (reject_join)
            return {400, {}};
        for (int i = 0; i < 3000 && hold_join; ++i)
            std::this_thread::sleep_for(1ms);
    }
    if (route == "mission" || route == "survey")
        ++submissions;
    if (route == "delete")
        ++deletions;
    return {200,
            {{"ok", true},
             {"id", text(body, "id")},
             {"version", schema["version"]},
             {"months", schema["months"]}}};
}

static void wait_for(Research &study, std::string_view flag) {
    for (int i = 0; i < 250; ++i) {
        if (study.command("research").contains(flag))
            return;
        std::this_thread::sleep_for(10ms);
    }
    throw std::runtime_error(string(flag));
}

static Json check_settings(const fs::path &root) {
    Settings temporary;
    temporary.load({});
    temporary.edit("set mode 2");
    require(temporary.edit("apply").contains("Changes last until you quit"));
    require(temporary.values()["mode"] == 2 && !temporary.dirty);
    require(tables()["research"]["version"]["mod"] == HF_VERSION);
    require(tables()["research"]["version"]["semblance"] == HF_SEMBLANCE_VERSION);
    auto source = root / "autonomy.txt";
    atomic_write(source, "assisted\r\n");
    Settings settings;
    settings.load(root);
    require(settings.values()["mode"] == 1);
    settings.edit("set variation 4");
    require(settings.edit("reset General").contains("preset=0"));
    settings.edit("set aggression 4");
    require(settings.edit("reset General").contains("aggression=4"));
    require(settings.edit("get").contains("preset=4"));
    auto preset = settings.edit("set preset 1");
    require(preset.contains("aggression=2") && preset.contains("stress=3"));
    require(preset.contains("mode=1"));
    settings.edit("set preset 4");
    require(settings.edit("apply").contains("aggression=4"));
    atomic_write(root / "gameplay.json", settings.document().dump());
    atomic_write(source, "autonomous");
    Settings restored;
    restored.load(root);
    require(restored.document() == settings.document());
    require(restored.edit("reset SWAT").contains("mode=0"));
    restored.edit("cancel");
    require(restored.values()["mode"] == 1);
    restored.edit("reset all");
    restored.edit("apply");
    require(restored.values() == defaults());
    atomic_write(root / "gameplay.json", "{");
    restored.load(root);
    require(!restored.notice.empty() && restored.values() == defaults());
    return settings.values();
}

static void announcement(const fs::path &root, const Json &ordinary, const string &world) {
    const auto file = fs::path("Research") / "state.bin";
    {
        Research study(synthetic);
        study.open(root);
        require(study.command("research").contains("invite=1") && !calls);
        require(study.command("accept 0").contains("key=0") && !calls);
        require(study.command("decline").contains("invite=0"));
    }
    {
        Research study(synthetic);
        study.open(root);
        require(study.command("accept 1").contains("invite=0") && !calls);
        require(study.begin(world, ordinary, true) == ordinary && !study.running());
        require(read_private(root / file)["profile"].empty());
    }
    for (auto reason : {"offline", "outdated", "rejected"}) {
        Research study(synthetic);
        study.open(root / reason);
        offline = string(reason) == "offline";
        outdated = string(reason) == "outdated";
        reject_join = string(reason) == "rejected";
        require(study.command("accept 1").contains("busy=1"));
        wait_for(study, reject_join ? "Enrollment rejected" : "Research unavailable");
        require(study.command("research").contains("key=0 busy=0"));
        study.begin(world, ordinary, true);
        require(!study.running() && !study.measuring);
        offline = outdated = reject_join = false;
        study.command("check");
        wait_for(study, "online=1");
    }
    require(enrollments == 1);
    const auto accepted = root / "accepted";
    {
        Research study(synthetic);
        study.open(accepted);
        hold_join = true;
        study.command("accept 1");
        study.command("accept 1");
        wait_for(study, "key=1 busy=1");
        const auto pending = study.command("research");
        study.begin(world, ordinary, true);
        hold_join = false;
        require(pending.contains("participating=0") && !study.running());
        wait_for(study, "Research preferences saved.");
        require(enrollments == 2);
        require(study.command("research").contains("statistics=1 experiments=0 surveys=0"));
        require(study.command("scored failed").contains("pending=0") && !submissions);
    }
    {
        Research study(synthetic);
        study.open(accepted);
        require(study.command("research").contains("invite=0 participating=1"));
        require(study.begin(world, ordinary, true) == ordinary);
        require(study.measuring && !study.controlled);
        study.metrics.observe({{"event", "character"},
                               {"seq", 1},
                               {"gameSeconds", 0},
                               {"role", "suspect"},
                               {"id", 1}});
        require(study.command("scored completed").contains("survey=0"));
        wait_for(study, "Submission received.");
        require(submissions == 1);
        study.command("withdraw");
        wait_for(study, "Withdrawal confirmed.");
    }
    {
        Research study(synthetic);
        study.open(accepted);
        require(study.command("research").contains("invite=0 participating=0"));
        require(study.command("join 1").contains("busy=0"));
    }
    atomic_write(accepted / file, "damaged");
    Research broken(synthetic);
    broken.open(accepted);
    require(broken.command("research").contains("invite=0 participating=0"));
    require(broken.command("accept 1").contains("unreadable"));
    calls = submissions = 0;
}

static void exercise(const fs::path &root) {
    auto ordinary = check_settings(root);
    string world = "ron_gas_barricadedsuspects_core";
    announcement(root / "announcement", ordinary, world);
    {
        Research study(synthetic);
        study.open({});
        auto status = study.command("check");
        require(status.contains("approved=0 online=0"));
        require(status.contains("storage is unavailable") && !calls);
    }
    {
        Research study(synthetic);
        study.open(root);
        require(study.begin(world, ordinary, true) == ordinary && !study.running());
        require(study.command("research").contains("participating=0") && !calls);
        require(study.command("consent 1 1 0 1").contains("key=0") && !calls);
        study.command("check");
        wait_for(study, "online=1");
        require(study.command("research").contains("invite=1"));
        require(study.command("research").contains("Enrollment is open.") && calls == 1);
        study.command("decline");
        study.command("consent 0 1 1 1");
        require(study.command("research").contains("participating=0"));
    }
    {
        Research study(synthetic);
        study.open(root / "survey-only");
        study.command("check");
        wait_for(study, "online=1");
        study.command("consent 1 0 1 1");
        wait_for(study, "busy=0");
        study.begin(world, ordinary, true);
        require(study.controlled);
        offline = true;
        require(study.command("scored completed").contains("survey=1"));
        require(study.command("submit 0 0 0 4 0").contains("pending=1"));
        auto stopped = study.command("stopSurveys");
        require(stopped.contains("statistics=0 experiments=0 surveys=0 frequency=0 pending=0"));
        require(study.restore && !study.running());
    }
    offline = false;
    {
        Research study(synthetic);
        study.open(root);
        study.command("check");
        wait_for(study, "online=1");
        require(study.command("research").contains("invite=0"));
        study.command("consent 1 0 0 1");
        wait_for(study, "busy=0");
        require(!study.running());
        require(study.begin(world, ordinary, true) == ordinary && !study.measuring &&
                study.running());
        offline = true;
        require(study.command("scored failed").contains("survey=1"));
        require(study.command("submit 0 0 0 0 0").contains("survey=1"));
        study.command("submit 6 0 3 0 4");
        require(study.command("scored failed").contains("survey=0"));
        auto only = Json::parse(study.command("preview 0"));
        require(only["semblance"] == HF_SEMBLANCE_VERSION);
        require(!only.contains("counts") && !only.contains("map") && !only["linked"] &&
                only["answers"]["suspect"] == "na" && only["answers"]["civilian"].is_null());
        study.end();
        study.command("clear");
        offline = false;
        study.command("consent 1 1 1 5");
        wait_for(study, "busy=0");
        study.begin(world, ordinary, true);
        auto reduced = study.command("stopStats");
        require(reduced.contains("participating=0 statistics=0"));
        require(study.restore && !study.running() && !study.measuring);
        wait_for(study, "busy=0");
        require(
            study.command("research").contains("statistics=0 experiments=1 surveys=1 frequency=5"));
        reduced = study.command("stopTrials");
        require(reduced.contains("participating=0 statistics=0 experiments=0"));
        wait_for(study, "busy=0");
        require(
            study.command("research").contains("statistics=0 experiments=0 surveys=1 frequency=5"));
        study.command("consent 1 1 1 5");
        wait_for(study, "busy=0");
        require(!study.running());
        auto a = study.begin(world, ordinary, true);
        require(study.controlled && study.measuring && a["mode"] == 0);
        study.command("scored unknown");
        require(study.running() && study.measuring);
        Json actor = {{"role", "suspect"}, {"id", 1}};
        actor.update({{"event", "character"}, {"seq", 1}, {"gameSeconds", 0}});
        study.metrics.observe(actor);
        actor.update({{"event", "encounter"}, {"seq", 2}, {"gameSeconds", 1}});
        study.metrics.observe(actor);
        actor.update({{"event", "nativeResponse"},
                      {"seq", 3},
                      {"gameSeconds", 2},
                      {"expression", "cooperation"}});
        study.metrics.observe(actor);
        study.command("move");
        study.command("rejected");
        study.command("exploration");
        study.command("stall restored 1.5");
        offline = true;
        require(study.command("scored completed").contains("survey=0"));
        auto doc = Json::parse(study.command("preview 0"));
        require(doc["semblance"] == HF_SEMBLANCE_VERSION);
        require(doc["intervals"]["suspectCooperation"] == Json::array({1, 1000}));
        const auto &counts = doc["counts"];
        require(counts["moves"] == 2 && counts["rejectedMoves"] == 1);
        require(counts["explorations"] == 1 && counts["stalls"] == 1);
        require(counts["recoveries"] == 1 && counts["restoredProgress"] == 1);
        require(doc["intervals"]["stall"] == Json::array({1, 1500}));
        study.end();
        require(study.metrics.actors.empty() && study.metrics.counts.empty());
        auto b = study.begin(world, ordinary, true);
        require(a["learning"] != b["learning"]);
        a["learning"] = b["learning"];
        require(a == b);
        study.end();
        auto empty = Json::parse(study.command("preview 1"));
        require(empty["deviation"] == "gap" && empty["durationMs"].is_null() &&
                empty["counts"].is_null());
        for (int i = 0; i < 3; ++i) {
            study.begin(world, ordinary, true);
            study.command("scored completed");
            study.command("skip");
            study.end();
        }
        study.begin(world, ordinary, true);
        require(study.command("scored failed").contains("survey=1"));
        require(study.command("never").contains("frequency=0"));
        study.end();
        for (int i = 0; i < 35; ++i) {
            study.begin(world, ordinary, true);
            study.end();
        }
        require(study.command("research").contains("pending=24"));
        study.command("clear");
        study.begin(world, ordinary, true);
    }
    auto file = fs::path("Research") / "state.bin";
    auto saved = read_private(root / file);
    {
        auto previous = saved;
        previous["profile"]["version"] = tables()["research"]["archivedVersions"][0];
        previous["profile"].erase("adult");
        previous["inProgress"].update(previous["profile"]["version"]);
        previous["queue"].push_back(
            {{"created", std::time(nullptr)}, {"record", previous["inProgress"]}});
        store_private(root / "previous" / file, previous);
        offline = false;
        {
            Research study(synthetic);
            study.open(root / "previous");
            wait_for(study, "Withdrawal confirmed.");
            auto status = study.command("research");
            require(status.contains("invite=1 participating=0") && status.contains("pending=0"));
            require(status.contains("key=0 busy=0 archived=1"));
            study.command("accept 1");
            wait_for(study, "Research preferences saved.");
            require(study.command("research").contains("statistics=1 experiments=0 surveys=0"));
        }
        auto fresh = read_private(root / "previous" / file);
        require(fresh.at("profile").at("participant") != previous["profile"]["participant"]);
        require(fresh.at("profile").at("adult") == true);
        require(fresh.at("profile").at("previous") == "");
        require(fresh.at("archivedKey").at("secret") == previous["profile"]["secret"]);
        {
            Research study(synthetic);
            study.open(root / "previous");
            auto before = deletions.load();
            study.command("delete");
            wait_for(study, "Submitted records deleted.");
            require(deletions == before + 2 && study.command("research").contains("archived=0"));
        }

        // A prior build persisted a completed withdrawal with the invitation already dismissed
        previous["profile"]["withdrawn"] = true;
        previous["invited"] = true;
        previous["action"] = "";
        previous["queue"].clear();
        previous.erase("inProgress");
        store_private(root / "retired" / file, previous);
        {
            auto before = calls.load();
            Research study(synthetic);
            study.open(root / "retired");
            require(study.command("research").contains("invite=1 participating=0"));
            require(!study.running() && study.command("decline").contains("invite=0"));
            require(calls == before);
        }
        {
            Research study(synthetic);
            study.open(root / "retired");
            require(study.command("research").contains("invite=0 participating=0"));
            require(study.command("join 0").contains("busy=0"));
            require(study.command("join 1").contains("busy=1"));
            wait_for(study, "Research preferences saved.");
            require(study.command("research").contains("participating=1 statistics=1"));
        }
        previous["action"] = "delete";
        store_private(root / "deleting" / file, previous);
        offline = true;
        Research deleting(synthetic);
        deleting.open(root / "deleting");
        require(deleting.command("join 1").contains("invite=0 participating=0"));
        require(deleting.command("research").contains("key=1 busy=1 archived=0"));
    }
    for (auto permission : {"statistics", "experiments"}) {
        auto restricted = root / permission;
        auto denied = saved;
        denied["profile"][permission] = false;
        denied["queue"].push_back(
            {{"created", std::time(nullptr)}, {"record", saved["inProgress"]}});
        store_private(restricted / file, denied);
        Research study(synthetic);
        offline = false;
        study.open(restricted);
        wait_for(study, "pending=0");
        require(submissions == 0);
        offline = true;
    }
    auto incomplete = root / "incomplete";
    saved["profile"].erase("withdrawn");
    store_private(incomplete / file, saved);
    {
        Research study(synthetic);
        study.open(incomplete);
        require(study.command("research").contains("participating=0"));
        require(study.command("research").contains("pending=0"));
        require(study.begin(world, ordinary, true) == ordinary && !study.running());
    }
    {
        Research study(synthetic);
        study.open(root);
        require(Json::parse(study.command("preview 0"))["deviation"] == "shutdown");
        study.command("withdraw");
        require(study.command("research").contains("pending=0"));
        require(study.begin(world, ordinary, true) == ordinary && !study.controlled);
        offline = false;
        study.command("delete");
        wait_for(study, "key=0");
    }
    {
        Research study(synthetic);
        study.open(root);
        study.command("check");
        wait_for(study, "online=1");
        study.command("consent 1 1 0 0");
        wait_for(study, "busy=0");
        reject_update = true;
        study.command("stopStats");
        wait_for(study, "busy=0");
        require(study.command("research").contains("participating=0"));
        require(study.command("research").contains("key=1"));
        study.command("delete");
        wait_for(study, "Request unconfirmed");
        require(study.command("research").contains("busy=0"));
        require(study.command("research").contains("key=1"));
    }
    require(submissions == 0);
}

int main() {
    auto root = fs::temp_directory_path() / ("hf-fixtures-" + random_hex(12));
    try {
        exercise(root);
        fs::remove_all(root);
    } catch (const std::exception &e) {
        std::cerr << e.what() << '\n';
        fs::remove_all(root);
        return 1;
    }
}
