#pragma once
#include <string>
#if KELPIE_LINUX_HAS_GTK
#include <gtk/gtk.h>
#else
typedef struct _GtkWidget GtkWidget;
#endif
namespace kelpie::linuxapp {
class LinuxApp;
class SavedPages {
 public:
  enum class Kind { Bookmarks, History };
  SavedPages(LinuxApp& app, Kind kind);
  GtkWidget* widget() const { return root_; }
  void Refresh(bool force = true);
 private:
  LinuxApp& app_;
  Kind kind_;
  GtkWidget* root_ = nullptr;
#if KELPIE_LINUX_HAS_GTK
  GtkWidget *list_, *clear_, *search_;
  std::string previous_;
#endif
};
}
