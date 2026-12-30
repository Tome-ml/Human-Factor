#pragma once
#include "runtime.hpp"
#include <iosfwd>

namespace hf {
struct Metrics {
    struct Actor {
        string role;
        double encounter = -1, hesitation = -1, onset = -1;
        bool combat = false;
    };
    struct Bin {
        int forecasts = 0, outcomes = 0;
        double expected = 0, squared = 0;
    };
    std::array<Bin, 5> bins{};
    std::map<int, Actor> actors;
    std::map<int, string> orders;
    std::map<string, int> counts;
    std::map<string, std::pair<int, int64_t>> intervals;
    double start = -1, last = -1;
    bool gap = false;
    int seq = 0, swat_killed = -1;
    void movement(const string &op, std::istream &in);
    void observe(const Json &row);
    void resolved(double prediction, bool outcome, bool indirect);
    void interval(const string &key, double seconds);
    Json summary() const;
};
} // namespace hf
