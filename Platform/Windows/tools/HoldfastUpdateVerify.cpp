// Verifies a Holdfast for Windows update before anything in it is extracted or
// run (Docs/AutoUpdates.md). Install-Update.ps1 runs the *installed* copy of
// this tool, from admin-only Program Files, on an admin-only copy of the
// download, so the trust root is this binary and the public key compiled in.
//
// Update file layout, written by Scripts/publish-windows-update.zsh:
//   payload (the package zip) || ed25519 signature (64 bytes) || "HFUPDATE-ED25519"
// The signature is Sparkle's sign_update over the payload bytes, made with the
// same key as the Mac updates. On success the verified payload bytes, exactly
// the bytes that were checked, are written to <output-zip>. Every failure exits
// non-zero and writes nothing.
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <string_view>
#include <vector>
#include "HoldfastUpdateConfig.h"
extern "C" {
#include "monocypher-ed25519.h"
}

namespace fs = std::filesystem;
namespace {
constexpr std::string_view magic = "HFUPDATE-ED25519";
constexpr std::uintmax_t maximumSize = 1ull << 30;

// Strict base64 for exactly one 32-byte key (44 characters, one '=' pad).
bool DecodePublicKey(std::string_view text, std::uint8_t (&key)[32]) {
    if (text.size() != 44 || text[43] != '=' || text[42] == '=') return false;
    auto value = [](char c) -> int {
        if (c >= 'A' && c <= 'Z') return c - 'A';
        if (c >= 'a' && c <= 'z') return c - 'a' + 26;
        if (c >= '0' && c <= '9') return c - '0' + 52;
        if (c == '+') return 62;
        if (c == '/') return 63;
        return -1;
    };
    std::uint32_t bits = 0;
    int count = 0;
    std::size_t written = 0;
    for (std::size_t i = 0; i < 43; ++i) {
        const int v = value(text[i]);
        if (v < 0) return false;
        bits = (bits << 6) | static_cast<std::uint32_t>(v);
        count += 6;
        if (count >= 8) {
            count -= 8;
            if (written == 32) return false;
            key[written++] = static_cast<std::uint8_t>((bits >> count) & 0xFF);
        }
    }
    // 43 symbols carry 258 bits: 32 bytes plus 2 bits that must be zero.
    return written == 32 && count == 2 && (bits & 0x3) == 0;
}

int Run(const fs::path& input, const fs::path& output) {
    std::uint8_t key[32]{};
    if (!DecodePublicKey(HOLDFAST_UPDATE_PUBLIC_KEY, key)) {
        std::fputs("No valid public EdDSA key is built in; refusing every update.\n", stderr);
        return 3;
    }
    std::error_code error;
    if (!fs::is_regular_file(input, error)) { std::fputs("Update file not found.\n", stderr); return 2; }
    const auto size = fs::file_size(input, error);
    if (error || size < 64 + magic.size() || size > maximumSize) { std::fputs("Update file has an invalid size.\n", stderr); return 4; }
    if (fs::exists(output, error) || error) { std::fputs("Output already exists.\n", stderr); return 2; }

    std::ifstream stream(input, std::ios::binary);
    std::vector<std::uint8_t> bytes((std::istreambuf_iterator<char>(stream)), std::istreambuf_iterator<char>());
    if (!stream.eof() && stream.fail()) { std::fputs("Cannot read the update file.\n", stderr); return 2; }
    if (bytes.size() != size) { std::fputs("Update file changed while it was read.\n", stderr); return 4; }

    const std::size_t payloadSize = bytes.size() - 64 - magic.size();
    if (std::string_view(reinterpret_cast<const char*>(bytes.data()) + payloadSize + 64, magic.size()) != magic) {
        std::fputs("Not a signed Holdfast update.\n", stderr);
        return 4;
    }
    if (crypto_ed25519_check(bytes.data() + payloadSize, key, bytes.data(), payloadSize) != 0) {
        std::fputs("Update signature is invalid; nothing was installed.\n", stderr);
        return 5;
    }

    std::ofstream out(output, std::ios::binary | std::ios::trunc);
    out.write(reinterpret_cast<const char*>(bytes.data()), static_cast<std::streamsize>(payloadSize));
    out.close();
    if (!out) {
        fs::remove(output, error);
        std::fputs("Cannot write the verified package.\n", stderr);
        return 2;
    }
    std::fputs("Update signature verified.\n", stderr);
    return 0;
}
}

#ifdef _WIN32
int wmain(int argc, wchar_t** argv) {
#else
int main(int argc, char** argv) {
#endif
    if (argc != 3) { std::fputs("usage: HoldfastUpdateVerify <signed-update> <output-zip>\n", stderr); return 2; }
    try { return Run(fs::path(argv[1]), fs::path(argv[2])); }
    catch (...) { std::fputs("Verification failed.\n", stderr); return 2; }
}
