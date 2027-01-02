// Bridge from the Android app to the Rust VPN client ABI
// (engine/crates/jawn-vpn-android, libjawn_vpn_android.so), job 00001384.
//
// The VPN client is the native half of the Android VpnService client that
// replaces the embedded Tailscale AAR: Java establishes the TUN interface
// (VpnService.Builder.establish()) and passes the parcel fd here; the Rust
// client frames each IP packet with the house j-vpn protocol and sends it to
// the peer over direct UDP. The AEAD is injected (VpnCryptoVtable) so this
// crate never owns a cipher.
//
// Compiled into libjawnaudio.so like the other engine shims (CMakeLists.txt):
// it resolves libjawn_vpn_android.so on first use with the shared runtime-first
// loader (JawnEngineLib.h) and exports Java_com_jawnos_app_JawnVpnNative_*.
// Nothing here links the Rust library, so a build without it still loads and
// answers 0 with an error string instead of throwing.
#include <jni.h>

#include <android/log.h>
#include <dlfcn.h>

#include <cstdint>
#include <cstring>
#include <string>

#include "JawnEngineLib.h"

namespace {

constexpr const char *kTag = "JawnVpnAndroidJni";
constexpr const char *kLibrary = "libjawn_vpn_android.so";

using ConfigResetFn = int (*)();
using ConfigListenFn = int (*)(const char *);
using ConfigPeerFn = int (*)(const char *, const char *, unsigned int, int);
using ConfigPrefixFn = int (*)(int, const char *);
using SetCryptoFn = int (*)(const void *);
using StartFn = int (*)(int);
using StopFn = int (*)();
using StatusFn = const char *(*)();

// Mirrors jawn_vpn_android::abi::VpnCryptoVtable in Rust.
struct VpnCryptoVtable {
    uint8_t alg_id;
    void *user;
    void *seal;
    void *open;
};

struct VpnNative {
    ConfigResetFn config_reset = nullptr;
    ConfigListenFn config_listen = nullptr;
    ConfigPeerFn config_peer = nullptr;
    ConfigPrefixFn config_prefix = nullptr;
    SetCryptoFn set_crypto = nullptr;
    StartFn start = nullptr;
    StopFn stop = nullptr;
    StatusFn status = nullptr;
    std::string error;
};

VpnNative &library() {
    // C++11 magic static: initialised once, thread-safe (Freja II nit #7).
    static VpnNative cached = [] {
        VpnNative vpn;
        void *handle = jawn_engine_lib::open(kLibrary, kTag);
        if (handle == nullptr) {
            const char *why = dlerror();
            vpn.error = std::string("the vpn engine library is not in this build: ")
                    + (why == nullptr ? kLibrary : why);
            __android_log_print(ANDROID_LOG_WARN, kTag, "%s", vpn.error.c_str());
            return vpn;
        }
        vpn.config_reset = reinterpret_cast<ConfigResetFn>(dlsym(handle, "jawn_vpn_android_config_reset"));
        vpn.config_listen = reinterpret_cast<ConfigListenFn>(dlsym(handle, "jawn_vpn_android_config_listen"));
        vpn.config_peer = reinterpret_cast<ConfigPeerFn>(dlsym(handle, "jawn_vpn_android_config_peer"));
        vpn.config_prefix = reinterpret_cast<ConfigPrefixFn>(dlsym(handle, "jawn_vpn_android_config_prefix"));
        vpn.set_crypto = reinterpret_cast<SetCryptoFn>(dlsym(handle, "jawn_vpn_android_set_crypto"));
        vpn.start = reinterpret_cast<StartFn>(dlsym(handle, "jawn_vpn_android_start"));
        vpn.stop = reinterpret_cast<StopFn>(dlsym(handle, "jawn_vpn_android_stop"));
        vpn.status = reinterpret_cast<StatusFn>(dlsym(handle, "jawn_vpn_android_status"));
        if (vpn.config_reset == nullptr || vpn.config_peer == nullptr
                || vpn.set_crypto == nullptr || vpn.start == nullptr
                || vpn.stop == nullptr || vpn.status == nullptr) {
            vpn.error = "libjawn_vpn_android.so does not export the jawn_vpn_android_* symbols";
            __android_log_print(ANDROID_LOG_WARN, kTag, "%s", vpn.error.c_str());
        }
        return vpn;
    }();
    return cached;
}

std::string toStd(JNIEnv *env, jstring value) {
    if (value == nullptr) return std::string();
    const char *text = env->GetStringUTFChars(value, nullptr);
    if (text == nullptr) return std::string();
    std::string out(text);
    env->ReleaseStringUTFChars(value, text);
    return out;
}

std::string jsonEscape(const std::string &text) {
    std::string out;
    out.reserve(text.size());
    for (char c : text) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (static_cast<unsigned char>(c) >= 0x20) out.push_back(c);
                break;
        }
    }
    return out;
}

jstring statusString(JNIEnv *env) {
    VpnNative &vpn = library();
    if (!vpn.error.empty() || vpn.status == nullptr) {
        std::string json = std::string("{\"running\":false,\"remote\":\"udp\",\"relay\":\"unavailable\",\"error\":\"")
                + jsonEscape(vpn.error.empty() ? std::string("unavailable") : vpn.error) + "\"}";
        return env->NewStringUTF(json.c_str());
    }
    const char *status = vpn.status();
    return env->NewStringUTF(status == nullptr ? "{}" : status);
}

}  // namespace

extern "C" JNIEXPORT jint JNICALL
Java_com_jawnos_app_JawnVpnNative_nativeConfigReset(JNIEnv *, jclass) {
    VpnNative &vpn = library();
    return vpn.error.empty() && vpn.config_reset != nullptr ? vpn.config_reset() : 0;
}

extern "C" JNIEXPORT jint JNICALL
Java_com_jawnos_app_JawnVpnNative_nativeConfigListen(JNIEnv *env, jclass, jstring address) {
    VpnNative &vpn = library();
    if (!vpn.error.empty() || vpn.config_listen == nullptr) return 0;
    std::string text = toStd(env, address);
    return vpn.config_listen(text.c_str());
}

extern "C" JNIEXPORT jint JNICALL
Java_com_jawnos_app_JawnVpnNative_nativeConfigPeer(
        JNIEnv *env, jclass, jstring peerHex, jstring address, jint epoch, jboolean allowExit) {
    VpnNative &vpn = library();
    if (!vpn.error.empty() || vpn.config_peer == nullptr) return -1;
    std::string hex = toStd(env, peerHex);
    std::string addr = toStd(env, address);
    return vpn.config_peer(hex.c_str(), addr.c_str(), static_cast<unsigned int>(epoch),
                           allowExit ? 1 : 0);
}

extern "C" JNIEXPORT jint JNICALL
Java_com_jawnos_app_JawnVpnNative_nativeConfigPrefix(
        JNIEnv *env, jclass, jint index, jstring prefix) {
    VpnNative &vpn = library();
    if (!vpn.error.empty() || vpn.config_prefix == nullptr) return 0;
    std::string text = toStd(env, prefix);
    return vpn.config_prefix(static_cast<int>(index), text.c_str());
}

// The house CryptoSuite is passed as two function pointers over the j-vpn
// header AAD (seal/open); Java supplies them from the JNI crypto holder. A
// null pointer pair is refused by the Rust side.
extern "C" JNIEXPORT jint JNICALL
Java_com_jawnos_app_JawnVpnNative_nativeSetCrypto(
        JNIEnv *, jclass, jint algId, jlong user, jlong sealPtr, jlong openPtr) {
    VpnNative &vpn = library();
    if (!vpn.error.empty() || vpn.set_crypto == nullptr) return 0;
    VpnCryptoVtable vtable;
    vtable.alg_id = static_cast<uint8_t>(algId & 0xff);
    vtable.user = reinterpret_cast<void *>(static_cast<intptr_t>(user));
    vtable.seal = reinterpret_cast<void *>(static_cast<intptr_t>(sealPtr));
    vtable.open = reinterpret_cast<void *>(static_cast<intptr_t>(openPtr));
    return vpn.set_crypto(&vtable);
}

extern "C" JNIEXPORT jint JNICALL
Java_com_jawnos_app_JawnVpnNative_nativeStart(JNIEnv *, jclass, jint tunFd) {
    VpnNative &vpn = library();
    return vpn.error.empty() && vpn.start != nullptr ? vpn.start(static_cast<int>(tunFd)) : 0;
}

extern "C" JNIEXPORT jint JNICALL
Java_com_jawnos_app_JawnVpnNative_nativeStop(JNIEnv *, jclass) {
    VpnNative &vpn = library();
    return vpn.error.empty() && vpn.stop != nullptr ? vpn.stop() : 0;
}

extern "C" JNIEXPORT jstring JNICALL
Java_com_jawnos_app_JawnVpnNative_nativeStatus(JNIEnv *env, jclass) {
    return statusString(env);
}

extern "C" JNIEXPORT jstring JNICALL
Java_com_jawnos_app_JawnVpnNative_nativeError(JNIEnv *env, jclass) {
    VpnNative &vpn = library();
    return env->NewStringUTF(vpn.error.c_str());
}
