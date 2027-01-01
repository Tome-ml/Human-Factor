#include "research.hpp"
#include <chrono>
#include <ctime>
#include <fstream>
#include <iostream>
#include <process.h>
#include <source_location>
#include <stdexcept>
#include <windows.h>

using namespace hf;
using namespace std::chrono_literals;
namespace fs = std::filesystem;
static std::atomic_int calls, submissions;
static std::atomic_bool offline, reject_update, reject_join, outdated, hold_join;
static std::atomic_int enrollments, deletions;
static std::atomic_bool hold_upload, fail_upload;

static void require(bool condition, std::source_location loc = std::source_location::current()) {
    if (!condition)
        throw std::runtime_error("study invariant at line " + std::to_string(loc.line()));
}

static Reply synthetic(const string &route, const Json &profile, const Json &body,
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
        require(body.at("mod") == profile.at("version").at("mod"));
        if (reject_join)
            return {400, {}};
        for (int i = 0; i < 3000 && hold_join; ++i)
            std::this_thread::sleep_for(1ms);
    }
    if (route == "mission" || route == "survey") {
        if (fail_upload)
            return {};
        ++submissions;
        for (int i = 0; i < 3000 && hold_upload; ++i)
            std::this_thread::sleep_for(1ms);
    }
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
    temporary.edit("set redTeam 3");
    require(temporary.edit("apply").contains("Changes last until you quit"));
    require(temporary.values()["redTeam"] == 3 && !temporary.dirty);
    require(tables()["research"]["version"]["mod"] == HF_VERSION);
    require(tables()["research"]["version"]["semblance"] == HF_SEMBLANCE_VERSION);
    auto source = root / "autonomy.txt";
    atomic_write(source, "assisted\r\n");
    Settings settings;
    settings.load(root);
    require(settings.values()["doorPolicy"] == 0);
    require(settings.values()["redTeam"] == 0 && settings.values()["blueTeam"] == 0);
    settings.edit("set variation 4");
    require(settings.edit("reset General").contains("preset=0"));
    settings.edit("set aggression 4");
    require(settings.edit("reset General").contains("aggression=4"));
    require(settings.edit("get").contains("preset=4"));
    auto preset = settings.edit("set preset 1");
    require(preset.contains("aggression=2") && preset.contains("stress=3"));
    require(preset.contains("redTeam=0") && preset.contains("blueTeam=0"));
    settings.edit("set preset 4");
    require(settings.edit("apply").contains("aggression=4"));
    atomic_write(root / "gameplay.json", settings.document().dump());
    atomic_write(source, "autonomous");
    Settings restored;
    restored.load(root);
    require(restored.document() == settings.document());
    auto saved = restored.document();
    for (int red = 0; red <= 3; ++red) {
        for (int blue = 0; blue <= 3; ++blue) {
            restored.edit("set redTeam " + std::to_string(red));
            restored.edit("set blueTeam " + std::to_string(blue));
            restored.edit("set preset 2");
            restored.edit("set preset 4");
            restored.edit("apply");
            atomic_write(root / "gameplay.json", restored.document().dump());
            restored.load(root);
            require(restored.values()["redTeam"] == red && restored.values()["blueTeam"] == blue);
            require(restored.values()["aggression"] == 4 &&
                    restored.document()["custom"] == saved["custom"]);
            restored.edit("reset SWAT");
            restored.edit("cancel");
            require(restored.edit("get").contains("dirty=0"));
        }
    }
    auto split = saved;
    split["version"] = 2;
    for (auto key : {"values", "custom"})
        split[key].erase("doorPolicy");
    atomic_write(root / "gameplay.json", split.dump());
    restored.load(root);
    require(restored.dirty && restored.document() == saved);
    for (int policy = 0; policy <= 2; ++policy) {
        restored.edit("set doorPolicy " + std::to_string(policy));
        restored.edit("set preset 1");
        restored.edit("set preset 4");
        restored.edit("apply");
        atomic_write(root / "gameplay.json", restored.document().dump());
        restored.load(root);
        require(restored.values()["doorPolicy"] == policy && !restored.dirty);
    }
    for (auto [mode, role] : {std::pair{0, 2}, {1, 0}, {2, 3}}) {
        auto legacy = saved;
        legacy["version"] = 1;
        for (auto key : {"values", "custom"}) {
            auto &values = legacy[key];
            values.erase("redTeam");
            values.erase("blueTeam");
            values.erase("doorPolicy");
            values.update({{"mode", mode},
                           {"explore", 0},
                           {"restrain", 0},
                           {"collect", 0},
                           {"navigation", 0},
                           {"spacing", 4},
                           {"initiative", 1}});
        }
        atomic_write(root / "gameplay.json", legacy.dump());
        restored.load(root);
        require(restored.dirty && restored.document()["version"] == 3);
        for (auto key : {"values", "custom"}) {
            auto expected = legacy[key];
            expected.erase("mode");
            expected["doorPolicy"] = 0;
            expected["redTeam"] = expected["blueTeam"] = role;
            require(restored.document()[key] == expected);
        }
        atomic_write(root / "gameplay.json", restored.document().dump());
        restored.load(root);
        require(!restored.dirty && restored.values()["explore"] == 0);
        legacy["values"]["redTeam"] = 1;
        atomic_write(root / "gameplay.json", legacy.dump());
        restored.load(root);
        require(!restored.dirty && !restored.notice.empty());
    }
    auto previous = saved;
    previous["values"] = defaults();
    previous["values"].update({{"preset", 1}, {"enabled", 0}, {"redTeam", 0}, {"collect", 0}});
    atomic_write(root / "gameplay.json", previous.dump());
    restored.load(root);
    require(restored.dirty && restored.values()["reaction"] == 3 &&
            restored.values()["panic"] == 3);
    require(restored.values()["enabled"] == 0 && restored.values()["redTeam"] == 0 &&
            restored.values()["collect"] == 0 && restored.document()["custom"] == saved["custom"]);
    restored.edit("set preset 4");
    restored.edit("apply");
    require(restored.values()["aggression"] == 4 && restored.values()["collect"] == 0);
    atomic_write(root / "gameplay.json", saved.dump());
    restored.load(root);
    for (auto &[key, rule] : tables()["gameplay"]["controls"].items()) {
        string category = rule[2];
        int value = rule[0] == rule[1] ? 0 : rule[1].get<int>();
        auto command = "set " + key + " " + std::to_string(value);
        restored.edit("reset all");
        restored.edit(command);
        require(restored.document() == saved);
        restored.edit("cancel");
        require(restored.edit("get").contains("dirty=0") && restored.document() == saved);
        restored.edit("reset all");
        restored.edit(command);
        restored.edit("apply");
        require(restored.values()[key] == value);
        atomic_write(root / "gameplay.json", restored.document().dump());
        Settings restart;
        restart.load(root);
        require(restart.document() == restored.document());
        restart.edit("reset " + category);
        restart.edit("apply");
        require(restart.values()[key] == rule[0]);
        require(restart.edit("set " + key + " 99").empty());
        atomic_write(root / "gameplay.json", saved.dump());
        restored.load(root);
    }
    require(restored.edit("reset SWAT").contains("redTeam=1"));
    restored.edit("cancel");
    require(restored.values()["redTeam"] == 0);
    restored.edit("reset all");
    restored.edit("apply");
    require(restored.values() == defaults());
    restored.edit("set redTeam 3");
    restored.edit("apply");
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
        const auto folder = root / reason;
        offline = string(reason) == "offline";
        outdated = string(reason) == "outdated";
        reject_join = string(reason) == "rejected";
        {
            Research study(synthetic);
            study.open(folder);
            require(study.command("consent 1 1 0 0").contains("saved=1"));
            wait_for(study, reject_join ? "Enrollment rejected" : "will try again");
            auto status = study.command("research");
            require(status.contains(reject_join ? "key=0 busy=0" : "key=1 busy=1"));
            require(status.contains(reject_join ? "statistics=0" : "statistics=1"));
            study.begin(world, ordinary, true);
            require(!study.running() && !study.measuring);
        }
        offline = outdated = reject_join = false;
        if (string(reason) != "rejected") {
            auto retry = read_private(folder / file);
            require(retry["action"] == "enroll");
            retry["retry"] = 0;
            retry["profile"]["version"] = tables()["research"]["compatibleVersions"][0];
            store_private(folder / file, retry);
            {
                Research study(synthetic);
                study.open(folder);
                wait_for(study, "participating=1 statistics=1");
                require(study.command("consent 1 1 0 0").contains("unchanged=1"));
            }
            require(read_private(folder / file)["profile"] == retry["profile"]);
        }
    }
    require(enrollments == 3);
    const auto accepted = root / "accepted";
    {
        Research study(synthetic);
        study.open(accepted);
        hold_join = true;
        require(study.command("consent 1 1 0 0").contains("saved=1"));
        require(study.command("consent 1 1 0 0").contains("unchanged=1"));
        wait_for(study, "key=1 busy=1");
        const auto pending = study.command("research");
        study.begin(world, ordinary, true);
        hold_join = false;
        require(pending.contains("participating=0") && !study.running());
        wait_for(study, "Research preferences saved.");
        require(enrollments == 4);
        require(pending.contains("statistics=1 experiments=0 surveys=0 frequency=0"));
        require(pending.contains("adult=1") && pending.contains("verifying=1"));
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
    {
        Research study(synthetic);
        study.open(root / "revoked");
        auto before = enrollments.load();
        hold_join = true;
        study.command("consent 1 1 1 5");
        for (int i = 0; i < 250 && before == enrollments; ++i)
            std::this_thread::sleep_for(10ms);
        require(enrollments == before + 1);
        require(study.command("withdraw").contains("adult=0"));
        hold_join = false;
        wait_for(study, "Withdrawal confirmed.");
        require(study.command("research").contains("participating=0 statistics=0"));
        study.begin(world, ordinary, true);
        require(!study.running() && !study.controlled);
    }
    atomic_write(accepted / file, "damaged");
    Research broken(synthetic);
    broken.open(accepted);
    require(broken.command("research").contains("invite=0 participating=0"));
    require(broken.command("accept 1").contains("unreadable"));
    calls = submissions = 0;
}

static const auto file = fs::path("Research") / "state.bin";
static const string world = "ron_gas_barricadedsuspects_core";

static void preferences(const fs::path &root, const Json &ordinary) {
    const auto path = root / file;
    {
        Research study(synthetic);
        study.open(root);
        auto initial = study.command("research");
        require(initial.contains("adult=0") && initial.contains("invite=1"));
        require(initial.contains("statistics=0 experiments=0 surveys=0 frequency=0"));
        study.begin(world, ordinary, true);
        require(!study.running());
        study.command("consent 1 1 1 5");
        wait_for(study, "participating=1");
    }
    auto saved = read_private(path);
    saved["profile"]["version"] = tables()["research"]["compatibleVersions"].back();
    saved["eligible"] = 4;
    saved["position"] = 7;
    store_private(path, saved);
    {
        Research study(synthetic);
        study.open(root);
        auto status = study.command("research");
        require(status.contains("adult=1") && status.contains("participating=1"));
        require(status.contains("statistics=1 experiments=1 surveys=1 frequency=5"));
        auto count = calls.load();
        study.begin(world, ordinary, true);
        study.metrics.observe({{"event", "snapshot"}, {"seq", 1}, {"gameSeconds", 0}});
        study.command("sample 5 0");
        for (int i = 0; i < 250; ++i) {
            if (field(field(read_private(path), "inProgress"), "durationMs") == 5000)
                break;
            std::this_thread::sleep_for(10ms);
        }
        auto checkpoint = read_private(path);
        require(checkpoint.at("inProgress").at("mod") == HF_VERSION);
        require(checkpoint["position"] == 8 && checkpoint.at("inProgress")["durationMs"] == 5000);
        require(study.command("consent 1 1 1 5").contains("unchanged=1"));
        require(study.running() && study.measuring && study.controlled && !study.restore);
        require(count == calls && read_private(path) == checkpoint);
        auto blocked = path;
        blocked += ".tmp";
        fs::create_directory(blocked);
        require(study.command("consent 1 0 0 1").contains("rejected=1"));
        require(study.running() && study.measuring && read_private(path) == checkpoint);
        fs::remove(blocked);
        hold_upload = true;
        require(study.command("scored completed").contains("survey=1"));
        for (int i = 0; i < 250 && !submissions; ++i)
            std::this_thread::sleep_for(10ms);
        require(submissions == 1);
        auto row = study.command("preview 0");
        count = calls.load();
        require(study.command("consent 1 1 1 5").contains("unchanged=1"));
        require(study.command("consent 1 1 1 1").contains("saved=1"));
        require(study.command("preview 0") == row && count == calls);
        require(read_private(path)["profile"] == saved["profile"]);
        require(study.command("skip").contains("pending=1 survey=0"));
        study.begin(world, ordinary, true);
        require(study.controlled && study.measuring);
        auto revised = study.command("consent 1 0 0 1");
        require(revised.contains("pending=0") && revised.contains("verifying=1"));
        require(!study.measuring && !study.running() && study.restore);
        auto next = read_private(path);
        require(!next.contains("inProgress") && next.at("queue").empty());
        require(next["profile"]["participant"] == saved["profile"]["participant"]);
        require(next["profile"]["previous"] == saved["profile"]["revision"]);
        require(next["profile"]["revision"] != saved["profile"]["revision"]);
        hold_upload = false;
        wait_for(study, "participating=1 statistics=0");
        require(submissions == 1 && !study.running());
    }
    submissions = 0;
    for (auto key : {"first", "adult", "revision", "participant", "secret", "statistics"}) {
        auto invalid = saved;
        invalid["profile"][key] = "invalid";
        store_private(path, invalid);
        Research study(synthetic);
        study.open(root);
        require(study.command("research").contains("adult=0"));
        study.begin(world, ordinary, true);
        require(!study.running());
    }
    saved["frequency"] = 2;
    store_private(path, saved);
    Research study(synthetic);
    study.open(root);
    require(study.command("research").contains("participating=0"));
}

static void crash_after_checkpoint(const fs::path &root) {
    Research study(synthetic);
    study.open(root);
    study.begin(world, defaults(), true);
    require(study.measuring);
    study.metrics.observe({{"event", "snapshot"}, {"seq", 1}, {"gameSeconds", 2}});
    study.metrics.observe(
        {{"event", "character"}, {"seq", 2}, {"gameSeconds", 3}, {"id", 1}, {"role", "civilian"}});
    study.metrics.observe(
        {{"event", "encounter"}, {"seq", 3}, {"gameSeconds", 4}, {"id", 1}, {"role", "civilian"}});
    study.metrics.observe(
        {{"event", "settled"}, {"seq", 4}, {"gameSeconds", 5}, {"id", 1}, {"role", "civilian"}});
    study.metrics.counts["forecasts"] = 1;
    study.metrics.resolved(.7, true, false);
    study.command("move");
    study.command("stall restored 1");
    study.command("sample 7 1");
    for (int i = 0; i < 250; ++i) {
        auto doc = read_private(root / file);
        if (field(field(doc, "inProgress"), "durationMs") == 5000) {
            study.command("move");
            study.command("sample 8 2");
            TerminateProcess(GetCurrentProcess(), 73);
        }
        std::this_thread::sleep_for(10ms);
    }
    throw std::runtime_error("Checkpoint not persisted");
}

static void recovery(const fs::path &root, const char *program) {
    offline = false;
    {
        Research study(synthetic);
        study.open(root);
        study.command("check");
        wait_for(study, "online=1");
        study.command("consent 1 1 0 1");
        wait_for(study, "busy=0");
    }
    auto folder = root.parent_path().filename().string();
    require(_spawnl(_P_WAIT, program, "hf_study", folder.c_str(), nullptr) == 73);
    offline = true;
    auto saved = read_private(root / file);
    const auto &prior = tables()["research"]["compatibleVersions"][0];
    for (const auto &published : tables()["research"]["compatibleVersions"]) {
        if (published["mod"] != "0.3.0")
            continue;
        auto old = saved;
        old["profile"]["version"] = published;
        old["inProgress"].update(published);
        auto &gameplay = old["inProgress"]["gameplay"];
        gameplay.erase("redTeam");
        gameplay.erase("blueTeam");
        gameplay["mode"] = 0;
        store_private(root / file, old);
        Research study(synthetic);
        study.open(root);
        require(study.command("research").contains("participating=1"));
        require(Json::parse(study.command("preview 0"))["gameplay"] == gameplay);
    }
    saved["profile"]["version"] = prior;
    saved["inProgress"].update(prior);
    store_private(root / file, saved);
    const auto &partial = saved.at("inProgress");
    auto recorded = defaults();
    recorded.erase("doorPolicy");
    require(partial["gameplay"] == recorded && partial["counts"]["moves"] == 1);
    require(partial["counts"]["restoredProgress"] == 1 && partial["swatKilled"] == 1);
    require(partial["intervals"]["civilianSettled"] == Json::array({1, 1000}));
    require(partial["calibration"][3] == Json::array({1, 1, 700000, 90000}));
    for (auto change : {"participant", "revision", "counts", "durationMs", "id", "extra", "age"}) {
        auto damaged = saved;
        if (string(change) == "age")
            damaged["checkpointAt"] = std::time(nullptr) - 31 * 86400;
        else
            damaged["inProgress"][change] = "invalid";
        store_private(root / file, damaged);
        Research study(synthetic);
        study.open(root);
        require(study.command("research").contains("pending=0"));
        require(study.command("research").contains("participating=1"));
    }
    store_private(root / file, saved);
    offline = false;
    fail_upload = true;
    for (int i = 0; i < 3; ++i) {
        Research study(synthetic);
        study.open(root);
        require(study.command("research").contains("pending=1 survey=0"));
        auto doc = Json::parse(study.command("preview 0"));
        auto expected = partial;
        expected["deviation"] = "gap";
        require(doc == expected && !doc["surveyDue"] && doc["outcome"] == "interrupted");
        if (!i)
            wait_for(study, "will try again");
    }
    auto pending = read_private(root / file);
    require(pending["profile"] == saved["profile"]);
    require(pending["queue"][0]["record"]["mod"] == "0.2.0");
    require(!pending.contains("inProgress") && pending.at("tries") == 1);
    fail_upload = false;
    pending["retry"] = 0;
    pending["inProgress"] = partial;
    pending["checkpointAt"] = saved["checkpointAt"];
    store_private(root / file, pending);
    offline = false;
    {
        hold_upload = true;
        Research study(synthetic);
        study.open(root);
        for (int i = 0; i < 250 && !submissions; ++i)
            std::this_thread::sleep_for(10ms);
        require(submissions == 1);
        study.begin(world, defaults(), true);
        study.metrics.observe({{"event", "snapshot"}, {"seq", 1}, {"gameSeconds", 0}});
        study.command("sample 5 0");
        study.flush_pending();
        auto during = read_private(root / file);
        require(during.at("inProgress").at("durationMs") == 5000);
        require(during.at("queue").size() == 1);
        study.command("sample 6 1");
        study.end();
        study.flush_pending();
        auto closed = read_private(root / file);
        require(!closed.contains("inProgress") && closed.at("queue").size() == 2);
        const auto &last = closed.at("queue").back().at("record");
        require(last.at("id") == during.at("inProgress").at("id"));
        require(last.at("durationMs") == 6000 && last.at("swatKilled") == 1);
        hold_upload = false;
        wait_for(study, "pending=0");
        require(submissions == 2);
        submissions = 0;
        offline = true;
        for (int i = 0; i < 3; ++i) {
            study.begin(world, defaults(), true);
            study.metrics.observe({{"event", "snapshot"}, {"seq", 1}, {"gameSeconds", 0}});
            study.command("sample 3 0");
        }
        study.begin("ron_streamer_barricadedsuspects_core", defaults(), true);
        require(study.measuring);
        require(study.command("research").contains("pending=3 survey=0"));
        std::set<string> ids;
        for (int i = 0; i < 3; ++i) {
            auto row = Json::parse(study.command("preview " + std::to_string(i)));
            require(row["durationMs"] == 3000 && row["outcome"] == "interrupted");
            require(ids.insert(text(row, "id")).second);
        }
        study.begin(world, defaults(), true);
        study.metrics.observe({{"event", "snapshot"}, {"seq", 1}, {"gameSeconds", 0}});
        study.command("sample 5 0");
        study.command("sample 6 1");
    }
    auto graceful = read_private(root / file);
    require(!graceful.contains("inProgress"));
    require(graceful.at("queue").at(3).at("record").at("map") == "streamer");
    require(graceful.at("queue").back().at("record").at("durationMs") == 6000);
    for (auto command : {"withdraw", "erase", "stopStats"}) {
        store_private(root / file, saved);
        {
            Research study(synthetic);
            study.open(root);
            study.begin(world, defaults(), true);
            require(study.measuring);
            study.command(command);
            require(!study.running() && !study.measuring);
        }
        auto revoked = read_private(root / file);
        require(!revoked.contains("inProgress") && revoked.at("queue").empty());
    }
    offline = false;
}

static void exercise(const fs::path &root, const char *program) {
    auto ordinary = check_settings(root);
    announcement(root / "announcement", ordinary, world);
    preferences(root / "preferences", ordinary);
    recovery(root / "recovery", program);
    calls = 0;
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
        for (auto bad : {"0 1 0 1", "1 0 0 0", "1 0 1 0", "1 1 1 2", "1 1 1 1x", "1 1"}) {
            auto response = study.command(string("consent ") + bad);
            require(response.contains("rejected=1") && response.contains("key=0") && !calls);
        }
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
        require(a["doorPolicy"] == 0);
        require(study.controlled && study.measuring && a["redTeam"] == 1 && a["blueTeam"] == 0);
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
        study.begin(world, ordinary, true);
        require(!study.running() && !study.measuring);
        study.command("clear");
        study.begin(world, ordinary, true);
    }
    auto saved = read_private(root / file);
    // Reconstruct the header-only format used before periodic saves
    saved["inProgress"] = saved["queue"][0]["record"];
    saved["inProgress"]["deviation"] = "shutdown";
    saved["queue"].clear();
    saved["retry"] = saved["tries"] = 0;
    store_private(root / file, saved);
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
            study.command("consent 1 1 0 0");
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
            require(study.command("consent 0 1 0 0").contains("busy=0"));
            require(study.command("consent 1 1 0 0").contains("busy=1"));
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

int main(int argc, char **argv) {
    if (argc == 2) {
        string name = argv[1];
        require(name.starts_with("hf-fixtures-") && fs::path(name).filename() == name);
        crash_after_checkpoint(fs::temp_directory_path() / name / "recovery");
        return 1;
    }
    auto root = fs::temp_directory_path() / ("hf-fixtures-" + random_hex(12));
    try {
        exercise(root, argv[0]);
        fs::remove_all(root);
    } catch (const std::exception &e) {
        std::cerr << e.what() << '\n';
        fs::remove_all(root);
        return 1;
    }
}
