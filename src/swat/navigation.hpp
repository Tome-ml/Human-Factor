#pragma once
#include <iosfwd>
#include <map>
#include <string>

namespace hf {
struct RoutePosition {
    std::string cell;
    double x, y, z, at;
};

class Navigation {
    struct Node {
        double seen = 0, review = 0, served = 0;
        std::string destination;
        std::map<std::string, double> paths, avoid;
        bool blocked(const std::string &cell, double now) const {
            if (review > now)
                return true;
            auto it = avoid.find(cell);
            return it != avoid.end() && it->second > now;
        }
        void connect(const std::string &cell, double now) {
            paths[cell] = now;
            avoid.erase(cell);
            review = 0;
        }
    };
    std::map<int, RoutePosition> tracks;
    std::map<std::string, Node> nodes;
    std::map<int, double> relocated;
    double cleanup = 0;
    void remove(decltype(nodes)::iterator);

public:
    int estimate(const std::string &, const std::string &, double) const;
    const RoutePosition *current(int officer, double now) const;
    bool moved(int obstruction, double observed) const;
    std::string update(const std::string &op, double now, std::istream &in);
};
} // namespace hf
