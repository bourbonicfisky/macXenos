/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_CONFORMANCE_METAL_EDRAM_TEST_FUNCTIONS_H_
#define XENIA_GPU_CONFORMANCE_METAL_EDRAM_TEST_FUNCTIONS_H_

#import <Metal/Metal.h>

namespace xe::gpu::conformance {

// A function of a library that may contain kEdramMsl, taking everything from
// its parameters: Metal refuses plain newFunctionWithName: for functions that
// can also be compiled for one kind of work (ShapedEdramFunction).
inline id<MTLFunction> EdramTestFunction(id<MTLLibrary> library,
                                         NSString* name) {
  return [library newFunctionWithName:name
                       constantValues:[MTLFunctionConstantValues new]
                                error:nil];
}

}  // namespace xe::gpu::conformance

#endif  // XENIA_GPU_CONFORMANCE_METAL_EDRAM_TEST_FUNCTIONS_H_
