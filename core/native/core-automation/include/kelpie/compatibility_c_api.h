#pragma once

#ifdef __cplusplus
extern "C" {
#endif

// Synchronous. Use a worker thread. open_url runs at most once on that thread.
// Returns a JSON envelope, or null on allocation failure.
typedef int (*KelpieBrowserLauncher)(const char* url);
char* kelpie_compatibility_capture(const char* cache_path, int refresh, KelpieBrowserLauncher open_url);
void kelpie_compatibility_free(char* result);

#ifdef __cplusplus
}
#endif
