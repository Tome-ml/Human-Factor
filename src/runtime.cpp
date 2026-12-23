#include "runtime.hpp"
#include "tables.hpp"
#include <bit>
#include <format>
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
        (interrupted && why != "activity released" && why != "obstructed"))
        return;
    auto key = "interruption " + kind;
    mind.character.learn(key, interrupted, false, tables()["retention"]);
    mind.event({{"event", interrupted ? "workInterrupted" : "workResolved"}, {"seq", seq}}, clock,
               actor, "");
#ifdef HF_DEVELOPMENT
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
    ++learned;
#endif
}

bool Runtime::observe(const Json &row) {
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
        if (std::find(retired.begin(), retired.end(), current) != retired.end() ||
            !std::regex_match(current, name))
            return false;
        if (retired.size() == 64)
            retired.pop_front();
        retired.push_back(session);
        session = current;
        actors.clear();
        packed = cursor = next_cursor = 0;
#ifdef HF_DEVELOPMENT
        learned = proposals = 0;
#endif
        assignments.clear();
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
    dispatch(row, e);
    return true;
}

void Runtime::dispatch(const Json &row, const string &e) {
    if (e == "commandChoice" || e == "adminChoice") {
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
        if (!registration || actors.size() >= 512)
            return;
        actor = actors.try_emplace(id, session + "/" + std::to_string(id), role).first;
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
        for (auto &[_, m] : actors) {
            m.episodes.erase(mind.character.id());
            m.distress.erase(mind.character.id());
        }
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
        const auto &cue = text(row, "expression");
        if (!field(row, "expression").is_string() || (source.role == "swat" && cue != "downed"))
            return;
        if (source.influenced || (source.face && tables()["expressions"].contains(cue)))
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
    string body = session + " " + std::to_string(seq) + "\n";
    auto recommend = [&](const auto &data, const auto &names, char tag, int threshold) {
        for (auto team : {"red", "blue", "squad"})
            if (auto it = data.find(team); it != data.end()) {
                auto p = it->second.predict();
                auto best = std::max_element(p.probabilities.begin(), p.probabilities.end());
                if (p.evidence >= threshold && *best >= .70)
                    body +=
                        std::format("{} {} {} {} {:.8f}\n", tag, team,
                                    names[best - p.probabilities.begin()], p.observations, *best);
            }
    };
    recommend(stacks, styles, 'P', 8);
    recommend(priorities, choices, 'L', 4);
    constexpr size_t limit = 65400;
    struct Record {
        int id, priority;
        size_t offset, bytes;
    };
    std::vector<Record> records;
    records.reserve(actors.size());
    const auto header = body.size();
    for (const auto &[id, m] : actors) {
        auto begin = body.size();
        m.append_frame(body, id, clock, m.character.emotion_at(clock));
        body += '\n';
        int rank = m.role == "swat" || m.stage == "combat" ? 0
                   : !unavailable(m.stage) && m.intent     ? 1
                                                           : 2;
        records.push_back({id, rank, begin, body.size() - begin});
    }
    if (body.size() <= limit)
        return body;
    if (packed != seq) {
        packed = seq;
        cursor = next_cursor;
    }
    // Rotation gives low-priority actors space in capped frames
    auto start = std::lower_bound(records.begin(), records.end(), cursor,
                                  [](auto &a, int id) { return a.id < id; });
    std::rotate(records.begin(), start, records.end());
    size_t first = 0, guaranteed = 0;
    while (first < records.size() && guaranteed < limit / 3)
        guaranteed += records[first++].bytes;
    next_cursor = records[first % records.size()].id;
    std::stable_sort(records.begin() + first, records.end(),
                     [](auto &a, auto &b) { return a.priority < b.priority; });
    string output = body.substr(0, header);
    size_t included = 0;
    for (const auto &record : records) {
        if (output.size() + record.bytes + sizeof("C 512 512\n") > limit)
            continue;
        output.append(body, record.offset, record.bytes);
        ++included;
    }
    return output + std::format("C {} {}\n", included, records.size());
}

#ifdef HF_DEVELOPMENT
string Runtime::inspection(int actor) const {
    int updates = learned;
    for (auto &[_, m] : actors)
        updates += m.accepted;
    auto data = std::format("session={}\nseq={}\nlearned={}\nproposals={}\n", session, seq, updates,
                            proposals);
    auto it = actors.find(actor);
    if (it == actors.end())
        return data;
    auto &m = it->second;
    auto &c = m.character;
    auto e = c.emotion_at(clock);
    auto d = m.intent ? m.current(clock, e) : Decision{};
    auto a = m.intent ? d.appraisal : m.appraisal(clock, e);
    auto &traits = c.traits();
    data += std::format(
        "id={}\nrole={}\nprofile={}\npractice={:.2f}\nresilience={:.2f}\n"
        "agency={:.2f}\naffiliation={:.2f}\ncaution={:.2f}\n"
        "valence={:+.2f}\narousal={:.3f}\nfear={:.2f}\nanger={:.2f}\ndistress={:.2f}\ncalm={:.2f}\n"
        "control={:.2f}\nuncertainty={:.2f}\nfamiliarity={:.2f}\nmemory={:+.2f}\n"
        "pressure={:.2f}\nsocial={:+.2f}\ndemand={:.3f}\norigin={}\nfollow={}\n",
        actor, m.role, m.profile, m.practice, m.resilience, traits.agency, traits.affiliation,
        traits.caution, e.valence, e.arousal, e.fear, e.anger, e.distress, e.composure(), a.control,
        a.uncertainty, a.familiarity, a.remembered_adversity, m.pressure, m.social, m.demand,
        m.origin, m.follow_up);
    if (m.weapon_skill >= 0)
        data += std::format("weaponSkill={:.2f}\n", m.weapon_skill);
    if (!c.memory().empty()) {
        auto &cue = c.memory().back();
        data += std::format(
            "cue={}\nage={:.1f}\ninput={:+.3f}\ngain={:.3f}\nweight={:.2f}\nsensitivity={:.2f}\n"
            "recovered={:.3f}\nresult={:.3f}\nsaturated={}\nhits={}\nwindow={}\n",
            cue.label, clock - cue.time, cue.arousal, m.gain, cue.weight,
            c.traits().arousal_sensitivity, m.recovered, m.result, m.result == 1,
            std::popcount(m.saturation), std::min<size_t>(16, c.memory().size()));
    }
    if (m.intent) {
        data += std::format("cooperate={:.2f}\nhesitate={:.2f}\nwithdraw={:.2f}\n", d.cooperation,
                            d.hesitation, d.withdrawal);
    }
    if (!m.attribution.empty()) {
        auto &last = m.attribution;
        auto key = text(last, "target");
        for (auto &[label, source] : m.updates)
            if (m.origin && source == m.origin)
                key = label;
        auto belief = c.expectation(key, key == expression || key == witness);
        data += std::format("expectation={}\nprobability={:.3f}\nspread={:.3f}\nsupport={:.2f}\n"
                            "last={}\nobservation={}\noutcome={}\nprediction={:.3f}\n",
                            key, belief.probability(), belief.uncertainty(), belief.support,
                            text(last, "target"), index(last, "seq"),
                            field(last, "outcome") == true, last.at("prediction").get<double>());
    }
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
    if (role == "suspect" && !protected_actor && stage != "" && !unavailable(stage) &&
        now <= valid_until) {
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
    auto blob = Json::to_cbor(data);
    return string(blob.begin(), blob.end());
}

void Runtime::restore(std::string_view raw) {
    if (raw.empty() || raw.size() > 8192)
        throw std::invalid_argument("preference length");
    auto data = Json::from_cbor(raw.begin(), raw.end());
    if (index(data, "version") != preference_version)
        throw std::invalid_argument("preference version");
    auto load = [&](string key, size_t count) {
        std::map<string, Preferences> result;
        if (data.contains(key) && !data.at(key).is_object())
            throw std::invalid_argument("preference group");
        for (auto &[team, bytes] : field(data, key).items()) {
            auto &binary = bytes.get_binary();
            auto p = Preferences::restore(string(binary.begin(), binary.end()));
            if ((team != "red" && team != "blue" && (count != 3 || team != "squad")) ||
                p.predict().probabilities.size() != count ||
                p.discount() != (count == 3 ? 1. : tables()["retention"].get<double>()))
                throw std::invalid_argument("preference categories");
            result.emplace(team, std::move(p));
        }
        return result;
    };
    auto first = load("stack", 3);
    priorities = load("priority", 2);
    stacks = std::move(first);
    changed = false;
}
} // namespace hf
