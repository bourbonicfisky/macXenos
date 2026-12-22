/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2023 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include <algorithm>
#include <cmath>

#include "xenia/base/logging.h"
#include "xenia/base/platform.h"
#include "xenia/ui/imgui_host_notification.h"
#include "xenia/ui/imgui_notification.h"

namespace xe {
namespace ui {

ImGuiHostNotification::ImGuiHostNotification(ui::ImGuiDrawer* imgui_drawer,
                                             std::string& title,
                                             std::string& description,
                                             uint8_t user_index,
                                             uint8_t position_id)
    : ImGuiNotification(imgui_drawer, NotificationType::Host, title,
                        description, user_index, position_id) {
  SetCreationTime(Clock::QueryHostUptimeMillis() + notification_initial_delay);
  // Long texts (several lines of advice) stay up long enough to read: about
  // 35 ms a character over a 3 s base, 4.5 s to 12 s. A short toast keeps the
  // usual 4.5 s.
  const size_t characters = title.size() + description.size();
  SetTimeToClose(uint32_t(std::clamp<size_t>(3000 + 35 * characters,
                                             GetTimeToClose(), 12000)));
  imgui_drawer->AddNotification(this);
}

ImGuiHostNotification::~ImGuiHostNotification() {}

const ImVec2 ImGuiHostNotification::CalculateNotificationSize(ImVec2 text_size,
                                                              float scale) {
  const ImVec2 result = ImVec2(text_size.x * scale, text_size.y * scale);

  return result;
}

void HostNotificationWindow::OnDraw(ImGuiIO& io) {
  if (IsNotificationClosingTime() || IsMarkedForDeletion()) {
    delete this;
    return;
  }

  // Adding 200ms of delay in case of notification spam.
  if (Clock::QueryHostUptimeMillis() < GetCreationTime()) {
    return;
  }

  const std::string_view longest_notification_text_line =
      GetTitle().size() > GetDescription().size() ? GetTitle()
                                                  : GetDescription();

  const ImVec2 screen_size = io.DisplaySize;
  const float window_scale =
      std::fminf(screen_size.x / default_drawing_resolution.x,
                 screen_size.y / default_drawing_resolution.y) *
      NotificationSizeScale();
  ImFont* font = io.Fonts->Fonts[0];
  const float font_size = font->FontSize;
  const ImVec2 text_size = font->CalcTextSizeA(
      font_size * window_scale, FLT_MAX, -1.0f,
      longest_notification_text_line.data(),
      longest_notification_text_line.data() +
          longest_notification_text_line.size());

  ImVec2 notification_size = CalculateNotificationSize(text_size, window_scale);

  // A long description (a sentence of advice) is wrapped to at most 80% of
  // the screen width, and the toast is sized and placed from the wrapped
  // text as drawn (the font at font_size, scaled by window_scale). Without it
  // the one-line estimate above reaches the screen width, the position is
  // NaN and the toast is never drawn. Toasts that fit keep the sizing above.
  const float wrap_limit = screen_size.x * 0.8f;
  const std::string_view title = GetTitle();
  const std::string_view description = GetDescription();
  const ImVec2 title_drawn =
      font->CalcTextSizeA(font_size, FLT_MAX, 0.0f, title.data(),
                          title.data() + title.size());
  const ImVec2 description_drawn =
      font->CalcTextSizeA(font_size, FLT_MAX, 0.0f, description.data(),
                          description.data() + description.size());
  const bool wrap =
      notification_size.x >= wrap_limit ||
      std::fmaxf(title_drawn.x, description_drawn.x) * window_scale >
          wrap_limit;
  float wrap_width = 0.0f;  // window-local, 0 = no wrapping
  if (wrap && window_scale > 0.0f) {
    const ImVec2 description_wrapped = font->CalcTextSizeA(
        font_size, FLT_MAX, wrap_limit / window_scale, description.data(),
        description.data() + description.size());
    const ImGuiStyle& style = ImGui::GetStyle();
    const float width =
        std::fmaxf(title_drawn.x, description_wrapped.x) * window_scale;
    notification_size =
        ImVec2(width + style.WindowPadding.x * 2.0f,
               (title_drawn.y + description_wrapped.y) * window_scale +
                   style.ItemSpacing.y * 2.0f + style.WindowPadding.y * 2.0f);
    wrap_width = width;
  }

  const ImVec2 notification_position = CalculateNotificationScreenPosition(
      screen_size, notification_size, GetPositionId());

  if (!logged_layout_) {
    logged_layout_ = true;
    XELOGI(
        "Notification '{}': screen {}x{} scale {:.2f}, one-line estimate "
        "{:.0f}x{:.0f}, {}size {:.0f}x{:.0f}, position {:.0f},{:.0f}, shown "
        "{} ms",
        title, screen_size.x, screen_size.y, window_scale,
        CalculateNotificationSize(text_size, window_scale).x,
        CalculateNotificationSize(text_size, window_scale).y,
        wrap ? "wrapped " : "", notification_size.x, notification_size.y,
        notification_position.x, notification_position.y, GetTimeToClose());
    if (std::isnan(notification_position.x) ||
        std::isnan(notification_position.y)) {
      XELOGW("Notification '{}' does not fit the screen and is not shown",
             title);
    }
  }

  if (std::isnan(notification_position.x) ||
      std::isnan(notification_position.y)) {
    return;
  }

  ImGui::SetNextWindowPos(notification_position);

  const NotificationBackgroundAlpha opacity = NotificationBackgroundOpacity();
  ImVec4 bg_color = ImGui::GetStyleColorVec4(ImGuiCol_WindowBg);
  bg_color.w *= opacity.bg;
  ImVec4 border_color = ImGui::GetStyleColorVec4(ImGuiCol_Border);
  border_color.w *= opacity.border;
  ImVec4 sep_color = ImGui::GetStyleColorVec4(ImGuiCol_Separator);
  sep_color.w *= opacity.border;
  ImGui::PushStyleColor(ImGuiCol_WindowBg, bg_color);
  ImGui::PushStyleColor(ImGuiCol_Border, border_color);
  ImGui::PushStyleColor(ImGuiCol_Separator, sep_color);

  ImGui::Begin("Notification Window", NULL, NOTIFY_TOAST_FLAGS);
  {
    ImGui::SetWindowFontScale(window_scale);

    ImGui::Text("%s", GetTitle().data());
    ImGui::Separator();
    if (wrap_width > 0.0f) {
      ImGui::PushTextWrapPos(ImGui::GetCursorPosX() + wrap_width);
      ImGui::TextUnformatted(description.data(),
                             description.data() + description.size());
      ImGui::PopTextWrapPos();
    } else {
      ImGui::Text("%s", GetDescription().data());
    }
  }
  ImGui::End();
  ImGui::PopStyleColor(3);
}

}  // namespace ui
}  // namespace xe
