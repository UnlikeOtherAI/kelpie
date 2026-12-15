#pragma once
#include "inference_dialog.h"

#if KELPIE_LINUX_HAS_GTK
#include <gtk/gtk.h>
#else
typedef struct _GtkWidget GtkWidget;
typedef struct _GtkWindow GtkWindow;
#endif

namespace kelpie::linuxapp {

class LinuxApp;

class SettingsView {
 public:
  explicit SettingsView(LinuxApp& app);

  void Show(GtkWindow* parent);
  void Refresh();
  bool Poll(bool closing) {
#if KELPIE_LINUX_HAS_GTK && KELPIE_LINUX_HAS_CEF
    return inference_.Poll(closing);
#else
    return true;
#endif
  }

 private:
  LinuxApp& app_;
#if KELPIE_LINUX_HAS_GTK && KELPIE_LINUX_HAS_CEF
  InferenceDialog inference_{app_};
#endif
  GtkWidget* dialog_ = nullptr;
  GtkWidget* content_ = nullptr;
};

}  // namespace kelpie::linuxapp
