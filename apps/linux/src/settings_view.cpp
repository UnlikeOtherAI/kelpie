#include "settings_view.h"

#include "linux_app.h"
#include "kelpie/address_input.h"
#include "kelpie/browser_user_agent.h"

#if KELPIE_LINUX_HAS_GTK
#include <gtk/gtk.h>
#endif

namespace kelpie::linuxapp {

#if KELPIE_LINUX_HAS_GTK && KELPIE_LINUX_HAS_CEF
namespace {

void AddCompatibilitySettings(GtkWidget* content, LinuxApp& app) {
  for (const auto& tab : app.Tabs()) {
    if (!tab.active) continue;
    auto* row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    const bool enabled = tab.compatibility != nullptr;
    struct Action {
      LinuxApp& app;
      TabLease lease;
      bool enable;
      bool refresh;
    };
    const auto add = [&](const char* label, bool refresh) {
      auto* button = gtk_button_new_with_label(label);
      auto* action = new Action{app, {tab.id, tab.generation}, refresh || !enabled, refresh};
      g_signal_connect_data(button, "clicked", G_CALLBACK(+[](GtkButton* sender, gpointer raw) {
        const auto& change = *static_cast<Action*>(raw);
        if (change.app.ChangeCompatibility(change.lease, change.enable, change.refresh)) {
          gtk_widget_hide(gtk_widget_get_toplevel(GTK_WIDGET(sender)));
        } else {
          gtk_button_set_label(sender, "Capture in progress. Try again shortly.");
        }
      }), action, +[](gpointer raw, GClosure*) { delete static_cast<Action*>(raw); }, GConnectFlags(0));
      gtk_box_pack_start(GTK_BOX(row), button, FALSE, FALSE, 0);
    };
    add(enabled ? "Disable compatibility mode for this tab" : "Enable compatibility mode for this tab", false);
    if (enabled) add("Refresh browser identity", true);
    auto* hint = gtk_label_new("First use and refresh open your default browser. Reload the tab to test the change.");
    gtk_label_set_xalign(GTK_LABEL(hint), 0);
    gtk_label_set_line_wrap(GTK_LABEL(hint), TRUE);
    gtk_box_pack_start(GTK_BOX(content), row, FALSE, FALSE, 0);
    gtk_box_pack_start(GTK_BOX(content), hint, FALSE, FALSE, 0);
    return;
  }
}

void AddUserAgentSettings(GtkWidget* content, LinuxApp& app) {
  const auto saved = app.UserAgentOverride();
  const auto choice = UserAgentChoice(saved);
  auto* row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
  auto* selector = gtk_combo_box_text_new();
  auto* entry = gtk_entry_new();
  auto* save = gtk_button_new_with_label("Save user agent");
  auto* hint = gtk_label_new("Applies to this browser profile after restarting Kelpie.");

  for (const auto label : kUserAgentChoices) {
    gtk_combo_box_text_append_text(GTK_COMBO_BOX_TEXT(selector), label.data());
  }
  gtk_combo_box_set_active(GTK_COMBO_BOX(selector), static_cast<int>(choice));
  gtk_entry_set_placeholder_text(GTK_ENTRY(entry), "Custom user agent");
  if (choice == kCustomUserAgent) gtk_entry_set_text(GTK_ENTRY(entry), saved.c_str());
  gtk_widget_set_sensitive(entry, choice == kCustomUserAgent);

  g_signal_connect(selector, "changed", G_CALLBACK(+[](GtkComboBox* combo, gpointer data) {
    gtk_widget_set_sensitive(GTK_WIDGET(data),
        gtk_combo_box_get_active(combo) == static_cast<int>(kCustomUserAgent));
  }), entry);
  struct Controls {
    LinuxApp& app;
    GtkComboBox* selector;
    GtkEntry* entry;
    GtkLabel* hint;
  };
  auto* controls = new Controls{app, GTK_COMBO_BOX(selector), GTK_ENTRY(entry), GTK_LABEL(hint)};
  g_signal_connect_data(save, "clicked", G_CALLBACK(+[](GtkButton*, gpointer data) {
    const auto& controls = *static_cast<Controls*>(data);
    const int selected = gtk_combo_box_get_active(controls.selector);
    if (selected < 0) return;
    const bool custom = selected == static_cast<int>(kCustomUserAgent);
    const std::string value(custom ? gtk_entry_get_text(controls.entry) : kUserAgentPresets[selected]);
    if ((custom && value.empty()) || !IsValidUserAgent(value)) {
      gtk_label_set_text(controls.hint, "Enter printable ASCII without leading or trailing spaces.");
      return;
    }
    gtk_label_set_text(controls.hint, controls.app.SaveUserAgentOverride(value)
        ? "Saved. Restart Kelpie to apply the user agent." : "Could not save the user agent.");
  }), controls, +[](gpointer data, GClosure*) { delete static_cast<Controls*>(data); }, GConnectFlags(0));

  auto* label = gtk_label_new_with_mnemonic("_User agent");
  gtk_label_set_mnemonic_widget(GTK_LABEL(label), selector);
  for (auto* widget : {label, selector, entry, save}) {
    gtk_box_pack_start(GTK_BOX(row), widget, widget == entry, widget == entry, 0);
  }
  gtk_box_pack_start(GTK_BOX(content), row, FALSE, FALSE, 0);
  gtk_box_pack_start(GTK_BOX(content), hint, FALSE, FALSE, 0);
}

}  // namespace
#endif

SettingsView::SettingsView(LinuxApp& app) : app_(app) {}

void SettingsView::Show(GtkWindow* parent) {
#if KELPIE_LINUX_HAS_GTK
  if (dialog_ == nullptr) {
    dialog_ = gtk_dialog_new_with_buttons("Settings",
                                          parent,
                                          static_cast<GtkDialogFlags>(GTK_DIALOG_MODAL | GTK_DIALOG_DESTROY_WITH_PARENT),
                                          "_Close",
                                          GTK_RESPONSE_CLOSE,
                                          nullptr);
    content_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
    gtk_widget_set_hexpand(content_, TRUE);
    gtk_widget_set_vexpand(content_, TRUE);
    gtk_container_set_border_width(GTK_CONTAINER(content_), 14);
    gtk_window_set_default_size(GTK_WINDOW(dialog_), 640, 460);
    gtk_window_set_resizable(GTK_WINDOW(dialog_), TRUE);
    auto* scroll = gtk_scrolled_window_new(nullptr, nullptr);
    gtk_widget_set_vexpand(scroll, TRUE);
    gtk_container_add(GTK_CONTAINER(scroll), content_);
    gtk_container_add(GTK_CONTAINER(gtk_dialog_get_content_area(GTK_DIALOG(dialog_))), scroll);
    g_signal_connect(dialog_, "delete-event", G_CALLBACK(gtk_widget_hide_on_delete), nullptr);
    g_signal_connect_swapped(dialog_, "response", G_CALLBACK(gtk_widget_hide), dialog_);
  }
  Refresh();
  gtk_widget_show_all(dialog_);
#else
  (void)parent;
#endif
}

void SettingsView::Refresh() {
#if KELPIE_LINUX_HAS_GTK
  if (content_ == nullptr) {
    return;
  }
  GList* children = gtk_container_get_children(GTK_CONTAINER(content_));
  for (GList* item = children; item != nullptr; item = item->next) {
    gtk_widget_destroy(GTK_WIDGET(item->data));
  }
  g_list_free(children);

  const auto info = app_.DeviceInfo();
  const std::string summary = info["device"].value("name", "Kelpie") +
      "   ·   Port " + std::to_string(app_.port()) + "   ·   " + app_.MdnsStatusText();
  auto* heading = gtk_label_new(summary.c_str());
  gtk_label_set_xalign(GTK_LABEL(heading), 0);
  gtk_label_set_selectable(GTK_LABEL(heading), TRUE);
  gtk_box_pack_start(GTK_BOX(content_), heading, FALSE, FALSE, 4);
  auto* profile = gtk_label_new(app_.config().profile_dir.c_str());
  gtk_label_set_xalign(GTK_LABEL(profile), 0);
  gtk_label_set_ellipsize(GTK_LABEL(profile), PANGO_ELLIPSIZE_MIDDLE);
  gtk_label_set_selectable(GTK_LABEL(profile), TRUE);
  gtk_box_pack_start(GTK_BOX(content_), profile, FALSE, FALSE, 0);
  auto* row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
  auto* home = gtk_entry_new();
  auto* label = gtk_label_new_with_mnemonic("_Home page");
  gtk_label_set_mnemonic_widget(GTK_LABEL(label), home);
  gtk_entry_set_placeholder_text(GTK_ENTRY(home), "Start Page");
  if (!app_.HomeUrl().starts_with("kelpie:")) gtk_entry_set_text(GTK_ENTRY(home), app_.HomeUrl().c_str());
  auto* save = gtk_button_new_with_label("Save");
  g_object_set_data(G_OBJECT(save), "home", home);
  g_signal_connect(save, "clicked", G_CALLBACK(+[](GtkButton* button, gpointer raw) {
    auto* app = static_cast<LinuxApp*>(raw);
    auto* entry = GTK_ENTRY(g_object_get_data(G_OBJECT(button), "home"));
    const std::string address = gtk_entry_get_text(entry);
    const auto url = address.empty() ? "kelpie://start" : ResolveAddressInput(address);
    if (!url.starts_with("http://") && !url.starts_with("https://") && url != "kelpie://start") {
      gtk_button_set_label(button, "Invalid URL");
      return;
    }
    try { app->SetHomeUrl(url); gtk_button_set_label(button, "Saved"); }
    catch (...) { gtk_button_set_label(button, "Save failed"); }
  }), &app_);
  g_signal_connect_swapped(home, "activate", G_CALLBACK(gtk_button_clicked), save);
  g_signal_connect_swapped(home, "changed", G_CALLBACK(+[](GtkButton* button) { gtk_button_set_label(button, "Save"); }), save);
  gtk_box_pack_start(GTK_BOX(row), label, FALSE, FALSE, 0);
  gtk_box_pack_start(GTK_BOX(row), home, TRUE, TRUE, 0);
  gtk_box_pack_start(GTK_BOX(row), save, FALSE, FALSE, 0);
  gtk_box_pack_start(GTK_BOX(content_), row, FALSE, FALSE, 6);
  auto* isolation=gtk_check_button_new_with_label("Isolate every new tab");
  gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(isolation),app_.IsolateNewTabs());
  g_signal_connect(isolation,"toggled",G_CALLBACK(+[](GtkToggleButton* button,gpointer raw) {
    static_cast<LinuxApp*>(raw)->SetIsolateNewTabs(gtk_toggle_button_get_active(button));
  }),&app_);
  gtk_box_pack_start(GTK_BOX(content_),isolation,FALSE,FALSE,0);
#if KELPIE_LINUX_HAS_CEF
  AddCompatibilitySettings(content_, app_);
  AddUserAgentSettings(content_, app_);
  auto* ai = gtk_button_new_with_label("Local AI…");
  gtk_widget_set_halign(ai, GTK_ALIGN_START);
  g_signal_connect_swapped(ai, "clicked", G_CALLBACK(+[](SettingsView* self) {
    self->inference_.Show(GTK_WINDOW(self->dialog_));
  }), this);
  gtk_box_pack_start(GTK_BOX(content_), ai, FALSE, FALSE, 4);
#endif
  gtk_box_pack_start(GTK_BOX(content_), gtk_label_new("Trusted computers — localhost is always allowed"), FALSE, FALSE, 8);
  try {
    for (const auto& computer : app_.ComputerApprovals().store().List()) {
      const std::string address = computer.at("publicKey");
      auto* row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
      const auto label = computer.at("name").get<std::string>() + "  " + computer.at("address").get<std::string>() + "  " + address;
      gtk_box_pack_start(GTK_BOX(row), gtk_label_new(label.c_str()), TRUE, TRUE, 0);
      auto* revoke = gtk_button_new_with_label("Revoke");
      struct Action { SettingsView* self; std::string address; };
      auto* action = new Action{this, address};
      g_signal_connect_data(revoke, "clicked", G_CALLBACK(+[](GtkButton*, gpointer raw) {
        const auto action = *static_cast<Action*>(raw);
        try { action.self->app_.ComputerApprovals().store().Revoke(action.address); }
        catch (...) { action.self->app_.ShowToast("Could not revoke this computer."); }
        action.self->Refresh(); gtk_widget_show_all(action.self->dialog_);
      }), action, +[](gpointer raw, GClosure*) { delete static_cast<Action*>(raw); }, GConnectFlags(0));
      gtk_box_pack_start(GTK_BOX(row), revoke, FALSE, FALSE, 0);
      gtk_box_pack_start(GTK_BOX(content_), row, FALSE, FALSE, 0);
    }
  } catch (...) {
    gtk_box_pack_start(GTK_BOX(content_), gtk_label_new("Could not read trusted computers."), FALSE, FALSE, 0);
  }

#endif
}

}  // namespace kelpie::linuxapp
