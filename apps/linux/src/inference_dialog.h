#pragma once
#if KELPIE_LINUX_HAS_GTK && KELPIE_LINUX_HAS_CEF
#include "linux_app.h"
#include "kelpie/tab_chat_session.h"
#include <gtk/gtk.h>
#include <future>

namespace kelpie::linuxapp {
class InferenceDialog {
 public:
  explicit InferenceDialog(LinuxApp& app) : app_(app) {}
  void Show(GtkWindow* parent);
  bool Poll(bool closing);
 private:
  using json = nlohmann::json;
  LinuxApp& app_;
  GtkWidget *dialog_ = nullptr, *panel_, *status_, *cancel_, *servers_, *name_, *url_, *key_,
            *model_, *prompt_, *context_, *transcript_, *file_, *forget_;
  json endpoints_;
  std::shared_ptr<TabChatSession> session_;
  std::optional<TabChatSession::Turn> turn_;
  TabLease lease_;
  std::future<json> pending_;
  std::shared_ptr<std::atomic<bool>> cancelled_;
  std::string method_;
  void Build(GtkWindow* parent);
  void Select();
  void Update(const std::string& select = {});
  void Transcript();
  void Action(const std::string& method);
  void Cancel();
};
}
#endif
