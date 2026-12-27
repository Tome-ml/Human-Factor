#include "runtime.hpp"
#include <format>
#include <iterator>

namespace hf {

Appraisal Mind::appraisal(double now, const Emotion &e) const {
    if (!intent)
        return {character.traits().agency, .5, 0., 0., demand * .55};
    auto a = intent->decision.appraisal;
    double decay = fade(now - intent->time, 30);
    a.danger *= decay;
    a.danger += (1 - a.danger) * demand * .55;
    a.control *= 1 - .45 * (pressure * e.distress);
    a.uncertainty = .5 + (a.uncertainty - .5) * decay;
    return a;
}

Performance Mind::task(double now, const Emotion &e) const {
    return performance(character.traits(), appraisal(now, e), e, practice, resilience, pressure,
                       intent ? strain : 0., character.body());
}

Decision Mind::current(double now, const Emotion &e) const {
    auto a = appraisal(now, e);
    auto d = character.tendencies(a, e);
    if (previous) {
        double inertia = (.12 + .15 * practice + .19 * patience) * (1 - a.danger) *
                         fade(now - previous->time, 5);
        for (auto k : {&Decision::hesitation, &Decision::cooperation, &Decision::withdrawal,
                       &Decision::initiative})
            d.*k = (1 - inertia) * (d.*k) + inertia * (previous->decision.*k);
    }
    return d;
}

Proposal Mind::propose(const Emotion &e, double now) const {
    Proposal p;
    if (protected_actor || observation_only || unavailable(stage))
        return p;
    auto &traits = character.traits();
    const bool officer = role == "swat";
    double strength = 0;
    int seq = intent ? intent->seq : 0;
    if (intent) {
        double dt = now - intent->time;
        strength =
            unit(std::max({fade(dt, 10), 2 * std::max({e.arousal, e.distress, e.fear, e.anger}),
                           pressure, std::abs(social), now <= engaged ? .6 : 0.}));
        if (strength < .05)
            strength = 0;
    }
    p.active = officer || strength > 0;
    p.combat_timing = role == "suspect" && eligible == true && now <= valid_until &&
                      (stage == "combat" || (stage == "alert" && now <= contact));
    if (!p.active && !p.combat_timing)
        return p;
    const double calm = e.composure();
    const auto d = intent && !officer ? current(now, e) : Decision{};
    if (p.combat_timing) {
        auto t = task(now, e);
        double reserve = (practice - .5) * .10 + (traits.agency - .5) * .06;
        p.turn = std::max(-20, nearest(100 * reserve - 20 * (1 - t.motor_stability)));
        p.settle = std::min(38, nearest(36 * t.latency_cost - 120 * reserve));
        p.tracking = -nearest(18 * (1 - t.attention_stability));
        if (weapon_skill >= 0) {
            double load = .55 * t.load + .25 * (1 - t.attention_stability) + .20 * (1 - calm);
            load = unit(load * (1 + .2 * d.self_preservation));
            p.cone = nearest(60 * load * load * (1 - .5 * weapon_skill));
        }
    }
    if (!p.active)
        return p;
    const auto a = officer ? appraisal(now, e) : d.appraisal;
    if (officer) {
        int yield = nearest(8 + 10 * traits.affiliation);
        if (strength)
            yield += nearest(4 * intent->decision.hesitation * calm * strength);
        p.pace = std::min(19, yield);
        double values[] = {traits.affiliation - e.distress * (1 - resilience), traits.agency,
                           traits.caution};
        int i = 0;
        for (auto &duty : tables()["duties"]) {
            auto prior = character.expectation("interruption " + duty.get_ref<const string &>());
            p.duties.at(i) =
                nearest(12 * (values[i] - .5) + 4 * (practice * calm) - 8 * prior.influence());
            ++i;
        }
    } else {
        p.seq = seq;
        double restraint = std::max({d.self_preservation, d.avoidance, d.withdrawal, d.hesitation});
        double factor = calm * (1 - restraint) * (.5 + .5 * a.control), b = bias * strength;
        double alarm = e.fear * (.5 + traits.caution) + e.distress * e.arousal;
        double alert = .06 * calm * (1 - d.hesitation);
        int face = std::max<std::pair<double, int>>({{alert * (1 - .5 * b), 5},
                                                     {alarm * (1 + b), 4},
                                                     {e.distress * (1 - e.arousal), 3},
                                                     {e.anger * (.5 + traits.agency), 1}})
                       .second;
        double blend =
            .25 + .55 * unit(.7 * e.arousal + .3 * (1 - a.control) + e.fear + e.distress);
        double duration =
            .6 + 1.4 * (.6 * d.hesitation + .4 * (1 - a.control)) * (1 - .5 * a.familiarity);
        duration = std::clamp(duration + std::abs(b) * ((b > 0 ? 2 : .6) - duration), .6, 2.);
        blend += std::abs(b) * ((b > 0 ? .8 : .25) - blend);
        double willingness = d.cooperation * (1 - d.hesitation) * (1 - d.avoidance);
        willingness = unit((willingness + .15 * (d.self_preservation * (1 - a.control)) -
                            .12 * e.anger - .12 * d.withdrawal - .08 * social) *
                           strength);
        if (role == "suspect")
            willingness = unit(willingness + strength * (pressure * e.distress * (1 - a.control)) *
                                                 d.withdrawal * (1 - .5 * resilience));
        p.recovery = factor;
        p.face = face;
        p.blend = blend;
        p.duration = duration;
        p.willingness = willingness;
        auto clamp = [](double x) { return std::clamp(x, -1., 1.); };
        double pause = .78 + .62 * d.hesitation + .42 * a.uncertainty + .30 * e.anger -
                       .65 * willingness - .32 * d.self_preservation - .18 * practice;
        double peer = social_prior * traits.social_susceptibility * (1 - a.control);
        pause +=
            strength * (peer + pause_prior * (.55 + d.hesitation) +
                        .35 * stationary * d.hesitation + .28 * d.withdrawal - .20 * a.familiarity);
        double urgency =
            d.avoidance + e.fear + social - d.hesitation - calm + traits.affiliation - .5;
        int help = nearest(16 * strength * clamp(pause_prior - urgency - peer)), orient = 0;
        if (role == "civilian") {
            bool returning = travelling && interrupted != past && stage == "calm";
            double routine = occupation * scene_weight(now);
            pause += strength *
                     (.45 * (patience - .5) + .35 * routine + .21 * place_pressure - .24 * place);
            if (returning)
                pause -= .28 * calm;
            double ready = willingness + d.initiative - d.avoidance - d.withdrawal - d.hesitation -
                           pause_prior * (1 - practice);
            if (returning)
                ready += .42 * calm;
            else if (travelling)
                ready -= .35 * std::max(0., routine);
            orient = nearest(12 * strength * clamp(ready));
        }
        if (cower) {
            double hold = d.hesitation + e.fear + e.distress + pressure * .5 - d.initiative -
                          willingness + .25 * stationary;
            p.hold = nearest(20 * clamp(hold) * strength);
        }
        p.pause = nearest(1000 * std::clamp(pause, .32, 2.1));
        p.help = help;
        p.orient = orient;
    }
    if (role == "civilian" || p.combat_timing)
        return p;
    double control = traits.agency + strength * (a.control - traits.agency);
    double uncertainty = .5 + strength * (a.uncertainty - .5);
    double familiarity = strength ? a.familiarity : 0;
    double reserve = .13 + .25 * resilience + .12 * practice + .10 * control;
    double load = .35 * e.arousal + .45 * e.distress + .30 * pressure + .12 * social +
                  .12 * stress + strength * (.18 * (uncertainty - tolerance) + .12 * bias);
    reserve += .08 * familiarity * strength;
    load += .16 * e.fear * (1 - control) + .09 * e.anger * uncertainty + .12 * injury * demand;
    double overload = std::max(0., load - reserve),
           focus = std::min(reserve, std::max(0., load)) * control * calm;
    double deviation = 0;
    if (overload)
        deviation = (crc(character.id() + "/" + std::to_string(seq)) / 2147483648. - 1) * overload *
                    (1 - practice);
    double readiness = (practice - .5) * .12 + (control - .5) * .08 + .17 * focus;
    readiness -= overload * (.36 - .14 * practice) + .12 * deviation;
    p.turn = std::clamp(nearest(100 * readiness), -20, 17);
    p.settle = std::clamp(nearest(100 * (-1.6 * readiness + .12 * (uncertainty - .5) * strength)),
                          -16, 38);
    p.tracking =
        -nearest(18 * unit(strength * (.55 * overload + .35 * uncertainty * (1 - practice) +
                                       .1 * e.fear - .18 * familiarity)));
    return p;
}

void Mind::append_frame(string &out, int actor, double now, const Emotion &e) const {
    auto line = std::back_inserter(out);
    std::format_to(line, "{} {} {:.8f} {:.8f}", actor, profile, e.valence, e.arousal);
    auto p = propose(e, now);
    if (!p.active && !p.combat_timing)
        return;
    if (role == "swat") {
        std::format_to(line, "\nM {} swat 0 {} 0\nJ {} {} {} {}", actor, p.pace, actor, p.duties[0],
                       p.duties[1], p.duties[2]);
    } else if (p.active) {
        std::format_to(line, " {} {} {:.8f} {} {:.6f} {:.6f} {:.6f}", role, p.seq, p.recovery,
                       p.face, p.blend, p.duration, p.willingness);
        if (cower)
            std::format_to(line, "\nM {} {} {} 0 0 {}", actor, role, p.seq, p.hold);
        std::format_to(line, "\nH {} {} {} {} {}", actor, p.seq, p.pause, p.help, p.orient);
    }
    if (p.combat_timing)
        std::format_to(line, "\nK {} {} {} {} {}", actor, p.turn, p.settle, p.tracking, p.cone);
    else if (role != "civilian")
        std::format_to(line, "\nR {} {} {} {} {}", actor, p.seq, p.turn, p.settle, p.tracking);
}

void Mind::evidence(const Json &row, const string &e, double now, bool attempt,
                    const string &pause) {
    if (e == "responseEnd" || e == "restoration") {
        auto it = temporary.find(index(row, "proposalSeq"));
        if (it == temporary.end() || it->second != text(row, "field")) {
            lasting = true;
            return;
        }
        temporary.erase(it);
        const auto &result = text(row, "result");
        if (result == "restored")
            restored = now;
        else if (result != "revised")
            lasting = true;
        return;
    }
    if (e == "cleanBaseline") {
        const auto &quiet = field(row, "quietSeconds");
        if (!lasting && influenced && temporary.empty() && restored != past &&
            now - restored >= 7.9999 && stage == "calm" && eligible == true && quiet.is_number() &&
            quiet >= 8) {
            influenced = false;
            restored = past;
            forecasts.clear();
        }
        return;
    }
    if (attempt && field(row, "unchanged") == true && field(row, "confirmed") == false)
        return;
    if (attempt || adjusted(row) || (e == "character" && field(row, "influenced") == true)) {
        int proposal = index(row, "proposalSeq");
        const auto &key = text(row, "action");
        if (key == "face")
            face = proposal ? proposal : -1;
        else {
            if ((e == "responseAttempt" || e == "paceAttempt" || key == "cowerDuration") &&
                field(row, "callOk") == true && field(row, "confirmed") == true && proposal)
                temporary[proposal] = e == "paceAttempt"       ? "MaxWalkSpeed"
                                      : key == "cowerDuration" ? "CivilianCowerActivityDuration"
                                                               : key;
            else if (e != "character" || !influenced)
                lasting = true;
            influenced = true;
        }
        std::erase_if(forecasts, [&](auto &entry) {
            auto &k = entry.first;
            bool discard = k != player && k != witness && k != expression;
#ifdef HF_DEVELOPMENT
            if (discard)
                evidence_log.push_back({{"target", k},
                                        {"rejected", "contaminated"},
                                        {"forecastSeq", entry.second.seq}});
#endif
            return discard;
        });
        return;
    }
    if (stage == "inactive" || stage == "unknown" || protected_actor) {
        forecasts.clear();
        return;
    }
    std::erase_if(forecasts, [&](auto &entry) {
        return now - entry.second.issued > entry.second.window + 1e-6;
    });
    if (stage == "surrendered" && e != "nativeResponse") {
        std::erase_if(forecasts, [](auto &entry) { return entry.first != response; });
        return;
    }
    const auto &t = tables();
    int seq = index(row, "seq");
    auto issue = [&](const string &key, double window = 90, double base = -1.) {
        auto [it, inserted] = forecasts.try_emplace(key, seq, now, window, base);
#ifdef HF_DEVELOPMENT
        if (inserted) {
            auto prior = character.expectation(key, key == expression || key == witness);
            it->second.prediction = prior.probability();
            it->second.uncertainty = prior.uncertainty();
            evidence_log.push_back({{"target", key},
                                    {"issued", seq},
                                    {"prediction", it->second.prediction},
                                    {"eligible", eligible == true}});
        }
#endif
    };
    auto resolve = [&](decltype(forecasts)::iterator it, bool outcome) {
        if (it == forecasts.end())
            return;
        auto node = forecasts.extract(it);
        const auto &key = node.key();
        auto &f = node.mapped();
        if (f.seq >= seq || now <= f.issued || now - f.issued > f.window + 1e-6) {
#ifdef HF_DEVELOPMENT
            evidence_log.push_back(
                {{"target", key}, {"rejected", "outside forecast window"}, {"forecastSeq", f.seq}});
#endif
            return;
        }
        bool indirect = key == witness || key == expression;
        auto after = character.learn(key, outcome, indirect, t["retention"], indirect ? .5 : 1.);
        if (!after.observations)
            return;
        ++accepted;
        updates[key] = seq;
        if (indirect) {
            last_witness = key;
            witnessed_at = now;
        }
        if (key == freeze) {
            stationary = after.influence();
            origin = seq;
        }
        if (f.window == 1 && intent && intent->seq == f.seq) {
            pause_prior = after.influence();
            origin = seq;
        }
#ifdef HF_DEVELOPMENT
        attribution = {{"forecastSeq", f.seq},
                       {"seq", seq},
                       {"target", key},
                       {"prediction", f.prediction},
                       {"witnessed", indirect},
                       {"eligible", eligible == true},
                       {"uncertaintyBefore", f.uncertainty},
                       {"uncertaintyAfter", after.uncertainty()},
                       {"outcome", outcome},
                       {"posterior", after.probability()}};
        learned_at = now;
        evidence_log.push_back(attribution);
#endif
    };
    bool active = field(row, "eligible") == true;
    if (e == "earlyResponse") {
        const int cue = index(row, "cueSeq");
        auto it = std::ranges::find_if(forecasts, [cue](const auto &entry) {
            return entry.second.window == 1 && entry.second.seq == cue;
        });
        if (it == forecasts.end())
            return;
        double elapsed = now - it->second.issued;
        const auto &hesitating = field(row, "hesitating");
        if (!influenced && active && elapsed >= .2499 && elapsed <= 1.0001 &&
            hesitating.is_boolean())
            resolve(it, hesitating);
        else {
#ifdef HF_DEVELOPMENT
            evidence_log.push_back(
                {{"target", it->first},
                 {"forecastSeq", cue},
                 {"rejected", influenced ? "contaminated" : "ineligible or late response"}});
#endif
            forecasts.erase(it);
        }
        return;
    }
    if (!influenced && active && !pause.empty()) {
        forecasts.erase(pause);
        issue(pause, 1);
    }
    const bool npc = t["contexts"].contains(role);
    auto anticipate = [&] {
        if (npc && !influenced && anchor > 0)
            issue(direction, 6, anchor);
    };
    if (e == "character" || e == "shadowTick") {
        bool demand_active = e == "shadowTick" && t["demand"].contains(stage);
        if (e == "character")
            forecasts.clear();
        else if (auto it = forecasts.find(direction);
                 it != forecasts.end() && (!demand_active || now - it->second.issued > 6))
            forecasts.erase(it);
        if (npc) {
            issue(player);
            if (!influenced)
                issue(freeze);
        }
        issue(witness);
        issue(expression);
        if (demand_active)
            anticipate();
    } else if (e == "encounter") {
        anticipate();
        if (npc && !influenced)
            issue(response, 12);
    } else if (e == "change") {
        auto it = forecasts.find(direction);
        if (it == forecasts.end())
            return;
        auto &f = it->second;
        auto reported = row.find("stage");
        const auto *level = reported == row.end() ? &stage : reported->get_ptr<const string *>();
        const auto &before = field(row, "previousStress");
        if (text(row, "stressSource") == "native" && anchor >= 0 && anchor != f.anchor &&
            before.is_number() && before == f.anchor && level && t["demand"].contains(*level) &&
            active && now > f.issued && now - f.issued <= f.window)
            resolve(it, anchor > f.anchor);
        else if (anchor != f.anchor || !active)
            forecasts.erase(it);
    } else if (e == "hesitationChoice") {
        int episode = index(row, "episode");
        auto &stopped = field(row, "stationary");
        if (influenced || !active || episode <= action || !stopped.is_boolean())
            return;
        action = episode;
        resolve(forecasts.find(freeze), stopped);
        issue(freeze);
    } else if (e == "playerNoise") {
        auto &aggressive = field(row, "aggressive");
        if (field(row, "localPlayer") == true && aggressive.is_boolean()) {
            resolve(forecasts.find(player), aggressive);
            issue(player);
        }
    } else if (e == "socialSignal" || e == "nativeResponse") {
        const auto &cue = text(row, "expression");
        const auto &label = field(t["expressions"], cue);
        bool observed = e == "socialSignal" && label.is_boolean();
        if (!observed && cue != "flight" && cue != "cooperation")
            return;
        if (e == "socialSignal") {
            auto &key = observed ? expression : witness;
            resolve(forecasts.find(key), observed ? label.get<bool>() : cue == "flight");
            issue(key);
        } else if (!influenced && field(row, "influenced") == false)
            resolve(forecasts.find(response), cue == "flight");
    } else if (e == "settled" || e == "resumed") {
        forecasts.erase(direction);
        forecasts.erase(response);
        for (auto &key : t["stress"])
            forecasts.erase(key.get_ref<const string &>());
    } else if (t["encounters"].contains(e) && !has(t["condition"], e) && npc && !influenced) {
        issue(response, 12);
        const auto &key = text(t["stress"], e);
        if (e == "visualContact" || !key.empty())
            anticipate();
        if (!key.empty()) {
            for (auto &other : t["stress"])
                if (other != key)
                    forecasts.erase(other.get_ref<const string &>());
            auto &s = field(row, "stress");
            if (!s.is_number() || s < 0) {
                forecasts.erase(key);
                return;
            }
            double value = s;
            if (auto it = forecasts.find(key); it != forecasts.end()) {
                double base = it->second.anchor;
                if (std::abs(value - base) <= 1e-5)
                    forecasts.erase(it);
                else
                    resolve(it, value > base);
            }
            if (value > 0)
                issue(key, 30, value);
        }
    }
}
} // namespace hf
