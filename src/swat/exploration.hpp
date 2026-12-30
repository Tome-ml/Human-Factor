#pragma once
#include <iosfwd>
#include <string>
#include <vector>

namespace hf {
class Navigation;

class Exploration {
    enum { unknown = -1, wall = -2, blocked = -3 };
    struct Edge {
        int to = unknown;
        bool threshold = false;
        double retry = 0;
        int failures = 0;
        int obstruction = 0, sample = unknown;
        bool conflict = false, frontage = false, slope = false, door = false;
        bool jamb = false, entrance = false, inaccessible = false;
        double observed = 0, shift = 0;
        void defer(int target, double until) {
            const bool was_door = door;
            *this = Edge{blocked, false, until};
            door = was_door;
            sample = target;
        }
        int offset() const {
            if (sample >= 0 || conflict || obstruction || door || inaccessible)
                return 0;
            return failures == 1 ? 1 : failures == 2 ? -1 : 0;
        }
    };
    struct Site {
        double x, y, z;
        std::vector<Edge> edges = std::vector<Edge>(8);
        int officer = 0;
        double until = 0, overhead = 0;
        bool visited = false, arrived = false;
        int roof = -1, approach = -1;
        int volume = 0;
#ifdef HF_DEVELOPMENT
        int region = -1;
        bool connector = false;
#endif
        bool boundary(const Site &other) const {
            return roof != other.roof || (volume && other.volume && volume != other.volume);
        }
    };
    struct Reach {
        double x = 0, y = 0, z = 0, radius = 0;
        bool contains(double, double, double) const;
    };
    std::vector<Site> sites;
    struct Step {
        int site, first;
    };
    std::vector<Step> frontier;
    std::vector<bool> seen;
#ifdef HF_DEVELOPMENT
    bool capacity = false;
    struct Region {
        int samples = 0, gaps = 0, exits = 0, perimeter = 0, faces = 0;
        int roof = -1, building = -1, first_exit = -1, sky_sides = 0;
        bool connector = false, arrived = false, volume = false, through = false;
        bool pending = false, transition = false, landing = false;
        bool canopy() const {
            // Open sky on opposite sides suggests a canopy
            return roof == 1 && !volume && !gaps && !faces && !connector &&
                   ((sky_sides & 5) == 5 || (sky_sides & 10) == 10);
        }
        bool indoor() const { return roof == 1 && !canopy(); }
        bool exterior() const {
            return canopy() || (roof == 0 && (samples > 1 || (!volume && exits && !gaps)));
        }
        bool explored() const {
            if (!indoor() || gaps || !faces || perimeter != 15)
                return false;
            if (connector)
                return through;
            return samples > 1 || through || (landing && faces == 7) ||
                   (exits && (arrived || volume));
        }
    };
    std::vector<Region> areas;
    int disagreements = 0, reconciled = 0, reopened = 0;
    int buildings = 0, surveyed = 0;
    void regions();
    std::string coverage(double, const Navigation &);
#endif
    void invalidate_regions() {
#ifdef HF_DEVELOPMENT
        areas.clear();
#endif
    }
    int locate(double, double, double, double);
    static bool due(const Edge &, double, const Navigation &);
    std::string plan(int, int, double, double, int, const Reach &, const Navigation &);

public:
    int known_sites() const { return static_cast<int>(sites.size()); }
    int visited_sites() const {
        int n = 0;
        for (const auto &site : sites)
            n += site.visited;
        return n;
    }
    std::string survey(const std::string &, double, std::istream &, const Navigation &);
};
} // namespace hf
