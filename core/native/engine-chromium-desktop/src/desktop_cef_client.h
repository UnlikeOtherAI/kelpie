#pragma once

#include <set>
#include <string>
#include <vector>

#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_dialog_handler.h"
#include "include/cef_download_handler.h"
#include "include/cef_jsdialog_handler.h"
#include "include/cef_permission_handler.h"
#include "include/cef_render_handler.h"
#include "include/cef_request_handler.h"
#include "include/cef_version.h"

#include "desktop_engine_impl.h"

namespace kelpie {

// The single CefClient behind every Kelpie tab.
//
// Its event methods are split across translation units by responsibility:
// lifecycle, loading, and dialogs in `desktop_engine.cpp`; favicon capture in
// `desktop_engine_favicon.cpp`. The declaration lives here so both can define
// members of the same class.
class DesktopCefClient final : public CefClient,
                               public CefLifeSpanHandler,
                               public CefLoadHandler,
                               public CefDisplayHandler,
                               public CefRenderHandler,
                               public CefDialogHandler,
                               public CefDownloadHandler,
                               public CefJSDialogHandler,
                               public CefPermissionHandler,
                               public CefRequestHandler {
 public:
  explicit DesktopCefClient(DesktopEngine::Impl* owner) : owner_(owner) {}
  DesktopCefClient(DesktopEngine::Impl* owner, int opener) : owner_(owner), opener_(opener) {}

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefRenderHandler> GetRenderHandler() override { return this; }
  CefRefPtr<CefDialogHandler> GetDialogHandler() override;
  CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return owner_->config.downloads ? this : nullptr; }
  bool CanDownload(CefRefPtr<CefBrowser>, const CefString&, const CefString&) override { return true; }
  // Older supported CEF SDKs use void here, newer ones return whether the event was handled.
  using BeforeDownloadResult = decltype(std::declval<CefDownloadHandler&>().OnBeforeDownload(
      nullptr, nullptr, std::declval<const CefString&>(), nullptr));
  BeforeDownloadResult OnBeforeDownload(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem>, const CefString&,
                        CefRefPtr<CefBeforeDownloadCallback>) override;
  void OnDownloadUpdated(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem>,
                         CefRefPtr<CefDownloadItemCallback>) override;
  CefRefPtr<CefJSDialogHandler> GetJSDialogHandler() override { return this; }

  CefRefPtr<CefPermissionHandler> GetPermissionHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
  // App links and new-window replay live in `desktop_engine_new_windows.cpp`.
  bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser,
                      CefRefPtr<CefFrame> frame,
                      CefRefPtr<CefRequest> request,
                      bool user_gesture,
                      bool is_redirect) override;
  bool OnCertificateError(CefRefPtr<CefBrowser> browser,
                          cef_errorcode_t cert_error,
                          const CefString& request_url,
                          CefRefPtr<CefSSLInfo> ssl_info,
                          CefRefPtr<CefCallback> callback) override;
  bool OnRequestMediaAccessPermission(CefRefPtr<CefBrowser> browser,
                                      CefRefPtr<CefFrame> frame,
                                      const CefString& requesting_origin,
                                      uint32_t requested_permissions,
                                      CefRefPtr<CefMediaAccessCallback> callback) override;

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override;
  bool OnBeforePopup(CefRefPtr<CefBrowser> browser,
                     CefRefPtr<CefFrame> frame,
#if CEF_VERSION_MAJOR >= 130
                     int popup_id,
#endif
                     const CefString& target_url,
                     const CefString& target_frame_name,
                     CefLifeSpanHandler::WindowOpenDisposition target_disposition,
                     bool user_gesture,
                     const CefPopupFeatures& popup_features,
                     CefWindowInfo& window_info,
                     CefRefPtr<CefClient>& client,
                     CefBrowserSettings& settings,
                     CefRefPtr<CefDictionaryValue>& extra_info,
                     bool* no_javascript_access) override;
  bool DoClose(CefRefPtr<CefBrowser> browser) override;
  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override;
  void OnLoadingStateChange(CefRefPtr<CefBrowser> browser,
                            bool is_loading,
                            bool can_go_back,
                            bool can_go_forward) override;
  void OnLoadEnd(CefRefPtr<CefBrowser> browser,
                 CefRefPtr<CefFrame> frame,
                 int http_status_code) override;
  void OnLoadStart(CefRefPtr<CefBrowser> browser,CefRefPtr<CefFrame> frame,
                   TransitionType transition_type) override;
  void OnLoadError(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   CefLoadHandler::ErrorCode error_code,
                   const CefString& error_text,
                   const CefString& failed_url) override;
  void OnAddressChange(CefRefPtr<CefBrowser> browser,
                       CefRefPtr<CefFrame> frame,
                       const CefString& url) override;
  void OnLoadingProgressChange(CefRefPtr<CefBrowser> browser, double progress) override;
  void OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString& title) override;
  void OnMediaAccessChange(CefRefPtr<CefBrowser> browser,
                           bool has_video_access,
                           bool has_audio_access) override;
  void OnFaviconURLChange(CefRefPtr<CefBrowser> browser,
                          const std::vector<CefString>& icon_urls) override;
  bool OnConsoleMessage(CefRefPtr<CefBrowser> browser,
                        cef_log_severity_t level,
                        const CefString& message,
                        const CefString& source,
                        int line) override;
  bool OnJSDialog(CefRefPtr<CefBrowser> browser,
                  const CefString& origin_url,
                  cef_jsdialog_type_t dialog_type,
                  const CefString& message_text,
                  const CefString& default_prompt_text,
                  CefRefPtr<CefJSDialogCallback> callback,
                  bool& suppress_message) override;
  void OnResetDialogState(CefRefPtr<CefBrowser> browser) override;

  bool OnFileDialog(CefRefPtr<CefBrowser> browser,
                    FileDialogMode mode,
                    const CefString& title,
                    const CefString& default_path,
                    const std::vector<CefString>& accept_filters,
#if CEF_VERSION_MAJOR >= 130
                    const std::vector<CefString>& accept_extensions,
                    const std::vector<CefString>& accept_descriptions,
#endif
                    CefRefPtr<CefFileDialogCallback> callback) override;

  void GetViewRect(CefRefPtr<CefBrowser> browser, CefRect& rect) override;
  void OnPopupShow(CefRefPtr<CefBrowser> browser, bool show) override;
  void OnPopupSize(CefRefPtr<CefBrowser> browser, const CefRect& rect) override;
  void OnPaint(CefRefPtr<CefBrowser> browser,
               PaintElementType type,
               const RectList& dirty_rects,
               const void* buffer,
               int width,
               int height) override;

 private:
  void ReplayPopupAsTab(CefRefPtr<CefBrowser> opener, const std::string& url);

  DesktopEngine::Impl* owner_;
  int opener_ = 0;
  bool microphone_prompt_pending_ = false;
  // Browsers whose current document already asked to open an app without a gesture.
  std::set<int> app_link_asked_;

  IMPLEMENT_REFCOUNTING(DesktopCefClient);
};

}  // namespace kelpie
