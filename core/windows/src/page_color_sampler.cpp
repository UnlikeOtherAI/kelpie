#include "page_color_sampler.h"
#include <algorithm>
#include <mutex>
#include <objidl.h>
#include <gdiplus.h>
#include <wincrypt.h>
#include <vector>

namespace kelpie::windows {
namespace {

// One process-wide GDI+ token avoids starting/shutting down GDI+ on worker
// threads (which leaks/fragments internal GDI+ heaps under repeated calls).
bool EnsureSamplerGdiPlus() {
  static std::once_flag once;
  static bool ready = false;
  std::call_once(once, [] {
    Gdiplus::GdiplusStartupInput input;
    ULONG_PTR token = 0;
    ready = Gdiplus::GdiplusStartup(&token, &input, nullptr) == Gdiplus::Ok;
  });
  return ready;
}

std::optional<COLORREF> AverageEdge(const std::string& encoded) {
  if (encoded.empty() || encoded.size() > 16 * 1024 * 1024) return std::nullopt;
  DWORD size = 0;
  if (!CryptStringToBinaryA(encoded.data(), static_cast<DWORD>(encoded.size()), CRYPT_STRING_BASE64,
                            nullptr, &size, nullptr, nullptr)) {
    return std::nullopt;
  }
  HGLOBAL memory = GlobalAlloc(GMEM_MOVEABLE, size);
  if (!memory) return std::nullopt;
  auto* bytes = static_cast<BYTE*>(GlobalLock(memory));
  const bool decoded = bytes && CryptStringToBinaryA(encoded.data(), static_cast<DWORD>(encoded.size()),
      CRYPT_STRING_BASE64, bytes, &size, nullptr, nullptr);
  GlobalUnlock(memory);
  if (!decoded) { GlobalFree(memory); return std::nullopt; }
  IStream* stream = nullptr;
  if (FAILED(CreateStreamOnHGlobal(memory, TRUE, &stream))) { GlobalFree(memory); return std::nullopt; }
  if (!EnsureSamplerGdiPlus()) { stream->Release(); return std::nullopt; }
  std::optional<COLORREF> result;
  {
    Gdiplus::Bitmap bitmap(stream);
    const UINT width = bitmap.GetWidth(), height = bitmap.GetHeight();
    if (bitmap.GetLastStatus() == Gdiplus::Ok && width > 0 && height > 0 &&
        width <= 16384 && height <= 16384 && static_cast<std::uint64_t>(width) * height <= 32000000) {
      const UINT rows = std::min(height, 24U);
      const UINT step_x = std::max(1U, width / 256);
      Gdiplus::Rect region(0, 0, static_cast<INT>(width), static_cast<INT>(rows));
      Gdiplus::BitmapData locked{};
      if (bitmap.LockBits(&region, Gdiplus::ImageLockModeRead, PixelFormat32bppARGB, &locked) == Gdiplus::Ok) {
        unsigned long red = 0, green = 0, blue = 0, count = 0;
        const auto* base = static_cast<const BYTE*>(locked.Scan0);
        for (UINT y = 0; y < rows; y += 2) {
          const BYTE* row = base + static_cast<std::ptrdiff_t>(y) * locked.Stride;
          for (UINT x = 0; x < width; x += step_x) {
            const BYTE* px = row + static_cast<std::size_t>(x) * 4U;
            blue += px[0];
            green += px[1];
            red += px[2];
            ++count;
          }
        }
        bitmap.UnlockBits(&locked);
        if (count) result = RGB(red / count, green / count, blue / count);
      }
    }
  }
  stream->Release();
  return result;
}

constexpr unsigned kMaxRetries = 3;

}  // namespace

void PageColorSampler::Invalidate() {
  ++epoch_;
  sampled_epoch_ = 0;
  retry_count_ = 0;
  next_sample_ = 0;
}

std::optional<COLORREF> PageColorSampler::Poll(DesktopBrowserControl& engine,
                                               const TabSnapshot& tab, std::uint64_t now) {
  std::optional<COLORREF> result;
  const bool changed = tab.id != tab_id_ || tab.generation != generation_ ||
      tab.url != url_ || (tab.is_loading && !loading_) || (!tab.is_loading && loading_);
  if (changed) {
    ++epoch_;
    tab_id_ = tab.id;
    generation_ = tab.generation;
    url_ = tab.url;
    sampled_epoch_ = 0;
    retry_count_ = 0;
    next_sample_ = now;
  }
  loading_ = tab.is_loading;
  if (pending_.valid() && pending_.wait_for(std::chrono::seconds(0)) == std::future_status::ready) {
    const auto sample = pending_.get();
    if (sample.epoch == epoch_ && sample.url == url_ && sample.color) {
      sampled_epoch_ = epoch_;
      retry_count_ = 0;
      result = sample.color;
    } else if (sample.epoch == epoch_) {
      ++retry_count_;
      // Back off on failed captures instead of hammering CDP at 2 Hz forever.
      const std::uint64_t backoff_ms = retry_count_ == 1 ? 2000 : retry_count_ == 2 ? 5000 : 15000;
      next_sample_ = now + backoff_ms;
    }
  }
  // Once a settled document has been sampled, do not keep capturing full-viewport
  // screenshots every 500ms while idle.
  if (pending_.valid() || tab.is_loading || sampled_epoch_ == epoch_ ||
      retry_count_ >= kMaxRetries || now < next_sample_ || ui::HighContrast()) {
    return result;
  }
  next_sample_ = now + 2000;
  const auto epoch = epoch_;
  const TabLease lease{tab.id, tab.generation};
  pending_ = std::async(std::launch::async, [&engine, lease, epoch] {
    Result sample{epoch, {}, std::nullopt};
    try {
      nlohmann::json appearance;
      if (!engine.ReadAppearance(lease, &appearance, std::chrono::milliseconds(400)).ok) return sample;
      sample.url = appearance.at("url").get<std::string>();
      sample.color = AverageEdge(appearance.at("data").get<std::string>());
    } catch (...) {
      // A closed renderer or malformed page result cannot break chrome.
    }
    return sample;
  });
  return result;
}

bool PageColorSampler::Drain() {
  if (!pending_.valid()) return true;
  if (pending_.wait_for(std::chrono::seconds(0)) != std::future_status::ready) return false;
  pending_.get();
  return true;
}

}  // namespace kelpie::windows
