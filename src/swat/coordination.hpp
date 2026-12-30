#pragma once
#include "exploration.hpp"
#include "navigation.hpp"
#include <filesystem>
#include <string_view>

namespace hf {
class Coordination {
    Navigation routes;
    Exploration exploration;
    std::string mode = "autonomous";
    std::string config = "missing";
    double since = 0, last = -100, next = 0;
    int team = 0, samples = 0, initiative = 0;
    std::string idle(double now, std::istream &in);
    std::string choose(double now, std::istream &in) const;

public:
    const Exploration &surveyed() const { return exploration; }
    void set_initiative(int level) { initiative = level - 2; }
    void load_mode(const std::filesystem::path &directory);
    bool configure(std::string value);
    std::string evaluate(std::string_view request);
};
} // namespace hf
