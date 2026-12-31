#pragma once
#include "metrics.hpp"
#include "settings.hpp"
#include <atomic>
#include <condition_variable>
#include <ctime>
#include <iosfwd>
#include <mutex>
#include <thread>

namespace hf {
struct Reply {
    int status = 0;
    Json body;
};

string random_hex(size_t bytes);
void store_private(const std::filesystem::path &, const Json &);
Json read_private(const std::filesystem::path &);
Reply transmit(const string &route, const Json &profile, const Json &body,
               const std::atomic_uint &generation, unsigned expected);

class Research {
    decltype(&transmit) send;
    std::filesystem::path file;
    mutable std::mutex mutex;
    std::mutex disk;
    std::condition_variable wake;
    Json state, mission, survey;
    bool changed = false, probe = false, confirming = false, stopped = false;
    std::atomic_bool sending = false;
    double next_checkpoint = 0;
    std::atomic_uint generation = 0;
    string message;
    std::time_t available = 0;
    std::jthread thread;
    void save(bool cancel = false);
    void persist(std::unique_lock<std::mutex> &lock);
    bool save_preferences(Json next);
    void process();
    void enqueue(Json record, std::time_t created = std::time(nullptr));
    void recover();
    void finish(const string &outcome);
    string consent(int adult, int stats, int trials, int frequency, bool stopping = false);
    void submit(std::istream &in);
    string status(std::string_view result = {}, std::string_view feedback = {}) const;
    void cancel_pending();
    void revoke(const string &action);
    void retire_archived_profile();

public:
    Metrics metrics;
    std::atomic_bool measuring = false, controlled = false, restore = false;
    explicit Research(decltype(&transmit) transport = transmit) : send(transport) {}
    void open(const std::filesystem::path &root);
    ~Research();
    Json begin(const string &world, const Json &ordinary, bool compatible);
    bool running() const {
        std::lock_guard lock(mutex);
        return !mission.is_null();
    }
    void end();
    void flush_pending();
    string command(const string &request);
};
} // namespace hf
