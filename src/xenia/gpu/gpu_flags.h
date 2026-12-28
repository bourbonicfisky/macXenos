/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2020 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_GPU_FLAGS_H_
#define XENIA_GPU_GPU_FLAGS_H_
#include "xenia/base/cvar.h"

DECLARE_path(trace_gpu_prefix);
DECLARE_bool(trace_gpu_stream);
DECLARE_int32(trace_gpu_frame_at_swap);
DECLARE_int32(trace_gpu_frame_repeat_interval);
DECLARE_int32(trace_gpu_frame_repeat_count);

DECLARE_path(dump_shaders);

DECLARE_path(texture_pack_path);
DECLARE_string(texture_pack_name);
DECLARE_string(texture_generated_filter);
DECLARE_bool(texture_auto_upscale);
DECLARE_bool(texture_dump_png);
DECLARE_path(texture_upscaler_model);
DECLARE_int32(texture_cache_limit_gb);

DECLARE_bool(vsync);
DECLARE_bool(force_depth_clamp);

DECLARE_uint64(framerate_limit);
DECLARE_bool(limit_uncapped_games);
DECLARE_uint32(uncapped_games_fps);
DECLARE_bool(scanline_counter_from_time);
DECLARE_bool(scanline_counter_stay_in_vblank);

DECLARE_bool(gpu_allow_invalid_fetch_constants);

DECLARE_bool(non_seamless_cube_map);

DECLARE_bool(half_pixel_offset);

DECLARE_string(occlusion_query);

DECLARE_int32(occlusion_query_fake_lower_threshold);

DECLARE_int32(occlusion_query_fake_upper_threshold);

DECLARE_int32(occlusion_query_querybatch_range);

DECLARE_double(occlusion_query_saturation);

DECLARE_int32(anisotropic_override);

DECLARE_bool(disassemble_pm4);

DECLARE_bool(no_discard_stencil_in_transfer_pipelines);

DECLARE_bool(async_shader_compilation);

DECLARE_bool(gpu_3d_to_2d_texture);

DECLARE_bool(depth_float24_sample_z_varying);

DECLARE_bool(depth_float24_sample_z_from_derivatives);

DECLARE_bool(texture_alpha_test_lod_snap);

DECLARE_bool(texture_decompress_bc);

DECLARE_bool(texture_trilinear_ramp_match_amd);

DECLARE_double(texture_mip_lod_bias_adjust);

DECLARE_bool(interpolators_manual_perspective);

DECLARE_bool(texture_computed_lod_in_shader);

DECLARE_bool(texture_lod_covered_lane_inputs);

DECLARE_int32(ps_debug_export_bits);

DECLARE_bool(texture_lod_primitive_id_analytic);
DECLARE_int32(texture_lod_primitive_id_analytic_tf);
DECLARE_int32(texture_lod_primitive_id_analytic_interp);

DECLARE_bool(texture_determinism_force_non_apple);

DECLARE_int32(texture_lod_force_level);
DECLARE_bool(apple_texture_lod_force_base);

DECLARE_bool(force_per_sample_shading_probe);

DECLARE_int32(ps_debug_export_instr);

DECLARE_int32(ps_debug_export_reg);

DECLARE_int32(ps_debug_export_lod);

DECLARE_int32(ps_debug_export_lod_tf);
DECLARE_double(ps_debug_export_lod_range);

DECLARE_string(ps_debug_export_ps_hash);

DECLARE_double(ps_debug_export_scale);

DECLARE_int32(ps_debug_export_component);

DECLARE_bool(mulsc_round_toward_zero);
DECLARE_bool(texture_point_snap);
DECLARE_bool(dxbc_implicit_lod);

#define XE_GPU_FINE_GRAINED_DRAW_SCOPES 1

#endif  // XENIA_GPU_GPU_FLAGS_H_
