/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/ui/presenter.h"

#include "third_party/catch/include/catch.hpp"

namespace xe {
namespace app {
namespace {

class TestPresenter final : public ui::Presenter {
 public:
  TestPresenter() : ui::Presenter(nullptr) {}

  ui::Surface::TypeFlags GetSupportedSurfaceTypes() const override { return 0; }
  bool CaptureGuestOutput(ui::RawImage&) override { return false; }

  GuestOutputPaintFlow ComputePaintFlow(
      uint32_t frontbuffer_width, uint32_t frontbuffer_height,
      uint32_t aspect_x, uint32_t aspect_y, uint32_t host_width,
      uint32_t host_height, const GuestOutputPaintConfig& config) {
    SetSurfaceSizeForTesting(host_width, host_height);
    GuestOutputProperties props;
    props.frontbuffer_width = frontbuffer_width;
    props.frontbuffer_height = frontbuffer_height;
    props.display_aspect_ratio_x = aspect_x;
    props.display_aspect_ratio_y = aspect_y;
    props.is_8bpc = true;
    return GetGuestOutputPaintFlow(props, host_width, host_height, 16384, 16384,
                                   config);
  }

 protected:
  SurfacePaintConnectResult ConnectOrReconnectPaintingToSurfaceFromUIThread(
      ui::Surface&, uint32_t, uint32_t, bool, bool&) override {
    return SurfacePaintConnectResult::kFailure;
  }
  void DisconnectPaintingFromSurfaceFromUIThreadImpl() override {}
  bool RefreshGuestOutputImpl(
      uint32_t, uint32_t, uint32_t,
      std::function<bool(GuestOutputRefreshContext&)>, bool&) override {
    return false;
  }
  PaintResult PaintAndPresentImpl(bool) override {
    return PaintResult::kNotPresented;
  }
};

TEST_CASE("GuestOutputPaintConfig preserves aspect ratio by default",
          "[presenter][aspect_ratio]") {
  ui::Presenter::GuestOutputPaintConfig config;
  REQUIRE(config.GetLetterbox() == true);

  config.SetLetterbox(false);
  REQUIRE(config.GetLetterbox() == false);

  config.SetLetterbox(true);
  REQUIRE(config.GetLetterbox() == true);
}

TEST_CASE("Presenter letterboxes 16:9 guest on 16:10 MacBook display",
          "[presenter][aspect_ratio]") {
  TestPresenter presenter;
  ui::Presenter::GuestOutputPaintConfig config;
  config.SetEffect(ui::Presenter::GuestOutputPaintConfig::Effect::kBilinear);

  SECTION("Preserve aspect ratio adds top and bottom letterbox bars") {
    config.SetLetterbox(true);
    const auto flow =
        presenter.ComputePaintFlow(1280, 720, 16, 9, 3456, 2234, config);
    REQUIRE(flow.effect_count == 1);
    REQUIRE(flow.effect_output_sizes[0].first == 3456);
    REQUIRE(flow.effect_output_sizes[0].second == 1944);
    REQUIRE(flow.output_x == 0);
    REQUIRE(flow.output_y == 145);
    REQUIRE(flow.letterbox_clear_rectangle_count == 2);
  }

  SECTION("Fill screen stretches to the full host surface without bars") {
    config.SetLetterbox(false);
    const auto flow =
        presenter.ComputePaintFlow(1280, 720, 16, 9, 3456, 2234, config);
    REQUIRE(flow.effect_count == 1);
    REQUIRE(flow.effect_output_sizes[0].first == 3456);
    REQUIRE(flow.effect_output_sizes[0].second == 2234);
    REQUIRE(flow.output_x == 0);
    REQUIRE(flow.output_y == 0);
    REQUIRE(flow.letterbox_clear_rectangle_count == 0);
  }
}

TEST_CASE("Presenter pillarboxes 16:9 guest on 21:9 ultrawide display",
          "[presenter][aspect_ratio]") {
  TestPresenter presenter;
  ui::Presenter::GuestOutputPaintConfig config;
  config.SetEffect(ui::Presenter::GuestOutputPaintConfig::Effect::kBilinear);

  SECTION("Preserve aspect ratio adds left and right pillarbox bars") {
    config.SetLetterbox(true);
    const auto flow =
        presenter.ComputePaintFlow(1280, 720, 16, 9, 3440, 1440, config);
    REQUIRE(flow.effect_count == 1);
    REQUIRE(flow.effect_output_sizes[0].first == 2560);
    REQUIRE(flow.effect_output_sizes[0].second == 1440);
    REQUIRE(flow.output_x == 440);
    REQUIRE(flow.output_y == 0);
    REQUIRE(flow.letterbox_clear_rectangle_count == 2);
  }

  SECTION("Fill screen stretches across the ultrawide display") {
    config.SetLetterbox(false);
    const auto flow =
        presenter.ComputePaintFlow(1280, 720, 16, 9, 3440, 1440, config);
    REQUIRE(flow.effect_count == 1);
    REQUIRE(flow.effect_output_sizes[0].first == 3440);
    REQUIRE(flow.effect_output_sizes[0].second == 1440);
    REQUIRE(flow.output_x == 0);
    REQUIRE(flow.output_y == 0);
    REQUIRE(flow.letterbox_clear_rectangle_count == 0);
  }
}

TEST_CASE("Presenter respects 4:3 guest aspect ratio on 16:9 display",
          "[presenter][aspect_ratio]") {
  TestPresenter presenter;
  ui::Presenter::GuestOutputPaintConfig config;
  config.SetEffect(ui::Presenter::GuestOutputPaintConfig::Effect::kBilinear);

  SECTION("Preserve aspect ratio pillarboxes 4:3 content") {
    config.SetLetterbox(true);
    const auto flow =
        presenter.ComputePaintFlow(640, 480, 4, 3, 1920, 1080, config);
    REQUIRE(flow.effect_count == 1);
    REQUIRE(flow.effect_output_sizes[0].first == 1440);
    REQUIRE(flow.effect_output_sizes[0].second == 1080);
    REQUIRE(flow.output_x == 240);
    REQUIRE(flow.output_y == 0);
    REQUIRE(flow.letterbox_clear_rectangle_count == 2);
  }

  SECTION("Fill screen stretches 4:3 content to 16:9") {
    config.SetLetterbox(false);
    const auto flow =
        presenter.ComputePaintFlow(640, 480, 4, 3, 1920, 1080, config);
    REQUIRE(flow.effect_count == 1);
    REQUIRE(flow.effect_output_sizes[0].first == 1920);
    REQUIRE(flow.effect_output_sizes[0].second == 1080);
    REQUIRE(flow.output_x == 0);
    REQUIRE(flow.output_y == 0);
    REQUIRE(flow.letterbox_clear_rectangle_count == 0);
  }
}

}  // namespace
}  // namespace app
}  // namespace xe
