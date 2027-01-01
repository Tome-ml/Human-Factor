#include "runtime.hpp"
#include "settings.hpp"
#include "metrics.hpp"
#include "tables.hpp"
#include <bit>
#include <format>
#include <iterator>
#include <stdexcept>
#include <vector>
#include <regex>

namespace hf {
const Json &tables() {
    static const auto data = Json::parse(table_data);
    return data;
}

uint32_t crc(std::string_view s) {
    uint32_t c = ~0u;
    for (uint8_t v : s) {
        c ^= v;
        for (int i = 0; i < 8; ++i)
            c = (c >> 1) ^ (0xedb88320u * (c & 1));
    }
    return ~c;
}

static constexpr int preference_version = 2;
static const std::array<string, 3> styles{"split", "left", "right"};
static const std::array<string, 2> choices{"people", "evidence"};

void Runtime::admin(const Json &row, const string &e) {
    const auto &kind = text(row, "kind");
    if (e == "adminOrder") {
        int target = index(row, "targetId");
        if (target && assignments.size() < 2 && has(tables()["duties"], kind) &&
            field(row, "doneBefore") == false)
            assignments.try_emplace(seq, target, kind);
        return;
    }
    auto it = assignments.find(index(row, "orderSeq"));
    if (it == assignments.end())
        return;
    if (e == "adminEnd" || e == "adminDispatchFailed" || e == "adminUnverified" ||
        (e == "adminReassigned" && it->second.owner)) {
        assignments.erase(it);
        return;
    }
    if (e != "adminDispatched" && e != "adminOwner" && e != "adminInterrupted" &&
        e != "adminVerified")
        return;
    auto entry = assignments.extract(it);
    auto &trial = entry.mapped();
    if (index(row, "targetId") != trial.target || kind != trial.kind)
        return;
    if (e == "adminDispatched") {
        if (trial.dispatched)
            return;
        trial.dispatched = true;
        assignments.insert(std::move(entry));
        return;
    }
    int actor = index(row, e == "adminVerified" ? "observedOwner" : "officer");
    auto owner = actors.find(actor);
    if (!trial.dispatched || owner == actors.end() ||
        (e != "adminVerified" && field(row, "selectedTeam") != true))
        return;
    auto &mind = owner->second;
    if (mind.role != "swat" || mind.protected_actor || mind.observation_only)
        return;
    if (e == "adminOwner" && !trial.owner) {
        trial.owner = actor;
        trial.issued = clock;
#ifdef HF_DEVELOPMENT
        trial.forecast = seq;
        trial.prior = mind.character.expectation("interruption " + kind);
#endif
        assignments.insert(std::move(entry));
        return;
    }
    bool interrupted = e == "adminInterrupted";
    const auto &why = text(row, "reason");
    if (trial.owner != actor || e == "adminOwner" || clock <= trial.issued ||
        field(row, "intervened") == true ||
        (interrupted && (why != "activity released" || field(row, "engaged") != true)))
        return;
    auto key = "interruption " + kind;
    if (tuning.learning)
        mind.character.learn(key, interrupted, false, tables()["retention"]);
    mind.event({{"event", interrupted ? "workInterrupted" : "workResolved"}, {"seq", seq}}, clock,
               actor, "");
#ifdef HF_DEVELOPMENT
    if (!tuning.learning)
        return;
    auto posterior = mind.character.expectation(key);
    mind.evidence_log.push_back({{"target", key},
                                 {"seq", seq},
                                 {"forecastSeq", trial.forecast},
                                 {"prediction", trial.prior.probability()},
                                 {"posterior", posterior.probability()},
                                 {"witnessed", false},
                                 {"outcome", interrupted},
                                 {"eligible", mind.eligible == true},
                                 {"uncertaintyBefore", trial.prior.uncertainty()},
                                 {"uncertaintyAfter", posterior.uncertainty()}});
    mind.attribution = mind.evidence_log.back();
    mind.learned_at = clock;
    ++learned;
#endif
}

void Runtime::clear_actors() {
    actors.clear();
    assignments.clear();
    packed = cursor = next_cursor = 0;
#ifdef HF_DEVELOPMENT
    learned = proposals = 0;
    activity.clear();
#endif
}

bool Runtime::observe(const Json &row, const Json *live) {
    const auto &current = text(row, "session");
    const auto &e = text(row, "event");
    const auto &role = field(row, "role");
    const auto &time = field(row, "gameSeconds");
    int n = index(row, "seq");
    static const std::regex name("[0-9]+-[0-9]+-[0-9]+");
    if (!n || e.empty() || !time.is_number() || time < 0 || current.empty() ||
        current.size() > 64 || (!role.is_null() && !role.is_string()))
        return false;
    double now = time;
    if (!std::isfinite(now))
        return false;
    if (current != session) {
        if (std::ranges::find(retired, current) != retired.end() ||
            !std::regex_match(current, name))
            return false;
        Json replay;
        if (!live) {
            replay = defaults();
            if (row.contains("gameplay")) {
                auto values = row["gameplay"];
                if (!values.is_object() || (values.contains("mode") && !migrate_mode(values)))
                    return false;
                replay.update(values);
                if (!valid_controls(replay))
                    return false;
            }
            live = &replay;
        }
        tuning = Tuning(*live);
        enabled = live->at("enabled") == 1;
        if (retired.size() == 64)
            retired.pop_front();
        retired.push_back(session);
        clear_actors();
        session = current;
    } else {
        if (n <= seq || now < clock)
            return false;
        if (n != seq + 1 || now - clock > 90) {
            assignments.clear();
            for (auto &[_, m] : actors)
                m.gap(now);
        }
    }
    clock = now;
    seq = n;
    if (enabled)
        dispatch(row, e);
#ifdef HF_DEVELOPMENT
    // Routine frames can crowd out events
    if (e != "shadowTick" && e != "frameReceived" && e.size() <= 40 &&
        e.find_first_of("\r\n") == string::npos) {
        int id = index(row, "id");
        if (e == "adminOwner" || e == "adminInterrupted")
            id = index(row, "officer");
        if (e == "adminVerified")
            id = index(row, "observedOwner");
        auto line = std::format("{} {} {}", seq, id, e);
        for (auto key : {"field", "action", "kind", "operation", "style", "choice", "mode",
                         "result", "reason", "state", "stage", "expression", "endReason"}) {
            auto &value = text(row, key);
            if (!value.empty() && value.size() <= 48 && value.find_first_of("\r\n") == string::npos)
                line.append(" ").append(value);
        }
        auto &after = field(row, "after");
        auto &value = after.is_number() ? after : field(row, "requested");
        if (value.is_number())
            std::format_to(std::back_inserter(line), " {:.4g}", value.get<double>());
        if (auto &confirmed = field(row, "confirmed"); confirmed.is_boolean())
            line += confirmed == true ? " confirmed" : " unconfirmed";
        if (activity.size() == 20)
            activity.pop_back();
        activity.push_front(std::move(line));
    }
#endif
    return true;
}

void Runtime::dispatch(const Json &row, const string &e) {
    if (e == "commandChoice" || e == "adminChoice") {
        if (!tuning.learning)
            return;
        const auto &team = text(row, "team");
        const auto &automatic = field(row, "automatic");
        if ((team != "red" && team != "blue" && team != "squad") ||
            (!automatic.is_null() && automatic != false))
            return;
        auto record = [&](auto &data, const auto &names, std::string_view key, double retention) {
            auto it = std::find(names.begin(), names.end(), text(row, key));
            if (it == names.end())
                return;
            data.try_emplace(team, names.size(), retention)
                .first->second.observe(it - names.begin());
            changed = true;
#ifdef HF_DEVELOPMENT
            ++learned;
#endif
        };
        if (e == "commandChoice" && text(row, "source") == "player" &&
            text(row, "action") == "explicit")
            record(stacks, styles, "style", 1);
        if (e == "adminChoice" && team != "squad" && field(row, "explicit") == true &&
            field(row, "bothVisible") == true)
            record(priorities, choices, "choice", tables()["retention"]);
        return;
    }
    if (e.starts_with("admin") && e != "adminAttempt")
        return admin(row, e);
    if (e == "shadowTick") {
        for (auto &[id, mind] : actors)
            mind.tick = {};
        auto mark = [&](std::string_view name, bool Mind::Tick::*flag) {
            const auto &ids = field(row, name);
            if (!ids.is_array())
                return;
            for (const auto &id : ids) {
                auto it = actors.find(index(id));
                if (it != actors.end())
                    it->second.tick.*flag = true;
            }
        };
        mark("eligibleIds", &Mind::Tick::eligible);
        mark("exposed", &Mind::Tick::exposed);
        mark("engaged", &Mind::Tick::engaged);
        mark("contactIds", &Mind::Tick::contact);
        mark("travel", &Mind::Tick::moving);
        for (auto &[actor, m] : actors)
            m.event(row, clock, actor, "");
        return;
    }
    int id = index(row, "id");
    if (!id)
        return;
    const auto &role = text(row, "role");
    if (e == "moraleHistory" && role == "swat")
        return;
    bool registration = e == "character" || e == "change" || e == "moraleHistory";
    auto actor = actors.find(id);
    if (registration && role != "swat" && role != "suspect" && role != "civilian")
        return;
    if (actor == actors.end()) {
        if (!registration || actors.size() >= max_actors)
            return;
        actor = actors.try_emplace(id, session + "/" + std::to_string(id), role, tuning).first;
        actor->second.metrics = metrics;
    }
    auto &mind = actor->second;
    bool lost = e == "lost" || (registration && mind.role != role);
    if (lost || (e == "character" && field(row, "controllerChanged") == true)) {
        std::erase_if(assignments, [id](const auto &item) { return item.second.owner == id; });
        if (!lost)
            mind.gap(clock);
    }
    if (lost) {
#ifdef HF_DEVELOPMENT
        learned += mind.accepted;
#endif
        const auto &source = mind.character.id();
        for (auto &[_, m] : actors)
            m.witnesses.erase(source);
        actors.erase(actor);
        return;
    }
#ifdef HF_DEVELOPMENT
    if (e == "responseProposal" || e == "reactionProposal" || e == "paceProposal" ||
        e == "stressProposal")
        ++proposals;
    if (e == "responseHeld" || e == "paceHeld" || e == "responseEnd" || e == "restoration" ||
        e == "expressionEnd") {
        auto action = e == "expressionEnd" ? "face" : e == "paceHeld" ? "pace" : text(row, "field");
        auto status = e == "expressionEnd"  ? text(row, "endReason")
                      : e.ends_with("Held") ? "held"
                                            : text(row, "result");
        auto &held = field(row, "heldSeconds");
        mind.follow_up = action + "  " + status +
                         (held.is_number() ? std::format(" {:.1f}s", held.get<double>()) : "");
    }
#endif
    if (e == "expressionEnd") {
        const auto &why = text(row, "endReason");
        if (mind.face && index(row, "proposalSeq") == mind.face &&
            field(row, "censored") == false &&
            (why == "neutral after request" || why == "neutral between samples"))
            mind.face = 0;
        return;
    }
    if (registration || has(tables()["attempts"], e) || e == "responseEnd" || e == "restoration" ||
        e == "cleanBaseline")
        return mind.event(row, clock, id, "");
    if (role != mind.role)
        return;
    if (e == "socialSignal") {
        int sender = index(row, "sender");
        auto witness_source = actors.find(sender);
        if (sender == id || witness_source == actors.end())
            return;
        auto &source = witness_source->second;
        auto cue = field(row, "expression").get_ptr<const string *>();
        if (!cue || (source.role == "swat" && *cue != "downed"))
            return;
        if (source.influenced || (source.face && tables()["expressions"].contains(*cue)))
            return;
        return mind.event(row, clock, id, source.character.id());
    }
    if (!tables()["encounters"].contains(e) && e != "earlyResponse" && e != "cowerAvailability" &&
        e != "playerNoise" && e != "nativeResponse" && e != "encounter" && e != "hesitationChoice")
        return;
    if (role == "swat" && !has(tables()["condition"], e) && e != "encounter" && e != "separation" &&
        e != "reunion")
        return;
    mind.event(row, clock, id, "");
}

string Runtime::frame() {
    if (!seq)
        return {};
    string body = std::format("{} {}\n", session, seq);
    constexpr size_t estimated_actor_bytes = 128;
    body.reserve(body.size() + actors.size() * estimated_actor_bytes);
    auto recommend = [&](const auto &data, const auto &names, char tag, int threshold) {
        if (!enabled || !tuning.learning || data.empty())
            return;
        for (auto team : {"red", "blue", "squad"})
            if (auto it = data.find(team); it != data.end()) {
                auto prediction = it->second.predict();
                auto best = std::ranges::max_element(prediction.probabilities);
                if (prediction.evidence >= threshold && *best >= .70)
                    std::format_to(std::back_inserter(body), "{} {} {} {} {:.8f}\n", tag, team,
                                   names[best - prediction.probabilities.begin()],
                                   prediction.observations, *best);
            }
    };
    recommend(stacks, styles, 'P', 8);
    recommend(priorities, choices, 'L', 4);
    constexpr size_t limit = 65400;
    std::array<size_t, max_actors + 1> offsets;
    size_t count = 0;
    offsets[0] = body.size();
    for (const auto &[id, m] : actors) {
        m.append_frame(body, id, clock, m.character.emotion_at(clock));
        body += '\n';
        offsets[++count] = body.size();
    }
    if (body.size() <= limit)
        return body;

    struct Record {
        int id, priority;
        size_t offset, bytes;
    };
    std::vector<Record> records;
    records.reserve(count);
    for (const auto &[id, m] : actors) {
        auto i = records.size();
        int rank = m.role == "swat" || m.stage == "combat" ? 0
                   : !unavailable(m.stage) && m.intent     ? 1
                                                           : 2;
        records.push_back({id, rank, offsets[i], offsets[i + 1] - offsets[i]});
    }
    if (packed != seq) {
        packed = seq;
        cursor = next_cursor;
    }
    // Reserve part of each frame for actors that priority alone could starve
    auto start = std::ranges::lower_bound(records, cursor, {}, &Record::id);
    std::ranges::rotate(records, start);
    size_t first = 0, guaranteed = 0;
    while (first < records.size() && guaranteed < limit / 3)
        guaranteed += records[first++].bytes;
    next_cursor = records[first % records.size()].id;
    std::ranges::stable_sort(records.begin() + first, records.end(), {}, &Record::priority);
    string output;
    output.reserve(limit);
    output.append(body, 0, offsets[0]);
    size_t included = 0;
    for (const auto &record : records) {
        if (output.size() + record.bytes + sizeof("C 512 512\n") > limit)
            continue;
        output.append(body, record.offset, record.bytes);
        ++included;
    }
    std::format_to(std::back_inserter(output), "C {} {}\n", included, records.size());
    return output;
}

#ifdef HF_DEVELOPMENT
static bool show_performance(const Mind &m, double now) {
    return m.role == "suspect" && !m.protected_actor && !m.stage.empty() && !unavailable(m.stage) &&
           now <= m.valid_until;
}

string Runtime::inspection(int actor) const {
    int updates = learned;
    for (auto &[_, m] : actors)
        updates += m.accepted;
    constexpr size_t limit = 3200;
    string data;
    data.reserve(limit);
    auto out = std::back_inserter(data);
    std::format_to(out, "session={}\nseq={}\nlearned={}\nproposals={}\n", session, seq, updates,
                   proposals);
    auto append_activity = [&](int max_events) {
        int i = 0;
        for (const auto &event : activity) {
            if (i >= max_events)
                break;
            auto size = data.size();
            std::format_to(out, "event{}={}\n", ++i, event);
            if (data.size() > limit) {
                data.resize(size);
                break;
            }
        }
    };
    if (!actor) {
        append_activity(20);
        return data;
    }
    auto it = actors.find(actor);
    if (it == actors.end())
        return data;
    auto &m = it->second;
    auto &c = m.character;
    auto e = c.emotion_at(clock);
    auto d = m.intent ? m.current(clock, e) : Decision{};
    auto a = m.intent ? d.appraisal : m.appraisal(clock, e);
    auto &traits = c.traits();
    auto link = std::ranges::find_if(m.updates,
                                     [&](const auto &update) { return update.second == m.origin; });
    int origin = link == m.updates.end() ? 0 : m.origin;
    std::format_to(
        out,
        "id={}\nrole={}\nprofile={}\npractice={:.2f}\nresilience={:.2f}\n"
        "agency={:.2f}\naffiliation={:.2f}\ncaution={:.2f}\n"
        "valence={:+.2f}\narousal={:.3f}\nfear={:.2f}\nanger={:.2f}\ndistress={:.2f}\ncalm={:.2f}\n"
        "control={:.2f}\nuncertainty={:.2f}\nfamiliarity={:.2f}\nmemory={:+.2f}\n"
        "pressure={:.2f}\nsocial={:+.2f}\ndemand={:.3f}\norigin={}\nfollow={}\n",
        actor, m.role, m.profile, m.practice, m.resilience, traits.agency, traits.affiliation,
        traits.caution, e.valence, e.arousal, e.fear, e.anger, e.distress, e.composure(), a.control,
        a.uncertainty, a.familiarity, a.remembered_adversity, m.pressure, m.social, m.demand,
        origin, m.follow_up);
    std::format_to(
        out,
        "experiences={}\naccepted={}\npatience={:.3f}\ntolerance={:.3f}\nhalfLife={:.2f}\n"
        "valenceGain={:.3f}\narousalGain={:.3f}\nsusceptibility={:.3f}\ndanger={:.3f}\n"
        "bodyDemand={:.3f}\ninjury={:.3f}\nknowledge={:.3f}\noccupation={:.3f}\nplace={:.3f}\n"
        "placePressure={:.3f}\nbias={:+.3f}\nstrain={:+.3f}\nstationary={:+.3f}\n"
        "pausePrior={:+.3f}\nsocialPrior={:+.3f}\n",
        c.experience_count(), m.accepted, m.patience, m.tolerance, traits.half_life,
        traits.valence_sensitivity, traits.arousal_sensitivity, traits.social_susceptibility,
        a.danger, m.body_demand, m.injury, m.knowledge, m.occupation, m.place, m.place_pressure,
        m.bias, m.strain, m.stationary, m.pause_prior, m.social_prior);
    if (auto &body = c.body())
        std::format_to(out, "activation={:.3f}\n", body->activation());
    if (show_performance(m, clock)) {
        auto t = m.task(a, e);
        std::format_to(out, "load={:.3f}\nmotor={:.3f}\nattention={:.3f}\nlatency={:.3f}\n", t.load,
                       t.motor_stability, t.attention_stability, t.latency_cost);
    }
    if (m.weapon_skill >= 0)
        std::format_to(out, "weaponSkill={:.2f}\n", m.weapon_skill);
    if (m.anchor >= 0 && m.floor >= 0)
        std::format_to(out, "stressResponse={:.3f}\n", m.stress);
    if (!c.memory().empty()) {
        auto &cue = c.memory().back();
        std::format_to(
            out,
            "cue={}\nage={:.1f}\ninput={:+.3f}\ngain={:.3f}\nweight={:.2f}\nsensitivity={:.2f}\n"
            "recovered={:.3f}\nresult={:.3f}\nsaturated={}\nhits={}\nwindow={}\n",
            cue.label, clock - cue.time, cue.arousal, m.gain, cue.weight,
            traits.arousal_sensitivity, m.recovered, m.result, m.result == 1,
            std::popcount(m.saturation), std::min<size_t>(16, c.memory().size()));
        std::array<std::string_view, 3> recent{};
        size_t count = 0;
        bool social = false;
        for (auto it = c.memory().rbegin(); it != c.memory().rend(); ++it) {
            if (count == recent.size() || clock - it->time > 30)
                break;
            std::string_view label = it->label;
            if (!it->other_id.empty()) {
                // Only the latest social cue keeps its native expression
                if (social)
                    continue;
                social = true;
                label = m.social_cue;
            }
            if (label.empty() || std::ranges::find(recent, label) != recent.end())
                continue;
            std::format_to(out, "recent{}={} {}\n", char('A' + count), it->time, label);
            recent[count++] = label;
        }
    }
    if (m.intent) {
        std::format_to(out, "cooperate={:.2f}\nhesitate={:.2f}\nwithdraw={:.2f}\n", d.cooperation,
                       d.hesitation, d.withdrawal);
        std::format_to(out, "intent={}\ninitiative={:.3f}\navoidance={:.3f}\npreservation={:.3f}\n",
                       m.intent->seq, d.initiative, d.avoidance, d.self_preservation);
    }
    if (!m.attribution.empty()) {
        auto &last = m.attribution;
        const auto &target = text(last, "target");
        const auto &key = origin ? link->first : target;
        auto belief = c.expectation(key, key == expression || key == witness);
        // The latest update may target a different belief
        std::format_to(out,
                       "expectation={}\nprobability={:.3f}\nspread={:.3f}\nsupport={:.2f}\n"
                       "last={}\nobservation={}\noutcome={}\nprediction={:.3f}\n"
                       "forecast={}\nposterior={:.3f}\nlearnedAt={}\n",
                       key, belief.probability(), belief.uncertainty(), belief.support, target,
                       index(last, "seq"), last.at("outcome").get<bool>(),
                       last.at("prediction").get<double>(), index(last, "forecastSeq"),
                       last.at("posterior").get<double>(), m.learned_at);
        std::format_to(
            out, "witnessed={}\nwasEligible={}\nspreadBefore={:.3f}\nspreadAfter={:.3f}\n",
            last.at("witnessed").get<bool>(), last.at("eligible").get<bool>(),
            last.at("uncertaintyBefore").get<double>(), last.at("uncertaintyAfter").get<double>());
    }
    int count = 0, shown = 0;
    for (auto &[key, f] : m.forecasts) {
        if (clock > f.issued + f.window)
            continue;
        ++count;
        auto size = data.size();
        std::format_to(out, "pending{}={} {:.3f} {:.3f} {:.4f} {}\n", shown + 1, f.seq,
                       f.prediction, f.uncertainty, f.issued + f.window, key);
        if (data.size() > limit)
            data.resize(size);
        else
            ++shown;
    }
    std::format_to(out, "pendingCount={}\n", count);
    append_activity(5);
    return data;
}

Json Mind::sample(int actor, double now, int seq) const {
    auto e = character.emotion_at(now);
    string proposal;
    append_frame(proposal, actor, now, e);
    Json data = {{"proposal", std::move(proposal)},
                 {"evidenceSeq", origin},
                 {"accepted", accepted},
                 {"role", role},
                 {"stage", stage},
                 {"eligible", eligible == true},
                 {"fear", e.fear},
                 {"anger", e.anger},
                 {"distress", e.distress},
                 {"composure", e.composure()},
                 {"valence", e.valence},
                 {"arousal", e.arousal},
                 {"experiences", character.experience_count()}};
    if (auto &body = character.body())
        data["activation"] = body->activation();
    if (show_performance(*this, now)) {
        auto t = task(now, e);
        data["performance"] = {
            {"load", t.load},
            {"motor", t.motor_stability},
            {"attention", t.attention_stability},
            {"latency", t.latency_cost},
            {"pressure", pressure},
            {"practice", practice},
            {"proficiency", weapon_skill >= 0 ? Json(weapon_skill) : Json(nullptr)},
            {"resilience", resilience},
            {"expectation", intent ? strain : 0.}};
    }
    if (intent && intent->seq == seq) {
        auto &d = intent->decision;
        data["decision"] = {{"experience", character.memory().back().label},
                            {"control", d.appraisal.control},
                            {"selfPreservation", d.self_preservation},
                            {"familiarity", d.appraisal.familiarity},
                            {"rememberedAdversity", d.appraisal.remembered_adversity},
                            {"cooperation", d.cooperation},
                            {"hesitation", d.hesitation}};
    }
    if (evaluated == seq && !evidence_log.empty())
        data["learning"] = evidence_log;
    return data;
}

void Runtime::annotate(Json &row) const {
    const auto &event = text(row, "event");
    if (event == "shadowTick") {
        row["diagnostic"] = diagnostic();
        return;
    }
    int actor = index(row, "id");
    if (event == "adminOwner") {
        auto order = assignments.find(index(row, "orderSeq"));
        if (order == assignments.end())
            return;
        const auto &trial = order->second;
        if (trial.forecast == seq)
            row["ownerPrediction"] = {{"id", trial.owner},
                                      {"target", "interruption " + trial.kind},
                                      {"issued", seq},
                                      {"prediction", trial.prior.probability()},
                                      {"eligible", actors.at(trial.owner).eligible == true}};
    }
    if (event == "adminInterrupted")
        actor = index(row, "officer");
    if (event == "adminVerified")
        actor = index(row, "observedOwner");
    auto it = actors.find(actor);
    if (it == actors.end() || it->second.evaluated != seq)
        return;
    auto &m = it->second;
    if (event == "adminInterrupted" || event == "adminVerified")
        row["modelActor"] = actor;
    row["evaluated"] = true;
    if ((m.intent && m.intent->seq == seq) || !m.evidence_log.empty() || event == "character")
        row["model"] = m.sample(actor, clock, seq);
}

Json Runtime::diagnostic() const {
    Json output = Json::object();
    for (auto &[actor, m] : actors) {
        auto &data = output[std::to_string(actor)];
        data = m.sample(actor, clock, seq);
        data["attribution"] = m.attribution;
    }
    return output;
}
#endif

string Runtime::save() const {
    Json data = {{"version", preference_version}};
    auto encode = [](const Preferences &p) {
        auto raw = p.save();
        return Json::binary(std::vector<uint8_t>(raw.begin(), raw.end()));
    };
    for (auto &[k, v] : stacks)
        data["stack"][k] = encode(v);
    for (auto &[k, v] : priorities)
        data["priority"][k] = encode(v);
    string blob;
    Json::to_cbor(data, blob);
    return blob;
}

void Runtime::restore(std::string_view raw) {
    if (raw.empty() || raw.size() > max_preference_bytes)
        throw std::invalid_argument("preference length");
    auto data = Json::from_cbor(raw.begin(), raw.end());
    if (index(data, "version") != preference_version)
        throw std::invalid_argument("preference version");
    auto load = [&](std::string_view key, size_t count) {
        std::map<string, Preferences> result;
        auto group = data.find(key);
        if (group == data.end())
            return result;
        if (!group->is_object())
            throw std::invalid_argument("preference group");
        for (auto &[team, bytes] : group->items()) {
            const auto &binary = bytes.get_binary();
            auto preferences = Preferences::restore(
                {reinterpret_cast<const char *>(binary.data()), binary.size()});
            if ((team != "red" && team != "blue" && (count != 3 || team != "squad")) ||
                preferences.predict().probabilities.size() != count ||
                preferences.discount() != (count == 3 ? 1. : tables()["retention"].get<double>()))
                throw std::invalid_argument("preference categories");
            result.emplace(team, std::move(preferences));
        }
        return result;
    };
    auto saved_stacks = load("stack", 3);
    priorities = load("priority", 2);
    stacks = std::move(saved_stacks);
    changed = false;
}
} // namespace hf
