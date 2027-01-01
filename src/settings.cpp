#include "settings.hpp"
#include <fstream>
#include <spanstream>
#ifdef _WIN32
#include <windows.h>
#endif

namespace hf {
namespace fs = std::filesystem;

void atomic_write(const fs::path &path, std::string_view bytes) {
    fs::create_directories(path.parent_path());
    auto temp = path;
    temp += ".tmp";
    std::ofstream out(temp, std::ios::binary | std::ios::trunc);
    out.write(bytes.data(), bytes.size());
    out.close();
    if (!out)
        throw std::runtime_error("write failed");
#ifdef _WIN32
    if (!MoveFileExW(temp.c_str(), path.c_str(),
                     MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
        throw std::runtime_error("rename failed");
#else
    fs::rename(temp, path);
#endif
}

Json read_object(const fs::path &path, size_t limit) {
    auto length = fs::file_size(path);
    if (length > limit)
        throw std::length_error("JSON file exceeds size limit");
    string bytes(length, '\0');
    std::ifstream input(path, std::ios::binary);
    if (!input.read(bytes.data(), length) || input.peek() != EOF)
        throw std::runtime_error("read failed");
    auto result = Json::parse(bytes, [](int depth, auto, auto &) {
        if (depth > 12)
            throw std::length_error("JSON nesting exceeds 12 levels");
        return true;
    });
    if (!result.is_object())
        throw std::invalid_argument("Expected a JSON object");
    return result;
}

static const Json &schema() {
    return tables().at("gameplay");
}

Tuning::Tuning(const Json &values) {
    if (!valid_controls(values))
        throw std::invalid_argument("Invalid gameplay settings");
    auto level = [&](const char *name) { return values[name].get<int>() - 2; };
    learning = values["learning"] == 1;
    memory = values["memory"] == 1;
    social = values["social"] == 1;
    variation = level("variation");
    aggression = level("aggression");
    preservation = level("preservation");
    stress = level("stress");
    surrender = level("surrender");
    reaction = level("reaction");
    hesitation = level("hesitation");
    morale = level("morale");
    compliance = level("compliance");
    panic = level("panic");
    flight = level("flight");
    influence = level("influence");
    recovery = level("recovery");
    spacing = level("spacing");
}

Json defaults() {
    Json result;
    for (auto &[key, rule] : schema()["controls"].items())
        result[key] = rule[0];
    return result;
}

bool migrate_mode(Json &values) {
    const auto &mode = field(values, "mode");
    if (!mode.is_number_integer() || mode < 0 || mode > 2 || values.contains("redTeam") ||
        values.contains("blueTeam"))
        return false;
    // Schema 1 stored one index for the whole squad
    constexpr int roles[] = {2, 0, 3};
    values["redTeam"] = values["blueTeam"] = roles[mode.get<int>()];
    values.erase("mode");
    return true;
}

bool valid_controls(const Json &values) {
    const auto &rules = schema()["controls"];
    if (!values.is_object() || values.size() != rules.size())
        return false;
    for (auto &[key, rule] : rules.items()) {
        const auto &v = field(values, key);
        if (!v.is_number_integer() || v < 0 || v > rule[1])
            return false;
    }
    return true;
}

string controls(const Json &values) {
    string out;
    for (auto &[k, v] : values.items())
        out += k + "=" + std::to_string(v.get<int>()) + " ";
    return out;
}

static bool preset_key(const string &key) {
    return key != "enabled" && key != "preset" && schema()["controls"][key][2] != "SWAT";
}

static Json default_document() {
    auto values = defaults();
    return {{"version", schema()["version"]}, {"values", values}, {"custom", values}};
}

Settings::Settings() : saved(default_document()), draft(saved) {
}

static void import_autonomy(const fs::path &path, Json &doc) {
    std::error_code error;
    if (!fs::exists(path, error) && !error)
        return;
    std::ifstream input(path, std::ios::binary);
    char bytes[32];
    input.read(bytes, sizeof bytes);
    string name;
    if (input.eof() && !input.bad()) {
        name.assign(bytes, input.gcount());
        if (name.starts_with("\xef\xbb\xbf"))
            name.erase(0, 3);
        name.erase(name.find_last_not_of(" \t\r\n") + 1);
    }
    int role = name == "autonomous" ? 2 : name == "assisted" ? 0 : 3;
    for (auto key : {"values", "custom"})
        doc[key]["redTeam"] = doc[key]["blueTeam"] = role;
}

void Settings::load(const fs::path &root) {
    saved = draft = default_document();
    notice.clear();
    dirty = locked = false;
    memory_only = root.empty();
    if (memory_only) {
        notice = "Local storage is unavailable. Changes last until you quit.";
        return;
    }
    auto path = root / "gameplay.json";
    if (!fs::exists(path)) {
        import_autonomy(root / "autonomy.txt", saved);
        dirty = true;
    } else {
        try {
            auto doc = read_object(path, 16384);
            if (field(doc, "version").is_number_integer() && doc["version"] > schema()["version"]) {
                locked = true;
                notice = "Newer settings found. Update Human Factor to edit them.";
                return;
            }
            if (!field(doc, "version").is_number_integer())
                throw std::invalid_argument("Invalid settings version");
            bool legacy = doc["version"] == 1 || doc["version"] == 2;
            if (legacy) {
                for (auto key : {"values", "custom"}) {
                    auto &values = doc.at(key);
                    if (doc["version"] == 1 && !migrate_mode(values))
                        throw std::invalid_argument("Invalid autonomy mode");
                    values["doorPolicy"] = 0;
                }
                doc["version"] = schema()["version"];
            }
            if (doc["version"] != schema()["version"] || !valid_controls(doc.at("values")) ||
                !valid_controls(doc.at("custom")))
                throw std::invalid_argument("Invalid saved settings");
            saved = std::move(doc);
            dirty = legacy;
        } catch (...) {
            notice = "Could not read settings. Using defaults until you apply changes.";
        }
    }
    draft = saved;
    int preset = saved["values"]["preset"];
    if (preset != 4) {
        change("preset", preset);
        if (draft != saved) {
            saved = draft;
            dirty = true;
        }
    }
}

void Settings::change(const string &key, int value) {
    auto &values = draft["values"];
    if (key == "preset") {
        const auto &selected = value == 4 ? draft["custom"] : schema()["presets"][value];
        for (auto &[name, rule] : schema()["controls"].items())
            if (preset_key(name))
                values[name] = selected.value(name, rule[0]);
    }
    values[key] = value;
    if (preset_key(key)) {
        values["preset"] = 4;
        draft["custom"] = values;
    }
}

void Settings::reset(const string &category) {
    if (category == "all") {
        draft = default_document();
        return;
    }
    const auto &rules = schema()["controls"];
    const auto &values = draft["values"];
    for (const auto &[name, rule] : rules.items())
        if (rule[2] == category && name != "preset" && values[name] != rule[0])
            change(name, rule[0]);

    if (category != "General")
        return;
    for (const auto &[name, rule] : rules.items())
        if (preset_key(name) && values[name] != rule[0])
            return;
    change("preset", 0);
}

string Settings::edit(const string &command) {
    std::ispanstream in(command);
    string op, key;
    in >> op >> key;
    if (op == "cancel")
        draft = saved;
    else if (op == "apply") {
        if (locked)
            return controls(draft["values"]) + "dirty=1 " + notice;
        saved = draft;
        dirty = !memory_only;
        if (!memory_only)
            notice.clear();
    } else if (op == "reset")
        reset(key);
    else if (op == "set") {
        int value;
        const auto &rule = field(schema()["controls"], key);
        if (!rule.is_array() || !(in >> value) || value < 0 || value > rule[1])
            return {};
        if (draft["values"][key] != value)
            change(key, value);
    } else if (op != "get")
        return {};
    return controls(draft["values"]) + (draft == saved ? "dirty=0 " : "dirty=1 ") + notice;
}
} // namespace hf
