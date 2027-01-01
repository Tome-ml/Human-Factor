#pragma once
#include "runtime.hpp"
#include <atomic>
#include <filesystem>

namespace hf {
Json defaults();
string controls(const Json &values);
bool migrate_mode(Json &values);
bool valid_controls(const Json &values);
void atomic_write(const std::filesystem::path &, std::string_view);
Json read_object(const std::filesystem::path &, size_t limit);

class Settings {
    Json saved, draft;
    bool locked = false, memory_only = false;
    void change(const string &key, int value);
    void reset(const string &category);

public:
    Settings();
    string notice;
    void load(const std::filesystem::path &root);
    string edit(const string &command);
    const Json &values() const { return saved.at("values"); }
    const Json &document() const { return saved; }
    std::atomic_bool dirty = false;
};
} // namespace hf
