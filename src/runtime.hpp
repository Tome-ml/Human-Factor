#pragma once

#include <semblance/semblance.hpp>
#include <json.hpp>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <deque>
#include <map>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include <utility>

namespace hf {
using Json = nlohmann::json;
using std::string;
using namespace semblance;

const Json &tables();
uint32_t crc(std::string_view);
inline const Json &field(const Json &row, std::string_view name) {
    static const Json empty;
    auto it = row.find(name);
    return it == row.end() ? empty : *it;
}
inline const string &text(const Json &row, std::string_view name) {
    auto &v = field(row, name);
    static const string empty;
    return v.is_string() ? v.get_ref<const string &>() : empty;
}
inline bool adjusted(const Json &row) {
    auto &source = field(row, "stressSource");
    return !field(row, "adjustmentSeq").is_null() || (!source.is_null() && source != "native");
}
inline int index(const Json &v) {
    return v.is_number_integer() && v > 0 && v <= INT32_MAX ? v.get<int>() : 0;
}
inline int index(const Json &row, std::string_view name) {
    return index(field(row, name));
}
inline double unit(double x) {
    return std::clamp(x, 0., 1.);
}
inline int nearest(double x) {
    return int(std::nearbyint(x));
}
inline double fade(double dt, double half) {
    return std::pow(.5, dt / half);
}
inline bool has(const Json &values, const string &key) {
    if (!values.is_array())
        return false;
    return std::ranges::any_of(values, [&](const Json &value) {
        auto s = value.get_ptr<const string *>();
        return s && *s == key;
    });
}
inline bool unavailable(const string &stage) {
    return stage == "inactive" || stage == "unknown" || stage == "surrendered";
}
inline constexpr double past = -1e30;
inline const string direction = "next active stress change", player = "aggressive noise",
                    response = "own flight", witness = "seen flight",
                    expression = "seen distress vs hesitation",
                    freeze = "stationary vs moving hesitation";

const Json &resolve(const string &world);

struct Tuning {
    bool learning = true, memory = true, social = true;
    int variation = 0, aggression = 0, preservation = 0, stress = 0, surrender = 0, reaction = 0,
        hesitation = 0, morale = 0, compliance = 0, panic = 0, flight = 0, influence = 0,
        recovery = 0, spacing = 0;
    Tuning() = default;
    explicit Tuning(const Json &);
};

struct Metrics;
struct Forecast {
    int seq;
    double issued, window, anchor;
    double prediction = 0, uncertainty = 0;
};
struct Scene {
    double control = 0, uncertainty = 0, reassurance = 0, recovery = 0;
};
struct Intent {
    int seq;
    double time;
    Decision decision;
};

struct Proposal {
    double recovery = 0, blend = 0, duration = 0, willingness = 0;
    // Percent changes from native values, with -1 reserved for an unavailable cone
    double cone = -1, hold = 0, help = 0, orient = 0, turn = 0, settle = 0, tracking = 0;
    int seq = 0, face = 0, pause = 320, pace = 0, scout = 0;
    std::array<int, 3> duties{};
    bool active = false, combat_timing = false;
};

struct Mind {
    struct Tick {
        bool eligible = false, exposed = false, engaged = false, contact = false, moving = false;
    } tick;
    Tuning tuning;
    Metrics *metrics = nullptr;
    string role, profile;
    double practice = 0, resilience = 0, patience = 0, tolerance = .5, weapon_skill = -1.;
    Character character;
    Scene scene;
    string mission, archetype, stage, last_witness;
    double arrival = past, knowledge = 0, occupation = 0, place = 0, place_pressure = 0;
    bool protected_actor = false, travelling = false, cower = false, influenced = false,
         lasting = false;
    bool observation_only = false;
    int face = 0, action = 0, accepted = 0, origin = 0;
    std::optional<bool> eligible;
    double interrupted = past, clock = past, valid_until = past, since = past, engaged = past,
           contact = past;
    double injury = 0, pressure = 0, social = 0, stress = 0, demand = 0, body_demand = 0;
    double bias = 0, strain = 0, stationary = 0, pause_prior = 0, social_prior = 0,
           witnessed_at = past;
    double anchor = -1, floor = -1, remaining = .35, budget = past, threat = past, restored = past;
    std::optional<Intent> intent, previous;
    std::map<string, double> labels, cues;
    struct Witness {
        int episode = 0, distress = 0;
    };
    std::map<string, Witness> witnesses;
    std::map<string, int> updates;
    std::map<int, string> temporary;
    std::map<string, Forecast> forecasts;
    std::set<string> history;
#ifdef HF_DEVELOPMENT
    int evaluated = 0;
    double recovered = 0, result = 0, gain = 0, learned_at = 0;
    uint16_t saturation = 0;
    string follow_up, social_cue;
    Json attribution, evidence_log;
    Json sample(int actor, double now, int seq) const;
#endif
    Mind(string id, string role, Tuning = {});
    void event(const Json &, double now, int actor, const string &sender);
    void identify(const Json &, double);
    void arrive(const Json &, double);
    void integrate(double);
    void advance(const Json &, const string &event, double, int);
    int update_seq(const string &) const;
    void remember(int, double, const Decision &, int evidence);
    void respond(const Json &, double, const Json &effect, const string &cue, const string &pause);
    void receive(const Json &, double, const string &source, int episode, const string &pause);
    void evidence(const Json &, const string &event, double, bool attempt, const string &pause);
    void gap(double);
    double scene_weight(double) const;
    std::pair<double, double> starting_context(double weight) const;
    Appraisal appraisal(double now, const Emotion &) const;
    Decision current(double now, const Emotion &) const;
    Performance task(const Appraisal &, const Emotion &) const;
    Performance task(double now, const Emotion &emotion) const {
        return task(appraisal(now, emotion), emotion);
    }
    Proposal propose(const Emotion &, double now) const;
    void append_frame(string &out, int actor, double now, const Emotion &) const;
};

class Runtime {
    static constexpr auto max_actors = 512u;
    Tuning tuning;
    bool enabled = true;
    std::map<int, Mind> actors;
    std::deque<string> retired;
    string session;
    int seq = 0, packed = 0, cursor = 0, next_cursor = 0;
    double clock = past;
    struct Assignment {
        int target;
        string kind;
        int owner = 0;
        bool dispatched = false;
        double issued = 0;
#ifdef HF_DEVELOPMENT
        int forecast = 0;
        Expectation prior;
#endif
    };
    std::map<int, Assignment> assignments;
    std::map<string, Preferences> stacks, priorities;
    bool changed = false;
    void dispatch(const Json &, const string &event);
    void admin(const Json &, const string &event);

public:
    static constexpr auto max_sample_bytes = 262144u;
    static constexpr auto max_preference_bytes = 8192u;
    Metrics *metrics = nullptr;
    void clear_actors();
    bool observe(const Json &row, const Json *live = nullptr);
    string frame();
    string save() const;
    void restore(std::string_view);
    bool dirty() const { return changed; }
    void saved() { changed = false; }
    auto &minds() { return actors; }
    const auto &minds() const { return actors; }
#ifdef HF_DEVELOPMENT
    int learned = 0, proposals = 0;
    std::deque<string> activity;
    string inspection(int actor) const;
    Json diagnostic() const;
    void annotate(Json &row) const;
#endif
};
} // namespace hf
