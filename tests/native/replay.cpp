#include "runtime.hpp"
#include "swat/coordination.hpp"
#include <iostream>
#ifdef HF_DEVELOPMENT
#include "health.hpp"
#endif

int main(int argc, char **argv) {
#ifdef HF_DEVELOPMENT
    if (argc == 3 && std::string_view(argv[1]) == "--health-test") {
        hf::Health health;
        std::filesystem::path dir = argv[2];
        health.mark("poll");
        if (health.append(dir / "missing", "unavailable\n"))
            return 12;
        if (!health.inspection().contains("trace=write failed"))
            return 14;
        health.mark("submitted", 2, .5);
        health.mark("evaluations", 3);
        health.mark(R"(moraleLifecycle {"event":"hooks","Possess":true})");
        health.mark(R"(moraleLifecycle {"event":"constructed","object":"morale@d"})");
        health.mark(R"(morale {"id":4,"status":"unavailable"})");
        health.mark("scanned 0 1 0");
        health.mark(R"(morale {"id":4,"status":"available","recovered":true})");
        health.publish(dir, false);
        health.mark(R"(morale {"id":4,"status":"ended","reason":"map travel"})");
        health.mark(R"(morale {"id":5,"status":"unavailable"})");
        if (!health.append(dir, "recovered\n"))
            return 13;
        auto report = health.inspection();
        if (!report.contains("trace=writing") || !report.contains("cost=0.250"))
            return 15;
        health.publish(dir, true);
        return 0;
    }
#endif
    hf::Runtime runtime;
    if (runtime.observe({{"event", "commandChoice"},
                         {"seq", 1},
                         {"gameSeconds", 0},
                         {"team", "red"},
                         {"source", "player"},
                         {"action", "explicit"},
                         {"style", "left"}}) ||
        runtime.dirty() || !runtime.frame().empty())
        return 10;
    hf::Coordination work;
    if (!work.evaluate("idle 0 2").empty() || !work.evaluate("idle 0.5 2").empty() ||
        !work.evaluate("idle 1 0").empty() || !work.evaluate("idle 1.5 5").empty() ||
        !work.evaluate("idle 2 5").empty() || work.evaluate("idle 2.5 5") != "start" ||
        !work.evaluate("idle 3.5 5").empty() || !work.evaluate("idle 5 1").empty() ||
        !work.evaluate("idle 5 1").empty() || !work.evaluate("idle 6 1").empty())
        return 4;
    work.evaluate("visit 1 10 a 0 0 0 0");
    work.evaluate("visit 2 10 b 190 0 0 0");
    if (work.evaluate("route 3 a b") != "26" || work.evaluate("route 3 b a") != "0")
        return 6;
    work.evaluate("block 3 b c");
    if (work.evaluate("route 4 b c") != "-70" || work.evaluate("avoid 4 c a b d") != "yes" ||
        !work.evaluate("avoid 4 d a b").empty())
        return 5;
    work.evaluate("served 3 a d");
    if (work.evaluate("route 4 a d") != "30" || work.evaluate("route 54 a d") != "0")
        return 5;
    work.evaluate("visit 4 10 c 370 0 0 0");
    if (work.evaluate("route 4 b c") != "26")
        return 5;
    work.evaluate("visit 5 10 c 370 0 0 1");
    if (work.evaluate("avoid 6 d b c d") != "yes" || !work.evaluate("avoid 10 d b c d").empty())
        return 5;
    work.evaluate("block 4 a b");
    if (work.evaluate("route 5 a b") != "-70" || work.evaluate("route 25 a b") != "26")
        return 7;
    if (work.evaluate("choose 1 evidence - - 1 report 7 2 20 0 0 0 0 0 0 0 - - - 2 collect 8 2 105 "
                      "0 0 0 0 0 0 "
                      "0 - - -") != "2 1 1")
        return 8;
    if (work.evaluate("mode 0") != "autonomous" || work.configure("invalid") ||
        work.evaluate("mode 0") != "player-directed" || !work.configure("assisted\r\n"))
        return 9;
    work.evaluate("reset 0");
    if (work.evaluate("mode 0") != "assisted" || !work.evaluate("survey 1 1 0 0 0 35").empty() ||
        !work.configure("autonomous"))
        return 9;
    work.evaluate("reset 0");
    if (work.evaluate("mode 0") != "autonomous" ||
        work.evaluate("survey 1 1 0 0 0 35") != "probe 0 0 140 0 0")
        return 9;
    if (work.evaluate("route 2 a b") != "0")
        return 9;
    std::string line;
    bool empty = true;
    while (std::getline(std::cin, line)) {
        empty = false;
        auto row = hf::Json::parse(line);
        if (!runtime.observe(row))
            return 11;
#ifdef HF_DEVELOPMENT
        if (argc == 2 && std::string_view(argv[1]) == "--record") {
            runtime.annotate(row);
            std::cout << row.dump() << '\n';
            continue;
        }
#endif
        if (runtime.dirty()) {
            hf::Runtime copy;
            copy.restore(runtime.save());
            if (runtime.save() != copy.save())
                return 2;
            runtime.saved();
        }
        hf::Json sample = {{"frame", runtime.frame()}};
        for (auto &[actor, m] : runtime.minds()) {
            double now = row.at("gameSeconds");
            auto t = m.task(now, m.character.emotion_at(now));
            sample["actors"][std::to_string(actor)] = {m.mission,
                                                       m.accepted,
                                                       m.origin,
                                                       m.influenced,
                                                       m.character.experience_count(),
                                                       m.pressure,
                                                       m.social,
                                                       t.load,
                                                       t.motor_stability,
                                                       t.attention_stability,
                                                       t.latency_cost,
                                                       m.weapon_skill};
        }
        std::cout << sample.dump() << '\n';
    }
    if (empty)
        return 3;
}
