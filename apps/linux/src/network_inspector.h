#pragma once
#include <string>
#if KELPIE_LINUX_HAS_GTK
#include <gtk/gtk.h>
#else
typedef struct _GtkWidget GtkWidget;
#endif

namespace kelpie::linuxapp {
class LinuxApp;
class NetworkInspector {
 public:
  explicit NetworkInspector(LinuxApp& app);
  GtkWidget* widget() const { return root_; }
  void Refresh(bool force = true);
 private:
  LinuxApp& app_;
  GtkWidget* root_ = nullptr;
#if KELPIE_LINUX_HAS_GTK
  GtkWidget *search_, *method_, *type_, *source_, *tree_, *summary_, *detail_;
  GtkListStore* store_;
  std::string last_log_;
  void ShowSelection();
#endif
};
}
