/* Force-included into every lifted file on ARM64 (Apple silicon, iPad).
 *
 * The lifted code uses a few SSE/SSE2 intrinsics (_mm_*) for the guest's
 * SSE instructions. recomp_types.h only includes <xmmintrin.h>/<emmintrin.h>
 * on x86 hosts; on ARM64 sse2neon provides the same API on top of NEON.
 * Kept out of src/recomp/gen so a re-lift does not drop it. */
#ifndef HALO2_IOS_X86_SHIM_H
#define HALO2_IOS_X86_SHIM_H

#if defined(__aarch64__) || defined(__arm64__)
#include "sse2neon.h"
#endif

#endif
