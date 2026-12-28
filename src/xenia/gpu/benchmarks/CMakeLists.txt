# Standalone on-device measurements. No emulator or game data required.
add_executable(xenia-gpu-metal-benchmarks EXCLUDE_FROM_ALL
  metal_benchmarks.mm
  ../metal/metal_edram_msl.cc
  ../register_file.cc
)
xe_target_defaults(xenia-gpu-metal-benchmarks)
set_target_properties(xenia-gpu-metal-benchmarks PROPERTIES FOLDER "tests")
target_include_directories(xenia-gpu-metal-benchmarks PRIVATE ${CMAKE_BINARY_DIR})
target_compile_definitions(xenia-gpu-metal-benchmarks PRIVATE
  "XE_BENCHMARK_CONFIG=\"$<CONFIG>\""
)

# Metal 3 against Metal 4 encoding (docs/dev/metal4_experiment.md).
add_executable(xenia-gpu-metal4-encode-benchmark EXCLUDE_FROM_ALL
  metal4_encode_benchmark.mm
)
xe_target_defaults(xenia-gpu-metal4-encode-benchmark)
set_target_properties(xenia-gpu-metal4-encode-benchmark PROPERTIES FOLDER "tests")
