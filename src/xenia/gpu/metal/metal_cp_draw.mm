/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/gpu/metal/metal_cp_internal.h"
#include "xenia/ui/metal/metal4_hazards.h"

namespace xe {
namespace gpu {
namespace metal {

namespace {
// metal_unwritten_interpolators: on / off, or auto = the title's hint.
// Anything else reads as auto.
inline bool UnwrittenInterpolatorFillEnabled() {
  const std::string& mode = cvars::metal_unwritten_interpolators;
  bool enabled = mode == "on" ? true
                 : mode == "off"
                     ? false
                     : cvars::metal_unwritten_interpolators_title;
  static int s_logged = -1;
  if (s_logged != int(enabled)) {
    s_logged = int(enabled);
    XELOGI("Metal unwritten interpolators: mode={} title={} -> fill {}", mode,
           cvars::metal_unwritten_interpolators_title, enabled ? "0.5" : "0");
  }
  return enabled;
}

inline bool RouteServiceOk(ResolvedFetchService service) {
  return service == ResolvedFetchService::kRamContent ||
         service == ResolvedFetchService::kNotResolveBacked;
}
inline uint32_t fetch_width_serve(const xenos::xe_gpu_texture_fetch_t& f) {
  switch (f.dimension) {
    case xenos::DataDimension::k1D:
      return f.size_1d.width >= xenos::kTexture2DCubeMaxWidthHeight
                 ? xenos::kTexture2DCubeMaxWidthHeight
                 : (f.size_1d.width + 1);
    case xenos::DataDimension::k3D:
      return f.size_3d.width + 1;
    default:
      return f.size_2d.width + 1;
  }
}
inline uint32_t fetch_height_serve(const xenos::xe_gpu_texture_fetch_t& f) {
  switch (f.dimension) {
    case xenos::DataDimension::k1D:
      if (f.size_1d.width >= xenos::kTexture2DCubeMaxWidthHeight) {
        uint32_t total = f.size_1d.width + 1;
        uint32_t rows = (total + xenos::kTexture2DCubeMaxWidthHeight - 1) /
                        xenos::kTexture2DCubeMaxWidthHeight;
        return std::min(rows, xenos::kTexture1DWideMaxRows);
      }
      return 1;
    case xenos::DataDimension::k3D:
      return f.size_3d.height + 1;
    default:
      return f.size_2d.height + 1;
  }
}
inline uint32_t fetch_pitch_serve(const xenos::xe_gpu_texture_fetch_t& f) {
  if (f.dimension == xenos::DataDimension::k1D &&
      f.size_1d.width >= xenos::kTexture2DCubeMaxWidthHeight) {
    return xenos::kTexture2DCubeMaxWidthHeight;
  }
  uint32_t w = fetch_width_serve(f);
  return f.pitch ? (uint32_t(f.pitch) << 5) : ((w + 31u) & ~31u);
}

// XE_METAL_TESSELLATION (port-xenios-tessellation task 4.6). Strict parse per
// the depth-semantics flag conventions: unset/empty/"0" off, "1" on, anything
// else warns once and takes the default. Default ON since the host
// tessellation route's promotion (2026-09-20); exact "0" is the rollback and
// makes every tessellation path unreachable (bit-identical to the pre-route
// OFF arm).
inline bool MetalTessellationGateOn() {
  static const bool s_gate_on = [] {
    const char* value = std::getenv("XE_METAL_TESSELLATION");
    MetalTessellationGate gate = ParseMetalTessellationGate(value);
    if (gate == MetalTessellationGate::kMalformed) {
      XELOGW(
          "XE_METAL_TESSELLATION='{}' is malformed; using the default (on) "
          "(use 0 or 1)",
          value);
    }
    return MetalTessellationGateEngaged(gate);
  }();
  return s_gate_on;
}

// extend-metal-rasterizing-memexport-producers task 2.1 (design D4):
// XE_METAL_MEMEXPORT_RASTER, default OFF, warn-once malformed. OFF is today
// exactly -- rasterizing producers still rasterize, their exports stay
// unrouted, and the unconditional gap report keeps counting them.
inline bool MetalMemexportRasterGateOn() {
  static const int s_env = [] {
    const char* value = std::getenv("XE_METAL_MEMEXPORT_RASTER");
    if (!value || !value[0]) {
      return -1;
    }
    MetalMemexportRasterGate gate = ParseMetalMemexportRasterGate(value);
    if (gate == MetalMemexportRasterGate::kMalformed) {
      XELOGW(
          "XE_METAL_MEMEXPORT_RASTER='{}' is malformed; failing closed to off "
          "(use 0 or 1)",
          value);
    }
    return MetalMemexportRasterGateEngaged(gate) ? 1 : 0;
  }();
  bool on;
  if (s_env >= 0) {
    on = s_env == 1;
  } else {
    // Unset: the option. on / off, or auto = the title's hint (per-title
    // files set it for the titles that need the route). Anything else reads
    // as auto. Evaluated dynamically so live Settings changes take effect.
    const std::string& mode = cvars::metal_memexport_raster_mode;
    on = mode == "on"    ? true
         : mode == "off" ? false
                         : cvars::metal_memexport_raster;
  }
  static int s_logged = -1;
  if (s_logged != int(on)) {
    s_logged = int(on);
    if (s_env >= 0) {
      XELOGI("Metal rasterizing memexport: env={} -> {}", s_env,
             on ? "on" : "off");
    } else {
      XELOGI("Metal rasterizing memexport: mode={} title={} -> {}",
             cvars::metal_memexport_raster_mode, cvars::metal_memexport_raster,
             on ? "on" : "off");
    }
  }
  return on;
}

// Pixel-stage memexport gate (default on): metal_memexport_pixel, with
// XE_METAL_MEMEXPORT_PIXEL=0/1 overriding; malformed values keep the option.
inline bool MetalMemexportPixelGateOn() {
  static const int s_env = [] {
    const char* value = std::getenv("XE_METAL_MEMEXPORT_PIXEL");
    if (!value || !value[0]) {
      return -1;
    }
    if ((value[0] == '0' || value[0] == '1') && !value[1]) {
      return value[0] - '0';
    }
    XELOGW(
        "XE_METAL_MEMEXPORT_PIXEL='{}' is malformed; keeping "
        "metal_memexport_pixel={} (use 0 or 1)",
        value, cvars::metal_memexport_pixel);
    return -1;
  }();
  const bool on = s_env >= 0 ? s_env == 1 : cvars::metal_memexport_pixel;
  static int s_logged = -1;
  if (s_logged != int(on)) {
    s_logged = int(on);
    XELOGI("Metal pixel-stage memexport: {}", on ? "on" : "off");
  }
  return on;
}

// Pixel-stage memexport from a draw that binds NO render target. Virtua Tennis
// 4 (53450857) builds every UI texture this way: it uploads the linear image to
// a staging buffer, then draws one quad per texture with color writes off and a
// pixel shader that memexports each texel to its tiled address. Skipping the
// draw left the destination holding whatever was there before (logo noise,
// empty or scrambled glyph pages). The draw runs in its own pass with a scratch
// depth attachment covering the scissor; only the exports matter. Concrete
// task-3.3 memexport destination-preparation target: forwards to the existing
// SharedMemory::RequestRange the direct call site used before.
class MetalMemexportPreparationTarget
    : public metal::MemexportPreparationTarget {
 public:
  explicit MetalMemexportPreparationTarget(SharedMemory* shared_memory)
      : shared_memory_(shared_memory) {}

  bool RequestDestinationRange(uint32_t base, uint32_t length) override {
    return shared_memory_ && shared_memory_->RequestRange(base, length);
  }

 private:
  SharedMemory* shared_memory_;
};

// Concrete task-3.3 memexport GPU-write publication target: forwards to the
// existing SharedMemory::RangeWrittenByGpu the direct call site used before.
class MetalMemexportPublicationTarget
    : public metal::MemexportPublicationTarget {
 public:
  explicit MetalMemexportPublicationTarget(SharedMemory* shared_memory)
      : shared_memory_(shared_memory) {}

  bool CanMarkRangeWrittenByGpu() const override {
    return shared_memory_ != nullptr;
  }

  void MarkRangeWrittenByGpu(uint32_t base, uint32_t length) override {
    // Clobber hunt (reopen 3.1): timeline of validity transitions on the
    // watched range, same env as the upload watch.
    const uint64_t s_watch = metal::GetMetalEnvFlags().upload_watch;
    if (s_watch && base < s_watch + SharedMemory::UploadWatchLength() &&
        base + length > s_watch) {
      XELOGW("MetalUploadWatch MARK-GPU-WRITTEN {:08X}+{:X}", base, length);
    }
    shared_memory_->RangeWrittenByGpu(base, length);
  }

 private:
  SharedMemory* shared_memory_;
};

inline bool MapPrimitiveType(xenos::PrimitiveType type, MTLPrimitiveType* out) {
  switch (type) {
    case xenos::PrimitiveType::kPointList:
      *out = MTLPrimitiveTypePoint;
      return true;
    case xenos::PrimitiveType::kLineList:
      *out = MTLPrimitiveTypeLine;
      return true;
    case xenos::PrimitiveType::kLineStrip:
      *out = MTLPrimitiveTypeLineStrip;
      return true;
    case xenos::PrimitiveType::kTriangleList:
      *out = MTLPrimitiveTypeTriangle;
      return true;
    case xenos::PrimitiveType::kTriangleStrip:
      *out = MTLPrimitiveTypeTriangleStrip;
      return true;
    case xenos::PrimitiveType::kRectangleList:
      // 3 guest vertices define a rectangle whose 4th corner (v3 = v0 + v2 - v1)
      // the guest GPU synthesizes. IssueDraw expands rect-lists through MSC
      // geometry emulation (the GS emits the true 4-corner rect) BEFORE reaching
      // MapPrimitiveType, so this is only hit as the fallback when the device
      // lacks mesh-shader support (or there's no pixel shader). Drawing 3 verts as
      // one triangle covers only half the screen with degenerate UVs, so skip
      // (render nothing) rather than draw garbage. See openspec
      // reduce-apple-gpu-frametime handoff.
      return false;
    case xenos::PrimitiveType::kTriangleFan:
      // No host triangle-fan primitive; IssueDraw expands it to a triangle list
      // with a generated index buffer. Report the target host primitive here.
      *out = MTLPrimitiveTypeTriangle;
      return true;
    default:
      // Quads and patches need primitive-processor conversion or geometry
      // emulation. Guest line loops are also intentionally not mapped here:
      // PP3-auto maps only the shared processor's host kLineStrip result.
      return false;
  }
}

// SwapIndicesInto (guest index byte-swap into the host arena) and IsPp1Routable
// (the routing predicate) are the shared production contracts, defined once in
// metal_primitive_processor.h so the device-free conformance test exercises the
// same code rather than a replica.

}  // namespace

namespace {
uint32_t GeometryPayloadGuardVertexSize(IRRuntimePrimitiveType primitive,
                                        uint32_t vertex_size,
                                        uint32_t max_input_primitives) {
  constexpr uint32_t kPayloadVertexBudget = 16384u - 32u - 256u;
  const uint32_t per_primitive =
      primitive == IRRuntimePrimitiveTypePoint         ? 1u
      : primitive == IRRuntimePrimitiveTypeLineWithAdj ? 4u
                                                       : 3u;
  if (!vertex_size || !max_input_primitives) {
    return vertex_size;
  }
  auto runtime_primitives = [&](uint32_t size) {
    uint32_t primitives =
        (((16384u - 32u) / size) / per_primitive) * per_primitive /
        per_primitive;
    primitives = std::min(primitives, 1024u * max_input_primitives);
    return std::min(primitives, 256u / per_primitive);
  };
  uint32_t size = vertex_size;
  while (size < 16384u - 32u &&
         runtime_primitives(size) * per_primitive * vertex_size >
             kPayloadVertexBudget) {
    ++size;
  }
  return size;
}

bool PointSpriteVsExpansionEnabled() {
  static const bool s_enabled = [] {
    if (const char* v = std::getenv("XE_METAL_POINT_VS")) {
      return v[0] == '1';
    }
    return cvars::metal_point_sprite_vs_expansion;
  }();
  return s_enabled;
}

}  // namespace

namespace {
// Captures the position and the vertex kill flag of one interpreted vertex.
class OverwritePositionSink : public ShaderInterpreter::ExportSink {
 public:
  void Export(ucode::ExportRegister export_register, const float* value,
              uint32_t value_mask) override {
    if (export_register == ucode::ExportRegister::kVSPosition) {
      for (uint32_t i = 0; i < 4; ++i) {
        if (value_mask & (1u << i)) {
          position[i] = value[i];
          position_mask |= 1u << i;
        }
      }
    } else if (export_register ==
                   ucode::ExportRegister::kVSPointSizeEdgeFlagKillVertex &&
               (value_mask & 0b0100)) {
      killed = (xe::memory::Reinterpret<uint32_t>(value[2]) &
                ~(UINT32_C(1) << 31)) != 0;
    }
  }
  float position[4] = {};
  uint32_t position_mask = 0;
  bool killed = false;
};
}  // namespace

uint32_t MetalCommandProcessor::ExtendOverHalfPixelEdges(uint32_t& slots,
                                                         float rect[4]) const {
  // Color only, and only where the samples of a pixel are at its center.
  if (!(slots & 0x1Eu) || (slots & 0x61u) ||
      register_file_->Get<reg::RB_SURFACE_INFO>().msaa_samples !=
          xenos::MsaaSamples::k1X) {
    return 0;
  }
  const uint32_t axes = uint32_t(rect[0] > 0.0f && rect[0] <= 0.5f) |
                        (uint32_t(rect[1] > 0.0f && rect[1] <= 0.5f) << 1);
  if (!axes) {
    return 0;
  }
  const bool scaled =
      draw_resolution_scale_x_ > 1 || draw_resolution_scale_y_ > 1;
  if (scaled) {
    if (!IsHalfPixelOffsetFillDraw()) {
      return 0;
    }
    // The edge isn't written by the draw.
    slots &= ~(1u << 7u);
  }
  for (uint32_t axis = 0; axis < 2; ++axis) {
    if ((axes >> axis) & 1u) {
      rect[axis] = 0.0f;
    }
  }
  return scaled ? axes : 0;
}

bool MetalCommandProcessor::IsHalfPixelOffsetFillDraw() const {
  return cvars::half_pixel_offset &&
         cvars::resolve_resolution_scale_fill_half_pixel_offset &&
         register_file_->Get<reg::PA_SU_VTX_CNTL>().pix_center ==
             xenos::PixelCenter::kD3DZero &&
         !register_file_->Get<reg::PA_CL_CLIP_CNTL>().clip_disable;
}

bool MetalCommandProcessor::IsDepthBytesDraw(xenos::PrimitiveType prim_type,
                                             uint32_t normalized_color_mask,
                                             reg::RB_DEPTHCONTROL depth) const {
  if (prim_type != xenos::PrimitiveType::kRectangleList ||
      !normalized_color_mask || normalized_color_mask >= 0xFu ||
      depth.z_enable || depth.stencil_enable ||
      (draw_resolution_scale_x_ <= 1 && draw_resolution_scale_y_ <= 1)) {
    return false;
  }
  const auto color = register_file_->Get<reg::RB_COLOR_INFO>(
      reg::RB_COLOR_INFO::rt_register_indices[0]);
  return color.color_format == xenos::ColorRenderTargetFormat::k_8_8_8_8 &&
         color.color_base ==
             register_file_->Get<reg::RB_DEPTH_INFO>().depth_base &&
         IsHalfPixelOffsetFillDraw();
}

uint32_t MetalCommandProcessor::ComputeDrawOverwrite(
    xenos::PrimitiveType prim_type, const Shader* vertex_shader,
    const Shader* pixel_shader, uint32_t normalized_color_mask,
    reg::RB_DEPTHCONTROL depth, float rect_out[4]) {
  // Expanded overwrite detection: also handles fullscreen 3-vtx kTriangleList,
  // 4-vtx kTriangleStrip / kQuadList, 6-vtx kTriangleList, non-zero
  // window_offset, and non-culled polygonal winding (kRectangleList is never
  // culled).
  if (!vertex_shader || !vertex_shader->is_ucode_analyzed()) {
    return 0;
  }
  const RegisterFile& regs = *register_file_;
  auto initiator = regs.Get<reg::VGT_DRAW_INITIATOR>();
  const uint32_t num_indices = initiator.num_indices;
  const bool supported_prim =
      (prim_type == xenos::PrimitiveType::kRectangleList && num_indices == 3) ||
      ((prim_type == xenos::PrimitiveType::kTriangleList &&
         (num_indices == 3 || num_indices == 6)) ||
        (prim_type == xenos::PrimitiveType::kTriangleStrip &&
         num_indices == 4) ||
        (prim_type == xenos::PrimitiveType::kTriangleFan &&
         num_indices == 4) ||
        (prim_type == xenos::PrimitiveType::kQuadList && num_indices == 4));
  if (!supported_prim) {
    return 0;
  }
  if (initiator.source_select != xenos::SourceSelect::kDMA &&
      initiator.source_select != xenos::SourceSelect::kAutoIndex) {
    return 0;  // draw-shape
  }
  if (xenos::IsMajorModeExplicit(initiator.major_mode, initiator.prim_type) &&
      regs.Get<reg::VGT_OUTPUT_PATH_CNTL>().path_select ==
          xenos::VGTOutputPath::kTessellationEnable) {
    return 0;  // tessellation
  }
  const xenos::EdramMode edram_mode = regs.Get<reg::RB_MODECONTROL>().edram_mode;
  if (edram_mode != xenos::EdramMode::kColorDepth &&
      edram_mode != xenos::EdramMode::kDepthOnly) {
    return 0;  // edram-mode
  }
  auto mode_cntl = regs.Get<reg::PA_SU_SC_MODE_CNTL>();
  auto window_offset = regs.Get<reg::PA_SC_WINDOW_OFFSET>();
  const bool primitive_polygonal =
      prim_type != xenos::PrimitiveType::kRectangleList;
  MetalCullFrontFaceState face_state =
      GetMetalCullFrontFaceState(mode_cntl, primitive_polygonal);
  if (mode_cntl.poly_mode != xenos::PolygonModeEnable::kDisabled ||
      face_state.culls_all()) {
    return 0;  // raster-state
  }
  // Depth-only draws may have one attached, with none of its effects.
  if (pixel_shader &&
      !draw_util::IsPixelShaderNeededWithRasterization(*pixel_shader, regs)) {
    pixel_shader = nullptr;
  }
  auto clip_cntl = regs.Get<reg::PA_CL_CLIP_CNTL>();
  auto color_control = regs.Get<reg::RB_COLORCONTROL>();
  if (clip_cntl.ucp_ena ||
      (pixel_shader &&
       (color_control.alpha_to_mask_enable || pixel_shader->kills_pixels()))) {
    return 0;  // pixel-discard
  }
  // GTA IV's alpha-tested clear rectangles test alpha != 0 with alpha 0: they
  // write nothing, so they are not overwrites. Its depth-only clears with the
  // same state left enabled run no pixel shader, so nothing is tested there.
  if (pixel_shader && color_control.alpha_test_enable &&
      color_control.alpha_func != xenos::CompareFunction::kAlways) {
    return 0;  // alpha-test
  }
  // Slots every covered sample of which the draw writes regardless of the old
  // content.
  uint32_t slots = 0;
  auto stencil_replaces = [](xenos::CompareFunction func, xenos::StencilOp op,
                             reg::RB_STENCILREFMASK mask) {
    return func == xenos::CompareFunction::kAlways &&
           op == xenos::StencilOp::kReplace && mask.stencilwritemask == 0xFF;
  };
  const auto stencil_mask_ff = regs.Get<reg::RB_STENCILREFMASK>();
  const auto stencil_mask_bf =
      regs.Get<reg::RB_STENCILREFMASK>(XE_GPU_REG_RB_STENCILREFMASK_BF);
  const bool stencil_replaces_all =
      depth.stencil_enable &&
      stencil_replaces(depth.stencilfunc, depth.stencilzpass, stencil_mask_ff) &&
      (!depth.backface_enable ||
       stencil_replaces(depth.stencilfunc_bf, depth.stencilzpass_bf,
                        stencil_mask_bf));
  const bool depth_writes_all =
      depth.z_enable && depth.z_write_enable &&
      depth.zfunc == xenos::CompareFunction::kAlways;
  if (depth_writes_all && stencil_replaces_all) {
    slots |= 1u;
  } else if (depth_writes_all && !depth.stencil_enable) {
    // Bit 5: depth-only fullscreen overwrite (stencil untouched).
    slots |= (1u << 5u);
  }
  if (stencil_replaces_all && stencil_mask_ff.stencilref == 0u &&
      (!depth.backface_enable || stencil_mask_bf.stencilref == 0u) &&
      (!depth.z_enable || depth.zfunc == xenos::CompareFunction::kAlways)) {
    // Bit 6: fullscreen stencil clear to 0 (clears tile_stencil_nonzero_).
    slots |= (1u << 6u);
  }
  const bool ds_always_passes =
      (!depth.z_enable || depth.zfunc == xenos::CompareFunction::kAlways) &&
      (!depth.stencil_enable ||
       (depth.stencilfunc == xenos::CompareFunction::kAlways &&
        (!depth.backface_enable ||
         depth.stencilfunc_bf == xenos::CompareFunction::kAlways)));
  auto factor_ignores_dest = [](xenos::BlendFactor f) {
    switch (f) {
      case xenos::BlendFactor::kZero:
      case xenos::BlendFactor::kOne:
      case xenos::BlendFactor::kSrcColor:
      case xenos::BlendFactor::kOneMinusSrcColor:
      case xenos::BlendFactor::kSrcAlpha:
      case xenos::BlendFactor::kOneMinusSrcAlpha:
      case xenos::BlendFactor::kConstantColor:
      case xenos::BlendFactor::kOneMinusConstantColor:
      case xenos::BlendFactor::kConstantAlpha:
      case xenos::BlendFactor::kOneMinusConstantAlpha:
        return true;
      default:
        return false;
    }
  };
  auto op_ignores_zero_dest = [](xenos::BlendOp op) {
    return op == xenos::BlendOp::kAdd || op == xenos::BlendOp::kSubtract ||
           op == xenos::BlendOp::kRevSubtract;
  };
  // A colour target is written at every covered sample only if neither the
  // depth test nor the stencil test can reject one. Frostbite 2 (Need for
  // Speed: The Run, Army of Two: The Devil's Cartel) draws stencil-masked
  // fullscreen quads: taken as exact-replace overwrites, their pass skipped
  // the load, and every rejected sample showed stale Apple tile memory
  // (32x32 blocks of other images). The depth/stencil slot above already
  // requires both tests to pass unconditionally.
  for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets &&
                      edram_mode == xenos::EdramMode::kColorDepth &&
                      ds_always_passes;
       ++i) {
    if (!pixel_shader || !pixel_shader->writes_color_target(i)) {
      continue;
    }
    const uint32_t rt_mask = (normalized_color_mask >> (i * 4)) & 0xFu;
    uint32_t required_mask = 0xFu;
    auto color_info = regs.Get<reg::RB_COLOR_INFO>(
        reg::RB_COLOR_INFO::rt_register_indices[i]);
    switch (color_info.color_format) {
      case xenos::ColorRenderTargetFormat::k_32_FLOAT:
        required_mask = 0x1u;
        break;
      case xenos::ColorRenderTargetFormat::k_16_16:
      case xenos::ColorRenderTargetFormat::k_16_16_FLOAT:
      case xenos::ColorRenderTargetFormat::k_32_32_FLOAT:
        required_mask = 0x3u;
        break;
      default:
        required_mask = 0xFu;
        break;
    }
    if ((rt_mask & required_mask) != required_mask) {
      continue;
    }
    auto blend = regs.Get<reg::RB_BLENDCONTROL>(
        reg::RB_BLENDCONTROL::rt_register_indices[i]);
    const bool exact_replace =
        blend.color_srcblend == xenos::BlendFactor::kOne &&
        blend.color_destblend == xenos::BlendFactor::kZero &&
        blend.color_comb_fcn == xenos::BlendOp::kAdd &&
        blend.alpha_srcblend == xenos::BlendFactor::kOne &&
        blend.alpha_destblend == xenos::BlendFactor::kZero &&
        blend.alpha_comb_fcn == xenos::BlendOp::kAdd;
    const bool dest_independent =
        blend.color_destblend == xenos::BlendFactor::kZero &&
        factor_ignores_dest(blend.color_srcblend) &&
        op_ignores_zero_dest(blend.color_comb_fcn) &&
        ((required_mask & 0x8u) == 0u ||
         (blend.alpha_destblend == xenos::BlendFactor::kZero &&
          factor_ignores_dest(blend.alpha_srcblend) &&
          op_ignores_zero_dest(blend.alpha_comb_fcn)));
    if (exact_replace || dest_independent) {
      slots |= 1u << (1 + i);
    }
  }
  if (!slots || !ShaderInterpreter::CanInterpretShader(*vertex_shader)) {
    return 0;  // no-full-write
  }
  // Bit 7: texture-free fullscreen overwrite (uniform clear draw). Every
  // sample in the covered span receives an identical clear value, so aliasing
  // the span at a higher MSAA count cannot merge distinct lower-MSAA samples.
  if (!pixel_shader ||
      static_cast<const DxbcShader*>(pixel_shader)
              ->GetUsedTextureMaskAfterTranslation() == 0u) {
    slots |= (1u << 7u);
  }
  // The window position as DrawExtentEstimator derives it: xy divided by w
  // unless pre-transformed, then the enabled viewport scale and offset.
  auto vte = regs.Get<reg::PA_CL_VTE_CNTL>();
  const bool viewport_enabled = vte.vport_x_scale_ena &&
                                vte.vport_x_offset_ena &&
                                vte.vport_y_scale_ena && vte.vport_y_offset_ena;
  // vtx_w0_fmt (set by Direct3D 9 for everything) describes the VTE's W
  // output, not the divide, which DrawExtentEstimator applies regardless.
  if (!clip_cntl.clip_disable &&
      (!viewport_enabled || vte.vtx_xy_fmt || vte.vtx_z_fmt)) {
    // Clipping in a space this check does not model.
    return 0;  // clip-space
  }
  const float x_scale =
      vte.vport_x_scale_ena ? regs.Get<float>(XE_GPU_REG_PA_CL_VPORT_XSCALE)
                            : 1.0f;
  const float x_offset =
      vte.vport_x_offset_ena ? regs.Get<float>(XE_GPU_REG_PA_CL_VPORT_XOFFSET)
                             : 0.0f;
  const float y_scale =
      vte.vport_y_scale_ena ? regs.Get<float>(XE_GPU_REG_PA_CL_VPORT_YSCALE)
                            : 1.0f;
  const float y_offset =
      vte.vport_y_offset_ena ? regs.Get<float>(XE_GPU_REG_PA_CL_VPORT_YOFFSET)
                             : 0.0f;
  const float center =
      regs.Get<reg::PA_SU_VTX_CNTL>().pix_center == xenos::PixelCenter::kD3DZero
          ? 0.5f
          : 0.0f;
  const float win_off_x = mode_cntl.vtx_window_offset_enable
                              ? float(window_offset.window_x_offset)
                              : 0.0f;
  const float win_off_y = mode_cntl.vtx_window_offset_enable
                              ? float(window_offset.window_y_offset)
                              : 0.0f;

  // Vertex indices as the primitive processor and DrawExtentEstimator read
  // them.
  uint32_t indices[6] = {};
  auto dma_size = regs.Get<reg::VGT_DMA_SIZE>();
  if (initiator.source_select == xenos::SourceSelect::kDMA) {
    if (dma_size.num_words < num_indices) {
      return 0;  // dma-short
    }
    xenos::Endian endian = dma_size.swap_mode;
    uint32_t base = regs[XE_GPU_REG_VGT_DMA_BASE];
    if (initiator.index_size == xenos::IndexFormat::kInt16) {
      if (endian == xenos::Endian::k8in32) {
        endian = xenos::Endian::k8in16;
      } else if (endian == xenos::Endian::k16in32) {
        endian = xenos::Endian::kNone;
      }
      uint32_t aligned_base =
          (base & ~uint32_t(sizeof(uint16_t) - 1)) & 0x1FFFFFFFu;
      if (uint64_t(aligned_base) + uint64_t(num_indices) * sizeof(uint16_t) >
          SharedMemory::kBufferSize) {
        return 0;  // dma-oob
      }
      auto source = memory_->TranslatePhysical<const uint16_t*>(aligned_base);
      for (uint32_t i = 0; i < num_indices; ++i) {
        indices[i] = xenos::GpuSwap(uint32_t(source[i]), endian) & 0xFFFFFF;
      }
    } else {
      uint32_t aligned_base =
          (base & ~uint32_t(sizeof(uint32_t) - 1)) & 0x1FFFFFFFu;
      if (uint64_t(aligned_base) + uint64_t(num_indices) * sizeof(uint32_t) >
          SharedMemory::kBufferSize) {
        return 0;  // dma-oob
      }
      auto source = memory_->TranslatePhysical<const uint32_t*>(aligned_base);
      for (uint32_t i = 0; i < num_indices; ++i) {
        indices[i] = xenos::GpuSwap(source[i], endian) & 0xFFFFFF;
      }
    }
    if (mode_cntl.multi_prim_ib_ena) {
      const uint32_t reset =
          regs.Get<reg::VGT_MULTI_PRIM_IB_RESET_INDX>().reset_indx;
      for (uint32_t i = 0; i < num_indices; ++i) {
        if (indices[i] == reset) {
          return 0;  // reset-index
        }
      }
    }
  } else {
    for (uint32_t i = 0; i < num_indices; ++i) {
      indices[i] = i;
    }
  }
  const uint32_t index_offset = regs.Get<reg::VGT_INDX_OFFSET>().indx_offset;
  const uint32_t min_index = regs.Get<reg::VGT_MIN_VTX_INDX>().min_indx;
  const uint32_t max_index = regs.Get<reg::VGT_MAX_VTX_INDX>().max_indx;

  if (!overwrite_interpreter_) {
    overwrite_interpreter_ =
        std::make_unique<ShaderInterpreter>(regs, *memory_);
  }
  ShaderInterpreter& interpreter = *overwrite_interpreter_;
  interpreter.SetShader(*vertex_shader);
  OverwritePositionSink sink;
  interpreter.SetExportSink(&sink);
  float x[6] = {}, y[6] = {};
  bool ok = true;
  for (uint32_t i = 0; i < num_indices && ok; ++i) {
    sink = OverwritePositionSink();
    interpreter.temp_registers()[0] = float(std::min(
        max_index, std::max(min_index, (indices[i] + index_offset) & 0xFFFFFF)));
    interpreter.Execute();
    const float* p = sink.position;
    const uint32_t needed_mask = vte.vtx_xy_fmt ? 0b0011u : 0b1011u;
    if (sink.killed || (sink.position_mask & needed_mask) != needed_mask ||
        (!vte.vtx_xy_fmt && !(p[3] > 0.0f)) || !std::isfinite(p[0]) ||
        !std::isfinite(p[1])) {
      ok = false;
      break;
    }
    if (!clip_cntl.clip_disable) {
      // The whole primitive must lie inside the depth clip range.
      const float z_min = clip_cntl.dx_clip_space_def ? 0.0f : -p[3];
      if (!(sink.position_mask & 0b0100) || !std::isfinite(p[2]) ||
          p[2] < z_min || p[2] > p[3]) {
        ok = false;
        break;
      }
    }
    const float inv_w = vte.vtx_xy_fmt ? 1.0f : 1.0f / p[3];
    x[i] = p[0] * inv_w * x_scale + x_offset + center + win_off_x;
    y[i] = p[1] * inv_w * y_scale + y_offset + center + win_off_y;
  }
  interpreter.SetExportSink(nullptr);
  if (!ok) {
    return 0;  // vertex
  }
  draw_util::Scissor scissor;
  draw_util::GetScissor(regs, scissor, true, false);
  float clip_x0 = float(scissor.offset[0]);
  float clip_y0 = float(scissor.offset[1]);
  float clip_x1 = float(scissor.offset[0] + scissor.extent[0]);
  float clip_y1 = float(scissor.offset[1] + scissor.extent[1]);
  if (viewport_enabled) {
    const float ax = std::abs(x_scale), ay = std::abs(y_scale);
    clip_x0 = std::max(clip_x0, x_offset - ax + center + win_off_x);
    clip_x1 = std::min(clip_x1, x_offset + ax + center + win_off_x);
    clip_y0 = std::max(clip_y0, y_offset - ay + center + win_off_y);
    clip_y1 = std::min(clip_y1, y_offset + ay + center + win_off_y);
  }
  if (!(clip_x0 < clip_x1) || !(clip_y0 < clip_y1)) {
    return 0;  // empty
  }
  // Helper: whether a polygonal triangle (a, b, c) survives culling in Metal
  // Y-down screen space (cross > 0 is clockwise on screen).
  auto tri_survives = [&](uint32_t a, uint32_t b, uint32_t c,
                          bool flip_winding) -> bool {
    double area2 = double(x[b] - x[a]) * double(y[c] - y[a]) -
                   double(y[b] - y[a]) * double(x[c] - x[a]);
    if (flip_winding) {
      area2 = -area2;
    }
    if (area2 == 0.0) {
      return false;
    }
    if (face_state.cull_mode == MetalCullMode::kNone) {
      return true;
    }
    const bool is_front = (area2 > 0.0) == face_state.front_face_clockwise;
    if (face_state.cull_mode == MetalCullMode::kFront) {
      return !is_front;
    }
    return is_front;
  };
  float x0 = 0.0f, x1 = 0.0f, y0 = 0.0f, y1 = 0.0f;
  if (prim_type == xenos::PrimitiveType::kRectangleList) {
    // Three corners of an axis-aligned rectangle: two distinct values on each
    // axis (the fourth corner is then that rectangle's).
    auto two_values = [](const float v[3], float& lo, float& hi) {
      lo = std::min(v[0], std::min(v[1], v[2]));
      hi = std::max(v[0], std::max(v[1], v[2]));
      for (uint32_t i = 0; i < 3; ++i) {
        if (v[i] != lo && v[i] != hi) {
          return false;
        }
      }
      return lo < hi;
    };
    if (!two_values(x, x0, x1) || !two_values(y, y0, y1)) {
      return 0;  // not-axis-aligned
    }
  } else if (prim_type == xenos::PrimitiveType::kTriangleList &&
             num_indices == 3) {
    // Single fullscreen triangle: prove that the closed triangle contains all
    // 4 corners of [clip_x0, clip_x1] x [clip_y0, clip_y1], so every sample in
    // the open rectangle lies strictly inside the triangle.
    if (!tri_survives(0, 1, 2, false)) {
      return 0;  // tri-culled
    }
    const double area2 = double(x[1] - x[0]) * double(y[2] - y[0]) -
                         double(y[1] - y[0]) * double(x[2] - x[0]);
    const double sign = area2 > 0.0 ? 1.0 : -1.0;
    const double cx[4] = {clip_x0, clip_x1, clip_x0, clip_x1};
    const double cy[4] = {clip_y0, clip_y0, clip_y1, clip_y1};
    for (uint32_t e = 0; e < 3; ++e) {
      const uint32_t ea = e;
      const uint32_t eb = (e + 1u) % 3u;
      const double ex = double(x[eb]) - double(x[ea]);
      const double ey = double(y[eb]) - double(y[ea]);
      for (uint32_t c = 0; c < 4; ++c) {
        const double cross =
            ex * (cy[c] - double(y[ea])) - ey * (cx[c] - double(x[ea]));
        if (cross * sign < 0.0) {
          return 0;  // tri-short
        }
      }
    }
    x0 = clip_x0;
    x1 = clip_x1;
    y0 = clip_y0;
    y1 = clip_y1;
  } else {
    // 2-triangle axis-aligned quad (4-vtx strip/quad, 6-vtx tri list): all
    // vertices must lie on the 4 corners of [x0, x1] x [y0, y1], both
    // triangles must survive culling, and each triangle must omit a diagonally
    // opposite corner (c0 ^ c1 == 3).
    x0 = x[0];
    x1 = x[0];
    y0 = y[0];
    y1 = y[0];
    for (uint32_t i = 1; i < num_indices; ++i) {
      x0 = std::min(x0, x[i]);
      x1 = std::max(x1, x[i]);
      y0 = std::min(y0, y[i]);
      y1 = std::max(y1, y[i]);
    }
    if (!(x0 < x1) || !(y0 < y1)) {
      return 0;  // not-axis-aligned
    }
    uint32_t corner[6] = {};
    for (uint32_t i = 0; i < num_indices; ++i) {
      if ((x[i] != x0 && x[i] != x1) || (y[i] != y0 && y[i] != y1)) {
        return 0;  // not-axis-aligned
      }
      corner[i] = (x[i] == x1 ? 1u : 0u) | (y[i] == y1 ? 2u : 0u);
    }
    uint32_t t0[3], t1[3];
    bool flip_t1 = false;
    if (prim_type == xenos::PrimitiveType::kTriangleStrip) {
      t0[0] = 0; t0[1] = 1; t0[2] = 2;
      t1[0] = 1; t1[1] = 2; t1[2] = 3;
      flip_t1 = true;
    } else if (prim_type == xenos::PrimitiveType::kQuadList ||
               prim_type == xenos::PrimitiveType::kTriangleFan) {
      t0[0] = 0; t0[1] = 1; t0[2] = 2;
      t1[0] = 0; t1[1] = 2; t1[2] = 3;
    } else {
      t0[0] = 0; t0[1] = 1; t0[2] = 2;
      t1[0] = 3; t1[1] = 4; t1[2] = 5;
    }
    if (!tri_survives(t0[0], t0[1], t0[2], false) ||
        !tri_survives(t1[0], t1[1], t1[2], flip_t1)) {
      return 0;  // quad-culled
    }
    const uint32_t m0 =
        (1u << corner[t0[0]]) | (1u << corner[t0[1]]) | (1u << corner[t0[2]]);
    const uint32_t m1 =
        (1u << corner[t1[0]]) | (1u << corner[t1[1]]) | (1u << corner[t1[2]]);
    // Each triangle uses 3 corners -> omits 1 corner; complementary halves
    // omit diagonally opposite corners (0^3 == 3 or 1^2 == 3).
    const uint32_t o0 = 0xFu ^ m0;
    const uint32_t o1 = 0xFu ^ m1;
    if (!o0 || (o0 & (o0 - 1u)) != 0u || !o1 || (o1 & (o1 - 1u)) != 0u) {
      return 0;  // quad-degenerate
    }
    const uint32_t c0 = uint32_t(__builtin_ctz(o0));
    const uint32_t c1 = uint32_t(__builtin_ctz(o1));
    if ((c0 ^ c1) != 3u) {
      return 0;  // quad-overlap
    }
  }
  x0 = std::max(x0, clip_x0);
  y0 = std::max(y0, clip_y0);
  x1 = std::min(x1, clip_x1);
  y1 = std::min(y1, clip_y1);
  if (!(x0 < x1) || !(y0 < y1)) {
    return 0;  // empty
  }
  rect_out[0] = x0;
  rect_out[1] = y0;
  rect_out[2] = x1;
  rect_out[3] = y1;
  return slots;
}

struct MetalCommandProcessor::DrawContext {
  explicit DrawContext(std::vector<draw_util::MemExportRange>& mr)
      : memexport_ranges(mr) {}
  // Draw inputs.
  xenos::PrimitiveType prim_type = xenos::PrimitiveType::kNone;
  uint32_t index_count = 0;
  IndexBufferInfo* index_buffer_info = nullptr;
  bool major_mode_explicit = false;
  MetalShader* vertex_shader = nullptr;
  MetalShader* pixel_shader = nullptr;

  // Phase 1: shader & primitive classification.
  bool use_tessellation_emulation = false;
  PrimitiveProcessor::ProcessingResult tess_pp{};
  PipelineGeometryShader geometry_type = PipelineGeometryShader::kNone;
  bool auto_quad_route = false;
  bool dma_quad_route = false;
  bool dma_line_loop_route = false;
  bool converted_class_route = false;
  bool point_strip_route = false;
  bool rect_strip_route = false;
  bool use_geometry_emulation = false;
  bool auto_line_loop_route = false;
  bool fixed_reset_strip_route = false;
  MTLPrimitiveType mtl_prim = MTLPrimitiveTypeTriangle;

  // Phase 2: target & memexport classification.
  uint32_t normalized_color_mask = 0;
  reg::RB_DEPTHCONTROL norm_depth{};
  bool depth_bound = false;
  uint32_t msaa_fold_scale_x = 1;
  uint32_t msaa_fold_scale_y = 1;
  bool msaa_fold_pin_depth = false;
  float msaa_fold_pin_ndc_z = 0.0f;
  bool color_bound = false;
  bool memexport_draw = false;
  std::vector<draw_util::MemExportRange>& memexport_ranges;
  bool pixel_export_only = false;
  bool memexport_raster_routed = false;
  bool zpd_count_only_draw = false;
  bool apply_host_depth_polygon_offset = false;
  draw_util::HostDepthPolygonOffset host_depth_polygon_offset{};
  std::array<reg::RB_COLOR_INFO, xenos::kMaxColorRenderTargets> color_infos{};

  struct MsaaFoldSurfaceRestore {
    RegisterFile* regs = nullptr;
    RenderTargetCache* render_target_cache = nullptr;
    uint32_t saved = 0;
    // A depth clear drawn into the colour view also rewrites these.
    uint32_t colour_alias_count = 0;
    std::array<std::pair<uint32_t, uint32_t>, 4> colour_alias_saved{};
    ~MsaaFoldSurfaceRestore() {
      if (regs) {
        regs->values[XE_GPU_REG_RB_SURFACE_INFO] = saved;
        for (uint32_t i = 0; i < colour_alias_count; ++i) {
          regs->values[colour_alias_saved[i].first] =
              colour_alias_saved[i].second;
        }
      }
      if (render_target_cache) {
        render_target_cache->SetDrawExtentYScale(1);
      }
    }
  } msaa_fold_restore;

  // Phase 3: vertex & index memory dependencies.
  bool ordered_against_memexport = false;

  // Phase 4: render targets & pipeline state.
  int32_t window_offset_tiles = 0;
  uint64_t color_pixel_formats[xenos::kMaxColorRenderTargets] = {};
  bool have_color = false;
  uint32_t ps_param_gen_pos = UINT32_MAX;
  uint32_t interpolator_mask = 0;
  MetalShader::MetalTranslation* ps_translation = nullptr;
  void* pipeline = nullptr;
  bool dummy_depth = false;
  uint64_t pipeline_depth_format = 0;
  uint32_t blend_controls[xenos::kMaxColorRenderTargets] = {};
  uint32_t pass_bound = 0;
  std::shared_ptr<void> deferred_pipeline;
  uint32_t gs_vertex_size = 0;
  uint32_t gs_max_input_primitives = 0;
  MetalPipelineRasterState pipeline_raster_state{};

  // Phase 5: texture routing.
  bool draw_snapshot_fit_checked = false;
  bool draw_any_needs_snapshot_fit = false;

  // Phase 6: primitive processor & render encoder.
  bool pp_routed = false;
  PrimitiveProcessor::ProcessingResult pp_result{};
  bool direct_index = false;
  xenos::Endian direct_index_endian = xenos::Endian::kNone;
  uint32_t direct_index_offset = 0;
  uint32_t draw_host_x0 = 0;
  uint32_t draw_host_y0 = 0;
  uint32_t draw_host_y1 = UINT32_MAX;
  bool draw_full_width = true;
  __unsafe_unretained id<MTLRenderCommandEncoder> encoder = nil;

  // Phase 7: constant marshalling (IssueDrawMarshalConstants memsets
  // system_constants before writing, so skip zeroing ~512 B here).
  bool is_color_depth_restore = false;
  MetalUploadAllocation system_alloc{};
  DxbcShaderTranslator::SystemConstants system_constants;
  MetalUploadAllocation float_vertex_alloc{};
  MetalUploadAllocation float_pixel_alloc{};
  MetalUploadAllocation bool_loop_alloc{};
  MetalUploadAllocation fetch_alloc{};

  // Phase 8: descriptors, argument buffer, tessellation & rect expansion.
  __unsafe_unretained id<MTLBuffer> view_heap = nil;
  __unsafe_unretained id<MTLBuffer> sampler_heap = nil;
  __unsafe_unretained id<MTLBuffer> system_view = nil;
  __unsafe_unretained id<MTLBuffer> null_buffer = nil;
  MetalUploadAllocation ab_alloc{};
  MetalUploadAllocation tess_host_records_alloc{};
  MetalUploadAllocation tess_host_indices_alloc{};
  MetalUploadAllocation tess_host_table_alloc{};
  uint32_t tess_host_index_count = 0;
  MetalUploadAllocation rect_index_table_alloc{};
  MetalUploadAllocation rect_host_indices_alloc{};
  MetalUploadAllocation rect_srv_table_alloc{};
  uint32_t rect_host_index_count = 0;
  bool memexport_uav_bound = false;
};

void MetalCommandProcessor::DrawTraceMilestone(const char* where) const {
  const int64_t s_draw_trace_ms = metal::GetMetalEnvFlags().draw_trace;
  if (s_draw_trace_ms >= 0 &&
      int64_t(trace_draw_index_) - 1 == s_draw_trace_ms) {
    XELOGW("MetalDrawTrace {} draw={}", where, s_draw_trace_ms);
  }
}

inline void MetalCommandProcessor::SyncDrawFetchRouteEpoch() {
  if (texture_cache_) {
    const uint64_t reg_epoch = texture_cache_->registry_epoch();
    if (fetch_route_epoch_ != reg_epoch) {
      fetch_route_valid_mask_ = 0;
      fetch_route_epoch_ = reg_epoch;
    }
  }
}

inline const MetalCommandProcessor::FetchRouteCacheEntry&
MetalCommandProcessor::GetDrawFetchRoute(uint32_t fc, bool is_signed) {
  const uint32_t cache_idx = (fc << 1u) | uint32_t(is_signed);
  if (XE_LIKELY(fetch_route_valid_mask_ & (uint64_t(1u) << cache_idx))) {
    return fetch_route_cache_[cache_idx];
  }
  return ComputeDrawFetchRouteSlow(fc, is_signed);
}

const MetalCommandProcessor::FetchRouteCacheEntry&
MetalCommandProcessor::ComputeDrawFetchRouteSlow(uint32_t fc, bool is_signed) {
  const auto& regs = *register_file_;
  const uint32_t cache_idx = (fc << 1u) | uint32_t(is_signed);
  const uint64_t cache_bit = uint64_t(1u) << cache_idx;
  FetchRouteCacheEntry& entry = fetch_route_cache_[cache_idx];
  const bool have_static =
      ((fetch_static_route_valid_mask_ & cache_bit) != 0);
  if (!have_static) {
    entry = FetchRouteCacheEntry{};
    auto fetch = regs.GetTextureFetch(fc);
    const bool servable = IsTextureFetchConstantServable(
        fetch.type, cvars::gpu_allow_invalid_fetch_constants);
    entry.servable = servable ? 1 : 0;
    const uint32_t fetch_width = fetch_width_serve(fetch);
    const uint32_t fetch_height = fetch_height_serve(fetch);
    const uint32_t fetch_pitch_texels = fetch.pitch
                                            ? (uint32_t(fetch.pitch) << 5)
                                            : ((fetch_width + 31u) & ~31u);
    bool corridor_required = false;
    const bool shared_eligible =
        SharedRouteEligible(fetch, is_signed, fetch_width, fetch_height,
                            fetch_pitch_texels, &corridor_required);
    entry.shared_eligible = shared_eligible ? 1 : 0;
    entry.corridor_required = corridor_required ? 1 : 0;
    const uint32_t fetch_base = uint32_t(fetch.base_address << 12);
    entry.fetch_base = fetch_base;
    {
      auto is_signed_sign = [](xenos::TextureSign s) {
        return s == xenos::TextureSign::kSigned;
      };
      const uint32_t signed_components =
          uint32_t(is_signed_sign(fetch.sign_x)) +
          uint32_t(is_signed_sign(fetch.sign_y)) +
          uint32_t(is_signed_sign(fetch.sign_z)) +
          uint32_t(is_signed_sign(fetch.sign_w));
      const uint32_t swz = uint32_t(fetch.swizzle & 0xFFFu);
      const bool has_const_swizzle =
          ((swz >> 0u) & 7u) >= 4u || ((swz >> 3u) & 7u) >= 4u ||
          ((swz >> 6u) & 7u) >= 4u || ((swz >> 9u) & 7u) >= 4u;
      entry.dead_sign =
          (is_signed ? (signed_components == 0u)
                     : (signed_components == 4u && !has_const_swizzle))
              ? 1
              : 0;
    }
    fetch_static_route_valid_mask_ |= cache_bit;
  }
  const uint32_t fetch_base = entry.fetch_base;
  ResolvedFetchService svc = ResolvedFetchService::kNotResolveBacked;
  if (texture_cache_ && fetch_base &&
      texture_cache_->MayHaveResolvedTarget(fetch_base)) {
    auto fetch = regs.GetTextureFetch(fc);
    svc = texture_cache_->ClassifyFetchService(fetch, is_signed);
  }
  entry.service = uint8_t(svc);
  entry.needs_snapshot_fit =
      (fetch_base && svc != ResolvedFetchService::kNotResolveBacked) ? 1 : 0;
  entry.route_service_ok = RouteServiceOk(svc) ? 1 : 0;
  const bool scaled =
      draw_resolution_scale_x_ > 1 || draw_resolution_scale_y_ > 1;
  entry.snapshot_at_scale =
      (scaled && texture_cache_ &&
       (svc == ResolvedFetchService::kBridgeSnapshot ||
        svc == ResolvedFetchService::kExactCoverSnapshot ||
        svc == ResolvedFetchService::kScaledCoverSnapshot))
          ? 1
          : 0;
  fetch_route_valid_mask_ |= cache_bit;
  return entry;
}

bool MetalCommandProcessor::IssueDrawPrepareShadersAndPrimitive(
    DrawContext& d) {
  auto& prim_type = d.prim_type;
  auto& index_buffer_info = d.index_buffer_info;
  auto*& vertex_shader = d.vertex_shader;
  auto*& pixel_shader = d.pixel_shader;
  // --- Gated tessellation route (port-xenios-tessellation task 4.1, design
  // D5b): selected BEFORE the geometry-emulation classification and
  // MapPrimitiveType, keyed on the exact predicate the shared
  // PrimitiveProcessor uses (primitive_processor.cc:326-330). With the gate
  // OFF, this whole block reduces to today's behavior exactly: tessellated
  // quad lists still (mis)route into geometry emulation, patch primitives
  // still exit as prim-unmappable, tessellated triangle lists still draw as
  // plain triangles. With the gate ON, the shared processor's
  // ProcessingResult is the sole shape/host-VS-type authority (never
  // re-derived locally), and every unsupported condition is a reason-coded
  // fail-closed skip — the packet always succeeds. ---
  // implement-metal-host-tessellation (promoted 2026-09-20): tessellated
  // draws take the host route - the D3D11 reference tessellator on the CPU
  // + the ordinary vertex pipeline under the domain_as_vertex translation.
  // The MSC object/mesh emulation route was deleted at promotion.
  bool use_tessellation_emulation = false;
  PrimitiveProcessor::ProcessingResult tess_pp{};
  {
    const RegisterFile& tess_regs = *register_file_;
    auto tess_draw_initiator = tess_regs.Get<reg::VGT_DRAW_INITIATOR>();
    bool tessellation_enabled =
        xenos::IsMajorModeExplicit(tess_draw_initiator.major_mode,
                                   prim_type) &&
        tess_regs.Get<reg::VGT_OUTPUT_PATH_CNTL>().path_select ==
            xenos::VGTOutputPath::kTessellationEnable;
    if (tessellation_enabled && MetalTessellationGateOn()) {
      // Tessellation + memexport is explicitly out of scope (proposal
      // non-goals / port notes gotcha 4): checked BEFORE engaging the route
      // so the draw takes a fail-closed skip — neither rendered nor exported.
      // memexport_eM_written() is an analysis product, and this route runs
      // ahead of the main path's AnalyzeUcode call — analyze here
      // (idempotent) so the first draw with a shader answers correctly.
      if (!vertex_shader->is_ucode_analyzed()) {
        StringBuffer tess_ucode_disasm;
        vertex_shader->AnalyzeUcode(tess_ucode_disasm);
      }
      if (vertex_shader->memexport_eM_written()) {
        RecordDrawSkip(MetalDrawSkipReason::kUnsupportedCapability,
                       "tess-memexport");
        return false;
      }
      if (!primitive_processor_) {
        RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                       "tess-no-primitive-processor");
        return false;
      }
      // The shared processor maps {TriangleList,QuadList} x
      // {discrete,continuous} to the CPIndexed domains and
      // TrianglePatch/QuadPatch to the PatchIndexed domains
      // (primitive_processor.cc:325-400); it FAILS for patch strips/fans,
      // unsupported mode/domain cells, and an adaptive draw without a 32-bit
      // DMA factor stream. Its RequestGuestIndexSharedMemoryRange override is
      // a no-op here, so Process performs no shared-memory upload — the
      // index/factor stream is materialized into the upload arena at encode.
      if (!primitive_processor_->Process(tess_pp)) {
        RecordDrawSkip(MetalDrawSkipReason::kTessellationUnsupportedShape,
                       "tess-process");
        return false;
      }
      if (!tess_pp.IsTessellated()) {
        // The register predicate matched but the processor did not emit a
        // domain host VS type — never expected (the predicates are
        // identical); fail closed rather than risk a double-Process below.
        RecordDrawSkip(MetalDrawSkipReason::kTessellationUnsupportedShape,
                       "tess-shape");
        return false;
      }
      // The four host primitive shapes the patch dispatch supports (XeniOS
      // :5431-5456). Tessellated triangle strips and fans arrive here as
      // triangle lists (shared processor, Canary 3eab2b8b3); every other
      // tessellated topology keeps host == guest.
      switch (tess_pp.host_primitive_type) {
        case xenos::PrimitiveType::kTriangleList:
        case xenos::PrimitiveType::kQuadList:
        case xenos::PrimitiveType::kTrianglePatch:
        case xenos::PrimitiveType::kQuadPatch:
          break;
        default:
          RecordDrawSkip(MetalDrawSkipReason::kTessellationUnsupportedShape,
                         "tess-shape");
          return false;
      }
      // Index stream shapes the arena staging serves: none (auto-indexed),
      // guest DMA, and -- for tessellated strips and fans converted to
      // triangle lists -- the host-converted per-frame pool or the built-in
      // auto fan table.
      if (tess_pp.index_buffer_type !=
              PrimitiveProcessor::ProcessedIndexBufferType::kNone &&
          tess_pp.index_buffer_type !=
              PrimitiveProcessor::ProcessedIndexBufferType::kGuestDMA &&
          tess_pp.index_buffer_type !=
              PrimitiveProcessor::ProcessedIndexBufferType::kHostConverted &&
          tess_pp.index_buffer_type !=
              PrimitiveProcessor::ProcessedIndexBufferType::
                  kHostBuiltinForAuto) {
        RecordDrawSkip(MetalDrawSkipReason::kTessellationUnsupportedShape,
                       "tess-shape");
        return false;
      }
      // ENDIAN DECISION (design D5, task 4.3): this route reuses the
      // CPU-swap upload-arena staging every other indexed draw uses
      // (SwapIndicesInto) and keeps publishing vertex_index_endian = kNone,
      // so the prebuilt tess VS's in-shader XeEndianSwap32 is the identity.
      // Chosen over XeniOS's raw-stream + true-endian shape because it is
      // the smallest divergence from this backend's one index mechanism —
      // mixing conventions corrupts factors silently (port notes gotcha 3).
      // The pure predicate rejects the 32-bit endians the staging helper
      // cannot reproduce; the L0 endian oracle pins the round trip.
      if (tess_pp.index_buffer_type ==
              PrimitiveProcessor::ProcessedIndexBufferType::kGuestDMA &&
          !IsMetalTessellationIndexStreamSupported(
              tess_pp.host_index_format, tess_pp.host_shader_index_endian)) {
        RecordDrawSkip(MetalDrawSkipReason::kTessellationUnsupportedShape,
                       "tess-endian");
        return false;
      }
      // A zero-count draw is a successful no-op; never hand the IR runtime's
      // threadgroup math a zero.
      if (!tess_pp.host_draw_vertex_count) {
        RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect,
                       "tess-degenerate");
        return false;
      }
      use_tessellation_emulation = true;
    }
  }

  // Rectangle and quad lists (fullscreen/composite surfaces) and point lists
  // (light-volume sprites — plain Metal points can't expand size/texcoords,
  // and their pipelines fail on the xespritetexcoord0 VS/PS mismatch) can't be
  // drawn directly; expand them via MSC geometry emulation, which needs a
  // mesh-shader-capable device and a pixel shader for the fragment stage.
  PipelineGeometryShader geometry_type = PipelineGeometryShader::kNone;
  // Auto-indexed quad lists on convert_auto_quads_ devices are triangle lists
  // from the shared built-in table instead (routed below).
  const bool auto_quad_route =
      convert_auto_quads_ && primitive_processor_ &&
      IsAutoQuadRoutable(*register_file_, prim_type);
  const bool dma_quad_route =
      convert_auto_quads_ && index_buffer_info &&
      index_buffer_info->guest_base &&
      IsDmaQuadRoutable(*register_file_, prim_type);
  const bool dma_line_loop_route =
      index_buffer_info && index_buffer_info->guest_base &&
      IsDmaLineLoopRoutable(*register_file_, prim_type);
  // Converted classes (2026-10-26): guest-DMA fans/loops (any reset), DMA
  // quads on converting devices, and reset-enabled strips with a custom or
  // 32-bit reset index all normalize through the shared PrimitiveProcessor's
  // host-converted index buffer; the inline expansions above are now only
  // the fallback when the route does not engage.
  const bool converted_class_route =
      primitive_processor_ && index_buffer_info &&
      index_buffer_info->guest_base &&
      IsConvertedClassRoutable(*register_file_, prim_type,
                               convert_auto_quads_);
  // Point sprites expanded in the vertex shader (two-triangle strips, 4 host
  // vertices per point) instead of the object+mesh geometry emulation.
  const bool point_strip_route =
      prim_type == xenos::PrimitiveType::kPointList &&
      PointSpriteVsExpansionEnabled();
  // Rectangle lists the same way (rect_vs_expansion_): 4 host vertices per
  // guest rectangle, the vertex shader running the guest program for its 3
  // vertices. Cleared below for draws that only export memory.
  const bool rect_vs_active =
      (rect_vs_expansion_ && !cvars::metal_rect_vs_title_off) ||
      (!is_apple_gpu_ && cvars::metal_rect_vs_discrete_title_on);
  // With draw resolution scaling, lines too: a host line is always one host
  // pixel thick, which leaves the rest of the guest pixels it covers untouched.
  // Lost Planet 2 draws the 256x1 table its fog is looked up in with lines, so
  // at 2x half of it was whatever the EDRAM held before, and the world was
  // fogged to white.
  const bool line_strip_route =
      (draw_resolution_scale_x_ > 1 || draw_resolution_scale_y_ > 1) &&
      !use_tessellation_emulation &&
      (prim_type == xenos::PrimitiveType::kLineList ||
       prim_type == xenos::PrimitiveType::kLineStrip);
  bool rect_strip_route =
      (prim_type == xenos::PrimitiveType::kRectangleList && rect_vs_active) ||
      line_strip_route;
  {
    const uint64_t vs_hash = vertex_shader->ucode_data_hash();
    const uint64_t ps_hash = pixel_shader ? pixel_shader->ucode_data_hash() : 0;
    DrawPairNote& last = draw_pair_ring_[(draw_pair_next_ - 1) % 8192];
    if (draw_pair_next_ && last.submission == submission_counter_ + 1 &&
        last.vs == vs_hash && last.ps == ps_hash) {
      ++last.count;
    } else {
      DrawPairNote& note = draw_pair_ring_[draw_pair_next_++ % 8192];
      note.submission = submission_counter_ + 1;
      note.vs = vs_hash;
      note.ps = ps_hash;
      note.count = 1;
      note.prim = uint32_t(prim_type);
      note.first_draw = draw_count_;
    }
  }
  if (prim_type == xenos::PrimitiveType::kRectangleList && !rect_strip_route) {
    geometry_type = PipelineGeometryShader::kRectangleList;
  } else if (prim_type == xenos::PrimitiveType::kPointList &&
             !point_strip_route) {
    geometry_type = PipelineGeometryShader::kPointList;
  } else if (prim_type == xenos::PrimitiveType::kQuadList &&
             !auto_quad_route && !dma_quad_route) {
    geometry_type = PipelineGeometryShader::kQuadList;
  }
  // A tessellated draw never classifies into geometry emulation (design D5b:
  // tessellated quad lists would otherwise misroute into the quad-list GS
  // path). With the gate off use_tessellation_emulation is always false and
  // this is exactly the pre-existing expression.
  DrawTraceMilestone("after-shaders");
  const int64_t s_draw_trace_shader = metal::GetMetalEnvFlags().draw_trace;
  if (s_draw_trace_shader >= 0 &&
      int64_t(trace_draw_index_) - 1 == s_draw_trace_shader) {
    XELOGW("MetalDrawTrace shaders draw={} vs={:016X} ps={:016X}",
           trace_draw_index_ - 1,
           vertex_shader ? vertex_shader->ucode_data_hash() : 0ull,
           pixel_shader ? pixel_shader->ucode_data_hash() : 0ull);
    XELOGW("MetalDrawTrace   window_offset={:08X} window_scissor_tl={:08X} "
           "br={:08X} screen_scissor_tl={:08X} br={:08X} surface_info={:08X} "
           "depth_info={:08X} vte={:08X} su_sc_mode={:08X}",
           (*register_file_)[XE_GPU_REG_PA_SC_WINDOW_OFFSET],
           (*register_file_)[XE_GPU_REG_PA_SC_WINDOW_SCISSOR_TL],
           (*register_file_)[XE_GPU_REG_PA_SC_WINDOW_SCISSOR_BR],
           (*register_file_)[XE_GPU_REG_PA_SC_SCREEN_SCISSOR_TL],
           (*register_file_)[XE_GPU_REG_PA_SC_SCREEN_SCISSOR_BR],
           (*register_file_)[XE_GPU_REG_RB_SURFACE_INFO],
           (*register_file_)[XE_GPU_REG_RB_DEPTH_INFO],
           (*register_file_)[XE_GPU_REG_PA_CL_VTE_CNTL],
           (*register_file_)[XE_GPU_REG_PA_SU_SC_MODE_CNTL]);
    XELOGW("MetalDrawTrace   depthcontrol={:08X} stencilrefmask={:08X} "
           "colorcontrol={:08X} modecontrol={:08X} color_mask={:08X} "
           "vport z scale={} offset={} clip_cntl={:08X}",
           (*register_file_)[XE_GPU_REG_RB_DEPTHCONTROL],
           (*register_file_)[XE_GPU_REG_RB_STENCILREFMASK],
           (*register_file_)[XE_GPU_REG_RB_COLORCONTROL],
           (*register_file_)[XE_GPU_REG_RB_MODECONTROL],
           (*register_file_)[XE_GPU_REG_RB_COLOR_MASK],
           register_file_->Get<float>(XE_GPU_REG_PA_CL_VPORT_ZSCALE),
           register_file_->Get<float>(XE_GPU_REG_PA_CL_VPORT_ZOFFSET),
           (*register_file_)[XE_GPU_REG_PA_CL_CLIP_CNTL]);
    XELOGW("MetalDrawTrace   sq_program_cntl={:08X} sq_context_misc={:08X} "
           "vs_writes_interp={:X} ps_interp_mask={:X}",
           (*register_file_)[XE_GPU_REG_SQ_PROGRAM_CNTL],
           (*register_file_)[XE_GPU_REG_SQ_CONTEXT_MISC],
           vertex_shader ? vertex_shader->writes_interpolators() : 0u,
           pixel_shader ? [&] {
             uint32_t pgp = UINT32_MAX;
             return pixel_shader->GetInterpolatorInputMask(
                 register_file_->Get<reg::SQ_PROGRAM_CNTL>(),
                 register_file_->Get<reg::SQ_CONTEXT_MISC>(), pgp);
           }() : 0u);
    for (uint32_t c : {0u, 23u, 132u, 254u, 255u}) {
      uint32_t r = XE_GPU_REG_SHADER_CONSTANT_256_X + c * 4;
      XELOGW("MetalDrawTrace   ps c{} = ({}, {}, {}, {})", c,
             register_file_->Get<float>(r), register_file_->Get<float>(r + 1),
             register_file_->Get<float>(r + 2),
             register_file_->Get<float>(r + 3));
    }
    // Every float constant the pixel shader actually reads (bounded).
    if (pixel_shader) {
      const auto& pmap = pixel_shader->constant_register_map();
      uint32_t printed = 0;
      for (uint32_t i = 0; i < xe::countof(pmap.float_bitmap) && printed < 48;
           ++i) {
        uint64_t bits = pmap.float_bitmap[i];
        while (bits && printed < 48) {
          uint32_t j = uint32_t(xe::tzcnt(bits));
          bits &= bits - 1;
          uint32_t c = i * 64 + j;
          uint32_t r = XE_GPU_REG_SHADER_CONSTANT_256_X + c * 4;
          XELOGW("MetalDrawTrace   ps uses c{} = ({}, {}, {}, {}) [{:08X} {:08X} {:08X} {:08X}]",
                 c, register_file_->Get<float>(r),
                 register_file_->Get<float>(r + 1),
                 register_file_->Get<float>(r + 2),
                 register_file_->Get<float>(r + 3), (*register_file_)[r],
                 (*register_file_)[r + 1], (*register_file_)[r + 2],
                 (*register_file_)[r + 3]);
          ++printed;
        }
      }
    }
    if (pixel_shader) {
      for (const auto& binding :
           pixel_shader->GetTextureBindingsAfterTranslation()) {
        auto f = register_file_->GetTextureFetch(binding.fetch_constant);
        XELOGW("MetalDrawTrace   ps fetch fc={} base={:08X} fmt={} {}x{} "
               "dim={} tiled={} endian={} swz={:03X} pitch={}",
               binding.fetch_constant, f.base_address << 12,
               uint32_t(f.format), f.size_2d.width + 1, f.size_2d.height + 1,
               uint32_t(f.dimension), uint32_t(f.tiled),
               uint32_t(f.endianness), f.swizzle & 0xFFF, f.pitch << 5);
        XELOGW("MetalDrawTrace     sampler clamp=({},{},{}) mag={} min={} "
               "mip={} aniso={} border={} mip_min={} mip_max={} lod_bias={} "
               "num_format={} sign_x={} exp_adjust={}",
               uint32_t(f.clamp_x), uint32_t(f.clamp_y), uint32_t(f.clamp_z),
               uint32_t(f.mag_filter), uint32_t(f.min_filter),
               uint32_t(f.mip_filter), uint32_t(f.aniso_filter),
               uint32_t(f.border_color), uint32_t(f.mip_min_level),
               uint32_t(f.mip_max_level), int32_t(f.lod_bias),
               uint32_t(f.num_format), uint32_t(f.sign_x),
               int32_t(f.exp_adjust));
      }
      // Pixel-shader vertex fetches (vfetch in a PS: per-pixel indexed
      // buffer reads through the fetch constants, RotTR's dynamic-weight
      // skinning pass).
      for (const auto& vb : pixel_shader->vertex_bindings()) {
        xenos::xe_gpu_vertex_fetch_t vf =
            register_file_->GetVertexFetch(vb.fetch_constant);
        XELOGW("MetalDrawTrace   ps vfetch fc={} addr={:08X} size_dw={} "
               "endian={} stride_dw={} type={}",
               vb.fetch_constant, vf.address << 2, vf.size,
               uint32_t(vf.endian), vb.stride_words, uint32_t(vf.type));
      }
    }
  }
  bool use_geometry_emulation =
      !use_tessellation_emulation &&
      geometry_type != PipelineGeometryShader::kNone &&
      mesh_shader_supported_ && pixel_shader != nullptr;

  RegisterFile& regs = *register_file_;
  // PP3-auto line loops are intentionally absent from the guest primitive
  // mapping: they must first normalize through the shared PrimitiveProcessor
  // to the already-mapped host kLineStrip topology.
  bool auto_line_loop_route = IsAutoLineLoopRoutable(regs, prim_type);
  // PP4: enabled 16-bit DMA strips whose reset value already equals Metal's
  // fixed 0xFFFF sentinel need normalization fields only, never conversion.
  bool fixed_reset_strip_route = IsFixedResetStripRoutable(regs, prim_type);
  // A skipped draw is not an error (the base loop treats false as failure); we
  // return true and just render nothing so the game keeps advancing.
  MTLPrimitiveType mtl_prim = MTLPrimitiveTypeTriangle;
  // Tessellated draws bypass the host primitive mapping: patch primitives
  // have no MTLPrimitiveType — the IR runtime's patch dispatch owns the
  // topology (task 4.4).
  if (!use_tessellation_emulation && !use_geometry_emulation &&
      !auto_line_loop_route && !auto_quad_route && !dma_quad_route &&
      !dma_line_loop_route && !converted_class_route && !rect_strip_route &&
      !MapPrimitiveType(prim_type, &mtl_prim)) {
    ++prim_census_[uint32_t(prim_type) & 31][6];
    RecordDrawSkip(MetalDrawSkipReason::kUnsupportedCapability,
                   "prim-unmappable");
    return false;
  }
  ++prim_census_[uint32_t(prim_type) & 31]
                [use_tessellation_emulation ? 5
                 : use_geometry_emulation   ? 4
                 : auto_line_loop_route || dma_line_loop_route ||
                           (converted_class_route &&
                            prim_type == xenos::PrimitiveType::kLineLoop)
                                            ? 3
                 : dma_quad_route           ? 2
                 : auto_quad_route          ? 1
                                            : 0];

  if (!AreMetalConstantBankBasesSupported(regs[XE_GPU_REG_SQ_VS_CONST],
                                          regs[XE_GPU_REG_SQ_PS_CONST])) {
    static uint32_t invalid_constant_bank_logs = 0;
    if (invalid_constant_bank_logs++ < 16) {
      XELOGW("MetalCommandProcessor: skipping draw with unsupported constant "
             "banks VS={:08X} PS={:08X}",
             regs[XE_GPU_REG_SQ_VS_CONST], regs[XE_GPU_REG_SQ_PS_CONST]);
    }
    RecordDrawSkip(MetalDrawSkipReason::kUnsupportedCapability,
                   "constant-banks");
    return false;
  }

  // Analyze microcode (once) so constant maps / bindings are available.
  // The disassembly buffer mallocs 16 KiB on construction: build it only for
  // a shader's first draw (it used to be built and freed on every draw).
  if (!vertex_shader->is_ucode_analyzed() ||
      (pixel_shader && !pixel_shader->is_ucode_analyzed())) {
    StringBuffer ucode_disasm;
    if (!vertex_shader->is_ucode_analyzed()) {
      vertex_shader->AnalyzeUcode(ucode_disasm);
    }
    if (pixel_shader && !pixel_shader->is_ucode_analyzed()) {
      pixel_shader->AnalyzeUcode(ucode_disasm);
    }
  }
  // The D3D12/Vulkan raster gate: no rasterization in kNoOperation, with a
  // multipass vertex shader export mode, a zero surface pitch or both faces
  // culled. Such a draw has no effect unless its vertex shader exports to
  // memory (those keep today's path, which routes the exports).
  if (!draw_util::IsRasterizationPotentiallyDone(
          regs, draw_util::IsPrimitivePolygonal(regs)) &&
      !vertex_shader->memexport_eM_written()) {
    RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect, "no-rasterization");
    return false;
  }
  if (!zpd_active_segment_.logical_active &&
      !vertex_shader->memexport_eM_written() &&
      !(pixel_shader && pixel_shader->memexport_eM_written()) &&
      !draw_util::CanDrawChangeRenderTargets(
          draw_util::GetNormalizedDepthControl(regs),
          pixel_shader ? draw_util::GetNormalizedColorMask(
                             regs, pixel_shader->writes_color_targets())
                       : 0u)) {
    RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect, "nothing-written");
    return false;
  }
  // The D3D12/Vulkan rule: the pixel shader runs only in kColorDepth and when
  // it has an effect (colour written, kill, depth or memexport, or coverage
  // from alpha); depth-only passes (shadow maps, depth pre-passes, depth clears
  // in kDepth) draw with no fragment function, no interpolators and no
  // pixel-shader textures. The normalized colour mask is already 0 for every
  // such draw. Corpus: 40/40 traces 0 px; RDR 15297 moves 34 EDRAM bytes by 1-3
  // LSB at a 2x-MSAA draw after kDepth occlusion-style draws lose their
  // fragment function (which wrote [[sample_mask]] = ~0) - the M4 MSAA LSB
  // class, not a semantic change. Geometry-emulation draws keep theirs (that
  // route was selected above with the pixel shader present), and so do
  // rectangle lists expanded in the vertex shader in its place: the MSAA clear
  // fold matches the clear's shader pair, and without the pixel shader no clear
  // folded on the 580X (Gears 3 19.4 fps there vs 30 on the RX 6900 XT,
  // 2026-11-03). Float24 depth in the pixel shader converts the depth the
  // colour passes write and test. A depth-only draw without a fragment function
  // writes the unconverted host float32 instead, so a depth pre-pass and the
  // EQUAL colour pass after it never match when their vertex shaders differ in
  // the last bits (Lara Croft and the Guardian of Light, GitHub issue 18:
  // pre-pass in kDepthOnly, colour pass in kColorDepth, equal only once rounded
  // to 20e4). Such draws keep their pixel shader so the conversion covers them
  // too; D3D12 binds a depth-only pixel shader for the same reason. The kept
  // shader has no coverage effects (alpha test and alpha to mask follow
  // IsPixelShaderNeededWithRasterization below) and writes no colour (the
  // normalized colour mask is 0). In kDepthOnly the guest pixel shader does not
  // run on the console, so a shader that kills, writes depth or exports is
  // still dropped there. Titles without the conversion are unchanged.
  static const bool s_f24_ps_for_depth_only =
      cvars::depth_float24_convert_in_pixel_shader;
  const auto f24_depth_only_needs_ps = [&]() {
    if (!s_f24_ps_for_depth_only ||
        regs.Get<reg::RB_DEPTH_INFO>().depth_format !=
            xenos::DepthRenderTargetFormat::kD24FS8) {
      return false;
    }
    const xenos::EdramMode edram_mode =
        regs.Get<reg::RB_MODECONTROL>().edram_mode;
    if (edram_mode == xenos::EdramMode::kDepthOnly) {
      if (pixel_shader->kills_pixels() || pixel_shader->writes_depth() ||
          pixel_shader->memexport_eM_written()) {
        return false;
      }
    } else if (edram_mode != xenos::EdramMode::kColorDepth) {
      return false;
    }
    reg::RB_DEPTHCONTROL depth_control =
        draw_util::GetNormalizedDepthControl(regs);
    return depth_control.z_enable && depth_control.z_write_enable;
  };
  if (pixel_shader && !use_geometry_emulation &&
      !rect_strip_route &&
      !draw_util::IsPixelShaderNeededWithRasterization(*pixel_shader, regs) &&
      !f24_depth_only_needs_ps()) {
    pixel_shader = nullptr;
  }
  d.use_tessellation_emulation = use_tessellation_emulation;
  d.tess_pp = tess_pp;
  d.geometry_type = geometry_type;
  d.auto_quad_route = auto_quad_route;
  d.dma_quad_route = dma_quad_route;
  d.dma_line_loop_route = dma_line_loop_route;
  d.converted_class_route = converted_class_route;
  d.point_strip_route = point_strip_route;
  d.rect_strip_route = rect_strip_route;
  d.use_geometry_emulation = use_geometry_emulation;
  d.auto_line_loop_route = auto_line_loop_route;
  d.fixed_reset_strip_route = fixed_reset_strip_route;
  d.mtl_prim = mtl_prim;
  return true;
}

bool MetalCommandProcessor::IssueDrawPrepareTargetsAndMemexport(
    DrawContext& d) {
  const auto& regs = *register_file_;
  auto& prim_type = d.prim_type;
  auto& index_count = d.index_count;
  auto*& vertex_shader = d.vertex_shader;
  auto*& pixel_shader = d.pixel_shader;
  const bool use_tessellation_emulation = d.use_tessellation_emulation;
  auto& rect_strip_route = d.rect_strip_route;
  auto& use_geometry_emulation = d.use_geometry_emulation;
  auto& mtl_prim = d.mtl_prim;
  auto& memexport_ranges = d.memexport_ranges;
  // --- Guest render-target binding. The normalized color mask folds
  // RB_MODECONTROL + RB_COLOR_MASK + the PS's static writes; each enabled
  // color slot's EDRAM base/format and RB_DEPTH_INFO key the per-target views
  // in the RT cache. ---
  uint32_t normalized_color_mask =
      pixel_shader ? draw_util::GetNormalizedColorMask(
                         regs, pixel_shader->writes_color_targets())
                   : 0;
  reg::RB_DEPTHCONTROL norm_depth = draw_util::GetNormalizedDepthControl(regs);
  bool depth_bound = norm_depth.z_enable || norm_depth.stencil_enable;
  if (norm_depth.z_enable) {
    switch (norm_depth.zfunc) {
      case xenos::CompareFunction::kGreater:
      case xenos::CompareFunction::kGreaterEqual:
        last_depth_pass_direction_ = 1;
        break;
      case xenos::CompareFunction::kLess:
      case xenos::CompareFunction::kLessEqual:
        last_depth_pass_direction_ = 2;
        break;
      default:
        break;
    }
  }
  auto rb_depth_info = regs.Get<reg::RB_DEPTH_INFO>();
  // MSAA fast-clear fold (metal_msaa_clear_fold.h): a qualifying runtime clear
  // is presented to the rest of the draw as a 1x draw over the same tiles
  // (RB_SURFACE_INFO rewritten for this draw only, restored on every exit path)
  // with screen coordinates scaled into the 1x view. Default on (promoted
  // 2026-10-01: Gears 3 18.4 -> 30.0 fps, corpus 60/60 0 px); the
  // metal_msaa_clear_fold option or XE_METAL_MSAA_CLEAR_FOLD=0 is the exact
  // rollback.
  uint32_t msaa_fold_scale_x = 1, msaa_fold_scale_y = 1;
  // Folded depth clears pin their depth (NDC z = this, z scale 0) to the value
  // the replaced canonical transfer would leave in the 1x view.
  bool msaa_fold_pin_depth = false;
  float msaa_fold_pin_ndc_z = 0.0f;
  auto& msaa_fold_restore = d.msaa_fold_restore;
  {
    static const bool s_fold_enabled = metal::MetalSwitchEnabled(
        cvars::metal_msaa_clear_fold, std::getenv("XE_METAL_MSAA_CLEAR_FOLD"));
    // Depth clears into the colour view of the same tiles
    // (QualifyMsaaDepthClearColourFold): default on with the fold. Iron Man's
    // title and menus 39-45 -> 60 fps on the M1 Max).
    static const bool s_colour_fold_enabled =
        s_fold_enabled;
    if (s_fold_enabled) {
      const uint64_t fold_vs_hash =
          vertex_shader ? vertex_shader->ucode_data_hash() : 0;
      const uint64_t fold_ps_hash =
          pixel_shader ? pixel_shader->ucode_data_hash() : 0;
      // A depth clear over the colour target's own tiles is drawn into the
      // colour view; anything it refuses tries the ordinary fold.
      // Not inside an occlusion query: those count the depth clear's
      // samples against its own state.
      metal::MsaaClearFoldDecision fold;
      if (s_colour_fold_enabled && !zpd_active_segment_.logical_active) {
        fold = metal::QualifyMsaaDepthClearColourFold(
            regs, fold_vs_hash, fold_ps_hash, prim_type, index_count,
            norm_depth, normalized_color_mask, true);
      }
      bool colour_alias = fold.fold();
      if (!colour_alias) {
        fold = metal::QualifyMsaaClearFold(regs, fold_vs_hash, fold_ps_hash,
                                           prim_type, index_count, norm_depth,
                                           normalized_color_mask,
                                           true);
      }
      // Value invariance, edge alignment and the depth the transfer path
      // would leave (design D3): evaluate the clear's vertices on the CPU.
      const auto fold_color_control = regs.Get<reg::RB_COLORCONTROL>();
      const bool fold_alpha_test_active =
          fold_color_control.alpha_test_enable &&
          fold_color_control.alpha_func != xenos::CompareFunction::kAlways;
      const bool fold_alpha_to_mask = fold_color_control.alpha_to_mask_enable;
      if (fold.fold()) {
        if (!msaa_fold_interpreter_) {
          msaa_fold_interpreter_ =
              std::make_unique<ShaderInterpreter>(*register_file_, *memory_);
        }
        metal::MsaaClearFoldVertices vertices;
        if (!vertex_shader ||
            !metal::EvaluateMsaaClearFoldVertices(
                regs, *msaa_fold_interpreter_, *vertex_shader, vertices,
                index_count)) {
          fold.refusal = metal::MsaaClearFoldRefusal::kVertexEvaluation;
        } else {
          switch (metal::CheckMsaaClearFoldValues(
              regs, vertices,
              normalized_color_mask != 0 || colour_alias ||
                  fold_alpha_test_active || fold_alpha_to_mask,
              cvars::half_pixel_offset)) {
            case metal::MsaaClearFoldValueRefusal::kNone:
              break;
            case metal::MsaaClearFoldValueRefusal::kVertexEvaluation:
              fold.refusal = metal::MsaaClearFoldRefusal::kVertexEvaluation;
              break;
            case metal::MsaaClearFoldValueRefusal::kHomogeneousW:
              fold.refusal = metal::MsaaClearFoldRefusal::kHomogeneousW;
              break;
            case metal::MsaaClearFoldValueRefusal::kDepthVaries:
              fold.refusal = metal::MsaaClearFoldRefusal::kDepthVaries;
              break;
            case metal::MsaaClearFoldValueRefusal::kColourVaries:
              fold.refusal = metal::MsaaClearFoldRefusal::kColourVaries;
              break;
            case metal::MsaaClearFoldValueRefusal::kEdgeAlignment:
              fold.refusal = metal::MsaaClearFoldRefusal::kEdgeAlignment;
              break;
          }
        }
        // Alpha-to-mask is sample-index-invariant only when the constant alpha
        // selects either 0/4 or 4/4 samples; alpha test with constant alpha is
        // always identical across all 4 samples of a 4x pixel and 2x2 1x block.
        if (fold.fold() && fold_alpha_to_mask) {
          const float a = vertices.interpolator0[0][3];
          if (!(a <= 0.0f || a >= 1.0f)) {
            fold.refusal = metal::MsaaClearFoldRefusal::kAlphaTest;
          }
        }
        // For value-checked colour formats (7e3 / fixed16 / half16), verify
        // the evaluated constant clear colour is an exact round-trip fixed
        // point of pack/unpack.
        if (fold.fold() && !colour_alias && normalized_color_mask) {
          for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
            if (!((normalized_color_mask >> (i * 4)) & 0xFu)) {
              continue;
            }
            auto color_info = regs.Get<reg::RB_COLOR_INFO>(
                reg::RB_COLOR_INFO::rt_register_indices[i]);
            if (!metal::MsaaClearFoldColourValueIsExact(
                    color_info.color_format, color_info.color_exp_bias,
                    vertices.interpolator0[0])) {
              fold.refusal = metal::MsaaClearFoldRefusal::kColourFormat;
              break;
            }
          }
        }
        if (fold.fold() && norm_depth.z_enable && norm_depth.z_write_enable) {
          // Host depth the MSAA clear would rasterize: only the plain
          // mapping (NDC z scale 1, offset 0, viewport z [0, 1] or [0, 0.5]
          // for float24) is reproduced exactly on the CPU.
          draw_util::ViewportInfo fold_viewport;
          draw_util::GetViewportInfoArgs fold_vp_args = GetMetalViewportInfoArgs(
              regs, norm_depth, pixel_shader && pixel_shader->writes_depth(),
              (1u << fold.scale_x_log2) * draw_resolution_scale_x_,
              (1u << fold.scale_y_log2) * draw_resolution_scale_y_,
              draw_resolution_scale_x_, draw_resolution_scale_y_);
          draw_util::GetHostViewportInfo(&fold_vp_args, fold_viewport);
          if (fold_viewport.ndc_scale[2] != 1.0f ||
              fold_viewport.ndc_offset[2] != 0.0f ||
              fold_viewport.z_min != 0.0f ||
              (fold_viewport.z_max != 1.0f && fold_viewport.z_max != 0.5f) ||
              (pixel_shader && pixel_shader->writes_depth())) {
            fold.refusal = metal::MsaaClearFoldRefusal::kDepthRange;
          } else if (colour_alias) {
            // The word the transfer path would carry into the colour view
            // (depth pack of the rasterized depth, stencil REPLACE) must be
            // the k_8_8_8_8 word of the colour the pass-through PS writes.
            // Out of [0, 1] the host clamps only with clipping off (as the
            // depth pack saturates); with clipping on the clear is clipped.
            float host_depth = vertices.position[0][2] * fold_viewport.z_max;
            const bool depth_clamped =
                regs.Get<reg::PA_CL_CLIP_CNTL>().clip_disable ||
                cvars::force_depth_clamp;
            uint32_t colour_word = 0;
            const uint32_t depth_word = metal::MsaaClearFoldD24S8Word(
                host_depth, regs.Get<reg::RB_STENCILREFMASK>().stencilref);
            const bool colour_exact = metal::MsaaClearFoldColour8888Word(
                vertices.interpolator0[0], colour_word);
            if (!(depth_clamped ||
                  (host_depth >= 0.0f && host_depth <= 1.0f)) ||
                !colour_exact || colour_word != depth_word) {
              // The colour-alias check failed (e.g. a real depth clear whose
              // stale RB_COLOR_INFO[0] happens to share depth_base): fall back
              // to the ordinary 1x depth fold instead of abandoning the fold.
              metal::MsaaClearFoldDecision fallback =
                  metal::QualifyMsaaClearFold(regs, fold_vs_hash, fold_ps_hash,
                                              prim_type, index_count,
                                              norm_depth, normalized_color_mask,
                                              true);
              if (fallback.fold()) {
                colour_alias = false;
                fold = fallback;
                float transferred =
                    render_target_cache_->CanonicalDepthTransferResult(
                        host_depth, rb_depth_info.depth_format);
                msaa_fold_pin_depth = true;
                msaa_fold_pin_ndc_z = transferred / fold_viewport.z_max;
              } else {
                fold.refusal = metal::MsaaClearFoldRefusal::kWordMismatch;
              }
            }
          } else {
            float host_depth = vertices.position[0][2] * fold_viewport.z_max;
            float transferred = render_target_cache_->CanonicalDepthTransferResult(
                host_depth, rb_depth_info.depth_format);
            msaa_fold_pin_depth = true;
            msaa_fold_pin_ndc_z = transferred / fold_viewport.z_max;
          }
        }
      }
      // Stencil-only MSAA fold: Deferred-lighting engines (e.g. CryEngine 3 /
      // Crysis 2) rebind a live 1x depth buffer at 4x MSAA (half-width x
      // half-height) to draw 3D light volumes or stencil clears with z_write=0
      // and color_mask=0, then immediately switch back to 1x to shade each
      // light. Drawing those stencil-only volumes directly into the live 1x
      // depth/stencil target with scaled viewport/scissor preserves exact depth
      // values (z_write=0), keeps per-pixel stencil culling, and eliminates 50+
      // 1x<->4x depth packs/materializes and render-pass splits per frame.
      if (s_fold_enabled && !fold.fold() &&
          !zpd_active_segment_.logical_active && normalized_color_mask == 0 &&
          !norm_depth.z_write_enable && norm_depth.stencil_enable &&
          !fold_alpha_test_active && !fold_alpha_to_mask &&
          (!pixel_shader || (!pixel_shader->writes_depth() &&
                             !pixel_shader->kills_pixels() &&
                             !pixel_shader->memexport_eM_written())) &&
          (!vertex_shader || !vertex_shader->memexport_eM_written()) &&
          render_target_cache_) {
        const auto edram_mode = regs.Get<reg::RB_MODECONTROL>().edram_mode;
        const auto si = regs.Get<reg::RB_SURFACE_INFO>();
        if ((edram_mode == xenos::EdramMode::kColorDepth ||
             edram_mode == xenos::EdramMode::kDepthOnly) &&
            si.msaa_samples > xenos::MsaaSamples::k1X &&
            si.msaa_samples <= xenos::MsaaSamples::k4X && si.surface_pitch) {
          const uint32_t x_log2 =
              si.msaa_samples >= xenos::MsaaSamples::k4X ? 1u : 0u;
          const uint32_t pitch_1x = uint32_t(si.surface_pitch) << x_log2;
          if (pitch_1x <= xenos::kTexture2DCubeMaxWidthHeight &&
              render_target_cache_->IsEdramDepthCurrently1xOwner(
                  rb_depth_info.depth_base, pitch_1x,
                  rb_depth_info.depth_format)) {
            reg::RB_SURFACE_INFO si_1x = si;
            si_1x.msaa_samples = xenos::MsaaSamples::k1X;
            si_1x.surface_pitch = pitch_1x;
            fold.refusal = metal::MsaaClearFoldRefusal::kNone;
            fold.scale_x_log2 = x_log2;
            fold.scale_y_log2 = 1u;
            fold.surface_info_1x = si_1x.value;
            colour_alias = false;
            msaa_fold_pin_depth = false;
          }
        }
      }
      // Census over the runtime clear pair only (other draws are not
      // candidates and would drown the refusal reasons).
      if (fold.refusal != metal::MsaaClearFoldRefusal::kShaderPair) {
        ++msaa_fold_census_[uint32_t(fold.refusal)];
      }
      if (!s_fold_enabled || !fold.fold()) {
        msaa_fold_pin_depth = false;
      }
      if (s_fold_enabled && fold.fold()) {
        // Target-aware clear folding at >= 2x draw resolution scale: Folding a
        // 2x/4x clear down to 1x when its tiles are unowned (frame 1) or owned
        // by the same MSAA target (e.g. DMC4 4x, BO2 2x, Burnout 2x/4x) saves
        // zero MSAA work, forces a 1x <-> MSAA canonical pack/materialize every
        // frame, and permanently un-demotes the main 3D scene via
        // aliases_lower_msaa. Likewise, folding a 4x color+depth clear over a
        // live 2x target (e.g. USF4 rt=03F2EACE) to 2x keeps authority on the
        // demoted 2x scene target.
        bool skip_fold = false;
        if (!colour_alias && render_target_cache_) {
          const auto orig_si = regs.Get<reg::RB_SURFACE_INFO>();
          const xenos::MsaaSamples orig_msaa = orig_si.msaa_samples;
          reg::RB_SURFACE_INFO si_1x;
          si_1x.value = fold.surface_info_1x;
          const uint32_t pitch_1x = uint32_t(si_1x.surface_pitch);
          if (render_target_cache_->IsHostMsaaDemoted(orig_msaa)) {
            auto lookup_target_msaa = [&](uint32_t base_tiles,
                                          bool is_depth) -> int32_t {
              int32_t m = render_target_cache_->GetEdramTileMsaaOwner(
                  base_tiles, is_depth, pitch_1x);
              if (m >= 0) {
                return m;
              }
              const uint64_t hk = (uint64_t(base_tiles) << 20u) |
                                  (uint64_t(pitch_1x) << 1u) |
                                  uint64_t(is_depth ? 1u : 0u);
              auto it = last_scene_msaa_.find(hk);
              if (it != last_scene_msaa_.end()) {
                return int32_t(it->second);
              }
              return m;
            };
            int32_t depth_owner = -2;
            const bool writes_depth =
                norm_depth.z_write_enable || norm_depth.stencil_enable;
            if (writes_depth) {
              depth_owner =
                  lookup_target_msaa(rb_depth_info.depth_base, /*is_depth=*/true);
            }
            int32_t color_owner = -2;
            if (normalized_color_mask & 1u) {
              const auto ci0 = regs.Get<reg::RB_COLOR_INFO>(
                  reg::RB_COLOR_INFO::rt_register_indices[0]);
              color_owner =
                  lookup_target_msaa(ci0.color_base, /*is_depth=*/false);
            }
            const int32_t primary_owner =
                writes_depth ? depth_owner : color_owner;
            if ((primary_owner < 0 &&
                 (orig_msaa == xenos::MsaaSamples::k2X ||
                  normalized_color_mask != 0)) ||
                primary_owner == int32_t(orig_msaa)) {
              skip_fold = true;
            } else if (orig_msaa == xenos::MsaaSamples::k4X &&
                       primary_owner == int32_t(xenos::MsaaSamples::k2X) &&
                       (!(normalized_color_mask & 1u) ||
                        color_owner == int32_t(xenos::MsaaSamples::k2X) ||
                        color_owner < 0)) {
              si_1x.msaa_samples = xenos::MsaaSamples::k2X;
              fold.surface_info_1x = si_1x.value;
              fold.scale_y_log2 = 0u;
            }
          } else if (normalized_color_mask == 0 &&
                     fold.scale_x_log2 == 1u && fold.scale_y_log2 == 1u) {
            if (render_target_cache_->IsEdramDepthCurrently2xOwner(
                    rb_depth_info.depth_base, pitch_1x,
                    rb_depth_info.depth_format)) {
              si_1x.msaa_samples = xenos::MsaaSamples::k2X;
              fold.surface_info_1x = si_1x.value;
              fold.scale_y_log2 = 0u;
            }
          }
        }
        if (skip_fold) {
          msaa_fold_pin_depth = false;
        } else {
        msaa_fold_restore.regs = register_file_;
        msaa_fold_restore.saved = regs.values[XE_GPU_REG_RB_SURFACE_INFO];
        register_file_->values[XE_GPU_REG_RB_SURFACE_INFO] =
            fold.surface_info_1x;
        msaa_fold_scale_x = 1u << fold.scale_x_log2;
        msaa_fold_scale_y = 1u << fold.scale_y_log2;
        // The render-target cache estimates the used height from guest
        // (MSAA-level) rows; scale it into the 1x view's rows.
        msaa_fold_restore.render_target_cache = render_target_cache_.get();
        render_target_cache_->SetDrawExtentYScale(msaa_fold_scale_y);
        if (colour_alias) {
          // Present the depth clear as a colour clear of the same tiles:
          // colour target 0 (already at the depth base, k_8_8_8_8) fully
          // written with replace blending, depth and stencil off.
          auto rewrite = [&](uint32_t index, uint32_t value) {
            msaa_fold_restore.colour_alias_saved
                [msaa_fold_restore.colour_alias_count++] = {
                index, register_file_->values[index]};
            register_file_->values[index] = value;
          };
          reg::RB_MODECONTROL mode = regs.Get<reg::RB_MODECONTROL>();
          mode.edram_mode = xenos::EdramMode::kColorDepth;
          reg::RB_BLENDCONTROL blend = regs.Get<reg::RB_BLENDCONTROL>(
              reg::RB_BLENDCONTROL::rt_register_indices[0]);
          blend.color_srcblend = xenos::BlendFactor::kOne;
          blend.color_destblend = xenos::BlendFactor::kZero;
          blend.color_comb_fcn = xenos::BlendOp::kAdd;
          blend.alpha_srcblend = xenos::BlendFactor::kOne;
          blend.alpha_destblend = xenos::BlendFactor::kZero;
          blend.alpha_comb_fcn = xenos::BlendOp::kAdd;
          rewrite(XE_GPU_REG_RB_MODECONTROL, mode.value);
          rewrite(XE_GPU_REG_RB_COLOR_MASK, 0xFu);
          rewrite(XE_GPU_REG_RB_DEPTHCONTROL, 0u);
          rewrite(reg::RB_BLENDCONTROL::rt_register_indices[0], blend.value);
          normalized_color_mask = draw_util::GetNormalizedColorMask(
              regs, pixel_shader->writes_color_targets());
          norm_depth = draw_util::GetNormalizedDepthControl(regs);
          depth_bound = false;
          msaa_fold_pin_depth = false;
        }
        }
      } else if (fold.refusal == metal::MsaaClearFoldRefusal::kShaderPair &&
                 render_target_cache_) {
        const auto si_now = regs.Get<reg::RB_SURFACE_INFO>();
        if (si_now.surface_pitch &&
            si_now.msaa_samples <= xenos::MsaaSamples::k4X) {
          const uint32_t pitch_1x =
              uint32_t(si_now.surface_pitch)
              << (si_now.msaa_samples >= xenos::MsaaSamples::k4X ? 1u : 0u);
          if (depth_bound) {
            const uint64_t hk = (uint64_t(rb_depth_info.depth_base) << 20u) |
                                (uint64_t(pitch_1x) << 1u) | 1ull;
            const uint8_t mv = uint8_t(si_now.msaa_samples);
            if (hk != last_scene_msaa_depth_hk_ ||
                mv != last_scene_msaa_depth_val_) {
              last_scene_msaa_[hk] = mv;
              last_scene_msaa_depth_hk_ = hk;
              last_scene_msaa_depth_val_ = mv;
            }
          }
          if (normalized_color_mask & 1u) {
            const auto ci0 = regs.Get<reg::RB_COLOR_INFO>(
                reg::RB_COLOR_INFO::rt_register_indices[0]);
            const uint64_t hk = (uint64_t(ci0.color_base) << 20u) |
                                (uint64_t(pitch_1x) << 1u);
            const uint8_t mv = uint8_t(si_now.msaa_samples);
            if (hk != last_scene_msaa_color_hk_ ||
                mv != last_scene_msaa_color_val_) {
              last_scene_msaa_[hk] = mv;
              last_scene_msaa_color_hk_ = hk;
              last_scene_msaa_color_val_ = mv;
            }
          }
        }
      }
    }
  }
  bool color_bound = HasMetalColorTarget(normalized_color_mask);
  std::array<reg::RB_COLOR_INFO, xenos::kMaxColorRenderTargets> color_infos;
  for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
    color_infos[i] = regs.Get<reg::RB_COLOR_INFO>(
        reg::RB_COLOR_INFO::rt_register_indices[i]);
  }
  const reg::RB_COLOR_INFO& rt0_info = color_infos[0];
  {
    // Log each unique RT configuration once (kept from the MRT-proof pass; it
    // is the ground truth for the per-target model).
    uint64_t cfg_key =
        (uint64_t(normalized_color_mask) << 33) ^
        (color_bound ? regs[reg::RB_COLOR_INFO::rt_register_indices[0]] : 0) ^
        (depth_bound ? (uint64_t(rb_depth_info.value) | (1ull << 32)) : 0);
    static std::unordered_set<uint64_t> s_seen_rt_configs;
    // Consecutive draws nearly always repeat the configuration: test the
    // previous key before the set insert.
    static uint64_t s_last_rt_config = ~uint64_t(0);
    if (cfg_key != s_last_rt_config &&
        (s_last_rt_config = cfg_key, s_seen_rt_configs.insert(cfg_key).second)) {
      XELOGI(
          "MetalRTConfig: color={} (base={} fmt={} mask={:X} expbias={}) "
          "depth={} (base={} fmt={}) ncm={:04X}",
          color_bound, uint32_t(rt0_info.color_base),
          uint32_t(rt0_info.color_format), normalized_color_mask & 0b1111,
          int32_t(rt0_info.color_exp_bias), depth_bound,
          uint32_t(rb_depth_info.depth_base),
          uint32_t(rb_depth_info.depth_format), normalized_color_mask);
    }
  }
  // Memexport: draws that bind neither color nor depth but whose VS has
  // valid export streams execute as vertex-only rasterization-disabled
  // pipelines in an attachment-less pass, writing the shared-memory UAV
  // (JC2's HDR/lighting chain: 3x2MB point-list exports per frame).
  // XE_METAL_MEMEXPORT_LOG=1 logs executions and remaining skips.
  static const bool s_memexport_log =
      std::getenv("XE_METAL_MEMEXPORT_LOG") != nullptr;
  // The validated VS-only route is part of the default pipeline. Exact
  // XE_METAL_MEMEXPORT=0 retains the pre-promotion skip path as a rollback;
  // explicit 1 enables and malformed values fail closed through the same
  // strict environment contract as canonical EDRAM.
  static const bool s_memexport_exec = metal::ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_MEMEXPORT"), /*default_enabled=*/true);
  bool memexport_draw = false;
  if (s_memexport_exec && vertex_shader->memexport_eM_written()) {
    draw_util::AddMemExportRanges(regs, *vertex_shader, memexport_ranges);
  }
  // The vertex stage's ranges come first; the pixel stage's follow (as in
  // the reference backends' AddMemExportRanges for VS then PS), so the gap
  // report, preparation and publication see both stages' real destinations.
  const size_t vertex_memexport_range_count = memexport_ranges.size();
  if (s_memexport_exec && pixel_shader &&
      pixel_shader->memexport_eM_written()) {
    draw_util::AddMemExportRanges(regs, *pixel_shader, memexport_ranges);
  }
  const bool pixel_memexport_ranges_present =
      memexport_ranges.size() > vertex_memexport_range_count;
  // Destination preparation, shared by BOTH memexport producer routes
  // (task 1.2 reuse audit: the VS-only route's call shape generalizes
  // untouched -- normalized range through DecideMemexportDestinationPreparation
  // + PrepareMemexportDestination, i.e. the same SharedMemory::RequestRange the
  // direct call site used before). MUST run before the frame encoder opens,
  // because RequestRange uploads guest RAM into the shared buffer.
  //
  // It also runs the WRITER-BEFORE-WRITER ordering the export depends on. The
  // store this draw is about to encode is the NEWEST writer of its destination
  // bytes, so every older pending producer overlapping them is converged and
  // retired here, at the same barrier every consumer already uses. Without it
  // the older record is drained later and writes its bytes over the export --
  // survivable on the mirror backing only because memexport convergence copies
  // buffer -> RAM afterwards, and NOT survivable once the shared buffer aliases
  // guest RAM, where that convergence is a self-copy with nothing to restore.
  // Selection is the ordinary intersecting-producer closure, so disjoint
  // writers are never drained and an empty selection costs no commit or wait.
  auto prepare_memexport_destinations = [&]() -> bool {
    bool ranges_ok = true;
    // Normalize every destination FIRST. The ordering barrier is then taken
    // once over their union, so a drain triggered by one range cannot
    // invalidate pages another range already requested.
    std::vector<metal::MemexportDestinationPreparation> preparations;
    preparations.reserve(memexport_ranges.size());
    for (const auto& range : memexport_ranges) {
      uint32_t range_base = range.base_address_dwords << 2;
      auto preparation = metal::DecideMemexportDestinationPreparation(
          range_base, range.size_bytes);
      if (!preparation) {
        XELOGE("MetalMemexport: failed to normalize range {:08X}(+{})",
               range_base, range.size_bytes);
        ranges_ok = false;
        continue;
      }
      preparations.push_back(*preparation);
    }
    MetalMemexportPreparationTarget preparation_target(shared_memory_.get());
    // GPU-ordered destinations (stage 2 of the gpu-resident coherence change):
    // when every older overlapping producer is GPU-resident the export is
    // ordered behind it on the queue instead of waiting for it on the CPU.
    // Capture and playback keep it (the recorded RAM must be converged).
    static const bool s_memexport_ordering = [] {
      const char* g = std::getenv("XE_METAL_GPU_ORDERING");
      return !(g && g[0] == '0' && !g[1]);
    }();
    const bool gpu_ordered_destinations = s_memexport_ordering &&
                                          !trace_writer_.is_open() &&
                                          !trace_playback_context();
    metal::MemexportDestinationPreparationOutcome outcome =
        metal::PrepareOrderedMemexportDestinations(
            preparations, SnapshotPendingProducers(),
            completed_submission_.load(std::memory_order_acquire),
            preparation_target,
            [&](const metal::ConsumerDecision& selected) {
              // The one boundary/commit/wait/selective-drain implementation.
              // Nothing here mints completion evidence of its own.
              //
              // The ordering barrier is counted HERE, inside the callback that
              // performs it, rather than beside the outcome: the seam invokes
              // this only when the snapshot selected older overlapping
              // producers, so reaching this line IS the barrier. Counting it
              // from the outcome would count consultations, and counting it
              // from the backing mode would count configuration.
              zero_copy_cost_.Count(
                  metal::ZeroCopyCostCounter::kMemexportOrderingBarriers);
              zero_copy_cost_.Add(
                  metal::ZeroCopyCostCounter::kMemexportSelectedPredecessors,
                  uint64_t(selected.selected.size()));
              return ResolvePendingProducerDependencies(selected).drain;
            },
            gpu_ordered_destinations);
    if (outcome.ordering ==
        metal::MemexportDestinationOrdering::kOlderProducersGpuOrdered) {
      static uint64_t s_gpu_ordered_exports = 0;
      if (++s_gpu_ordered_exports <= 4 ||
          (s_gpu_ordered_exports & 4095) == 0) {
        XELOGI(
            "MetalMemexport: GPU-ordered destination #{} ({} older "
            "producers, max_order_submission={})",
            s_gpu_ordered_exports, outcome.decision.selected.size(),
            outcome.decision.max_order_submission);
      }
    }
    // Preparation cost, from the outcome's own facts. The no-older fast path is
    // separated from the barrier above because it is the case that costs
    // nothing, and folding the two together would hide exactly the difference
    // this evidence is collected to measure.
    zero_copy_cost_.Count(
        metal::ZeroCopyCostCounter::kMemexportDestinationPreparations);
    if (outcome.ordering ==
        metal::MemexportDestinationOrdering::kNoOlderProducer) {
      zero_copy_cost_.Count(
          metal::ZeroCopyCostCounter::kMemexportNoOlderFastPaths);
    } else if (outcome.ordering ==
               metal::MemexportDestinationOrdering::kOlderProducersRetained) {
      // A short drain: the destination is NOT prepared and at least one older
      // producer is still pending.
      zero_copy_cost_.Count(
          metal::ZeroCopyCostCounter::kMemexportOrderingRetained);
    }
    if (!outcome.prepared()) {
      zero_copy_cost_.Count(
          metal::ZeroCopyCostCounter::kMemexportPreparationFailures);
      XELOGE(
          "MetalMemexport: destination preparation failed draw={} ordering={} "
          "selected={} retired={} requested={}/{}",
          trace_draw_index_,
          metal::MemexportDestinationOrderingName(outcome.ordering),
          uint32_t(outcome.decision.selected.size()),
          outcome.drain.drained_records, outcome.requested_ranges,
          outcome.range_count);
      for (const auto& preparation : preparations) {
        XELOGE("MetalMemexport: unprepared destination {:08X}(+{})",
               preparation.range.start(), preparation.range.length());
      }
      ranges_ok = false;
    }
    return ranges_ok;
  };
  const bool rt_bound_for_export = color_bound || (kDepthEnabled && depth_bound);
  const bool ps_writes_eM =
      pixel_shader && pixel_shader->memexport_eM_written();
  // extend-metal-rasterizing-memexport-producers tasks 2.2/2.3 (design D1):
  // a draw that rasterizes AND exports executes ONCE -- routing is BINDING
  // (writable shared-memory UAV on the stage(s) MSC runs the guest VS on) and
  // ORDERING (prepare, publish, converge), never a shadow draw. The pure
  // predicate owns the whole decision matrix, including the two permanent
  // exclusions (pixel-stage export; tessellated producers, which the
  // tessellation route already fail-closed skips upstream at "tess-memexport").
  // A pixel shader that exports with no render target bound (color writes
  // off, no depth) still rasterizes on the guest: its exports are the whole
  // effect of the draw. Route it like a rasterizing pixel producer, in a pass
  // of its own with only a scratch depth attachment (see
  // MetalMemexportPixelNoTargetGateOn).
  bool pixel_export_only =
      !rt_bound_for_export && ps_writes_eM && pixel_memexport_ranges_present &&
      MetalMemexportPixelGateOn();
  const metal::MetalMemexportRasterRoute memexport_raster_route =
      metal::DecideMetalMemexportRoute(
          MetalMemexportRasterGateOn(), MetalMemexportPixelGateOn(),
          rt_bound_for_export || pixel_export_only,
          vertex_memexport_range_count != 0, ps_writes_eM,
          pixel_memexport_ranges_present, use_tessellation_emulation);
  bool memexport_raster_routed =
      metal::MetalMemexportRasterRouteRoutes(memexport_raster_route);
  // Anything the route did not accept (tessellated, vertex gate off, bisect
  // filter) keeps the old no-target skip below.
  pixel_export_only = pixel_export_only && memexport_raster_routed;
  // Report memexport producer classes this backend does not route. Bounded and
  // deduplicated by MemexportGapReporter; unconditional by design, because the
  // symptom is missing guest data with nothing to attribute it to, and a
  // switch-gated report cannot catch what nobody is yet looking for. The class
  // accounting flips ONLY when the class is actually routed -- never merely
  // because the gate is on.
  if (!memexport_raster_routed) {
    if (rt_bound_for_export && (!memexport_ranges.empty() || ps_writes_eM)) {
      const MemexportProducerClass producer_class =
          ps_writes_eM ? MemexportProducerClass::kPixelStage
                       : (use_geometry_emulation
                              ? MemexportProducerClass::kRasterizingVertexGeometry
                              : MemexportProducerClass::kRasterizingVertex);
      auto report = [&](uint32_t base_dwords, uint32_t size_bytes) {
        switch (memexport_gap_reporter_.Observe(producer_class, base_dwords,
                                                size_bytes)) {
          case MemexportGapReporter::Action::kReport:
            // Guest addresses and producer classification only.
            XELOGW(
                "MetalMemexportUnrouted class={} guest_base=0x{:08X} size={} "
                "-- UNPUBLISHED: this backend routes only the vertex-stage "
                "no-render-target class, so these writes never reach guest "
                "memory",
                MemexportProducerClassName(producer_class), base_dwords << 2,
                size_bytes);
            break;
          case MemexportGapReporter::Action::kEmitSuppressionSummary:
            XELOGW(
                "MetalMemexportUnrouted: reached {} distinct unrouted export "
                "reports this title; further reports suppressed",
                MemexportGapReporter::kMaxDistinctReports);
            break;
          case MemexportGapReporter::Action::kSuppressed:
            break;
        }
      };
      if (memexport_ranges.empty()) {
        // An export whose stream constants produced no valid range still has
        // a class worth reporting once; key it on a zero range.
        report(0u, 0u);
      } else {
        for (const auto& r : memexport_ranges) {
          report(r.base_address_dwords, r.size_bytes);
        }
      }
    }
  } else {
    // Routed rasterizing producer: prepare the destination pages BEFORE any
    // encoding, exactly like the VS-only route. Failure means the exports have
    // nowhere to land, so the draw fail-closed skips with its OWN reason -- it
    // is never rasterized-without-exporting behind the caller's back, because
    // that would silently reintroduce the stale-RAM condition this route
    // exists to remove.
    if (!prepare_memexport_destinations()) {
      RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                     "memexport-raster-range");
      return false;
    }
    if (s_memexport_log) {
      for (const auto& range : memexport_ranges) {
        XELOGW(
            "MetalMemexportRasterExec draw={} VS shader={:016X} PS shader="
            "{:016X} ps_exports={} dest={:08X} "
            "bytes={} prim={} n={} geometry_emulated={} eM_mask={:02X} "
            "stage_mask={:X} writing_stage={:X}",
            trace_draw_index_, vertex_shader->ucode_data_hash(),
            pixel_shader ? pixel_shader->ucode_data_hash() : 0ull,
            ps_writes_eM ? 1 : 0,
            range.base_address_dwords << 2, range.size_bytes,
            uint32_t(prim_type), index_count, use_geometry_emulation ? 1 : 0,
            uint32_t(vertex_shader->memexport_eM_written()),
            metal::GetMetalMemexportRasterStageMask(use_geometry_emulation),
            metal::GetMetalMemexportRasterWritingStage(use_geometry_emulation));
      }
    }
  }

  // See MetalZPDCountNoTargetDrawsOn. Only a draw with nothing to export, so
  // the memory export paths below are untouched.
  const bool zpd_count_only_draw =
      !color_bound && !(kDepthEnabled && depth_bound) && !pixel_export_only &&
      memexport_ranges.empty() &&
      !(pixel_shader && pixel_shader->memexport_eM_written()) &&
      zpd_active_segment_.logical_active;
  if (!color_bound && !(kDepthEnabled && depth_bound) && !pixel_export_only &&
      !zpd_count_only_draw) {
    bool ps_exports = pixel_shader && pixel_shader->memexport_eM_written();
    if (memexport_ranges.empty() || ps_exports) {
      // Nothing to render and nothing exportable via the v1 path (plain
      // no-op draw, or a rasterizing PS export which v1 doesn't run).
      if (s_memexport_log) {
        if (ps_exports) {
          XELOGW("MetalMemexportSkip draw={} PS-export (unsupported in v1)",
                 trace_draw_index_);
        } else {
          static uint32_t s_plain_skips = 0;
          if (s_plain_skips++ < 8) {
            XELOGW("MetalMemexportSkip draw={} NO-RT draw without memexport "
                   "(plain skip)",
                   trace_draw_index_);
          }
        }
      }
      // Diagnostic (2026-09-19, Gears of War 3): a no-RT draw issued while an
      // occlusion (ZPD) query is logically open is a sample-count query, not a
      // no-op; skipping it reports zero visible samples. Bounded log.
      {
        static uint32_t s_zpd_skip_logs = 0;
        if (zpd_active_segment_.logical_active && s_zpd_skip_logs < 16) {
          ++s_zpd_skip_logs;
          XELOGW(
              "MetalZPDSkip draw={} no-RT draw skipped inside a logically "
              "active ZPD segment (segment_active={} pending_begin={} "
              "zfunc={} z_en={} prim={} index_count={} edram_mode={} "
              "color_mask={:08X} ps={} stencil={})",
              trace_draw_index_, zpd_active_segment_.segment_active,
              zpd_active_segment_.segment_pending_begin,
              uint32_t(regs.Get<reg::RB_DEPTHCONTROL>().zfunc),
              uint32_t(regs.Get<reg::RB_DEPTHCONTROL>().z_enable),
              uint32_t(prim_type), index_count,
              uint32_t(regs.Get<reg::RB_MODECONTROL>().edram_mode),
              regs.Get<reg::RB_COLOR_MASK>().value, pixel_shader != nullptr,
              uint32_t(regs.Get<reg::RB_DEPTHCONTROL>().stencil_enable));
        }
      }
      RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect,
                     "no-rt-no-export");
      return false;
    }
    // Commit the destination pages; failure means the exports have nowhere
    // to land — skip like the reference backends fail the draw. Routed
    // through the typed task-3.3 destination-preparation seam (normalized
    // range + the same RequestRange call the direct call site used before).
    if (!prepare_memexport_destinations()) {
      RecordDrawSkip(MetalDrawSkipReason::kResourceFailure, "memexport-range");
      return false;
    }
    // Rasterization is disabled on this path: the pixel shader (if any) and
    // geometry emulation are irrelevant; the guest VS runs per-vertex as a
    // plain vertex function.
    memexport_draw = true;
    pixel_shader = nullptr;
    use_geometry_emulation = false;
    rect_strip_route = false;
    if (!MapPrimitiveType(prim_type, &mtl_prim)) {
      if (s_memexport_log) {
        XELOGW("MetalMemexportSkip draw={} unmappable prim {} for export",
               trace_draw_index_, uint32_t(prim_type));
      }
      RecordDrawSkip(MetalDrawSkipReason::kUnsupportedCapability,
                     "memexport-prim-unmappable");
      return false;
    }
    if (s_memexport_log) {
      for (const auto& range : memexport_ranges) {
        XELOGW(
            "MetalMemexportExec draw={} VS shader={:016X} dest={:08X} "
            "bytes={} prim={} n={}",
            trace_draw_index_, vertex_shader->ucode_data_hash(),
            range.base_address_dwords << 2, range.size_bytes,
            uint32_t(prim_type), index_count);
      }
      // The export VS's index math runs off these — log once per draw so the
      // CPU-side simulation of the ucode has ground-truth inputs.
      auto logc = [&](uint32_t creg) {
        const float* c = reinterpret_cast<const float*>(
            &regs[XE_GPU_REG_SHADER_CONSTANT_000_X + creg * 4]);
        XELOGW("MetalMemexportExec   c{}=({:g}, {:g}, {:g}, {:g})", creg, c[0],
               c[1], c[2], c[3]);
      };
      logc(0);
      logc(1);
      logc(2);
      logc(253);
      logc(254);
      logc(255);
    }
  }
  d.normalized_color_mask = normalized_color_mask;
  d.norm_depth = norm_depth;
  d.depth_bound = depth_bound;
  d.msaa_fold_scale_x = msaa_fold_scale_x;
  d.msaa_fold_scale_y = msaa_fold_scale_y;
  d.msaa_fold_pin_depth = msaa_fold_pin_depth;
  d.msaa_fold_pin_ndc_z = msaa_fold_pin_ndc_z;
  d.color_bound = color_bound;
  d.memexport_draw = memexport_draw;
  d.pixel_export_only = pixel_export_only;
  d.memexport_raster_routed = memexport_raster_routed;
  d.zpd_count_only_draw = zpd_count_only_draw;
  d.color_infos = color_infos;
  return true;
}

bool MetalCommandProcessor::IssueDrawPrepareVertexAndIndexMemory(
    DrawContext& d) {
  const auto& regs = *register_file_;
  const uint32_t index_count = d.index_count;
  IndexBufferInfo* const index_buffer_info = d.index_buffer_info;
  MetalShader* const vertex_shader = d.vertex_shader;
  MetalShader* const pixel_shader = d.pixel_shader;
  const bool use_tessellation_emulation = d.use_tessellation_emulation;
  const auto& tess_pp = d.tess_pp;
  static const bool s_memexport_log =
      std::getenv("XE_METAL_MEMEXPORT_LOG") != nullptr;
  // Task 4.2: collect every draw-input vertex range before any CPU-side draw
  // estimation, trace capture, primitive processing, or Metal encoding reads
  // it. The exact DMA index interval participates in the same kVertex request
  // because this backend materializes indices directly from guest RAM. Only
  // vfetch ranges are revalidated in the shared buffer below; indices remain a
  // RAM consumer.
  const Shader::ConstantRegisterMap& vs_map =
      vertex_shader->constant_register_map();
  struct VertexFetchDependency {
    uint32_t fetch_constant;
    xenos::xe_gpu_vertex_fetch_t fetch;
    metal::GuestRange range;
  };
  // Per-draw scratch kept across draws so the command processor does not
  // allocate and free them ~7,000 times a frame (IssueDraw is not reentrant).
  static std::vector<VertexFetchDependency> vertex_fetch_dependencies;
  static metal::GuestRangeSet vertex_dependency_ranges;
  vertex_fetch_dependencies.clear();
  vertex_dependency_ranges.Clear();
  draw_vfetch_renames_.clear();
  draw_shared_ranges_.clear();
  // A pixel shader can vfetch too (Rise of the Tomb Raider's dynamic-weight
  // skinning pass reads the cloth vertex positions per pixel through fetch
  // constant 95). Those ranges are guest-RAM consumers exactly like the
  // vertex shader's: they must be uploaded, hazard-ordered and joined with a
  // pending memexport producer. Before 2026-10-25 only the vertex shader's
  // bitmap was walked, so the pixel pass read whatever bytes the shared
  // buffer happened to hold for that page (live: a stale or never-uploaded
  // CPU write; the weight sum then collapses and the vertices fly off as a
  // stretched sheet).
  const Shader::ConstantRegisterMap* ps_map =
      pixel_shader ? &pixel_shader->constant_register_map() : nullptr;
  static uint32_t s_ps_vfetch_logged = 0;
  for (uint32_t i = 0; i < xe::countof(vs_map.vertex_fetch_bitmap); ++i) {
    const uint32_t ps_bits = ps_map ? ps_map->vertex_fetch_bitmap[i] : 0u;
    uint32_t bits = vs_map.vertex_fetch_bitmap[i] | ps_bits;
    uint32_t j;
    while (xe::bit_scan_forward(bits, &j)) {
      bits = xe::clear_lowest_bit(bits);
      uint32_t fetch_constant = i * 32 + j;
      xenos::xe_gpu_vertex_fetch_t fetch =
          regs.GetVertexFetch(fetch_constant);
      if (fetch.type != xenos::FetchConstantType::kVertex &&
          fetch.type != xenos::FetchConstantType::kInvalidVertex) {
        continue;
      }
      uint32_t fetch_base = fetch.address << 2;
      auto range = metal::GuestRange::FromBounds(
          fetch_base,
          uint64_t(fetch_base) + uint64_t(fetch.size) * sizeof(uint32_t));
      if (!range) {
        continue;
      }
      if ((ps_bits & (1u << j)) && s_ps_vfetch_logged < 8) {
        ++s_ps_vfetch_logged;
        XELOGI("MetalPsVfetch: draw {} ps={:016X} fc={} base={:08X} size={}",
               trace_draw_index_, pixel_shader->ucode_data_hash(),
               fetch_constant, fetch_base, uint32_t(fetch.size) * 4);
      }
      vertex_fetch_dependencies.push_back(
          {fetch_constant, fetch, *range});
      vertex_dependency_ranges.Add(*range);
      // XE_METAL_MEMEXPORT_LOG: a memexport producer's vertex input as the
      // CPU and the GPU buffer see it (Child of Eden's video copy exported a
      // constant live while the headless replay was right).
      if (s_memexport_log && vertex_shader->memexport_eM_written()) {
        uint32_t pending_overlaps = 0;
        for (const metal::PendingProducer& p : SnapshotPendingProducers()) {
          if (p.range.Overlaps(*range)) {
            ++pending_overlaps;
          }
        }
        const uint32_t* ram =
            memory_->TranslatePhysical<const uint32_t*>(fetch_base);
        const uint32_t* buf = nullptr;
        if (shared_memory_) {
          __unsafe_unretained id<MTLBuffer> b = (__bridge id<MTLBuffer>)shared_memory_->GetCpuBuffer();
          if (b && b.storageMode != MTLStorageModePrivate && b.contents) {
            buf = reinterpret_cast<const uint32_t*>(
                static_cast<const uint8_t*>(b.contents) + fetch_base);
          }
        }
        XELOGW(
            "MetalMemexportVfetch draw={} fc={} base={:08X} size={} "
            "pending_overlaps={} ram={:08X} {:08X} {:08X} {:08X} "
            "buf={:08X} {:08X} {:08X} {:08X}",
            trace_draw_index_, fetch_constant, fetch_base,
            uint32_t(fetch.size) * 4, pending_overlaps, ram ? ram[0] : 0,
            ram ? ram[1] : 0, ram ? ram[2] : 0, ram ? ram[3] : 0,
            buf ? buf[0] : 0, buf ? buf[1] : 0, buf ? buf[2] : 0,
            buf ? buf[3] : 0);
      }
    }
  }
  // The guest index interval, computed once: the vertex request below and the
  // CPU index-read publish after it use the same bytes.
  std::optional<metal::GuestRange> index_dependency_range;
  if (index_buffer_info && index_buffer_info->guest_base && index_count) {
    uint32_t index_size_bytes =
        index_buffer_info->format == xenos::IndexFormat::kInt32 ? 4 : 2;
    index_dependency_range = metal::GuestRange::FromBounds(
        index_buffer_info->guest_base,
        uint64_t(index_buffer_info->guest_base) +
            uint64_t(index_count) * index_size_bytes);
  }
  // True only once the vertex query below has run with the index interval in
  // its request and selected no producer overlapping it (see the CPU
  // index-read publish).
  bool index_range_clear_of_producers = false;
  uint64_t index_clear_authority_sequence = 0;
  if (index_dependency_range) {
    vertex_dependency_ranges.Add(*index_dependency_range);
  }
  // extend-metal-rasterizing-memexport-producers task 2.4: same-frame consumer
  // ordering for the ONE consumer shape the existing vfetch/index request set
  // does not already cover. The gated tessellation route reads its
  // index/FACTOR stream directly from guest RAM at encode time, and its extent
  // is the HOST patch-stream extent (tess_pp.host_draw_vertex_count), not the
  // guest draw's index_count -- so the interval added above can under-cover it.
  // That stream is exactly what a rasterizing memexport producer writes
  // earlier in the same frame (VP: the geometry-emulated producer exports the
  // adaptive factor stream, the tessellated terrain draw consumes it two draws
  // later). Adding it here puts it through the SAME
  // QueryPendingProducerDependencies -> ResolvePendingProducerDependencies
  // barrier the depth-resolve writeback established, so convergence is proven
  // before the read or the draw fail-closed skips.
  //
  // Gated on XE_METAL_MEMEXPORT_RASTER: with the gate off nothing publishes
  // into these ranges, and keeping the request set byte-identical is what makes
  // the OFF arm bit-identical (an unconditional add would also start selecting
  // overlapping pending RESOLVES that the pre-change code never selected).
  bool memexport_raster_consumer_range = false;
  // Set when this draw's vertex or texture inputs were served by command
  // order against a pending memexport (kOrderAgainstGpuProducers): a routed
  // rasterizing producer in the SAME render encoder is not ordered by Metal's
  // hazard tracking, which works per encoder, so the draw needs an in-encoder
  // buffer barrier (see the encode below).
  bool ordered_against_memexport = false;
  auto note_memexport_ordering = [&](const metal::ConsumerDecision& decision) {
    if (decision.action !=
        metal::AuthorityAction::kOrderAgainstGpuProducers) {
      return;
    }
    for (const metal::PendingProducer& p : decision.selected) {
      if (p.state == metal::TransitState::kPendingMemexport) {
        ordered_against_memexport = true;
        return;
      }
    }
  };
  if (MetalMemexportRasterGateOn() && use_tessellation_emulation &&
      tess_pp.index_buffer_type ==
          PrimitiveProcessor::ProcessedIndexBufferType::kGuestDMA &&
      tess_pp.guest_index_base && tess_pp.host_draw_vertex_count) {
    // The HOST patch-stream extent, through the pure helper the L0 boundary
    // matrix pins (host > guest index_count is the under-covering case).
    //
    // KEPT DELIBERATELY THOUGH REDUNDANT ON ALL OBSERVED CONTENT (2026-08-02):
    // every VP tessellated draw has index_count == host_draw_vertex_count, so
    // the pre-existing guest-index interval already covers this stream —
    // measured by suppressing ONLY this mutation, which produced a
    // byte-identical image with zero stale skips. Retained for the host >
    // guest shape, which adaptive tessellation can produce because the host
    // patch stream is sized from host_draw_vertex_count rather than the guest
    // index count. Without it in that shape the read is uncovered and the
    // backstop below FAILS CLOSED — correct, but a dropped draw. With it the
    // barrier converges and the draw renders. One interval per tessellated
    // draw buys that.
    metal::MetalGuestStreamExtent tess_extent =
        metal::ComputeMetalIndexStreamExtent(
            tess_pp.guest_index_base, tess_pp.host_draw_vertex_count,
            tess_pp.host_index_format == xenos::IndexFormat::kInt32);
    auto tess_stream_range =
        tess_extent.valid
            ? metal::GuestRange::FromBaseLength(tess_extent.base,
                                                tess_extent.size)
            : std::nullopt;
    // Add the interval ONLY when the guest-index interval does not already
    // contain it. On today's VP content the two are byte-identical, so this
    // costs the request set nothing; the protection survives for the
    // host > guest expansion case, where containment fails and the interval is
    // the difference between a converged read and a fail-closed skip.
    const metal::MetalGuestStreamExtent guest_index_extent =
        (index_buffer_info && index_buffer_info->guest_base && index_count)
            ? metal::ComputeMetalIndexStreamExtent(
                  index_buffer_info->guest_base, index_count,
                  index_buffer_info->format == xenos::IndexFormat::kInt32)
            : metal::MetalGuestStreamExtent{};
    const bool already_covered =
        metal::MetalExtentContains(guest_index_extent, tess_extent);
    if (tess_stream_range && !already_covered) {
      vertex_dependency_ranges.Add(*tess_stream_range);
    }
    // The distinct fail-closed reason applies whenever the factor stream is
    // part of this consumer's request AT ALL -- whether it got there via the
    // guest-index interval or the addition above. The reason names the
    // investigation ("exported factors could not be proven converged"), not
    // which interval carried the range.
    memexport_raster_consumer_range =
        tess_stream_range != std::nullopt || already_covered;
  }
  vertex_dependency_ranges.Normalize();

  if (!vertex_dependency_ranges.empty() &&
      (!pending_writebacks_.empty() || !pending_memexports_.empty())) {
    // Vertex and index data are fetched from the shared buffer, so a pending
    // GPU-current resolve or memexport under the range only needs command
    // order, not a CPU wait-and-publish (the same Stage B ordering the texture
    // path declares; memexport output lands in the buffer at execution time).
    static const bool s_vertex_ordering = [] {
      const char* g = std::getenv("XE_METAL_GPU_ORDERING");
      return !(g && g[0] == '0' && !g[1]);
    }();
    // Persistent scratch: the request's two range vectors keep their
    // capacity across draws instead of being allocated and freed per draw
    // (operator new / free were 3-4% of the command-processor thread in GTA
    // IV and Burnout, 2026-10-17 samples).
    metal::ConsumerRequest& vertex_request = vertex_request_scratch_;
    vertex_request.resolve_ranges = vertex_dependency_ranges;
    vertex_request.memexport_ranges = vertex_dependency_ranges;
    vertex_request.access = metal::ConsumerAccess::kGuestRam;
    vertex_request.order_memexport_producers = false;
    // The host tessellation route reads its index/factor stream from guest RAM
    // on the CPU (TranslatePhysical at encode time), not from the shared
    // buffer, so command order alone leaves a routed rasterizing producer's
    // factors unpublished and the staleness backstop skips the draw. Viva
    // Pinata's adaptive terrain dropped every frame this way with
    // XE_METAL_MEMEXPORT_RASTER=1 (title-screen ground missing, 29 draws per
    // frame). Such a request keeps the RAM-domain wait-and-publish.
    if (s_vertex_ordering && !memexport_raster_consumer_range) {
      vertex_request.access = metal::ConsumerAccess::kSharedBuffer;
      vertex_request.order_memexport_producers = true;
    }
    const metal::ConsumerDecision& authority_decision =
        QueryPendingProducerDependencies(metal::ConsumerKind::kVertex,
                                         vertex_request);
    note_memexport_ordering(authority_decision);
    // Selection is by range overlap alone (plus the closure over older
    // records that overlap a selected one); the request's access mode only
    // changes the action. So when the index interval is in this request and
    // no selected record overlaps it, no pending record overlaps it at all,
    // and the CPU index-read publish below has nothing to find.
    if (index_dependency_range) {
      index_range_clear_of_producers = true;
      for (const metal::PendingProducer& p : authority_decision.selected) {
        if (p.range.Overlaps(*index_dependency_range)) {
          index_range_clear_of_producers = false;
          break;
        }
      }
      index_clear_authority_sequence = memory_authority_sequence_;
    }
    // Consumer-attribution diagnostic (XE_METAL_MEMEXPORT_LOG=1, default off,
    // log only): names the CONSUMING draw for every exported range this
    // vertex/index read depends on -- the evidence task 1.1 needs to decide
    // whether a producer's destination has a same-frame consumer at all.
    if (s_memexport_log) {
      for (const metal::PendingProducer& producer : authority_decision.selected) {
        if (producer.state != metal::TransitState::kPendingMemexport) {
          continue;
        }
        XELOGW(
            "MetalMemexportConsumer draw={} kind=vertex range={:08X}(+{}) "
            "producer_seq={} await={}",
            trace_draw_index_, producer.range.start(), producer.range.length(),
            producer.sequence, authority_decision.await ? 1 : 0);
      }
    }
    ProducerDependencyOutcome dependency_outcome =
        ResolvePendingProducerDependencies(authority_decision);
    if (!dependency_outcome.complete) {
      XELOGE(
          "MetalCommandProcessor: vertex dependency convergence retired {} "
          "of {} selected producers; skipping draw",
          dependency_outcome.drain.drained_records,
          authority_decision.selected.size());
      // Distinct reason when a routed rasterizing memexport range is part of
      // this consumer's request: "the exported factors could not be proven
      // converged before this read" is a different investigation from a
      // generic vertex-dependency drain failure.
      RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                     memexport_raster_consumer_range
                         ? "memexport-raster-consumer-drain"
                         : "vertex-dependency-drain");
      return false;
    }
  }

  // Guest index buffers the CPU reads. Unless the GPU index swap route is on
  // (discrete GPUs by default), every guest-DMA index buffer is byte-swapped
  // into the upload arena on THIS thread, from guest RAM through the physical
  // alias, which no lazy-publication read watch covers. The vertex request
  // above serves a pending memexport or GPU-resident resolve under the index
  // range by GPU command order only, so those indices came from whatever RAM
  // held before the producer's bytes were published. Traveller's Tales' LEGO
  // engine moves its vertex and index buffers around its pool with
  // vertex-shader memexport every frame (LEGO Pirates of the Caribbean's menu
  // ship, LEGO Marvel Super Heroes' characters and trucks): the draws that use
  // a buffer moved this frame read the pre-move bytes as indices and scattered
  // their triangles for a frame or several. Wait for and publish the producers
  // under the index range instead, as the tessellation route already does for
  // its CPU-read stream.
  //
  // Gate: when the vertex query above ran with the index interval in its
  // request, found no record overlapping it, and no producer has been
  // registered since, this query cannot select anything, so it is skipped.
  // Burnout Paradise keeps ~19 lazily published memexport records pending all
  // the time; running this query for each of its ~7,700 indexed draws a frame
  // cost 13% fps on an M1 Max for a publish that never fires there. Every other
  // case (the vertex query skipped, the fault injection that leaves the index
  // interval out of it, a record under the interval) takes the full query.
  if (index_dependency_range &&
      (!pending_writebacks_.empty() || !pending_memexports_.empty())) {
    // The same selection as the GPU index swap route below.
    const bool cpu_reads_indices = !discrete_mirror_;
    const bool gate_clear =
        index_range_clear_of_producers &&
        index_clear_authority_sequence == memory_authority_sequence_;
    if (cpu_reads_indices && !gate_clear) {
      const metal::GuestRange& index_range = *index_dependency_range;
      {
        // Persistent scratch, like vertex_request_scratch_: no per-draw
        // range-vector allocation.
        metal::ConsumerRequest& index_request = index_request_scratch_;
        index_request.resolve_ranges.Clear();
        index_request.resolve_ranges.Add(index_range);
        index_request.memexport_ranges.Clear();
        index_request.memexport_ranges.Add(index_range);
        index_request.access = metal::ConsumerAccess::kGuestRam;
        index_request.order_memexport_producers = false;
        const metal::ConsumerDecision& index_decision =
            QueryPendingProducerDependencies(metal::ConsumerKind::kVertex,
                                             index_request);
        if (!index_decision.selected.empty()) {
          ProducerDependencyOutcome index_outcome =
              ResolvePendingProducerDependencies(index_decision);
          if (!index_outcome.complete) {
            XELOGE(
                "MetalCommandProcessor: index dependency convergence "
                "retired {} of {} selected producers; skipping draw",
                index_outcome.drain.drained_records,
                index_decision.selected.size());
            RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                           "index-dependency-drain");
            return false;
          }
        }
      }
    }
  }

  // Revalidate each exact vfetch interval only after all selected producer
  // records have converged to RAM. This is still before
  // RenderTargetCache::Update and BeginFrameEncoder, so both CPU shader
  // interpretation and the consuming Metal draw see the same bytes.
  for (const VertexFetchDependency& dependency :
       vertex_fetch_dependencies) {
    bool vertex_range_ok;
    DrawSharedRange shared_range{uint32_t(dependency.range.start()),
                                 uint32_t(dependency.range.length())};
    if (!trace_writer_.is_open()) {
      MetalSharedMemory::VfetchRename rename;
      vertex_range_ok = shared_memory_->RequestVertexFetchRange(
          dependency.range.start(), dependency.range.length(), &rename);
      if (vertex_range_ok && rename.length) {
        draw_vfetch_renames_.push_back({dependency.fetch_constant,
                                        rename.guest_start, rename.length,
                                        rename.buffer_offset});
        shared_range = {rename.buffer_offset, rename.length};
      }
    } else {
      vertex_range_ok = shared_memory_->RequestConsumedRange(
          dependency.range.start(), dependency.range.length());
    }
    if (!vertex_range_ok) {
      XELOGE("MetalCommandProcessor: failed to validate vertex range "
             "{:08X}(+{})",
             dependency.range.start(), dependency.range.length());
      RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                     "vertex-range-validate");
      return false;
    }
    shared_range.submission = CurrentEncodingSubmission();
    draw_shared_ranges_.push_back(shared_range);
  }
  DrawTraceMilestone("after-vfetch");
  // Frame-trace recording: this backend reads guest indices directly from
  // RAM (not through shared memory), so record the range for replay. No-op
  // unless a trace file is open.
  if (index_buffer_info && index_buffer_info->guest_base && index_count) {
    uint32_t index_size_bytes =
        index_buffer_info->format == xenos::IndexFormat::kInt32 ? 4 : 2;
    trace_writer_.WriteMemoryRead(index_buffer_info->guest_base,
                                  size_t(index_count) * index_size_bytes);
  }
  d.ordered_against_memexport = ordered_against_memexport;
  return true;
}

bool MetalCommandProcessor::UpdateRenderTargets(
    bool is_rasterization_done, const Shader& vertex_shader,
    const Shader* pixel_shader, reg::RB_DEPTHCONTROL depth_control,
    uint32_t normalized_color_mask, int32_t window_offset_tiles) {
  RegisterFile& regs = *register_file_;
  draw_pass_start_ = {};
  draw_late_colors_ = nullptr;
  if (normalized_color_mask) {
    LearnLateColors(normalized_color_mask);
  }
  const uint32_t surface_info = regs[XE_GPU_REG_RB_SURFACE_INFO];
  const uint32_t depth_info = regs[XE_GPU_REG_RB_DEPTH_INFO];
  const LateColors* late_colors = nullptr;
  if (!normalized_color_mask &&
      (depth_control.z_enable || depth_control.stencil_enable) &&
      !(frame_open_ && pass_start_.surface_info == surface_info &&
        pass_start_.depth_info == depth_info)) {
    uint64_t signature = vertex_shader.ucode_data_hash() ^
                         (pixel_shader ? pixel_shader->ucode_data_hash() : 0) *
                             0xC2B2AE3D27D4EB4Full;
    auto mix = [&signature](uint32_t value) {
      signature = (signature ^ value) * 0x9E3779B97F4A7C15ull;
      signature ^= signature >> 29;
    };
    mix(surface_info);
    mix(depth_info);
    mix(depth_control.value);
    for (uint32_t index : reg::RB_COLOR_INFO::rt_register_indices) {
      mix(regs[index]);
    }
    draw_pass_start_.signature = signature;
    auto it = pass_late_colors_.find(signature);
    if (it != pass_late_colors_.end() && !it->second.cleared &&
        it->second.misses <= 2 + it->second.hits / 4) {
      late_colors = &it->second;
    }
  }
  draw_pass_start_.surface_info = surface_info;
  draw_pass_start_.depth_info = depth_info;
  if (!late_colors) {
    return render_target_cache_->Update(is_rasterization_done, depth_control,
                                        normalized_color_mask, vertex_shader,
                                        window_offset_tiles);
  }
  // The cache takes the targets from the registers.
  uint32_t color_info[xenos::kMaxColorRenderTargets];
  for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
    uint32_t& value = regs[reg::RB_COLOR_INFO::rt_register_indices[i]];
    color_info[i] = value;
    value = late_colors->color_info[i];
  }
  const bool updated = render_target_cache_->Update(
      is_rasterization_done, depth_control, late_colors->color_mask,
      vertex_shader, window_offset_tiles);
  for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
    regs[reg::RB_COLOR_INFO::rt_register_indices[i]] = color_info[i];
  }
  return updated;
}

void MetalCommandProcessor::LearnLateColors(uint32_t normalized_color_mask) {
  const PassStart pass = pass_start_;
  if (!pass.signature) {
    return;
  }
  pass_start_.signature = 0;
  const RegisterFile& regs = *register_file_;
  const bool late = normalized_color_mask &&
                    regs[XE_GPU_REG_RB_SURFACE_INFO] == pass.surface_info &&
                    regs[XE_GPU_REG_RB_DEPTH_INFO] == pass.depth_info;
  auto it = pass_late_colors_.find(pass.signature);
  if (!late) {
    if (it != pass_late_colors_.end()) {
      ++it->second.misses;
    }
    return;
  }
  LateColors colors;
  for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
    if (normalized_color_mask & (0xFu << (4 * i))) {
      colors.color_mask |= 0xFu << (4 * i);
      colors.color_info[i] = regs[reg::RB_COLOR_INFO::rt_register_indices[i]];
    }
  }
  if (it == pass_late_colors_.end()) {
    draw_late_colors_ =
        &pass_late_colors_.emplace(pass.signature, colors).first->second;
    return;
  }
  LateColors& learned = it->second;
  draw_late_colors_ = &learned;
  if (learned.color_mask == colors.color_mask &&
      !std::memcmp(learned.color_info, colors.color_info,
                   sizeof(colors.color_info))) {
    ++learned.hits;
    return;
  }
  colors.hits = learned.hits;
  colors.misses = learned.misses + 1;
  learned = colors;
}

bool MetalCommandProcessor::IssueDrawPrepareRenderTargetsAndPipeline(
    DrawContext& d) {
  const auto& regs = *register_file_;
  const auto prim_type = d.prim_type;
  MetalShader* const vertex_shader = d.vertex_shader;
  MetalShader* const pixel_shader = d.pixel_shader;
  const bool use_tessellation_emulation = d.use_tessellation_emulation;
  const auto& tess_pp = d.tess_pp;
  const auto geometry_type = d.geometry_type;
  const bool point_strip_route = d.point_strip_route;
  const bool rect_strip_route = d.rect_strip_route;
  const bool use_geometry_emulation = d.use_geometry_emulation;
  const uint32_t normalized_color_mask = d.normalized_color_mask;
  const auto& norm_depth = d.norm_depth;
  auto& depth_bound = d.depth_bound;
  auto& color_bound = d.color_bound;
  const bool memexport_draw = d.memexport_draw;
  const auto& memexport_ranges = d.memexport_ranges;
  const bool pixel_export_only = d.pixel_export_only;
  const bool zpd_count_only_draw = d.zpd_count_only_draw;
  // Base-class EDRAM ownership update: derives the RenderTargetKeys from the
  // registers, creates/accumulates the bound host RTs, and computes+executes
  // the ownership transfers this draw needs (stage 2 of the render chain).
  // Memexport-only draws touch no EDRAM: skip the update (the next normal
  // draw re-runs it) and the attachment checks below.
  // Predicated tiling (Canary e1f4a0d00): a whole-tile negative
  // PA_SC_WINDOW_OFFSET moves into the EDRAM bases so every tile rasterizes
  // at the same position as the full-surface depth prepass. The viewport,
  // scissor and PsParamGen then use window offset 0 (the shader adds the
  // offset back to PsParamGen). --window_offset_in_edram=false rolls back.
  const int32_t window_offset_tiles =
      (memexport_draw || pixel_export_only) ? 0
                     : render_target_cache_->GetWindowOffsetTiles(
                           regs, norm_depth, normalized_color_mask,
                           guest_swap_count());
  // A count-only ZPD draw rasterizes with no target of its own: the shared
  // cache then keeps the accumulated targets bound, as on D3D12 and Vulkan.
  if (!memexport_draw && !pixel_export_only &&
      !UpdateRenderTargets(color_bound || depth_bound || zpd_count_only_draw,
                           *vertex_shader, pixel_shader, norm_depth,
                           normalized_color_mask, window_offset_tiles)) {
    RecordDrawSkip(MetalDrawSkipReason::kResourceFailure, "rt-cache-update");
    return false;
  }
  // The truth of what's bound now comes from the accumulated RTs.
  uint64_t color_pixel_formats[xenos::kMaxColorRenderTargets] = {};
  bool have_color = false;
  for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
    color_pixel_formats[i] = uint64_t(MTLPixelFormatInvalid);
    if (!memexport_draw &&
        render_target_cache_->current_color_texture(
            i, &color_pixel_formats[i]) != nullptr) {
      have_color = true;
    }
  }
  depth_bound = !memexport_draw && kDepthEnabled &&
                render_target_cache_->current_depth_texture() != nullptr;
  if (!have_color && !depth_bound && !memexport_draw && !pixel_export_only) {
    RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect,
                   zpd_count_only_draw ? "zpd-count-no-targets"
                                       : "no-bound-targets");
    return false;
  }

  uint64_t raw_color_pixel_formats[xenos::kMaxColorRenderTargets];
  std::memcpy(raw_color_pixel_formats, color_pixel_formats,
              sizeof(raw_color_pixel_formats));

  // Helper to refresh fetch_static_info_ for any dirty slots in `fetch_mask`,
  // bumping fetch_static_info_gen_ ONLY when a slot's sign/scale/bias metadata
  // actually changed (not on ordinary texture base-address swaps).
  auto refresh_fetch_static_info = [&](uint32_t fetch_mask) {
    uint32_t unknown = fetch_mask & ~fetch_plain_known_mask_;
    uint32_t slot;
    while (xe::bit_scan_forward(unknown, &slot)) {
      unknown = xe::clear_lowest_bit(unknown);
      const auto f = regs.GetTextureFetch(slot);
      Shader::FetchStaticInfo next_info{};
      next_info.swizzled_signs = texture_util::SwizzleSigns(f);
      next_info.integer_scale_bits =
          texture_util::IntegerScaleBits(f, next_info.swizzled_signs);
      if (texture_util::CanFormatHoldInfinity(f.format)) {
        next_info.integer_scale_bits |= texture_util::kIntegerScaleNonfiniteBit;
      }
      if (cvars::dxbc_implicit_lod) {
        next_info.integer_scale_bits |=
            SnapMipsBit(f, next_info.integer_scale_bits);
        if (f.grad_exp_adjust_h != 0 || f.grad_exp_adjust_v != 0) {
          next_info.integer_scale_bits |=
              texture_util::kIntegerScaleGradExpBiasBit;
        }
        if (f.lod_bias != 0) {
          next_info.integer_scale_bits |=
              texture_util::kIntegerScaleLodBiasBit;
        }
      }
      next_info.exp_adjust = int8_t(f.exp_adjust);
      Shader::FetchStaticInfo& info = fetch_static_info_[slot];
      const uint32_t slot_bit = 1u << slot;
      if (!(fetch_static_info_ever_valid_ & slot_bit) ||
          info.swizzled_signs != next_info.swizzled_signs ||
          info.integer_scale_bits != next_info.integer_scale_bits ||
          info.exp_adjust != next_info.exp_adjust) {
        info = next_info;
        fetch_static_info_ever_valid_ |= slot_bit;
        ++fetch_static_info_gen_;
      }
      bool plain = true;
      for (uint32_t c = 0; c < 4; ++c) {
        const uint32_t sign = (info.swizzled_signs >> (c * 2)) & 3;
        if (sign == uint32_t(xenos::TextureSign::kUnsignedBiased) ||
            sign == uint32_t(xenos::TextureSign::kGamma)) {
          plain = false;
        }
      }
      fetch_plain_mask_ = plain ? (fetch_plain_mask_ | slot_bit)
                                : (fetch_plain_mask_ & ~slot_bit);
      const bool static_unsigned =
          info.swizzled_signs == 0 && info.exp_adjust == 0 &&
          (info.integer_scale_bits & ((1u << 26) - 1)) == 0;
      fetch_static_unsigned_mask_ =
          static_unsigned ? (fetch_static_unsigned_mask_ | slot_bit)
                          : (fetch_static_unsigned_mask_ & ~slot_bit);
      fetch_plain_known_mask_ |= slot_bit;
    }
  };
  if (pixel_shader) {
    refresh_fetch_static_info(pixel_shader->GetTextureBindingsFetchMask());
  }

  static const bool s_early_hint_draws_env =
      std::getenv("XE_METAL_EARLY_HINT_DRAWS") != nullptr;
  const uint32_t current_raster_samples =
      (memexport_draw || pixel_export_only)
          ? 1u
          : render_target_cache_->current_raster_sample_count();
  if (pipeline_fast_.valid && !memexport_draw &&
      !pixel_export_only && !use_geometry_emulation &&
      !use_tessellation_emulation && !zpd_count_only_draw &&
      !trace_writer_.is_open() && !trace_playback_context() &&
      !s_early_hint_draws_env && frame_open_ &&
      pipeline_fast_.draw_state_reg_gen == draw_state_reg_gen_ &&
      pipeline_fast_.fetch_static_info_gen == fetch_static_info_gen_ &&
      pipeline_fast_.vertex_shader == vertex_shader &&
      pipeline_fast_.pixel_shader == pixel_shader &&
      pipeline_fast_.prim_type == prim_type &&
      pipeline_fast_.point_strip_route == point_strip_route &&
      pipeline_fast_.rect_strip_route == rect_strip_route &&
      pipeline_fast_.normalized_color_mask == normalized_color_mask &&
      pipeline_fast_.norm_depth_value == norm_depth.value &&
      pipeline_fast_.depth_bound == depth_bound &&
      pipeline_fast_.have_color == have_color &&
      pipeline_fast_.memexport_ranges_empty == memexport_ranges.empty() &&
      pipeline_fast_.raster_sample_count == current_raster_samples &&
      pipeline_fast_.encoder_attachment_key == encoder_attachment_key_ &&
      pipeline_fast_.encoder_bound_attachments == encoder_bound_attachments_ &&
      std::memcmp(pipeline_fast_.raw_color_pixel_formats,
                  raw_color_pixel_formats,
                  sizeof(raw_color_pixel_formats)) == 0) {
    pending_pass_signature_ = pipeline_fast_.pending_pass_signature;
    d.window_offset_tiles = window_offset_tiles;
    std::memcpy(d.color_pixel_formats, pipeline_fast_.out_color_pixel_formats,
                sizeof(d.color_pixel_formats));
    d.have_color = have_color;
    d.ps_param_gen_pos = pipeline_fast_.ps_param_gen_pos;
    d.interpolator_mask = pipeline_fast_.interpolator_mask;
    d.ps_translation = static_cast<MetalShader::MetalTranslation*>(
        pipeline_fast_.ps_translation);
    d.pipeline = pipeline_fast_.pipeline;
    d.dummy_depth = pipeline_fast_.dummy_depth;
    d.pipeline_depth_format = pipeline_fast_.pipeline_depth_format;
    std::memcpy(d.blend_controls, pipeline_fast_.blend_controls,
                sizeof(d.blend_controls));
    d.pass_bound = pipeline_fast_.pass_bound;
    d.deferred_pipeline.reset();
    d.gs_vertex_size = 0;
    d.gs_max_input_primitives = 0;
    d.pipeline_raster_state = pipeline_fast_.pipeline_raster_state;
    d.apply_host_depth_polygon_offset =
        pipeline_fast_.apply_host_depth_polygon_offset;
    d.host_depth_polygon_offset = pipeline_fast_.host_depth_polygon_offset;
    return true;
  }

  // Translate to MTLFunctions (cached per modification).
  auto sq_program_cntl = regs.Get<reg::SQ_PROGRAM_CNTL>();

  // Interpolator mask + PsParamGen destination: which VS-output interpolators
  // (texcoords etc.) the PS consumes, and whether the PS needs the
  // auto-generated pixel-position/point-coord register. This MUST be threaded
  // into BOTH shader modifications and MUST match between them, or the DXBC
  // translator wires VS outputs to PS inputs wrong -> scrambled/scaled texcoords
  // (the splash quad sampled only a sub-rect of its texture = the on-screen
  // zoom). Mirrors the D3D12 backend's UpdateBindings path exactly.
  uint32_t ps_param_gen_pos = UINT32_MAX;
  uint32_t interpolator_mask =
      pixel_shader ? (vertex_shader->writes_interpolators() &
                      pixel_shader->GetInterpolatorInputMask(
                          sq_program_cntl, regs.Get<reg::SQ_CONTEXT_MISC>(),
                          ps_param_gen_pos))
                   : 0;
  // metal_unwritten_interpolators: a VS that writes no interpolators with a PS
  // that reads some (RE5's second shadow-cascade clear runs the bound alpha
  // kill PS, which at zero kills the whole clear) gets the PS's inputs wired
  // and filled with 0.5 by the VS. Only position-only VSes: every real read
  // in the 2026-10-13 census (interp-census-20261013) was one.
  bool fill_unwritten_interpolators = false;
  if (pixel_shader && !vertex_shader->writes_interpolators() &&
      UnwrittenInterpolatorFillEnabled()) {
    uint32_t ps_inputs = pixel_shader->GetInterpolatorInputMask(
        sq_program_cntl, regs.Get<reg::SQ_CONTEXT_MISC>(), ps_param_gen_pos);
    if (ps_inputs) {
      interpolator_mask = ps_inputs;
      fill_unwritten_interpolators = true;
    }
  }

  // Tessellated draws translate the guest VS as the DOMAIN shader the shared
  // processor chose (ProcessingResult::host_vertex_shader_type — task 4.1
  // consumes it, never re-derives); everything else stays kVertex.
  DxbcShaderTranslator::Modification vs_mod_decoded(
      pipeline_cache_->shader_translator()->GetDefaultVertexShaderModification(
          vertex_shader->GetDynamicAddressableRegisterCount(
              sq_program_cntl.vs_num_reg),
          use_tessellation_emulation ? tess_pp.host_vertex_shader_type
          : point_strip_route
              ? Shader::HostVertexShaderType::kPointListAsTriangleStrip
          : rect_strip_route
              ? (prim_type == xenos::PrimitiveType::kRectangleList
                     ? Shader::HostVertexShaderType::
                           kRectangleListAsTriangleStrip
                     : Shader::HostVertexShaderType::kLineListAsTriangleStrip)
              : Shader::HostVertexShaderType::kVertex));
  vs_mod_decoded.vertex.interpolator_mask = interpolator_mask;
  vs_mod_decoded.vertex.fill_unwritten_interpolators =
      fill_unwritten_interpolators ? 1 : 0;
  // Host tessellation route: the guest VS is translated as a VERTEX shader
  // that reads its domain registers from the host-generated record stream
  // (dxbc_shader_translator.h Modification::vertex.domain_as_vertex).
  vs_mod_decoded.vertex.domain_as_vertex = use_tessellation_emulation ? 1 : 0;
  {
    auto pa_cl_clip_cntl = regs.Get<reg::PA_CL_CLIP_CNTL>();
    uint32_t user_clip_planes =
        pa_cl_clip_cntl.clip_disable ? 0 : pa_cl_clip_cntl.ucp_ena;
    vs_mod_decoded.vertex.user_clip_plane_count =
        xe::bit_count(user_clip_planes);
    vs_mod_decoded.vertex.user_clip_plane_cull =
        uint32_t(user_clip_planes && pa_cl_clip_cntl.ucp_cull_only_ena);
    vs_mod_decoded.vertex.vertex_kill_and = uint32_t(
        (vertex_shader->writes_point_size_edge_flag_kill_vertex() & 0b100) &&
        !pa_cl_clip_cntl.vtx_kill_or);
    // Metal has no cull distances: emit AND-mode vertex kill and cull-only
    // user clip planes as clip distances (geometry path culls in its shader).
    vs_mod_decoded.vertex.cull_distances_as_clip =
        uint32_t(!use_geometry_emulation &&
                 vs_mod_decoded.GetVertexCullDistanceCount() != 0);
    // XEPSIZE feeds the geometry-emulation mesh stage only; the vertex-shader
    // point expansion consumes the size inside the vertex shader and writes
    // the sprite coordinates the pixel shader's point PsParamGen reads.
    vs_mod_decoded.vertex.output_point_size = uint32_t(
        (vertex_shader->writes_point_size_edge_flag_kill_vertex() & 0b001) &&
        !point_strip_route &&
        regs.Get<reg::VGT_DRAW_INITIATOR>().prim_type ==
            xenos::PrimitiveType::kPointList);
    vs_mod_decoded.vertex.output_point_coordinates = uint32_t(
        point_strip_route && ps_param_gen_pos < xenos::kMaxInterpolators);
  }
  uint64_t vs_mod = vs_mod_decoded.value;
  auto* vs_translation = static_cast<MetalShader::MetalTranslation*>(
      vertex_shader->GetOrCreateTranslation(vs_mod));
  // Background pipelines (metal_async_pipelines): the pipeline step below
  // translates, on a worker when the draw may use a stand-in or hand its
  // pipeline to the encoder thread when that replays the draws, so the pass's
  // other new pipelines are queued meanwhile. Not for traces or geometry
  // emulation. A memexport-only draw may not use a stand-in.
  const bool can_defer =
      encode_stream_->mode() == MetalEncodeStream::Mode::kThreaded;
  const bool async_pipelines = MetalPipelineCache::AsyncPipelinesEnabled() &&
                               !trace_writer_.is_open() &&
                               !trace_playback_context() &&
                               !use_geometry_emulation &&
                               (!memexport_draw || can_defer);
  if (!async_pipelines && !pipeline_cache_->TranslateShader(*vs_translation)) {
    RecordDrawSkip(MetalDrawSkipReason::kTranslationFailure, "vs-translate");
    return false;
  }
  MetalShader::MetalTranslation* ps_translation = nullptr;
  uint64_t ps_mod_value = 0;
  if (pixel_shader) {
    DxbcShaderTranslator::Modification ps_mod_decoded(
        pipeline_cache_->shader_translator()->GetDefaultPixelShaderModification(
            pixel_shader->GetDynamicAddressableRegisterCount(
                sq_program_cntl.ps_num_reg)));
    ps_mod_decoded.pixel.interpolator_mask = interpolator_mask;
    // Plain-unsigned fetch variant: certify, from the bound fetch constants,
    // that no sampled component is signed, biased or gamma, so the translator
    // omits the per-component decode switch after every fetch (a third of Far
    // Cry 3's fragment time). The shader's sampled fetch constants, as a bit
    // mask (cached on the shader); fetch_static_info_ was refreshed above.
    const uint32_t fetch_mask = pixel_shader->GetTextureBindingsFetchMask();
    const uint32_t plain_mask = fetch_mask & fetch_plain_mask_;
    const uint32_t static_mask = fetch_mask & fetch_static_unsigned_mask_;
    uint32_t pattern = 0;
    if (fetch_mask) {
      if (last_ps_fetch_pattern_shader_ == pixel_shader &&
          last_ps_fetch_pattern_mask_ == fetch_mask &&
          last_ps_fetch_pattern_gen_ == fetch_static_info_gen_) {
        pattern = last_ps_fetch_pattern_result_;
      } else {
        pattern = static_cast<MetalShader*>(pixel_shader)
                      ->FindOrAddFetchPatternActive(fetch_mask,
                                                    fetch_static_info_);
        last_ps_fetch_pattern_shader_ = pixel_shader;
        last_ps_fetch_pattern_mask_ = fetch_mask;
        last_ps_fetch_pattern_gen_ = fetch_static_info_gen_;
        last_ps_fetch_pattern_result_ = pattern;
      }
    }
    ps_mod_decoded.pixel.fetch_plain_pattern = pattern;
    static uint64_t s_ps_draws = 0, s_pattern_draws = 0, s_fetch_bits = 0,
                    s_plain_bits = 0, s_static_bits = 0, s_table_full = 0;
    ++s_ps_draws;
    s_fetch_bits += xe::bit_count(fetch_mask);
    if (pattern) {
      ++s_pattern_draws;
      s_plain_bits += xe::bit_count(plain_mask);
      s_static_bits += xe::bit_count(static_mask);
    } else if (fetch_mask) {
      ++s_table_full;
    }
    if ((s_ps_draws & 65535) == 0) {
      XELOGI(
          "MetalFetchSpecialize ps draws={} with-pattern={} ({:.1f}%) "
          "plain fetches {}/{} ({:.1f}%) static-unsigned {} ({:.1f}%) "
          "table-full={}",
          s_ps_draws, s_pattern_draws,
          100.0 * double(s_pattern_draws) / double(s_ps_draws),
          s_plain_bits, s_fetch_bits,
          s_fetch_bits ? 100.0 * double(s_plain_bits) / double(s_fetch_bits)
                       : 0.0,
          s_static_bits,
          s_fetch_bits ? 100.0 * double(s_static_bits) / double(s_fetch_bits)
                       : 0.0,
          s_table_full);
    }
    ps_mod_decoded.pixel.interpolators_centroid =
        interpolator_mask &
        ~xenos::GetInterpolatorSamplingPattern(
            regs.Get<reg::RB_SURFACE_INFO>().msaa_samples,
            regs.Get<reg::SQ_CONTEXT_MISC>().sc_sample_cntl,
            regs.Get<reg::SQ_INTERPOLATOR_CNTL>().sampling_pattern);
    if (ps_param_gen_pos < xenos::kMaxInterpolators) {
      ps_mod_decoded.pixel.param_gen_enable = 1;
      ps_mod_decoded.pixel.param_gen_interpolator = ps_param_gen_pos;
      ps_mod_decoded.pixel.param_gen_point =
          uint32_t(regs.Get<reg::VGT_DRAW_INITIATOR>().prim_type ==
                   xenos::PrimitiveType::kPointList);
    }
    // RT0 MIN/MAX blend with a source factor (as D3D12's pipeline cache): the
    // Xbox 360 applies blend factors to MIN/MAX but Metal, like D3D12,
    // ignores them, so with SrcAlpha / One the pixel shader premultiplies its
    // RT0 output by source alpha. kOne (no premultiply) otherwise; a zeroed
    // modification would mean kZero, forcing RT0 to black.
    ps_mod_decoded.pixel.rt0_blend_rgb_factor_for_premult =
        xenos::BlendFactor::kOne;
    ps_mod_decoded.pixel.rt0_blend_a_factor_for_premult =
        xenos::BlendFactor::kOne;
    if (pixel_shader->writes_color_target(0)) {
      auto blend_control = regs.Get<reg::RB_BLENDCONTROL>(
          reg::RB_BLENDCONTROL::rt_register_indices[0]);
      if ((blend_control.color_comb_fcn == xenos::BlendOp::kMin ||
           blend_control.color_comb_fcn == xenos::BlendOp::kMax) &&
          blend_control.color_srcblend == xenos::BlendFactor::kSrcAlpha &&
          blend_control.color_destblend == xenos::BlendFactor::kOne) {
        ps_mod_decoded.pixel.rt0_blend_rgb_factor_for_premult =
            xenos::BlendFactor::kSrcAlpha;
      }
      if ((blend_control.alpha_comb_fcn == xenos::BlendOp::kMin ||
           blend_control.alpha_comb_fcn == xenos::BlendOp::kMax) &&
          blend_control.alpha_srcblend == xenos::BlendFactor::kSrcAlpha &&
          blend_control.alpha_destblend == xenos::BlendFactor::kOne) {
        ps_mod_decoded.pixel.rt0_blend_a_factor_for_premult =
            xenos::BlendFactor::kSrcAlpha;
      }
    }
    // Stage A (implement-metal-depth-semantics): float24 depth invariance,
    // engaged only when a 20e4 (kD24FS8) depth target is actually
    // bound, so kD24S8 titles get zero new pipeline permutations. MSC
    // acceptance of both modes proven by task 1.1
    // (xenia-gpu-metal-float24-conformance); early-Z survival of the truncating
    // form is measured, not assumed (task 2.4).
    static const bool s_early_hint = [] {
      const char* value = std::getenv("XE_METAL_EARLY_HINT");
      return !value || std::strcmp(value, "0") != 0;
    }();
    // Diagnostic (XE_METAL_EARLY_HINT_DRAWS=<first>-<last>): the hint only
    // inside the draw range (as XE_METAL_DRAW_TRACE counts).
    static const std::pair<int64_t, int64_t> s_early_hint_draws = [] {
      const char* v = std::getenv("XE_METAL_EARLY_HINT_DRAWS");
      if (!v) {
        return std::pair<int64_t, int64_t>(INT64_MIN, INT64_MAX);
      }
      char* end;
      int64_t first = strtoll(v, &end, 10);
      int64_t last = *end == '-' ? strtoll(end + 1, nullptr, 10) : first;
      return std::pair<int64_t, int64_t>(first, last);
    }();
    const bool early_hint_in_range =
        int64_t(trace_draw_index_) - 1 >= s_early_hint_draws.first &&
        int64_t(trace_draw_index_) - 1 <= s_early_hint_draws.second;
    // Which early-hint draws keep the alpha test code, so that the function
    // has a discard and is shaded per triangle (the modification's
    // early_hint_keep_alpha_test): blended draws by default.
    // XE_METAL_EARLY_HINT_PER_PRIMITIVE=all: every hinted draw; =none: no
    // draw (as before 2026-11-10); =nohint: no hint for blended draws.
    enum class EarlyHintPerPrimitive { kBlended, kAll, kNone, kNoHint };
    static const EarlyHintPerPrimitive s_early_hint_per_primitive = [] {
      const char* value = std::getenv("XE_METAL_EARLY_HINT_PER_PRIMITIVE");
      if (!value) {
        return EarlyHintPerPrimitive::kBlended;
      }
      if (!std::strcmp(value, "all")) {
        return EarlyHintPerPrimitive::kAll;
      }
      if (!std::strcmp(value, "none")) {
        return EarlyHintPerPrimitive::kNone;
      }
      if (!std::strcmp(value, "nohint")) {
        return EarlyHintPerPrimitive::kNoHint;
      }
      return EarlyHintPerPrimitive::kBlended;
    }();
    // A colour target the draw writes with anything but a plain replace.
    bool early_hint_blended = false;
    for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
      if (!((normalized_color_mask >> (i * 4)) & 0xFu)) {
        continue;
      }
      auto blend = regs.Get<reg::RB_BLENDCONTROL>(
          reg::RB_BLENDCONTROL::rt_register_indices[i]);
      if (blend.color_srcblend != xenos::BlendFactor::kOne ||
          blend.color_destblend != xenos::BlendFactor::kZero ||
          blend.color_comb_fcn != xenos::BlendOp::kAdd ||
          blend.alpha_srcblend != xenos::BlendFactor::kOne ||
          blend.alpha_destblend != xenos::BlendFactor::kZero ||
          blend.alpha_comb_fcn != xenos::BlendOp::kAdd) {
        early_hint_blended = true;
        break;
      }
    }
    static const bool s_f24_ps = cvars::depth_float24_convert_in_pixel_shader;
    const bool primitive_polygonal_ps = draw_util::IsPrimitivePolygonal(regs);
    const auto depth_fmt_ps = regs.Get<reg::RB_DEPTH_INFO>().depth_format;
    draw_util::HostDepthPolygonOffset host_depth_polygon_offset{};
    // Metal always uses Depth32Float_Stencil8 (no native D24Unorm or
    // VK_EXT_depth_bias_control), so kD24S8 constant depth bias shrinks with
    // depth exponent in fixed-function setDepthBias (Canary 7247cf881), and
    // coplanar kD24FS8 decals (UE3 / Gears of War, #48) shrink 32x-512x at
    // reversed-Z depths (Canary cde5d85ec). Route those draws to shader depth.
    const bool apply_host_depth_polygon_offset =
        depth_bound && !pixel_shader->writes_depth() &&
        draw_util::GetHostDepthPolygonOffsetIfNeeded(
            regs, primitive_polygonal_ps, norm_depth, normalized_color_mask,
            depth_fmt_ps == xenos::DepthRenderTargetFormat::kD24S8,
            host_depth_polygon_offset);
    d.apply_host_depth_polygon_offset = apply_host_depth_polygon_offset;
    d.host_depth_polygon_offset = host_depth_polygon_offset;

    if (s_f24_ps && depth_bound &&
        depth_fmt_ps == xenos::DepthRenderTargetFormat::kD24FS8) {
      const bool round_mode = cvars::depth_float24_round;
      if (apply_host_depth_polygon_offset) {
        ps_mod_decoded.pixel.depth_stencil_mode =
            round_mode ? DxbcShaderTranslator::Modification::DepthStencilMode::
                             kFloat24RoundingPolygonOffset
                       : DxbcShaderTranslator::Modification::DepthStencilMode::
                             kFloat24TruncatingPolygonOffset;
      } else {
        ps_mod_decoded.pixel.depth_stencil_mode =
            round_mode ? DxbcShaderTranslator::Modification::DepthStencilMode::
                             kFloat24Rounding
                       : DxbcShaderTranslator::Modification::DepthStencilMode::
                             kFloat24Truncating;
      }
      // One-shot engagement evidence for headless/live A/B: without this, a
      // pixel-identical run cannot distinguish "engaged and invariant" from
      // "gate never fired".
      static bool s_f24_logged = false;
      if (!s_f24_logged) {
        s_f24_logged = true;
        XELOGI("MetalF24: engaged mode={} at draw {}",
               round_mode ? "round" : "trunc", trace_draw_index_);
      }
    } else if (apply_host_depth_polygon_offset) {
      ps_mod_decoded.pixel.depth_stencil_mode =
          DxbcShaderTranslator::Modification::DepthStencilMode::kPolygonOffset;
    } else if (depth_bound && pixel_shader->writes_depth() &&
               depth_fmt_ps == xenos::DepthRenderTargetFormat::kD24S8 &&
               norm_depth.z_enable &&
               (norm_depth.zfunc == xenos::CompareFunction::kLessEqual ||
                norm_depth.zfunc == xenos::CompareFunction::kGreater)) {
      ps_mod_decoded.pixel.depth_stencil_mode = DxbcShaderTranslator::
          Modification::DepthStencilMode::kUnorm24Threshold;
    } else if (s_early_hint && early_hint_in_range &&
               !(early_hint_blended && s_early_hint_per_primitive ==
                                           EarlyHintPerPrimitive::kNoHint) &&
               pixel_shader->implicit_early_z_write_allowed() &&
               (!pixel_shader->writes_color_target(0) ||
                !draw_util::DoesCoverageDependOnAlpha(
                    regs.Get<reg::RB_COLORCONTROL>()))) {
      // The D3D12 rule (d3d12/pipeline_cache.cc): no kill, depth write,
      // memexport or alpha-dependent coverage -> [earlydepthstencil], and the
      // translator drops the dynamic alpha test and alpha-to-coverage code
      // (a static discard and an SV_Coverage write in every colour-writing
      // shader otherwise, which keeps Apple's hidden-surface removal and
      // early depth off for the whole draw). Default on; XE_METAL_EARLY_HINT=0
      // disables it. It moves 4x-MSAA blend results by +-1 LSB on silhouettes
      // (RDR 8111 draw 104: blended 8888 samples round differently once the
      // function stops writing [[sample_mask]]). M4 2026-10-22: Mafia II
      // 80.8 -> 102.7 fps, GTA IV 50.5 -> 52.9, 47-title sweep unchanged
      // otherwise.
      ps_mod_decoded.pixel.depth_stencil_mode =
          DxbcShaderTranslator::Modification::DepthStencilMode::kEarlyHint;
      // Blended draws keep the alpha test code: a function without a
      // discard is shaded once per pixel across the draw's triangles on
      // Apple GPUs, which gave RDR's hair cards (alpha blended, 2x MSAA)
      // the wrong mip level and alpha where cards meet (2026-11-10).
      ps_mod_decoded.pixel.early_hint_keep_alpha_test =
          s_early_hint_per_primitive == EarlyHintPerPrimitive::kAll ||
          (early_hint_blended &&
           s_early_hint_per_primitive == EarlyHintPerPrimitive::kBlended);
    }
    uint64_t ps_mod = ps_mod_decoded.value;
    ps_mod_value = ps_mod;
    ps_translation = static_cast<MetalShader::MetalTranslation*>(
        pixel_shader->GetOrCreateTranslation(ps_mod));
    if (!async_pipelines && !pipeline_cache_->TranslateShader(*ps_translation)) {
      ps_translation = nullptr;
    }
  }

  void* pipeline;
  // Attach a scratch throwaway depth target when the PS exports depth with no
  // depth target bound (or for pixel-export-only draws).
  bool dummy_depth =
      pixel_export_only ||
      (pixel_shader && pixel_shader->writes_depth() &&
       !(kDepthEnabled && depth_bound));
  uint64_t pipeline_depth_format =
      ((kDepthEnabled && depth_bound) || dummy_depth)
          ? MetalRenderTargetCache::kDepthFormat
          : uint64_t(MTLPixelFormatInvalid);
  uint32_t blend_controls[xenos::kMaxColorRenderTargets] = {};
  for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
    blend_controls[i] =
        regs.Get<reg::RB_BLENDCONTROL>(
                reg::RB_BLENDCONTROL::rt_register_indices[i])
            .value;
  }
  // D2 (reduce-metal-draw-pass-traffic, metal_pass_attachment_use.h): the
  // attachments present in the accumulated set, the subset this draw can
  // touch, and the set its pass binds (the open same-key pass's set when it
  // covers the draw, else the union: hysteresis splits once per transition).
  // The pipeline declares exactly the bound set, as it declares the present
  // set under the legacy policy (unwritten targets keep a zero write mask).
  uint32_t pass_present = 0;
  for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
    if (color_pixel_formats[i] != uint64_t(MTLPixelFormatInvalid)) {
      pass_present |= metal::MetalPassColorAttachmentBit(i);
    }
  }
  if (kDepthEnabled && depth_bound) {
    pass_present |= metal::kMetalPassAttachmentDepthStencil;
  }
  uint32_t pass_bound = pass_present;
  if (PassAttachmentsByUseEnabled() && !memexport_draw && !pixel_export_only) {
    metal::MetalPassAttachmentUse use = metal::GetMetalPassAttachmentUse(
        norm_depth, normalized_color_mask, blend_controls,
        regs[XE_GPU_REG_RB_STENCILREFMASK],
        regs[XE_GPU_REG_RB_STENCILREFMASK_BF],
        pixel_shader && pixel_shader->writes_depth());
    uint32_t used = use.used();
    if (used & metal::kMetalPassAttachmentStencil) {
      // The combined Depth32Float_Stencil8 texture binds its stencil plane
      // only alongside its depth plane.
      used |= metal::kMetalPassAttachmentDepth;
    }
    used &= pass_present;
    if (used) {
      const uint64_t key = PassAttachmentKey(dummy_depth, false);
      const bool same_key_open = frame_open_ && encoder_attachment_key_ == key;
      // Pass signature: the open pass's when this draw joins it, else the key
      // mixed with this (first) draw's shader pair.
      uint64_t signature = same_key_open ? encoder_pass_signature_ : key;
      if (!same_key_open) {
        signature ^= (vertex_shader ? vertex_shader->ucode_data_hash() : 0) *
                     0x9E3779B97F4A7C15ull;
        signature ^= (pixel_shader ? pixel_shader->ucode_data_hash() : 0) *
                     0xC2B2AE3D27D4EB4Full;
      }
      pending_pass_signature_ = signature;
      uint32_t* learned = pass_learned_use_.Find(signature);
      if (learned) {
        *learned |= used;
        used = *learned & pass_present;
      } else {
        pass_learned_use_.Insert(signature, used, false);
      }
      // A draw that touches nothing present keeps the legacy set (a pass needs
      // an attachment; the census counts how often this happens).
      metal::MetalPassBindingDecision decision = metal::DecideMetalPassBinding(
          pass_present, used, same_key_open, encoder_bound_attachments_);
      pass_bound = decision.bound;
    } else if (zpd_count_only_draw && frame_open_ &&
               encoder_attachment_key_ ==
                   PassAttachmentKey(dummy_depth, false) &&
               (encoder_bound_attachments_ & pass_present)) {
      // A count-only ZPD draw touches no attachment: join the open pass with
      // the set it already binds rather than splitting it for the legacy set.
      pass_bound = encoder_bound_attachments_ & pass_present;
    }
    for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
      if (!(pass_bound & metal::MetalPassColorAttachmentBit(i))) {
        color_pixel_formats[i] = uint64_t(MTLPixelFormatInvalid);
      }
    }
    if (!(pass_bound & metal::kMetalPassAttachmentDepth)) {
      if (!dummy_depth) {
        pipeline_depth_format = uint64_t(MTLPixelFormatInvalid);
      }
    } else if (!(pass_bound & metal::kMetalPassAttachmentStencil)) {
      pipeline_depth_format |= MetalPipelineCache::kDepthWithoutStencilBit;
    }
  }
  // A deferred pipeline request (metal_async_pipelines): `pipeline` points at
  // it and the encoder thread resolves it.
  std::shared_ptr<void> deferred_pipeline;
  // Geometry-emulation config (VS output size + GS max input primitives per mesh
  // threadgroup), filled by the geometry pipeline and passed to the draw call.
  uint32_t gs_vertex_size = 0;
  uint32_t gs_max_input_primitives = 0;
  // The pipeline sample count must exactly match the selected raster working
  // views. The default and sample-only gates remain single-sample; task 4.1's
  // strict raster gate selects the common real 2x/4x attachment count.
  MetalPipelineRasterState pipeline_raster_state =
      GetMetalPipelineRasterState(
          (memexport_draw || pixel_export_only)
              ? 1u
              : render_target_cache_->current_raster_sample_count(),
          regs.Get<reg::RB_COLORCONTROL>());
  if (memexport_draw) {
    // Vertex-only, rasterization disabled, zero attachments.
    pipeline = pipeline_cache_->GetOrCreateMemexportPipelineState(
        vs_translation, async_pipelines ? &deferred_pipeline : nullptr);
  } else if (use_geometry_emulation) {
    DrawTraceMilestone("before-geometry-pipeline");
    pipeline = pipeline_cache_->GetOrCreateGeometryPipelineState(
        vs_translation, ps_translation, geometry_type,
        DxbcShaderTranslator::Modification(vs_mod),
        DxbcShaderTranslator::Modification(ps_mod_value), color_pixel_formats,
        pipeline_depth_format, pipeline_raster_state.pipeline_key(),
        blend_controls,
        normalized_color_mask,
        &gs_vertex_size, &gs_max_input_primitives);
  } else if (async_pipelines) {
    // A stand-in (skipping the draw until the real pipeline exists) is only
    // harmless in a pass redrawn every frame: not for a render target drawn
    // only now (a one-off render to a texture), a small one (generated data)
    // or a draw with memory exports (Xenia Edge de8e60601).
    const bool target_recurring =
        render_target_cache_->TrackLastUpdateDrawTarget(uint64_t(swap_count_) +
                                                        1);
    const bool target_small =
        render_target_cache_->IsLastUpdateDrawTargetSmall();
    const bool stand_in_allowed =
        target_recurring && !target_small && memexport_ranges.empty();
    const bool may_defer = can_defer && !stand_in_allowed;
    MetalShader::MetalTranslation* ps_used = nullptr;
    double waited_ms = 0.0;
    const MetalPipelineCache::AsyncPipelineStatus status =
        pipeline_cache_->GetRenderPipelineStateAsync(
            vs_translation, ps_translation, color_pixel_formats,
            pipeline_depth_format, pipeline_raster_state.pipeline_key(),
            blend_controls, normalized_color_mask, stand_in_allowed, may_defer,
            &pipeline, &ps_used, &deferred_pipeline,
            stand_in_allowed ? nullptr : &waited_ms);
    if (status == MetalPipelineCache::AsyncPipelineStatus::kDeferred) {
      pipeline = deferred_pipeline.get();
    }
    if (!stand_in_allowed && waited_ms > 1.0) {
      // Why draws waited (attribution, logged every 900 swaps): only waits
      // over 1 ms count, which is a build or a queued build finishing.
      const int why = !memexport_ranges.empty() ? 2
                      : target_small            ? 1
                                                : 0;
      ++async_wait_counts_[why];
      async_wait_ms_[why] += waited_ms;
    }
    if (swap_count_ != async_wait_logged_swap_ && swap_count_ % 900 == 0 &&
        (async_wait_counts_[0] | async_wait_counts_[1] |
         async_wait_counts_[2])) {
      async_wait_logged_swap_ = swap_count_;
      XELOGI(
          "MetalAsyncPipelines swap#{}: draws that waited: target not "
          "recurring {} ({:.0f} ms), small target {} ({:.0f} ms), memexport "
          "{} ({:.0f} ms)",
          swap_count_, async_wait_counts_[0], async_wait_ms_[0],
          async_wait_counts_[1], async_wait_ms_[1], async_wait_counts_[2],
          async_wait_ms_[2]);
    }
    if (status == MetalPipelineCache::AsyncPipelineStatus::kPending) {
      GetMetalShaderBuildCensus().async_skips.fetch_add(
          1, std::memory_order_relaxed);
      RecordDrawSkip(MetalDrawSkipReason::kAsyncPipelinePending,
                     "async-pipeline-pending");
      return false;
    }
    if (!deferred_pipeline && !vs_translation->has_metal_function()) {
      RecordDrawSkip(MetalDrawSkipReason::kTranslationFailure, "vs-translate");
      return false;
    }
    ps_translation = ps_used;
  } else {
    pipeline = pipeline_cache_->GetOrCreateRenderPipelineState(
        vs_translation, ps_translation, color_pixel_formats,
        pipeline_depth_format, pipeline_raster_state.pipeline_key(),
        blend_controls,
        normalized_color_mask);
  }
  if (!pipeline) {
    DrawTraceMilestone("before-encode-geometry");
  if (use_geometry_emulation) {
      ++geo_pipeline_fail_count_;
    }
    static std::unordered_set<uint64_t> s_null_pipeline_ps;
    if (pixel_shader &&
        s_null_pipeline_ps.insert(pixel_shader->ucode_data_hash()).second &&
        s_null_pipeline_ps.size() <= 16) {
      XELOGW("MetalCommandProcessor: NULL PIPELINE skip ps={:016X} fmt={:X}",
             pixel_shader->ucode_data_hash(), color_pixel_formats[0]);
    }
    RecordDrawSkip(MetalDrawSkipReason::kPipelineFailure, "pipeline-null");
    return false;
  }

  d.window_offset_tiles = window_offset_tiles;
  std::memcpy(d.color_pixel_formats, color_pixel_formats,
              sizeof(d.color_pixel_formats));
  d.have_color = have_color;
  d.ps_param_gen_pos = ps_param_gen_pos;
  d.interpolator_mask = interpolator_mask;
  d.ps_translation = ps_translation;
  d.pipeline = pipeline;
  d.dummy_depth = dummy_depth;
  d.pipeline_depth_format = pipeline_depth_format;
  std::memcpy(d.blend_controls, blend_controls, sizeof(d.blend_controls));
  d.pass_bound = pass_bound;
  d.deferred_pipeline = std::move(deferred_pipeline);
  d.gs_vertex_size = gs_vertex_size;
  d.gs_max_input_primitives = gs_max_input_primitives;
  d.pipeline_raster_state = pipeline_raster_state;
  if (!d.deferred_pipeline && !memexport_draw &&
      !pixel_export_only && !use_geometry_emulation &&
      !use_tessellation_emulation && !zpd_count_only_draw &&
      !trace_writer_.is_open() && !trace_playback_context() &&
      !s_early_hint_draws_env && frame_open_) {
    pipeline_fast_.valid = true;
    pipeline_fast_.draw_state_reg_gen = draw_state_reg_gen_;
    pipeline_fast_.fetch_static_info_gen = fetch_static_info_gen_;
    pipeline_fast_.vertex_shader = vertex_shader;
    pipeline_fast_.pixel_shader = pixel_shader;
    pipeline_fast_.prim_type = prim_type;
    pipeline_fast_.point_strip_route = point_strip_route;
    pipeline_fast_.rect_strip_route = rect_strip_route;
    pipeline_fast_.normalized_color_mask = normalized_color_mask;
    pipeline_fast_.norm_depth_value = norm_depth.value;
    pipeline_fast_.depth_bound = depth_bound;
    pipeline_fast_.have_color = have_color;
    pipeline_fast_.memexport_ranges_empty = memexport_ranges.empty();
    std::memcpy(pipeline_fast_.raw_color_pixel_formats, raw_color_pixel_formats,
                sizeof(raw_color_pixel_formats));
    pipeline_fast_.raster_sample_count = current_raster_samples;
    pipeline_fast_.encoder_attachment_key = encoder_attachment_key_;
    pipeline_fast_.encoder_bound_attachments = encoder_bound_attachments_;
    pipeline_fast_.window_offset_tiles = window_offset_tiles;
    std::memcpy(pipeline_fast_.out_color_pixel_formats, color_pixel_formats,
                sizeof(color_pixel_formats));
    pipeline_fast_.ps_param_gen_pos = ps_param_gen_pos;
    pipeline_fast_.interpolator_mask = interpolator_mask;
    pipeline_fast_.ps_translation = ps_translation;
    pipeline_fast_.pipeline = pipeline;
    pipeline_fast_.dummy_depth = dummy_depth;
    pipeline_fast_.pipeline_depth_format = pipeline_depth_format;
    std::memcpy(pipeline_fast_.blend_controls, blend_controls,
                sizeof(blend_controls));
    pipeline_fast_.pass_bound = pass_bound;
    pipeline_fast_.pending_pass_signature = pending_pass_signature_;
    pipeline_fast_.pipeline_raster_state = pipeline_raster_state;
    pipeline_fast_.apply_host_depth_polygon_offset =
        d.apply_host_depth_polygon_offset;
    pipeline_fast_.host_depth_polygon_offset = d.host_depth_polygon_offset;
  } else {
    pipeline_fast_.valid = false;
  }
  return true;
}

void MetalCommandProcessor::SyncPendingProducer1MbMask() {
  if (pending_producer_mask_seq_ == memory_authority_sequence_ &&
      pending_producer_mask_wb_ == pending_writebacks_.size() &&
      pending_producer_mask_me_ == pending_memexports_.size()) {
    return;
  }
  std::memset(pending_producer_1mb_mask_, 0,
              sizeof(pending_producer_1mb_mask_));
  auto mark_range = [&](uint32_t addr, uint32_t length) {
    if (!length) {
      return;
    }
    const uint32_t first = addr >> 20;
    if (first >= 512u) {
      return;
    }
    const uint64_t end_addr = uint64_t(addr) + uint64_t(length) - 1u;
    const uint32_t last = uint32_t(std::min<uint64_t>(end_addr >> 20, 511u));
    const uint32_t w0 = first >> 6;
    const uint32_t w1 = last >> 6;
    const uint64_t lo = ~uint64_t(0) << (first & 63u);
    const uint64_t hi = ~uint64_t(0) >> (63u - (last & 63u));
    if (w0 == w1) {
      pending_producer_1mb_mask_[w0] |= lo & hi;
    } else {
      pending_producer_1mb_mask_[w0] |= lo;
      for (uint32_t w = w0 + 1u; w < w1; ++w) {
        pending_producer_1mb_mask_[w] = ~uint64_t(0);
      }
      pending_producer_1mb_mask_[w1] |= hi;
    }
  };
  for (const PendingWriteback& p : pending_writebacks_) {
    mark_range(p.guest_addr, p.range_bytes());
  }
  for (const PendingMemexport& p : pending_memexports_) {
    mark_range(p.base_address, p.size_bytes);
  }
  pending_producer_mask_seq_ = memory_authority_sequence_;
  pending_producer_mask_wb_ = pending_writebacks_.size();
  pending_producer_mask_me_ = pending_memexports_.size();
}

bool MetalCommandProcessor::FetchOverlapsPendingProducer1MbMask(
    const xenos::xe_gpu_texture_fetch_t& fetch) const {
  if (!IsTextureFetchConstantServable(
          fetch.type, cvars::gpu_allow_invalid_fetch_constants)) {
    return false;
  }
  // Conservative exact fast test for plain 2D textures (99%+ of bindings).
  // Non-2D or stacked/cube/3D textures return true to fall through to exact
  // TexDependencyMemo + GetGuestTextureLayout.
  if (fetch.dimension != xenos::DataDimension::k2DOrStacked ||
      fetch.size_2d.stack_depth != 0) {
    return true;
  }
  const FormatInfo* fi = FormatInfo::Get(fetch.format);
  if (!fi || !fi->bits_per_pixel) {
    return true;
  }
  auto range_hits = [&](uint32_t addr, uint64_t bytes) -> bool {
    if (!addr || !bytes) {
      return false;
    }
    const uint32_t first = addr >> 20;
    if (first >= 512u) {
      return false;
    }
    const uint64_t end_addr = uint64_t(addr) + bytes - 1u;
    const uint32_t last = uint32_t(std::min<uint64_t>(end_addr >> 20, 511u));
    const uint32_t w0 = first >> 6;
    const uint32_t w1 = last >> 6;
    const uint64_t lo = ~uint64_t(0) << (first & 63u);
    const uint64_t hi = ~uint64_t(0) >> (63u - (last & 63u));
    if (w0 == w1) {
      return (pending_producer_1mb_mask_[w0] & (lo & hi)) != 0;
    }
    if ((pending_producer_1mb_mask_[w0] & lo) != 0) {
      return true;
    }
    for (uint32_t w = w0 + 1u; w < w1; ++w) {
      if (pending_producer_1mb_mask_[w] != 0) {
        return true;
      }
    }
    return (pending_producer_1mb_mask_[w1] & hi) != 0;
  };
  const uint32_t w =
      std::max(uint32_t(fetch.size_2d.width) + 1u, uint32_t(fetch.pitch) << 5);
  const uint32_t h = uint32_t(fetch.size_2d.height) + 1u;
  const uint64_t w_al = (uint64_t(w) + 127u) & ~uint64_t(127u);
  const uint64_t h_al = (uint64_t(h) + 127u) & ~uint64_t(127u);
  const uint64_t base_bytes =
      ((w_al * h_al * uint64_t(fi->bits_per_pixel)) >> 3) + 65536u;
  const uint32_t base_addr = uint32_t(fetch.base_address) << 12;
  if (range_hits(base_addr, base_bytes)) {
    return true;
  }
  if (fetch.mip_address && fetch.mip_max_level > 0) {
    const uint32_t mip_addr = uint32_t(fetch.mip_address) << 12;
    if (range_hits(mip_addr, base_bytes + 262144u)) {
      return true;
    }
  }
  return false;
}

bool MetalCommandProcessor::IssueDrawRouteTextures(DrawContext& d) {
  const auto& regs = *register_file_;
  MetalShader* const vertex_shader = d.vertex_shader;
  MetalShader* const pixel_shader = d.pixel_shader;
  auto& ordered_against_memexport = d.ordered_against_memexport;
  static const bool s_memexport_log =
      std::getenv("XE_METAL_MEMEXPORT_LOG") != nullptr;
  auto note_memexport_ordering = [&](const metal::ConsumerDecision& decision) {
    if (decision.action !=
        metal::AuthorityAction::kOrderAgainstGpuProducers) {
      return;
    }
    for (const metal::PendingProducer& p : decision.selected) {
      if (p.state == metal::TransitState::kPendingMemexport) {
        ordered_against_memexport = true;
        return;
      }
    }
  };
  draw_gpu_ordering_active_ = false;
  // See TexDependencyMemo in the header (checked against the full block: 0
  // wrong hits of ~80M across Burnout, JC2, RDR, Sonic, Gears 3, VP, Judgment,
  // FEAR and GTA IV).
  bool tex_dep_memo_hit = false;
  uint64_t tex_dep_memo_hash = 0;
  uint32_t tex_dep_key_buf[5 + 32 * 6];
  uint32_t tex_dep_key_len = 0;
  uint32_t tex_dep_bound_mask = 0;
  if (!pending_writebacks_.empty() || !pending_memexports_.empty()) {
    TexDependencyMemo& memo = tex_dependency_memo_;
    const uint64_t epoch = texture_cache_ ? texture_cache_->registry_epoch() : 0;
    const bool trace_open = trace_writer_.is_open();
    if (memo.sequence != memory_authority_sequence_ ||
        memo.registry_epoch != epoch ||
        memo.writebacks != pending_writebacks_.size() ||
        memo.memexports != pending_memexports_.size() ||
        memo.trace_open != trace_open) {
      if (!memo.Empty()) {
        memo.Clear();
        ++memo.clears;
      } else {
        memo.last_hit_valid = false;
      }
      memo.sequence = memory_authority_sequence_;
      memo.registry_epoch = epoch;
      memo.writebacks = pending_writebacks_.size();
      memo.memexports = pending_memexports_.size();
      memo.trace_open = trace_open;
    }
    uint32_t bound_mask = 0;
    if (vertex_shader) {
      bound_mask |= vertex_shader->GetPostTranslationTextureFetchMask();
    }
    if (pixel_shader) {
      bound_mask |= pixel_shader->GetPostTranslationTextureFetchMask();
    }
    tex_dep_bound_mask = bound_mask;
    if (memo.last_hit_valid &&
        memo.last_vs == vertex_shader && memo.last_ps == pixel_shader &&
        (tex_dep_dirty_fetch_mask_ & bound_mask) == 0) {
      tex_dep_memo_hit = true;
      ++memo.hits;
    } else {
      SyncPendingProducer1MbMask();
      bool any_overlap = false;
      for (uint32_t m = bound_mask; m;) {
        const uint32_t slot = uint32_t(__builtin_ctz(m));
        m &= m - 1u;
        if (FetchOverlapsPendingProducer1MbMask(regs.GetTextureFetch(slot))) {
          any_overlap = true;
          break;
        }
      }
      if (!any_overlap) {
        tex_dep_memo_hit = true;
        ++memo.hits;
        memo.last_vs = vertex_shader;
        memo.last_ps = pixel_shader;
        memo.last_hit_valid = true;
        tex_dep_dirty_fetch_mask_ &= ~bound_mask;
      }
    }
    if (!tex_dep_memo_hit) {
      const uint64_t vs_bits = uint64_t(uintptr_t(vertex_shader));
      const uint64_t ps_bits = uint64_t(uintptr_t(pixel_shader));
      tex_dep_key_buf[0] = uint32_t(vs_bits);
      tex_dep_key_buf[1] = uint32_t(vs_bits >> 32);
      tex_dep_key_buf[2] = uint32_t(ps_bits);
      tex_dep_key_buf[3] = uint32_t(ps_bits >> 32);
      tex_dep_key_buf[4] = bound_mask;
      uint64_t h0 = vs_bits ^ UINT64_C(0x9E3779B97F4A7C15);
      uint64_t h1 = ps_bits ^ (uint64_t(bound_mask) * UINT64_C(0xBF58476D1CE4E5B9));
      uint32_t klen = 5;
      for (uint32_t m = bound_mask; m;) {
        const uint32_t slot = uint32_t(__builtin_ctz(m));
        m &= m - 1;
        const uint32_t* w = &register_file_->values
            [XE_GPU_REG_SHADER_CONSTANT_FETCH_00_0 + slot * 6];
        std::memcpy(tex_dep_key_buf + klen, w, 6 * sizeof(uint32_t));
        uint64_t q0, q1, q2;
        std::memcpy(&q0, w, 8);
        std::memcpy(&q1, w + 2, 8);
        std::memcpy(&q2, w + 4, 8);
        h0 = (h0 ^ q0) * UINT64_C(0x9E3779B97F4A7C15);
        h1 = (h1 ^ q1) * UINT64_C(0xBF58476D1CE4E5B9);
        h0 = (h0 ^ q2) * UINT64_C(0x94D049BB133111EB);
        klen += 6;
      }
      tex_dep_key_len = klen;
      uint64_t hash = h0 ^ (h1 * UINT64_C(0x94D049BB133111EB));
      hash ^= hash >> 30;
      hash *= UINT64_C(0xBF58476D1CE4E5B9);
      hash ^= hash >> 27;
      tex_dep_memo_hash = hash;
      tex_dep_memo_hit = memo.Contains(hash, tex_dep_key_buf, klen);
      if (tex_dep_memo_hit) {
        ++memo.hits;
        memo.last_vs = vertex_shader;
        memo.last_ps = pixel_shader;
        memo.last_hit_valid = true;
        tex_dep_dirty_fetch_mask_ &= ~bound_mask;
      } else {
        ++memo.misses;
      }
    }
    if (((memo.hits + memo.misses) & 0xFFFFF) == 0) {
      XELOGI(
          "MetalTexDepMemo hits={} misses={} ({:.1f}% hit) inserts={} "
          "clears={}",
          memo.hits, memo.misses,
          100.0 * double(memo.hits) / double(memo.hits + memo.misses),
          memo.inserts, memo.clears);
    }
  }
  if ((!pending_writebacks_.empty() || !pending_memexports_.empty()) &&
      !tex_dep_memo_hit) {
  DrawTraceMilestone("after-tex-ranges");
    // Stage B endgame (reopen 4.1): true while every fetch that contributed
    // a resolve range is provably served by the shared-cache load route
    // (reads the shared buffer). Any legacy-served or ineligible fetch
    // clears it, and the request then keeps guest-RAM access semantics.
    bool texture_resolve_consumers_buffer_read = true;
    static const bool s_gpu_ordering = [] {
      // DEFAULT ON since the 2026-08-29 counted gate (with
      // XE_METAL_GPU_RESOLVE); exact-0 rollback, like the other promoted
      // flags. The blocker census below stays an explicit =1 opt-in.
      const char* v = std::getenv("XE_METAL_GPU_ORDERING");
      return !(v && v[0] == '0' && !v[1]);
    }();
    // Per-fetch overlap gate (probe #2's lesson): only a fetch whose ranges
    // actually overlap a pending GPU-current record constrains the access
    // declaration. Innocent co-bound material textures (the 65M blocked DXT
    // fetches) read ranges no GPU-current producer owns; the ordering path's
    // safety only needs RAM readers kept off GPU-current ranges, which
    // DecideConsumer's all-selected-gpu-current rule composes with this
    // per-fetch check to guarantee. Index-backed (exact): the queue walk per
    // binding was 21 ms of a 66 ms frame on Red Dead gameplay (2026-10-05).
    auto overlaps_pending_gpu_current =
        [&](const std::optional<metal::GuestRange>& r) {
          if (!r) {
            return false;
          }
          return IndexRangeOverlapsProducers(r->start(), r->end(),
                                             /*gpu_current_writebacks=*/true,
                                             /*memexports=*/false);
        };
    auto overlaps_pending_memexport =
        [&](const std::optional<metal::GuestRange>& r) {
          if (!r) {
            return false;
          }
          return IndexRangeOverlapsProducers(r->start(), r->end(),
                                             /*gpu_current_writebacks=*/false,
                                             /*memexports=*/true);
        };
    // Memexport ordering is safe only while every consumer of a pending
    // memexport range reads the shared buffer. A bridge-served fetch reads a
    // SNAPSHOT the memexport bytes never reach, and a legacy RAM fetch reads
    // guest RAM the export has not converged to — either one forces the
    // historical wait-and-drain for this draw.
    bool memexport_order_safe = true;
    auto collect_texture_ranges = [&](MetalShader* shader,
                                      metal::ConsumerRequest& request) {
      if (!shader) return;
      for (const auto& binding : shader->GetTextureBindingsAfterTranslation()) {
        auto f = regs.GetTextureFetch(binding.fetch_constant);
        uint32_t fbase = f.base_address << 12;
        if (!fbase) continue;
        // DEAD SIGN BINDING: the translator declares an unsigned and a signed
        // binding per fetch and samples each component through the one its sign
        // selects, so a binding whose signedness no component uses is never
        // sampled (the serve path never loads it either). It must not veto GPU
        // ordering: Tomb Raider's 640x360 k_16_16_16_16 velocity buffer
        // (signs=1111) made its draw a RAM consumer through the unsigned
        // binding alone, 11 commits + ~11 ms GPU wait a frame.
        auto is_signed_sign = [](xenos::TextureSign s) {
          return s == xenos::TextureSign::kSigned;
        };
        uint32_t signed_components =
            uint32_t(is_signed_sign(f.sign_x)) +
            uint32_t(is_signed_sign(f.sign_y)) +
            uint32_t(is_signed_sign(f.sign_z)) +
            uint32_t(is_signed_sign(f.sign_w));
        if (binding.is_signed ? signed_components == 0
                              : signed_components == 4) {
          continue;
        }

        metal::FetchGuestRanges rng = ComputeFetchGuestRanges(f);
        auto base_range =
            metal::GuestRange::FromBounds(rng.base_begin, rng.base_end);
        auto mip_range =
            metal::GuestRange::FromBounds(rng.mip_begin, rng.mip_end);

        // Every RAM-backed fetch can depend on memexport. A bridge-served
        // resolve is already GPU-ordered, while memexport at the same address
        // still needs convergence because the bridge does not contain it.
        request.memexport_ranges.Add(base_range);
        if (rng.mip_end > rng.mip_begin) {
          request.memexport_ranges.Add(mip_range);
        }
        bool bridge_served =
            texture_cache_ &&
            texture_cache_->BridgeServes(fbase, f.size_2d.width + 1,
                                          f.size_2d.height + 1,
                                          uint32_t(f.pitch) << 5);
        if (bridge_served && s_gpu_ordering &&
            (overlaps_pending_memexport(base_range) ||
             (rng.mip_end > rng.mip_begin &&
              overlaps_pending_memexport(mip_range)))) {
          // Snapshot serving cannot observe buffer-resident memexport bytes.
          memexport_order_safe = false;
        }
        if (!bridge_served) {
          request.resolve_ranges.Add(base_range);
          if (rng.mip_end > rng.mip_begin) {
            request.resolve_ranges.Add(mip_range);
          }
          // Stage B endgame (reopen 4.1): decide whether THIS fetch reads
          // the shared buffer — the exact predicate the C1T-R mask uses
          // below (M2: prep and serve cannot disagree), re-derived here
          // because the dependency decision precedes the mask computation.
          // A fetch that overlaps NO pending GPU-current record AND no
          // pending memexport is innocent and constrains nothing.
          bool touches_gc =
              overlaps_pending_gpu_current(base_range) ||
              (rng.mip_end > rng.mip_begin &&
               overlaps_pending_gpu_current(mip_range));
          bool touches_me =
              overlaps_pending_memexport(base_range) ||
              (rng.mip_end > rng.mip_begin &&
               overlaps_pending_memexport(mip_range));
          if (s_gpu_ordering && !touches_gc && !touches_me) {
            continue;
          }
          bool fetch_buffer_read =
              shared_texture_cache_ && !trace_writer_.is_open() &&
              binding.fetch_constant < xenos::kTextureFetchConstantCount &&
              IsTextureFetchConstantServable(
                  f.type, cvars::gpu_allow_invalid_fetch_constants);
          bool strict_eligible = false;
          ResolvedFetchService fetch_service =
              ResolvedFetchService::kRamContent;
          if (fetch_buffer_read) {
            uint32_t fw = fetch_width_serve(f);
            uint32_t fh = fetch_height_serve(f);
            uint32_t fp = fetch_pitch_serve(f);
            strict_eligible =
                SharedRouteEligible(f, binding.is_signed, fw, fh, fp, nullptr);
            fetch_service =
                texture_cache_->ClassifyFetchService(f, binding.is_signed);
            fetch_buffer_read =
                (strict_eligible &&
                 RouteServiceOk(fetch_service)) ||
                // Served GPU-side from the registered snapshot: reads neither
                // guest RAM nor the shared buffer, so it neither needs the
                // drain nor vetoes ordering for the fetches that do.
                fetch_service == ResolvedFetchService::kExactCoverSnapshot ||
                fetch_service == ResolvedFetchService::kBridgeSnapshot ||
                // Draw resolution scaling: the scaled-cover snapshot is the
                // same never-reads-RAM service as exact cover; before
                // 2026-10-03 it was missing here, so at 2x2 every scaled- cover
                // fetch over a pending resolve forced a CPU wait (JC2: 5
                // blocking waits, ~50 ms, per frame; GPU idle ~19%).
                (fetch_service == ResolvedFetchService::kScaledCoverSnapshot);
            if (touches_me &&
                (fetch_service == ResolvedFetchService::kExactCoverSnapshot ||
                 fetch_service == ResolvedFetchService::kScaledCoverSnapshot ||
                 fetch_service == ResolvedFetchService::kBridgeSnapshot)) {
              // Snapshot serving cannot observe buffer-resident memexport
              // bytes (the same veto the bridge-served branch applies): keep
              // the memexport producers on the wait-and-drain path. Found by
              // Viva Pinata at 2x2 rendering black once scaled-cover fetches
              // were ordered on the GPU.
              memexport_order_safe = false;
            }
          }
          if (!fetch_buffer_read) {
            texture_resolve_consumers_buffer_read = false;
            // Name the precise failing condition, bounded (reopen census).
            static uint32_t s_blocker_detail_logs = 0;
            static const uint32_t s_blocker_detail_cap = 24u;
            if (s_gpu_ordering && s_blocker_detail_logs < s_blocker_detail_cap) {
              ++s_blocker_detail_logs;
              XELOGI(
                  "MetalGpuOrderingBlockDetail draw={} base={:08X} fmt={} "
                  "signed={} type={} cache={} writer={} strict={} svc={} "
                  "signs={}{}{}{} mips={}-{} tiled={} pitch={} dim={} "
                  "stacked={} {}x{}",
                  trace_draw_index_, f.base_address << 12,
                  uint32_t(f.format), binding.is_signed ? 1 : 0,
                  uint32_t(f.type), shared_texture_cache_ != nullptr,
                  trace_writer_.is_open() ? 1 : 0, strict_eligible,
                  uint32_t(fetch_service), uint32_t(f.sign_x),
                  uint32_t(f.sign_y), uint32_t(f.sign_z), uint32_t(f.sign_w),
                  f.mip_min_level, f.mip_max_level, uint32_t(f.tiled),
                  uint32_t(f.pitch), uint32_t(f.dimension),
                  uint32_t(f.stacked), f.size_2d.width + 1,
                  f.size_2d.height + 1);
            }
            // Blocker census (reopen 4.2 probe follow-up): WHAT blocks the
            // ordering path on real corridors. Key = guest format, the serve
            // classification, and the strict-eligibility verdict. Only under
            // the diagnostic flag; bounded map, periodic dump.
            static const bool s_ord_census = [] {
              const char* v = std::getenv("XE_METAL_GPU_ORDERING");
              return v && v[0] == '1' && !v[1];
            }();
            if (s_ord_census) {
              static std::map<uint32_t, uint64_t> s_blockers;
              static uint64_t s_blocked_fetches = 0;
              uint32_t key = (uint32_t(f.format) << 8) |
                             (uint32_t(fetch_service) << 1) |
                             uint32_t(strict_eligible);
              if (s_blockers.size() < 256) {
                ++s_blockers[key];
              }
              if ((++s_blocked_fetches & 0xFFFFF) == 1 &&
                  s_blocked_fetches > 1) {
                std::string top;
                std::vector<std::pair<uint64_t, uint32_t>> ranked;
                for (const auto& kv : s_blockers) {
                  ranked.emplace_back(kv.second, kv.first);
                }
                std::sort(ranked.rbegin(), ranked.rend());
                for (size_t r = 0; r < ranked.size() && r < 6; ++r) {
                  top += fmt::format(" fmt={} svc={} strict={} n={}",
                                     ranked[r].second >> 8,
                                     (ranked[r].second >> 1) & 0x7F,
                                     ranked[r].second & 1, ranked[r].first);
                }
                XELOGI("MetalGpuOrderingBlockers total={}:{}",
                       s_blocked_fetches, top);
              }
            }
          }
        }
      }
    };
    // Persistent scratch (see vertex_request_scratch_).
    metal::ConsumerRequest& texture_request = texture_request_scratch_;
    texture_request.resolve_ranges.Clear();
    texture_request.memexport_ranges.Clear();
    texture_request.access = metal::ConsumerAccess::kGuestRam;
    texture_request.order_memexport_producers = false;
    collect_texture_ranges(pixel_shader, texture_request);
    collect_texture_ranges(vertex_shader, texture_request);
    // Stage B endgame (reopen 4.1, XE_METAL_GPU_ORDERING=1, default OFF):
    // declare shared-buffer access when EVERY fetch that contributed a
    // resolve range will actually be served by the shared-cache load route,
    // which reads the shared buffer on the GPU timeline. With the
    // straddling-page fix the pages of a pending GPU-current record stay
    // valid+gpu_written, so the route's PrepareEligible uploads nothing and
    // the load shader reads the producing dispatch's bytes under command-
    // buffer ordering — no completion wait needed. DecideConsumer stays the
    // sole authority: it takes the ordering path only when ALL selected
    // producers are GPU-current; any legacy-served fetch, memexport
    // producer, or predecessor-chain record falls back to the boundary.
    if (s_gpu_ordering && !texture_request.resolve_ranges.ranges().empty()) {
      static uint32_t s_ord_eligible = 0, s_ord_blocked = 0;
      if (texture_resolve_consumers_buffer_read) {
        texture_request.access = metal::ConsumerAccess::kSharedBuffer;
        // Memexport products are buffer-resident at execution time exactly
        // like GPU-current resolves (see ConsumerRequest); a shared-buffer
        // reader orders against them instead of waiting — but only while no
        // snapshot-served fetch in this draw overlaps a pending export.
        texture_request.order_memexport_producers = memexport_order_safe;
        ++s_ord_eligible;
      } else {
        ++s_ord_blocked;
      }
      const uint32_t total = s_ord_eligible + s_ord_blocked;
      if ((total & 0xFFFFu) == 1) {
        XELOGI("MetalGpuOrdering: buffer-read declared={} blocked={}",
               s_ord_eligible, s_ord_blocked);
      }
    }
    const metal::ConsumerDecision& authority_decision =
        QueryPendingProducerDependencies(metal::ConsumerKind::kTexture,
                                         texture_request);
    DrawTraceMilestone("after-tex-query");
    // Boundary-taker census (attribution follow-up): the seam data shows the
    // corridor's texture boundaries are memexport-only selections on draws
    // whose access was NEVER declared (resolve ranges empty or blocked).
    // Name those draws' fetches: for each boundary-taking decision at
    // guest-RAM access, log the pending-overlapping fetches' format/serve/
    // eligibility so the widening step is data-named.
    // Widened 2026-09-27: every boundary-taking texture decision (either
    // access mode) is named, so the per-frame texture wait is attributable.
    if (s_gpu_ordering && !authority_decision.selected.empty() &&
        authority_decision.action !=
            metal::AuthorityAction::kOrderAgainstGpuProducers) {
      static uint32_t s_taker_logs = 0;
      static uint32_t s_taker_total = 0;
      // The first 64 takers name the boot period; afterwards every 512th is
      // sampled so the steady-state scene's takers are attributable too.
      if (s_taker_logs < 64 || (++s_taker_total & 511) == 0) {
        std::string fetches;
        auto census_fetches = [&](MetalShader* shader) {
          if (!shader) return;
          for (const auto& binding :
               shader->GetTextureBindingsAfterTranslation()) {
            auto f = regs.GetTextureFetch(binding.fetch_constant);
            if (!(f.base_address << 12)) continue;
            metal::FetchGuestRanges rng = ComputeFetchGuestRanges(f);
            auto br = metal::GuestRange::FromBounds(rng.base_begin,
                                                    rng.base_end);
            bool gc = overlaps_pending_gpu_current(br);
            bool me = overlaps_pending_memexport(br);
            if (!gc && !me) continue;
            bool bridge = texture_cache_ &&
                          texture_cache_->BridgeServes(f.base_address << 12,
                                                       f.size_2d.width + 1,
                                                       f.size_2d.height + 1,
                                                       uint32_t(f.pitch) << 5);
            uint32_t fw = fetch_width_serve(f), fh = fetch_height_serve(f);
            uint32_t fp = f.pitch ? (uint32_t(f.pitch) << 5)
                                  : ((fw + 31u) & ~31u);
            bool strict = SharedRouteEligible(f, false, fw, fh, fp, nullptr);
            ResolvedFetchService svc =
                texture_cache_
                    ? texture_cache_->ClassifyFetchService(f,
                                                           binding.is_signed)
                    : ResolvedFetchService::kRamContent;
            fetches += fmt::format(
                " [base={:08X} fmt={} {}x{} gc={} me={} bridge={} strict={} "
                "svc={} signed={} type={}]",
                f.base_address << 12, uint32_t(f.format), fw, fh, gc, me,
                bridge, strict, uint32_t(svc), binding.is_signed ? 1 : 0,
                uint32_t(f.type));
          }
        };
        census_fetches(pixel_shader);
        census_fetches(vertex_shader);
        if (!fetches.empty()) {
          ++s_taker_logs;
          uint32_t sel_r = 0, sel_m = 0;
          for (const auto& p : authority_decision.selected) {
            if (p.state == metal::TransitState::kPendingMemexport) {
              ++sel_m;
            } else {
              ++sel_r;
            }
          }
          XELOGI("MetalGpuOrderingTaker draw={} access={} await={} sel_r={} "
                 "sel_m={}:{}",
                 trace_draw_index_,
                 texture_request.access == metal::ConsumerAccess::kSharedBuffer
                     ? "buffer"
                     : "ram",
                 authority_decision.await ? 1 : 0, sel_r, sel_m, fetches);
        }
      }
    }
    // Mixed-break census (probe #7 follow-up): access was declared but the
    // ordering action did not fire — count which producer STATES broke the
    // all-gpu-current set, so the next widening step is named by data.
    if (s_gpu_ordering &&
        texture_request.access == metal::ConsumerAccess::kSharedBuffer &&
        !authority_decision.selected.empty() &&
        authority_decision.action !=
            metal::AuthorityAction::kOrderAgainstGpuProducers) {
      static uint64_t s_break_resolve = 0, s_break_memexport = 0,
                      s_break_total = 0;
      for (const auto& p : authority_decision.selected) {
        if (p.state == metal::TransitState::kPendingResolve) {
          ++s_break_resolve;
        } else if (p.state == metal::TransitState::kPendingMemexport) {
          ++s_break_memexport;
        }
      }
      if ((++s_break_total & 4095) == 1) {
        // Name the breaking producers (first 8 of them): a record that is
        // neither GPU-current nor a memexport is the one the consumer waits on.
        std::string breakers;
        uint32_t named = 0;
        for (const auto& p : authority_decision.selected) {
          if (p.state != metal::TransitState::kPendingResolve || named >= 8) {
            continue;
          }
          ++named;
          breakers += fmt::format(" [{:08X}+{:X} sub={} seq={}]",
                                  p.range.start(), p.range.length(),
                                  p.submission, p.sequence);
        }
        XELOGI(
            "MetalGpuOrderingMixedBreak decisions={} plain_resolve={} "
            "memexport={} open_sub={} completed={}:{}",
            s_break_total, s_break_resolve, s_break_memexport,
            CurrentEncodingSubmission(),
            completed_submission_.load(std::memory_order_acquire), breakers);
      }
    }
    // Same consumer-attribution diagnostic as the vertex seam (log only).
    if (s_memexport_log) {
      for (const metal::PendingProducer& producer : authority_decision.selected) {
        if (producer.state != metal::TransitState::kPendingMemexport) {
          continue;
        }
        XELOGW(
            "MetalMemexportConsumer draw={} kind=texture range={:08X}(+{}) "
            "producer_seq={} await={}",
            trace_draw_index_, producer.range.start(), producer.range.length(),
            producer.sequence, authority_decision.await ? 1 : 0);
      }
    }
    draw_gpu_ordering_active_ =
        authority_decision.action ==
        metal::AuthorityAction::kOrderAgainstGpuProducers;
    note_memexport_ordering(authority_decision);
    ProducerDependencyOutcome dependency_outcome =
        ResolvePendingProducerDependencies(authority_decision);
    if (!dependency_outcome.complete) {
      XELOGE(
          "MetalCommandProcessor: texture dependency convergence retired {} "
          "of {} selected producers; skipping draw",
          dependency_outcome.drain.drained_records,
          authority_decision.selected.size());
      RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                     "texture-dependency-drain");
      return false;
    }
    TexDependencyMemo& memo = tex_dependency_memo_;
    const bool no_dependency =
        authority_decision.selected.empty() &&
        authority_decision.action == metal::AuthorityAction::kNoDependency;
    if (no_dependency) {
      memo.Insert(tex_dep_memo_hash, tex_dep_key_buf, tex_dep_key_len);
      ++memo.inserts;
      memo.last_vs = vertex_shader;
      memo.last_ps = pixel_shader;
      memo.last_hit_valid = true;
      tex_dep_dirty_fetch_mask_ &= ~tex_dep_bound_mask;
    } else {
      memo.last_hit_valid = false;
    }
  }

  // C1T-R prepass: prepare eligible strict-RGBA8 kRamContent
  // misses through the shared TextureCache subclass at the proven
  // post-overlap/drain pre-encoder seam. The mask computed here is THE
  // per-draw routing decision — descriptor marshalling serves exactly these
  // indices from the subclass (seam audit M2: prep and serve can never
  // disagree), and classification/eligibility are the single existing
  // contracts (ClassifyFetchService + metal_texture_load_eligibility.h).
  draw_shared_route_mask_ = 0;
  // Every fetch serves legacy). Default ON. Also the micro-drift bisect lever:
  // a legacy-only arm isolates whether the SF4 ±1-3 field originates in route
  // serving. SIGNED bindings route ONLY for corridor fetches — see
  // FetchOverlapsPendingGpuCurrent (SF4 bisect: the ±1-LSB drift is entirely
  // the signed class on ordinary content; the corridor is where routing pays).
  // Capture disengage: while a frame trace is being recorded the CPU path
  // serves everything, so the capture records exactly the CPU-oracle read-set —
  // recorded ranges are IDENTICAL to route-off by construction (a routed prep
  // during capture would add page-granular shared-memory upload records the CPU
  // path never emits). Replays re-engage the route from restored RAM.
  if (shared_texture_cache_ && texture_cache_ &&
      !trace_writer_.is_open()) {
    uint32_t route_signed_mask = 0;
    auto accumulate_eligible = [&](MetalShader* shader) {
      if (!shader) {
        return;
      }
      SyncDrawFetchRouteEpoch();
      for (const auto& binding : shader->GetTextureBindingsAfterTranslation()) {
        if (binding.fetch_constant >= xenos::kTextureFetchConstantCount) {
          continue;
        }
        const FetchRouteCacheEntry& route =
            GetDrawFetchRoute(binding.fetch_constant, binding.is_signed);
        if (route.needs_snapshot_fit && !route.dead_sign) {
          d.draw_any_needs_snapshot_fit = true;
        }
        if (draw_shared_route_mask_ & (1u << binding.fetch_constant)) {
          continue;
        }
        if (route.dead_sign || !route.servable ||
            !route.shared_eligible ||
            !route.route_service_ok) {
          continue;
        }
        if (binding.is_signed) {
          if (route.corridor_required) {
            auto fetch = regs.GetTextureFetch(binding.fetch_constant);
            if (!FetchOverlapsPendingGpuCurrent(fetch)) {
              continue;
            }
          }
        }
        draw_shared_route_mask_ |= 1u << binding.fetch_constant;
        if (binding.is_signed) {
          route_signed_mask |= 1u << binding.fetch_constant;
        }
      }
    };
  DrawTraceMilestone("after-tex-census");
    accumulate_eligible(vertex_shader);
    accumulate_eligible(pixel_shader);
    d.draw_snapshot_fit_checked = true;
    if (draw_shared_route_mask_) {
  DrawTraceMilestone("after-eligible");
      shared_texture_cache_->PrepareEligible(
          draw_shared_route_mask_,
          fetch_constant_dirty_mask_);
      {
        // Census: how many eligible bindings were actually rewritten since
        // the previous draw (the ceiling of what the dirty mask can skip).
        static uint64_t s_draws = 0, s_eligible_bits = 0, s_dirty_bits = 0;
        s_eligible_bits += xe::bit_count(draw_shared_route_mask_);
        s_dirty_bits += xe::bit_count(draw_shared_route_mask_ &
                                      fetch_constant_dirty_mask_);
        if ((++s_draws & 65535) == 0) {
          XELOGI("MetalFetchDirty draws={} eligible/draw={:.2f} dirty/draw={:.2f}",
                 s_draws, double(s_eligible_bits) / s_draws,
                 double(s_dirty_bits) / s_draws);
        }
      }
      fetch_constant_dirty_mask_ &= ~draw_shared_route_mask_;
      // Verify every routed fetch is actually servable now (its load may
      // have been refused: unmappable range, view or slot failure). A fetch
      // that cannot be served GPU-side leaves the mask, and if this draw
      // elided the consumer drain on the strength of buffer serving, that
      // fetch's ranges are drained here -- still before the consuming
      // encoder opens -- so the legacy path reads converged RAM instead of
      // the draw being skipped.
      draw_route_verify_submission_ = CurrentEncodingSubmission();
      uint32_t bits = draw_shared_route_mask_;
      uint32_t index;
      metal::GuestRangeSet& unserved_ranges = unserved_ranges_scratch_;
      unserved_ranges.Clear();
      while (xe::bit_scan_forward(bits, &index)) {
        bits = xe::clear_lowest_bit(bits);
        const bool is_signed = (route_signed_mask >> index) & 1u;
        if (shared_texture_cache_->GetServedSlot(index, is_signed)) {
          shared_texture_cache_->LatchServe(index);
          continue;
        }
        draw_shared_route_mask_ &= ~(1u << index);
        auto fetch = regs.GetTextureFetch(index);
        metal::FetchGuestRanges rng = ComputeFetchGuestRanges(fetch);
        if (auto r = metal::GuestRange::FromBounds(rng.base_begin,
                                                   rng.base_end)) {
          unserved_ranges.Add(*r);
        }
        if (rng.mip_end > rng.mip_begin) {
          if (auto r = metal::GuestRange::FromBounds(rng.mip_begin,
                                                     rng.mip_end)) {
            unserved_ranges.Add(*r);
          }
        }
        static uint32_t s_unserved_logs = 0;
        static const uint32_t s_unserved_log_limit = 64u;
        if (s_unserved_logs++ < s_unserved_log_limit) {
          XELOGW(
              "MetalSharedTex UNSERVED fc={} fmt={} base={:08X} {}x{} "
              "mips={}..{} mip_addr={:08X} signed={} draw={} ordering={} "
              "why={}",
              index, uint32_t(fetch.format), fetch.base_address << 12,
              fetch.size_2d.width + 1, fetch.size_2d.height + 1,
              uint32_t(fetch.mip_min_level), uint32_t(fetch.mip_max_level),
              uint32_t(fetch.mip_address) << 12, is_signed ? 1 : 0,
              trace_draw_index_, draw_gpu_ordering_active_ ? 1 : 0,
              shared_texture_cache_->DescribeServeState(index, is_signed));
        }
      }
      if (!unserved_ranges.empty() && draw_gpu_ordering_active_) {
        unserved_ranges.Normalize();
        if (!ResolveRamConsumerDependencies(metal::ConsumerKind::kTexture,
                                            unserved_ranges)) {
          XELOGE(
              "MetalCommandProcessor: unserved routed fetch RAM convergence "
              "incomplete at draw {}",
              trace_draw_index_);
        }
      }
    }
  }

  DrawTraceMilestone("after-texture-route");
  // PP1 + PP2-auto + PP3-auto + PP4-fixed: normalize the routed draws through
  // the shared
  // PrimitiveProcessor — the single normalization authority for the routed set.
  // PP1 routes native restart-disabled line/triangle list/strip draws;
  // PP2-auto additionally routes auto-indexed triangle fans (to the built-in
  // fan table), PP3-auto routes auto-indexed line loops to a host line strip
  // plus a closing-index remap, and PP4-fixed routes only matching 16-bit DMA
  return true;
}

bool MetalCommandProcessor::IssueDrawPreparePrimitivesAndEncoder(
    DrawContext& d) {
  const auto& regs = *register_file_;
  const auto prim_type = d.prim_type;
  const uint32_t index_count = d.index_count;
  IndexBufferInfo* const index_buffer_info = d.index_buffer_info;
  MetalShader* const vertex_shader = d.vertex_shader;
  MetalShader* const pixel_shader = d.pixel_shader;
  const bool use_tessellation_emulation = d.use_tessellation_emulation;
  const bool auto_quad_route = d.auto_quad_route;
  const bool dma_line_loop_route = d.dma_line_loop_route;
  const bool converted_class_route = d.converted_class_route;
  const bool point_strip_route = d.point_strip_route;
  const bool rect_strip_route = d.rect_strip_route;
  const bool use_geometry_emulation = d.use_geometry_emulation;
  const bool auto_line_loop_route = d.auto_line_loop_route;
  const bool fixed_reset_strip_route = d.fixed_reset_strip_route;
  const uint32_t normalized_color_mask = d.normalized_color_mask;
  const auto& norm_depth = d.norm_depth;
  const bool depth_bound = d.depth_bound;
  const bool memexport_draw = d.memexport_draw;
  const auto& memexport_ranges = d.memexport_ranges;
  const bool pixel_export_only = d.pixel_export_only;
  const bool zpd_count_only_draw = d.zpd_count_only_draw;
  const bool dummy_depth = d.dummy_depth;
  const uint32_t pass_bound = d.pass_bound;
  static const bool s_memexport_log =
      std::getenv("XE_METAL_MEMEXPORT_LOG") != nullptr;
  // strip reset without conversion. This runs at the proven pre-encoder seam
  // (before BeginFrameEncoder below); the Metal override of
  // RequestGuestIndexSharedMemoryRange is a no-op, so Process performs no
  // shared-memory RequestRange — avoiding the unwanted shared-buffer upload and
  // its intra-frame hazard flush (commit/wait). The routed set reads no guest
  // index memory inside Process (PP1 pass-through and auto fans alike), so it
  // emits no trace record of its own; the existing explicit WriteMemoryRead of
  // any DMA index range above preserves capture (auto fans/loops have no such
  // range).
  // A routed draw skipped downstream is harmless. The bind/draw is emitted from
  // pp_result below.
  bool pp_routed = false;
  // PP2-auto: auto-indexed triangle fans additionally route through Process to
  // the shared kHostBuiltinForAuto fan table (center-first order, byte/order-
  // identical to the inline auto-fan expansion). DMA/reset fans stay inline.
  bool auto_fan_route = IsAutoFanRoutable(regs, prim_type);
  PrimitiveProcessor::ProcessingResult pp_result{};
  DrawTraceMilestone("before-primitive-processor");
  if (primitive_processor_ && !use_geometry_emulation && !point_strip_route &&
      !rect_strip_route &&
      (IsPp1Routable(regs, prim_type) || auto_fan_route ||
       auto_quad_route || auto_line_loop_route || fixed_reset_strip_route ||
       converted_class_route) &&
      IsPp1DrawViewConsistent(
          regs, index_count, index_buffer_info != nullptr,
          index_buffer_info ? index_buffer_info->guest_base : 0,
          index_buffer_info ? index_buffer_info->format : xenos::IndexFormat::kInt16,
          index_buffer_info ? index_buffer_info->endianness : xenos::Endian::kNone,
          index_buffer_info ? index_buffer_info->count : 0)) {
    if (primitive_processor_->Process(pp_result)) {
      // The shared processor is the normalization authority for every routed
      // class. Accept any result the emission below can bind: a plain vertex
      // host VS type, a host topology Metal maps (the native list/strip set,
      // kTriangleList for converted fans/quads, kLineStrip for converted
      // loops) and one of the five index-buffer types. Anything else means
      // the routing predicates and Process disagree about the draw; fail
      // closed to the inline path (or the skip below for classes without
      // one) rather than bind a shape the emission never audited.
      MTLPrimitiveType mapped_host_prim = MTLPrimitiveTypeTriangle;
      const bool host_type_ok =
          pp_result.host_vertex_shader_type ==
              Shader::HostVertexShaderType::kVertex &&
          MapPrimitiveType(pp_result.host_primitive_type, &mapped_host_prim) &&
          pp_result.host_primitive_type != xenos::PrimitiveType::kTriangleFan;
      bool index_type_ok;
      switch (pp_result.index_buffer_type) {
        case PrimitiveProcessor::ProcessedIndexBufferType::kNone:
        case PrimitiveProcessor::ProcessedIndexBufferType::kGuestDMA:
        case PrimitiveProcessor::ProcessedIndexBufferType::kHostConverted:
        case PrimitiveProcessor::ProcessedIndexBufferType::kHostBuiltinForAuto:
        case PrimitiveProcessor::ProcessedIndexBufferType::kHostBuiltinForDMA:
          index_type_ok = true;
          break;
        default:
          index_type_ok = false;
          break;
      }
      // Auto-indexed classes never produce a guest-DMA-backed stream, and the
      // PP1/PP4 pass-through classes never change topology: both are
      // invariants of the shared code, pinned here so a shared-side change
      // cannot silently reach the emission.
      const bool auto_source =
          regs.Get<reg::VGT_DRAW_INITIATOR>().source_select ==
          xenos::SourceSelect::kAutoIndex;
      const bool source_ok =
          !auto_source ||
          (pp_result.index_buffer_type !=
               PrimitiveProcessor::ProcessedIndexBufferType::kGuestDMA &&
           pp_result.index_buffer_type !=
               PrimitiveProcessor::ProcessedIndexBufferType::kHostBuiltinForDMA);
      const bool topology_ok =
          (prim_type != xenos::PrimitiveType::kLineList &&
           prim_type != xenos::PrimitiveType::kLineStrip &&
           prim_type != xenos::PrimitiveType::kTriangleList &&
           prim_type != xenos::PrimitiveType::kTriangleStrip) ||
          pp_result.host_primitive_type == prim_type;
      if (host_type_ok && index_type_ok && source_ok && topology_ok) {
        pp_routed = true;
      } else {
        XELOGE(
            "MetalPrimitiveProcessor: routed draw produced a shape the "
            "emission cannot bind (guest_prim {} host_prim {} vs_type {} "
            "count {}/{} reset {} ibt {} format {}); staying inline.",
            uint32_t(prim_type), uint32_t(pp_result.host_primitive_type),
            uint32_t(pp_result.host_vertex_shader_type),
            pp_result.host_draw_vertex_count, index_count,
            pp_result.host_primitive_reset_enabled,
            uint32_t(pp_result.index_buffer_type),
            uint32_t(pp_result.host_index_format));
        assert_always();
      }
    }
  }

  DrawTraceMilestone("after-primitive-processor");
  if (pp_routed &&
      pp_result.index_buffer_type ==
          PrimitiveProcessor::ProcessedIndexBufferType::kHostConverted) {
    ++prim_census_[uint32_t(prim_type) & 31][7];
  }

  // Auto line loops have no valid inline Metal fallback: the guest topology is
  // intentionally unmapped. If view consistency, Process, or the exact shape
  // guard rejected the route, preserve the prior behavior and skip.
  if (auto_line_loop_route && !pp_routed) {
    RecordDrawSkip(MetalDrawSkipReason::kUnsupportedCapability,
                   "line-loop-route");
    return false;
  }
  // Likewise a quad list taken off geometry emulation has no inline path.
  if (auto_quad_route && !pp_routed) {
    RecordDrawSkip(MetalDrawSkipReason::kUnsupportedCapability, "quad-route");
    return false;
  }
  // A guest-DMA line loop with primitive reset has no inline path either
  // (the inline loop route only closes reset-disabled loops).
  if (converted_class_route && !pp_routed &&
      prim_type == xenos::PrimitiveType::kLineLoop && !dma_line_loop_route) {
    RecordDrawSkip(MetalDrawSkipReason::kUnsupportedCapability,
                   "line-loop-route");
    return false;
  }
  // A converted or built-in stream with nothing to draw (fan/quad with fewer
  // than 3/4 indices, a loop with one) is a successful no-draw; skip before
  // opening an encoder, matching the inline expansions' degenerate skips.
  if (pp_routed && pp_result.host_draw_vertex_count == 0 &&
      (pp_result.index_buffer_type ==
           PrimitiveProcessor::ProcessedIndexBufferType::kHostConverted ||
       pp_result.index_buffer_type ==
           PrimitiveProcessor::ProcessedIndexBufferType::kHostBuiltinForDMA)) {
    RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect, "pp-degenerate");
    return false;
  }
  // A degenerate loop is a successful no-draw. Skip before opening an encoder
  // or allocating constants, and never expose the synthetic closing vertex.
  if (auto_line_loop_route && pp_result.host_draw_vertex_count == 0) {
    RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect,
                   "line-loop-degenerate");
    return false;
  }

  // A routed guest-DMA index buffer can be bound straight from the shared
  // memory buffer with the vertex shader swapping it (vertex_index_endian),
  // instead of the CPU byte-swapping every index into the upload arena. The
  // range is requested like a vertex fetch (consumed-range hazard tracking,
  // rename on a rewrite hazard), so the bound bytes are the ones the CPU path
  // would have swapped. Only the endian shapes SwapIndicesInto treats
  // identically to the shader are taken; 4-byte alignment is Metal's
  // index-buffer offset rule.
  // Discrete GPUs only (where it was measured first, 5c9140009). On Apple
  // GPUs, triangle lists drawn from the raw big-endian indices put one-frame
  // wrong triangles into Grand Theft Auto IV's shadow cascades (2026-11-21,
  // M1 Max: ~15 transients per 1000 frames in the 1280x1280 cascade atlas,
  // seen as ground patches going dark for a frame; 0.1 per 1000 with the CPU
  // swap). The bytes are not the cause: a copy of the raw indices taken at
  // encode time flickers the same, and the bound bytes match guest RAM.
  bool direct_index = false;
  xenos::Endian direct_index_endian = xenos::Endian::kNone;
  uint32_t direct_index_offset = 0;
  if (discrete_mirror_ && pp_routed && !use_tessellation_emulation &&
      !trace_writer_.is_open() &&
      pp_result.index_buffer_type ==
          PrimitiveProcessor::ProcessedIndexBufferType::kGuestDMA &&
      pp_result.host_draw_vertex_count &&
      !(pp_result.guest_index_base & 3)) {
    const bool i32 = pp_result.host_index_format == xenos::IndexFormat::kInt32;
    const xenos::Endian e = pp_result.host_shader_index_endian;
    bool endian_ok;
    xenos::Endian shader_endian;
    if (i32) {
      endian_ok = e == xenos::Endian::kNone || e == xenos::Endian::k8in32;
      shader_endian = e;
    } else {
      endian_ok = e == xenos::Endian::kNone || e == xenos::Endian::k8in16 ||
                  e == xenos::Endian::k8in32;
      shader_endian =
          e == xenos::Endian::kNone ? xenos::Endian::kNone
                                    : xenos::Endian::k8in16;
    }
    const uint32_t bytes = pp_result.host_draw_vertex_count * (i32 ? 4u : 2u);
    if (endian_ok) {
      MetalSharedMemory::VfetchRename rename;
      bool ok;
      ok = shared_memory_->RequestVertexFetchRange(pp_result.guest_index_base,
                                                   bytes, &rename);
      if (ok) {
        direct_index = true;
        direct_index_endian = shader_endian;
        direct_index_offset =
            rename.length ? rename.buffer_offset +
                                (pp_result.guest_index_base - rename.guest_start)
                          : pp_result.guest_index_base;
        ++direct_index_draws_;
      }
    }
  }

  dummy_depth_pass_ = dummy_depth;
  memexport_pass_ = memexport_draw;
  pixel_export_pass_ = pixel_export_only;
  if (pixel_export_only) {
    // The pass's only attachment is a scratch depth covering the guest
    // scissor (and the viewport when clipping is on), bucketed to powers of
    // two so consecutive export draws share one encoder and one texture.
    draw_util::Scissor export_scissor;
    draw_util::GetScissor(regs, export_scissor, true, false);
    uint32_t export_right = export_scissor.offset[0] + export_scissor.extent[0];
    uint32_t export_bottom =
        export_scissor.offset[1] + export_scissor.extent[1];
    if (!regs.Get<reg::PA_CL_CLIP_CNTL>().clip_disable) {
      draw_util::ViewportInfo export_viewport;
      draw_util::GetViewportInfoArgs export_vp_args = GetMetalViewportInfoArgs(
          regs, norm_depth, pixel_shader->writes_depth());
      draw_util::GetHostViewportInfo(&export_vp_args, export_viewport);
      auto viewport_end = [&](uint32_t axis) {
        int64_t end = int64_t(export_viewport.xy_offset[axis]) +
                      int64_t(export_viewport.xy_extent[axis]);
        return uint32_t(std::max<int64_t>(end, 0));
      };
      export_right = std::min(export_right, viewport_end(0));
      export_bottom = std::min(export_bottom, viewport_end(1));
    }
    export_right *= draw_resolution_scale_x_;
    export_bottom *= draw_resolution_scale_y_;
    if (!export_right || !export_bottom) {
      RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect,
                     "pixel-export-empty-area");
      return false;
    }
    auto bucket = [](uint32_t v) {
      uint32_t b = 64;
      while (b < v && b < 16384) {
        b <<= 1;
      }
      return b;
    };
    pixel_export_extent_[0] = bucket(export_right);
    pixel_export_extent_[1] = bucket(export_bottom);
    if (s_memexport_log) {
      for (const auto& range : memexport_ranges) {
        XELOGW(
            "MetalMemexportPixelNoRTExec draw={} PS shader={:016X} "
            "dest={:08X} bytes={} prim={} n={} area={}x{} pass={}x{}",
            trace_draw_index_, pixel_shader->ucode_data_hash(),
            range.base_address_dwords << 2, range.size_bytes,
            uint32_t(prim_type), index_count, export_right, export_bottom,
            pixel_export_extent_[0], pixel_export_extent_[1]);
      }
    }
  }
  pending_pass_bound_ = pass_bound;
  // Host scissor rows of this draw (pack census dirty rows); whole range
  // until the scissor is applied below.
  uint32_t draw_host_x0 = 0;
  uint32_t draw_host_y0 = 0, draw_host_y1 = UINT32_MAX;
  bool draw_full_width = true;  // the scissor spans the render width
  // Snapshot fit (texture cache): prepare fetch-sized views of bridge
  // snapshots BEFORE this draw's encoder opens — the blit is a transfer
  // (pass boundary) and cannot be encoded once the render encoder exists.
  if (texture_cache_) {
    const uint64_t pre_epoch = fetch_route_epoch_;
    SyncDrawFetchRouteEpoch();
    const bool skip_prepare_fits =
        d.draw_snapshot_fit_checked &&
        !d.draw_any_needs_snapshot_fit &&
        fetch_route_epoch_ == pre_epoch;
    if (!skip_prepare_fits) {
      auto prepare_fits = [&](MetalShader* shader) {
        if (!shader) return;
        for (const auto& binding :
             shader->GetTextureBindingsAfterTranslation()) {
          if (binding.fetch_constant >= xenos::kTextureFetchConstantCount) {
            continue;
          }
          const FetchRouteCacheEntry& route =
              GetDrawFetchRoute(binding.fetch_constant, binding.is_signed);
          if (!route.needs_snapshot_fit || route.dead_sign) {
            continue;
          }
          auto f = regs.GetTextureFetch(binding.fetch_constant);
          if (!(f.base_address << 12)) continue;
          texture_cache_->PrepareSnapshotFit(f, binding.is_signed);
        }
      };
      prepare_fits(pixel_shader);
      prepare_fits(vertex_shader);
    }
  }
  DrawTraceMilestone("after-snapshot-fit");
  {
    // Set for every draw: a stale mask must never reach another draw.
    float overwrite_rect[4] = {};
    uint32_t overwrite_slots =
        memexport_draw ? 0u
                       : ComputeDrawOverwrite(
                             prim_type, vertex_shader, pixel_shader,
                             normalized_color_mask, norm_depth, overwrite_rect);
    if (overwrite_slots &&
        (d.msaa_fold_scale_x > 1u || d.msaa_fold_scale_y > 1u)) {
      overwrite_rect[0] *= float(d.msaa_fold_scale_x);
      overwrite_rect[1] *= float(d.msaa_fold_scale_y);
      overwrite_rect[2] *= float(d.msaa_fold_scale_x);
      overwrite_rect[3] *= float(d.msaa_fold_scale_y);
    }
    if (draw_late_colors_) {
      draw_late_colors_->cleared =
          (overwrite_slots & 0x80u) && (overwrite_slots & 0x1Eu);
      draw_late_colors_ = nullptr;
    }
    pass_first_draw_filled_edges_ =
        ExtendOverHalfPixelEdges(overwrite_slots, overwrite_rect);
    uint32_t draw_right = UINT32_MAX;
    if (render_target_cache_->NeedsDrawRight() &&
        !regs.Get<uint32_t>(XE_GPU_REG_PA_SC_WINDOW_OFFSET)) {
      draw_util::Scissor scissor;
      draw_util::GetScissor(regs, scissor);
      draw_right =
          (scissor.offset[0] + scissor.extent[0]) * d.msaa_fold_scale_x;
      if (overwrite_slots) {
        // The draw is just this rectangle.
        draw_right =
            std::min(draw_right, uint32_t(std::ceil(overwrite_rect[2])));
      }
    }
    render_target_cache_->SetDrawOverwrite(overwrite_slots, overwrite_rect,
                                           pass_first_draw_filled_edges_,
                                           draw_right);
    if (DeferStencilClear(overwrite_slots, overwrite_rect,
                          normalized_color_mask, norm_depth)) {
      return false;
    }
    pass_first_draw_overwrite_slots_ = overwrite_slots;
    for (uint32_t i = 0; i < 4; ++i) {
      pass_first_draw_overwrite_rect_[i] = overwrite_rect[i];
    }
  }
  __unsafe_unretained id<MTLRenderCommandEncoder> encoder =
      (__bridge id<MTLRenderCommandEncoder>)BeginFrameEncoder();
  // Only the pass this draw opens may use it.
  pass_first_draw_overwrite_slots_ = 0;
  if (!encoder) {
    RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                   "encoder-unavailable");
    return false;
  }
  if (ZPDCensusEnabled()) {
    NoteZPDCensusDraw(zpd_count_only_draw ? ZPDCensusDraw::kCountOnly
                      : zpd_query_open_   ? ZPDCensusDraw::kMeasured
                                          : ZPDCensusDraw::kUnmeasured,
                      kDepthEnabled && depth_bound && norm_depth.z_enable);
  }
  d.pp_routed = pp_routed;
  d.pp_result = pp_result;
  d.direct_index = direct_index;
  d.direct_index_endian = direct_index_endian;
  d.direct_index_offset = direct_index_offset;
  d.draw_host_x0 = draw_host_x0;
  d.draw_host_y0 = draw_host_y0;
  d.draw_host_y1 = draw_host_y1;
  d.draw_full_width = draw_full_width;
  d.encoder = encoder;
  return true;
}

bool MetalCommandProcessor::IssueDrawMarshalConstants(DrawContext& d) {
  const auto& regs = *register_file_;
  MetalEncodeStream& es = *encode_stream_;
  const auto prim_type = d.prim_type;
  const uint32_t index_count = d.index_count;
  const auto& color_infos = d.color_infos;
  IndexBufferInfo* const index_buffer_info = d.index_buffer_info;
  MetalShader* const vertex_shader = d.vertex_shader;
  MetalShader* const pixel_shader = d.pixel_shader;
  const Shader::ConstantRegisterMap& vs_map =
      vertex_shader->constant_register_map();
  const bool use_tessellation_emulation = d.use_tessellation_emulation;
  const bool use_geometry_emulation = d.use_geometry_emulation;
  const bool auto_line_loop_route = d.auto_line_loop_route;
  const uint32_t normalized_color_mask = d.normalized_color_mask;
  const auto& norm_depth = d.norm_depth;
  const bool depth_bound = d.depth_bound;
  const uint32_t msaa_fold_scale_x = d.msaa_fold_scale_x;
  const uint32_t msaa_fold_scale_y = d.msaa_fold_scale_y;
  const bool msaa_fold_pin_depth = d.msaa_fold_pin_depth;
  const float msaa_fold_pin_ndc_z = d.msaa_fold_pin_ndc_z;
  const bool color_bound = d.color_bound;
  const bool memexport_draw = d.memexport_draw;
  const bool pixel_export_only = d.pixel_export_only;
  const bool memexport_raster_routed = d.memexport_raster_routed;
  const bool ordered_against_memexport = d.ordered_against_memexport;
  const int32_t window_offset_tiles = d.window_offset_tiles;
  const bool have_color = d.have_color;
  const uint32_t ps_param_gen_pos = d.ps_param_gen_pos;
  const uint32_t interpolator_mask = d.interpolator_mask;
  MetalShader::MetalTranslation* const ps_translation = d.ps_translation;
  const uint32_t (&blend_controls)[xenos::kMaxColorRenderTargets] =
      d.blend_controls;
  const auto& pipeline_raster_state = d.pipeline_raster_state;
  const auto& pp_result = d.pp_result;
  const bool direct_index = d.direct_index;
  const auto direct_index_endian = d.direct_index_endian;
  auto& draw_host_x0 = d.draw_host_x0;
  auto& draw_host_y0 = d.draw_host_y0;
  auto& draw_host_y1 = d.draw_host_y1;
  auto& draw_full_width = d.draw_full_width;
  __unsafe_unretained id<MTLRenderCommandEncoder> encoder = d.encoder;
  auto& system_alloc = d.system_alloc;
  auto& system_constants = d.system_constants;
  auto& float_vertex_alloc = d.float_vertex_alloc;
  auto& float_pixel_alloc = d.float_pixel_alloc;
  auto& bool_loop_alloc = d.bool_loop_alloc;
  auto& fetch_alloc = d.fetch_alloc;
  DrawTraceMilestone("after-encoder");
  // In-encoder ordering for routed rasterizing memexport. Halo: Reach skins its
  // faces this way: two exporting draws write a 576 KiB scratch range, the next
  // two draws vertex-fetch it, then the next producer pair overwrites it, three
  // times a frame, all in one render pass. Metal orders tracked resources
  // between encoders only, so without a barrier the consumer's fetch races the
  // producer's vertex-stage stores (faces drew as spikes) and the next producer
  // races the previous consumer's reads.
  {
    // The vertex-only export route (memexport_draw) shares one scratch encoder
    // across consecutive export draws, so it races the same way: Battlefield 3
    // moves meshes with chained copies (copy into a staging range, copy the
    // staging range out), and without a barrier the copy out read the staging
    // bytes of the PREVIOUS chunk, leaving vertex data where index buffers
    // belong (spiked polygons after a checkpoint reload).
    const bool export_producer =
        memexport_raster_routed || (memexport_draw);
    const uintptr_t encoder_id = uintptr_t((__bridge void*)encoder);
    const bool encoder_has_raster_export =
        raster_export_encoder_ != 0 && raster_export_encoder_ == encoder_id;
    if (encoder_has_raster_export &&
        (export_producer || ordered_against_memexport)) {
      es.BufferBarrier(MTLRenderStageVertex,
                       MTLRenderStageVertex | MTLRenderStageFragment);
    }
    if (export_producer) {
      raster_export_encoder_ = encoder_id;
    }
  }
  if (PassCensusEnabled() && !memexport_draw) {
    pass_census_.NoteDraw(metal::GetMetalPassAttachmentUse(
        norm_depth, normalized_color_mask, blend_controls,
        regs[XE_GPU_REG_RB_STENCILREFMASK],
        regs[XE_GPU_REG_RB_STENCILREFMASK_BF],
        pixel_shader && pixel_shader->writes_depth()));
  }

  static const bool s_const_alloc_cache = [] {
    if (std::getenv("XE_GPU_FORCE_REG") || std::getenv("XE_GPU_FORCE_FLOAT")) {
      return false;
    }
    return true;
  }();
  const bool scaled_session =
      draw_resolution_scale_x_ > 1 || draw_resolution_scale_y_ > 1;
  auto compute_textures_resolution_scaled = [&]() -> uint32_t {
    if (!scaled_session || !texture_cache_) {
      return 0u;
    }
    SyncDrawFetchRouteEpoch();
    uint32_t mask = 0;
    auto accum = [&](MetalShader* shader) {
      if (!shader) return;
      for (const auto& binding : shader->GetTextureBindingsAfterTranslation()) {
        const uint32_t fc = binding.fetch_constant;
        if (fc < xenos::kTextureFetchConstantCount &&
            GetDrawFetchRoute(fc, binding.is_signed).snapshot_at_scale) {
          mask |= uint32_t(1) << fc;
        }
      }
    };
    accum(vertex_shader);
    accum(pixel_shader);
    return mask;
  };
  bool sysconst_fast_handled = false;
  if (s_const_alloc_cache && last_system_alloc_valid_ &&
      sysconst_fast_.valid && !memexport_draw &&
      !pixel_export_only && !use_tessellation_emulation &&
      !use_geometry_emulation && !auto_line_loop_route &&
      prim_type != xenos::PrimitiveType::kRectangleList &&
      tri_log_count_ >= 12 &&
      sysconst_fast_.draw_state_reg_gen == draw_state_reg_gen_ &&
      sysconst_fast_.fetch_static_info_gen == fetch_static_info_gen_ &&
      sysconst_fast_.encoder == (__bridge void*)encoder &&
      sysconst_fast_.prim_type == prim_type &&
      sysconst_fast_.memexport_raster_routed == memexport_raster_routed &&
      sysconst_fast_.window_offset_tiles == window_offset_tiles &&
      sysconst_fast_.msaa_fold_scale_x == msaa_fold_scale_x &&
      sysconst_fast_.msaa_fold_scale_y == msaa_fold_scale_y &&
      sysconst_fast_.msaa_fold_pin_depth == msaa_fold_pin_depth &&
      sysconst_fast_.msaa_fold_pin_ndc_z == msaa_fold_pin_ndc_z &&
      sysconst_fast_.depth_bound == depth_bound &&
      sysconst_fast_.color_bound == color_bound &&
      sysconst_fast_.have_color == have_color &&
      sysconst_fast_.normalized_color_mask == normalized_color_mask &&
      sysconst_fast_.vertex_shader == vertex_shader &&
      sysconst_fast_.pixel_shader == pixel_shader &&
      sysconst_fast_.direct_index == direct_index &&
      sysconst_fast_.direct_index_endian == direct_index_endian &&
      sysconst_fast_.apply_host_depth_polygon_offset ==
          d.apply_host_depth_polygon_offset &&
      sysconst_fast_.sample_count_log2_x ==
          pipeline_raster_state.sample_count_log2_x &&
      sysconst_fast_.sample_count_log2_y ==
          pipeline_raster_state.sample_count_log2_y &&
      sysconst_fast_.alpha_to_mask == pipeline_raster_state.alpha_to_mask) {
    const uint32_t vs_fmask =
        vertex_shader ? vertex_shader->GetTextureBindingsFetchMask() : 0u;
    const uint32_t ps_fmask =
        pixel_shader ? pixel_shader->GetTextureBindingsFetchMask() : 0u;
    if (((vs_fmask | ps_fmask) & ~fetch_plain_known_mask_) == 0) {
      const uint32_t scaled_mask = compute_textures_resolution_scaled();
      if (scaled_mask == sysconst_fast_.textures_resolution_scaled) {
        const uint32_t vtx_offset = regs[XE_GPU_REG_VGT_INDX_OFFSET];
        const uint32_t vtx_min = regs[XE_GPU_REG_VGT_MIN_VTX_INDX];
        const uint32_t vtx_max = regs[XE_GPU_REG_VGT_MAX_VTX_INDX];
        draw_host_x0 = sysconst_fast_.draw_host_x0;
        draw_host_y0 = sysconst_fast_.draw_host_y0;
        draw_host_y1 = sysconst_fast_.draw_host_y1;
        draw_full_width = sysconst_fast_.draw_full_width;
        if (vtx_offset == sysconst_fast_.vertex_index_offset &&
            vtx_min == sysconst_fast_.vertex_index_min &&
            vtx_max == sysconst_fast_.vertex_index_max) {
          system_alloc = last_system_alloc_;
          sysconst_fast_handled = true;
        } else {
          std::memcpy(&system_constants, last_system_constants_bytes_,
                      sizeof(system_constants));
          system_constants.vertex_index_offset = vtx_offset;
          system_constants.vertex_index_min = vtx_min;
          system_constants.vertex_index_max = vtx_max;
          if (!ArenaAllocate(sizeof(system_constants), 256, &system_alloc)) {
            RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                           "sysconst-alloc");
            return false;
          }
          std::memcpy(system_alloc.cpu_ptr, &system_constants,
                      sizeof(system_constants));
          std::memcpy(last_system_constants_bytes_, &system_constants,
                      sizeof(system_constants));
          last_system_alloc_ = system_alloc;
          sysconst_fast_.vertex_index_offset = vtx_offset;
          sysconst_fast_.vertex_index_min = vtx_min;
          sysconst_fast_.vertex_index_max = vtx_max;
          sysconst_fast_handled = true;
        }
      }
    }
  }

  // --- Marshal the constant buffers (b0-b4), matching the D3D12 backend. ---
  // Color-aliased D24S8/D24FS8 depth+stencil restore at draw resolution scale
  // (e.g. Far Cry 3's 32 40-guest-pixel half-tile-swapped strips sampling the
  // resolved depth target as point-filtered k_8_8_8_8 color): bit 2 of
  // half_pixel_offset_fill_axes fills the overhanging [40*S*k, +S>>1) columns.
  // Read from 1x RAM, the draw also skips the even-scale half-pixel shift, so
  // that each host pixel samples inside a guest texel. The scaled raw depth
  // snapshot needs the shift: the shader's scaled fetches take it back.
  bool is_color_depth_restore = false;
  bool color_depth_restore_from_ram = false;
  if (!sysconst_fast_handled) {
  if ((draw_resolution_scale_x_ > 1 || draw_resolution_scale_y_ > 1) &&
      texture_cache_ && pixel_shader &&
      prim_type == xenos::PrimitiveType::kRectangleList && index_count > 3 &&
      normalized_color_mask == 0xFu && !norm_depth.z_enable &&
      !norm_depth.z_write_enable && !norm_depth.stencil_enable) {
    if (regs.Get<reg::RB_COLOR_INFO>(reg::RB_COLOR_INFO::rt_register_indices[0])
                .color_format == xenos::ColorRenderTargetFormat::k_8_8_8_8) {
      const auto& ps_bindings =
          pixel_shader->GetTextureBindingsAfterTranslation();
      if (!ps_bindings.empty()) {
        uint32_t single_fc = ps_bindings[0].fetch_constant;
        bool single_texture = true;
        for (size_t i = 1; i < ps_bindings.size(); ++i) {
          if (ps_bindings[i].fetch_constant != single_fc) {
            single_texture = false;
            break;
          }
        }
        if (single_texture) {
          auto f0 = regs.GetTextureFetch(single_fc);
          if (f0.format == xenos::TextureFormat::k_8_8_8_8 &&
              f0.mag_filter == xenos::TextureFilter::kPoint &&
              f0.min_filter == xenos::TextureFilter::kPoint &&
              texture_cache_->IsResolvedDepthTarget(f0.base_address << 12)) {
            is_color_depth_restore = true;
            SyncDrawFetchRouteEpoch();
            color_depth_restore_from_ram =
                !GetDrawFetchRoute(single_fc, ps_bindings[0].is_signed)
                     .snapshot_at_scale;
          }
        }
      }
    }
  }
  std::memset(&system_constants, 0, sizeof(system_constants));
  {
    MetalSystemConstantGuestState system_constant_guest_state =
        GetMetalSystemConstantGuestState(regs);
    // Viewport -> ndc_scale/offset (position-critical: zeroing collapses output).
    draw_util::ViewportInfo viewport_info;
    // x_max/y_max is the maximum host viewport extent, NOT the render-target
    // size. Both reference backends pass the device max (D3D12:
    // D3D12_VIEWPORT_BOUNDS_MAX, Vulkan: maxViewportDimensions) and let the
    // render target clip an oversized guest viewport. Passing 1280x720 here
    // instead made GetHostViewportInfo *rescale* (zoom-crop) any guest viewport
    // wider/taller than the RT into it — the splash-screen "zoom". Use the max
    // guest RT extent (8192, already the clip-disabled cap and within Metal's
    // 16384 viewport limit) so guest content beyond 1280x720 is clipped, not
    // scaled.
    draw_util::GetViewportInfoArgs vp_args = GetMetalViewportInfoArgs(
        regs, norm_depth, pixel_shader && pixel_shader->writes_depth(),
        msaa_fold_scale_x * draw_resolution_scale_x_,
        msaa_fold_scale_y * draw_resolution_scale_y_, draw_resolution_scale_x_,
        draw_resolution_scale_y_, window_offset_tiles != 0);
    draw_util::GetHostViewportInfo(&vp_args, viewport_info);
    for (uint32_t i = 0; i < 3; ++i) {
      system_constants.ndc_scale[i] = viewport_info.ndc_scale[i];
      system_constants.ndc_offset[i] = viewport_info.ndc_offset[i];
    }
    // Window offset carried in the EDRAM bases: PsParamGen adds it back.
    {
      auto pa_sc_window_offset = regs.Get<reg::PA_SC_WINDOW_OFFSET>();
      system_constants.param_gen_window_offset[0] =
          window_offset_tiles ? float(pa_sc_window_offset.window_x_offset)
                              : 0.0f;
      system_constants.param_gen_window_offset[1] =
          window_offset_tiles ? float(pa_sc_window_offset.window_y_offset)
                              : 0.0f;
      system_constants.param_gen_window_offset_padding[0] = 0;
      system_constants.param_gen_window_offset_padding[1] = 0;
    }
    // Exact representative pixel at an even draw resolution scale
    // (metal_draw_resolution_scale.h): shift geometry half a host pixel right
    // and down so the representative host pixel samples the guest pixel's own
    // sample point. Host NDC Y points up (Metal's viewport maps +1 to the top
    // row), so moving down is a negative Y offset.
    const bool depth_bytes_draw =
        IsDepthBytesDraw(prim_type, normalized_color_mask, norm_depth);
    const bool fill_keeps_edges = metal::MetalFillKeepsEdges(
        prim_type == xenos::PrimitiveType::kRectangleList,
        render_target_cache_->current_raster_sample_count(),
        pixel_shader &&
            !pixel_shader->GetTextureBindingsAfterTranslation().empty(),
        IsHalfPixelOffsetFillDraw());
    float sample_0_correction[2] = {};
    if (scaled_session &&
        render_target_cache_->current_raster_sample_count() == 1) {
      const auto vte_cntl = regs.Get<reg::PA_CL_VTE_CNTL>();
      if (vte_cntl.vport_x_offset_ena && vte_cntl.vport_y_offset_ena) {
        metal::MetalViewportSample0Offset(
            regs.Get<reg::RB_SURFACE_INFO>().msaa_samples,
            regs.Get<float>(XE_GPU_REG_PA_CL_VPORT_XOFFSET),
            regs.Get<float>(XE_GPU_REG_PA_CL_VPORT_YOFFSET),
            sample_0_correction);
      }
    }
    for (uint32_t i = 0; i < 2; ++i) {
      if (color_depth_restore_from_ram || fill_keeps_edges) {
        break;
      }
      const uint32_t scale =
          i ? draw_resolution_scale_y_ : draw_resolution_scale_x_;
      float shift = depth_bytes_draw
                        ? -0.5f * float(scale)
                        : metal::MetalScaledPixelShiftHostPixels(scale);
      shift += sample_0_correction[i] * float(scale);
      if (shift != 0.0f && viewport_info.xy_extent[i]) {
        system_constants.ndc_offset[i] +=
            (i ? -shift : shift) * 2.0f / float(viewport_info.xy_extent[i]);
      }
    }
    // Optional 3D sub-pixel Halton jitter for MetalFX Temporal super-resolution.
    // Strictly gated to depth-tested 3D widescreen scene viewports so 2D HUDs,
    // menus, post-process quads, and square shadow maps stay pixel-exact.
    if (!is_color_depth_restore &&
        (frame_temporal_jitter_x_ != 0.0f ||
         frame_temporal_jitter_y_ != 0.0f) &&
        norm_depth.z_enable &&
        norm_depth.zfunc != xenos::CompareFunction::kAlways &&
        viewport_info.xy_extent[0] >= 640u * draw_resolution_scale_x_ &&
        viewport_info.xy_extent[1] >= 360u * draw_resolution_scale_y_ &&
        viewport_info.xy_extent[0] > viewport_info.xy_extent[1]) {
      system_constants.ndc_offset[0] +=
          frame_temporal_jitter_x_ * 2.0f / float(viewport_info.xy_extent[0]);
      system_constants.ndc_offset[1] +=
          -frame_temporal_jitter_y_ * 2.0f / float(viewport_info.xy_extent[1]);
      frame_temporal_jitter_applied_ = true;
    }
    if (msaa_fold_pin_depth) {
      // Constant depth = the canonical transfer's result (see the fold).
      system_constants.ndc_scale[2] = 0.0f;
      system_constants.ndc_offset[2] = msaa_fold_pin_ndc_z;
    }
    draw_util::NormalizedUserClipPlanes user_clip_planes =
        draw_util::GetNormalizedUserClipPlanes(regs);
    std::memcpy(system_constants.user_clip_planes,
                user_clip_planes.equations,
                sizeof(system_constants.user_clip_planes));
    draw_util::NormalizedPointParameters point_parameters =
        draw_util::GetNormalizedPointParameters(regs, viewport_info,
                                                draw_resolution_scale_x_,
                                                draw_resolution_scale_y_);
    system_constants.point_vertex_diameter_min =
        point_parameters.vertex_diameter_min;
    system_constants.point_vertex_diameter_max =
        point_parameters.vertex_diameter_max;
    system_constants.point_constant_diameter[0] =
        point_parameters.constant_diameter[0];
    system_constants.point_constant_diameter[1] =
        point_parameters.constant_diameter[1];
    system_constants.point_screen_diameter_to_ndc_radius[0] =
        point_parameters.screen_diameter_to_ndc_radius[0];
    system_constants.point_screen_diameter_to_ndc_radius[1] =
        point_parameters.screen_diameter_to_ndc_radius[1];
    if (prim_type == xenos::PrimitiveType::kLineList ||
        prim_type == xenos::PrimitiveType::kLineStrip) {
      // Lines are widened to one guest pixel (kLineListAsTriangleStrip).
      system_constants.point_screen_diameter_to_ndc_radius[0] =
          float(msaa_fold_scale_x * draw_resolution_scale_x_) /
          float(std::max(viewport_info.xy_extent[0], uint32_t(1)));
      system_constants.point_screen_diameter_to_ndc_radius[1] =
          float(msaa_fold_scale_y * draw_resolution_scale_y_) /
          float(std::max(viewport_info.xy_extent[1], uint32_t(1)));
    }
    // Position-relevant flags.
    auto pa_cl_vte_cntl = regs.Get<reg::PA_CL_VTE_CNTL>();
    uint32_t flags = 0;
    if (memexport_draw || memexport_raster_routed) {
      // The translator predicates every eA/eM store on this flag (exports
      // compile in but no-op without it — the "stores did not land" oracle).
      // Task 2.2: the routed RASTERIZING producer needs it for exactly the
      // same reason; binding the writable UAV without publishing this flag
      // produces a silently export-free draw (measured: VP draws 530/693/733/
      // 734/735 published GPU-written ranges whose buffer bytes never changed).
      flags |= DxbcShaderTranslator::kSysFlag_SharedMemoryIsUAV;
    }
    if (pa_cl_vte_cntl.vtx_xy_fmt) flags |= DxbcShaderTranslator::kSysFlag_XYDividedByW;
    if (pa_cl_vte_cntl.vtx_z_fmt) flags |= DxbcShaderTranslator::kSysFlag_ZDividedByW;
    if (pa_cl_vte_cntl.vtx_w0_fmt) flags |= DxbcShaderTranslator::kSysFlag_WNotReciprocal;
    if (system_constant_guest_state.primitive_polygonal) {
      flags |= DxbcShaderTranslator::kSysFlag_PrimitivePolygonal;
    }
    // Line lists and strips, and also line loops, 2D line strips and line
    // patches (the shared rule D3D12 uses; it sets the PsParamGen line bit).
    if (draw_util::IsPrimitiveLine(regs)) {
      flags |= DxbcShaderTranslator::kSysFlag_PrimitiveLine;
    }
    if (system_constant_guest_state.depth_float24) {
      flags |= DxbcShaderTranslator::kSysFlag_DepthFloat24;
    }
    // Alpha test: the compare function is a 3-bit (less|equal|greater) mask in
    // the flags. Leaving it 0 means kNever -> the pixel shader discards EVERY
    // fragment. When alpha test is disabled it must be kAlways (pass all).
    auto rb_colorcontrol = regs.Get<reg::RB_COLORCONTROL>();
    xenos::CompareFunction alpha_test_function =
        rb_colorcontrol.alpha_test_enable ? rb_colorcontrol.alpha_func
                                          : xenos::CompareFunction::kAlways;
    // Gamma write conversion: a k_8_8_8_8_GAMMA render target stores piecewise-
    // linear gamma; the PS must encode its linear output (matches D3D12).
    if (color_bound) {
      flags |= GetMetalGammaRenderTargetMask(color_infos)
               << DxbcShaderTranslator::kSysFlag_ConvertColor0ToGamma_Shift;
    }
    // Pixel-shader coverage side effects (alpha test, alpha to mask) apply
    // only when the RB runs the pixel shader at all: EdramMode::kColorDepth and
    // draw_util::IsPixelShaderNeededWithRasterization -- the same rule the
    // D3D12/Vulkan backends use to drop the pixel shader entirely. Just Cause 2
    // clears its three shadow-cascade depth buffers with depth-only rects in
    // EdramMode::kDepth while RB_COLORCONTROL still carries the previous
    // draw's alpha test (GEQUAL 1/255) and the rect's vertex alpha is 0: the
    // reference backends drop the PS and the clear lands; running the alpha
    // test here discarded every fragment, the cascade depth stayed stale, the
    // memexport shadow LUT copied garbage and the world rendered dark, with a
    // correct ("flash") frame whenever the game happened to leave alpha test
    // disabled.
    const bool ps_coverage_effects =
        regs.Get<reg::RB_MODECONTROL>().edram_mode ==
            xenos::EdramMode::kColorDepth &&
        pixel_shader && pixel_shader->is_ucode_analyzed() &&
        draw_util::IsPixelShaderNeededWithRasterization(*pixel_shader, regs);
    bool alpha_to_mask_effects = true;
    if (!ps_coverage_effects) {
      alpha_test_function = xenos::CompareFunction::kAlways;
      alpha_to_mask_effects = false;
    }
    flags |= uint32_t(alpha_test_function)
             << DxbcShaderTranslator::kSysFlag_AlphaPassIfLess_Shift;
    system_constants.flags = flags;
    system_constants.alpha_test_reference =
        regs.Get<float>(XE_GPU_REG_RB_ALPHA_REF);
    // The DXBC translator implements the exact Xenos alpha-to-mask thresholds,
    // dither offsets, and coverage output in the pixel shader. Populate its
    // dynamic ABI from the same normalized count used by the pipeline and
    // attachments; Metal hardware alpha-to-coverage stays off to avoid
    // filtering the shader-produced mask a second time.
    system_constants.sample_count_log2[0] =
        pipeline_raster_state.sample_count_log2_x;
    system_constants.sample_count_log2[1] =
        pipeline_raster_state.sample_count_log2_y;
    system_constants.alpha_to_mask =
        alpha_to_mask_effects ? pipeline_raster_state.alpha_to_mask : 0u;
    // Texture signedness / gamma (8 bits per fetch constant): tells the PS/VS
    // to decode gamma-signed fetches (TextureSign::kGamma) to linear on sample
    // and handle signed formats. Left zeroed, every gamma texture (incl. the
    // resolved scene the composite samples) was read raw.
    // Unsigned fixed-point integer texture scaling
    // (openspec/changes/implement-unsigned-integer-texture-scaling).
    // metal_texture_integer_scale=false is the EXACT rollback: no scale is
    // published, so every fetch reads a zero packed value and takes the
    // shader's uniform early-out, leaving output identical to before this
    // capability existed. The shader ABI is emitted either way, so the rollback
    // does not change which cached shaders are valid.
    const bool integer_texture_scaling_enabled =
        cvars::metal_texture_integer_scale;
    if (scaled_session && texture_cache_) {
      SyncDrawFetchRouteEpoch();
    }
    auto fill_texture_signs = [&](MetalShader* shader) {
      if (!shader) return;
      for (const auto& binding : shader->GetTextureBindingsAfterTranslation()) {
        uint32_t fc = binding.fetch_constant;
        const bool signs_known =
            fc < 32 && (fetch_plain_known_mask_ & (1u << fc));
        uint32_t signs;
        if (signs_known) {
          signs = fetch_static_info_[fc].swizzled_signs;
          system_constants.texture_swizzled_signs[fc >> 2] |=
              signs << ((fc & 3) * 8);
          if (integer_texture_scaling_enabled &&
              fc < kMetalIntegerScaleSlotCount) {
            system_constants.texture_integer_scale_bits[fc] =
                fetch_static_info_[fc].integer_scale_bits;
          }
        } else {
          auto fetch = regs.GetTextureFetch(fc);
          signs = texture_util::SwizzleSigns(fetch);
          system_constants.texture_swizzled_signs[fc >> 2] |=
              signs << ((fc & 3) * 8);
          if (integer_texture_scaling_enabled) {
            PublishIntegerScaleBits(fc, fetch, uint8_t(signs),
                                    system_constants.texture_integer_scale_bits,
                                    kMetalIntegerScaleSlotCount,
                                    cvars::dxbc_implicit_lod);
          }
        }
        // Draw resolution scaling: reuse cached fetch-route snapshot_at_scale
        // (same 3-value ClassifyFetchService check, avoids 20k+/frame uncached
        // hash lookups at 3x resolution).
        if (scaled_session && texture_cache_ &&
            fc < xenos::kTextureFetchConstantCount &&
            GetDrawFetchRoute(fc, binding.is_signed).snapshot_at_scale) {
          system_constants.textures_resolution_scaled |= uint32_t(1) << fc;
        }
      }
    };
    fill_texture_signs(vertex_shader);
    fill_texture_signs(pixel_shader);
    // Color exponent bias multiplies the pixel output: color_exp_bias is a
    // signed 6-bit exponent (-32..31), so 2^bias is an exact IEEE-754 float32
    // exponent bit pattern without calling libm std::ldexp 4x per draw.
    for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
      const uint32_t exp_bits =
          uint32_t(127 + int32_t(color_infos[i].color_exp_bias)) << 23;
      float exp_scale;
      std::memcpy(&exp_scale, &exp_bits, sizeof(exp_scale));
      system_constants.color_exp_bias[i] = exp_scale;
    }
    // Index/vfetch helpers used by the vertex shader. The endian here must
    // describe the index buffer AS BOUND, not the guest's: our draw paths
    // CPU-swap the guest indices into the upload arena (SwapIndicesInto /
    // the fan expansion), so the value reaching SV_VertexID is already
    // host-order. Passing the guest endianness made the translated VS swap
    // it AGAIN — every indexed draw fetched byte-swapped vertex slots
    // (terrain chunks as giant wedges; chunks whose swapped indices left
    // the lattice rasterized nothing).
    //
    // Tessellated draws keep the SAME convention (design D5 endian decision):
    // the index/factor stream is CPU-swapped into the arena too, so the
    // prebuilt tess VS's in-shader XeEndianSwap32 sees kNone and is the
    // identity. Publishing the guest endian here while binding a pre-swapped
    // stream would double-swap every adaptive factor silently.
    //
    // The exception is a direct-bound draw (above): its raw guest indices are
    // bound unswapped, so the shader swaps them.
    system_constants.vertex_index_endian =
        direct_index ? direct_index_endian : xenos::Endian::kNone;
    system_constants.vertex_index_offset =
        system_constant_guest_state.vertex_index_offset;
    system_constants.vertex_index_min =
        system_constant_guest_state.vertex_index_min;
    system_constants.vertex_index_max =
        system_constant_guest_state.vertex_index_max;
    // PP3-auto: only the synthetic final vertex of a routed line loop remaps to
    // guest vertex 0. memset above keeps this 0 (a shader no-op) for every
    // non-loop draw.
    if (auto_line_loop_route) {
      system_constants.line_loop_closing_index = pp_result.line_loop_closing_index;
    }
    // Tessellation factor range (task 4.3, XeniOS :8241-8251): min/max =
    // VGT_HOS_{MIN,MAX}_TESS_LEVEL + 1. The +1 for the RANGE happens on the
    // CPU here; the adaptive per-edge +1 happens in the prebuilt VS. Only
    // tessellation pipelines read the field, and the constants block is
    // rebuilt per draw, so the assignment is gated to keep the OFF arm's
    // upload bytes bit-identical to HEAD.
    if (d.apply_host_depth_polygon_offset) {
      const float scale_factor =
          float(std::max(draw_resolution_scale_x_, draw_resolution_scale_y_));
      system_constants.edram_poly_offset_front_scale =
          d.host_depth_polygon_offset.front_scale * scale_factor;
      system_constants.edram_poly_offset_front_offset =
          d.host_depth_polygon_offset.front_offset;
      system_constants.edram_poly_offset_back_scale =
          d.host_depth_polygon_offset.back_scale * scale_factor;
      system_constants.edram_poly_offset_back_offset =
          d.host_depth_polygon_offset.back_offset;
    }
    if (use_tessellation_emulation) {
      system_constants.tessellation_factor_range_min =
          regs.Get<float>(XE_GPU_REG_VGT_HOS_MIN_TESS_LEVEL) + 1.0f;
      system_constants.tessellation_factor_range_max =
          regs.Get<float>(XE_GPU_REG_VGT_HOS_MAX_TESS_LEVEL) + 1.0f;
    }

    bool primitive_polygonal = draw_util::IsPrimitivePolygonal(regs);

    // Set the host viewport from the integer part. Memexport passes have a
    // 1x1 attachment-less render area and rasterization disabled — the guest
    // viewport would exceed the pass bounds (validation error) and shades
    // nothing anyway.
    if (!memexport_draw && viewport_info.xy_extent[0] &&
        viewport_info.xy_extent[1]) {
      MTLViewport vp;
      vp.originX = viewport_info.xy_offset[0];
      vp.originY = viewport_info.xy_offset[1];
      vp.width = viewport_info.xy_extent[0];
      vp.height = viewport_info.xy_extent[1];
      vp.znear = viewport_info.z_min;
      vp.zfar = viewport_info.z_max;
      EncoderFixedState& fs = encoder_fixed_state_;
      const double vp_values[6] = {vp.originX, vp.originY, vp.width,
                                   vp.height,  vp.znear,   vp.zfar};
      if (!fs.viewport_valid ||
          std::memcmp(fs.viewport, vp_values, sizeof(vp_values))) {
        es.SetViewport(vp);
        std::memcpy(fs.viewport, vp_values, sizeof(vp_values));
        fs.viewport_valid = true;
      }
    } else if (!memexport_draw && !vertex_shader->memexport_eM_written()) {
      // A zero-extent viewport rasterizes nothing (D3D12 sets it as is).
      // Metal can't take a zero-size viewport, and skipping setViewport
      // would draw through the previous one, so the draw is a no-op, like
      // both faces culled. A vertex shader that exports to memory still
      // draws, so its exports run.
      RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect, "zero-viewport");
      return false;
    }
    // Apply Xenos polygon culling and front-face winding per normal draw.
    // Metal encoder state persists across draws, so non-polygons explicitly
    // restore no-cull/CCW rather than inheriting the preceding triangle state.
    // Both guest faces culled is a successful raster no-op. Memexport bypasses
    // raster state because its vertex-stage shared-memory stores must execute.
    if (!memexport_draw) {
      MetalDepthClipMode depth_clip_mode = GetMetalDepthClipMode(
          regs.Get<reg::PA_CL_CLIP_CNTL>());
      // force_depth_clamp (per-title config): host depth clamping in place of
      // near/far clipping while the guest keeps X/Y/W clipping, as the Vulkan
      // backend does. Rise of the Tomb Raider's colour-grading LUT slices are
      // drawn at Z/W = -9 and every backend that clips Z drops them.
      EncoderFixedState& fs = encoder_fixed_state_;
      const MTLDepthClipMode metal_clip =
          (depth_clip_mode == MetalDepthClipMode::kClamp ||
           cvars::force_depth_clamp)
              ? MTLDepthClipModeClamp
              : MTLDepthClipModeClip;
      if (fs.depth_clip != int32_t(metal_clip)) {
        es.SetDepthClipMode(metal_clip);
        fs.depth_clip = int32_t(metal_clip);
      }
      MetalCullFrontFaceState face_state = GetMetalCullFrontFaceState(
          regs.Get<reg::PA_SU_SC_MODE_CNTL>(), primitive_polygonal);
      if (face_state.culls_all()) {
        return false;
      }
      MTLCullMode cull_mode = MTLCullModeNone;
      if (face_state.cull_mode == MetalCullMode::kFront) {
        cull_mode = MTLCullModeFront;
      } else if (face_state.cull_mode == MetalCullMode::kBack) {
        cull_mode = MTLCullModeBack;
      }
      if (fs.cull != int32_t(cull_mode)) {
        es.SetCullMode(cull_mode);
        fs.cull = int32_t(cull_mode);
      }
      const MTLWinding winding = face_state.front_face_clockwise
                                     ? MTLWindingClockwise
                                     : MTLWindingCounterClockwise;
      if (fs.winding != int32_t(winding)) {
        es.SetFrontFacingWinding(winding);
        fs.winding = int32_t(winding);
      }

      // Apply a complete fill/depth-bias value every draw so state cannot leak
      // across guest transitions or newly opened render encoders. The slope
      // scales with the larger draw resolution scale axis, as on D3D12.
      float polygon_offset_scale = 0.0f;
      float polygon_offset = 0.0f;
      draw_util::GetPreferredFacePolygonOffset(
          regs, primitive_polygonal, polygon_offset_scale, polygon_offset);
      MetalFillDepthBiasState fill_bias = GetMetalFillDepthBiasState(
          regs.Get<reg::PA_SU_SC_MODE_CNTL>(), primitive_polygonal,
          regs.Get<reg::RB_DEPTH_INFO>().depth_format, polygon_offset_scale,
          polygon_offset,
          std::max(draw_resolution_scale_x_, draw_resolution_scale_y_));
      if (d.apply_host_depth_polygon_offset) {
        fill_bias.depth_bias_constant = 0.0f;
        fill_bias.depth_bias_slope = 0.0f;
      }
      const MTLTriangleFillMode fill_mode =
          fill_bias.triangle_fill_mode == MetalTriangleFillMode::kLines
              ? MTLTriangleFillModeLines
              : MTLTriangleFillModeFill;
      if (fs.fill != int32_t(fill_mode)) {
        es.SetTriangleFillMode(fill_mode);
        fs.fill = int32_t(fill_mode);
      }
      const float depth_bias[2] = {fill_bias.depth_bias_constant,
                                   fill_bias.depth_bias_slope};
      if (!fs.depth_bias_valid ||
          std::memcmp(fs.depth_bias, depth_bias, sizeof(depth_bias))) {
        es.SetDepthBias(fill_bias.depth_bias_constant,
                        fill_bias.depth_bias_slope, 0.0f);
        std::memcpy(fs.depth_bias, depth_bias, sizeof(depth_bias));
        fs.depth_bias_valid = true;
      }
    }
    // Stage 17: apply the guest scissor on every normal raster draw. Shared
    // draw_util owns Xenos window/screen/offset/pitch semantics; the Metal-only
    // helper then intersects that result with every active attachment so the
    // MTLScissorRect is validation-safe without expanding guest coverage.
    // Memexport is intentionally excluded: its vertex-stage stores must execute
    // even though raster output is irrelevant.
    if (!memexport_draw) {
      uint32_t render_width = UINT32_MAX;
      uint32_t render_height = UINT32_MAX;
      bool have_render_extent = false;
      void* extent_key[5] = {};
      if (have_color) {
        for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
          extent_key[i] = render_target_cache_->current_color_texture(i, nullptr);
        }
      }
      if (depth_bound) {
        extent_key[4] = render_target_cache_->current_depth_texture();
      }
      EncoderFixedState& efs = encoder_fixed_state_;
      if (efs.extent_valid &&
          !std::memcmp(efs.extent_key, extent_key, sizeof(extent_key))) {
        render_width = efs.extent_width;
        render_height = efs.extent_height;
        have_render_extent = true;
      } else {
        for (void* texture_ptr : extent_key) {
          if (!texture_ptr) {
            continue;
          }
          __unsafe_unretained id<MTLTexture> texture =
              (__bridge id<MTLTexture>)texture_ptr;
          render_width = std::min(render_width, uint32_t(texture.width));
          render_height = std::min(render_height, uint32_t(texture.height));
          have_render_extent = true;
        }
        if (have_render_extent) {
          std::memcpy(efs.extent_key, extent_key, sizeof(extent_key));
          efs.extent_width = render_width;
          efs.extent_height = render_height;
          efs.extent_valid = true;
        }
      }
      if (pixel_export_only) {
        // The scratch depth is the pass's whole render area.
        render_width = pixel_export_extent_[0];
        render_height = pixel_export_extent_[1];
        have_render_extent = true;
      }
      if (!have_render_extent) {
        RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect,
                       "empty-render-extent");
        return false;
      }
      draw_util::Scissor guest_scissor;
      draw_util::GetScissor(regs, guest_scissor, true,
                            window_offset_tiles != 0);
      // Scale the guest scissor by the same factor as the viewport: the draw
      // resolution scale, times the fold scale of an MSAA clear folded into
      // the 1x view (identity at 1x otherwise).
      guest_scissor.offset[0] *= msaa_fold_scale_x * draw_resolution_scale_x_;
      guest_scissor.extent[0] *= msaa_fold_scale_x * draw_resolution_scale_x_;
      guest_scissor.offset[1] *= msaa_fold_scale_y * draw_resolution_scale_y_;
      guest_scissor.extent[1] *= msaa_fold_scale_y * draw_resolution_scale_y_;
      MetalScissorRect metal_scissor = ClampScissorToRenderExtent(
          guest_scissor, render_width, render_height);
      if (metal_scissor.empty()) {
        // Empty guest coverage is a successful no-op, not a backend failure.
        return false;
      }
      MTLScissorRect scissor_rect{metal_scissor.x, metal_scissor.y,
                                  metal_scissor.width, metal_scissor.height};
      EncoderFixedState& fs = encoder_fixed_state_;
      const uint64_t scissor_values[4] = {
          uint64_t(scissor_rect.x), uint64_t(scissor_rect.y),
          uint64_t(scissor_rect.width), uint64_t(scissor_rect.height)};
      if (!fs.scissor_valid ||
          std::memcmp(fs.scissor, scissor_values, sizeof(scissor_values))) {
        es.SetScissorRect(scissor_rect);
        std::memcpy(fs.scissor, scissor_values, sizeof(scissor_values));
        fs.scissor_valid = true;
      }
      draw_host_x0 = uint32_t(metal_scissor.x);
      draw_host_y0 = uint32_t(metal_scissor.y);
      draw_host_y1 = uint32_t(metal_scissor.y + metal_scissor.height);
      draw_full_width = metal_scissor.x == 0 &&
                        uint32_t(metal_scissor.width) >= render_width;
    }
  DrawTraceMilestone("before-rt-probe");
    // Diagnostic (scene depth stuck at clear): log each unique depth
    // configuration of depth-bound draws once (capped at 24) — z range, func,
    // write, target.
    if (depth_bound) {
      static std::unordered_set<uint64_t> s_seen_zcfg;
      static uint64_t s_last_zcfg = ~uint64_t(0);
      if (s_seen_zcfg.size() < 24) {
        uint64_t zcfg = (uint64_t(norm_depth.value) << 32) ^
                        uint64_t(viewport_info.z_min * 1000) ^
                        (uint64_t(viewport_info.z_max * 1000) << 10) ^
                        (render_target_cache_->current_attachment_key() << 20);
        if (zcfg != s_last_zcfg &&
            (s_last_zcfg = zcfg, s_seen_zcfg.insert(zcfg).second)) {
          XELOGI(
              "MetalZCfg: z=({},{}) zfunc={} zwrite={} ext=({},{}) color={} "
              "clear={:08X}",
              viewport_info.z_min, viewport_info.z_max,
              uint32_t(norm_depth.zfunc), uint32_t(norm_depth.z_write_enable),
              viewport_info.xy_extent[0], viewport_info.xy_extent[1],
              have_color, regs[XE_GPU_REG_RB_DEPTH_CLEAR]);
        }
      }
    }
    // Bring-up diagnostic: log the transform of the first few draws of the
    // session (any primitive type) to catch off-screen / degenerate output.
    if (tri_log_count_ < 12) {
      ++tri_log_count_;
      XELOGI(
          "MetalCommandProcessor: DRAW {} prim={} idx={} clipdis={} imask={:X} "
          "pgen={} ext=({},{}) z=({},{}) ndc_s=({},{},{}) ndc_o=({},{},{}) "
          "flags={:X} ps_xlat={} depth={}",
          tri_log_count_, uint32_t(prim_type), index_buffer_info != nullptr,
          uint32_t(regs.Get<reg::PA_CL_CLIP_CNTL>().clip_disable),
          interpolator_mask, ps_param_gen_pos, viewport_info.xy_extent[0],
          viewport_info.xy_extent[1], viewport_info.z_min, viewport_info.z_max,
          viewport_info.ndc_scale[0], viewport_info.ndc_scale[1],
          viewport_info.ndc_scale[2], viewport_info.ndc_offset[0],
          viewport_info.ndc_offset[1], viewport_info.ndc_offset[2],
          system_constants.flags, ps_translation != nullptr, depth_bound);
    }
  }
  static_assert(sizeof(system_constants) <= sizeof(last_system_constants_bytes_),
                "last_system_constants_bytes_ too small for SystemConstants");
  if (s_const_alloc_cache && last_system_alloc_valid_ &&
      std::memcmp(last_system_constants_bytes_, &system_constants,
                  sizeof(system_constants)) == 0) {
    system_alloc = last_system_alloc_;
  } else {
    if (!ArenaAllocate(sizeof(system_constants), 256, &system_alloc)) {
      RecordDrawSkip(MetalDrawSkipReason::kResourceFailure, "sysconst-alloc");
      return false;
    }
    std::memcpy(system_alloc.cpu_ptr, &system_constants,
                sizeof(system_constants));
    if (s_const_alloc_cache) {
      std::memcpy(last_system_constants_bytes_, &system_constants,
                  sizeof(system_constants));
      last_system_alloc_ = system_alloc;
      last_system_alloc_valid_ = true;
    }
  }
  if (s_const_alloc_cache && last_system_alloc_valid_ &&
      !memexport_draw && !pixel_export_only &&
      !use_tessellation_emulation && !use_geometry_emulation &&
      !auto_line_loop_route &&
      prim_type != xenos::PrimitiveType::kRectangleList &&
      tri_log_count_ >= 12) {
    sysconst_fast_.valid = true;
    sysconst_fast_.draw_state_reg_gen = draw_state_reg_gen_;
    sysconst_fast_.fetch_static_info_gen = fetch_static_info_gen_;
    sysconst_fast_.encoder = (__bridge void*)encoder;
    sysconst_fast_.prim_type = prim_type;
    sysconst_fast_.memexport_raster_routed = memexport_raster_routed;
    sysconst_fast_.window_offset_tiles = window_offset_tiles;
    sysconst_fast_.msaa_fold_scale_x = msaa_fold_scale_x;
    sysconst_fast_.msaa_fold_scale_y = msaa_fold_scale_y;
    sysconst_fast_.msaa_fold_pin_depth = msaa_fold_pin_depth;
    sysconst_fast_.msaa_fold_pin_ndc_z = msaa_fold_pin_ndc_z;
    sysconst_fast_.depth_bound = depth_bound;
    sysconst_fast_.color_bound = color_bound;
    sysconst_fast_.have_color = have_color;
    sysconst_fast_.normalized_color_mask = normalized_color_mask;
    sysconst_fast_.vertex_shader = vertex_shader;
    sysconst_fast_.pixel_shader = pixel_shader;
    sysconst_fast_.direct_index = direct_index;
    sysconst_fast_.direct_index_endian = direct_index_endian;
    sysconst_fast_.apply_host_depth_polygon_offset =
        d.apply_host_depth_polygon_offset;
    sysconst_fast_.sample_count_log2_x =
        pipeline_raster_state.sample_count_log2_x;
    sysconst_fast_.sample_count_log2_y =
        pipeline_raster_state.sample_count_log2_y;
    sysconst_fast_.alpha_to_mask = pipeline_raster_state.alpha_to_mask;
    sysconst_fast_.textures_resolution_scaled =
        system_constants.textures_resolution_scaled;
    sysconst_fast_.vertex_index_offset = system_constants.vertex_index_offset;
    sysconst_fast_.vertex_index_min = system_constants.vertex_index_min;
    sysconst_fast_.vertex_index_max = system_constants.vertex_index_max;
    sysconst_fast_.draw_host_x0 = draw_host_x0;
    sysconst_fast_.draw_host_y0 = draw_host_y0;
    sysconst_fast_.draw_host_y1 = draw_host_y1;
    sysconst_fast_.draw_full_width = draw_full_width;
  } else {
    sysconst_fast_.valid = false;
  }
  }  // !sysconst_fast_handled

  // Float constants, packed per the shader's float_bitmap (b1). Vertex + pixel.
  auto marshal_floats = [&](const Shader::ConstantRegisterMap& map,
                            uint32_t reg_base, uint64_t dirty_bitmap[4],
                            uint64_t last_bitmap[4],
                            MetalUploadAllocation& last_alloc, bool& last_valid,
                            MetalUploadAllocation* out) -> bool {
    if (s_const_alloc_cache && last_valid &&
        last_bitmap[0] == map.float_bitmap[0] &&
        last_bitmap[1] == map.float_bitmap[1] &&
        last_bitmap[2] == map.float_bitmap[2] &&
        last_bitmap[3] == map.float_bitmap[3] &&
        ((dirty_bitmap[0] & map.float_bitmap[0]) |
         (dirty_bitmap[1] & map.float_bitmap[1]) |
         (dirty_bitmap[2] & map.float_bitmap[2]) |
         (dirty_bitmap[3] & map.float_bitmap[3])) == 0) {
      *out = last_alloc;
      return true;
    }
    uint32_t count = GetMetalPackedFloatConstantCount(map);
    uint32_t bytes = sizeof(float) * 4 * std::max(count, 1u);
    if (!ArenaAllocate(bytes, 256, out)) {
      return false;
    }
    if (!PackMetalFloatConstants(regs, map, reg_base, out->cpu_ptr, bytes)) {
      return false;
    }
    if (s_const_alloc_cache) {
      for (uint32_t i = 0; i < 4; ++i) {
        last_bitmap[i] = map.float_bitmap[i];
        dirty_bitmap[i] = 0;
      }
      last_alloc = *out;
      last_valid = true;
    }
    return true;
  };
  if (!marshal_floats(vs_map, XE_GPU_REG_SHADER_CONSTANT_000_X,
                      vs_float_dirty_bitmap_, last_vs_float_bitmap_,
                      last_vs_float_alloc_, last_vs_float_alloc_valid_,
                      &float_vertex_alloc)) {
    RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                   "float-consts-vs-alloc");
    return false;
  }
  if (pixel_shader) {
    if (!marshal_floats(pixel_shader->constant_register_map(),
                        XE_GPU_REG_SHADER_CONSTANT_256_X,
                        ps_float_dirty_bitmap_, last_ps_float_bitmap_,
                        last_ps_float_alloc_, last_ps_float_alloc_valid_,
                        &float_pixel_alloc)) {
      RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                     "float-consts-ps-alloc");
      return false;
    }
  }

  // Bool/loop (b2), fetch (b3) — verbatim register blocks.
  if (s_const_alloc_cache && last_bool_loop_alloc_valid_ &&
      !bool_loop_constants_dirty_) {
    bool_loop_alloc = last_bool_loop_alloc_;
  } else {
    if (!ArenaAllocate(kMetalBoolLoopConstantsSize, 256, &bool_loop_alloc)) {
      RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                     "boolloop-fetch-alloc");
      return false;
    }
    std::memcpy(bool_loop_alloc.cpu_ptr,
                &regs[XE_GPU_REG_SHADER_CONSTANT_BOOL_000_031],
                kMetalBoolLoopConstantsSize);
    if (s_const_alloc_cache) {
      last_bool_loop_alloc_ = bool_loop_alloc;
      last_bool_loop_alloc_valid_ = true;
      bool_loop_constants_dirty_ = false;
    }
  }
  const bool have_vfetch_renames = !draw_vfetch_renames_.empty();
  if (s_const_alloc_cache && last_fetch_alloc_valid_ &&
      !fetch_constants_dirty_ && !have_vfetch_renames) {
    fetch_alloc = last_fetch_alloc_;
  } else {
    if (!ArenaAllocate(kMetalFetchConstantsSize, 256, &fetch_alloc)) {
      RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                     "boolloop-fetch-alloc");
      return false;
    }
    std::memcpy(fetch_alloc.cpu_ptr,
                &regs[XE_GPU_REG_SHADER_CONSTANT_FETCH_00_0],
                kMetalFetchConstantsSize);
    if (s_const_alloc_cache && !have_vfetch_renames) {
      last_fetch_alloc_ = fetch_alloc;
      last_fetch_alloc_valid_ = true;
      fetch_constants_dirty_ = false;
    }
  }
  DrawTraceMilestone("after-marshal");
  // Vertex-fetch renames: point this draw's renamed fetch constants at the
  // arena copy (this draw's marshalled block only; the register file is
  // untouched).
  for (const DrawVfetchRename& r : draw_vfetch_renames_) {
    uint32_t* words = static_cast<uint32_t*>(fetch_alloc.cpu_ptr);
    const uint32_t index = r.fetch_constant * 2u;
    if (index + 1 >= kMetalFetchConstantsSize / sizeof(uint32_t)) {
      continue;
    }
    xenos::xe_gpu_vertex_fetch_t vf;
    std::memcpy(&vf, &words[index], sizeof(vf));
    const uint32_t fetch_base = vf.address << 2;
    if (fetch_base < r.guest_start || fetch_base >= r.guest_start + r.length) {
      continue;
    }
    vf.address = (r.buffer_offset + (fetch_base - r.guest_start)) >> 2;
    std::memcpy(&words[index], &vf, sizeof(vf));
  }

  d.is_color_depth_restore = is_color_depth_restore;
  return true;
}

bool MetalCommandProcessor::IssueDrawBindDescriptorsAndTessellate(
    DrawContext& d) {
  const auto& regs = *register_file_;
  const auto prim_type = d.prim_type;
  const uint32_t index_count = d.index_count;
  IndexBufferInfo* const index_buffer_info = d.index_buffer_info;
  MetalShader* const vertex_shader = d.vertex_shader;
  MetalShader* const pixel_shader = d.pixel_shader;
  const bool use_tessellation_emulation = d.use_tessellation_emulation;
  const auto& tess_pp = d.tess_pp;
  const bool rect_strip_route = d.rect_strip_route;
  const bool memexport_draw = d.memexport_draw;
  const bool memexport_raster_routed = d.memexport_raster_routed;
  const auto& system_alloc = d.system_alloc;
  const auto& float_vertex_alloc = d.float_vertex_alloc;
  const auto& float_pixel_alloc = d.float_pixel_alloc;
  const auto& bool_loop_alloc = d.bool_loop_alloc;
  const auto& fetch_alloc = d.fetch_alloc;
  static const bool s_memexport_log =
      std::getenv("XE_METAL_MEMEXPORT_LOG") != nullptr;
  // Descriptor indices (b4): for each texture binding, resolve its guest fetch
  // constant to a bindless view-heap slot (real texture, or 0=null/gray if the
  // format isn't supported yet); for each sampler binding, a sampler-heap slot
  // built from the binding's filters (fetch-constant filters where the shader
  // says kUseFetchConst) + the fetch constant's clamp modes. Texture and
  // sampler bindings share one bindless index space (disjoint indices).
  SyncDrawFetchRouteEpoch();
  texture_cache_->ResetActive();
  uint32_t marshal_bytes = 0;
  uint32_t marshal_stage = 0;
  auto marshal_desc_indices = [&](MetalShader* shader,
                                  MetalUploadAllocation* out) -> bool {
    // The cbuffer must cover every FLAT INDEX the translated shader reads:
    // [0, max bindless_descriptor_index]. The translator's index space can be
    // SPARSE (JC2's exposure shader assigns 1..6 with no 0: 4 textures + 2
    // samplers but max index 6), so sizing by list-count under-allocates and
    // the shader reads adjacent arena bytes as a descriptor-heap index — a
    // wild texture pointer and a GPU page fault (the live JC2
    // lost-command-buffer storm). Unassigned gaps read 0 = the null
    // texture/sampler slot, which is always valid.
    // Fast path for shaders with zero texture & sampler bindings (most vertex
    // shaders): reuse a single 4-byte zero allocation per command buffer.
    if (!shader || (shader->GetTextureBindingsAfterTranslation().empty() &&
                    shader->GetSamplerBindingsAfterTranslation().empty())) {
      marshal_bytes = uint32_t(sizeof(uint32_t));
      std::vector<uint32_t>& scratch = bind_index_scratch_[marshal_stage];
      scratch.assign(1, 0u);
      if (last_empty_desc_alloc_valid_) {
        *out = last_empty_desc_alloc_;
        return true;
      }
      if (!ArenaAllocate(sizeof(uint32_t), 256, out)) {
        return false;
      }
      *static_cast<uint32_t*>(out->cpu_ptr) = 0u;
      last_empty_desc_alloc_ = *out;
      last_empty_desc_alloc_valid_ = true;
      return true;
    }
    MetalDescriptorIndexPlan plan;
    if (shader) {
      const auto& texture_bindings = shader->GetTextureBindingsAfterTranslation();
      const auto& sampler_bindings = shader->GetSamplerBindingsAfterTranslation();
      DescriptorPlanMemo& plan_memo =
          descriptor_plan_memo_[shader->type() == xenos::ShaderType::kPixel];
      if (plan_memo.shader == shader &&
          plan_memo.textures == texture_bindings.data() &&
          plan_memo.texture_count == texture_bindings.size() &&
          plan_memo.samplers == sampler_bindings.data() &&
          plan_memo.sampler_count == sampler_bindings.size()) {
        plan.count = plan_memo.plan_count;
        plan.valid = plan_memo.plan_valid;
      } else {
        plan = GetMetalDescriptorIndexPlan(texture_bindings, sampler_bindings);
        plan_memo.shader = shader;
        plan_memo.textures = texture_bindings.data();
        plan_memo.texture_count = texture_bindings.size();
        plan_memo.samplers = sampler_bindings.data();
        plan_memo.sampler_count = sampler_bindings.size();
        plan_memo.plan_count = plan.count;
        plan_memo.plan_valid = plan.valid;
      }
      if (!plan.valid) {
        XELOGW("MetalCommandProcessor: skipping draw with invalid {} descriptor "
               "index layout",
               shader->type() == xenos::ShaderType::kPixel ? "pixel" : "vertex");
        return false;
      }
    }
    const uint32_t count = plan.count;
    marshal_bytes = count * uint32_t(sizeof(uint32_t));
    if (!ArenaAllocate(count * sizeof(uint32_t), 256, out)) {
      return false;
    }
    // Built in cached memory and copied out once: the arena is
    // write-combined, so reading it back (the binding memo stores these) is
    // uncached -- that readback alone was 11% of GTA IV's command processor.
    std::vector<uint32_t>& scratch = bind_index_scratch_[marshal_stage];
    scratch.resize(count);
    uint32_t* indices = scratch.data();
    if (!InitializeMetalDescriptorIndices(plan, indices, count * sizeof(uint32_t))) {
      return false;
    }
    // Fetch constants served an upscaled texture, which has one more level.
    uint32_t enhanced_fetch_mask = 0;
    if (shader) {
      for (const auto& binding : shader->GetTextureBindingsAfterTranslation()) {
        if (binding.bindless_descriptor_index < count) {
          if (binding.fetch_constant < xenos::kTextureFetchConstantCount &&
              GetDrawFetchRoute(binding.fetch_constant, binding.is_signed)
                  .dead_sign) {
            indices[binding.bindless_descriptor_index] = 0u;
            continue;
          }
          auto fetch = regs.GetTextureFetch(binding.fetch_constant);
          // C1T-R serve: indices the prepass prepared come from the shared
          // subclass; anything unserved (prep failure, invalidated between
          // prep and serve, faulted load) falls to the legacy path
          // unchanged.
          uint32_t routed_slot = 0;
          // A signed binding may share a mask bit with its unsigned twin;
          // the corridor test at serve keeps ordinary signed content on the
          // byte-exact legacy path (see FetchOverlapsPendingGpuCurrent).
          // Draw resolution scaling: a snapshot-served binding (bridge, exact
          // or scaled cover) can share a bit with a RAM-content twin; at scale
          // only the snapshot is scaled, so it serves from the snapshot, never
          // from the shared cache's 1x RAM load. Both properties come from
          // get_fetch_route (per-slot cached on unchanged fetch + epoch).
          bool route_masked = false;
          if (shared_texture_cache_ &&
              binding.fetch_constant < xenos::kTextureFetchConstantCount &&
              (draw_shared_route_mask_ & (1u << binding.fetch_constant))) {
            const FetchRouteCacheEntry& route =
                GetDrawFetchRoute(binding.fetch_constant, binding.is_signed);
            route_masked =
                !route.snapshot_at_scale &&
                (!binding.is_signed ||
                 (!route.corridor_required ||
                                     FetchOverlapsPendingGpuCurrent(fetch)));
          }
          if (route_masked) {
            routed_slot = shared_texture_cache_->GetServedSlot(
                binding.fetch_constant, binding.is_signed);
          }
          if (route_masked && !routed_slot && draw_gpu_ordering_active_) {
            // Ordering elided this draw's consumer wait on the strength of
            // buffer serving; a legacy fallback here would read unconverged
            // RAM. Fail closed, counted.
            static uint32_t s_fallback_logs = 0;
            if (s_fallback_logs++ < 32) {
              XELOGW(
                  "MetalSharedTex ORDERING-FALLBACK fc={} fmt={} base={:08X} "
                  "{}x{} signed={} draw={} verify_sub={} state: {}",
                  binding.fetch_constant, uint32_t(fetch.format),
                  fetch.base_address << 12, fetch.size_2d.width + 1,
                  fetch.size_2d.height + 1, binding.is_signed ? 1 : 0,
                  trace_draw_index_, draw_route_verify_submission_,
                  shared_texture_cache_->DescribeServeState(
                      binding.fetch_constant, binding.is_signed));
            }
            RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                           "ordering-route-fallback");
            return false;
          }
          uint32_t texture_slot = routed_slot;
          if (!texture_slot) {
            // A failed shared-cache candidate may still have a correct legacy
            // fallback. Only propagate failure if that fallback also can't
            // create the required object or heap slot.
            texture_cache_->ClearBindingAllocationFailure();
            bool enhanced = false;
            texture_slot = texture_cache_->GetTextureSlot(
                fetch, binding.is_signed,
                texture_cache_->EnhancementCandidate(fetch,
                                                     binding.is_signed) &&
                    metal::EnhancementSamplingEligible(
                        *shader, binding.fetch_constant, fetch,
                        cvars::texture_point_snap),
                &enhanced);
            if (enhanced) {
              enhanced_fetch_mask |= 1u << binding.fetch_constant;
            }
            if (texture_cache_->binding_allocation_failed()) {
              XELOGW("MetalCommandProcessor: skipping draw after texture "
                     "binding allocation failure");
              return false;
            }
          }
          indices[binding.bindless_descriptor_index] = texture_slot;
        }
      }
      for (const auto& sb : shader->GetSamplerBindingsAfterTranslation()) {
        if (sb.bindless_descriptor_index >= count) {
          continue;
        }
        if (sb.fetch_constant < xenos::kTextureFetchConstantCount) {
          const uint32_t fc = sb.fetch_constant;
          const uint32_t fc_bit = 1u << fc;
          FetchSamplerCacheEntry& sc = fetch_sampler_cache_[fc];
          if ((fetch_sampler_valid_mask_ & fc_bit) == 0) {
            auto f = regs.GetTextureFetch(fc);
            xenos::ClampMode ncx, ncy, ncz;
            texture_util::GetClampModesForDimension(f, ncx, ncy, ncz);
            uint32_t nmin_level = 0, nmax_level = 0;
            texture_util::GetSubresourcesFromFetchConstant(
                f, nullptr, nullptr, nullptr, nullptr, nullptr, &nmin_level,
                &nmax_level);
            const bool border_used = xenos::ClampModeUsesBorder(ncx) ||
                                     xenos::ClampModeUsesBorder(ncy) ||
                                     xenos::ClampModeUsesBorder(ncz);
            sc.ncx = uint8_t(ncx);
            sc.ncy = uint8_t(ncy);
            sc.ncz = uint8_t(ncz);
            sc.border = border_used ? uint8_t(f.border_color) : 0u;
            sc.force_bc_w = border_used ? uint8_t(f.force_bc_w_to_max) : 0u;
            sc.nmin_level = uint8_t(nmin_level);
            sc.nmax_level = uint8_t(nmax_level);
            sc.fetch_mag = uint8_t(f.mag_filter);
            sc.fetch_min = uint8_t(f.min_filter);
            sc.fetch_mip = uint8_t(f.mip_filter);
            sc.fetch_aniso = uint8_t(f.aniso_filter);
            fetch_sampler_valid_mask_ |= fc_bit;
          }
          const uint32_t mag =
              sb.mag_filter == xenos::TextureFilter::kUseFetchConst
                  ? uint32_t(sc.fetch_mag)
                  : uint32_t(sb.mag_filter);
          const uint32_t mn =
              sb.min_filter == xenos::TextureFilter::kUseFetchConst
                  ? uint32_t(sc.fetch_min)
                  : uint32_t(sb.min_filter);
          const uint32_t mip =
              sb.mip_filter == xenos::TextureFilter::kUseFetchConst
                  ? uint32_t(sc.fetch_mip)
                  : uint32_t(sb.mip_filter);
          const uint32_t an =
              sb.aniso_filter == xenos::AnisoFilter::kUseFetchConst
                  ? uint32_t(sc.fetch_aniso)
                  : uint32_t(sb.aniso_filter);
          const uint32_t base_map =
              mip == uint32_t(xenos::TextureFilter::kBaseMap) ? 1u : 0u;
          const uint64_t skey =
              (mag & 3u) | ((mn & 3u) << 2) | ((mip & 3u) << 4) |
              ((uint32_t(sc.ncx) & 7u) << 6) | ((uint32_t(sc.ncy) & 7u) << 9) |
              ((uint32_t(sc.ncz) & 7u) << 12) | ((an & 7u) << 15) |
              (uint64_t(sc.border & 3u) << metal::kMetalSamplerKeyBorderShift) |
              (uint64_t(sc.nmin_level & 15u) << 20) |
              (uint64_t(base_map) << 24) |
              (uint64_t(sc.force_bc_w & 1u)
               << metal::kMetalSamplerKeyForceBcWShift) |
              (uint64_t(
                   metal::EnhancementSamplerMax(
                       sc.nmax_level, (enhanced_fetch_mask & fc_bit) != 0) &
                   15u)
               << 26);
          uint32_t sampler_slot;
          if (!GetOrCreateSamplerSlot(skey, &sampler_slot)) {
            XELOGW("MetalCommandProcessor: skipping draw after sampler binding "
                   "allocation failure");
            return false;
          }
          indices[sb.bindless_descriptor_index] = sampler_slot;
          continue;
        }
        auto f = regs.GetTextureFetch(sb.fetch_constant);
        auto resolve_filter = [](xenos::TextureFilter binding_filter,
                                 uint32_t fetch_filter) {
          return binding_filter == xenos::TextureFilter::kUseFetchConst
                     ? fetch_filter
                     : uint32_t(binding_filter);
        };
        uint32_t mag = resolve_filter(sb.mag_filter, uint32_t(f.mag_filter));
        uint32_t mn = resolve_filter(sb.min_filter, uint32_t(f.min_filter));
        uint32_t mip = resolve_filter(sb.mip_filter, uint32_t(f.mip_filter));
        uint32_t an = sb.aniso_filter == xenos::AnisoFilter::kUseFetchConst
                          ? uint32_t(f.aniso_filter)
                          : uint32_t(sb.aniso_filter);
        // Sampler parameters follow the shared D3D12/Vulkan contract
        // (D3D12TextureCache::GetSamplerParameters / WriteSampler):
        //  - clamp modes normalized per dimension (unused axes and every cube
        //    axis are clamp-to-edge);
        //  - border color from the fetch only when a clamp uses the border;
        //  - LOD clamped to the normalized mip minimum; base-map pins the LOD
        //    to that level;
        //  - any anisotropy setting forces linear min/mag/mip and sets the
        //    max anisotropy.
        // The 2026-09-04 sampler census ranked what the previous raw key
        // dropped: JC2/Sonic/LEGO/RDR shadow maps are clamp-to-border with a
        // WHITE border (20k/9k bindings per frame; the default transparent
        // black border put everything outside the map in shadow), SF4/JC2/RDR
        // use anisotropy with point filters, RDR fetches with mip_min > 0.
        xenos::ClampMode ncx, ncy, ncz;
        texture_util::GetClampModesForDimension(f, ncx, ncy, ncz);
        uint32_t nmin_level = 0, nmax_level = 0;
        texture_util::GetSubresourcesFromFetchConstant(
            f, nullptr, nullptr, nullptr, nullptr, nullptr, &nmin_level,
            &nmax_level);
        const bool border_used = xenos::ClampModeUsesBorder(ncx) ||
                                 xenos::ClampModeUsesBorder(ncy) ||
                                 xenos::ClampModeUsesBorder(ncz);
        const uint32_t border = border_used ? uint32_t(f.border_color) : 0u;
        // force_bc_w_to_max: border alpha forced to 1 (shared contract); like
        // the colour it only matters when a clamp uses the border.
        const uint32_t force_bc_w =
            border_used ? uint32_t(f.force_bc_w_to_max) : 0u;
        const uint32_t base_map = mip == uint32_t(xenos::TextureFilter::kBaseMap)
                                      ? 1u
                                      : 0u;
        uint64_t skey;
        skey = (mag & 3) | ((mn & 3) << 2) | ((mip & 3) << 4) |
               ((uint32_t(ncx) & 7) << 6) | ((uint32_t(ncy) & 7) << 9) |
               ((uint32_t(ncz) & 7) << 12) | ((an & 7) << 15) |
               (uint64_t(border & 3) << metal::kMetalSamplerKeyBorderShift) |
               (uint64_t(nmin_level & 15) << 20) |
               (uint64_t(base_map) << 24) |
               (uint64_t(force_bc_w & 1)
                << metal::kMetalSamplerKeyForceBcWShift) |
               (uint64_t(nmax_level & 15) << 26);
        uint32_t sampler_slot;
        if (!GetOrCreateSamplerSlot(skey, &sampler_slot)) {
          XELOGW("MetalCommandProcessor: skipping draw after sampler binding "
                 "allocation failure");
          return false;
        }
        indices[sb.bindless_descriptor_index] = sampler_slot;
      }
    }
    if (count) {
      std::memcpy(out->cpu_ptr, indices, count * sizeof(uint32_t));
    }
    return true;
  };
  MetalUploadAllocation desc_idx_vertex_alloc{};
  MetalUploadAllocation desc_idx_pixel_alloc{};
  DrawTraceMilestone("before-marshal");
  // Binding memo: a draw whose texture inputs repeat the previous draw's, with
  // nothing in either texture cache or the producer state changed since,
  // resolves every binding to the same slots, so the previous index arrays and
  // residency list are reused (~70% of Burnout's draws: command processor 29-31
  // -> 27-28 ms/frame on the Mac Pro; Mafia II, GTA IV and Apple neutral). The
  // key holds the inputs and the state AFTER the previous draw's own
  // resolution. Verify mode found 0 mismatches in 16 titles (quick tier + Mafia
  // II).
  audit_draw_slots_.clear();
  // The key: fixed state compared as one block, plus "no fetch constant the
  // shaders read was written since the memo was stored" (WriteRegister marks
  // written slots in bind_memo_fetch_written_; storing clears it).
  auto build_bind_memo_key = [&](BindMemo::Key& key) {
    std::memset(&key, 0, sizeof(key));
    key.vertex_shader = vertex_shader;
    key.pixel_shader = pixel_shader;
    key.route_mask = draw_shared_route_mask_;
    key.flags = uint32_t(draw_gpu_ordering_active_) |
                (uint32_t(trace_writer_.is_open()) << 1);
    key.scale = draw_resolution_scale_x_ | (draw_resolution_scale_y_ << 16);
    key.pending_writebacks = uint32_t(pending_writebacks_.size());
    key.pending_memexports = uint32_t(pending_memexports_.size());
    key.submission = CurrentEncodingSubmission();
    key.binding_generation = texture_cache_->binding_generation();
    key.registry_epoch = texture_cache_->registry_epoch();
    key.serve_generation =
        shared_texture_cache_ ? shared_texture_cache_->serve_generation() : 0;
    key.authority_sequence = memory_authority_sequence_;
  };
  auto bind_memo_fetch_mask = [&]() {
    uint32_t mask = 0;
    for (MetalShader* shader : {vertex_shader, pixel_shader}) {
      if (!shader) {
        continue;
      }
      mask |= shader->GetPostTranslationTextureFetchMask();
      for (const auto& b : shader->GetSamplerBindingsAfterTranslation()) {
        mask |= 1u << (b.fetch_constant & 31);
      }
    }
    return mask;
  };
  BindMemo& memo = bind_memo_;
  bool memo_hit = false;
  if (memo.valid &&
      !(bind_memo_fetch_written_ & memo.fetch_mask) &&
      !texture_cache_->HasPendingInvalidations()) {
    BindMemo::Key key;
    build_bind_memo_key(key);
    memo_hit = !std::memcmp(&key, &memo.key, sizeof(key));
  }
  if (memo_hit) {
    ++memo.hits;
    if (memo.alloc_valid) {
      desc_idx_vertex_alloc = memo.alloc[0];
      desc_idx_pixel_alloc = memo.alloc[1];
    } else {
      for (uint32_t i = 0; i < 2; ++i) {
        MetalUploadAllocation* out =
            i ? &desc_idx_pixel_alloc : &desc_idx_vertex_alloc;
        const std::vector<uint32_t>& indices = memo.indices[i];
        if (!ArenaAllocate(uint32_t(indices.size() * sizeof(uint32_t)), 256,
                           out)) {
          RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                         "desc-index-alloc");
          return false;
        }
        std::memcpy(out->cpu_ptr, indices.data(),
                    indices.size() * sizeof(uint32_t));
      }
      memo.alloc[0] = desc_idx_vertex_alloc;
      memo.alloc[1] = desc_idx_pixel_alloc;
      memo.alloc_valid = true;
    }
    for (void* texture : memo.active) {
      texture_cache_->AddActiveTexture(texture);
    }
  } else {
    uint32_t desc_idx_bytes[2] = {};
    marshal_stage = 0;
    bool resolved = marshal_desc_indices(vertex_shader, &desc_idx_vertex_alloc);
    desc_idx_bytes[0] = marshal_bytes;
    marshal_stage = 1;
    resolved = resolved &&
               marshal_desc_indices(pixel_shader, &desc_idx_pixel_alloc);
    if (!resolved) {
      memo.valid = false;
      RecordDrawSkip(MetalDrawSkipReason::kResourceFailure, "desc-index-alloc");
      return false;
    }
    desc_idx_bytes[1] = marshal_bytes;
    const auto& active = texture_cache_->active_textures();
    ++memo.misses;
    for (uint32_t i = 0; i < 2; ++i) {
      const uint32_t* p = bind_index_scratch_[i].data();
      memo.indices[i].assign(p, p + desc_idx_bytes[i] / sizeof(uint32_t));
    }
    memo.active.assign(active.begin(), active.end());
    // The state as this draw's resolution left it.
    build_bind_memo_key(memo.key);
    if (memo.key.vertex_shader != memo.mask_vertex_shader ||
        memo.key.pixel_shader != memo.mask_pixel_shader) {
      memo.mask_vertex_shader = vertex_shader;
      memo.mask_pixel_shader = pixel_shader;
      memo.fetch_mask = bind_memo_fetch_mask();
    }
    memo.alloc[0] = desc_idx_vertex_alloc;
    memo.alloc[1] = desc_idx_pixel_alloc;
    memo.alloc_valid = true;
    bind_memo_fetch_written_ = 0;
    memo.valid = true;
  }

  // --- Build the top-level argument buffer from the root-layout authority. ---
  __unsafe_unretained id<MTLBuffer> view_heap = (__bridge id<MTLBuffer>)view_bindless_heap_;
  __unsafe_unretained id<MTLBuffer> sampler_heap = (__bridge id<MTLBuffer>)sampler_bindless_heap_;
  __unsafe_unretained id<MTLBuffer> system_view = (__bridge id<MTLBuffer>)system_view_tables_;
  __unsafe_unretained id<MTLBuffer> null_buffer = (__bridge id<MTLBuffer>)null_buffer_;
  // gpuAddress is an Objective-C call into the driver; these buffers are
  // long-lived, so their addresses are re-read only when a pointer changes.
  {
    void* const ptrs[4] = {view_bindless_heap_, sampler_bindless_heap_,
                           system_view_tables_, null_buffer_};
    if (std::memcmp(fixed_gpu_address_ptrs_, ptrs, sizeof(ptrs))) {
      std::memcpy(fixed_gpu_address_ptrs_, ptrs, sizeof(ptrs));
      fixed_gpu_addresses_[0] = [view_heap gpuAddress];
      fixed_gpu_addresses_[1] = [sampler_heap gpuAddress];
      fixed_gpu_addresses_[2] = [system_view gpuAddress];
      fixed_gpu_addresses_[3] = [null_buffer gpuAddress];
    }
  }
  uint64_t view_heap_gpu = fixed_gpu_addresses_[0];
  uint64_t sampler_heap_gpu = fixed_gpu_addresses_[1];
  uint64_t system_view_gpu = fixed_gpu_addresses_[2];
  uint64_t null_gpu = fixed_gpu_addresses_[3];

  // --- Host tessellation route: expand the patch stream (task 3.4). ---
  // Stages the guest control-point index / factor stream into host order with
  // the SAME staging primitive and stale-stream backstop as the mesh route,
  // runs the reference tessellator per patch, and writes the
  // XeTessellationVertex records + 32-bit triangle indices straight into
  // upload-arena transients. The records are exposed to the domain_as_vertex
  // vertex shader through a per-draw two-entry SRV space-0 table (entry 0 =
  // the shared-memory SRV, entry 1 = the records), so only routed draws
  // differ from the fixed system table (design D8).
  MetalUploadAllocation tess_host_records_alloc{};
  MetalUploadAllocation tess_host_indices_alloc{};
  MetalUploadAllocation tess_host_table_alloc{};
  uint32_t tess_host_index_count = 0;
  if (use_tessellation_emulation) {
    metal::MetalHostTessellationShape tess_shape;
    if (!metal::DescribeMetalHostTessellationShape(
            tess_pp.host_vertex_shader_type, tess_pp.tessellation_mode,
            &tess_shape)) {
      RecordDrawSkip(MetalDrawSkipReason::kTessellationUnsupportedShape,
                     "tess-host-shape");
      return false;
    }
    metal::MetalHostTessellationDrawInput tess_in{};
    tess_in.shape = tess_shape;
    tess_in.mode = tess_pp.tessellation_mode;
    tess_in.factor_range_min =
        regs.Get<float>(XE_GPU_REG_VGT_HOS_MIN_TESS_LEVEL) + 1.0f;
    tess_in.factor_range_max =
        regs.Get<float>(XE_GPU_REG_VGT_HOS_MAX_TESS_LEVEL) + 1.0f;
    {
      MetalSystemConstantGuestState tess_guest_state =
          GetMetalSystemConstantGuestState(regs);
      tess_in.index_offset = tess_guest_state.vertex_index_offset;
      tess_in.min_index = tess_guest_state.vertex_index_min;
      tess_in.max_index = tess_guest_state.vertex_index_max;
    }
    tess_in.stream = nullptr;
    tess_in.stream_32bit =
        tess_pp.host_index_format == xenos::IndexFormat::kInt32;
    tess_in.stream_word_count = tess_pp.host_draw_vertex_count;
    if (tess_pp.index_buffer_type ==
        PrimitiveProcessor::ProcessedIndexBufferType::kGuestDMA) {
      uint32_t index_size = tess_in.stream_32bit ? 4 : 2;
      uint32_t host_count = tess_pp.host_draw_vertex_count;
      uint32_t total = host_count * index_size;
      const void* guest_indices =
          memory_->TranslatePhysical(tess_pp.guest_index_base);
      if (!guest_indices) {
        RecordDrawSkip(MetalDrawSkipReason::kInvalidGuestState,
                       "tess-index-guest-null");
        return false;
      }
      // Fail-closed staleness backstop (identical to the mesh route's): a
      // pending memexport still owing these bytes to RAM means the barrier
      // did not converge them; skip rather than tessellate stale factors.
      {
        metal::MetalGuestStreamExtent staged_extent =
            metal::ComputeMetalIndexStreamExtent(
                tess_pp.guest_index_base, host_count, tess_in.stream_32bit);
        for (const PendingMemexport& pending : pending_memexports_) {
          if (!metal::MetalStreamReadWouldBeStale(staged_extent,
                                                  pending.base_address,
                                                  pending.size_bytes)) {
            continue;
          }
          XELOGE(
              "MetalMemexportRasterStale draw={} tessellation factor stream "
              "{:08X}(+{}) still owed by pending memexport {:08X}(+{}); "
              "skipping rather than tessellating from stale RAM",
              trace_draw_index_, staged_extent.base, staged_extent.size,
              pending.base_address, pending.size_bytes);
          RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                         "memexport-raster-stale-factor-stream");
          return false;
        }
      }
      host_tessellation_stream_scratch_.resize((total + 3) / 4 + 1);
      SwapIndicesInto(host_tessellation_stream_scratch_.data(), guest_indices,
                      host_count, tess_pp.host_index_format,
                      tess_pp.host_shader_index_endian);
      tess_in.stream = host_tessellation_stream_scratch_.data();
      if (s_memexport_log) {
        XELOGW(
            "MetalMemexportJoin draw={} consumer stream={:08X}(+{}) "
            "raw_guest_hash={:016X}",
            trace_draw_index_, tess_pp.guest_index_base, total,
            metal::MetalMemexportJoinHash(guest_indices, total));
      }
    } else if (tess_pp.index_buffer_type ==
                   PrimitiveProcessor::ProcessedIndexBufferType::
                       kHostConverted ||
               tess_pp.index_buffer_type ==
                   PrimitiveProcessor::ProcessedIndexBufferType::
                       kHostBuiltinForAuto) {
      // Tessellated strip / fan converted to a triangle list (Canary
      // 3eab2b8b3): the control-point indices come from this frame's
      // host-converted pool (in the endianness the processor reports, swapped
      // per element exactly like the non-tessellated converted draw) or from
      // the built-in auto fan table (host order). Both are staged into the
      // same scratch the guest-DMA stream uses, so the host tessellator sees
      // one stream convention.
      uint32_t index_size = tess_in.stream_32bit ? 4 : 2;
      uint32_t host_count = tess_pp.host_draw_vertex_count;
      uint32_t total = host_count * index_size;
      host_tessellation_stream_scratch_.resize((total + 3) / 4 + 1);
      if (tess_pp.index_buffer_type ==
          PrimitiveProcessor::ProcessedIndexBufferType::kHostConverted) {
        const void* converted = primitive_processor_->GetConvertedIndexData(
            tess_pp.host_index_buffer_handle, total);
        if (!converted) {
          RecordDrawSkip(MetalDrawSkipReason::kInternalInvariant,
                         "tess-converted-range");
          return false;
        }
        SwapConvertedIndicesInto(host_tessellation_stream_scratch_.data(),
                                 converted, host_count,
                                 tess_pp.host_index_format,
                                 tess_pp.host_shader_index_endian);
      } else if (!primitive_processor_->CopyBuiltinIndexData(
                     tess_pp.host_index_buffer_handle, total,
                     host_tessellation_stream_scratch_.data())) {
        RecordDrawSkip(MetalDrawSkipReason::kInternalInvariant,
                       "tess-builtin-copy");
        return false;
      }
      tess_in.stream = host_tessellation_stream_scratch_.data();
    }
    if (!host_tessellator_) {
      host_tessellator_ = std::make_unique<HostTessellator>();
    }
    metal::MetalHostTessellationCounts tess_counts =
        metal::CountMetalHostTessellation(tess_in, *host_tessellator_);
    if (tess_counts.over_budget) {
      static uint32_t s_budget_logs = 0;
      if (s_budget_logs++ < 16) {
        XELOGW(
            "MetalHostTess draw={} over budget: patches={} vertices>{} "
            "(range=[{},{}]); skipping whole draw",
            trace_draw_index_, tess_counts.patch_count,
            metal::kMaxMetalHostTessellationVerticesPerDraw,
            tess_in.factor_range_min, tess_in.factor_range_max);
      }
      RecordDrawSkip(MetalDrawSkipReason::kResourceFailure, "tess-budget");
      return false;
    }
    if (!tess_counts.vertex_count || !tess_counts.index_count) {
      RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect,
                     "tess-host-degenerate");
      return false;
    }
    if (!ArenaAllocate(
            tess_counts.vertex_count * metal::kXeTessellationVertexSizeBytes,
            16, &tess_host_records_alloc) ||
        !ArenaAllocate(tess_counts.index_count * sizeof(uint32_t),
                                 16, &tess_host_indices_alloc) ||
        !ArenaAllocate(2 * sizeof(IRDescriptorTableEntry), 256,
                                 &tess_host_table_alloc)) {
      RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                     "tess-record-alloc");
      return false;
    }
    metal::WriteMetalHostTessellation(
        tess_in, *host_tessellator_,
        static_cast<metal::XeTessellationVertex*>(
            tess_host_records_alloc.cpu_ptr),
        static_cast<uint32_t*>(tess_host_indices_alloc.cpu_ptr));
    tess_host_index_count = tess_counts.index_count;
    // UNCONDITIONAL log-once engagement proof (the live fault harness anchors
    // its post-engagement floor on this line for the host route, exactly as
    // it anchors on "built tessellation pipeline" for the mesh route).
    static bool s_host_tess_engaged_logged = false;
    if (!s_host_tess_engaged_logged) {
      s_host_tess_engaged_logged = true;
      XELOGI(
          "MetalHostTessellation: engaged (host route) first draw={} type={} "
          "mode={} patches={} vertices={}",
          trace_draw_index_, uint32_t(tess_pp.host_vertex_shader_type),
          uint32_t(tess_pp.tessellation_mode), tess_counts.patch_count,
          tess_counts.vertex_count);
    }
    auto* tess_table_entries =
        static_cast<IRDescriptorTableEntry*>(tess_host_table_alloc.cpu_ptr);
    std::memset(tess_table_entries, 0, 2 * sizeof(IRDescriptorTableEntry));
    __unsafe_unretained id<MTLBuffer> tess_shared_buffer =
        (__bridge id<MTLBuffer>)shared_memory_->GetBuffer();
    IRDescriptorTableSetBuffer(&tess_table_entries[0],
                               [tess_shared_buffer gpuAddress],
                               shared_memory_->gpu_visible_length());
    IRDescriptorTableSetBuffer(
        &tess_table_entries[1], tess_host_records_alloc.gpu_address,
        tess_counts.vertex_count * metal::kXeTessellationVertexSizeBytes);
  }

  // Rectangle VS expansion: the rectangles' guest vertex indices in host
  // order, 3 dwords per rectangle (auto-indexed: 3r..3r+2), exposed to the
  // vertex shader as entry 1 of a per-draw SRV space-0 table like the host
  // tessellation records; host indices 4r..4r+3 and a strip restart. Widened
  // lines are the same with 2 vertices each.
  MetalUploadAllocation rect_index_table_alloc{};
  MetalUploadAllocation rect_host_indices_alloc{};
  MetalUploadAllocation rect_srv_table_alloc{};
  uint32_t rect_host_index_count = 0;
  if (rect_strip_route) {
    const bool is_line_strip = prim_type == xenos::PrimitiveType::kLineStrip;
    const uint32_t vertices_per_rect =
        prim_type == xenos::PrimitiveType::kRectangleList ? 3 : 2;
    uint32_t rects = is_line_strip ? std::max(index_count, 1u) - 1
                                   : index_count / vertices_per_rect;
    if (!rects) {
      RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect,
                     "rect-degenerate");
      return false;
    }
    if (!ArenaAllocate(rects * vertices_per_rect * sizeof(uint32_t), 16,
                       &rect_index_table_alloc) ||
        !ArenaAllocate(rects * 5 * sizeof(uint32_t), 16,
                       &rect_host_indices_alloc) ||
        !ArenaAllocate(2 * sizeof(IRDescriptorTableEntry), 256,
                       &rect_srv_table_alloc)) {
      RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                     "rect-index-alloc");
      return false;
    }
    // The arena is write-combined: write only, swap in cached stack chunks.
    uint32_t* table = static_cast<uint32_t*>(rect_index_table_alloc.cpu_ptr);
    // A strip's vertices, turned into the 2 of each of its lines.
    uint32_t strip_lines = 0;
    uint32_t strip_previous = 0;
    bool strip_started = false;
    auto add_strip_vertex = [&](uint32_t vertex) {
      if (strip_started) {
        table[strip_lines * 2] = strip_previous;
        table[strip_lines * 2 + 1] = vertex;
        ++strip_lines;
      }
      strip_previous = vertex;
      strip_started = true;
    };
    const uint32_t vertex_count =
        is_line_strip ? index_count : rects * vertices_per_rect;
    if (index_buffer_info && index_buffer_info->guest_base) {
      const void* guest_indices =
          memory_->TranslatePhysical(index_buffer_info->guest_base);
      if (!guest_indices) {
        RecordDrawSkip(MetalDrawSkipReason::kInvalidGuestState,
                       "rect-index-guest-null");
        return false;
      }
      auto widen = [&](auto* src) {
        using T = std::remove_const_t<std::remove_pointer_t<decltype(src)>>;
        constexpr uint32_t kChunk = 256;
        T chunk[kChunk];
        uint32_t widened[kChunk];
        const bool strip_reset =
            is_line_strip &&
            regs.Get<reg::PA_SU_SC_MODE_CNTL>().multi_prim_ib_ena;
        const uint32_t strip_reset_index =
            regs.Get<reg::VGT_MULTI_PRIM_IB_RESET_INDX>().reset_indx;
        for (uint32_t i0 = 0; i0 < vertex_count; i0 += kChunk) {
          const uint32_t n = std::min(kChunk, vertex_count - i0);
          SwapIndicesInto(chunk, src + i0, n, index_buffer_info->format,
                          index_buffer_info->endianness);
          for (uint32_t i = 0; i < n; ++i) {
            widened[i] = uint32_t(chunk[i]);
          }
          if (is_line_strip) {
            for (uint32_t i = 0; i < n; ++i) {
              if (strip_reset && widened[i] == strip_reset_index) {
                strip_started = false;
              } else {
                add_strip_vertex(widened[i]);
              }
            }
            continue;
          }
          std::memcpy(table + i0, widened, n * sizeof(uint32_t));
        }
      };
      if (index_buffer_info->format == xenos::IndexFormat::kInt32) {
        widen(static_cast<const uint32_t*>(guest_indices));
      } else {
        widen(static_cast<const uint16_t*>(guest_indices));
      }
    } else {
      for (uint32_t i = 0; i < vertex_count; ++i) {
        if (is_line_strip) {
          add_strip_vertex(i);
        } else {
          table[i] = i;
        }
      }
    }
    if (is_line_strip) {
      rects = strip_lines;
      if (!rects) {
        RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect,
                       "rect-degenerate");
        return false;
      }
    }
    rect_host_index_count = rects * 5;
    uint32_t* host_indices =
        static_cast<uint32_t*>(rect_host_indices_alloc.cpu_ptr);
    for (uint32_t r = 0; r < rects; ++r) {
      uint32_t* o = host_indices + size_t(r) * 5;
      o[0] = r * 4u;
      o[1] = r * 4u + 1;
      o[2] = r * 4u + 2;
      o[3] = r * 4u + 3;
      o[4] = UINT32_MAX;
    }
    auto* rect_table_entries =
        static_cast<IRDescriptorTableEntry*>(rect_srv_table_alloc.cpu_ptr);
    std::memset(rect_table_entries, 0, 2 * sizeof(IRDescriptorTableEntry));
    __unsafe_unretained id<MTLBuffer> rect_shared_buffer =
        (__bridge id<MTLBuffer>)shared_memory_->GetBuffer();
    IRDescriptorTableSetBuffer(&rect_table_entries[0],
                               [rect_shared_buffer gpuAddress],
                               shared_memory_->gpu_visible_length());
    IRDescriptorTableSetBuffer(&rect_table_entries[1],
                               rect_index_table_alloc.gpu_address,
                               rects * vertices_per_rect * sizeof(uint32_t));
    static bool s_rect_engaged_logged[2] = {};
    if (!s_rect_engaged_logged[vertices_per_rect & 1]) {
      s_rect_engaged_logged[vertices_per_rect & 1] = true;
      XELOGI("MetalCommandProcessor: {} VS expansion engaged, first "
             "draw={} count={} {}",
             vertices_per_rect == 3 ? "rectangle" : "line", trace_draw_index_,
             rects,
             index_buffer_info && index_buffer_info->guest_base ? "indexed"
                                                                : "auto");
    }
  }

  MetalBindingAddresses binding_addresses;
  binding_addresses.null_buffer = null_gpu;
  binding_addresses.view_heap = view_heap_gpu;
  binding_addresses.sampler_heap = sampler_heap_gpu;
  binding_addresses.shared_memory_srv =
      tess_host_table_alloc.buffer
          ? tess_host_table_alloc.gpu_address
      : rect_srv_table_alloc.buffer
          ? rect_srv_table_alloc.gpu_address
          : system_view_gpu +
                kSystemViewSharedMemorySRV * sizeof(IRDescriptorTableEntry);
  binding_addresses.null_uav =
      system_view_gpu + kSystemViewNullUAV * sizeof(IRDescriptorTableEntry);
  binding_addresses.shared_memory_uav =
      system_view_gpu + kSystemViewSharedMemoryUAV * sizeof(IRDescriptorTableEntry);
  binding_addresses.system_constants = system_alloc.gpu_address;
  binding_addresses.float_vertex = float_vertex_alloc.gpu_address;
  binding_addresses.bool_loop = bool_loop_alloc.gpu_address;
  DrawTraceMilestone("after-descriptors");
  binding_addresses.fetch = fetch_alloc.gpu_address;
  binding_addresses.descriptor_indices_vertex = desc_idx_vertex_alloc.gpu_address;
  binding_addresses.float_pixel = float_pixel_alloc.gpu_address;
  binding_addresses.descriptor_indices_pixel = desc_idx_pixel_alloc.gpu_address;
  // Design D2 (stage-true UAV binding): `memexport_draw` is the VS-only
  // attachment-less pass; `memexport_raster_routed` is the NEW rasterizing
  // class. Both need u0/space0 pointed at the writable shared-memory UAV
  // instead of the null UAV -- and nothing else about the rasterizing draw
  // changes (same pipeline, same attachments, same primitive).
  const bool memexport_uav_bound = memexport_draw || memexport_raster_routed;
  std::array<uint64_t, kMetalBindingSlotCount> argument_buffer =
      BuildMetalTopLevelArgumentBuffer(binding_addresses, pixel_shader != nullptr,
                                       memexport_uav_bound);
  static_assert(kMetalBindingSlotCount <= 32,
                "last_ab_slots_ too small for kMetalBindingSlotCount");
  MetalUploadAllocation ab_alloc{};
  if (last_ab_alloc_valid_ &&
      std::memcmp(last_ab_slots_, argument_buffer.data(),
                  sizeof(argument_buffer)) == 0) {
    ab_alloc = last_ab_alloc_;
  } else {
    if (!ArenaAllocate(kMetalBindingSlotCount * sizeof(uint64_t), 256,
                       &ab_alloc)) {
      RecordDrawSkip(MetalDrawSkipReason::kResourceFailure, "argbuffer-alloc");
      return false;
    }
    std::memcpy(ab_alloc.cpu_ptr, argument_buffer.data(),
                sizeof(argument_buffer));
    std::memcpy(last_ab_slots_, argument_buffer.data(),
                sizeof(argument_buffer));
    last_ab_alloc_ = ab_alloc;
    last_ab_alloc_valid_ = true;
  }

  d.view_heap = view_heap;
  d.sampler_heap = sampler_heap;
  d.system_view = system_view;
  d.null_buffer = null_buffer;
  d.ab_alloc = ab_alloc;
  d.tess_host_records_alloc = tess_host_records_alloc;
  d.tess_host_indices_alloc = tess_host_indices_alloc;
  d.tess_host_table_alloc = tess_host_table_alloc;
  d.tess_host_index_count = tess_host_index_count;
  d.rect_index_table_alloc = rect_index_table_alloc;
  d.rect_host_indices_alloc = rect_host_indices_alloc;
  d.rect_srv_table_alloc = rect_srv_table_alloc;
  d.rect_host_index_count = rect_host_index_count;
  d.memexport_uav_bound = memexport_uav_bound;
  return true;
}

bool MetalCommandProcessor::IssueDrawBindResourcesAndEmit(DrawContext& d) {
  const auto& regs = *register_file_;
  MetalEncodeStream& es = *encode_stream_;
  const auto prim_type = d.prim_type;
  const uint32_t index_count = d.index_count;
  IndexBufferInfo* const index_buffer_info = d.index_buffer_info;
  MetalShader* const pixel_shader = d.pixel_shader;
  const bool use_tessellation_emulation = d.use_tessellation_emulation;
  const auto geometry_type = d.geometry_type;
  const bool dma_quad_route = d.dma_quad_route;
  const bool dma_line_loop_route = d.dma_line_loop_route;
  const bool point_strip_route = d.point_strip_route;
  const bool rect_strip_route = d.rect_strip_route;
  const bool use_geometry_emulation = d.use_geometry_emulation;
  auto mtl_prim = d.mtl_prim;
  const uint32_t normalized_color_mask = d.normalized_color_mask;
  const auto& norm_depth = d.norm_depth;
  const bool depth_bound = d.depth_bound;
  const bool memexport_draw = d.memexport_draw;
  const auto& memexport_ranges = d.memexport_ranges;
  const bool pixel_export_only = d.pixel_export_only;
  const bool memexport_raster_routed = d.memexport_raster_routed;
  const uint64_t (&color_pixel_formats)[xenos::kMaxColorRenderTargets] =
      d.color_pixel_formats;
  void* const pipeline = d.pipeline;
  const uint64_t pipeline_depth_format = d.pipeline_depth_format;
  auto& deferred_pipeline = d.deferred_pipeline;
  const uint32_t gs_vertex_size = d.gs_vertex_size;
  const uint32_t gs_max_input_primitives = d.gs_max_input_primitives;
  const bool pp_routed = d.pp_routed;
  const auto& pp_result = d.pp_result;
  const bool direct_index = d.direct_index;
  const uint32_t direct_index_offset = d.direct_index_offset;
  const uint32_t draw_host_x0 = d.draw_host_x0;
  const uint32_t draw_host_y0 = d.draw_host_y0;
  const uint32_t draw_host_y1 = d.draw_host_y1;
  const bool draw_full_width = d.draw_full_width;
  const bool is_color_depth_restore = d.is_color_depth_restore;
  __unsafe_unretained id<MTLBuffer> view_heap = d.view_heap;
  __unsafe_unretained id<MTLBuffer> sampler_heap = d.sampler_heap;
  __unsafe_unretained id<MTLBuffer> system_view = d.system_view;
  __unsafe_unretained id<MTLBuffer> null_buffer = d.null_buffer;
  const auto& ab_alloc = d.ab_alloc;
  const auto& tess_host_records_alloc = d.tess_host_records_alloc;
  const auto& tess_host_indices_alloc = d.tess_host_indices_alloc;
  const auto& tess_host_table_alloc = d.tess_host_table_alloc;
  const uint32_t tess_host_index_count = d.tess_host_index_count;
  const auto& rect_index_table_alloc = d.rect_index_table_alloc;
  const auto& rect_host_indices_alloc = d.rect_host_indices_alloc;
  const auto& rect_srv_table_alloc = d.rect_srv_table_alloc;
  const uint32_t rect_host_index_count = d.rect_host_index_count;
  const bool memexport_uav_bound = d.memexport_uav_bound;
  // --- Bind. ---
  if (encoder_fixed_state_.pipeline != pipeline) {
    if (deferred_pipeline) {
      es.SetRenderPipelineStateDeferred(
          MetalPipelineCache::ResolveDeferredPipeline, pipeline,
          deferred_pipeline);
    } else {
      es.SetRenderPipelineState((__bridge id<MTLRenderPipelineState>)pipeline);
    }
    encoder_fixed_state_.pipeline = pipeline;
    encoder_fixed_state_.pipeline_owner = std::move(deferred_pipeline);
  }

  // Apply complete blend/stencil dynamic values on every normal draw. Metal
  // encoder state persists across draws, while a new encoder begins with its
  // own defaults, so even blend colors that a particular pipeline doesn't
  // consume are established rather than assumed. Memexport has no raster
  // output and stays outside this state. The helper also prevents raw
  // back-face stencil state from leaking into non-polygon primitives.
  reg::RB_STENCILREFMASK stencil_ref_mask =
      regs.Get<reg::RB_STENCILREFMASK>();
  reg::RB_STENCILREFMASK stencil_ref_mask_back =
      regs.Get<reg::RB_STENCILREFMASK>(XE_GPU_REG_RB_STENCILREFMASK_BF);
  MetalBlendStencilState blend_stencil = GetMetalBlendStencilState(
      regs.Get<float>(XE_GPU_REG_RB_BLEND_RED),
      regs.Get<float>(XE_GPU_REG_RB_BLEND_GREEN),
      regs.Get<float>(XE_GPU_REG_RB_BLEND_BLUE),
      regs.Get<float>(XE_GPU_REG_RB_BLEND_ALPHA), norm_depth,
      draw_util::IsPrimitivePolygonal(regs), stencil_ref_mask,
      stencil_ref_mask_back);
  if (!memexport_draw) {
    EncoderFixedState& fs = encoder_fixed_state_;
    const float blend_color[4] = {
        blend_stencil.blend_color_red, blend_stencil.blend_color_green,
        blend_stencil.blend_color_blue, blend_stencil.blend_color_alpha};
    if (!fs.blend_color_valid ||
        std::memcmp(fs.blend_color, blend_color, sizeof(blend_color))) {
      es.SetBlendColor(blend_stencil.blend_color_red,
                       blend_stencil.blend_color_green,
                       blend_stencil.blend_color_blue,
                       blend_stencil.blend_color_alpha);
      std::memcpy(fs.blend_color, blend_color, sizeof(blend_color));
      fs.blend_color_valid = true;
    }
  }
  if (kDepthEnabled && depth_bound &&
      (encoder_bound_attachments_ & metal::kMetalPassAttachmentDepthStencil)) {
    auto host_depth_control = norm_depth;
    if (host_depth_control.backface_enable &&
        !draw_util::IsPrimitivePolygonal(regs)) {
      host_depth_control.backface_enable = 0;
    }
    void* depth_state = GetOrCreateDepthStencilState(
        host_depth_control.value, stencil_ref_mask.value,
        stencil_ref_mask_back.value);
    if (depth_state) {
      // Encoder state persists across draws; skip re-setting what the open
      // encoder already carries.
      if (depth_state != encoder_depth_stencil_state_) {
        es.SetDepthStencilState(
            (__bridge id<MTLDepthStencilState>)depth_state);
        encoder_depth_stencil_state_ = depth_state;
      }
      if (blend_stencil.stencil_enabled &&
          (blend_stencil.stencil_reference_front != encoder_stencil_ref_front_ ||
           blend_stencil.stencil_reference_back != encoder_stencil_ref_back_)) {
        es.SetStencilReferenceValues(blend_stencil.stencil_reference_front,
                                     blend_stencil.stencil_reference_back);
        encoder_stencil_ref_front_ = blend_stencil.stencil_reference_front;
        encoder_stencil_ref_back_ = blend_stencil.stencil_reference_back;
      }
    }
  }
  __unsafe_unretained id<MTLBuffer> ab_buffer = (__bridge id<MTLBuffer>)ab_alloc.buffer;
  // Geometry emulation runs mesh-path pipelines (object + mesh stages), so
  // the argument buffer + bindless heaps bind to object/mesh instead of
  // vertex. The fragment stage is unchanged.
  const bool use_mesh_path = use_geometry_emulation;
  // Stage kinds 0 vertex, 1 fragment, 2 object, 3 mesh; the three argument
  // bind points map to slots 0..2. Same buffer and offset: skip; same buffer,
  // new offset: the cheaper offset-only setter.
  auto bind_stage = [&](uint32_t kind, uint32_t slot, __unsafe_unretained id<MTLBuffer> buf, NSUInteger off,
                        NSUInteger idx) {
    if (slot < 3) {
      EncoderBufferBind& b = encoder_buffer_binds_[kind][slot];
      void* raw = (__bridge void*)buf;
      if (b.buffer == raw) {
        if (b.offset == off) {
          return;
        }
        b.offset = off;
        es.SetBufferOffset(kind, off, idx);
        return;
      }
      b.buffer = raw;
      b.offset = off;
    }
    es.SetBuffer(kind, buf, off, idx);
  };
  auto bind_arg_buffer = [&](__unsafe_unretained id<MTLBuffer> buf, NSUInteger off, NSUInteger idx) {
    const uint32_t slot = idx == kIRArgumentBufferBindPoint   ? 0u
                          : idx == kIRDescriptorHeapBindPoint ? 1u
                          : idx == kIRSamplerHeapBindPoint    ? 2u
                                                              : 3u;
    if (use_mesh_path) {
      bind_stage(2, slot, buf, off, idx);
      bind_stage(3, slot, buf, off, idx);
    } else {
      bind_stage(0, slot, buf, off, idx);
    }
    bind_stage(1, slot, buf, off, idx);
  };
  bind_arg_buffer(ab_buffer, ab_alloc.offset, kIRArgumentBufferBindPoint);
  bind_arg_buffer(view_heap, 0, kIRDescriptorHeapBindPoint);
  bind_arg_buffer(sampler_heap, 0, kIRSamplerHeapBindPoint);
  if (use_mesh_path) {
    // MSC manual: the object stage expects an IRRuntimeVertexBuffers table at
    // kIRVertexBufferBindPoint. Our guest VS fetches in-shader from shared memory
    // (zero stage-in inputs), so a zeroed table satisfies the binding without
    // supplying any real vertex streams.
    IRRuntimeVertexBuffers vertex_buffers = {};
    es.SetBytes(MetalEncodeStream::kStageObject, &vertex_buffers,
                sizeof(vertex_buffers), kIRVertexBufferBindPoint);
  }
  // Residency for everything the shaders reach through gpuAddresses.
  __unsafe_unretained id<MTLBuffer> shared_buffer =
      (__bridge id<MTLBuffer>)shared_memory_->GetBuffer();
  __unsafe_unretained id<MTLTexture> null_texture = (__bridge id<MTLTexture>)null_texture_;
  uint32_t binding_stage_mask = GetMetalBindingStageMask(use_mesh_path);
  MTLRenderStages stages = 0;
  if (binding_stage_mask & kMetalBindingStageVertex) {
    stages |= MTLRenderStageVertex;
  }
  if (binding_stage_mask & kMetalBindingStageObject) {
    stages |= MTLRenderStageObject;
  }
  if (binding_stage_mask & kMetalBindingStageMesh) {
    stages |= MTLRenderStageMesh;
  }
  if (binding_stage_mask & kMetalBindingStageFragment) {
    stages |= MTLRenderStageFragment;
  }
  // Residency: `stages` already spans exactly the stages this draw's shaders
  // run on (vertex+fragment, or object+mesh+fragment under emulation), which
  // is a superset of the memexport WRITING stage -- MSC compiles the guest
  // VS's eM# stores onto the vertex stage for a plain draw and the OBJECT
  // stage under geometry emulation (the mesh stage is the GENERATED GS, which
  // declares no UAV; see metal_memexport_raster_flags.h's D2 note).
  // A declaration already made on this encoder with a superset of the usage
  // and stages covers this draw too (useResource applies to the whole pass).
  // retain: a cache-owned texture a later draw's decision can evict while the
  // op still waits for replay.
  auto use_resource_in = [&](__unsafe_unretained id<MTLResource> resource,
                             MTLResourceUsage usage, MTLRenderStages in_stages,
                             bool retain) {
    const uint32_t bits = uint32_t(usage) | (uint32_t(in_stages) << 8);
    void* raw = (__bridge void*)resource;
    if (uint32_t* declared = encoder_declared_resources_.Find(raw)) {
      if ((*declared & bits) == bits) {
        return;
      }
      *declared |= bits;
    }
    es.UseResource(resource, usage, in_stages, retain);
  };
  auto use_resource = [&](__unsafe_unretained id<MTLResource> resource,
                          MTLResourceUsage usage, bool retain = false) {
    use_resource_in(resource, usage, stages, retain);
  };
  bool pixels_use_shared = memexport_uav_bound;
  if (!pixels_use_shared && pixel_shader) {
    for (uint32_t bits :
         pixel_shader->constant_register_map().vertex_fetch_bitmap) {
      pixels_use_shared |= bits != 0;
    }
  }
  const MTLRenderStages shared_stages =
      pixels_use_shared ? stages : (stages & ~MTLRenderStageFragment);
  const uint32_t stage_bits_static = uint32_t(stages);
  // Memexport and emulated tessellation may use any of it. So may object
  // shaders whose indices are in it; other draws name those with the draw.
  // Preparing the draw may have committed the submission a range was requested
  // in, for example to order the upload of the draw's next vertex buffer.
  // Without this, the range could be overwritten while the draw was still
  // reading it.
  for (DrawSharedRange& range : draw_shared_ranges_) {
    if (range.submission != CurrentEncodingSubmission()) {
      range.submission = CurrentEncodingSubmission();
      shared_memory_->ExtendConsumer(range.offset, range.length,
                                     range.submission);
    }
  }
  const bool shared_ranges =
      declare_shared_ranges_ && !memexport_uav_bound &&
      !use_tessellation_emulation && !tess_host_index_count &&
      !(use_mesh_path && direct_index);
  if (shared_ranges) {
    const uint8_t range_stages = uint8_t(shared_stages);
    bool resident = encoder_shared_stages_ || encoder_static_stages_;
    for (const DrawSharedRange& range : draw_shared_ranges_) {
      uint32_t block = range.offset / uint32_t(ui::metal::kMetal4BlockBytes);
      const uint32_t last = (range.offset + range.length - 1) /
                            uint32_t(ui::metal::kMetal4BlockBytes);
      bool declared = true;
      for (; block <= last; ++block) {
        uint8_t& block_stages = encoder_shared_blocks_[block];
        declared &= (block_stages & range_stages) == range_stages;
        block_stages |= range_stages;
      }
      if (!declared) {
        es.UseBufferRange(shared_buffer, range.offset, range.length,
                          shared_stages);
        resident = true;
      }
    }
    if (!resident) {
      es.UseBufferRange(shared_buffer, 0, 0, shared_stages);
    }
  }
  if ((stage_bits_static & ~encoder_static_stages_) != 0 ||
      (!shared_ranges &&
       (uint32_t(shared_stages) & ~encoder_shared_stages_) != 0) ||
      (memexport_uav_bound &&
       (stage_bits_static & ~encoder_static_uav_stages_) != 0)) {
    if (!shared_ranges) {
      use_resource_in(shared_buffer,
                      memexport_uav_bound
                          ? (MTLResourceUsageRead | MTLResourceUsageWrite)
                          : MTLResourceUsageRead,
                      shared_stages, false);
    }
    use_resource(view_heap, MTLResourceUsageRead);
    use_resource(sampler_heap, MTLResourceUsageRead);
    use_resource(system_view, MTLResourceUsageRead);
    use_resource(null_buffer, MTLResourceUsageRead);
    use_resource(null_texture, MTLResourceUsageRead);
    encoder_static_stages_ |= stage_bits_static;
    if (!shared_ranges) {
      encoder_shared_stages_ |= uint32_t(shared_stages);
    }
    if (memexport_uav_bound) {
      encoder_static_uav_stages_ |= stage_bits_static;
    }
  }
  void* raw_ab_buf = (__bridge void*)ab_buffer;
  if (raw_ab_buf != encoder_static_ab_ ||
      (stage_bits_static & ~encoder_static_ab_stages_) != 0) {
    use_resource(ab_buffer, MTLResourceUsageRead);
    if (raw_ab_buf == encoder_static_ab_) {
      encoder_static_ab_stages_ |= stage_bits_static;
    } else {
      encoder_static_ab_ = raw_ab_buf;
      encoder_static_ab_stages_ = stage_bits_static;
    }
  }
  // Texture heaps (discrete AMD): every heap is resident for the stages
  // declared so far on this encoder; a new heap, or a draw needing more
  // stages, re-declares. Textures allocated from a heap then skip the
  // per-texture declaration (tagged in the dedupe table on first sight).
  const bool heaps_active =
      texture_cache_->draws_declare_heaps();
  if (heaps_active) {
    heap_skipped_declarations_ += texture_cache_->ConsumeHeapSkippedActive();
    const uint32_t heap_count = texture_cache_->texture_heap_count();
    const uint32_t stage_bits = uint32_t(stages);
    const bool new_stages = (stage_bits & ~encoder_heap_stages_) != 0;
    if (heap_count && (new_stages || heap_count > encoder_heaps_declared_)) {
      const uint32_t first = new_stages ? 0 : encoder_heaps_declared_;
      encoder_heap_stages_ |= stage_bits;
      __unsafe_unretained id<MTLHeap> heaps[64];
      uint32_t n = 0;
      for (uint32_t h = first; h < heap_count && n < 64; ++h) {
        heaps[n++] = (__bridge id<MTLHeap>)texture_cache_->texture_heap(h);
      }
      es.UseHeaps(heaps, n, MTLRenderStages(encoder_heap_stages_));
      encoder_heaps_declared_ = heap_count;
      ++heap_declarations_;
    }
  }
  constexpr uint32_t kHeapBackedBit = 0x80000000u;
  for (void* tex : texture_cache_->active_textures()) {
    if (heaps_active) {
      if (uint32_t* declared = encoder_declared_resources_.Find(tex)) {
        if (!*declared) {
          __unsafe_unretained id<MTLTexture> t = (__bridge id<MTLTexture>)tex;
          // A view's memory is its root texture's.
          for (uint32_t depth = 0; t && depth < 4; ++depth) {
            if (t.heap) {
              *declared = kHeapBackedBit;
              break;
            }
            t = t.parentTexture;
          }
        }
        if (*declared & kHeapBackedBit) {
          ++heap_skipped_declarations_;
          continue;
        }
      }
      ++texture_declarations_;
    }
    use_resource((__bridge id<MTLTexture>)tex, MTLResourceUsageRead, true);
  }

  DrawTraceMilestone("after-use-resources");
  // Draw parameters: the IRRuntime draw helpers upload the draw arguments and
  // the index-type word with setVertexBytes on every draw. The translated
  // vertex shaders fetch vertices themselves (no stage-in) and every draw here
  // passes instance count 1, base vertex 0 and base instance 0, so only those
  // fields can matter: bind canonical arguments, and again
  // only when the pair changes on the open encoder. Burnout: ~6,000 draws in
  // the main pass, whose vertex phase is front-end bound (vertex occupancy
  // ~4%).
  auto bind_draw_params = [&](bool indexed, uint16_t ir_index_type) {
    const int32_t key = indexed ? int32_t(ir_index_type) : -2;
    if (encoder_fixed_state_.draw_params == key) {
      return;
    }
    IRRuntimeDrawParams dp = {};
    if (indexed) {
      dp.drawIndexed.instanceCount = 1;
    } else {
      dp.draw.instanceCount = 1;
    }
    es.SetBytes(MetalEncodeStream::kStageVertex, &dp, sizeof(dp),
                kIRArgumentBufferDrawArgumentsBindPoint);
    const uint16_t uniform = indexed ? ir_index_type : kIRNonIndexedDraw;
    es.SetBytes(MetalEncodeStream::kStageVertex, &uniform, sizeof(uniform),
                kIRArgumentBufferUniformsBindPoint);
    encoder_fixed_state_.draw_params = key;
  };
  auto ir_draw_indexed = [&](MTLPrimitiveType prim, uint64_t index_count_host,
                             MTLIndexType index_type,
                             __unsafe_unretained id<MTLBuffer> index_buffer,
                             uint64_t index_offset, uint64_t instance_count,
                             int64_t base_vertex, uint64_t base_instance) {
    // IRMetalIndexToIRIndex (implementation-only in the runtime header).
    bind_draw_params(true, uint16_t(uint16_t(index_type) + 1u));
    es.DrawIndexedPrimitives(prim, index_count_host, index_type, index_buffer,
                             index_offset, instance_count, base_vertex,
                             base_instance);
  };
  auto ir_draw = [&](MTLPrimitiveType prim, uint64_t vertex_start,
                     uint64_t vertex_count) {
    bind_draw_params(false, 0);
    es.DrawPrimitives(prim, vertex_start, vertex_count);
  };
  auto mark_raster_targets_written = [&] {
    if (pixel_export_only) {
      // Only a scratch depth is bound; no guest target was written.
      return;
    }
    if (PassCensusEnabled()) {
      // Materialize-fate census: can this draw observe each target's old
      // content? Pixel kill and alpha test leave pixels unwritten, so they
      // count as reads of every target.
      const bool kills =
          (pixel_shader && pixel_shader->kills_pixels()) ||
          regs.Get<reg::RB_COLORCONTROL>().alpha_test_enable;
      uint32_t color_read_mask = 0;
      for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
        if (!((normalized_color_mask >> (i * 4)) & 0xFu)) {
          continue;
        }
        auto blend = regs.Get<reg::RB_BLENDCONTROL>(
            reg::RB_BLENDCONTROL::rt_register_indices[i]);
        const bool replace =
            blend.color_srcblend == xenos::BlendFactor::kOne &&
            blend.color_destblend == xenos::BlendFactor::kZero &&
            blend.color_comb_fcn == xenos::BlendOp::kAdd &&
            blend.alpha_srcblend == xenos::BlendFactor::kOne &&
            blend.alpha_destblend == xenos::BlendFactor::kZero &&
            blend.alpha_comb_fcn == xenos::BlendOp::kAdd;
        if (kills || !replace) {
          color_read_mask |= 1u << i;
        }
      }
      const bool depth_read =
          kills || norm_depth.stencil_enable ||
          (norm_depth.z_enable &&
           norm_depth.zfunc != xenos::CompareFunction::kAlways);
      render_target_cache_->NoteMaterializeFirstUse(
          normalized_color_mask, color_read_mask,
          norm_depth.z_write_enable || norm_depth.stencil_enable, depth_read,
          draw_full_width,
          prim_type == xenos::PrimitiveType::kRectangleList ||
              index_count <= 6,
          draw_host_y0, draw_host_y1);
    }
    const bool d3d_zero_hpo =
        IsHalfPixelOffsetFillDraw() &&
        !IsDepthBytesDraw(prim_type, normalized_color_mask, norm_depth);
    bool hpo_clears_origin =
        !d3d_zero_hpo &&
        !(pixel_shader && pixel_shader->kills_pixels()) &&
        !regs.Get<reg::RB_COLORCONTROL>().alpha_test_enable &&
        !norm_depth.stencil_enable &&
        !(norm_depth.z_enable &&
          norm_depth.zfunc != xenos::CompareFunction::kAlways) &&
        (prim_type == xenos::PrimitiveType::kRectangleList || index_count <= 6);
    if (hpo_clears_origin && normalized_color_mask) {
      for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
        const uint32_t rt_mask = (normalized_color_mask >> (i * 4)) & 0xFu;
        if (!rt_mask) {
          continue;
        }
        auto blend = regs.Get<reg::RB_BLENDCONTROL>(
            reg::RB_BLENDCONTROL::rt_register_indices[i]);
        const bool replace =
            rt_mask == 0xFu &&
            blend.color_srcblend == xenos::BlendFactor::kOne &&
            blend.color_destblend == xenos::BlendFactor::kZero &&
            blend.color_comb_fcn == xenos::BlendOp::kAdd &&
            blend.alpha_srcblend == xenos::BlendFactor::kOne &&
            blend.alpha_destblend == xenos::BlendFactor::kZero &&
            blend.alpha_comb_fcn == xenos::BlendOp::kAdd;
        if (!replace) {
          hpo_clears_origin = false;
          break;
        }
      }
    }
    render_target_cache_->MarkCurrentRasterTargetsWritten(
        normalized_color_mask,
        norm_depth.z_write_enable || norm_depth.stencil_enable, draw_host_y0,
        draw_host_y1, draw_host_x0, d3d_zero_hpo, hpo_clears_origin,
        is_color_depth_restore, norm_depth.stencil_enable != 0);
  };

  // Post-encode memexport publication, shared by every draw path that can
  // export (task 1.2 reuse: the VS-only route's publication call shape
  // generalizes UNTOUCHED -- DecideMemexportPublication +
  // PublishMemexportWrite register the pending record FIRST and then mark the
  // same normalized range GPU-written, as ONE ordered transition under
  // WriterKind::kMemexport). Every producer class therefore lands in
  // pending_memexports_ identically, so the cross-writer authority's
  // reconciliation, retain-on-failure, and texture invalidation are uniform by
  // construction. Convergence happens at the EXISTING points: the vertex /
  // texture consumer barriers above and the frame-boundary drain.
  auto publish_memexport_ranges = [&] {
    if (memexport_ranges.empty()) {
      return;
    }
    uint64_t export_submission = S7TagsOff() ? 0 : CurrentEncodingSubmission();
    MetalMemexportPublicationTarget publication_target(shared_memory_.get());
    for (const auto& range : memexport_ranges) {
      uint32_t range_base = range.base_address_dwords << 2;
      auto publication = metal::DecideMemexportPublication(
          range_base, range.size_bytes, export_submission);
      metal::MemexportPublicationResult publish_result;
      if (publication) {
        publish_result = metal::PublishMemexportWrite(
            *publication, publication_target,
            [this](const metal::MemexportPublication& owned) {
              pending_memexports_.push_back(PendingMemexport{
                  owned.range.start(), owned.range.length(), owned.submission,
                  ++memory_authority_sequence_});
              NoteDiscreteProducedRange(owned.range.start(),
                                        owned.range.length());
              if (trace_playback_context()) {
                playback_gpu_written_.emplace_back(owned.range.start(),
                                                   owned.range.length());
              }
              if (lazy_read_callback_handle_ && !trace_writer_.is_open() &&
                  !trace_playback_context()) {
                // Stage 2: arm the export for demand-driven publication and
                // retire older armed exports this one fully covers.
                const uint32_t new_start = owned.range.start();
                const uint32_t new_end = new_start + owned.range.length();
                const uint64_t newest_sequence =
                    pending_memexports_.back().authority_sequence;
                std::vector<SupersededMemexport> superseded;
                for (auto it = pending_memexports_.begin();
                     it != pending_memexports_.end();) {
                  if (it->authority_sequence != newest_sequence &&
                      it->lazy_armed && it->base_address >= new_start &&
                      it->base_address + it->size_bytes <= new_end) {
                    SupersededMemexport old;
                    lazy_publication_.OwnedRangesOf(it->authority_sequence,
                                                    &old.owned);
                    lazy_publication_.Retire(it->authority_sequence);
                    old.record = std::move(*it);
                    superseded.push_back(std::move(old));
                    it = pending_memexports_.erase(it);
                  } else {
                    ++it;
                  }
                }
                ArmLazyMemexport(pending_memexports_.back(), true,
                                 &superseded);
              }
              return true;
            });
      }
      if (!publish_result.marked) {
        XELOGE(
            "MetalMemexport: failed to publish GPU write {:08X}(+{}); "
            "no GPU-written notification was issued",
            range_base, range.size_bytes);
      }
    }
  };

  // --- Draw. ---
  // Host tessellation route (task 3.7): the expanded triangle list over the
  // record stream, through the ordinary vertex+fragment pipeline. The arena
  // transients live in the same MTLBuffer the argument buffer does, so their
  // residency is already covered; marked again for clarity.
  if (use_tessellation_emulation) {
    __unsafe_unretained id<MTLBuffer> tess_records_buffer =
        (__bridge id<MTLBuffer>)tess_host_records_alloc.buffer;
    __unsafe_unretained id<MTLBuffer> tess_indices_buffer =
        (__bridge id<MTLBuffer>)tess_host_indices_alloc.buffer;
    __unsafe_unretained id<MTLBuffer> tess_table_buffer =
        (__bridge id<MTLBuffer>)tess_host_table_alloc.buffer;
    use_resource(tess_records_buffer, MTLResourceUsageRead);
    use_resource(tess_indices_buffer, MTLResourceUsageRead);
    use_resource(tess_table_buffer, MTLResourceUsageRead);
    ir_draw_indexed( MTLPrimitiveTypeTriangle, tess_host_index_count,
        MTLIndexTypeUInt32, tess_indices_buffer, tess_host_indices_alloc.offset,
        /*instanceCount=*/1, /*baseVertex=*/0, /*baseInstance=*/0);
    mark_raster_targets_written();
    // Tessellated producers stay fail-closed upstream ("tess-memexport"), so
    // there is nothing to publish here.
    frame_has_render_ = true;
    ++draw_count_;
    return true;
  }

  // Rectangle/point/quad geometry emulation: the guest VS runs
  // as the object stage and a generated GS as the mesh stage; the runtime
  // dispatches the object+mesh threadgroups. rect-list maps to a triangle input
  // topology (the GS synthesizes the 4th corner). See openspec
  // reduce-apple-gpu-frametime handoff.
  if (use_geometry_emulation) {
    IRRuntimeGeometryPipelineConfig geometry_config = {};
    geometry_config.gsMaxInputPrimitivesPerMeshThreadgroup =
        gs_max_input_primitives;
    // The runtime primitive matches the GS input topology: rectangle lists
    // feed triangles, point sprites feed points, and quad lists feed the
    // line-with-adjacency geometry shader through the line primitive family.
    IRRuntimePrimitiveType geometry_primitive;
    switch (geometry_type) {
      case PipelineGeometryShader::kPointList:
        geometry_primitive = IRRuntimePrimitiveTypePoint;
        break;
      case PipelineGeometryShader::kQuadList:
        // The generated geometry shader declares line-with-adjacency. Tell
        // the runtime the full four-vertex primitive type too — passing the
        // ordinary two-vertex line type makes its object stage assemble pairs
        // while the mesh stage consumes groups of four, joining unrelated
        // quad vertices into long wedges (Red Dead's foliage draw 705).
        geometry_primitive = IRRuntimePrimitiveTypeLineWithAdj;
        break;
      case PipelineGeometryShader::kRectangleList:
      default:
        geometry_primitive = IRRuntimePrimitiveTypeTriangle;
        break;
    }
    geometry_config.gsVertexSizeInBytes =
        geometry_payload_guard_
            ? GeometryPayloadGuardVertexSize(geometry_primitive,
                                             gs_vertex_size,
                                             gs_max_input_primitives)
            : gs_vertex_size;
    if (geometry_config.gsVertexSizeInBytes != gs_vertex_size) {
      static bool s_payload_guard_logged = false;
      if (!s_payload_guard_logged) {
        s_payload_guard_logged = true;
        XELOGI("MetalCommandProcessor: geometry payload guard engaged, first "
               "draw={} type={} vertices={} vertex_size={} as {}",
               trace_draw_index_, uint32_t(geometry_type), index_count,
               gs_vertex_size, geometry_config.gsVertexSizeInBytes);
      }
    }
    if (index_buffer_info && index_buffer_info->guest_base) {
      uint32_t index_size =
          index_buffer_info->format == xenos::IndexFormat::kInt32 ? 4 : 2;
      uint32_t total = index_count * index_size;
      const void* guest_indices =
          memory_->TranslatePhysical(index_buffer_info->guest_base);
      MetalUploadAllocation index_alloc{};
      if (!guest_indices || !ArenaAllocate(total, 16, &index_alloc)) {
        RecordDrawSkip(!guest_indices
                           ? MetalDrawSkipReason::kInvalidGuestState
                           : MetalDrawSkipReason::kResourceFailure,
                       !guest_indices ? "index-guest-null" : "index-alloc");
        return true;
      }
      SwapIndicesInto(index_alloc.cpu_ptr, guest_indices, index_count,
                      index_buffer_info->format, index_buffer_info->endianness);
      __unsafe_unretained id<MTLBuffer> index_buffer = (__bridge id<MTLBuffer>)index_alloc.buffer;
      use_resource(index_buffer, MTLResourceUsageRead);
      MTLIndexType index_type =
          index_size == 4 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
      // The runtime reads the index buffer by gpuAddress; our data lives at the
      // arena byte offset, expressed here as an element start index.
      uint32_t start_index = uint32_t(index_alloc.offset / index_size);
      if (index_count) {
        es.IRDrawIndexedGeometryEmulation(
            geometry_primitive, index_type, index_buffer, geometry_config,
            /*instance_count=*/1, index_count, start_index,
            /*base_vertex=*/0, /*base_instance=*/0);
      }
    } else {
      if (index_count) {
        es.IRDrawGeometryEmulation(geometry_primitive, geometry_config,
                                   /*instance_count=*/1, index_count,
                                   /*base_vertex=*/0, /*base_instance=*/0);
      }
    }
    mark_raster_targets_written();
    // Task 2.3: the geometry-emulated rasterizing producer publishes on the
    // SAME original draw it just encoded (design D1 -- no shadow draw). This
    // path returns before the common tail, so the publication has to happen
    // here or the exports would never acquire a pending record.
    if (memexport_raster_routed) {
      publish_memexport_ranges();
    }
    frame_has_render_ = true;
    ++draw_count_;
    ++geo_draw_count_;
    return true;
  }

  // Triangle fans have no host primitive on Metal: expand to a triangle list
  // with a generated 32-bit index buffer. Fan (v0, v1, v2, v3, ...) becomes
  // triangles (v0,v1,v2), (v0,v2,v3), ... indexing the same vertices, so it
  // works whether the guest draw is indexed or sequential (auto).
  if (prim_type == xenos::PrimitiveType::kTriangleFan && !pp_routed) {
    if (index_count < 3) {
      RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect, "fan-degenerate");
      return true;
    }
    uint32_t host_index_count = (index_count - 2) * 3;
    MetalUploadAllocation fan_alloc{};
    if (!ArenaAllocate(host_index_count * sizeof(uint32_t), 16,
                                 &fan_alloc)) {
      RecordDrawSkip(MetalDrawSkipReason::kResourceFailure, "fan-index-alloc");
      return true;
    }
    // Source vertex indices: the (endian-swapped) guest index buffer, or the
    // sequential 0..N-1 for an auto draw.
    fan_index_scratch_.resize(index_count);
    std::vector<uint32_t>& src = fan_index_scratch_;
    if (index_buffer_info && index_buffer_info->guest_base) {
      const void* gi = memory_->TranslatePhysical(index_buffer_info->guest_base);
      if (!gi) {
        RecordDrawSkip(MetalDrawSkipReason::kInvalidGuestState,
                       "fan-guest-null");
        return true;
      }
      bool i32 = index_buffer_info->format == xenos::IndexFormat::kInt32;
      xenos::Endian ie = index_buffer_info->endianness;
      for (uint32_t i = 0; i < index_count; ++i) {
        if (i32) {
          uint32_t v = static_cast<const uint32_t*>(gi)[i];
          src[i] = ie == xenos::Endian::kNone ? v : xe::byte_swap(v);
        } else {
          uint16_t v = static_cast<const uint16_t*>(gi)[i];
          bool swap = ie == xenos::Endian::k8in16 || ie == xenos::Endian::k8in32;
          src[i] = swap ? xe::byte_swap(v) : v;
        }
      }
    } else {
      for (uint32_t i = 0; i < index_count; ++i) {
        src[i] = i;
      }
    }
    uint32_t* host_idx = static_cast<uint32_t*>(fan_alloc.cpu_ptr);
    uint32_t o = 0;
    for (uint32_t i = 1; i + 1 < index_count; ++i) {
      host_idx[o++] = src[0];
      host_idx[o++] = src[i];
      host_idx[o++] = src[i + 1];
    }
    __unsafe_unretained id<MTLBuffer> fan_ib = (__bridge id<MTLBuffer>)fan_alloc.buffer;
    use_resource(fan_ib, MTLResourceUsageRead);
    ir_draw_indexed( MTLPrimitiveTypeTriangle,
                                   host_index_count, MTLIndexTypeUInt32, fan_ib,
                                   fan_alloc.offset, /*instanceCount=*/1,
                                   /*baseVertex=*/0, /*baseInstance=*/0);
    mark_raster_targets_written();
    // Same reason as the geometry-emulation path: this branch returns before
    // the common tail, so a routed producer publishes here.
    if (memexport_raster_routed) {
      publish_memexport_ranges();
    }
    frame_has_render_ = true;
    ++draw_count_;
    return true;
  }
  if (rect_strip_route) {
    // Rectangle VS expansion (table and indices built before the bindings).
    __unsafe_unretained id<MTLBuffer> rect_table_buffer =
        (__bridge id<MTLBuffer>)rect_index_table_alloc.buffer;
    __unsafe_unretained id<MTLBuffer> rect_indices_buffer =
        (__bridge id<MTLBuffer>)rect_host_indices_alloc.buffer;
    __unsafe_unretained id<MTLBuffer> rect_srv_table_buffer =
        (__bridge id<MTLBuffer>)rect_srv_table_alloc.buffer;
    use_resource(rect_table_buffer, MTLResourceUsageRead);
    use_resource(rect_indices_buffer, MTLResourceUsageRead);
    use_resource(rect_srv_table_buffer, MTLResourceUsageRead);
    {
      RectDrawNote& note = rect_draw_ring_[rect_draw_next_++ % 256];
      note.submission = submission_counter_ + 1;
      note.ps = pixel_shader ? pixel_shader->ucode_data_hash() : 0;
      note.pipeline = pipeline;
      note.draw = draw_count_;
      note.index_count = index_count;
      note.color_format = uint32_t(color_pixel_formats[0]);
      note.depth_format = uint32_t(pipeline_depth_format);
    }
    ir_draw_indexed(MTLPrimitiveTypeTriangleStrip, rect_host_index_count,
                    MTLIndexTypeUInt32, rect_indices_buffer,
                    rect_host_indices_alloc.offset, /*instanceCount=*/1,
                    /*baseVertex=*/0, /*baseInstance=*/0);
    mark_raster_targets_written();
    // Returns before the common tail, like the fan path.
    if (memexport_draw || memexport_raster_routed) {
      publish_memexport_ranges();
    }
    frame_has_render_ = true;
    ++draw_count_;
    ++draws_since_commit_;
    return true;
  }
  if (pp_routed) {
    // Routed draw: the shared PrimitiveProcessor is the normalization authority.
    // Bind/draw from pp_result. host_primitive_type is either one of the four
    // PP1/PP4 native classes (host == guest, non-tessellated), kTriangleList
    // for a PP2-auto fan, or kLineStrip for a PP3-auto loop, so
    // MapPrimitiveType always succeeds. The index MECHANISM is unchanged:
    // PP1 and PP4 kGuestDMA CPU-byte-swap the guest indices into the arena
    // using the NORMALIZED host_index_format / host_shader_index_endian
    // (byte-identical to the inline SwapIndicesInto); PP2-auto copies the
    // built-in fan-table slice into the arena (below).
    MTLPrimitiveType pp_prim = MTLPrimitiveTypeTriangle;
    MapPrimitiveType(pp_result.host_primitive_type, &pp_prim);
    uint32_t host_count = pp_result.host_draw_vertex_count;
    if (direct_index) {
      __unsafe_unretained id<MTLBuffer> index_buffer =
          (__bridge id<MTLBuffer>)shared_memory_->GetBuffer();
      ir_draw_indexed(pp_prim, host_count,
                      pp_result.host_index_format == xenos::IndexFormat::kInt32
                          ? MTLIndexTypeUInt32
                          : MTLIndexTypeUInt16,
                      index_buffer, direct_index_offset,
                      /*instanceCount=*/1, /*baseVertex=*/0,
                      /*baseInstance=*/0);
    } else if (pp_result.index_buffer_type == PrimitiveProcessor::ProcessedIndexBufferType::kGuestDMA) {
      uint32_t index_size = pp_result.host_index_format == xenos::IndexFormat::kInt32 ? 4 : 2;
      uint32_t total = host_count * index_size;
      const void* guest_indices = memory_->TranslatePhysical(pp_result.guest_index_base);
      MetalUploadAllocation index_alloc{};
      if (!guest_indices || !ArenaAllocate(total, 16, &index_alloc)) {
        RecordDrawSkip(!guest_indices
                           ? MetalDrawSkipReason::kInvalidGuestState
                           : MetalDrawSkipReason::kResourceFailure,
                       !guest_indices ? "pp-index-guest-null"
                                      : "pp-index-alloc");
        return true;
      }
      SwapIndicesInto(index_alloc.cpu_ptr, guest_indices, host_count, pp_result.host_index_format,
                      pp_result.host_shader_index_endian);
      __unsafe_unretained id<MTLBuffer> index_buffer = (__bridge id<MTLBuffer>)index_alloc.buffer;
      use_resource(index_buffer, MTLResourceUsageRead);
      MTLIndexType index_type = index_size == 4 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
      ir_draw_indexed( pp_prim, host_count, index_type, index_buffer,
                                     index_alloc.offset,
                                     /*instanceCount=*/1, /*baseVertex=*/0,
                                     /*baseInstance=*/0);
    } else if (pp_result.index_buffer_type ==
               PrimitiveProcessor::ProcessedIndexBufferType::kNone) {
      // PP1 auto pass-through or PP3-auto line loop: no host index byte stream.
      ir_draw( pp_prim, /*vertexStart=*/uint64_t(0), uint64_t(host_count));
    } else if (pp_result.index_buffer_type ==
                   PrimitiveProcessor::ProcessedIndexBufferType::
                       kHostBuiltinForAuto ||
               pp_result.index_buffer_type ==
                   PrimitiveProcessor::ProcessedIndexBufferType::
                       kHostBuiltinForDMA) {
      // Built-in tables: the auto-indexed fan / quad tables (16-bit) and the
      // two-triangle-strip table for DMA point/rect expansion (32-bit; only
      // produced when the host VS expands those lists, which Metal's point
      // strip route and MSC geometry emulation do not request today).
      // Materialize the needed slice into the transient upload arena (same
      // lifetime as the inline path) and draw with the table's index width.
      // count<3 -> host_count 0 -> no-draw skip, matching the inline path.
      if (host_count == 0) {
        RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect,
                       "pp2-degenerate");
        return true;
      }
      const uint32_t builtin_index_size =
          pp_result.host_index_format == xenos::IndexFormat::kInt32 ? 4u : 2u;
      uint32_t total = host_count * builtin_index_size;
      MetalUploadAllocation index_alloc{};
      if (!ArenaAllocate(total, 16, &index_alloc)) {
        RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                       "pp2-index-alloc");
        return true;
      }
      if (!primitive_processor_->CopyBuiltinIndexData(
              pp_result.host_index_buffer_handle, total, index_alloc.cpu_ptr)) {
        // Out-of-bounds slice (never expected: num_indices is 16-bit and the
        // table covers UINT16_MAX). Fail closed to a skip rather than read past.
        RecordDrawSkip(MetalDrawSkipReason::kInternalInvariant,
                       "pp2-builtin-copy");
        return true;
      }
      __unsafe_unretained id<MTLBuffer> index_buffer = (__bridge id<MTLBuffer>)index_alloc.buffer;
      use_resource(index_buffer, MTLResourceUsageRead);
      ir_draw_indexed(pp_prim, host_count,
                      builtin_index_size == 4 ? MTLIndexTypeUInt32
                                              : MTLIndexTypeUInt16,
                      index_buffer, index_alloc.offset, /*instanceCount=*/1,
                      /*baseVertex=*/0, /*baseInstance=*/0);
    } else if (pp_result.index_buffer_type ==
               PrimitiveProcessor::ProcessedIndexBufferType::kHostConverted) {
      // Host-converted stream (DMA fan -> list, loop -> strip, quad -> list,
      // custom / 32-bit reset replacement, 16-bit reset-disabled widening):
      // the shared processor wrote it into the per-frame CPU pool in the
      // endianness it reports; swap it per element into the transient arena
      // (vertex_index_endian stays kNone, the one index convention of this
      // backend) and draw with the converted width. A zero count was skipped
      // before the encoder opened.
      const uint32_t converted_index_size =
          pp_result.host_index_format == xenos::IndexFormat::kInt32 ? 4u : 2u;
      const uint32_t total = host_count * converted_index_size;
      const void* converted = primitive_processor_->GetConvertedIndexData(
          pp_result.host_index_buffer_handle, total);
      if (!converted) {
        // The handle is this frame's pool offset; an out-of-bounds range means
        // the pool was cleared under a live result (frame-boundary bug).
        RecordDrawSkip(MetalDrawSkipReason::kInternalInvariant,
                       "pp-converted-range");
        return true;
      }
      MetalUploadAllocation index_alloc{};
      if (!ArenaAllocate(total, 16, &index_alloc)) {
        RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                       "pp-converted-alloc");
        return true;
      }
      SwapConvertedIndicesInto(index_alloc.cpu_ptr, converted, host_count,
                               pp_result.host_index_format,
                               pp_result.host_shader_index_endian);
      __unsafe_unretained id<MTLBuffer> index_buffer =
          (__bridge id<MTLBuffer>)index_alloc.buffer;
      use_resource(index_buffer, MTLResourceUsageRead);
      ir_draw_indexed(pp_prim, host_count,
                      converted_index_size == 4 ? MTLIndexTypeUInt32
                                                : MTLIndexTypeUInt16,
                      index_buffer, index_alloc.offset, /*instanceCount=*/1,
                      /*baseVertex=*/0, /*baseInstance=*/0);
    } else {
      // Unreachable: the pre-encoder validator accepts only the five shared
      // index-buffer types, all bound above. Never silently fall into an auto
      // draw for an unexpected index-buffer type.
      XELOGE("MetalPrimitiveProcessor: routed draw reached emission with "
             "unexpected index_buffer_type {}; skipping.",
             uint32_t(pp_result.index_buffer_type));
      assert_always();
      RecordDrawSkip(MetalDrawSkipReason::kInternalInvariant,
                     "pp-index-type");
      return true;
    }
  } else if (index_buffer_info && index_buffer_info->guest_base) {
    uint32_t index_size =
        index_buffer_info->format == xenos::IndexFormat::kInt32 ? 4 : 2;
    const void* guest_indices =
        memory_->TranslatePhysical(index_buffer_info->guest_base);
    if (!guest_indices) {
      RecordDrawSkip(MetalDrawSkipReason::kInvalidGuestState,
                     "dma-index-guest-null");
      return true;
    }
    uint32_t host_index_count = index_count;
    MetalUploadAllocation index_alloc{};
    if (point_strip_route) {
      // Point list -> two-triangle strips: every guest index g becomes the
      // 32-bit host indices 4g+0..4g+3 and a strip restart (the vertex shader
      // recovers g = SV_VertexID >> 2 and the corner from the low 2 bits).
      // Guest indices are swapped in cached stack chunks; the arena is
      // write-combined and never read back.
      if (!index_count) {
        RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect,
                       "point-degenerate");
        return true;
      }
      host_index_count = index_count * 5;
      if (!ArenaAllocate(host_index_count * 4, 16, &index_alloc)) {
        RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                       "point-index-alloc");
        return true;
      }
      auto expand = [&](auto* src) {
        using T = std::remove_const_t<std::remove_pointer_t<decltype(src)>>;
        constexpr uint32_t kChunkPoints = 256;
        T chunk[kChunkPoints];
        uint32_t* dst = static_cast<uint32_t*>(index_alloc.cpu_ptr);
        for (uint32_t p0 = 0; p0 < index_count; p0 += kChunkPoints) {
          const uint32_t n = std::min(kChunkPoints, index_count - p0);
          SwapIndicesInto(chunk, src + p0, n, index_buffer_info->format,
                          index_buffer_info->endianness);
          for (uint32_t p = 0; p < n; ++p) {
            const uint32_t base = uint32_t(chunk[p]) * 4u;
            uint32_t* o = dst + size_t(p0 + p) * 5;
            o[0] = base;
            o[1] = base + 1;
            o[2] = base + 2;
            o[3] = base + 3;
            o[4] = UINT32_MAX;
          }
        }
      };
      if (index_size == 4) {
        expand(static_cast<const uint32_t*>(guest_indices));
      } else {
        expand(static_cast<const uint16_t*>(guest_indices));
      }
      index_size = 4;
      mtl_prim = MTLPrimitiveTypeTriangleStrip;
    } else if (dma_quad_route) {
      // Quad list -> triangle list: (0,1,2),(0,2,3) per quad. The arena is
      // write-combined, so never read it back: swap guest indices in cached
      // stack chunks and only write the expanded triangles to the arena.
      const uint32_t quads = index_count / 4;
      host_index_count = quads * 6;
      if (!host_index_count) {
        RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect,
                       "quad-degenerate");
        return true;
      }
      if (!ArenaAllocate(host_index_count * index_size, 16,
                                   &index_alloc)) {
        RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                       "quad-index-alloc");
        return true;
      }
      auto expand = [&](auto* src, auto* dst) {
        using T = std::remove_const_t<std::remove_pointer_t<decltype(src)>>;
        constexpr uint32_t kChunkQuads = 256;
        T chunk[kChunkQuads * 4];
        for (uint32_t q0 = 0; q0 < quads; q0 += kChunkQuads) {
          const uint32_t n = std::min(kChunkQuads, quads - q0);
          SwapIndicesInto(chunk, src + q0 * 4, n * 4,
                          index_buffer_info->format,
                          index_buffer_info->endianness);
          for (uint32_t q = 0; q < n; ++q) {
            const T* v = chunk + q * 4;
            T* o = dst + (q0 + q) * 6;
            o[0] = v[0]; o[1] = v[1]; o[2] = v[2];
            o[3] = v[0]; o[4] = v[2]; o[5] = v[3];
          }
        }
      };
      if (index_size == 4) {
        expand(static_cast<const uint32_t*>(guest_indices),
               static_cast<uint32_t*>(index_alloc.cpu_ptr));
      } else {
        expand(static_cast<const uint16_t*>(guest_indices),
               static_cast<uint16_t*>(index_alloc.cpu_ptr));
      }
      mtl_prim = MTLPrimitiveTypeTriangle;
    } else if (dma_line_loop_route) {
      // Line loop -> line strip: the guest indices, then the first again to
      // close the loop. The closing index is swapped from guest RAM, never
      // read back from the write-combined arena.
      if (index_count < 2) {
        RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect,
                       "line-loop-degenerate");
        return true;
      }
      host_index_count = index_count + 1;
      if (!ArenaAllocate(host_index_count * index_size, 16,
                                   &index_alloc)) {
        RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                       "line-loop-index-alloc");
        return true;
      }
      SwapIndicesInto(index_alloc.cpu_ptr, guest_indices, index_count,
                      index_buffer_info->format,
                      index_buffer_info->endianness);
      SwapIndicesInto(static_cast<uint8_t*>(index_alloc.cpu_ptr) +
                          size_t(index_count) * index_size,
                      guest_indices, 1, index_buffer_info->format,
                      index_buffer_info->endianness);
      mtl_prim = MTLPrimitiveTypeLineStrip;
    } else {
      if (!ArenaAllocate(index_count * index_size, 16,
                                   &index_alloc)) {
        RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                       "dma-index-alloc");
        return true;
      }
      SwapIndicesInto(index_alloc.cpu_ptr, guest_indices, index_count,
                      index_buffer_info->format,
                      index_buffer_info->endianness);
    }
    __unsafe_unretained id<MTLBuffer> index_buffer = (__bridge id<MTLBuffer>)index_alloc.buffer;
    use_resource(index_buffer, MTLResourceUsageRead);
    MTLIndexType index_type = index_size == 4 ? MTLIndexTypeUInt32
                                              : MTLIndexTypeUInt16;
    ir_draw_indexed( mtl_prim, host_index_count,
                                   index_type, index_buffer, index_alloc.offset,
                                   /*instanceCount=*/1, /*baseVertex=*/0,
                                   /*baseInstance=*/0);
  } else if (point_strip_route) {
    // Auto-indexed point list -> two-triangle strips: host indices
    // 4p+0..4p+3 and a strip restart per guest point p (see the DMA branch).
    if (!index_count) {
      RecordDrawSkip(MetalDrawSkipReason::kExpectedNoEffect,
                     "point-degenerate");
      return true;
    }
    const uint32_t host_index_count = index_count * 5;
    MetalUploadAllocation index_alloc{};
    if (!ArenaAllocate(host_index_count * 4, 16, &index_alloc)) {
      RecordDrawSkip(MetalDrawSkipReason::kResourceFailure,
                     "point-index-alloc");
      return true;
    }
    uint32_t* dst = static_cast<uint32_t*>(index_alloc.cpu_ptr);
    for (uint32_t p = 0; p < index_count; ++p) {
      uint32_t* o = dst + size_t(p) * 5;
      o[0] = p * 4u;
      o[1] = p * 4u + 1;
      o[2] = p * 4u + 2;
      o[3] = p * 4u + 3;
      o[4] = UINT32_MAX;
    }
    __unsafe_unretained id<MTLBuffer> index_buffer =
        (__bridge id<MTLBuffer>)index_alloc.buffer;
    use_resource(index_buffer, MTLResourceUsageRead);
    ir_draw_indexed( MTLPrimitiveTypeTriangleStrip,
                                   host_index_count, MTLIndexTypeUInt32,
                                   index_buffer, index_alloc.offset,
                                   /*instanceCount=*/1, /*baseVertex=*/0,
                                   /*baseInstance=*/0);
  } else {
    ir_draw( mtl_prim, /*vertexStart=*/uint64_t(0),
                            uint64_t(index_count));
  }

  mark_raster_targets_written();

  if (memexport_draw || memexport_raster_routed) {
    // The exports now exist (GPU-ordered) in the shared-memory buffer. Mark
    // the ranges GPU-written (watches + stale-texture invalidation, and so
    // later RequestRange calls don't upload stale CPU RAM over them) and
    // queue the RAM drain for when this submission completes.
    publish_memexport_ranges();
  }

  frame_has_render_ = true;
  ++draw_count_;
  ++draws_since_commit_;
  // Every 65,536 draws: at 5,000-7,500 draws per frame the former 2,000
  // cadence was 2-4 lines per frame (GTA IV: 37k lines in a 7-minute run,
  // one of several per-frame info lines whose formatting was ~2% of the
  // command-processor thread in the 2026-10-17 line profile).
  if (draw_count_ == 1 || (draw_count_ & 0xFFFFu) == 0) {
    XELOGI("MetalCommandProcessor: encoded draw #{} (prim {}, {} indices, {})",
           draw_count_, uint32_t(prim_type), index_count,
           index_buffer_info ? "indexed" : "auto");
  }
  return true;
}

bool MetalCommandProcessor::IssueDraw(xenos::PrimitiveType prim_type,
                                      uint32_t index_count,
                                      IndexBufferInfo* index_buffer_info,
                                      bool major_mode_explicit) {
  ServiceLazyCommitRequest();
  // ArenaAllocate can only wait for committed submissions, so one open
  // submission that fills the upload arena drops every later draw in it
  // (Dishonored's ~17k-draw loading frame lost 16-41k draws on sysconst-alloc
  // once its count-only occlusion draws ran). Commit at a draw boundary, before
  // this draw allocates anything, once the open submission holds a quarter of
  // the ring.
  {
    static const uint64_t s_arena_split_bytes = upload_arena_ ? upload_arena_->size() / 4 : 0;
    if (s_arena_split_bytes && upload_arena_ && draws_since_commit_ > 0 &&
        upload_arena_->open_bytes() >= s_arena_split_bytes) {
      EndFrameEncoder(metal::SeamBoundaryReason::kArenaSplit);
    }
  }
  if (draws_since_commit_ >= idle_commit_draws_ && !trace_playback_context() &&
      completed_submission_.load(std::memory_order_relaxed) >=
          submission_counter_) {
    EndFrameEncoder(metal::SeamBoundaryReason::kGpuIdle);
    idle_commit_draws_ *= 4;
  }
  // Diagnostic (XE_METAL_DRAW_TRACE=<draw>): log entry into IssueDraw for one
  // trace draw, with the primitive and index count, before any early exit.
  {
    const int64_t s_draw_trace = metal::GetMetalEnvFlags().draw_trace;
    if (s_draw_trace >= 0 && int64_t(trace_draw_index_) - 1 == s_draw_trace) {
      XELOGW("MetalDrawTrace enter draw={} prim={} index_count={} indexed={}",
             s_draw_trace, uint32_t(prim_type), index_count,
             index_buffer_info != nullptr);
    }
  }
  // An EDRAM "copy mode" draw is not geometry — it's a resolve (EDRAM ->
  // guest). The D3D12/Vulkan backends dispatch this from IssueDraw; without the
  // check our backend treated resolves as normal draws and IssueCopy never fired
  // (the gameplay gray screen: the scene is resolved to a guest texture we never
  // populate, so the composite samples the null/gray texture).
  if (register_file_->Get<reg::RB_MODECONTROL>().edram_mode ==
      xenos::EdramMode::kCopy) {
    return IssueCopy();
  }
  auto* vertex_shader = static_cast<MetalShader*>(active_vertex_shader());
  auto* pixel_shader = static_cast<MetalShader*>(active_pixel_shader());
  if (!vertex_shader || !pipeline_cache_ || !upload_arena_) {
    RecordDrawSkip(!vertex_shader ? MetalDrawSkipReason::kInvalidGuestState
                                  : MetalDrawSkipReason::kResourceFailure,
                   !vertex_shader ? "no-vertex-shader" : "draw-objects-missing");
    return true;
  }

  draw_memexport_ranges_.clear();
  DrawContext d{draw_memexport_ranges_};
  d.prim_type = prim_type;
  d.index_count = index_count;
  d.index_buffer_info = index_buffer_info;
  d.major_mode_explicit = major_mode_explicit;
  d.vertex_shader = vertex_shader;
  d.pixel_shader = pixel_shader;

  if (!IssueDrawPrepareShadersAndPrimitive(d)) {
    return true;
  }
  if (!IssueDrawPrepareTargetsAndMemexport(d)) {
    return true;
  }
  if (!IssueDrawPrepareVertexAndIndexMemory(d)) {
    return true;
  }
  if (!IssueDrawPrepareRenderTargetsAndPipeline(d)) {
    return true;
  }

  // STAGE 3 lazy writeback flush: if this draw SAMPLES a range a pending
  // resolve writeback covers (same-frame consumer — e.g. each luminance
  // pyramid level reads the previous level's resolve), commit + drain so the
  // fetch's guest-RAM upload sees the resolved content. MUST run before the
  // encoder opens (a flush here would kill an open encoder — the
  // setViewport-on-ended-encoder crash class). Cross-frame consumers cost
  // nothing: their writebacks drained at a prior swap.
  //
  // CPU-watch invalidations queued by guest threads are applied here, once, and
  // not again until the draw is issued: the dependency decision below, the
  // shared-route prepass and the descriptor serve must agree on which fetches a
  // resolve snapshot serves. A registration retired between them sent a
  // snapshot-served fetch to a CPU untile of guest RAM that nothing converged
  // (Burnout Revenge's videos at 2x: every frame the game's main thread writes
  // its own data in guest pages that share 16 KB host pages with its two
  // 1280x720 movie resolves, and the write watch retired the registration
  // inside the serve).
  struct DrawInvalidationLatchScope {
    metal::MetalTextureCache* cache = nullptr;
    ~DrawInvalidationLatchScope() {
      if (cache) {
        cache->EndDrawInvalidationLatch();
      }
    }
  } draw_invalidation_latch;
  if (texture_cache_) {
    texture_cache_->BeginDrawInvalidationLatch();
    draw_invalidation_latch.cache = texture_cache_.get();
  }

  if (!IssueDrawRouteTextures(d)) {
    return true;
  }
  if (!IssueDrawPreparePrimitivesAndEncoder(d)) {
    return true;
  }

  // Every encoder call below goes through the stream; whatever path returns,
  // the draw's ops are published (or replayed inline) on the way out.
  MetalEncodeStream& es = *encode_stream_;
  struct StreamCommit {
    MetalEncodeStream& stream;
    ~StreamCommit() { stream.Commit(); }
  } stream_commit{es};

  if (!IssueDrawMarshalConstants(d)) {
    return true;
  }
  if (!IssueDrawBindDescriptorsAndTessellate(d)) {
    return true;
  }
  return IssueDrawBindResourcesAndEmit(d);
}

static MTLCompareFunction ToMetalCompareFunction(xenos::CompareFunction f) {
  switch (f) {
    case xenos::CompareFunction::kNever:
      return MTLCompareFunctionNever;
    case xenos::CompareFunction::kLess:
      return MTLCompareFunctionLess;
    case xenos::CompareFunction::kEqual:
      return MTLCompareFunctionEqual;
    case xenos::CompareFunction::kLessEqual:
      return MTLCompareFunctionLessEqual;
    case xenos::CompareFunction::kGreater:
      return MTLCompareFunctionGreater;
    case xenos::CompareFunction::kNotEqual:
      return MTLCompareFunctionNotEqual;
    case xenos::CompareFunction::kGreaterEqual:
      return MTLCompareFunctionGreaterEqual;
    default:
      return MTLCompareFunctionAlways;
  }
}

static MTLStencilOperation ToMetalStencilOperation(xenos::StencilOp op) {
  switch (op) {
    case xenos::StencilOp::kKeep:
      return MTLStencilOperationKeep;
    case xenos::StencilOp::kZero:
      return MTLStencilOperationZero;
    case xenos::StencilOp::kReplace:
      return MTLStencilOperationReplace;
    case xenos::StencilOp::kIncrementClamp:
      return MTLStencilOperationIncrementClamp;
    case xenos::StencilOp::kDecrementClamp:
      return MTLStencilOperationDecrementClamp;
    case xenos::StencilOp::kInvert:
      return MTLStencilOperationInvert;
    case xenos::StencilOp::kIncrementWrap:
      return MTLStencilOperationIncrementWrap;
    case xenos::StencilOp::kDecrementWrap:
      return MTLStencilOperationDecrementWrap;
    default:
      return MTLStencilOperationKeep;
  }
}

// Builds (and caches) an MTLDepthStencilState from RB_DEPTHCONTROL plus the
// read/write masks of RB_STENCILREFMASK(_BF). The stencil REFERENCE is encoder
// state (setStencilReferenceValue at the draw), not part of this object. When
// depth test is disabled the state passes everything and writes nothing.
void* MetalCommandProcessor::GetOrCreateDepthStencilState(
    uint32_t depth_control, uint32_t stencil_ref_mask,
    uint32_t stencil_ref_mask_bf) {
  reg::RB_DEPTHCONTROL dc;
  dc.value = depth_control;
  reg::RB_STENCILREFMASK srm;
  srm.value = stencil_ref_mask;
  reg::RB_STENCILREFMASK srm_bf;
  srm_bf.value = dc.backface_enable ? stencil_ref_mask_bf : stencil_ref_mask;
  uint32_t masks = 0;
  if (dc.stencil_enable) {
    masks = (srm.stencilmask) | (srm.stencilwritemask << 8) |
            (srm_bf.stencilmask << 16) | (srm_bf.stencilwritemask << 24);
  }
  // Depth bits + all stencil fields of RB_DEPTHCONTROL + the masks.
  uint64_t key =
      (uint64_t(masks) << 32) |
      (dc.value & ~0x8u);  // bit 3 is unused padding on Xenos.
  auto it = depth_stencil_states_.find(key);
  if (it != depth_stencil_states_.end()) {
    return it->second;
  }
  auto* provider =
      static_cast<xe::ui::metal::MetalProvider*>(graphics_system_->provider());
  if (!provider) {
    return nullptr;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)provider->device();
  MTLDepthStencilDescriptor* desc = [[MTLDepthStencilDescriptor alloc] init];
  desc.depthCompareFunction = dc.z_enable
                                  ? ToMetalCompareFunction(dc.zfunc)
                                  : MTLCompareFunctionAlways;
  desc.depthWriteEnabled = dc.z_enable && dc.z_write_enable;
  if (dc.stencil_enable) {
    MTLStencilDescriptor* front = [[MTLStencilDescriptor alloc] init];
    front.stencilCompareFunction = ToMetalCompareFunction(dc.stencilfunc);
    front.stencilFailureOperation = ToMetalStencilOperation(dc.stencilfail);
    front.depthStencilPassOperation =
        ToMetalStencilOperation(dc.stencilzpass);
    front.depthFailureOperation = ToMetalStencilOperation(dc.stencilzfail);
    front.readMask = srm.stencilmask;
    front.writeMask = srm.stencilwritemask;
    desc.frontFaceStencil = front;
    MTLStencilDescriptor* back = [[MTLStencilDescriptor alloc] init];
    if (dc.backface_enable) {
      back.stencilCompareFunction = ToMetalCompareFunction(dc.stencilfunc_bf);
      back.stencilFailureOperation =
          ToMetalStencilOperation(dc.stencilfail_bf);
      back.depthStencilPassOperation =
          ToMetalStencilOperation(dc.stencilzpass_bf);
      back.depthFailureOperation =
          ToMetalStencilOperation(dc.stencilzfail_bf);
    } else {
      back.stencilCompareFunction = front.stencilCompareFunction;
      back.stencilFailureOperation = front.stencilFailureOperation;
      back.depthStencilPassOperation = front.depthStencilPassOperation;
      back.depthFailureOperation = front.depthFailureOperation;
    }
    back.readMask = srm_bf.stencilmask;
    back.writeMask = srm_bf.stencilwritemask;
    desc.backFaceStencil = back;
  }
  id<MTLDepthStencilState> state =
      [device newDepthStencilStateWithDescriptor:desc];
  void* state_ptr = (__bridge_retained void*)state;
  depth_stencil_states_.emplace(key, state_ptr);
  return state_ptr;
}

}  // namespace metal
}  // namespace gpu
}  // namespace xe
