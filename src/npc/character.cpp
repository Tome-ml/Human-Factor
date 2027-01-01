#include "runtime.hpp"
#include "metrics.hpp"
#include <regex>

namespace hf {
static Personality variation(const string &id, const string &role, const string &profile,
                             double &tolerance, const Tuning &tuning) {
    auto &v = tables()["profiles"][profile];
    Personality p{v[0], v[1], v[2], v[3], v[4], v[5], v[6]};
    if (role == "swat") {
        auto seed = crc("traits/" + id);
        p.agency = .3 + .4 * (seed & 255) / 255;
        p.affiliation = .3 + .4 * ((seed >> 8) & 255) / 255;
        p.caution = .25 + .5 * ((seed >> 16) & 255) / 255;
        p.social_susceptibility = .5 * p.arousal_sensitivity;
    } else {
        Random r("traits/" + id);
        tolerance = r.uniform(.2, .8);
        p.valence_sensitivity *= r.uniform(.85, 1.15);
        p.arousal_sensitivity *= r.uniform(.85, 1.15);
        p.half_life *= r.uniform(.8, 1.2);
        p.agency = r.uniform(.15, .85);
        p.affiliation = r.uniform(.15, .85);
        p.caution = r.uniform(.15, .85);
        p.social_susceptibility = r.uniform(.15, .85);
    }
    if (tuning.variation) {
        for (double *v : {&p.agency, &p.affiliation, &p.caution, &tolerance})
            *v = unit(.5 + (*v - .5) * (1 + .2 * tuning.variation));
    }
    if (role != "swat") {
        int sensitivity = role == "suspect" ? tuning.stress : tuning.panic;
        p.arousal_sensitivity *= 1 + .15 * sensitivity;
        if (role == "civilian")
            p.half_life /= 1 + .18 * tuning.recovery;
    }
    return p;
}

Mind::Mind(string id, string kind, Tuning options)
    : tuning(options), role(std::move(kind)),
      profile(tables()["order"][crc(id) % tables()["order"].size()]),
      character(id, variation(id, role, profile, tolerance, tuning), tuning.learning, 96) {
    Random r("background/" + id);
    practice = r.beta(3, role == "swat" ? 2 : 3);
    resilience = r.beta(3, 3);
    patience = Random("patience/" + id).beta(3, 3);
}

static string normalize(string s) {
    s.erase(0, s.find_first_not_of(" \n\r\t"));
    s.erase(s.find_last_not_of(" \n\r\t") + 1);
    for (char &c : s)
        if (c >= 'A' && c <= 'Z')
            c += 32;
    return s;
}

const Json &resolve(const string &world) {
    auto &data = tables();
    static const Json none;
    auto path = normalize(world);
    if (path.starts_with("world "))
        path.erase(0, 6);
    auto split = path.find('.');
    auto package = std::string_view(path).substr(0, split);
    auto leaf = package.substr(package.rfind('/') + 1);
    if (split != string::npos && split + 1 < path.size() &&
        std::string_view(path).substr(split + 1) != leaf)
        return none;
    auto &missions = data["missions"];
    auto &direct = field(missions, package);
    if (!direct.is_null() || package == leaf)
        return direct;
    auto &m = field(missions, leaf);
    if (!m.is_array() || m.empty() || !m[0].is_string() || package.find("//") != string::npos ||
        package.find("/../") != string::npos)
        return none;
    const auto &root = text(data["roots"], m[0].get_ref<const string &>());
    return !root.empty() && package.starts_with(root) && package.size() > root.size() &&
                   package[root.size()] == '/'
               ? m
               : none;
}

static string context(const string &role, const Json &native) {
    const auto &source = text(native, "source");
    if (source != "GetAIArchetype" && source != "Archetype")
        return {};
    string path = normalize(text(native, "asset"));
    string leaf = path.substr(path.rfind('.') + 1);
    if (!leaf.starts_with(role + "_") ||
        std::string_view(path).substr(path.rfind(' ') + 1) !=
            "/game/blueprints/ai/archetypes/core/" + leaf + "." + leaf)
        return {};
    string key = leaf.substr(role.size() + 1);
    if (!field(tables()["contexts"], role).contains(key))
        return {};
    if (field(native, "name").is_null())
        return key;
    string name = normalize(text(native, "name"));
    return name == key || name == leaf || name == key + " " + role || name == role + " " + key ||
                   (!name.empty() && name == text(tables()["core"], leaf))
               ? key
               : "";
}

void Mind::identify(const Json &row, double now) {
    protected_actor = field(row, "protected") == true;
    observation_only =
        role == "swat" && row.contains("officerKind") && text(row, "officerKind") != "squad";
    auto &native = field(row, "nativeArchetype");
    string key = context(role, native);
    if (archetype != key) {
        archetype = std::move(key);
        intent.reset();
        previous.reset();
    }
    arrive(row, now);
    weapon_skill = -1.;
    if (role != "suspect" || archetype.empty() || archetype == "noncompliant")
        return;
    auto &accuracy = field(native, "Accuracy");
    double skill = .5 + .7 * (practice - .5) + tables()["training"].value(archetype, 0.);
    if (field(native, "bAccuracyOverride") == true && accuracy.is_number() && accuracy >= 0 &&
        accuracy <= 180)
        skill += .08 * std::max(-1., 1 - accuracy.get<double>() / 3.5);
    weapon_skill = unit(skill);
}

void Mind::arrive(const Json &row, double now) {
    if (!mission.empty())
        return;
    auto &map = resolve(text(row, "world"));
    if (arrival == past || !map.is_null())
        arrival = now;
    if (map.is_null())
        return;
    mission = map[0].get_ref<const string &>();
    Random random("scene/" + mission + "/" + character.id());
    auto center = [&](int i) {
        double civilian = map[1][i], suspect = map[2][i];
        return role == "swat" ? .2 * (civilian + suspect) : role == "civilian" ? civilian : suspect;
    };
    double spread = 7 + std::min(6., std::abs(center(1)) / 3);
    auto sample = [&](int i) { return (center(i) + random.triangular(spread)) / 100; };
    scene = {sample(0), sample(1), sample(2), sample(3)};
    if (role == "civilian") {
        Random routine("routine/" + character.id());
        knowledge = map[3].get<double>() + routine.uniform(-.23, .23);
        occupation = map[4].get<double>() + routine.uniform(-.18, .18);
    }
}

double Mind::scene_weight(double now) const {
    return mission.empty() ? 0 : fade(now - arrival, 240) / (1 + character.experience_count() / 5.);
}

std::pair<double, double> Mind::starting_context(double w) const {
    double control = 0, uncertainty = 0;
    auto &context = field(field(tables()["contexts"], role), archetype);
    if (context.is_array()) {
        double weight = 1 / (1 + character.experience_count() / 4.);
        control = context[0].get<double>() * weight;
        uncertainty = context[1].get<double>() * weight;
    }
    // Specific character evidence takes precedence on mixed maps
    double scene_bias = control || uncertainty ? .5 * w : w;
    control += scene.control * scene_bias;
    uncertainty += scene.uncertainty * scene_bias;
    if (role == "civilian") {
        control += .18 * knowledge * w + .10 * place;
        uncertainty += .17 * occupation * w + .16 * place_pressure - .09 * place;
    }
    return {control, uncertainty};
}

void Mind::gap(double now) {
    forecasts.clear();
    for (auto &[_, source] : witnesses)
        source.distress = 0;
    if (influenced)
        lasting = true;
    travelling = false;
    interrupted = engaged = contact = past;
    floor = -1;
    stress = strain = 0;
    place = place_pressure = demand = body_demand = 0;
    valid_until = now;
    if (!unavailable(stage))
        stage.clear();
    anchor = -1;
    eligible.reset();
    intent.reset();
    previous.reset();
}

void Mind::integrate(double now) {
    double dt = now - clock;
    bool first = clock == past;
    clock = now;
    if (first)
        return character.advance(now);
    if (dt <= 0)
        return;
    double d = demand, b = body_demand;
    if ((stage == "alert" || stage == "suspicious") && b > 0 && b <= tables()["demand"][stage]) {
        double x = dt * std::log(2.) / 18, loss = -std::expm1(-x);
        d *= loss / x;
        demand *= 1 - loss;
        body_demand *= 1 - loss;
    }
    double half = 90 / (1 + scene.recovery * scene_weight(now));
    double x = dt * std::log(2.) / half;
    double residual = d + (pressure - d) * (-std::expm1(-x) / x);
    double rate = (1 - residual * (.45 + .15 * stress)) * (1 - .25 * residual * strain);
    character.advance(now, std::min(1., rate), d);
    pressure = d + (pressure - d) * fade(dt, half);
    social *= fade(dt, 25);
}

void Mind::advance(const Json &row, const string &event, double now, int actor) {
    if (clock != past && clock < valid_until && valid_until < now)
        integrate(valid_until);
    if (now > valid_until) {
        contact = past;
        if (!unavailable(stage))
            stage.clear();
        demand = body_demand = 0;
        eligible.reset();
    }
    integrate(now);
    auto &levels = tables()["demand"];
    if (event == "shadowTick") {
        string key = std::to_string(actor);
        if (field(row, "eligibleIds").is_array())
            eligible = tick.eligible;
        else
            eligible.reset();
        engaged = tick.engaged ? now + 3 : past;
        contact = tick.contact ? now + 3 : past;
        const auto &reported = text(field(row, "stages"), key);
        const auto &level = field(levels, reported);
        std::string_view next = reported;
        if (level.is_null() && reported != "calm" && !unavailable(reported))
            next = unavailable(stage) ? std::string_view(stage) : std::string_view{};
        auto &hp = field(field(row, "health"), key);
        injury = hp.is_number() && hp >= 0 && hp <= 1 ? 1 - hp.get<double>() : 0;
        if (stage != next) {
            stage = next;
            since = now;
            if (unavailable(stage)) {
                intent.reset();
                eligible = false;
            }
        }
        demand = level.is_null() ? 0. : level.get<double>();
        if (stage == "alert" || stage == "suspicious")
            demand *= fade(now - since, 18);
        body_demand = demand;
        const auto &key_stress = text(tables()["stress"], "aggressiveStimulus");
        if (tick.exposed && stage != "inactive" && stage != "surrendered") {
            if (stage != "unknown")
                body_demand = std::max(demand, .68);
            demand = std::max(demand, .68 + .12 * character.expectation(key_stress).influence());
        }
        if (demand)
            demand *= 1 + .12 * character.expectation(direction).influence();
        if (role == "civilian") {
            const auto &here = text(field(row, "places"), key);
            static const std::regex grid("-?[0-9]{1,7}/-?[0-9]{1,7}/-?[0-9]{1,7}");
            if (tuning.memory && !here.empty() && stage != "inactive" && stage != "unknown" &&
                std::regex_match(here, grid))
                std::tie(place, place_pressure) = character.context(here, now, body_demand);
            else
                place = place_pressure = 0;
            if (travelling && !tick.moving && !level.is_null())
                interrupted = now;
            if (unavailable(stage) || now - interrupted > 35)
                interrupted = past;
            travelling = tick.moving;
        }
        valid_until = now + 3;
        if (stage == "combat" || tick.exposed)
            origin = std::max({origin, update_seq(direction), update_seq(key_stress)});
        return;
    }
    if (auto &active = field(row, "eligible"); active.is_boolean())
        eligible = active.get<bool>();
    else if (event == "character")
        eligible.reset();
    if (event == "visualContact") {
        contact = std::min(now + 3, valid_until);
    } else if (event == "settled") {
        contact = past;
        stage = "surrendered";
        demand = body_demand = 0;
    } else if (event == "character" || event == "change" || event == "encounter") {
        const auto &next = text(row, "stage");
        const auto &level = field(levels, next);
        if (next != stage && (!level.is_null() || unavailable(next) || next == "calm")) {
            stage = next;
            since = now;
            demand = body_demand = level.is_null() ? 0. : level.get<double>();
            valid_until = now + 3;
            if (unavailable(stage)) {
                contact = past;
                intent.reset();
            }
        }
        if (event == "encounter")
            return;
        auto &s = field(row, "stress");
        if (adjusted(row) || !s.is_number() || s < 0) {
            floor = anchor = -1;
            stress = 0;
        } else {
            anchor = s;
            floor = floor < 0 ? anchor : std::min(floor, anchor);
            stress = (anchor - floor) / (1 + (anchor - floor));
        }
    }
}

int Mind::update_seq(const string &key) const {
    auto it = updates.find(key);
    return it == updates.end() ? 0 : it->second;
}

void Mind::remember(int seq, double now, const Decision &d, int evidence) {
#ifdef HF_DEVELOPMENT
    gain = d.appraisal.gain();
    result = d.emotion.arousal;
    saturation = uint16_t((saturation << 1) | (result == 1));
#endif
    previous = intent;
    intent = Intent{seq, now, d};
    origin = evidence;
}

static const string &pause_key(const Json &row, const string &name) {
    static const string empty;
    const auto &hesitating = field(row, "hesitating");
    if (!hesitating.is_boolean())
        return empty;
    const auto &targets = field(tables()["targets"], name);
    return targets.is_array() ? targets[hesitating == true ? 1 : 0].get_ref<const string &>()
                              : empty;
}

void Mind::receive(const Json &row, double now, const string &source, int episode,
                   const string &pause) {
    const auto &cue = text(row, "expression");
    auto &pair = tables()["social"][cue];
    const auto &kind = pair[0].get_ref<const string &>();
    auto type = kind == "alarm"       ? Expression::alarm
                : kind == "ambiguity" ? Expression::ambiguity
                                      : Expression::reassurance;
    double modifier = kind == "reassurance" ? scene.reassurance : scene.uncertainty;
    double affinity = field(row, "squad") == true ? character.traits().affiliation : 0;
    double amount = unit(pair[1].get<double>() * (1 + modifier * scene_weight(now)) *
                         (1 + .32 * affinity - .20 * practice) *
                         (role == "civilian" ? 1 + .22 * tuning.influence : 1));
    const auto &target = tables()["expressions"].contains(cue) ? expression : witness;
    std::optional<Expectation> prior;
    if (target == expression || cue == "flight" || cue == "cooperation")
        prior = character.expectation(target, true);
    stationary = character.expectation(freeze).influence();
#ifdef HF_DEVELOPMENT
    double before = character.emotion_at(now).arousal;
#endif
    auto result = character.receive(
        {now, source + "/" + std::to_string(episode), source, character.id(), type, amount},
        tuning.memory, prior);
    if (!result)
        return;
#ifdef HF_DEVELOPMENT
    recovered = before;
    social_cue = cue;
#endif
    if (metrics)
        ++metrics->counts[role + "Signals"];
    double w = character.memory().back().weight;
    double sign = kind == "alarm" ? 1 : kind == "ambiguity" ? .5 : -1;
    social += w * (sign - social);
    strain = 0;
    pause_prior = pause.empty() ? 0 : character.expectation(pause).influence();
    social_prior = prior ? prior->influence() : 0;
    bias = prior ? 2 * prior->probability() - 1 : 0;
    if (sign < 0)
        pressure *= 1 - w;
    else
        pressure += (1 - pressure) * w * sign * .25;
    int linked = std::max({prior ? update_seq(target) : 0, update_seq(freeze), update_seq(pause)});
    remember(index(row, "seq"), now, *result, linked);
}

void Mind::respond(const Json &row, double now, const Json &effect, const string &cue,
                   const string &pause) {
    const auto &label = effect[0].get_ref<const string &>();
    if (cue == "moraleHistory" && !history.insert(text(row, "reasonKey")).second)
        return;
    if (adjusted(row))
        return;
    if (cue == "aggressiveStimulus")
        threat = now;
    if (cue == "moraleHistory" && now - threat <= 2)
        return;
    remaining = std::min(.35, remaining + .35 * (now - budget));
    budget = now;
    if (remaining <= 0)
        return;
    if (auto it = labels.find(label); it != labels.end() && now - it->second < 1)
        return;
    auto before = character.emotion_at(now);
    double v = effect[1], a = effect[2], intensity = std::max(std::abs(v), std::abs(a));
    double scale = std::min(1., remaining / intensity);
    if (v)
        scale = std::min(scale, (v > 0 ? 1 - before.valence : 1 + before.valence) / std::abs(v));
    else if (a > 0)
        scale = std::min(scale, (1 - before.arousal) / a);
    if (scale <= 0)
        return;
    labels[label] = now;
    double w = scene_weight(now);
    auto [control, uncertainty] = starting_context(w);
    if (a > 0)
        scale =
            std::min(remaining / intensity, scale * (1 + w * scene.uncertainty * (1 - resilience)));
    remaining = std::max(0., remaining - intensity * scale);
    const auto &stimulus = text(tables()["stress"], cue);
    const auto &target =
        cue == "visualContact" && field(row, "localPlayer") == true ? player : stimulus;
    std::optional<Expectation> prior;
    if (!target.empty())
        prior = character.expectation(target);
    int source = update_seq(target);
    if ((!stimulus.empty() || cue == "encounter") && (!prior || !prior->observations)) {
        auto trend = character.expectation(direction);
        if (trend.observations) {
            source = update_seq(direction);
            prior = trend;
        }
    }
    stationary = character.expectation(freeze).influence();
    if (cue == "separation" || cue == "reunion")
        scale *= (.45 + character.traits().affiliation) * (1 - .25 * practice);
    pause_prior = pause.empty() ? 0 : character.expectation(pause).influence();
    strain = prior ? prior->influence() : 0;
    bias = prior ? 2 * prior->probability() - 1 : 0;
    social_prior = 0;
    int linked = std::max({update_seq(freeze), source, update_seq(pause)});
    if (cue != "moraleHistory" && !has(tables()["condition"], cue) && cue != "settled" &&
        cue != "resumed" && cue != "separation" && cue != "reunion") {
        auto forecast = character.expectation(response);
        linked = std::max(linked, update_seq(response));
        strain += .25 * (1 - std::abs(strain)) * forecast.influence();
        if (!prior || !prior->observations) {
            bias = 2 * forecast.probability() - 1;
            if (!forecast.observations && witnessed_at < now && now - witnessed_at <= 90) {
                auto other = character.expectation(last_witness, true);
                double decay = fade(now - witnessed_at, 30);
                bias = (other.probability() - .5) * decay;
                social_prior = other.influence() * decay;
                linked = std::max(linked, update_seq(last_witness));
            }
        }
    }
    Experience e{now,
                 label,
                 v * scale,
                 a * scale,
                 {},
                 unit(.5 + control - .15 * strain),
                 unit(.5 + (.5 - tolerance) * .5 + uncertainty + .2 * social),
                 std::max(0., -v)};
    auto d = character.respond(e, tuning.memory, prior);
#ifdef HF_DEVELOPMENT
    recovered = before.arousal;
#endif
    pressure +=
        (1 - pressure) * std::max({0., -e.valence, e.arousal}) * (1 - .5 * d.appraisal.familiarity);
    remember(index(row, "seq"), now, d, linked);
}

void Mind::event(const Json &row, double now, int actor, const string &sender) {
#ifdef HF_DEVELOPMENT
    evaluated = index(row, "seq");
    evidence_log.clear();
#endif
    const auto &name = text(row, "event");
    auto &t = tables();
    if (name == "character" || name == "cowerAvailability") {
        cower = role == "civilian" && index(row, "cowerActivities");
        if (name == "cowerAvailability")
            return;
        identify(row, now);
    }
    const auto &effect = field(t["encounters"], name);
    const bool encounter = !effect.is_null();
    if ((stage == "inactive" || stage == "unknown") &&
        (name == "playerNoise" || name == "socialSignal" || name == "moraleHistory" ||
         name == "nativeResponse" || name == "earlyResponse" || name == "hesitationChoice" ||
         (encounter && name != "settled" && name != "resumed")))
        return;
    int episode = 0;
    if (name == "socialSignal") {
        if (!tuning.social)
            return;
        const auto &cue = text(row, "expression");
        episode = index(row, "episode");
        if (field(row, "influenced") != false || sender.empty() || sender == character.id() ||
            text(row, "sense") != "sight" || !episode || !t["social"].contains(cue))
            return;
        auto &source = witnesses[sender];
        if (episode <= source.episode)
            return;
        if (cue == "settledFace") {
            if (!source.distress || source.distress != index(row, "priorEpisode"))
                return;
            source.distress = 0;
        } else if (cue == "afraidFace" || cue == "distressFace")
            source.distress = episode;
        source.episode = episode;
    } else if (encounter) {
        auto [it, inserted] = cues.try_emplace(name, now);
        if (!inserted && it->second == now)
            return;
        it->second = now;
    }
    const Json *stimulus = &effect;
    if (name == "encounter") {
        stimulus = &field(t["onsets"], text(row, "stage"));
        if (stimulus->is_null())
            return;
    } else if (name == "moraleHistory" && text(row, "kind") == "damage")
        stimulus = &field(t["effects"], text(row, "reasonKey"));
    const bool attempt = name != "shadowTick" && has(t["attempts"], name);
    if (name == "nativeResponse" || name == "hesitationChoice") {
        if (auto &active = field(row, "eligible"); active.is_boolean())
            eligible = active.get<bool>();
    } else if (!attempt && name != "playerNoise" && name != "restoration" &&
               name != "responseEnd" && name != "cleanBaseline")
        advance(row, name, now, actor);
    const auto &pause = pause_key(row, name);
    if (name == "socialSignal")
        receive(row, now, sender, episode, pause);
    else if (!stimulus->is_null())
        respond(row, now, *stimulus, name, pause);
    evidence(row, name, now, attempt, pause);
}
} // namespace hf
