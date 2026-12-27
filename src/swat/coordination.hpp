#pragma once
#include "exploration.hpp"
#include "navigation.hpp"
#include <string_view>

namespace hf {
// Unreal object access requires the game thread
class Coordination {
    Navigation routes;
    Exploration exploration;
    std::string mode = "autonomous";
    double since = 0, last = -100, next = 0;
    int team = 0, samples = 0;
    std::string idle(double now, std::istream &in);
    std::string choose(double now, std::istream &in) const;

public:
    bool configure(std::string value);
    std::string evaluate(std::string_view request);
};
} // namespace hf
