#include "network_inspector.h"

#include <commctrl.h>

#include "theme/theme.h"

// How the Network panel draws itself: the toolbar and status strips, the
// detail pane's header, its owner-drawn buttons and the striped request table.

namespace kelpie::windows {
namespace {

COLORREF ErrorColor() {
  if (ui::HighContrast()) return GetSysColor(COLOR_WINDOWTEXT);
  return ui::DarkMode() ? RGB(242, 139, 130) : RGB(217, 48, 37);
}

}  // namespace

void NetworkInspector::Paint(HDC dc) const {
  RECT client{};
  GetClientRect(hwnd_, &client);
  const auto colors = ui::Colors();
  const int toolbar = ToolbarHeight();
  ui::FillSolid(dc, {0, 0, client.right, toolbar}, colors.canvas);
  ui::FillSolid(dc, {0, toolbar, client.right, toolbar + 1}, colors.border);
  ui::PaintRounded(dc, filter_frame_, colors.surface,
                   GetFocus() == filter_ ? colors.focus : colors.border, ui::Dip(hwnd_, 6));
  const RECT glyph{filter_frame_.left, filter_frame_.top, filter_frame_.left + ui::Dip(hwnd_, 26),
                   filter_frame_.bottom};
  ui::DrawGlyph(dc, hwnd_, glyph, ui::icon::kFilter, colors.muted_text, 12);
  const int inset = ui::Dip(hwnd_, 10);
  ui::FillSolid(dc, {separator_x_, inset, separator_x_ + 1, toolbar - inset}, colors.border);

  if (DetailOpen()) {
    // The open request's name over its details, set off from the table by a rule.
    ui::FillSolid(dc, {detail_header_.left - 1, detail_header_.top, detail_header_.left,
                       client.bottom - StatusHeight() - 1}, colors.border);
    ui::FillSolid(dc, detail_header_, colors.canvas);
    ui::FillSolid(dc, {detail_header_.left, detail_header_.bottom, detail_header_.right,
                       detail_header_.bottom + 1}, colors.border);
    const RECT name{detail_header_.left + ui::Dip(hwnd_, 12), detail_header_.top,
                    detail_header_.right - ui::Dip(hwnd_, 40), detail_header_.bottom};
    ui::DrawLabel(dc, hwnd_, name, detail_name_.c_str(), colors.text, 12, FW_SEMIBOLD);
  }

  const int status_top = client.bottom - StatusHeight();
  ui::FillSolid(dc, {0, status_top - 1, client.right, status_top}, colors.border);
  ui::FillSolid(dc, {0, status_top, client.right, client.bottom}, colors.canvas);
  const RECT text{ui::Dip(hwnd_, 10), status_top, client.right - ui::Dip(hwnd_, 10), client.bottom};
  ui::DrawLabel(dc, hwnd_, text, Summary().c_str(), colors.muted_text, 12);
}

bool NetworkInspector::DrawButton(const DRAWITEMSTRUCT& item) const {
  const auto colors = ui::Colors();
  const bool hovered = item.hwndItem == hovered_;
  const bool pressed = (item.itemState & ODS_SELECTED) != 0;
  const bool focused = (item.itemState & ODS_FOCUS) != 0;
  ui::FillSolid(item.hDC, item.rcItem, colors.canvas);
  if (item.CtlID == kClearId || item.CtlID == kCloseDetailId) {
    if (hovered || pressed || focused) {
      ui::PaintRounded(item.hDC, item.rcItem, colors.surface_hover, focused ? colors.focus : colors.surface_hover,
                       ui::Dip(hwnd_, 6), focused ? 2 : 0);
    }
    const bool clear = item.CtlID == kClearId;
    ui::DrawGlyph(item.hDC, hwnd_, item.rcItem, clear ? ui::icon::kClear : ui::icon::kClose, colors.text,
                  clear ? 15 : 11);
    return true;
  }
  const auto index = static_cast<std::size_t>(item.CtlID - kFirstTypeId);
  if (index >= kRequestTypes.size()) return false;
  const bool selected = kRequestTypes[index].type == type_;
  if (selected || hovered || pressed || focused) {
    const COLORREF fill = selected ? ui::Blend(colors.accent, colors.canvas, 0.16) : colors.surface_hover;
    ui::PaintRounded(item.hDC, item.rcItem, fill, focused ? colors.focus : fill, ui::Dip(hwnd_, 12),
                     focused ? 2 : 0);
  }
  ui::DrawLabel(item.hDC, hwnd_, item.rcItem, kRequestTypes[index].label,
                selected ? colors.accent : colors.text, 12, FW_SEMIBOLD, DT_CENTER);
  return true;
}

LRESULT NetworkInspector::CustomDrawList(NMLVCUSTOMDRAW* draw) const {
  switch (draw->nmcd.dwDrawStage) {
    case CDDS_PREPAINT:
      return CDRF_NOTIFYITEMDRAW;
    case CDDS_ITEMPREPAINT:
      return CDRF_NOTIFYSUBITEMDRAW;
    case CDDS_ITEMPREPAINT | CDDS_SUBITEM: {
      const auto colors = ui::Colors();
      const auto row = static_cast<std::size_t>(draw->nmcd.dwItemSpec);
      // DevTools stripes alternate rows and prints failed requests in red.
      draw->clrTextBk = row % 2 == 1 && !ui::HighContrast() ? ui::Blend(colors.text, colors.surface, 0.035)
                                                             : colors.surface;
      const bool failed = row < visible_.size() && rows_[visible_[row]].failed;
      draw->clrText = failed ? ErrorColor() : (draw->iSubItem == 0 ? colors.text : colors.muted_text);
      return CDRF_NEWFONT;
    }
    default:
      return CDRF_DODEFAULT;
  }
}

}  // namespace kelpie::windows
