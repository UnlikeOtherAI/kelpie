#include "gui_shell.h"

#include <algorithm>
#include "computer_approval.h"
#include "browser_chrome.h"
#include "saved_pages.h"
#include "gtk_browser_view.h"
#include "gtk_file_chooser.h"
#include "gtk_external_app_prompt.h"
#include "gtk_microphone_prompt.h"
#include "linux_app.h"
#include "launch_arguments.h"
#include "network_inspector.h"
#include "settings_view.h"
#include "toast_view.h"
#include "ui_theme.h"
#include "url_bar.h"
#include "window_geometry.h"
#include "release_updates.h"
#if KELPIE_LINUX_HAS_GTK
#include <gdk/gdkkeysyms.h>
#include <gtk/gtk.h>
#endif
namespace kelpie::linuxapp {
GUIShell::GUIShell(LinuxApp& app):app_(app) {}
int GUIShell::Run() {
#if KELPIE_LINUX_HAS_GTK
  gtk_init(nullptr,nullptr); ui::InstallTheme();
  auto* window=GTK_WINDOW(gtk_window_new(GTK_WINDOW_TOPLEVEL));
  gtk_window_set_title(window,"Kelpie"); gtk_window_set_default_size(window,app_.config().width,app_.config().height);
  GtkFileChooserPanel file_chooser(window);
  app_.SetFileChooser([&file_chooser](auto request, auto complete) {
    file_chooser.Open(request, std::move(complete));
  });
  GtkMicrophonePrompt microphone(window);
  app_.SetMicrophonePrompt([&microphone](auto origin, auto decide) {
    microphone.Show(origin, std::move(decide));
  });
  GtkExternalAppPrompt external_app(window);
  app_.SetExternalAppPrompt([&external_app](auto requester, auto url) {
    external_app.Show(requester, url);
  });
  WindowGeometry geometry(window,app_.config().profile_dir);
  StandaloneUpdates updates(app_,window);
  auto* header=gtk_box_new(GTK_ORIENTATION_VERTICAL,0);
  gtk_window_set_titlebar(window,header); // Client-side decoration keeps native resize handles.
  gtk_style_context_add_class(gtk_widget_get_style_context(GTK_WIDGET(window)),"kelpie-window");
  ui::ApplyWindowIcon(window);
  UrlBar url(app_); GtkBrowserView browser(app_); BrowserChrome chrome(app_,window,url);
  SavedPages bookmarks(app_, SavedPages::Kind::Bookmarks), history(app_, SavedPages::Kind::History);
  NetworkInspector network(app_); SettingsView settings(app_); ToastView toast;
  gtk_box_pack_start(GTK_BOX(header),chrome.title(),TRUE,TRUE,0);
  auto* content=gtk_box_new(GTK_ORIENTATION_VERTICAL,0); gtk_container_add(GTK_CONTAINER(window),content);
  gtk_box_pack_start(GTK_BOX(content),url.widget(),FALSE,FALSE,0);
  gtk_box_pack_start(GTK_BOX(content),chrome.favorites(),FALSE,FALSE,0);
  gtk_box_pack_start(GTK_BOX(content),chrome.separator(),FALSE,FALSE,0);
  auto* overlay=gtk_overlay_new(); gtk_container_add(GTK_CONTAINER(overlay),browser.widget());
  gtk_overlay_add_overlay(GTK_OVERLAY(overlay),toast.widget()); gtk_box_pack_start(GTK_BOX(content),overlay,TRUE,TRUE,0);
  auto dialog=[&](const char* name,GtkWidget* contents) {
    auto* value=gtk_dialog_new_with_buttons(name,window,GTK_DIALOG_DESTROY_WITH_PARENT,"Close",GTK_RESPONSE_CLOSE,nullptr);
    gtk_window_set_default_size(GTK_WINDOW(value),720,520);
    gtk_container_add(GTK_CONTAINER(gtk_dialog_get_content_area(GTK_DIALOG(value))),contents);
    g_signal_connect(value, "delete-event", G_CALLBACK(gtk_widget_hide_on_delete), nullptr);
    g_signal_connect_swapped(value,"response",G_CALLBACK(gtk_widget_hide),value); return value;
  };
  auto* bookmark_dialog=dialog("Bookmarks",bookmarks.widget()); auto* history_dialog=dialog("History",history.widget());
  auto* network_dialog=dialog("Network inspector",network.widget());
  gtk_window_set_default_size(GTK_WINDOW(network_dialog), 1000, 640);
  url.tool_action=[&](int action) {
    if(action==0) { bookmarks.Refresh(); gtk_widget_show_all(bookmark_dialog); }
    if(action==1) { network.Refresh(); gtk_widget_show_all(network_dialog); }
    if(action==2) { history.Refresh(); gtk_widget_show_all(history_dialog); }
    if(action==3)chrome.AccountMenu(url.widget());
    if(action==4) { settings.Show(window); }
  };
  ComputerApprovalView approvals(app_.ComputerApprovals(),window);
  struct Context { SavedPages& bookmarks; SavedPages& history; NetworkInspector& network; SettingsView& settings; LinuxApp& app; GtkWindow* window; UrlBar& url; GtkBrowserView& browser; BrowserChrome& chrome; ToastView& toast; StandaloneUpdates& updates; ComputerApprovalView& approvals; GtkFileChooserPanel& file_chooser; GtkMicrophonePrompt& microphone; unsigned tick=0; } context{bookmarks,history,network,settings,app_,window,url,browser,chrome,toast,updates,approvals,file_chooser,microphone};
  g_signal_connect(window,"delete-event",G_CALLBACK(+[](GtkWidget*,GdkEvent*,gpointer raw)->gboolean {
    static_cast<LinuxApp*>(raw)->RequestShutdown(); return TRUE; // Keep renderer and pump alive until drained.
  }),&app_);
  g_signal_connect(window,"key-press-event",G_CALLBACK(+[](GtkWidget*,GdkEventKey* e,gpointer raw)->gboolean {
    auto& c=*static_cast<Context*>(raw); const bool control=e->state&GDK_CONTROL_MASK; const bool shift=e->state&GDK_SHIFT_MASK;
    const auto key=gdk_keyval_to_lower(e->keyval);
    if (control && key == GDK_KEY_h) { c.url.tool_action(2); return TRUE; }
    if (control && shift && key == GDK_KEY_o) { c.url.tool_action(0); return TRUE; }
    if (control && (key == GDK_KEY_Page_Down || key == GDK_KEY_Page_Up)) {
      c.app.CycleTab(key == GDK_KEY_Page_Down ? 1 : -1);
      return TRUE;
    }
    if (e->state & GDK_MOD1_MASK) {
      if (key == GDK_KEY_Left) { c.app.GoBack(); return TRUE; }
      if (key == GDK_KEY_Right) { c.app.GoForward(); return TRUE; }
      if (key == GDK_KEY_Home) { c.app.Navigate(c.app.HomeUrl()); return TRUE; }
    }
    if (control && key == GDK_KEY_d) { c.app.AddBookmark(c.app.CurrentTitle(),c.app.CurrentUrl()); return TRUE; }
    if (key == GDK_KEY_Escape && c.app.IsLoading()) { c.app.StopLoading(); return TRUE; }
    if(control&&key==GDK_KEY_l) { c.url.Focus(); return TRUE; }
    if(control&&key==GDK_KEY_t) { c.chrome.NewTab(); return TRUE; }
    if(control&&shift&&key==GDK_KEY_n) { c.chrome.NewTab(true); return TRUE; }
    if(control&&key==GDK_KEY_w) { for(auto& t:c.app.Tabs())if(t.active)c.app.CloseTab(t.id); return TRUE; }
    if(control&&(key==GDK_KEY_Tab||key==GDK_KEY_ISO_Left_Tab)) { c.app.CycleTab(shift?-1:1); return TRUE; }
    if((control&&key==GDK_KEY_r)||key==GDK_KEY_F5) { c.app.Reload(); return TRUE; }
    if(key==GDK_KEY_F11) { c.app.SetFullscreen(!c.app.IsFullscreen()); return TRUE; }
    return FALSE;
  }),&context);
  g_signal_connect(window,"window-state-event",G_CALLBACK(+[](GtkWidget*,GdkEventWindowState* event,gpointer raw)->gboolean {
#if KELPIE_LINUX_HAS_CEF
    if (event->changed_mask & (GDK_WINDOW_STATE_ICONIFIED | GDK_WINDOW_STATE_WITHDRAWN))
      static_cast<LinuxApp*>(raw)->SetForeground(!(event->new_window_state & (GDK_WINDOW_STATE_ICONIFIED | GDK_WINDOW_STATE_WITHDRAWN)));
#endif
    static_cast<LinuxApp*>(raw)->ReportFullscreenState(event->new_window_state&GDK_WINDOW_STATE_FULLSCREEN); return FALSE;
  }),&app_);
  const auto timer=g_timeout_add(16,+[](gpointer raw)->gboolean {
    auto& c=*static_cast<Context*>(raw); c.app.PumpBrowser(); c.approvals.Poll();
    const bool idle = c.settings.Poll(!c.app.IsRunning());
    if(!c.app.IsRunning()) {
      if (!idle) return G_SOURCE_CONTINUE;
      c.file_chooser.Cancel();
      c.microphone.Cancel();
      if(c.app.FinishShutdown())gtk_main_quit();
      return G_SOURCE_CONTINUE;
    }
    c.updates.Tick();
    if(c.app.WantsFullscreen()!=c.app.IsFullscreen()) { if(c.app.WantsFullscreen())gtk_window_fullscreen(c.window); else gtk_window_unfullscreen(c.window); }
    auto [width,height]=c.app.TakeResizeRequest();
    if(width>0&&height>0) {
      int w,h;gtk_window_get_size(c.window,&w,&h);
      // A painted CEF frame may be missing or stale; native layout owns geometry.
      auto* view=c.browser.widget();
      const int view_width=gtk_widget_get_allocated_width(view);
      const int view_height=gtk_widget_get_allocated_height(view);
      gtk_window_resize(c.window,w+width-view_width,h+height-view_height);
    }
    const auto tabs = c.app.Tabs();
    const auto active = std::find_if(tabs.begin(), tabs.end(), [](const auto& tab) { return tab.active; });
    c.browser.Sync();
    c.chrome.Sync(tabs);
    c.url.SyncLoadProgress(active == tabs.end() ? nullptr : &*active);
    if (c.tick % 60 == 0) c.network.Refresh(false);
    if (c.tick % 15 == 0) { c.bookmarks.Refresh(false); c.history.Refresh(false); }
    if(++c.tick%15==0) { c.url.Sync(); const auto title=c.app.CurrentTitle(); gtk_window_set_title(c.window,(title.empty()?"Kelpie":title+" — Kelpie").c_str()); }
    auto message=c.app.ConsumeToast(); if(!message.empty())c.toast.Show(message);
    return G_SOURCE_CONTINUE;
  },&context);
  gtk_widget_show_all(GTK_WIDGET(window));
  chrome.Sync(app_.Tabs());
  auto* desktop = g_application_new("com.unlikeotherai.kelpie", G_APPLICATION_HANDLES_OPEN);
  if (app_.config().default_profile && g_application_register(desktop, nullptr, nullptr) &&
      !g_application_get_is_remote(desktop)) {
    g_signal_connect(desktop, "activate", G_CALLBACK(+[](GApplication*, gpointer raw) {
      gtk_window_present(GTK_WINDOW(raw));
    }), window);
    g_signal_connect(desktop, "open", G_CALLBACK(+[](GApplication*, GFile** files, gint count, const char*, gpointer raw) {
      auto& c = *static_cast<Context*>(raw);
      if (!c.app.IsRunning() || count != 1) return;
      auto* uri = g_file_get_uri(files[0]);
      if (uri && DesktopUri(uri)) {
        c.app.NewTab(false, uri);
        gtk_window_present(c.window);
      }
      g_free(uri);
    }), &context);
  }
  if (!app_.config().desktop_uri.empty() && app_.HasNativeBrowser())
    app_.NewTab(false, app_.config().desktop_uri);
  gtk_main();
  g_object_unref(desktop);
  microphone.Cancel();
  external_app.Cancel();
  app_.SetMicrophonePrompt({});
  app_.SetExternalAppPrompt({});
  app_.SetFileChooser({});
  g_source_remove(timer); geometry.Save(); gtk_widget_destroy(GTK_WIDGET(window)); return 0;
#else
  return 1;
#endif
}
}  // namespace kelpie::linuxapp
