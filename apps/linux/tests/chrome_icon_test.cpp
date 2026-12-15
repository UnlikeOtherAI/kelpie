#include "ui_theme.h"
#include <initializer_list>

int main(int argc, char** argv) {
  if (!gtk_init_check(&argc, &argv)) return 77;
  auto* window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
  auto* button = gtk_button_new();
  gtk_container_add(GTK_CONTAINER(window), button);
  gtk_button_set_image(GTK_BUTTON(button), kelpie::linuxapp::ui::CreateChromeIcon("view-refresh-symbolic"));
  gtk_widget_show_all(window);

  // Exercise both changes on a mapped control. The icon must never add a
  // child GdkWindow that can intercept the button's pointer input.
  for (const auto* name : {"window-close-symbolic", "view-refresh-symbolic"}) {
    auto* icon = kelpie::linuxapp::ui::CreateChromeIcon(name);
    gtk_button_set_image(GTK_BUTTON(button), icon);
    gtk_widget_show_all(window);
    if (!gtk_widget_get_mapped(icon) || gtk_widget_get_window(icon) != gtk_widget_get_window(button))
      return 1;
  }
  gtk_widget_destroy(window);
  return 0;
}
