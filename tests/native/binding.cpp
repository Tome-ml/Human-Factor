#include "runtime.hpp"
#include "swat/coordination.hpp"
#ifdef HF_DEVELOPMENT
#include "health.hpp"
#endif
#include <lua.hpp>
#include <format>
#include <iostream>
#include <ctime>

namespace {
hf::Runtime runtime;
hf::Coordination work;

int submit(lua_State *state) {
    size_t size;
    auto line = luaL_checklstring(state, 1, &size);
    bool accepted = false;
    if (size <= hf::Runtime::max_sample_bytes) {
        auto row = hf::Json::parse(line, line + size, nullptr, false);
        accepted = !row.is_discarded() && runtime.observe(row);
    }
    lua_pushboolean(state, accepted);
    return 1;
}
int frame(lua_State *state) {
#ifdef HF_DEVELOPMENT
    if (lua_isinteger(state, 1)) {
        static hf::Health health;
        auto data = health.inspection() + runtime.inspection(int(lua_tointeger(state, 1)));
        lua_pushlstring(state, data.data(), data.size());
        return 1;
    }
#endif
    auto body = runtime.frame();
    auto data = body.empty() ? "" : std::format("0000000000000001 {} {}", std::time(nullptr), body);
    lua_pushlstring(state, data.data(), data.size());
    return 1;
}
int schedule(lua_State *state) {
    size_t size;
    auto request = luaL_checklstring(state, 1, &size);
    auto data = work.evaluate({request, size});
    lua_pushlstring(state, data.data(), data.size());
    return 1;
}
} // namespace

int main(int argc, char **argv) {
    auto state = luaL_newstate();
    if (!state)
        return 1;
    luaL_openlibs(state);
    lua_register(state, "HFSubmit", submit);
    lua_register(state, "HFReload", [](lua_State *) {
        auto data = runtime.save();
        runtime = hf::Runtime{};
        runtime.restore(data);
        return 0;
    });
#ifdef HF_DEVELOPMENT
    lua_register(state, "HFDevelopmentFrame", frame);
#else
    lua_register(state, "HFFrame", frame);
#endif
    lua_register(state, "HFWork", schedule);
    lua_newtable(state);
    for (int i = 1; i < argc; ++i) {
        lua_pushstring(state, argv[i]);
        lua_seti(state, -2, i - 1);
    }
    lua_setglobal(state, "arg");
    auto status = luaL_dofile(state, argv[1]);
    if (status)
        std::cerr << lua_tostring(state, -1) << "\n";
    lua_close(state);
    return status;
}
