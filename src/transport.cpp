#include "research.hpp"
#include <fstream>
#include <memory>
#ifdef _WIN32
#include <windows.h>
#include <bcrypt.h>
#include <wincrypt.h>
#include <winhttp.h>
#endif

namespace hf {
#ifdef _WIN32
static constexpr size_t max_state_bytes = 524288;

string random_hex(size_t bytes) {
    constexpr char alphabet[] = "0123456789abcdef";
    unsigned char buffer[32];
    if (bytes > sizeof(buffer) ||
        BCryptGenRandom(nullptr, buffer, ULONG(bytes), BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0)
        throw std::runtime_error("Could not generate a random ID");
    string id;
    for (size_t i = 0; i < bytes; ++i) {
        id += alphabet[buffer[i] >> 4];
        id += alphabet[buffer[i] & 15];
    }
    return id;
}

static string protect(string bytes, bool encrypt) {
    DATA_BLOB in{DWORD(bytes.size()), reinterpret_cast<BYTE *>(bytes.data())}, out{};
    auto ok = encrypt ? CryptProtectData(&in, nullptr, nullptr, nullptr, nullptr,
                                         CRYPTPROTECT_UI_FORBIDDEN, &out)
                      : CryptUnprotectData(&in, nullptr, nullptr, nullptr, nullptr,
                                           CRYPTPROTECT_UI_FORBIDDEN, &out);
    if (!ok)
        throw std::runtime_error("Windows could not protect or open the research data");
    std::unique_ptr<void, decltype(&LocalFree)> memory(out.pbData, LocalFree);
    return string(reinterpret_cast<char *>(out.pbData), out.cbData);
}

Json read_private(const std::filesystem::path &path) {
    if (!std::filesystem::exists(path))
        return {};
    auto n = std::filesystem::file_size(path);
    if (!n || n > max_state_bytes)
        throw std::length_error("Invalid research file size");
    string bytes(n, '\0');
    if (!std::ifstream(path, std::ios::binary).read(bytes.data(), n))
        throw std::runtime_error("Could not read the research file");
    return Json::parse(protect(std::move(bytes), false));
}

void store_private(const std::filesystem::path &path, const Json &state) {
    auto bytes = protect(state.dump(), true);
    if (bytes.size() > max_state_bytes)
        throw std::length_error("Research file exceeds the size limit");
    atomic_write(path, bytes);
}

Reply transmit(const string &route, const Json &profile, const Json &body,
               const std::atomic_uint &generation, unsigned expected) {
#ifndef HF_RESEARCH_APPROVED
    return {};
#else
    using Handle = std::unique_ptr<void, decltype(&WinHttpCloseHandle)>;
    Handle session(
        WinHttpOpen(L"HumanFactor/0.2.1", WINHTTP_ACCESS_TYPE_NO_PROXY, nullptr, nullptr, 0),
        WinHttpCloseHandle);
    if (!session || !WinHttpSetTimeouts(session.get(), 2000, 2000, 3000, 3000))
        return {};
    Handle host(WinHttpConnect(session.get(), L"research.tome.ml", INTERNET_DEFAULT_HTTPS_PORT, 0),
                WinHttpCloseHandle);
    if (!host)
        return {};
    std::wstring path = L"/v1/" + std::wstring(route.begin(), route.end());
    bool check = route == "protocol";
    Handle request(WinHttpOpenRequest(host.get(), check ? L"GET" : L"POST", path.c_str(), nullptr,
                                      nullptr, nullptr, WINHTTP_FLAG_SECURE),
                   WinHttpCloseHandle);
    DWORD disable =
        WINHTTP_DISABLE_REDIRECTS | WINHTTP_DISABLE_COOKIES | WINHTTP_DISABLE_AUTHENTICATION;
    if (!request ||
        !WinHttpSetOption(request.get(), WINHTTP_OPTION_DISABLE_FEATURE, &disable, sizeof(disable)))
        return {};
    string headers = "Content-Type: application/json\r\n";
    if (!check)
        headers += "Authorization: Bearer " + text(profile, "secret") + "\r\n";
    std::wstring wide(headers.begin(), headers.end());
    auto data = check ? string{} : body.dump();
    if (generation != expected || data.size() > 16384 ||
        !WinHttpSendRequest(request.get(), wide.c_str(), DWORD(-1), data.data(), DWORD(data.size()),
                            DWORD(data.size()), 0) ||
        !WinHttpReceiveResponse(request.get(), nullptr))
        return {};
    DWORD code = 0, length = sizeof(code);
    if (!WinHttpQueryHeaders(request.get(), WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                             nullptr, &code, &length, nullptr))
        return {};
    string raw;
    char block[1024];
    for (int i = 0; i < 16; ++i) {
        DWORD n = 0;
        if (!WinHttpReadData(request.get(), block, sizeof(block), &n))
            return {};
        if (!n)
            return {int(code), Json::parse(raw, nullptr, false)};
        raw.append(block, n);
        if (raw.size() > 2048 || generation != expected)
            break;
    }
    return {};
#endif
}
#else
string random_hex(size_t) {
    throw std::runtime_error("Windows required");
}
void store_private(const std::filesystem::path &, const Json &) {
    throw std::runtime_error("Windows required");
}
Json read_private(const std::filesystem::path &) {
    return {};
}
Reply transmit(const string &, const Json &, const Json &, const std::atomic_uint &, unsigned) {
    return {};
}
#endif
} // namespace hf
