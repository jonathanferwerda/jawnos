// SpiderMonkey 128 C ABI shim for `jawn-web` (feature `spidermonkey`).
//
// The Rust crate owns the `JsRuntime` trait and the host callback table; this
// file only translates between the small C ABI below and SpiderMonkey's C++
// API. The default `jawn-web` build never compiles or links this file.

#include <jsapi.h>
#include <js/CallAndConstruct.h>
#include <js/CallArgs.h>
#include <js/CharacterEncoding.h>
#include <js/Class.h>
#include <js/CompilationAndEvaluation.h>
#include <js/CompileOptions.h>
#include <js/Context.h>
#include <js/Conversions.h>
#include <js/Exception.h>
#include <js/GCVector.h>
#include <js/GlobalObject.h>
#include <js/Initialization.h>
#include <js/PropertyAndElement.h>
#include <js/Realm.h>
#include <js/RealmOptions.h>
#include <js/RootingAPI.h>
#include <js/SourceText.h>
#include <js/String.h>
#include <js/TypeDecls.h>
#include <js/Value.h>
#include <js/ValueArray.h>
#include <jsfriendapi.h>
#include <js/PropertyDescriptor.h>

#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

extern "C" {

typedef struct JwJsEngine JwJsEngine;

typedef struct JwJsValue {
  uint32_t tag;       // 0 undef, 1 null, 2 bool, 3 number, 4 string, 5 object
  uint32_t boolean;
  double number;
  uint64_t object;    // engine-scoped object handle
  char* string;       // UTF-8; ownership depends on the direction
  size_t string_len;
} JwJsValue;

typedef void (*JwHostCallback)(void* user, uint64_t id,
                               const JwJsValue* args, size_t argc,
                               JwJsValue* out, char* error_buf,
                               size_t error_len);

JwJsEngine* jw_js_new(JwHostCallback callback, void* user, char** error);
void jw_js_free(JwJsEngine* engine);
int jw_js_define_function(JwJsEngine* engine, const char* name, uint64_t id,
                          char** error);
int jw_js_eval(JwJsEngine* engine, const char* source, size_t len,
               JwJsValue* out, char** error);
int jw_js_call_global(JwJsEngine* engine, const char* name,
                      const JwJsValue* args, size_t argc, JwJsValue* out,
                      char** error);
void jw_js_drain_jobs(JwJsEngine* engine, char** error);
void jw_js_set_time_budget(JwJsEngine* engine, uint64_t time_ms);
void jw_js_value_free(JwJsValue* value);
void jw_js_string_free(char* string);

// Implemented in Rust: releases a UTF-8 string returned by a host callback.
void jw_rs_string_free(char* string);

}  // extern "C"

struct JwJsEngine {
  JSContext* cx;
  JS::PersistentRooted<JSObject*> global;
  JwHostCallback callback = nullptr;
  void* user = nullptr;
  std::unordered_map<uint64_t, JS::PersistentRooted<JSObject*>*> object_by_id;
  std::unordered_map<JSObject*, uint64_t> object_to_id;
  std::vector<std::unique_ptr<JS::PersistentRooted<JSObject*>>> objects;
  uint64_t next_object_id = 1;
  uint64_t time_budget_ms = 0;
  bool budget_active = false;
  bool interrupted = false;
  std::chrono::steady_clock::time_point deadline{};

  explicit JwJsEngine(JSContext* context) : cx(context), global(context) {}

  uint64_t intern_object(JSObject* object) {
    auto found = object_to_id.find(object);
    if (found != object_to_id.end()) {
      return found->second;
    }
    auto root =
        std::make_unique<JS::PersistentRooted<JSObject*>>(cx, object);
    uint64_t id = next_object_id++;
    object_by_id.emplace(id, root.get());
    object_to_id.emplace(object, id);
    objects.push_back(std::move(root));
    return id;
  }

  JSObject* resolve_object(uint64_t id) {
    auto found = object_by_id.find(id);
    if (found == object_by_id.end()) {
      return nullptr;
    }
    return found->second->get();
  }
};

namespace {

std::once_flag g_init_once;
bool g_init_ok = false;
std::string g_init_error;
std::mutex g_create_mutex;

bool ensure_init() {
  std::call_once(g_init_once, []() {
    g_init_ok = JS_Init();
    if (g_init_ok) {
      // SpiderMonkey cannot be re-initialized after shutdown, so shut down
      // once at process exit rather than per engine.
      std::atexit([]() { JS_ShutDown(); });
    } else {
      g_init_error = "JS_Init failed";
    }
  });
  return g_init_ok;
}

void set_error(char** error, const std::string& message) {
  if (!error) {
    return;
  }
  *error = static_cast<char*>(std::malloc(message.size() + 1));
  if (*error) {
    std::memcpy(*error, message.c_str(), message.size() + 1);
  }
}

std::string take_error(JSContext* cx) {
  JS::RootedValue exception(cx);
  if (JS_GetPendingException(cx, &exception)) {
    JS_ClearPendingException(cx);
    JS::RootedString text(cx, JS::ToString(cx, exception));
    if (text) {
      JS::UniqueChars utf8 = JS_EncodeStringToUTF8(cx, text);
      if (utf8) {
        return std::string(utf8.get());
      }
    }
  }
  return "JavaScript error";
}

void set_pending_error(JSContext* cx, const char* message) {
  size_t len = std::strlen(message);
  JSString* text =
      JS_NewStringCopyUTF8N(cx, JS::UTF8Chars(message, len));
  if (!text) {
    return;
  }
  JS::RootedValue value(cx, JS::StringValue(text));
  JS_SetPendingException(cx, value);
}

void fill_jw_value(JwJsEngine* engine, JSContext* cx, JS::HandleValue value,
                   JwJsValue* out) {
  std::memset(out, 0, sizeof(*out));
  if (value.isUndefined()) {
    out->tag = 0;
    return;
  }
  if (value.isNull()) {
    out->tag = 1;
    return;
  }
  if (value.isBoolean()) {
    out->tag = 2;
    out->boolean = value.toBoolean() ? 1 : 0;
    return;
  }
  if (value.isNumber()) {
    out->tag = 3;
    out->number = value.toNumber();
    return;
  }
  if (value.isString()) {
    out->tag = 4;
    JS::RootedString text(cx, value.toString());
    JS::UniqueChars utf8 = JS_EncodeStringToUTF8(cx, text);
    if (utf8) {
      size_t len = std::strlen(utf8.get());
      char* buf = static_cast<char*>(std::malloc(len + 1));
      if (buf) {
        std::memcpy(buf, utf8.get(), len + 1);
        out->string = buf;
        out->string_len = len;
      }
    }
    return;
  }
  if (value.isObject()) {
    out->tag = 5;
    out->object = engine->intern_object(&value.toObject());
    return;
  }
  out->tag = 0;
}

bool jw_to_js(JwJsEngine* engine, JSContext* cx, const JwJsValue& in,
              JS::MutableHandleValue out) {
  switch (in.tag) {
    case 0:
      out.setUndefined();
      return true;
    case 1:
      out.setNull();
      return true;
    case 2:
      out.setBoolean(in.boolean != 0);
      return true;
    case 3:
      out.setNumber(in.number);
      return true;
    case 4: {
      const char* bytes = in.string ? in.string : "";
      JSString* text = JS_NewStringCopyUTF8N(cx, JS::UTF8Chars(bytes, in.string_len));
      if (!text) {
        return false;
      }
      out.setString(text);
      return true;
    }
    case 5: {
      JSObject* object = engine->resolve_object(in.object);
      if (!object) {
        out.setUndefined();
        return true;
      }
      out.setObject(*object);
      return true;
    }
    default:
      out.setUndefined();
      return true;
  }
}

void begin_budget(JwJsEngine* engine) {
  engine->interrupted = false;
  if (engine->time_budget_ms > 0) {
    engine->deadline = std::chrono::steady_clock::now() +
                       std::chrono::milliseconds(engine->time_budget_ms);
    engine->budget_active = true;
  } else {
    engine->budget_active = false;
  }
}

void end_budget(JwJsEngine* engine) { engine->budget_active = false; }

// SpiderMonkey's slow-script watchdog: returning false stops the running
// script with an interruption the backend reports as a budget failure.
bool watchdog_interrupt(JSContext* cx) {
  JwJsEngine* engine = static_cast<JwJsEngine*>(JS_GetContextPrivate(cx));
  if (!engine || !engine->budget_active) {
    return true;
  }
  if (std::chrono::steady_clock::now() >= engine->deadline) {
    engine->interrupted = true;
    return false;
  }
  return true;
}

bool host_function(JSContext* cx, unsigned argc, JS::Value* vp) {
  JS::CallArgs args = JS::CallArgsFromVp(argc, vp);
  JwJsEngine* engine =
      static_cast<JwJsEngine*>(JS_GetContextPrivate(cx));
  if (!engine || !engine->callback) {
    set_pending_error(cx, "host callback is not configured");
    return false;
  }

  uint64_t id = 0;
  {
    JSObject& callee = args.callee();
    JS::Value reserved = js::GetFunctionNativeReserved(&callee, 0);
    id = static_cast<uint64_t>(reserved.toPrivateUint32());
  }

  std::vector<JwJsValue> raw_args(argc);
  for (unsigned i = 0; i < argc; i++) {
    fill_jw_value(engine, cx, args.get(i), &raw_args[i]);
  }

  JwJsValue out;
  std::memset(&out, 0, sizeof(out));
  char error_buf[512];
  error_buf[0] = '\0';
  engine->callback(engine->user, id, raw_args.data(), raw_args.size(), &out,
                   error_buf, sizeof(error_buf));

  for (auto& arg : raw_args) {
    if (arg.tag == 4 && arg.string) {
      std::free(arg.string);
    }
  }

  auto release_out = [&out]() {
    if (out.tag == 4 && out.string) {
      jw_rs_string_free(out.string);
      out.string = nullptr;
    }
  };

  if (error_buf[0] != '\0') {
    release_out();
    set_pending_error(cx, error_buf);
    return false;
  }

  JS::RootedValue result(cx);
  bool ok = jw_to_js(engine, cx, out, &result);
  release_out();
  if (!ok) {
    return false;
  }
  args.rval().set(result);
  return true;
}

}  // namespace

extern "C" JwJsEngine* jw_js_new(JwHostCallback callback, void* user,
                                 char** error) {
  if (error) {
    *error = nullptr;
  }
  std::lock_guard<std::mutex> create_lock(g_create_mutex);
  if (!ensure_init()) {
    set_error(error, g_init_error.empty() ? "JS_Init failed" : g_init_error);
    return nullptr;
  }
  JSContext* cx = JS_NewContext(16L * 1024 * 1024);
  if (!cx) {
    set_error(error, "JS_NewContext failed");
    return nullptr;
  }
  if (!js::UseInternalJobQueues(cx)) {
    set_error(error, take_error(cx));
    JS_DestroyContext(cx);
    return nullptr;
  }
  JwJsEngine* engine = new (std::nothrow) JwJsEngine(cx);
  if (!engine) {
    JS_DestroyContext(cx);
    set_error(error, "out of memory creating the SpiderMonkey engine");
    return nullptr;
  }
  engine->callback = callback;
  engine->user = user;
  JS_SetContextPrivate(cx, engine);
  JS_AddInterruptCallback(cx, watchdog_interrupt);

  if (!JS::InitSelfHostedCode(cx)) {
    set_error(error, take_error(cx));
    delete engine;
    JS_DestroyContext(cx);
    return nullptr;
  }

  static const JSClassOps global_ops = JS::DefaultGlobalClassOps;
  static const JSClass global_class = {
      "JawnWebGlobal", JSCLASS_GLOBAL_FLAGS, &global_ops};
  JS::RealmOptions realm_options;
  JS::RootedObject global(
      cx, JS_NewGlobalObject(cx, &global_class, nullptr,
                             JS::FireOnNewGlobalHook, realm_options));
  if (!global) {
    set_error(error, take_error(cx));
    delete engine;
    JS_DestroyContext(cx);
    return nullptr;
  }
  engine->global = global;

  bool standards_ok = false;
  {
    JSAutoRealm realm(cx, global);
    standards_ok = JS::InitRealmStandardClasses(cx);
    if (!standards_ok) {
      set_error(error, take_error(cx));
    }
  }
  if (!standards_ok) {
    delete engine;
    JS_DestroyContext(cx);
    return nullptr;
  }
  return engine;
}

extern "C" void jw_js_free(JwJsEngine* engine) {
  if (!engine) {
    return;
  }
  JSContext* cx = engine->cx;
  delete engine;
  JS_DestroyContext(cx);
}

extern "C" int jw_js_define_function(JwJsEngine* engine, const char* name,
                                     uint64_t id, char** error) {
  if (error) {
    *error = nullptr;
  }
  if (!engine || !name) {
    set_error(error, "invalid host function definition");
    return 1;
  }
  JSContext* cx = engine->cx;
  JSAutoRealm realm(cx, engine->global.get());
  JS::RootedObject global(cx, engine->global.get());
  JSFunction* function = js::DefineFunctionWithReserved(
      cx, global.get(), name, host_function, 0, JSPROP_ENUMERATE);
  if (!function) {
    set_error(error, take_error(cx));
    return 1;
  }
  if (id > 0xffffffffull) {
    set_error(error, "host function id exceeds uint32");
    return 1;
  }
  js::SetFunctionNativeReserved(reinterpret_cast<JSObject*>(function), 0,
                                JS::PrivateUint32Value(uint32_t(id)));
  return 0;
}

extern "C" int jw_js_eval(JwJsEngine* engine, const char* source, size_t len,
                          JwJsValue* out, char** error) {
  if (error) {
    *error = nullptr;
  }
  if (out) {
    std::memset(out, 0, sizeof(*out));
  }
  if (!engine) {
    set_error(error, "null engine");
    return 1;
  }
  JSContext* cx = engine->cx;
  JSAutoRealm realm(cx, engine->global.get());
  JS::CompileOptions options(cx);
  JS::SourceText<mozilla::Utf8Unit> text;
  const char* bytes = source ? source : "";
  if (!text.init(cx, bytes, len, JS::SourceOwnership::Borrowed)) {
    set_error(error, take_error(cx));
    return 1;
  }
  JS::RootedValue rval(cx);
  begin_budget(engine);
  bool ok = JS::Evaluate(cx, options, text, &rval);
  bool interrupted = engine->interrupted;
  engine->interrupted = false;
  end_budget(engine);
  if (!ok) {
    if (interrupted) {
      set_error(error, "script time budget exceeded; script stopped");
    } else {
      set_error(error, take_error(cx));
    }
    return 1;
  }
  if (out) {
    fill_jw_value(engine, cx, rval, out);
  }
  return 0;
}

extern "C" int jw_js_call_global(JwJsEngine* engine, const char* name,
                                 const JwJsValue* args, size_t argc,
                                 JwJsValue* out, char** error) {
  if (error) {
    *error = nullptr;
  }
  if (out) {
    std::memset(out, 0, sizeof(*out));
  }
  if (!engine || !name) {
    set_error(error, "invalid global call");
    return 1;
  }
  JSContext* cx = engine->cx;
  JSAutoRealm realm(cx, engine->global.get());
  JS::RootedObject global(cx, engine->global.get());
  JS::RootedValueVector values(cx);
  for (size_t i = 0; i < argc; i++) {
    JS::RootedValue value(cx);
    if (!jw_to_js(engine, cx, args[i], &value)) {
      set_error(error, take_error(cx));
      return 1;
    }
    if (!values.append(value)) {
      set_error(error, "out of memory building call arguments");
      return 1;
    }
  }
  JS::RootedValue rval(cx);
  begin_budget(engine);
  bool ok = JS_CallFunctionName(cx, global, name, JS::HandleValueArray(values),
                                &rval);
  bool interrupted = engine->interrupted;
  engine->interrupted = false;
  end_budget(engine);
  if (!ok) {
    if (interrupted) {
      set_error(error, "script time budget exceeded; script stopped");
    } else if (JS_IsExceptionPending(cx)) {
      set_error(error, take_error(cx));
    } else {
      set_error(error, std::string("call failed: ") + name);
    }
    return 1;
  }
  if (out) {
    fill_jw_value(engine, cx, rval, out);
  }
  return 0;
}

extern "C" int jw_js_drain_jobs(JwJsEngine* engine, char** error) {
  if (error) {
    *error = nullptr;
  }
  if (!engine) {
    set_error(error, "null engine");
    return 1;
  }
  JSAutoRealm realm(engine->cx, engine->global.get());
  begin_budget(engine);
  js::RunJobs(engine->cx);
  bool interrupted = engine->interrupted;
  engine->interrupted = false;
  end_budget(engine);
  if (interrupted) {
    set_error(error, "script time budget exceeded; script stopped");
    return 1;
  }
  return 0;
}

extern "C" void jw_js_set_time_budget(JwJsEngine* engine, uint64_t time_ms) {
  if (!engine) {
    return;
  }
  engine->time_budget_ms = time_ms;
  engine->interrupted = false;
  engine->budget_active = false;
}

extern "C" void jw_js_value_free(JwJsValue* value) {
  if (!value) {
    return;
  }
  if (value->tag == 4 && value->string) {
    std::free(value->string);
  }
  std::memset(value, 0, sizeof(*value));
}

extern "C" void jw_js_string_free(char* string) { std::free(string); }
