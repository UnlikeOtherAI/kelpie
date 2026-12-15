#include "network_inspector.h"
#include "linux_app.h"
#include <algorithm>
#include <sstream>

namespace kelpie::linuxapp {
#if KELPIE_LINUX_HAS_GTK
namespace {
enum Column { kMethod, kAddress, kStatus, kType, kId, kDetails };
std::string Cell(GtkTreeModel* model, GtkTreeIter* iter, Column column) {
  gchar* value = nullptr;
  gtk_tree_model_get(model, iter, column, &value, -1);
  std::string text = value ? value : "";
  g_free(value);
  return text;
}
std::string Fold(const std::string& text) {
  auto* lower = g_utf8_casefold(text.c_str(), -1);
  std::string value(lower);
  g_free(lower);
  return value;
}
std::string Resource(const nlohmann::json& item) {
  const auto raw = Fold(item.value("resource_type",item.value("category","")));
  if (raw == "fetch" || raw == "xhr" || item.value("initiator","") == "js") return "Fetch/XHR";
  if (raw == "document" || raw == "html") return "Document";
  if (raw == "stylesheet" || raw == "css") return "CSS";
  if (raw == "script" || raw == "js") return "JS";
  if (raw == "font") return "Font";
  if (raw == "image") return "Image";
  if (raw == "json") return "JSON";
  return "Other";
}
bool Matches(GtkWidget* combo, const std::string& text) {
  const auto* value = gtk_combo_box_get_active_id(GTK_COMBO_BOX(combo));
  return !value || !*value || value == text;
}
std::string Bytes(std::int64_t size) {
  auto* formatted = g_format_size(std::max<std::int64_t>(0, size));
  std::string text(formatted);
  g_free(formatted);
  return text;
}
}

NetworkInspector::NetworkInspector(LinuxApp& app) : app_(app) {
  root_ = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10);
  gtk_container_set_border_width(GTK_CONTAINER(root_), 12);
  gtk_widget_set_vexpand(root_, TRUE);
  auto* filters = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
  gtk_box_pack_start(GTK_BOX(root_), filters, FALSE, FALSE, 0);
  search_ = gtk_search_entry_new();
  gtk_entry_set_placeholder_text(GTK_ENTRY(search_), "Filter requests");
  gtk_box_pack_start(GTK_BOX(filters), search_, TRUE, TRUE, 0);
  auto refresh = +[](GtkWidget*, gpointer raw) { static_cast<NetworkInspector*>(raw)->Refresh(); };
  g_signal_connect(search_, "search-changed", G_CALLBACK(refresh), this);
  auto combo = [&](const char* label, std::initializer_list<const char*> options) {
    auto* box = gtk_combo_box_text_new();
    gtk_combo_box_text_append(GTK_COMBO_BOX_TEXT(box), "", label);
    for (auto* value : options) gtk_combo_box_text_append(GTK_COMBO_BOX_TEXT(box), value, value);
    gtk_combo_box_set_active(GTK_COMBO_BOX(box), 0);
    atk_object_set_name(gtk_widget_get_accessible(box), label);
    gtk_box_pack_start(GTK_BOX(filters), box, FALSE, FALSE, 0);
    g_signal_connect(box, "changed", G_CALLBACK(refresh), this);
    return box;
  };
  method_ = combo("Method", {"GET","POST","PUT","PATCH","DELETE","HEAD","OPTIONS"});
  type_ = combo("Type", {"Document","Fetch/XHR","CSS","JS","Image","Font","JSON","Other"});
  source_ = combo("Source", {"Browser","Script"});
  auto* clear = gtk_button_new_with_label("Clear");
  g_signal_connect_swapped(clear, "clicked", G_CALLBACK(+[](NetworkInspector* self) {
    self->app_.ClearNetworkLog();
    self->Refresh();
  }), this);
  gtk_box_pack_end(GTK_BOX(filters), clear, FALSE, FALSE, 0);
  summary_ = gtk_label_new("");
  gtk_label_set_xalign(GTK_LABEL(summary_), 0);
  gtk_box_pack_start(GTK_BOX(root_), summary_, FALSE, FALSE, 0);
  auto* split = gtk_paned_new(GTK_ORIENTATION_HORIZONTAL);
  gtk_box_pack_start(GTK_BOX(root_), split, TRUE, TRUE, 0);
  store_ = gtk_list_store_new(6, G_TYPE_STRING, G_TYPE_STRING, G_TYPE_STRING, G_TYPE_STRING, G_TYPE_STRING, G_TYPE_STRING);
  tree_ = gtk_tree_view_new_with_model(GTK_TREE_MODEL(store_));
  g_object_unref(store_);
  int index = 0;
  for (const auto* title : {"Method", "Address", "Status", "Type"}) {
    auto* cell = gtk_cell_renderer_text_new();
    auto* column = gtk_tree_view_column_new_with_attributes(title, cell, "text", index, nullptr);
    if (index == kAddress) {
      g_object_set(cell, "ellipsize", PANGO_ELLIPSIZE_MIDDLE, nullptr);
      gtk_tree_view_column_set_expand(column, TRUE);
    }
    gtk_tree_view_append_column(GTK_TREE_VIEW(tree_), column);
    ++index;
  }
  auto* selection = gtk_tree_view_get_selection(GTK_TREE_VIEW(tree_));
  g_signal_connect_swapped(selection, "changed", G_CALLBACK(+[](NetworkInspector* self) { self->ShowSelection(); }), this);
  auto* left = gtk_scrolled_window_new(nullptr, nullptr);
  gtk_container_add(GTK_CONTAINER(left), tree_);
  gtk_paned_pack1(GTK_PANED(split), left, TRUE, FALSE);
  auto* right = gtk_scrolled_window_new(nullptr, nullptr);
  detail_ = gtk_text_view_new();
  gtk_text_view_set_editable(GTK_TEXT_VIEW(detail_), FALSE);
  gtk_text_view_set_wrap_mode(GTK_TEXT_VIEW(detail_), GTK_WRAP_WORD_CHAR);
  gtk_text_view_set_left_margin(GTK_TEXT_VIEW(detail_), 16);
  gtk_text_view_set_right_margin(GTK_TEXT_VIEW(detail_), 16);
  gtk_text_view_set_top_margin(GTK_TEXT_VIEW(detail_), 14);
  gtk_container_add(GTK_CONTAINER(right), detail_);
  gtk_paned_pack2(GTK_PANED(split), right, TRUE, FALSE);
  gtk_paned_set_position(GTK_PANED(split), 540);
}

void NetworkInspector::ShowSelection() {
  auto* selection = gtk_tree_view_get_selection(GTK_TREE_VIEW(tree_));
  GtkTreeIter row;
  GtkTreeModel* model = nullptr;
  auto text = gtk_tree_selection_get_selected(selection, &model, &row)
      ? Cell(model, &row, kDetails) : "Select a request to see its details.";
  gtk_text_buffer_set_text(gtk_text_view_get_buffer(GTK_TEXT_VIEW(detail_)), text.c_str(), -1);
}

void NetworkInspector::Refresh(bool force) {
  if (!force && !gtk_widget_get_mapped(root_)) return;
  auto log = app_.NetworkLog();
  if (!force && log == last_log_) return;
  last_log_ = std::move(log);
  auto entries = nlohmann::json::parse(last_log_, nullptr, false);
  if (!entries.is_array()) return;
  auto* selection = gtk_tree_view_get_selection(GTK_TREE_VIEW(tree_));
  auto* model = GTK_TREE_MODEL(store_);
  GtkTreeIter row;
  std::string selected;
  if (gtk_tree_selection_get_selected(selection, nullptr, &row)) selected = Cell(model, &row, kId);
  gtk_list_store_clear(store_);
  const auto query = Fold(gtk_entry_get_text(GTK_ENTRY(search_)));
  std::int64_t total = 0;
  int count = 0, errors = 0;
  for (const auto& entry : entries) {
    const auto url = entry.value("url","");
    const auto method = entry.value("method","");
    const auto resource = Resource(entry);
    const std::string source = entry.value("initiator","") == "js" ? "Script" : "Browser";
    if (!Matches(method_, method) || !Matches(type_, resource) || !Matches(source_, source)) continue;
    if (!query.empty() && Fold(method + " " + url).find(query) == std::string::npos) continue;
    const auto code = entry.value("status_code", 0);
    const auto status = code > 0 ? std::to_string(code) : "Failed";
    const auto id = entry.value("id","");
    const auto bytes = entry.value("size", std::int64_t{0});
    std::ostringstream details;
    details << method << "  " << status << " " << entry.value("status_text","") << "\n\n" << url;
    if (entry.contains("failure")) details << "\n\n" << entry.value("failure","");
    details << "\n\nType    " << resource << "\nSource    " << source
            << "\nContent type    " << entry.value("content_type","")
            << "\nTransferred    " << (bytes > 0 ? Bytes(bytes) : "Unknown")
            << "\nDuration    " << entry.value("duration",0) << " ms"
            << "\nStarted    " << entry.value("start_time","");
    gtk_list_store_insert_with_values(store_, &row, -1, kMethod, method.c_str(), kAddress, url.c_str(),
        kStatus, status.c_str(), kType, resource.c_str(), kId, id.c_str(), kDetails, details.str().c_str(), -1);
    if (id == selected) gtk_tree_selection_select_iter(selection, &row);
    ++count;
    if (code == 0 || code >= 400) ++errors;
    total += bytes;
  }
  if (!gtk_tree_selection_get_selected(selection, nullptr, &row) && gtk_tree_model_get_iter_first(model, &row))
    gtk_tree_selection_select_iter(selection, &row);
  if (!count) ShowSelection();
  const auto label = std::to_string(count) + " of " + std::to_string(entries.size()) +
      " requests   ·   " + Bytes(total) + " transferred   ·   " + std::to_string(errors) + " failed";
  gtk_label_set_text(GTK_LABEL(summary_), label.c_str());
}
#else
NetworkInspector::NetworkInspector(LinuxApp& app) : app_(app) {}
void NetworkInspector::Refresh(bool) {}
#endif
}
