#include "runtime.hpp"
#include "metrics.hpp"
#include <format>
#include <iterator>
#include <vector>

namespace hf {

Appraisal Mind::appraisal(double now, const Emotion &emotion) const {
    double agency = character.traits().agency;
    if (!intent) {
        if (role == "swat")
            return {agency, .5, 0., 0., demand * .55};
        auto [control, uncertainty] = starting_context(scene_weight(now));
        return {unit(agency + control), unit(.5 + (.5 - tolerance) * .5 + uncertainty), 0., 0.,
                demand * .55};
    }
    auto assessment = intent->decision.appraisal;
    double decay = fade(now - intent->time, 30);
    assessment.danger *= decay;
    assessment.danger += (1 - assessment.danger) * demand * .55;
    if (role != "swat")
        assessment.control = agency + (assessment.control - agency) * decay;
    assessment.control *= 1 - .45 * (pressure * emotion.distress);
    assessment.uncertainty = .5 + (assessment.uncertainty - .5) * decay;
    return assessment;
}

Performance Mind::task(const Appraisal &assessment, const Emotion &emotion) const {
    return performance(character.traits(), assessment, emotion, practice, resilience, pressure,
                       intent ? strain : 0., character.body());
}

Decision Mind::current(double now, const Emotion &emotion) const {
    auto assessment = appraisal(now, emotion);
    auto decision = character.tendencies(assessment, emotion);
    if (previous && tuning.memory) {
        double inertia = (.12 + .15 * practice + .19 * patience) * (1 - assessment.danger) *
                         fade(now - previous->time, 5);
        for (auto k : {&Decision::hesitation, &Decision::cooperation, &Decision::withdrawal,
                       &Decision::initiative})
            decision.*k = (1 - inertia) * (decision.*k) + inertia * (previous->decision.*k);
    }
    if (role == "suspect") {
        decision.self_preservation = unit(decision.self_preservation + .11 * tuning.preservation);
        decision.hesitation = unit(decision.hesitation + .10 * tuning.hesitation);
    } else if (role == "civilian")
        decision.withdrawal = unit(decision.withdrawal + .14 * tuning.flight);
    return decision;
}

Proposal Mind::propose(const Emotion &emotion, double now) const {
    Proposal proposal;
    if (protected_actor || observation_only || unavailable(stage))
        return proposal;
    auto &traits = character.traits();
    const bool officer = role == "swat";
    double strength = 0;
    int seq = intent ? intent->seq : 0;
    if (intent) {
        double dt = now - intent->time;
        strength = unit(std::max(
            {fade(dt, 10),
             2 * std::max({emotion.arousal, emotion.distress, emotion.fear, emotion.anger}),
             pressure, std::abs(social), now <= engaged ? .6 : 0.}));
        if (strength < .05)
            strength = 0;
    }
    proposal.active = officer || strength > 0;
    proposal.combat_timing = role == "suspect" && eligible == true && now <= valid_until &&
                             (stage == "combat" || (stage == "alert" && now <= contact));
    if (!proposal.active && !proposal.combat_timing)
        return proposal;
    const double calm = emotion.composure();
    const auto decision = officer ? Decision{} : current(now, emotion);
    const auto assessment = officer ? appraisal(now, emotion) : decision.appraisal;
    double resistance = .065 * tuning.aggression * (1 - .6 * decision.self_preservation);
    if (role == "suspect") {
        static const auto &scale = tables()["combat"];
        static const double motor = scale["motor"], latency = scale["latency"],
                            attention = scale["attention"], cone = scale["cone"],
                            reaction = scale["reaction"];
        auto performance = task(assessment, emotion);
        double proficiency = weapon_skill >= 0 ? weapon_skill : practice;
        double reserve = (proficiency - .5) * .15 + (traits.agency - .5) * .06 +
                         (.35 - decision.hesitation) * .10;
        double commitment = stage == "combat" ? resistance : 0;
        proposal.turn = std::clamp(
            100 * (reserve + commitment) - motor * (1 - performance.motor_stability), -20., 17.);
        double delay = performance.latency_cost + (1 - performance.latency_cost) * injury;
        proposal.settle =
            std::clamp(latency * delay - 120 * reserve + reaction * tuning.reaction, -16., 38.);
        proposal.tracking = -attention * (1 - performance.attention_stability);
        if (proposal.combat_timing && weapon_skill >= 0) {
            double load = .55 * performance.load + .25 * (1 - performance.attention_stability) +
                          .20 * (1 - calm);
            if (intent)
                load = unit(load * (1 + .2 * decision.self_preservation));
            proposal.cone = cone * load * (1 - .5 * weapon_skill);
        }
    }
    if (!proposal.active)
        return proposal;
    if (officer) {
        int yield = nearest(8 + 10 * traits.affiliation);
        if (strength)
            yield += nearest(4 * intent->decision.hesitation * calm * strength);
        proposal.pace = std::clamp(yield + 3 * tuning.spacing, 1, 19);
        double values[] = {traits.affiliation - emotion.distress * (1 - resilience), traits.agency,
                           traits.caution};
        int i = 0;
        for (auto &duty : tables()["duties"]) {
            auto prior = character.expectation("interruption " + duty.get_ref<const string &>());
            proposal.duties.at(i) =
                nearest(12 * (values[i] - .5) + 4 * (practice * calm) - 8 * prior.influence());
            ++i;
        }
    } else {
        proposal.seq = seq;
        double restraint = std::max({decision.self_preservation, decision.avoidance,
                                     decision.withdrawal, decision.hesitation});
        double factor = calm * (1 - restraint) * (.5 + .5 * assessment.control);
        double expression_bias = bias * strength;
        double alarm = emotion.fear * (.5 + traits.caution) + emotion.distress * emotion.arousal;
        double alert = .06 * calm * (1 - decision.hesitation);
        int face = std::max<std::pair<double, int>>({{alert * (1 - .5 * expression_bias), 5},
                                                     {alarm * (1 + expression_bias), 4},
                                                     {emotion.distress * (1 - emotion.arousal), 3},
                                                     {emotion.anger * (.5 + traits.agency), 1}})
                       .second;
        double blend = .25 + .55 * unit(.7 * emotion.arousal + .3 * (1 - assessment.control) +
                                        emotion.fear + emotion.distress);
        double duration = .6 + 1.4 * (.6 * decision.hesitation + .4 * (1 - assessment.control)) *
                                   (1 - .5 * assessment.familiarity);
        duration = std::clamp(duration + std::abs(expression_bias) *
                                             ((expression_bias > 0 ? 2 : .6) - duration),
                              .6, 2.);
        blend += std::abs(expression_bias) * ((expression_bias > 0 ? .8 : .25) - blend);
        // The margin affects morale and response time. Native actions retain their own gates
        static const std::vector<Action> suspect{
            {.name = "comply", .bias = .08, .self_preservation = .55, .cooperation = .75},
            {.name = "resist", .hesitation = .18, .initiative = .48}};
        static const std::vector<Action> civilian{
            {.name = "comply", .self_preservation = .25, .cooperation = .85},
            {.name = "withdraw", .hesitation = .15, .withdrawal = .32}};
        auto choices = character.evaluate_actions(decision, role == "suspect" ? suspect : civilian);
        double margin = choices.scores[0].score - choices.scores[1].score;
        if (role == "suspect") {
            margin += .18 * injury + .16 * std::max(0., -social) + .09 * tuning.surrender -
                      resistance;
            margin *= 1 - .20 * tuning.morale;
            factor = unit(factor * (1 + .20 * tuning.morale));
        } else
            margin += .09 * tuning.compliance - .16 * social;
        double willingness = strength * unit(margin);
        proposal.recovery = factor;
        proposal.face = face;
        proposal.blend = blend;
        proposal.duration = duration;
        proposal.willingness = willingness;
        auto clamp = [](double x) { return std::clamp(x, -1., 1.); };
        double pause = .78 + .62 * decision.hesitation + .42 * assessment.uncertainty +
                       .30 * emotion.anger - .65 * willingness - .32 * decision.self_preservation -
                       .18 * practice;
        double peer = social_prior * traits.social_susceptibility * (1 - assessment.control);
        // Two notches span one 500 ms game poll
        if (role == "suspect")
            pause += .25 * tuning.hesitation;
        pause += strength * (peer + pause_prior * (.55 + decision.hesitation) +
                             .35 * stationary * decision.hesitation + .28 * decision.withdrawal -
                             .20 * assessment.familiarity);
        double urgency = decision.avoidance + emotion.fear + social - decision.hesitation - calm +
                         traits.affiliation - .5;
        proposal.help = 16 * strength * clamp(pause_prior - urgency - peer);
        if (role == "civilian") {
            bool returning = travelling && interrupted != past && stage == "calm";
            double routine = occupation * scene_weight(now);
            pause += strength *
                     (.45 * (patience - .5) + .35 * routine + .21 * place_pressure - .24 * place);
            double ready = willingness + decision.initiative - decision.avoidance -
                           decision.withdrawal - decision.hesitation - pause_prior * (1 - practice);
            if (returning) {
                pause -= .28 * calm;
                ready += .42 * calm;
            } else if (travelling)
                ready -= .35 * std::max(0., routine);
            proposal.orient = 12 * strength * clamp(ready);
        }
        if (cower) {
            double hold = decision.hesitation + emotion.fear + emotion.distress + pressure * .5 -
                          decision.initiative - willingness + .25 * stationary -
                          (role == "civilian" ? .2 * tuning.flight : 0);
            proposal.hold = 20 * clamp(hold) * strength;
        }
        proposal.pause = nearest(1000 * std::clamp(pause, .32, 2.1));
    }
    if (!officer)
        return proposal;
    double control = traits.agency + strength * (assessment.control - traits.agency);
    double uncertainty = .5 + strength * (assessment.uncertainty - .5);
    double familiarity = strength ? assessment.familiarity : 0;
    double reserve = .13 + .25 * resilience + .12 * practice + .10 * control;
    double load = .35 * emotion.arousal + .45 * emotion.distress + .30 * pressure + .12 * social +
                  .12 * stress + strength * (.18 * (uncertainty - tolerance) + .12 * bias);
    reserve += .08 * familiarity * strength;
    load += .16 * emotion.fear * (1 - control) + .09 * emotion.anger * uncertainty +
            .12 * injury * demand;
    double overload = std::max(0., load - reserve),
           focus = std::min(reserve, std::max(0., load)) * control * calm;
    double deviation = 0;
    if (overload)
        deviation = (crc(character.id() + "/" + std::to_string(seq)) / 2147483648. - 1) * overload *
                    (1 - practice);
    double readiness = (practice - .5) * .12 + (control - .5) * .08 + .17 * focus;
    readiness -= overload * (.36 - .14 * practice) + .12 * deviation;
    proposal.turn = std::clamp(100 * readiness, -20., 17.);
    proposal.settle =
        std::clamp(100 * (-1.6 * readiness + .12 * (uncertainty - .5) * strength), -16., 38.);
    proposal.tracking = -18 * unit(strength * (.55 * overload + .35 * uncertainty * (1 - practice) +
                                               .1 * emotion.fear - .18 * familiarity));
    return proposal;
}

void Mind::append_frame(string &out, int actor, double now, const Emotion &emotion) const {
    auto line = std::back_inserter(out);
    std::format_to(line, "{} {} {:.8f} {:.8f}", actor, profile, emotion.valence, emotion.arousal);
    auto proposal = propose(emotion, now);
    if (!proposal.active && !proposal.combat_timing)
        return;
    if (role == "swat") {
        std::format_to(line, "\nM {} swat 0 {} 0\nJ {} {} {} {}", actor, proposal.pace, actor,
                       proposal.duties[0], proposal.duties[1], proposal.duties[2]);
    } else if (proposal.active) {
        std::format_to(line, " {} {} {:.8f} {} {:.6f} {:.6f} {:.6f}", role, proposal.seq,
                       proposal.recovery, proposal.face, proposal.blend, proposal.duration,
                       proposal.willingness);
        if (cower)
            std::format_to(line, "\nM {} {} {} 0 0 {:.2f}", actor, role, proposal.seq,
                           proposal.hold);
        std::format_to(line, "\nH {} {} {} {:.2f} {:.2f}", actor, proposal.seq, proposal.pause,
                       proposal.help, proposal.orient);
    }
    if (proposal.combat_timing)
        std::format_to(line, "\nK {} {:.2f} {:.2f} {:.2f} {:.2f}", actor, proposal.turn,
                       proposal.settle, proposal.tracking, proposal.cone);
    else if (role != "civilian")
        std::format_to(line, "\nR {} {} {:.2f} {:.2f} {:.2f}", actor, proposal.seq, proposal.turn,
                       proposal.settle, proposal.tracking);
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
    if (!tuning.learning || stage == "inactive" || stage == "unknown" || protected_actor) {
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
        if (!inserted)
            return;
#ifndef HF_DEVELOPMENT
        if (!metrics)
            return;
#endif
        if (metrics)
            ++metrics->counts["forecasts"];
        auto prior = character.expectation(key, key == expression || key == witness);
        it->second.prediction = prior.probability();
#ifdef HF_DEVELOPMENT
        it->second.uncertainty = prior.uncertainty();
        evidence_log.push_back({{"target", key},
                                {"issued", seq},
                                {"prediction", it->second.prediction},
                                {"eligible", eligible == true}});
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
        if (metrics)
            metrics->resolved(f.prediction, outcome, indirect);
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
