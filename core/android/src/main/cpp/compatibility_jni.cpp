#include "jni_utf8.h"

#include "kelpie/browser_compatibility.h"

// Synchronous on Dispatchers.IO. The callback and all JNI references are
// confined to this invocation, including the launch failure path.
extern "C" JNIEXPORT jstring JNICALL
Java_com_kelpie_browser_nativecore_BrowserGatewayNative_captureCompatibility(
    JNIEnv* env, jobject, jstring path, jboolean refresh, jobject launcher) {
  jclass predicate = env->FindClass("java/util/function/Predicate");
  if (!predicate) return nullptr;
  jmethodID open = env->GetMethodID(predicate, "test", "(Ljava/lang/Object;)Z");
  if (!open) return nullptr;
  try {
    const auto result = kelpie::CaptureCompatibility(kelpie::jni::JStringToUtf8(env, path), refresh,
        [env, launcher, open](const std::string& url) {
          jstring uri = kelpie::jni::Utf8ToJString(env, url);
          if (!uri) return false;
          const auto launched = env->CallBooleanMethod(launcher, open, uri);
          env->DeleteLocalRef(uri);
          return !env->ExceptionCheck() && launched == JNI_TRUE;
        });
    if (env->ExceptionCheck()) return nullptr;
    return kelpie::jni::Utf8ToJString(env, result.dump());
  } catch (...) {
    return nullptr;
  }
}
