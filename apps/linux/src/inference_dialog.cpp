#include "inference_dialog.h"
#if KELPIE_LINUX_HAS_GTK && KELPIE_LINUX_HAS_CEF
#include "linux_inference.h"

namespace kelpie::linuxapp {
namespace {
GtkWidget* Box(GtkWidget* parent, GtkOrientation direction, bool expand = false) {
  auto* box = gtk_box_new(direction, 8);
  gtk_box_pack_start(GTK_BOX(parent), box, expand, expand, 0);
  return box;
}
GtkWidget* Entry(GtkWidget* parent, const char* label) {
  auto* entry = gtk_entry_new();
  gtk_entry_set_placeholder_text(GTK_ENTRY(entry), label);
  atk_object_set_name(gtk_widget_get_accessible(entry), label);
  gtk_box_pack_start(GTK_BOX(parent), entry, TRUE, TRUE, 0);
  return entry;
}
std::string Text(GtkWidget* entry) { return gtk_entry_get_text(GTK_ENTRY(entry)); }
void Set(GtkWidget* entry, const std::string& value) { gtk_entry_set_text(GTK_ENTRY(entry), value.c_str()); }
std::string Selected(GtkWidget* combo) {
  const auto* id = gtk_combo_box_get_active_id(GTK_COMBO_BOX(combo));
  return id ? id : "";
}
}

void InferenceDialog::Build(GtkWindow* parent) {
  dialog_ = gtk_dialog_new_with_buttons("Local AI", parent,
      GtkDialogFlags(GTK_DIALOG_MODAL | GTK_DIALOG_DESTROY_WITH_PARENT), "Close", GTK_RESPONSE_CLOSE, nullptr);
  gtk_window_set_default_size(GTK_WINDOW(dialog_), 660, 540);
  g_signal_connect(dialog_, "response", G_CALLBACK(+[](GtkDialog* dialog, gint, gpointer raw) {
    static_cast<InferenceDialog*>(raw)->Cancel();
    gtk_widget_hide(GTK_WIDGET(dialog));
  }), this);
  g_signal_connect(dialog_, "delete-event", G_CALLBACK(gtk_widget_hide_on_delete), nullptr);
  auto* content = gtk_dialog_get_content_area(GTK_DIALOG(dialog_));
  gtk_container_set_border_width(GTK_CONTAINER(content), 12);
  panel_ = gtk_notebook_new();
  gtk_box_pack_start(GTK_BOX(content), panel_, TRUE, TRUE, 0);
  auto page = [&](const char* name) {
    auto* box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 12);
    gtk_container_set_border_width(GTK_CONTAINER(box), 14);
    gtk_notebook_append_page(GTK_NOTEBOOK(panel_), box, gtk_label_new(name));
    return box;
  };
  auto button = [&](GtkWidget* row, const char* label, const char* method) {
    auto* widget = gtk_button_new_with_label(label);
    gtk_box_pack_start(GTK_BOX(row), widget, FALSE, FALSE, 0);
    g_object_set_data_full(G_OBJECT(widget), "method", g_strdup(method), g_free);
    g_signal_connect(widget, "clicked", G_CALLBACK(+[](GtkButton* button, gpointer raw) {
      auto* self = static_cast<InferenceDialog*>(raw);
      self->Action(static_cast<const char*>(g_object_get_data(G_OBJECT(button), "method")));
    }), this);
    return widget;
  };
  auto* chat = page("Chat");
  auto* scroll = gtk_scrolled_window_new(nullptr, nullptr);
  gtk_box_pack_start(GTK_BOX(chat), scroll, TRUE, TRUE, 0);
  transcript_ = gtk_text_view_new();
  gtk_text_view_set_editable(GTK_TEXT_VIEW(transcript_), FALSE);
  gtk_text_view_set_wrap_mode(GTK_TEXT_VIEW(transcript_), GTK_WRAP_WORD_CHAR);
  gtk_text_view_set_left_margin(GTK_TEXT_VIEW(transcript_), 10);
  gtk_text_view_set_right_margin(GTK_TEXT_VIEW(transcript_), 10);
  gtk_container_add(GTK_CONTAINER(scroll), transcript_);
  context_ = gtk_check_button_new_with_label("Include page text with this message");
  gtk_box_pack_start(GTK_BOX(chat), context_, FALSE, FALSE, 0);
  auto* input = Box(chat, GTK_ORIENTATION_HORIZONTAL);
  prompt_ = Entry(input, "Ask about this tab");
  auto* send = button(input, "Send", "ai-infer");
  g_signal_connect_swapped(prompt_, "activate", G_CALLBACK(gtk_button_clicked), send);

  auto* models = page("Models");
  auto* local = Box(models, GTK_ORIENTATION_HORIZONTAL);
  file_ = gtk_file_chooser_button_new("Choose a local GGUF model", GTK_FILE_CHOOSER_ACTION_OPEN);
  auto* filter = gtk_file_filter_new();
  gtk_file_filter_add_pattern(filter, "*.gguf");
  gtk_file_chooser_add_filter(GTK_FILE_CHOOSER(file_), filter);
  gtk_box_pack_start(GTK_BOX(local), file_, TRUE, TRUE, 0);
  button(local, "Load GGUF", "local");
  button(local, "Unload", "ai-unload");
  gtk_box_pack_start(GTK_BOX(models), gtk_separator_new(GTK_ORIENTATION_HORIZONTAL), FALSE, FALSE, 2);
  auto* server = Box(models, GTK_ORIENTATION_HORIZONTAL);
  servers_ = gtk_combo_box_text_new();
  gtk_box_pack_start(GTK_BOX(server), servers_, TRUE, TRUE, 0);
  g_signal_connect_swapped(servers_, "changed", G_CALLBACK(+[](InferenceDialog* self) { self->Select(); }), this);
  button(server, "Remove", "ai-endpoint-remove");
  auto* address = Box(models, GTK_ORIENTATION_HORIZONTAL);
  name_ = Entry(address, "Server name");
  url_ = Entry(address, "OpenAI-compatible base URL");
  auto* secret = Box(models, GTK_ORIENTATION_HORIZONTAL);
  key_ = Entry(secret, "API key (optional)");
  gtk_entry_set_visibility(GTK_ENTRY(key_), FALSE);
  gtk_entry_set_input_purpose(GTK_ENTRY(key_), GTK_INPUT_PURPOSE_PASSWORD);
  forget_ = gtk_check_button_new_with_label("Clear saved key");
  gtk_box_pack_start(GTK_BOX(secret), forget_, FALSE, FALSE, 0);
  auto* model = Box(models, GTK_ORIENTATION_HORIZONTAL);
  model_ = gtk_combo_box_text_new_with_entry();
  gtk_entry_set_placeholder_text(GTK_ENTRY(gtk_bin_get_child(GTK_BIN(model_))), "Model ID");
  gtk_box_pack_start(GTK_BOX(model), model_, TRUE, TRUE, 0);
  button(model, "List models", "ai-endpoint-models");
  auto* actions = Box(models, GTK_ORIENTATION_HORIZONTAL);
  button(actions, "Save server", "ai-endpoint-save");
  button(actions, "Test", "ai-endpoint-test");
  button(actions, "Use model", "ai-load");
  auto* hint = gtk_label_new("Save changes before testing. Chat sends the conversation and any included page text to the selected model.");
  gtk_label_set_line_wrap(GTK_LABEL(hint), TRUE);
  gtk_label_set_xalign(GTK_LABEL(hint), 0);
  gtk_box_pack_start(GTK_BOX(models), hint, FALSE, FALSE, 0);
  auto* footer = Box(content, GTK_ORIENTATION_HORIZONTAL);
  status_ = gtk_label_new("");
  gtk_label_set_xalign(GTK_LABEL(status_), 0);
  gtk_label_set_ellipsize(GTK_LABEL(status_), PANGO_ELLIPSIZE_END);
  gtk_box_pack_start(GTK_BOX(footer), status_, TRUE, TRUE, 0);
  cancel_ = button(footer, "Cancel request", "cancel");
  gtk_widget_set_sensitive(cancel_, FALSE);
}

void InferenceDialog::Show(GtkWindow* parent) {
  if (pending_.valid()) { app_.ShowToast("Waiting for the previous request to stop."); return; }
  auto result = app_.Engine().GetChatSession(std::nullopt, &session_, std::chrono::seconds(1));
  if (!result.ok || !result.tab) { app_.ShowToast("No active tab."); return; }
  lease_ = {result.tab->id, result.tab->generation};
  if (!dialog_) Build(parent);
  Set(prompt_, "");
  gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(context_), FALSE);
  Transcript();
  Update();
  auto status = app_.Inference().Run("ai-status", json::object());
  auto model = status.value("model", "");
  gtk_widget_show_all(dialog_);
  gtk_notebook_set_current_page(GTK_NOTEBOOK(panel_), model.empty() ? 1 : 0);
  gtk_label_set_text(GTK_LABEL(status_), model.empty() ? "Choose a local file or add a server." : model.c_str());
  gtk_window_present(GTK_WINDOW(dialog_));
}

void InferenceDialog::Select() {
  auto id = Selected(servers_);
  json item = json::object();
  for (const auto& entry : endpoints_) if (entry.at("id") == id) item = entry;
  Set(name_, item.value("name", ""));
  Set(url_, item.value("baseURL", ""));
  Set(key_, "");
  gtk_entry_set_placeholder_text(GTK_ENTRY(key_), item.value("hasApiKey", false) ? "Saved key (leave blank to keep)" : "API key (optional)");
  gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(forget_), FALSE);
  gtk_combo_box_text_remove_all(GTK_COMBO_BOX_TEXT(model_));
  Set(gtk_bin_get_child(GTK_BIN(model_)), item.value("model", ""));
}

void InferenceDialog::Update(const std::string& select) {
  auto list = app_.Inference().Run("ai-endpoints", json::object());
  if (!list.value("success",false)) return;
  endpoints_ = list["endpoints"];
  auto* combo = GTK_COMBO_BOX_TEXT(servers_);
  gtk_combo_box_text_remove_all(combo);
  gtk_combo_box_text_append(combo, "", "New server");
  for (const auto& item : endpoints_)
    gtk_combo_box_text_append(combo, item.value("id","").c_str(), item.value("name","").c_str());
  const auto id = select.empty() ? list.value("activeEndpointId","") : select;
  gtk_combo_box_set_active_id(GTK_COMBO_BOX(combo), id.c_str());
  Select();
}

void InferenceDialog::Transcript() {
  std::string text;
  for (const auto& message : session_->Messages()) {
    text += message.at("role") == "user" ? "You\n" : "Assistant\n";
    text += message.at("content").get<std::string>() + "\n\n";
  }
  auto* view = GTK_TEXT_VIEW(transcript_);
  auto* buffer = gtk_text_view_get_buffer(view);
  gtk_text_buffer_set_text(buffer, text.c_str(), -1);
  GtkTextIter end;
  gtk_text_buffer_get_end_iter(buffer, &end);
  gtk_text_view_scroll_to_iter(view, &end, 0, FALSE, 0, 0);
}

void InferenceDialog::Cancel() {
  if (cancelled_) {
    *cancelled_ = true;
    app_.Inference().Cancel(cancelled_);
  }
  Set(key_, "");
}

void InferenceDialog::Action(const std::string& method) {
  if (method == "cancel") { Cancel(); return; }
  if (pending_.valid()) return;
  json body = json::object();
  auto id = Selected(servers_);
  const auto model = Text(gtk_bin_get_child(GTK_BIN(model_)));
  method_ = method;
  if (method == "ai-infer") {
    turn_ = session_->Begin(Text(prompt_));
    if (!turn_) return;
    body = {{"messages",turn_->messages},{"tabId",lease_.id},{"generation",lease_.generation}};
    if (gtk_toggle_button_get_active(GTK_TOGGLE_BUTTON(context_))) body["context"] = "page_text";
    Set(prompt_, "");
    Transcript();
  } else if (method == "local") {
    auto* path = gtk_file_chooser_get_filename(GTK_FILE_CHOOSER(file_));
    if (!path) { gtk_label_set_text(GTK_LABEL(status_), "Choose a GGUF file first."); return; }
    body = {{"backend","native"},{"model",path}};
    g_free(path);
    method_ = "ai-load";
  } else if (method == "ai-endpoint-save") {
    body = {{"name",Text(name_)},{"baseURL",Text(url_)},{"model",model},
            {"clearApiKey",bool(gtk_toggle_button_get_active(GTK_TOGGLE_BUTTON(forget_)))}};
    if (!id.empty()) body["id"] = id;
    if (!Text(key_).empty()) body["apiKey"] = Text(key_);
    Set(key_, "");
  } else if (method != "ai-unload") {
    if (id.empty()) { gtk_label_set_text(GTK_LABEL(status_), "Save or select a server first."); return; }
    if (method == "ai-load") body = {{"backend","openai"},{"endpoint",id},{"model",model}};
    else body = {{"id",id},{"model",model}};
  }
  gtk_widget_set_sensitive(panel_, FALSE);
  gtk_widget_set_sensitive(cancel_, TRUE);
  gtk_label_set_text(GTK_LABEL(status_), "Working…");
  cancelled_ = std::make_shared<std::atomic<bool>>(false);
  pending_ = std::async(std::launch::async, [this, body = std::move(body)] {
    return app_.Inference().Run(method_, body, cancelled_);
  });
}

bool InferenceDialog::Poll(bool closing) {
  if (!pending_.valid()) return true;
  if (closing) Cancel();
  if (pending_.wait_for(std::chrono::milliseconds(0)) != std::future_status::ready) return false;
  auto result = pending_.get();
  cancelled_.reset();
  gtk_widget_set_sensitive(cancel_, FALSE);
  gtk_widget_set_sensitive(panel_, TRUE);
  const bool success = result.value("success", false);
  auto message = success ? result.value("model", "Done") : result["error"].value("message", "Request failed.");
  if (turn_) {
    std::optional<std::string> answer;
    if (success) answer = result.value("response", "");
    if (!session_->Complete(turn_->token, answer)) message = "The tab was closed.";
    turn_.reset();
    Transcript();
  } else if (success && method_ == "ai-endpoint-models") {
    gtk_combo_box_text_remove_all(GTK_COMBO_BOX_TEXT(model_));
    for (const auto& item : result["models"])
      gtk_combo_box_text_append_text(GTK_COMBO_BOX_TEXT(model_), item.at("id").get_ref<const std::string&>().c_str());
    gtk_combo_box_set_active(GTK_COMBO_BOX(model_), 0);
  } else if (success && method_ == "ai-endpoint-test") {
    message = result.at("health").at("state").get<std::string>();
  } else if (success) {
    Update(method_ == "ai-endpoint-save" ? result["endpoint"].value("id","") : "");
    if (method_ == "ai-load") gtk_notebook_set_current_page(GTK_NOTEBOOK(panel_), 0);
  }
  gtk_label_set_text(GTK_LABEL(status_), message.c_str());
  return true;
}
}
#endif
