#import "CEFBridge_Internal.h"

#include <atomic>
#include <cstdlib>

extern "C" char *KelpieBeginChromiumDownload(int32_t, uint32_t, const char *, const char *, const char *, const char *, int32_t);
extern "C" void KelpieUpdateChromiumDownload(int32_t, uint32_t, int64_t, int64_t, int32_t, int32_t);

namespace {
struct DownloadHandler {
    cef_download_handler_t api{};
    std::atomic<int> refs{1};
    __unsafe_unretained CEFBridge *owner{nil};
};

int Begin(cef_download_handler_t *self, cef_browser_t *browser, cef_download_item_t *item,
          const cef_string_t *name, cef_before_download_callback_t *callback) {
    auto *handler = reinterpret_cast<DownloadHandler *>(self);
    CEFBridge *owner = handler->owner;
    NSString *url = CEFBridgeStringFromUserFree(item->get_url ? item->get_url(item) : nullptr);
    NSString *originalURL = CEFBridgeStringFromUserFree(item->get_original_url ? item->get_original_url(item) : nullptr);
    NSString *mimeType = CEFBridgeStringFromUserFree(item->get_mime_type ? item->get_mime_type(item) : nullptr);
    NSString *suggested = name && name->str
        ? [[NSString alloc] initWithCharacters:(const unichar *)name->str length:name->length] : @"download";
    NSString *tabId = owner != nil ? owner->_identifier : nil;
    int32_t isAgent = 0;
    if (owner != nil) {
        @synchronized (owner) {
            if ([owner->_pendingAgentDownloadURLs containsObject:url]) {
                [owner->_pendingAgentDownloadURLs removeObject:url];
                isAgent = 1;
            } else if (originalURL.length > 0 && [owner->_pendingAgentDownloadURLs containsObject:originalURL]) {
                [owner->_pendingAgentDownloadURLs removeObject:originalURL];
                isAgent = 1;
            }
        }
    }
    char *file = KelpieBeginChromiumDownload(
        browser->get_identifier(browser),
        item->get_id(item),
        url.UTF8String ?: "",
        suggested.UTF8String ?: "download",
        tabId ? tabId.UTF8String : "",
        mimeType.length > 0 ? mimeType.UTF8String : "",
        isAgent
    );
    if (file) {
        cef_string_t path = CEFBridgeStringCreate([NSString stringWithUTF8String:file]);
        free(file);
        callback->cont(callback, &path, 0);
        CEFBridgeStringClear(&path);
    }
    if (callback != nullptr) callback->base.release(&callback->base);
    if (item != nullptr) item->base.release(&item->base);
    if (browser != nullptr) browser->base.release(&browser->base);
    return 1;
}

void Updated(cef_download_handler_t *, cef_browser_t *browser, cef_download_item_t *item,
             cef_download_item_callback_t *callback) {
    if (item != nullptr && item->is_valid(item)) {
        const int complete = item->is_complete(item);
        KelpieUpdateChromiumDownload(browser->get_identifier(browser), item->get_id(item),
                                     item->get_received_bytes(item), item->get_total_bytes(item),
                                     complete, !complete && !item->is_in_progress(item));
    }
    if (callback != nullptr) callback->base.release(&callback->base);
    if (item != nullptr) item->base.release(&item->base);
    if (browser != nullptr) browser->base.release(&browser->base);
}
}  // namespace

cef_download_handler_t *CEFBridgeCreateDownloadHandler(CEFBridge * _Nullable owner) {
    auto *h = new DownloadHandler;
    h->owner = owner;
    h->api.base.size = sizeof(h->api);
    h->api.base.add_ref = [](cef_base_ref_counted_t *p) { ++reinterpret_cast<DownloadHandler *>(p)->refs; };
    h->api.base.release = [](cef_base_ref_counted_t *p) -> int {
        auto *handler = reinterpret_cast<DownloadHandler *>(p);
        if (--handler->refs) return 0;
        delete handler;
        return 1;
    };
    h->api.base.has_one_ref = [](cef_base_ref_counted_t *p) -> int { return reinterpret_cast<DownloadHandler *>(p)->refs == 1; };
    h->api.base.has_at_least_one_ref = [](cef_base_ref_counted_t *p) -> int { return reinterpret_cast<DownloadHandler *>(p)->refs > 0; };
    h->api.can_download = [](cef_download_handler_t *, cef_browser_t *browser, const cef_string_t *, const cef_string_t *) {
        if (browser != nullptr) browser->base.release(&browser->base);
        return 1;
    };
    h->api.on_before_download = Begin;
    h->api.on_download_updated = Updated;
    return &h->api;
}

void CEFBridgeNullifyDownloadHandler(cef_download_handler_t *handler) {
    if (handler != nullptr) {
        reinterpret_cast<DownloadHandler *>(handler)->owner = nil;
    }
}
