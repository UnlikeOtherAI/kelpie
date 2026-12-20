#pragma once

#include <jni.h>

#include <cstdint>
#include <string>

#include "kelpie/state_c_api.h"

namespace kelpie::jni {

inline std::string JStringToUtf8(JNIEnv* env, jstring value) {
  if (value == nullptr) {
    return {};
  }
  const jsize length = env->GetStringLength(value);
  if (length <= 0) {
    return {};
  }
  const jchar* chars = env->GetStringChars(value, nullptr);
  if (chars == nullptr) {
    return {};
  }

  std::string out;
  out.reserve(static_cast<std::size_t>(length));
  for (jsize i = 0; i < length; ++i) {
    uint32_t cp = chars[i];
    if (cp >= 0xD800 && cp <= 0xDBFF && i + 1 < length) {
      const uint32_t low = chars[i + 1];
      if (low >= 0xDC00 && low <= 0xDFFF) {
        cp = 0x10000 + (((cp - 0xD800) << 10) | (low - 0xDC00));
        ++i;
      }
    }
    if (cp < 0x80) {
      out.push_back(static_cast<char>(cp));
    } else if (cp < 0x800) {
      out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
      out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp < 0x10000) {
      out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
      out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
      out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else {
      out.push_back(static_cast<char>(0xF0 | (cp >> 18)));
      out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
      out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
      out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    }
  }
  env->ReleaseStringChars(value, chars);
  return out;
}

inline jstring Utf8BytesToJString(JNIEnv* env, const char* data, std::size_t size) {
  std::u16string utf16;
  utf16.reserve(size);
  std::size_t i = 0;
  while (i < size) {
    const uint8_t b0 = static_cast<uint8_t>(data[i]);
    uint32_t cp = 0xFFFD;
    if (b0 < 0x80) {
      cp = b0;
      i += 1;
    } else if ((b0 & 0xE0) == 0xC0 && i + 1 < size) {
      cp = ((b0 & 0x1F) << 6) | (static_cast<uint8_t>(data[i + 1]) & 0x3F);
      i += 2;
    } else if ((b0 & 0xF0) == 0xE0 && i + 2 < size) {
      cp = ((b0 & 0x0F) << 12) | ((static_cast<uint8_t>(data[i + 1]) & 0x3F) << 6) |
           (static_cast<uint8_t>(data[i + 2]) & 0x3F);
      i += 3;
    } else if ((b0 & 0xF8) == 0xF0 && i + 3 < size) {
      cp = ((b0 & 0x07) << 18) | ((static_cast<uint8_t>(data[i + 1]) & 0x3F) << 12) |
           ((static_cast<uint8_t>(data[i + 2]) & 0x3F) << 6) |
           (static_cast<uint8_t>(data[i + 3]) & 0x3F);
      i += 4;
    } else {
      i += 1;
    }
    if (cp <= 0xFFFF) {
      utf16.push_back(static_cast<char16_t>(cp));
    } else {
      cp -= 0x10000;
      utf16.push_back(static_cast<char16_t>(0xD800 + (cp >> 10)));
      utf16.push_back(static_cast<char16_t>(0xDC00 + (cp & 0x3FF)));
    }
  }
  return env->NewString(reinterpret_cast<const jchar*>(utf16.data()),
                        static_cast<jsize>(utf16.size()));
}

inline jstring Utf8ToJString(JNIEnv* env, const std::string& value) {
  return Utf8BytesToJString(env, value.data(), value.size());
}

inline jstring TakeOwnedCString(JNIEnv* env, char* value) {
  if (value == nullptr) {
    return nullptr;
  }
  const jstring result = Utf8BytesToJString(env, value, std::char_traits<char>::length(value));
  kelpie_free_string(value);
  return result;
}

}  // namespace kelpie::jni
