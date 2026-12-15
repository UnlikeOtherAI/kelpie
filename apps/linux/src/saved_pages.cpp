#include "saved_pages.h"
#include "linux_app.h"

namespace kelpie::linuxapp {
#if KELPIE_LINUX_HAS_GTK
namespace {
std::string VisitTime(const std::string& iso) {
  auto* utc = g_date_time_new_from_iso8601(iso.c_str(), nullptr);
  if (!utc) return iso;
  auto* local = g_date_time_to_local(utc);
  auto* display = g_date_time_format(local, "%x  %X");
  std::string result(display ? display : "");
  g_free(display);
  g_date_time_unref(local);
  g_date_time_unref(utc);
  return result;
}
GtkWidget* Label(const std::string& text, bool secondary) {
  auto* label = gtk_label_new(text.c_str());
  gtk_label_set_xalign(GTK_LABEL(label), 0);
  gtk_label_set_ellipsize(GTK_LABEL(label), PANGO_ELLIPSIZE_END);
  if (secondary) gtk_style_context_add_class(gtk_widget_get_style_context(label), "dim-label");
  return label;
}
}
SavedPages::SavedPages(LinuxApp& app, Kind kind) : app_(app), kind_(kind) {
  root_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10);
  gtk_container_set_border_width(GTK_CONTAINER(root_), 12);
  gtk_widget_set_vexpand(root_, TRUE);
  auto* controls = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
  gtk_box_pack_start(GTK_BOX(root_), controls, FALSE, FALSE, 0);
  search_ = gtk_search_entry_new();
  gtk_entry_set_placeholder_text(GTK_ENTRY(search_), kind == Kind::History ? "Search history" : "Search bookmarks");
  gtk_box_pack_start(GTK_BOX(controls), search_, TRUE, TRUE, 0);
  g_signal_connect_swapped(search_, "search-changed", G_CALLBACK(+[](SavedPages* self) { self->Refresh(); }), this);
  if (kind == Kind::History) {
    clear_ = gtk_button_new_with_label("Clear history");
    gtk_box_pack_start(GTK_BOX(controls), clear_, FALSE, FALSE, 0);
    g_signal_connect_swapped(clear_, "clicked", G_CALLBACK(+[](SavedPages* self) {
      self->app_.ClearHistory();
      self->Refresh();
    }), this);
  }
  list_ = gtk_list_box_new();
  auto* placeholder = gtk_label_new(kind == Kind::History ? "No history" : "No bookmarks");
  gtk_widget_show(placeholder);
  gtk_list_box_set_placeholder(GTK_LIST_BOX(list_), placeholder);
  auto* scroll = gtk_scrolled_window_new(nullptr, nullptr);
  gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
  gtk_box_pack_start(GTK_BOX(root_), scroll, TRUE, TRUE, 0);
  gtk_container_add(GTK_CONTAINER(scroll), list_);
  g_signal_connect(list_, "row-activated", G_CALLBACK(+[](GtkListBox* box, GtkListBoxRow* row, gpointer raw) {
    auto* url = static_cast<const char*>(g_object_get_data(G_OBJECT(row), "url"));
    if (url && static_cast<SavedPages*>(raw)->app_.Navigate(url))
      gtk_widget_hide(gtk_widget_get_toplevel(GTK_WIDGET(box)));
  }), this);
}

void SavedPages::Refresh(bool force) {
  if (!force && !gtk_widget_get_mapped(root_)) return;
  const bool history = kind_ == Kind::History;
  auto data = history ? app_.HistoryJson() : app_.BookmarksJson();
  if (!force && data == previous_) return;
  previous_ = std::move(data);
  const auto entries = nlohmann::json::parse(previous_, nullptr, false);
  if (!entries.is_array()) return;
  auto* children = gtk_container_get_children(GTK_CONTAINER(list_));
  for (auto* item = children; item; item = item->next) gtk_widget_destroy(GTK_WIDGET(item->data));
  g_list_free(children);
  if (history) gtk_widget_set_sensitive(clear_, !entries.empty());
  const auto* query = gtk_entry_get_text(GTK_ENTRY(search_));
  for (const auto& entry : entries) {
    const auto url = entry.value("url","");
    const auto title = entry.value("title","");
    if (url.empty() || (*query && !g_str_match_string(query, (title + " " + url).c_str(), TRUE))) continue;
    auto* row = gtk_list_box_row_new();
    auto* box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    gtk_container_set_border_width(GTK_CONTAINER(box), 10);
    auto* labels = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
    gtk_box_pack_start(GTK_BOX(box), labels, TRUE, TRUE, 0);
    gtk_box_pack_start(GTK_BOX(labels), Label(title.empty() ? url : title, false), FALSE, FALSE, 0);
    if (!title.empty()) gtk_box_pack_start(GTK_BOX(labels), Label(url, true), FALSE, FALSE, 0);
    gtk_container_add(GTK_CONTAINER(row), box);
    gtk_widget_set_tooltip_text(row, url.c_str());
    g_object_set_data_full(G_OBJECT(row), "url", g_strdup(url.c_str()), g_free);
    if (history) {
      auto* time = Label(VisitTime(entry.value("timestamp","")), true);
      gtk_label_set_ellipsize(GTK_LABEL(time), PANGO_ELLIPSIZE_NONE);
      gtk_box_pack_end(GTK_BOX(box), time, FALSE, FALSE, 0);
    } else {
      auto* remove = gtk_button_new_from_icon_name("user-trash-symbolic", GTK_ICON_SIZE_BUTTON);
      gtk_button_set_relief(GTK_BUTTON(remove), GTK_RELIEF_NONE);
      gtk_widget_set_tooltip_text(remove, "Remove bookmark");
      atk_object_set_name(gtk_widget_get_accessible(remove), ("Remove " + title).c_str());
      g_object_set_data_full(G_OBJECT(remove), "id", g_strdup(entry.value("id","").c_str()), g_free);
      g_signal_connect(remove, "clicked", G_CALLBACK(+[](GtkButton* button, gpointer raw) {
        auto* self = static_cast<SavedPages*>(raw);
        self->app_.RemoveBookmark(static_cast<const char*>(g_object_get_data(G_OBJECT(button), "id")));
      }), this);
      gtk_box_pack_end(GTK_BOX(box), remove, FALSE, FALSE, 0);
    }
    gtk_container_add(GTK_CONTAINER(list_), row);
  }
  gtk_widget_show_all(list_);
}
#else
SavedPages::SavedPages(LinuxApp& app, Kind kind) : app_(app), kind_(kind) {}
void SavedPages::Refresh(bool) {}
#endif
}
