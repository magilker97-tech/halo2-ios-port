/*
 * Metal render back end for the iPad port (RECOMP_GPU=metal).
 *
 * The NV2A executor decodes the title's GPU work; this draws it with Metal
 * instead of the CPU rasteriser. It implements the base interface (clears,
 * screen-space batches, flips) and the extended one (transformed batches
 * with all four texture stages and the register combiners).
 *
 *   - Colour surfaces: one BGRA8 texture per guest colour address, kept on
 *     the GPU. A texture whose address is a surface samples that texture
 *     (render-to-texture, the AA filter pass) instead of guest memory.
 *   - Depth: one Depth32Float_Stencil8 texture per depth address and size.
 *   - Textures: decoded with nv2a_backend_decode_texture, cached by format
 *     and address, re-hashed against guest memory once per epoch (a flip or
 *     a forced flush).
 *   - Register combiners: one fragment shader evaluates nv2a_combiner.c's
 *     rules from a uniform block, so no per-combiner shader is compiled.
 *   - Readback: at the flip the finished surface is copied into guest memory,
 *     so the SDL presenter and everything after it are unchanged.
 *
 * Stage 2 (run8):
 *   - Vertex programs on the GPU (draw_vsh): each NV2A program becomes an MSL
 *     vertex shader (vsh_msl below, a port of halo2-native-tu15's
 *     vsh_hlsl.c), compiled in the background; until it is ready that
 *     program's batches transform on the CPU as before.
 *   - Frames in flight: three vertex rings, each command buffer committed
 *     without waiting; the CPU only waits when it comes back round to a ring
 *     the GPU still reads. The flip's readback is one frame late (the
 *     finished frame is copied out when the next flip comes).
 *   - Resolution scale (RECOMP_RES_SCALE 1-3): surfaces and depth are drawn at
 *     that multiple of the title's size; the presenter gets the large frame
 *     (xbox_FramebufferWindowFrame) and guest memory a box-filtered 1x copy.
 *   - Texture cache: least recently used eviction within a probe run instead
 *     of dropping every texture when one run filled.
 *   - No GPU work is submitted while the app is inactive (iOS refuses it).
 *
 * ponytail: no cube maps (face 0 as 2D), no depth textures (shadow lookups
 * read white = lit), no window clip, visibility tests always "visible".
 *
 * Everything runs on the NV2A thread, one call at a time. Manual reference
 * counting (no ARC): Metal objects held across calls are retained here.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <SDL.h>
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#import <MetalFX/MetalFX.h>
#define H2_HAVE_FX 1
#endif

#include <math.h>
#include <pthread.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "nv2a_backend.h"
#include "nv2a_backend_ext.h"
#include "d3d8_swizzle.h"

extern ptrdiff_t xbox_GetMemoryOffset(void);
/* fb_present_sdl.c: show this frame (w x h, bpp 4 = BGRA) at the next present. */
extern void xbox_FramebufferWindowFrame(const void *px, uint32_t w, uint32_t h, uint32_t bpp)
    __attribute__((weak_import));
typedef int (*h2_gpu_present_fn)(SDL_Renderer *ren, const SDL_Rect *dst);
extern void xbox_FramebufferWindowSetGpuPresent(h2_gpu_present_fn fn) __attribute__((weak_import));

/* ---- shaders ------------------------------------------------------------ */

static const char s_msl[] =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct VU { float2 inv; float zscale; float pad; };\n"
"static float4 to_clip(float4 p, constant VU &u) {\n"
"  float w = p.w > 0.0 ? 1.0 / p.w : 1.0;\n"
"  float x = p.x * u.inv.x * 2.0 - 1.0;\n"
"  float y = 1.0 - p.y * u.inv.y * 2.0;\n"
"  float z = p.z * u.zscale;\n"
"  return float4(x * w, y * w, z * w, w);\n"
"}\n"
"static bool alpha_ok(float a, uint on, uint f, uint r) {\n"
"  if (on == 0u) return true;\n"
"  uint v = uint(clamp(a, 0.0, 1.0) * 255.0 + 0.5);\n"
"  switch (f) {\n"
"  case 0u: return false; case 1u: return v < r; case 2u: return v == r;\n"
"  case 3u: return v <= r; case 4u: return v > r; case 5u: return v != r;\n"
"  case 6u: return v >= r; default: return true; }\n"
"}\n"
/* screen-space batches: stage 0 times diffuse */
"struct BIn { packed_float4 p; uint c; packed_float2 uv; };\n"
"struct BOut { float4 pos [[position]]; float4 c; float2 uv; };\n"
"vertex BOut base_vs(uint vid [[vertex_id]], const device BIn *v [[buffer(0)]],\n"
"                    constant VU &u [[buffer(1)]]) {\n"
"  BIn i = v[vid]; BOut o;\n"
"  o.pos = to_clip(float4(i.p), u);\n"
"  uint c = i.c;\n"
"  o.c = float4(float((c >> 16) & 255u), float((c >> 8) & 255u), float(c & 255u), float(c >> 24)) / 255.0;\n"
"  o.uv = float2(i.uv);\n"
"  return o;\n"
"}\n"
"struct BU { float4 ts; uint alpha_on, alpha_func, alpha_ref, pad; };\n"
"fragment float4 base_fs(BOut i [[stage_in]], constant BU &u [[buffer(0)]],\n"
"                        texture2d<float> t0 [[texture(0)]], sampler s0 [[sampler(0)]]) {\n"
"  float4 c = i.c;\n"
"  if (u.ts.z > 1.5) { }\n"
"  else if (u.ts.z > 0.5) { float4 t = t0.sample(s0, i.uv * u.ts.xy); if (u.ts.w > 0.5) t.a = 1.0; c *= t; }\n"
"  else if (u.ts.z < -0.5) { c = float4(0.0); }\n"
"  if (!alpha_ok(c.a, u.alpha_on, u.alpha_func, u.alpha_ref)) discard_fragment();\n"
"  return c;\n"
"}\n"
/* transformed batches: four stages and the register combiners */
"struct XIn { float4 p; float4 d0; float4 d1; float4 fog; float4 tc[4]; };\n"
"struct XOut { float4 pos [[position]];\n"
"  float4 d0 [[center_no_perspective]]; float4 d1 [[center_no_perspective]];\n"
"  float fog [[center_no_perspective]];\n"
"  float4 tc0; float4 tc1; float4 tc2; float4 tc3; };\n"
"vertex XOut x_vs(uint vid [[vertex_id]], const device XIn *v [[buffer(0)]],\n"
"                 constant VU &u [[buffer(1)]]) {\n"
"  XOut o;\n"
"  o.pos = to_clip(v[vid].p, u);\n"
"  o.d0 = v[vid].d0; o.d1 = v[vid].d1; o.fog = v[vid].fog.x;\n"
"  o.tc0 = v[vid].tc[0]; o.tc1 = v[vid].tc[1]; o.tc2 = v[vid].tc[2]; o.tc3 = v[vid].tc[3];\n"
"  return o;\n"
"}\n"
"struct RCU {\n"
"  float4 f0[8]; float4 f1[8]; float4 fc0; float4 fc1; float4 fogc; float4 ts[4];\n"
"  uint cicw[8]; uint aicw[8]; uint cocw[8]; uint aocw[8];\n"
"  uint final0, final1, control, stage_program;\n"
"  uint clip_plane_mode, has_final, alpha_on, alpha_func;\n"
"  uint alpha_ref, p0, p1, p2;\n"
"};\n"
"static float map_in(float x, uint b) {\n"
"  float p = max(x, 0.0);\n"
"  switch ((b >> 5) & 7u) {\n"
"  case 0u: return p; case 1u: return 1.0 - clamp(x, 0.0, 1.0);\n"
"  case 2u: return 2.0 * p - 1.0; case 3u: return -2.0 * p + 1.0;\n"
"  case 4u: return p - 0.5; case 5u: return -p + 0.5;\n"
"  case 6u: return x; default: return -x; }\n"
"}\n"
"static float3 map_out3(float3 x, uint m) {\n"
"  switch (m) {\n"
"  case 0x08u: return x - 0.5; case 0x10u: return x * 2.0;\n"
"  case 0x18u: return (x - 0.5) * 2.0; case 0x20u: return x * 4.0;\n"
"  case 0x30u: return x * 0.5; default: return x; }\n"
"}\n"
"static float3 rd_rgb(thread float4 *R, uint b) {\n"
"  float4 r = R[b & 15u];\n"
"  float3 v = (b & 0x10u) != 0u ? float3(r.a) : r.rgb;\n"
"  return float3(map_in(v.x, b), map_in(v.y, b), map_in(v.z, b));\n"
"}\n"
"static float rd_a(thread float4 *R, uint b) {\n"
"  float4 r = R[b & 15u];\n"
"  return map_in((b & 0x10u) != 0u ? r.a : r.b, b);\n"
"}\n"
"static float4 stage_fetch(uint st, float4 c, constant RCU &u, texture2d<float> t,\n"
"                          sampler s, thread bool &kill) {\n"
"  uint mode = (u.stage_program >> (st * 5u)) & 31u;\n"
"  if (mode == 0u) return float4(0.0, 0.0, 0.0, 1.0);\n"
"  if (mode <= 3u) {\n"
"    float4 ts = u.ts[st];\n"
"    if (ts.z < 0.5) return float4(0.0);\n"
"    if (ts.z > 1.5) return float4(1.0);\n"
"    float2 uv;\n"
"    if (mode == 3u) uv = c.xy;\n"
"    else { float q = c.w != 0.0 ? c.w : 1.0; uv = c.xy / q; }\n"
"    float4 r = t.sample(s, uv * ts.xy);\n"
"    if (ts.w > 0.5) r.a = 1.0;\n"
"    return r;\n"
"  }\n"
"  if (mode == 4u) return clamp(c, 0.0, 1.0);\n"
"  if (mode == 5u) {\n"
"    for (uint j = 0u; j < 4u; j++) {\n"
"      bool ge = ((u.clip_plane_mode >> (st * 4u + j)) & 1u) != 0u;\n"
"      if (ge ? c[j] >= 0.0 : c[j] < 0.0) kill = true;\n"
"    }\n"
"    return float4(0.0);\n"
"  }\n"
"  return float4(0.0);\n"
"}\n"
"fragment float4 x_fs(XOut i [[stage_in]], constant RCU &u [[buffer(0)]],\n"
"    texture2d<float> t0 [[texture(0)]], texture2d<float> t1 [[texture(1)]],\n"
"    texture2d<float> t2 [[texture(2)]], texture2d<float> t3 [[texture(3)]],\n"
"    sampler s0 [[sampler(0)]], sampler s1 [[sampler(1)]],\n"
"    sampler s2 [[sampler(2)]], sampler s3 [[sampler(3)]]) {\n"
"  bool kill = false;\n"
"  float4 T0 = stage_fetch(0u, i.tc0, u, t0, s0, kill);\n"
"  float4 T1 = stage_fetch(1u, i.tc1, u, t1, s1, kill);\n"
"  float4 T2 = stage_fetch(2u, i.tc2, u, t2, s2, kill);\n"
"  float4 T3 = stage_fetch(3u, i.tc3, u, t3, s3, kill);\n"
"  if (kill) discard_fragment();\n"
"  float4 R[16];\n"
"  for (int k = 0; k < 16; k++) R[k] = float4(0.0);\n"
"  R[3] = float4(u.fogc.rgb, i.fog);\n"
"  R[4] = i.d0; R[5] = i.d1;\n"
"  R[8] = T0; R[9] = T1; R[10] = T2; R[11] = T3;\n"
"  R[12].a = (u.stage_program & 31u) != 0u ? T0.a : 1.0;\n"
"  uint n = min(u.control & 255u, 8u), flags = u.control >> 8;\n"
"  for (uint s = 0u; s < n; s++) {\n"
"    uint icw = u.cicw[s], ocw = u.cocw[s], aicw = u.aicw[s], aocw = u.aocw[s];\n"
"    uint fl = ocw >> 12, afl = aocw >> 12;\n"
"    R[1] = u.f0[(flags & 0x10u) != 0u ? s : 0u];\n"
"    R[2] = u.f1[(flags & 0x100u) != 0u ? s : 0u];\n"
"    float x = clamp(R[12].a, -1.0, 1.0);\n"
"    int mv = int(x * 255.0 + (x >= 0.0 ? 0.5 : -0.5));\n"
"    bool mux = (flags & 1u) != 0u ? (mv & 0x80) != 0 : (mv & 1) != 0;\n"
"    float3 A = rd_rgb(R, icw >> 24), B = rd_rgb(R, icw >> 16);\n"
"    float3 C = rd_rgb(R, icw >> 8), D = rd_rgb(R, icw);\n"
"    float aA = rd_a(R, aicw >> 24), aB = rd_a(R, aicw >> 16);\n"
"    float aC = rd_a(R, aicw >> 8), aD = rd_a(R, aicw);\n"
"    float3 pab = (fl & 2u) != 0u ? float3(dot(A, B)) : A * B;\n"
"    float3 pcd = (fl & 1u) != 0u ? float3(dot(C, D)) : C * D;\n"
"    float3 sum = (fl & 4u) != 0u ? (mux ? pcd : pab) : pab + pcd;\n"
"    uint om = fl & 0x38u, am = afl & 0x38u;\n"
"    float3 ab = clamp(map_out3(pab, om), -1.0, 1.0);\n"
"    float3 cd = clamp(map_out3(pcd, om), -1.0, 1.0);\n"
"    float3 ms = clamp(map_out3(sum, om), -1.0, 1.0);\n"
"    float pa = aA * aB, pc = aC * aD;\n"
"    float sa = (afl & 4u) != 0u ? (mux ? pc : pa) : pa + pc;\n"
"    float aab = clamp(map_out3(float3(pa), am).x, -1.0, 1.0);\n"
"    float acd = clamp(map_out3(float3(pc), am).x, -1.0, 1.0);\n"
"    float ams = clamp(map_out3(float3(sa), am).x, -1.0, 1.0);\n"
"    uint d;\n"
"    d = (ocw >> 4) & 15u; if (d != 0u) { R[d].rgb = ab; if ((fl & 0x80u) != 0u) R[d].a = ab.b; }\n"
"    d = ocw & 15u; if (d != 0u) { R[d].rgb = cd; if ((fl & 0x40u) != 0u) R[d].a = cd.b; }\n"
"    d = (ocw >> 8) & 15u; if (d != 0u) R[d].rgb = ms;\n"
"    d = (aocw >> 4) & 15u; if (d != 0u) R[d].a = aab;\n"
"    d = aocw & 15u; if (d != 0u) R[d].a = acd;\n"
"    d = (aocw >> 8) & 15u; if (d != 0u) R[d].a = ams;\n"
"    R[0] = float4(0.0);\n"
"  }\n"
"  float4 o;\n"
"  if (u.has_final != 0u) {\n"
"    uint f0 = u.final0, f1 = u.final1, ff = f1 & 255u;\n"
"    R[1] = u.fc0; R[2] = u.fc1;\n"
"    float3 a = (ff & 0x40u) != 0u ? 1.0 - R[5].rgb : R[5].rgb;\n"
"    float3 b = (ff & 0x20u) != 0u ? 1.0 - R[12].rgb : R[12].rgb;\n"
"    R[14] = float4((ff & 0x80u) != 0u ? clamp(a + b, 0.0, 1.0) : a + b, 0.0);\n"
"    float3 E = rd_rgb(R, f1 >> 24), F = rd_rgb(R, f1 >> 16);\n"
"    R[15] = float4(E * F, 0.0);\n"
"    float3 A = rd_rgb(R, f0 >> 24), B = rd_rgb(R, f0 >> 16);\n"
"    float3 C = rd_rgb(R, f0 >> 8), D = rd_rgb(R, f0);\n"
"    o = float4(D + C * (1.0 - A) + B * A, rd_a(R, f1 >> 8));\n"
"  } else {\n"
"    o = R[12];\n"
"  }\n"
"  o = clamp(o, 0.0, 1.0);\n"
"  if (!alpha_ok(o.a, u.alpha_on, u.alpha_func, u.alpha_ref)) discard_fragment();\n"
"  return o;\n"
"}\n"
/* clears: one triangle over the scissor */
"struct CU { float4 color; float z; float p0, p1, p2; };\n"
"struct COut { float4 pos [[position]]; };\n"
"vertex COut clear_vs(uint vid [[vertex_id]], constant CU &u [[buffer(0)]]) {\n"
"  COut o;\n"
"  float2 p = float2(vid == 1u ? 3.0 : -1.0, vid == 2u ? 3.0 : -1.0);\n"
"  o.pos = float4(p, u.z, 1.0);\n"
"  return o;\n"
"}\n"
"fragment float4 clear_fs(constant CU &u [[buffer(0)]]) {\n"
"  return u.color;\n"
"}\n"
/* readback at a resolution scale: the box average of each scale x scale block */
"struct DU { uint scale; uint p0, p1, p2; };\n"
"vertex COut down_vs(uint vid [[vertex_id]]) {\n"
"  COut o;\n"
"  o.pos = float4(vid == 1u ? 3.0 : -1.0, vid == 2u ? 3.0 : -1.0, 0.0, 1.0);\n"
"  return o;\n"
"}\n"
"fragment float4 down_fs(COut i [[stage_in]], constant DU &u [[buffer(0)]],\n"
"                        texture2d<float> t [[texture(0)]]) {\n"
"  uint2 b = uint2(i.pos.xy) * u.scale;\n"
"  float4 s = float4(0.0);\n"
"  for (uint y = 0u; y < u.scale; y++)\n"
"    for (uint x = 0u; x < u.scale; x++) s += t.read(b + uint2(x, y));\n"
"  return s / float(u.scale * u.scale);\n"
"}\n"
/* the finished frame into the window's own present (gpu_present) */
"struct POut { float4 pos [[position]]; float2 uv; };\n"
"vertex POut pres_vs(uint vid [[vertex_id]]) {\n"
"  POut o;\n"
"  float2 p = float2(vid & 1u ? 1.0 : -1.0, vid & 2u ? -1.0 : 1.0);\n"
"  o.pos = float4(p, 0.0, 1.0);\n"
"  o.uv = float2(vid & 1u ? 1.0 : 0.0, vid & 2u ? 1.0 : 0.0);\n"
"  return o;\n"
"}\n"
"fragment float4 pres_fs(POut i [[stage_in]], texture2d<float> t [[texture(0)]],\n"
"                        sampler s [[sampler(0)]]) {\n"
"  return float4(t.sample(s, i.uv).rgb, 1.0);\n"
"}\n";

/* Must match the MSL structs above. */
typedef struct { float inv[2]; float zscale; float pad; } VU;
typedef struct { float ts[4]; uint32_t alpha_on, alpha_func, alpha_ref, pad; } BU;
typedef struct {
    float f0[8][4], f1[8][4], fc0[4], fc1[4], fogc[4], ts[4][4];
    uint32_t cicw[8], aicw[8], cocw[8], aocw[8];
    uint32_t final0, final1, control, stage_program;
    uint32_t clip_plane_mode, has_final, alpha_on, alpha_func;
    uint32_t alpha_ref, p0, p1, p2;
} RCU;
typedef struct { float color[4]; float z, p0, p1, p2; } CU;

/* ---- state ---------------------------------------------------------------- */

static id<MTLDevice> s_dev;
static id<MTLCommandQueue> s_queue;
static id<MTLFunction> s_fn_base_vs, s_fn_base_fs, s_fn_x_vs, s_fn_x_fs, s_fn_clear_vs, s_fn_clear_fs;
static id<MTLFunction> s_fn_down_vs, s_fn_down_fs, s_fn_pres_vs, s_fn_pres_fs;
static id<MTLCommandBuffer> s_cb;               /* retained; the work being recorded */
static id<MTLRenderCommandEncoder> s_enc;       /* retained */
#define NRING 3                                 /* frames the GPU may be behind */
#define VRING_BYTES (32u << 20)
static id<MTLBuffer> s_ring[NRING];
static id<MTLCommandBuffer> s_ring_cb[NRING];   /* retained: the committed work reading that ring */
static int s_ri;
static id<MTLBuffer> s_vring;                   /* s_ring[s_ri] */
static uint32_t s_vring_pos;
static id<MTLTexture> s_white, s_black;
static uint8_t *s_mem;
static uint32_t s_epoch = 1, s_flips;
static uint32_t S = 1;                          /* resolution scale (RECOMP_RES_SCALE) */
static volatile int s_paused;                   /* app inactive: hold submissions */
extern volatile long g_xbox_host_paused;        /* nv2a_pfb_flush.c */

static struct {
    uint32_t draws, xdraws, vdraws, vcpu, clears, tex_uploads, tex_hits, tex_evicts, alias, readbacks, flushes, depth_tex;
    double gpu_wait_ms;
} s_st;

typedef struct {
    uint32_t va, pitch, bpp, swz;
    uint32_t w, h;
    id<MTLTexture> tex;
    int drawn;              /* GPU holds pixels guest memory does not */
    uint32_t used_flip;     /* last flip it was drawn in */
} Surf;
#define MAX_SURF 48
static Surf s_surf[MAX_SURF];

typedef struct {
    uint32_t va, w, h;
    id<MTLTexture> tex;
    uint32_t used_flip;
} Depth;
#define MAX_DEPTH 16
static Depth s_depth[MAX_DEPTH];

static Surf *s_enc_color;
static Depth *s_enc_depth;

static double now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

/* ---- command buffer -------------------------------------------------------- */

static void end_encoder(void)
{
    if (s_enc) {
        [s_enc endEncoding];
        [s_enc release];
        s_enc = nil;
    }
    s_enc_color = NULL;
    s_enc_depth = NULL;
}

static void ensure_cb(void)
{
    if (!s_cb)
        s_cb = [[s_queue commandBuffer] retain];
}

/* iOS refuses GPU work from an app in the background: hold it until the
 * app is active again (the guest waits here, as on a slow GPU). */
static void wait_active(void)
{
    int said = 0;
    while (__atomic_load_n(&s_paused, __ATOMIC_ACQUIRE)) {
        if (!said++)
            fprintf(stderr, "[METAL] app inactive: GPU work held\n");
        usleep(20000);
    }
    if (said)
        fprintf(stderr, "[METAL] app active again: GPU work resumes\n");
}

/* Mipmap generation for the textures uploaded since the last submit, in
 * one command buffer and one blit encoder (run8 committed a command buffer
 * per texture: 300-600 of them in a streaming burst, and the frame waited). */
static id<MTLCommandBuffer> s_mip_cb;
static id<MTLBlitCommandEncoder> s_mip_blit;

static void mip_queue(id<MTLTexture> tex)
{
    if (!s_mip_cb) {
        s_mip_cb = [[s_queue commandBuffer] retain];
        s_mip_blit = [[s_mip_cb blitCommandEncoder] retain];
    }
    [s_mip_blit generateMipmapsForTexture:tex];
}

/* Commit before the work that samples the mips: one queue runs command
 * buffers in commit order. */
static void mip_flush(void)
{
    if (!s_mip_cb)
        return;
    [s_mip_blit endEncoding];
    [s_mip_blit release];
    s_mip_blit = nil;
    wait_active();
    [s_mip_cb commit];
    [s_mip_cb release];
    s_mip_cb = nil;
}

/* GPU busy time, summed by the command buffers' completion handlers (any
 * thread) and taken per flip for the HUD. */
static pthread_mutex_t s_gt_lock = PTHREAD_MUTEX_INITIALIZER;
static double s_gt_acc, s_gpu_ms;

static void gpu_time_add(double sec)
{
    pthread_mutex_lock(&s_gt_lock);
    s_gt_acc += sec;
    pthread_mutex_unlock(&s_gt_lock);
}

static void wait_cb(id<MTLCommandBuffer> cb)
{
    if (cb.status < MTLCommandBufferStatusCompleted) {
        double t = now_ms();
        [cb waitUntilCompleted];
        s_st.gpu_wait_ms += now_ms() - t;
    }
    if (cb.status == MTLCommandBufferStatusError) {
        static int said;
        if (said++ < 5)
            fprintf(stderr, "[METAL] command buffer failed: %s\n", cb.error.localizedDescription.UTF8String);
    }
}

/* Commit the recorded work without waiting and move to the next vertex
 * ring; wait only if the GPU still reads that ring (NRING submits ago).
 * Textures are never rewritten in place (tex_upload makes a new one), so
 * work in flight keeps what it was recorded with. */
static void submit(void)
{
    end_encoder();
    mip_flush();
    if (s_cb) {
        wait_active();
        [s_cb addCompletedHandler:^(id<MTLCommandBuffer> cb) {
            double t = cb.GPUEndTime - cb.GPUStartTime;
            if (t > 0.0 && t < 1.0)
                gpu_time_add(t);
        }];
        [s_cb commit];
        if (s_ring_cb[s_ri])
            [s_ring_cb[s_ri] release];
        s_ring_cb[s_ri] = s_cb;           /* keeps the reference */
        s_cb = nil;
        s_st.flushes++;
        s_ri = (s_ri + 1) % NRING;
        if (s_ring_cb[s_ri]) {
            wait_cb(s_ring_cb[s_ri]);
            [s_ring_cb[s_ri] release];
            s_ring_cb[s_ri] = nil;
        }
        s_vring = s_ring[s_ri];
    }
    s_vring_pos = 0;
    s_epoch++;
}

/* ---- surfaces ---------------------------------------------------------------- */

static uint32_t surface_format(void) { return nv2a_backend_reg(0x0208); }

/* A colour surface of w x h title pixels: S times that on the GPU. */
static id<MTLTexture> new_rt(uint32_t w, uint32_t h)
{
    MTLTextureDescriptor *d = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w * S height:h * S mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModeShared;
    return [s_dev newTextureWithDescriptor:d];
}

static void rgb565_to_bgra(const uint16_t *src, uint32_t *dst, uint32_t n)
{
    uint32_t i;
    for (i = 0; i < n; i++) {
        uint32_t p = src[i];
        uint32_t r = (p >> 11) & 31, g = (p >> 5) & 63, b = p & 31;
        dst[i] = 0xFF000000u | ((r << 3 | r >> 2) << 16) | ((g << 2 | g >> 4) << 8) | (b << 3 | b >> 2);
    }
}

static void bgra_to_rgb565(const uint32_t *src, uint16_t *dst, uint32_t n)
{
    uint32_t i;
    for (i = 0; i < n; i++) {
        uint32_t p = src[i];
        dst[i] = (uint16_t)(((p >> 8) & 0xF800) | ((p >> 5) & 0x07E0) | ((p >> 3) & 0x001F));
    }
}

/* A new linear surface starts as guest memory holds it (each pixel S x S). */
static void surf_load_guest(Surf *f)
{
    uint32_t rows = f->h, cols = f->pitch / f->bpp, y, x, k;
    uint32_t *tmp, *big;
    if (f->swz || !f->pitch)
        return;
    if (cols > f->w)
        cols = f->w;
    if (f->bpp == 4 && S == 1) {
        [f->tex replaceRegion:MTLRegionMake2D(0, 0, cols, rows) mipmapLevel:0
                    withBytes:s_mem + f->va bytesPerRow:f->pitch];
        return;
    }
    tmp = (uint32_t *)malloc((size_t)cols * rows * 4);
    if (!tmp) return;
    for (y = 0; y < rows; y++) {
        const uint8_t *src = s_mem + f->va + (size_t)y * f->pitch;
        if (f->bpp == 4)
            memcpy(tmp + (size_t)y * cols, src, (size_t)cols * 4);
        else
            rgb565_to_bgra((const uint16_t *)src, tmp + (size_t)y * cols, cols);
    }
    if (S == 1) {
        [f->tex replaceRegion:MTLRegionMake2D(0, 0, cols, rows) mipmapLevel:0
                    withBytes:tmp bytesPerRow:cols * 4];
        free(tmp);
        return;
    }
    big = (uint32_t *)malloc((size_t)cols * S * rows * S * 4);
    if (big) {
        for (y = 0; y < rows * S; y++) {
            const uint32_t *s = tmp + (size_t)(y / S) * cols;
            uint32_t *d = big + (size_t)y * cols * S;
            for (x = 0; x < cols; x++)
                for (k = 0; k < S; k++)
                    *d++ = s[x];
        }
        [f->tex replaceRegion:MTLRegionMake2D(0, 0, cols * S, rows * S) mipmapLevel:0
                    withBytes:big bytesPerRow:cols * S * 4];
        free(big);
    }
    free(tmp);
}

static Surf *find_surf(uint32_t va)
{
    Surf *best = NULL;
    int i;
    for (i = 0; i < MAX_SURF; i++)
        if (s_surf[i].tex && s_surf[i].va == va && (!best || s_surf[i].used_flip > best->used_flip))
            best = &s_surf[i];
    return best;
}

static Surf *get_surf(const Nv2aSurface *s)
{
    uint32_t fmt = surface_format();
    uint32_t swz = ((fmt >> 8) & 0xF) == 2;
    uint32_t bpp = s->bytes_per_pixel ? s->bytes_per_pixel : 4;
    uint32_t w, h;
    Surf *f = NULL, *victim = NULL;
    int i;

    if (swz) {
        w = 1u << ((fmt >> 16) & 0xF);
        h = 1u << ((fmt >> 24) & 0xF);
    } else {
        w = s->pitch / bpp;
        h = s->clip_y + s->height;
    }
    if (w < s->clip_x + s->width) w = s->clip_x + s->width;
    if (h < s->clip_y + s->height) h = s->clip_y + s->height;
    if (!w || !h || w > 8192 || h > 8192)
        return NULL;

    for (i = 0; i < MAX_SURF; i++) {
        Surf *c = &s_surf[i];
        if (c->tex && c->va == s->color_va && c->pitch == s->pitch && c->bpp == bpp && c->swz == swz) {
            f = c;
            break;
        }
    }
    if (f && (f->w < w || f->h < h)) {
        /* Grow, keeping what was drawn. */
        uint32_t nw = w > f->w ? w : f->w, nh = h > f->h ? h : f->h;
        id<MTLTexture> nt = new_rt(nw, nh);
        if (!nt) return NULL;
        end_encoder();
        ensure_cb();
        {
            id<MTLBlitCommandEncoder> b = [s_cb blitCommandEncoder];
            [b copyFromTexture:f->tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                    sourceSize:MTLSizeMake(f->w * S, f->h * S, 1) toTexture:nt destinationSlice:0
              destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            [b endEncoding];
        }
        [f->tex release];
        f->tex = nt;
        f->w = nw;
        f->h = nh;
    }
    if (!f) {
        for (i = 0; i < MAX_SURF; i++) {
            if (!s_surf[i].tex) { victim = &s_surf[i]; break; }
            if (!victim || s_surf[i].used_flip < victim->used_flip)
                victim = &s_surf[i];
        }
        if (victim->tex) {
            if (s_enc_color == victim) end_encoder();
            [victim->tex release];
        }
        memset(victim, 0, sizeof *victim);
        victim->tex = new_rt(w, h);
        if (!victim->tex) return NULL;
        victim->va = s->color_va;
        victim->pitch = s->pitch;
        victim->bpp = bpp;
        victim->swz = swz;
        victim->w = w;
        victim->h = h;
        surf_load_guest(victim);
        f = victim;
    }
    f->used_flip = s_flips;
    return f;
}

static Depth *get_depth(uint32_t va, uint32_t w, uint32_t h)
{
    Depth *victim = NULL;
    int i;
    if (!va) return NULL;
    for (i = 0; i < MAX_DEPTH; i++)
        if (s_depth[i].tex && s_depth[i].va == va && s_depth[i].w == w && s_depth[i].h == h) {
            s_depth[i].used_flip = s_flips;
            return &s_depth[i];
        }
    for (i = 0; i < MAX_DEPTH; i++) {
        if (!s_depth[i].tex) { victim = &s_depth[i]; break; }
        if (!victim || s_depth[i].used_flip < victim->used_flip)
            victim = &s_depth[i];
    }
    if (victim->tex) {
        if (s_enc_depth == victim) end_encoder();
        [victim->tex release];
        victim->tex = nil;
    }
    {
        MTLTextureDescriptor *d = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                         width:w * S height:h * S mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget;
        d.storageMode = MTLStorageModePrivate;
        victim->tex = [s_dev newTextureWithDescriptor:d];
    }
    if (!victim->tex) return NULL;
    victim->va = va;
    victim->w = w;
    victim->h = h;
    victim->used_flip = s_flips;
    /* A fresh depth buffer reads "far" and stencil 0. */
    end_encoder();
    ensure_cb();
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.depthAttachment.texture = victim->tex;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.clearDepth = 1.0;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        rp.stencilAttachment.texture = victim->tex;
        rp.stencilAttachment.loadAction = MTLLoadActionClear;
        rp.stencilAttachment.clearStencil = 0;
        rp.stencilAttachment.storeAction = MTLStoreActionStore;
        rp.renderTargetWidth = w * S;
        rp.renderTargetHeight = h * S;
        [[s_cb renderCommandEncoderWithDescriptor:rp] endEncoding];
    }
    return victim;
}

static void begin_encoder(Surf *c, Depth *d)
{
    MTLRenderPassDescriptor *rp;
    if (s_enc && s_enc_color == c && s_enc_depth == d)
        return;
    end_encoder();
    ensure_cb();
    rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = c->tex;
    rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    if (d) {
        rp.depthAttachment.texture = d->tex;
        rp.depthAttachment.loadAction = MTLLoadActionLoad;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        rp.stencilAttachment.texture = d->tex;
        rp.stencilAttachment.loadAction = MTLLoadActionLoad;
        rp.stencilAttachment.storeAction = MTLStoreActionStore;
    }
    s_enc = [[s_cb renderCommandEncoderWithDescriptor:rp] retain];
    [s_enc setDepthClipMode:MTLDepthClipModeClamp];
    [s_enc setCullMode:MTLCullModeNone];
    s_enc_color = c;
    s_enc_depth = d;
}

/* A new pass that starts with a whole-surface clear: the clear becomes the
 * pass's load action, so the tile memory is cleared instead of the old
 * contents being read back in at the resolution scale and drawn over. */
static void begin_encoder_clear(Surf *c, Depth *d, int ccol, MTLClearColor col, int cdep, double z,
                                int cst, uint32_t st)
{
    MTLRenderPassDescriptor *rp;
    end_encoder();
    ensure_cb();
    rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = c->tex;
    rp.colorAttachments[0].loadAction = ccol ? MTLLoadActionClear : MTLLoadActionLoad;
    rp.colorAttachments[0].clearColor = col;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    if (d) {
        rp.depthAttachment.texture = d->tex;
        rp.depthAttachment.loadAction = cdep ? MTLLoadActionClear : MTLLoadActionLoad;
        rp.depthAttachment.clearDepth = z;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        rp.stencilAttachment.texture = d->tex;
        rp.stencilAttachment.loadAction = cst ? MTLLoadActionClear : MTLLoadActionLoad;
        rp.stencilAttachment.clearStencil = st;
        rp.stencilAttachment.storeAction = MTLStoreActionStore;
    }
    s_enc = [[s_cb renderCommandEncoderWithDescriptor:rp] retain];
    [s_enc setDepthClipMode:MTLDepthClipModeClamp];
    [s_enc setCullMode:MTLCullModeNone];
    s_enc_color = c;
    s_enc_depth = d;
}

/* ---- pipelines and fixed state ------------------------------------------------ */

static MTLBlendFactor blend_factor(uint32_t f)
{
    switch (f) {
    case 0x0000: return MTLBlendFactorZero;
    case 0x0001: return MTLBlendFactorOne;
    case 0x0300: return MTLBlendFactorSourceColor;
    case 0x0301: return MTLBlendFactorOneMinusSourceColor;
    case 0x0302: return MTLBlendFactorSourceAlpha;
    case 0x0303: return MTLBlendFactorOneMinusSourceAlpha;
    case 0x0304: return MTLBlendFactorDestinationAlpha;
    case 0x0305: return MTLBlendFactorOneMinusDestinationAlpha;
    case 0x0306: return MTLBlendFactorDestinationColor;
    case 0x0307: return MTLBlendFactorOneMinusDestinationColor;
    case 0x0308: return MTLBlendFactorSourceAlphaSaturated;
    case 0x8001: return MTLBlendFactorBlendColor;
    case 0x8002: return MTLBlendFactorOneMinusBlendColor;
    case 0x8003: return MTLBlendFactorBlendAlpha;
    case 0x8004: return MTLBlendFactorOneMinusBlendAlpha;
    default:     return MTLBlendFactorOne;
    }
}

static MTLBlendOperation blend_op(uint32_t e)
{
    switch (e) {
    case 0x800A: return MTLBlendOperationSubtract;
    case 0x800B: return MTLBlendOperationReverseSubtract;
    case 0x8007: return MTLBlendOperationMin;
    case 0x8008: return MTLBlendOperationMax;
    default:     return MTLBlendOperationAdd;
    }
}

static MTLColorWriteMask write_mask(uint32_t m)
{
    MTLColorWriteMask w = MTLColorWriteMaskNone;
    if (m & 0x00010000u) w |= MTLColorWriteMaskRed;
    if (m & 0x00000100u) w |= MTLColorWriteMaskGreen;
    if (m & 0x00000001u) w |= MTLColorWriteMaskBlue;
    if (m & 0x01000000u) w |= MTLColorWriteMaskAlpha;
    return w;
}

enum { PIPE_BASE = 0, PIPE_X = 1, PIPE_CLEAR = 2, PIPE_DOWN = 3, PIPE_VSH = 4 };
#define MAX_PIPE 4096                   /* power of two, open addressing */
static struct { uint64_t key, key2; id<MTLRenderPipelineState> ps; } s_pipe[MAX_PIPE];
static int s_npipe;

/* vfn/vid: PIPE_VSH's vertex shader and its number (part of the key). */
static id<MTLRenderPipelineState> get_pipe_v(int kind, id<MTLFunction> vfn, uint32_t vid, int has_depth,
                                             const Nv2aRenderState *rs, MTLColorWriteMask mask)
{
    uint64_t key = (uint64_t)kind | (uint64_t)has_depth << 3 | (uint64_t)mask << 4;
    uint64_t key2 = vid, h;
    int blend = rs && rs->blend_enable;
    MTLRenderPipelineDescriptor *d;
    NSError *err = nil;
    id<MTLRenderPipelineState> ps;
    uint32_t slot;
    int i;

    if (blend)
        key |= 1ull << 8 | (uint64_t)(rs->blend_src & 0xFFFF) << 9
             | (uint64_t)(rs->blend_dst & 0xFFFF) << 25 | (uint64_t)(rs->blend_eq & 0xFFFF) << 41;
    h = (key ^ key2 * 0x9E3779B97F4A7C15ull) * 0xBF58476D1CE4E5B9ull;
    slot = (uint32_t)(h >> 40) & (MAX_PIPE - 1);
    for (; s_pipe[slot].ps; slot = (slot + 1) & (MAX_PIPE - 1))
        if (s_pipe[slot].key == key && s_pipe[slot].key2 == key2)
            return s_pipe[slot].ps;
    d = [[MTLRenderPipelineDescriptor alloc] init];
    switch (kind) {
    case PIPE_BASE: d.vertexFunction = s_fn_base_vs; d.fragmentFunction = s_fn_base_fs; break;
    case PIPE_X:    d.vertexFunction = s_fn_x_vs;    d.fragmentFunction = s_fn_x_fs; break;
    case PIPE_DOWN: d.vertexFunction = s_fn_down_vs; d.fragmentFunction = s_fn_down_fs; break;
    case PIPE_VSH:  d.vertexFunction = vfn;          d.fragmentFunction = s_fn_x_fs; break;
    default:        d.vertexFunction = s_fn_clear_vs; d.fragmentFunction = s_fn_clear_fs; break;
    }
    d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    d.colorAttachments[0].writeMask = mask;
    if (blend) {
        MTLBlendFactor sf = blend_factor(rs->blend_src), df = blend_factor(rs->blend_dst);
        MTLBlendOperation op = blend_op(rs->blend_eq);
        d.colorAttachments[0].blendingEnabled = YES;
        d.colorAttachments[0].sourceRGBBlendFactor = sf;
        d.colorAttachments[0].destinationRGBBlendFactor = df;
        d.colorAttachments[0].sourceAlphaBlendFactor = sf;
        d.colorAttachments[0].destinationAlphaBlendFactor = df;
        d.colorAttachments[0].rgbBlendOperation = op;
        d.colorAttachments[0].alphaBlendOperation = op;
    }
    if (has_depth) {
        d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
        d.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    }
    ps = [s_dev newRenderPipelineStateWithDescriptor:d error:&err];
    [d release];
    if (!ps) {
        static int said;
        if (said++ < 5)
            fprintf(stderr, "[METAL] pipeline failed: %s\n", err.localizedDescription.UTF8String);
        return nil;
    }
    if (s_npipe >= MAX_PIPE * 3 / 4) {
        /* Full: start over (encoders hold their own references). */
        for (i = 0; i < MAX_PIPE; i++)
            if (s_pipe[i].ps) { [s_pipe[i].ps release]; s_pipe[i].ps = nil; }
        s_npipe = 0;
        slot = (uint32_t)(h >> 40) & (MAX_PIPE - 1);
    }
    s_pipe[slot].key = key;
    s_pipe[slot].key2 = key2;
    s_pipe[slot].ps = ps;
    s_npipe++;
    return ps;
}

static id<MTLRenderPipelineState> get_pipe(int kind, int has_depth, const Nv2aRenderState *rs,
                                           MTLColorWriteMask mask)
{
    return get_pipe_v(kind, nil, 0, has_depth, rs, mask);
}

static MTLStencilOperation stencil_op(uint32_t o)
{
    switch (o) {
    case 0x0000: return MTLStencilOperationZero;
    case 0x1E01: return MTLStencilOperationReplace;
    case 0x1E02: return MTLStencilOperationIncrementClamp;
    case 0x1E03: return MTLStencilOperationDecrementClamp;
    case 0x150A: return MTLStencilOperationInvert;
    case 0x8507: return MTLStencilOperationIncrementWrap;
    case 0x8508: return MTLStencilOperationDecrementWrap;
    default:     return MTLStencilOperationKeep;
    }
}

static MTLCompareFunction cmp_func(uint32_t f)
{
    return f >= 0x200 && f <= 0x207 ? (MTLCompareFunction)(f - 0x200) : MTLCompareFunctionAlways;
}

#define MAX_DSS 256
static struct { uint64_t k0, k1; id<MTLDepthStencilState> ds; } s_dss[MAX_DSS];
static int s_ndss;

/* depth: 0 none, else test on/off, func, write. stencil likewise. */
static id<MTLDepthStencilState> get_dss(int dtest, uint32_t dfunc, int dwrite, int stest,
                                        uint32_t sfunc, uint32_t smask, uint32_t swmask,
                                        uint32_t sfail, uint32_t szfail, uint32_t szpass)
{
    uint64_t k0 = (uint64_t)(dtest != 0) | (uint64_t)(dwrite != 0) << 1 | (uint64_t)(stest != 0) << 2
                | (uint64_t)(dfunc & 0xFFF) << 4 | (uint64_t)(sfunc & 0xFFF) << 16
                | (uint64_t)(smask & 0xFF) << 28 | (uint64_t)(swmask & 0xFF) << 36;
    uint64_t k1 = (uint64_t)(sfail & 0xFFFF) | (uint64_t)(szfail & 0xFFFF) << 16
                | (uint64_t)(szpass & 0xFFFF) << 32;
    MTLDepthStencilDescriptor *d;
    id<MTLDepthStencilState> ds;
    int i;

    if (!stest) k1 = 0, k0 &= 0xFFFFull;
    for (i = 0; i < s_ndss; i++)
        if (s_dss[i].k0 == k0 && s_dss[i].k1 == k1)
            return s_dss[i].ds;
    d = [[MTLDepthStencilDescriptor alloc] init];
    d.depthCompareFunction = dtest ? cmp_func(dfunc) : MTLCompareFunctionAlways;
    d.depthWriteEnabled = dwrite ? YES : NO;
    if (stest) {
        MTLStencilDescriptor *s = [[MTLStencilDescriptor alloc] init];
        s.stencilCompareFunction = cmp_func(sfunc);
        s.readMask = smask & 0xFF;
        s.writeMask = swmask & 0xFF;
        s.stencilFailureOperation = stencil_op(sfail);
        s.depthFailureOperation = stencil_op(szfail);
        s.depthStencilPassOperation = stencil_op(szpass);
        d.frontFaceStencil = s;
        d.backFaceStencil = s;
        [s release];
    }
    ds = [s_dev newDepthStencilStateWithDescriptor:d];
    [d release];
    if (s_ndss == MAX_DSS) {
        for (i = 0; i < s_ndss; i++) [s_dss[i].ds release];
        s_ndss = 0;
    }
    s_dss[s_ndss].k0 = k0;
    s_dss[s_ndss].k1 = k1;
    s_dss[s_ndss].ds = ds;
    s_ndss++;
    return ds;
}

static id<MTLDepthStencilState> dss_for(const Nv2aRenderState *rs, int has_depth)
{
    if (!has_depth)
        return get_dss(0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    /* GL rule: with the depth test off the depth buffer is not written. */
    return get_dss(rs->depth_test_enable, rs->depth_func,
                   rs->depth_test_enable && rs->depth_write,
                   rs->stencil_enable, rs->stencil_func, rs->stencil_func_mask,
                   rs->stencil_write_mask, rs->stencil_fail, rs->stencil_zfail, rs->stencil_zpass);
}

/* ---- samplers ------------------------------------------------------------------ */

/* NV2A BORDER (4): with the border source set to colour, texels outside the
 * image read SET_TEXTURE_BORDER_COLOR. Halo 2's projected object shadows and
 * lights rely on it: outside the little shadow texture they read a neutral
 * colour. Run13 read transparent black there, which drew a box around every
 * character's shadow and light that moved with them. Metal has three border
 * colours; the nearest one is used (bc: 0 none/edge, 1 clear, 2 black, 3 white). */
static int border_pick(uint32_t border_src, uint32_t border)
{
    uint32_t a = border >> 24, r = (border >> 16) & 0xFF, g = (border >> 8) & 0xFF, b = border & 0xFF;
    if (!border_src)
        return 0;
    if (a < 128)
        return 1;
    return (r * 3 + g * 6 + b) / 10 >= 128 ? 3 : 2;
}

static MTLSamplerAddressMode addr_mode(uint32_t a, int bc)
{
    switch (a) {
    case 1:  return MTLSamplerAddressModeRepeat;
    case 2:  return MTLSamplerAddressModeMirrorRepeat;
    case 4:
        if (bc == 1) return MTLSamplerAddressModeClampToZero;
        if (bc) return MTLSamplerAddressModeClampToBorderColor;
        return MTLSamplerAddressModeClampToEdge;
    default: return MTLSamplerAddressModeClampToEdge;
    }
}

#define MAX_SAMP 128
static struct { uint32_t key; id<MTLSamplerState> ss; } s_samp[MAX_SAMP];
static int s_nsamp;

/* Texture quality (RECOMP_ANISO 1, 4, 8, 16; the launcher sets it): mipmapped
 * textures that are filtered at all get anisotropic filtering and blend
 * between mip levels, so floors and walls stay sharp at a slant. 1 keeps
 * exactly what the title asked for. */
static int aniso_level(void)
{
    static int v = -1;
    if (v < 0) {
        const char *e = getenv("RECOMP_ANISO");
        int n = e ? atoi(e) : 8;
        v = n >= 16 ? 16 : n >= 8 ? 8 : n >= 4 ? 4 : n >= 2 ? 2 : 1;
    }
    return v;
}

static id<MTLSamplerState> get_sampler(uint32_t addr_u, uint32_t addr_v, uint32_t filter, int mips,
                                       uint32_t border_src, uint32_t border)
{
    int bc = (addr_u == 4 || addr_v == 4) ? border_pick(border_src, border) : 0;
    uint32_t mag = (filter >> 24) & 0xF, min = (filter >> 16) & 0xFF;
    int lin_mag = mag != 1, lin_min = !(min == 1 || min == 3 || min == 5);
    int mip = !mips ? 0 : (min == 3 || min == 4) ? 1 : (min == 5 || min == 6) ? 2 : 0;
    int aniso = 1;
    uint32_t key;
    if (aniso_level() > 1 && mips && lin_min && lin_mag) {
        mip = 2;                         /* trilinear */
        aniso = aniso_level();
    }
    key = (addr_u & 7) | (addr_v & 7) << 3 | (uint32_t)lin_mag << 6 | (uint32_t)lin_min << 7
        | (uint32_t)mip << 8 | (uint32_t)aniso << 10 | (uint32_t)bc << 16;
    MTLSamplerDescriptor *d;
    id<MTLSamplerState> ss;
    int i;

    for (i = 0; i < s_nsamp; i++)
        if (s_samp[i].key == key)
            return s_samp[i].ss;
    d = [[MTLSamplerDescriptor alloc] init];
    d.sAddressMode = addr_mode(addr_u, bc);
    d.tAddressMode = addr_mode(addr_v, bc);
    if (bc >= 2)
        d.borderColor = bc == 3 ? MTLSamplerBorderColorOpaqueWhite : MTLSamplerBorderColorOpaqueBlack;
    if (addr_u == 4 || addr_v == 4) {
        static int said;
        if (said++ < 6)
            fprintf(stderr, "[METAL] border sampler: address %u/%u, colour 0x%08X (source %u) -> %s\n",
                    addr_u, addr_v, border, border_src,
                    bc == 3 ? "white" : bc == 2 ? "black" : bc == 1 ? "clear" : "edge");
    }
    d.magFilter = lin_mag ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    d.minFilter = lin_min ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    d.mipFilter = mip == 2 ? MTLSamplerMipFilterLinear
                : mip == 1 ? MTLSamplerMipFilterNearest : MTLSamplerMipFilterNotMipmapped;
    d.maxAnisotropy = (NSUInteger)aniso;
    ss = [s_dev newSamplerStateWithDescriptor:d];
    [d release];
    if (s_nsamp == MAX_SAMP) {
        for (i = 0; i < s_nsamp; i++) [s_samp[i].ss release];
        s_nsamp = 0;
    }
    s_samp[s_nsamp].key = key;
    s_samp[s_nsamp].ss = ss;
    s_nsamp++;
    return ss;
}

/* ---- textures -------------------------------------------------------------------- */

typedef struct {
    uint32_t offset, color, w, h, pitch, palette, pal_n;
    uint32_t used;                      /* 0 empty, 1 live, 2 evicted (keeps probe runs whole) */
    uint64_t hash;
    uint32_t checked_epoch, last_use;   /* last_use: the flip it was last sampled in */
    int mips, failed;
    size_t bytes;                       /* GPU bytes of tex (all levels) */
    id<MTLTexture> tex;
} TexE;
#define TEX_SLOTS 8192                  /* power of two, open addressing */
#define TEX_PROBE 64
static TexE s_tex[TEX_SLOTS];
static uint32_t s_ntex;
static size_t s_tex_bytes;
#define TEX_BUDGET ((size_t)384 << 20)   /* run8 grew to 520 MB and never evicted at 768 */

static uint32_t texel_bytes(uint32_t fmt)
{
    switch (fmt) {
    case 0x00: case 0x01: case 0x0B: case 0x13: case 0x19: case 0x1F:
        return 1;
    case 0x02: case 0x03: case 0x04: case 0x05: case 0x10: case 0x11:
    case 0x1C: case 0x1D:
        return 2;
    default:
        return 4;
    }
}

static size_t tex_level0_bytes(const Nv2aTexture *t)
{
    uint32_t block = d3d8_format_dxt_block_bytes(t->color);
    if (block)
        return (size_t)((t->width + 3) / 4) * ((t->height + 3) / 4) * block;
    if (d3d8_format_is_swizzled(t->color))
        return (size_t)t->width * t->height * texel_bytes(t->color);
    return (size_t)t->pitch * t->height;
}

static uint64_t hash_bytes(const uint8_t *p, size_t n, uint64_t seed)
{
    uint64_t h0 = seed ^ 0x9E3779B97F4A7C15ull, h1 = 0xC2B2AE3D27D4EB4Full, h2 = 0x165667B19E3779F9ull,
             h3 = 0x27D4EB2F165667C5ull;
    const uint64_t m = 0x9FB21C651E98DF25ull;
    size_t i = 0;
    for (; i + 32 <= n; i += 32) {
        uint64_t a, b, c, d;
        memcpy(&a, p + i, 8); memcpy(&b, p + i + 8, 8);
        memcpy(&c, p + i + 16, 8); memcpy(&d, p + i + 24, 8);
        h0 = (h0 ^ a) * m; h1 = (h1 ^ b) * m; h2 = (h2 ^ c) * m; h3 = (h3 ^ d) * m;
    }
    for (; i < n; i++)
        h0 = (h0 ^ p[i]) * m;
    h0 ^= (h1 >> 17) ^ (h2 << 13) ^ (h3 >> 29) ^ n;
    return h0 * m ^ (h0 >> 32);
}

/* Drop one entry; its slot stays marked so later entries of the run are
 * still found. In-flight work holds its own reference to the texture. */
static void tex_evict(TexE *e)
{
    if (e->used != 1)
        return;
    if (e->tex) {
        s_tex_bytes -= e->bytes;
        [e->tex release];
    }
    memset(e, 0, sizeof *e);
    e->used = 2;
    s_ntex--;
    s_st.tex_evicts++;
}

/* At a flip, over budget: drop what the last few frames did not sample. */
static void tex_sweep(void)
{
    uint32_t i, live = 0;
    if (s_tex_bytes <= TEX_BUDGET && s_ntex <= TEX_SLOTS / 2)
        return;
    /* Oldest first: unused for 10 s, then 1 s, then 3 frames, stopping once
     * under budget, so a room left a moment ago is not re-uploaded at once. */
    {
        static const uint32_t age[3] = {600, 60, 2};
        int pass;
        for (pass = 0; pass < 3; pass++) {
            for (i = 0; i < TEX_SLOTS; i++)
                if (s_tex[i].used == 1 && s_flips - s_tex[i].last_use > age[pass])
                    tex_evict(&s_tex[i]);
            if (s_tex_bytes <= TEX_BUDGET * 3 / 4 && s_ntex <= TEX_SLOTS / 2)
                break;
        }
    }
    for (i = 0; i < TEX_SLOTS; i++)
        live += s_tex[i].used == 1;
    if (!live)                          /* nothing live: clear the evicted marks too */
        memset(s_tex, 0, sizeof s_tex);
}

static uint32_t tex_slot_hash(const Nv2aTexture *t)
{
    uint32_t h = t->offset ^ (t->color << 24) ^ (t->width << 12) ^ (t->height * 0x9E37u)
               ^ (t->pitch * 31u) ^ (t->palette * 7u);
    h ^= h >> 16; h *= 0x7FEB352Du;
    h ^= h >> 15; h *= 0x846CA68Bu;
    h ^= h >> 16;
    return h & (TEX_SLOTS - 1);
}

static int pow2(uint32_t v) { return v && !(v & (v - 1)); }

/* Replace e->tex with a new texture (work already recorded, or in flight,
 * keeps sampling the old contents). */
static id<MTLTexture> tex_new(TexE *e, MTLPixelFormat fmt, uint32_t w, uint32_t h, NSUInteger levels, size_t bytes)
{
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                 width:w height:h mipmapped:NO];
    d.mipmapLevelCount = levels ? levels : 1;
    d.usage = MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModeShared;
    if (e->tex) {
        s_tex_bytes -= e->bytes;
        [e->tex release];
        e->tex = nil;
        e->bytes = 0;
    }
    e->tex = [s_dev newTextureWithDescriptor:d];
    if (e->tex) {
        e->bytes = bytes;
        s_tex_bytes += bytes;
    }
    return e->tex;
}

static int s_bc_ok = -1;               /* the GPU samples DXT (BC1-3) itself */

/* DXT1/3/5 as BC1/2/3: no decode on the CPU, a quarter (DXT1: an eighth) of
 * the memory and bandwidth. Every stored mip level is uploaded as is. */
static int tex_upload_bc(TexE *e, const Nv2aTexture *t, uint32_t block)
{
    uint32_t levels = t->levels ? t->levels : 1, l, w = t->width, h = t->height, maxl = 1;
    size_t off = 0, total = 0;
    MTLPixelFormat fmt = t->color == 0x0C ? MTLPixelFormatBC1_RGBA
                       : t->color == 0x0E ? MTLPixelFormatBC2_RGBA : MTLPixelFormatBC3_RGBA;
    if ((w & 3) || (h & 3))
        return -1;                      /* odd sizes: the decoder handles them */
    while ((w >> maxl) || (h >> maxl)) maxl++;
    if (levels > maxl) levels = maxl;
    if (!pow2(w) || !pow2(h)) levels = 1;
    for (l = 0; l < levels; l++) {
        uint32_t lw = w >> l ? w >> l : 1, lh = h >> l ? h >> l : 1;
        total += (size_t)((lw + 3) / 4) * ((lh + 3) / 4) * block;
    }
    /* No address limit here: the title's textures live in the contiguous
     * window at 0x80000000 and above (run11 refused every one of them
     * against a 128 MB limit and drew them white). Only absurd sizes go
     * back to the decoder. */
    if (total > (64u << 20))
        return -1;
    if (!tex_new(e, fmt, w, h, levels, total))
        return 0;
    for (l = 0; l < levels; l++) {
        uint32_t lw = w >> l ? w >> l : 1, lh = h >> l ? h >> l : 1;
        uint32_t row = ((lw + 3) / 4) * block;
        [e->tex replaceRegion:MTLRegionMake2D(0, 0, lw, lh) mipmapLevel:l
                    withBytes:s_mem + t->offset + off bytesPerRow:row];
        off += (size_t)row * ((lh + 3) / 4);
    }
    e->mips = levels > 1;
    return 1;
}

/* 32-bit ARGB without the per-texel decoder: swizzled or linear, X8 with
 * alpha forced to one. ARGB in memory is BGRA8 byte order. */
static int tex_fast_argb(const Nv2aTexture *t, uint32_t *argb)
{
    uint32_t c = t->color, y, n = t->width * t->height, i;
    int x8 = c == 0x07 || c == 0x1E;
    if (c == 0x06 || c == 0x07) {
        if (!pow2(t->width) || !pow2(t->height))
            return 0;
        xbox_unswizzle_rect(argb, s_mem + t->offset, t->width, t->height, 4);
    } else if (c == 0x12 || c == 0x1E) {
        if (t->pitch < t->width * 4)
            return 0;
        for (y = 0; y < t->height; y++)
            memcpy(argb + (size_t)y * t->width, s_mem + t->offset + (size_t)y * t->pitch, (size_t)t->width * 4);
    } else {
        return 0;
    }
    if (x8)
        for (i = 0; i < n; i++)
            argb[i] |= 0xFF000000u;
    return 1;
}

/* Decode and upload. Returns 0 if the format cannot be decoded. */
static int tex_upload(TexE *e, const Nv2aTexture *t)
{
    uint32_t *argb;
    uint32_t block = d3d8_format_dxt_block_bytes(t->color);
    int want_mips = t->levels > 1 && pow2(t->width) && pow2(t->height)
                 && (int)d3d8_format_is_swizzled(t->color) | (block != 0);

    if (s_bc_ok < 0) {
        s_bc_ok = 0;
        if (@available(iOS 16.4, macOS 11.0, *))
            s_bc_ok = s_dev.supportsBCTextureCompression ? 1 : 0;
        fprintf(stderr, "[METAL] compressed textures (DXT) %s\n",
                s_bc_ok ? "sampled by the GPU directly" : "decoded on the CPU (GPU lacks BC)");
    }
    if (block && s_bc_ok) {
        int r = tex_upload_bc(e, t, block);
        if (r >= 0) {
            if (r) s_st.tex_uploads++;
            return r;
        }
    }
    argb = (uint32_t *)malloc((size_t)t->width * t->height * 4);
    if (!argb)
        return 0;
    if (!tex_fast_argb(t, argb) && !nv2a_backend_decode_texture(t, argb)) {
        free(argb);
        return 0;
    }
    if (!tex_new(e, MTLPixelFormatBGRA8Unorm, t->width, t->height,
                 want_mips ? (NSUInteger)floor(log2((double)(t->width > t->height ? t->width : t->height))) + 1 : 1,
                 (size_t)t->width * t->height * 4 * (want_mips ? 4 : 3) / 3)) {
        free(argb);
        return 0;
    }
    e->mips = want_mips;
    [e->tex replaceRegion:MTLRegionMake2D(0, 0, t->width, t->height) mipmapLevel:0
                withBytes:argb bytesPerRow:t->width * 4];
    free(argb);
    if (want_mips)
        mip_queue(e->tex);              /* batched; committed ahead of the draws in submit() */
    s_st.tex_uploads++;
    return 1;
}

static int addr_is_depth(uint32_t va)
{
    int i;
    for (i = 0; i < MAX_DEPTH; i++)
        if (s_depth[i].tex && s_depth[i].va == va)
            return 1;
    return 0;
}

/* The texture for one stage. *mode: 1 sample, 2 white (cannot decode),
 * 0 black. *sx, *sy scale the shader's coordinates to 0..1. */
/* Set by resolve_tex: the last texture it gave is a rendered surface. Those
 * are sampled with bilinear filtering whatever the title asked for: the
 * object shadows are small rendered textures, and point sampling them at the
 * resolution scale drew blocky shadows (run9, Johnson on the station). */
static int s_last_alias;
#define ALIAS_FILTER 0x02020000u        /* MAG linear, MIN linear */
/* Set by resolve_tex: the last texture asked for is a depth buffer (a
 * shadow buffer). Sampling one is not done here yet; run9-run12 bound plain
 * white instead, and under the title's darken-twice blend the floor came out
 * lighter in a square around every object (Johnson, the Elite in Delta
 * Control). Such draws are now skipped: no object shadow, no square.
 * RECOMP_DEPTH_TEX=white brings the old behaviour back. */
static int s_last_depth;
static int depth_tex_white(void)
{
    static int v = -1;
    if (v < 0) {
        const char *e = getenv("RECOMP_DEPTH_TEX");
        v = e && !strcmp(e, "white");
    }
    return v;
}

static id<MTLTexture> resolve_tex(const Nv2aTexture *t, int normalized, Surf *target,
                                  float *sx, float *sy, int *alpha_one, int *mode, int *mips)
{
    Surf *alias;
    TexE *e = NULL;
    uint32_t slot, probe;
    size_t bytes;

    *alpha_one = 0;
    *mips = 0;
    *mode = 2;
    s_last_alias = 0;
    s_last_depth = 0;
    *sx = *sy = 1.0f;
    if (!t->width || !t->height || t->width > 4096 || t->height > 4096)
        return s_white;

    /* Render to texture: sample the surface while it is newer than memory. */
    alias = find_surf(t->offset);
    if (alias && alias->drawn && alias != target && s_flips - alias->used_flip < 120) {
        *mode = 1;
        *sx = (normalized ? (float)t->width : 1.0f) / (float)alias->w;
        *sy = (normalized ? (float)t->height : 1.0f) / (float)alias->h;
        *alpha_one = t->color == 0x07 || t->color == 0x1E || t->color == 0x05 || t->color == 0x11;
        s_st.alias++;
        s_last_alias = 1;
        return alias->tex;
    }
    if (addr_is_depth(t->offset)) {
        s_last_depth = 1;
        return s_white;                   /* shadow maps: lit (or skipped, see s_last_depth) */
    }
    if (!normalized) {
        *sx = 1.0f / (float)t->width;
        *sy = 1.0f / (float)t->height;
    }

    /* Found in its probe run; else the run's first free slot; else the
     * run's least recently sampled entry makes way (run7 dropped the whole
     * cache here, and re-uploaded everything, whenever one run filled). */
    slot = tex_slot_hash(t);
    {
        TexE *free_slot = NULL, *victim = NULL;
        for (probe = 0; probe < TEX_PROBE; probe++) {
            TexE *c = &s_tex[(slot + probe) & (TEX_SLOTS - 1)];
            if (c->used == 0) {
                if (!free_slot) free_slot = c;
                break;
            }
            if (c->used == 2) {
                if (!free_slot) free_slot = c;
                continue;
            }
            if (c->offset == t->offset && c->color == t->color && c->w == t->width && c->h == t->height
                && c->pitch == t->pitch && c->palette == t->palette && c->pal_n == t->palette_entries) {
                e = c;
                break;
            }
            if (!victim || c->last_use < victim->last_use)
                victim = c;
        }
        if (!e) {
            e = free_slot;
            if (!e || (s_tex_bytes > TEX_BUDGET && victim && victim->last_use != s_flips))
                e = victim ? victim : e;
            if (!e)
                return s_white;
            tex_evict(e);
            memset(e, 0, sizeof *e);
        }
    }
    e->last_use = s_flips;
    if (e->used != 1) {
        e->used = 1;
        e->offset = t->offset;
        e->color = t->color;
        e->pitch = t->pitch;
        e->palette = t->palette;
        e->pal_n = t->palette_entries;
        e->checked_epoch = 0;
        e->hash = 0;
        s_ntex++;
    }
    if (e->checked_epoch != s_epoch) {
        uint64_t h;
        bytes = tex_level0_bytes(t);
        if (!bytes || bytes > (64u << 20))
            return s_white;
        h = hash_bytes(s_mem + t->offset, bytes, t->color);
        if (t->color == 0x0B && t->palette)
            h = hash_bytes(s_mem + t->palette, (size_t)nv2a_p8_palette_entries(t->palette_entries) * 4, h);
        e->checked_epoch = s_epoch;
        if (e->failed && h == e->hash)
            return s_white;               /* undecodable and unchanged */
        if (!e->tex || h != e->hash || e->w != t->width || e->h != t->height) {
            if (!tex_upload(e, t)) {
                e->hash = h;
                e->failed = 1;
                /* Keep the size so the next lookup finds this entry: without
                 * it every draw made a new entry for the same texture (run11:
                 * 170,000 evictions per 10 s on the menus). */
                e->w = t->width;
                e->h = t->height;
                if (e->tex) { s_tex_bytes -= e->bytes; e->bytes = 0; [e->tex release]; e->tex = nil; }
                return s_white;
            }
            e->failed = 0;
            e->hash = h;
            e->w = t->width;
            e->h = t->height;
        } else {
            s_st.tex_hits++;
        }
    }
    if (!e->tex)
        return s_white;
    *mode = 1;
    *mips = e->mips;
    return e->tex;
}

/* ---- draw helpers ------------------------------------------------------------------ */

static int ensure_mem(void)
{
    if (!s_mem)
        s_mem = (uint8_t *)xbox_GetMemoryOffset();
    return s_mem != NULL;
}

/* Room for `bytes` in this ring; a full ring is submitted (which ends the
 * encoder: callers begin it after). ~0u if it can never fit. */
static uint32_t vring_alloc(size_t bytes)
{
    uint32_t at;
    if (bytes > VRING_BYTES)
        return ~0u;
    if (s_vring_pos + bytes > VRING_BYTES)
        submit();
    at = s_vring_pos;
    s_vring_pos = (uint32_t)((at + bytes + 255) & ~(size_t)255);
    return at;
}

static uint32_t vring_push(const void *data, size_t bytes)
{
    uint32_t at = vring_alloc(bytes);
    if (at != ~0u)
        memcpy((uint8_t *)s_vring.contents + at, data, bytes);
    return at;
}

static float zeta_scale(void)
{
    return ((nv2a_backend_reg(0x0208) >> 4) & 0xF) == 1 ? 1.0f / 65535.0f : 1.0f / 16777215.0f;
}

static void set_common(Surf *f, const Nv2aSurface *s, const Nv2aRenderState *rs)
{
    MTLViewport vp = { 0.0, 0.0, (double)(f->w * S), (double)(f->h * S), 0.0, 1.0 };
    MTLScissorRect sc;
    uint32_t x0 = s->clip_x, y0 = s->clip_y, x1 = s->clip_x + s->width, y1 = s->clip_y + s->height;
    VU vu;

    if (x1 > f->w) x1 = f->w;
    if (y1 > f->h) y1 = f->h;
    if (x0 > x1) x0 = x1;
    if (y0 > y1) y0 = y1;
    sc.x = x0 * S; sc.y = y0 * S; sc.width = (x1 - x0) * S; sc.height = (y1 - y0) * S;
    [s_enc setViewport:vp];
    [s_enc setScissorRect:sc];
    if (rs) {
        uint32_t c = rs->blend_color;
        float a = ((c >> 24) & 0xFF) / 255.0f;
        [s_enc setBlendColorRed:((c >> 16) & 0xFF) / 255.0f green:((c >> 8) & 0xFF) / 255.0f
                           blue:(c & 0xFF) / 255.0f alpha:a];
        [s_enc setStencilReferenceValue:rs->stencil_ref & 0xFF];
    }
    vu.inv[0] = 1.0f / (float)f->w;
    vu.inv[1] = 1.0f / (float)f->h;
    vu.zscale = zeta_scale();
    vu.pad = 0.0f;
    [s_enc setVertexBytes:&vu length:sizeof vu atIndex:1];
}

/* Surface, depth and encoder for a draw; NULL to skip it. */
static Surf *prepare(const Nv2aSurface *s, const Nv2aRenderState *rs, Depth **depth_out)
{
    Surf *f;
    Depth *d = NULL;
    if (!ensure_mem() || !s || !s->color_va || !s->width || !s->height)
        return NULL;
    f = get_surf(s);
    if (!f)
        return NULL;
    if (rs && rs->zeta_va)
        d = get_depth(rs->zeta_va, f->w, f->h);
    *depth_out = d;
    return f;
}

/* ---- back end entry points ------------------------------------------------------------ */

static void mtl_clear(const Nv2aSurface *s, const Nv2aRenderState *rs, uint32_t flags,
                      uint32_t argb, uint32_t zstencil)
{
    @autoreleasepool {
        Surf *f;
        Depth *d = NULL;
        uint32_t r[4];
        MTLScissorRect sc;
        MTLColorWriteMask mask = MTLColorWriteMaskNone;
        id<MTLRenderPipelineState> ps;
        CU cu;
        uint32_t x0, y0, x1, y1;

        f = prepare(s, rs, &d);
        if (!f)
            return;
        if (!d)
            flags &= ~3u;
        if (flags & 0x10) mask |= MTLColorWriteMaskRed;
        if (flags & 0x20) mask |= MTLColorWriteMaskGreen;
        if (flags & 0x40) mask |= MTLColorWriteMaskBlue;
        if (flags & 0x80) mask |= MTLColorWriteMaskAlpha;
        if (!(flags & 0xF3))
            return;
        if (nv2a_backend_clear_rect(r)) {
            x0 = r[0] * s->aa_sx; y0 = r[1] * s->aa_sy; x1 = r[2] * s->aa_sx; y1 = r[3] * s->aa_sy;
        } else {
            x0 = s->clip_x; y0 = s->clip_y; x1 = s->clip_x + s->width; y1 = s->clip_y + s->height;
        }
        if (x1 > f->w) x1 = f->w;
        if (y1 > f->h) y1 = f->h;
        if (x0 >= x1 || y0 >= y1)
            return;
        cu.z = ((nv2a_backend_reg(0x0208) >> 4) & 0xF) == 1 ? (zstencil & 0xFFFF) / 65535.0f
                                                             : (zstencil >> 8) / 16777215.0f;
        /* Whole surface, no pass open on it yet, every channel it touches
         * fully: clear through the load actions. */
        if (x0 == 0 && y0 == 0 && x1 == f->w && y1 == f->h
            && !(s_enc && s_enc_color == f && s_enc_depth == d)
            && ((flags & 0xF0) == 0 || (flags & 0xF0) == 0xF0)) {
            MTLClearColor col = MTLClearColorMake(((argb >> 16) & 0xFF) / 255.0, ((argb >> 8) & 0xFF) / 255.0,
                                                  (argb & 0xFF) / 255.0, ((argb >> 24) & 0xFF) / 255.0);
            begin_encoder_clear(f, d, (flags & 0xF0) == 0xF0, col, (flags & 1) != 0, cu.z,
                                (flags & 2) != 0, zstencil & 0xFF);
            if (flags & 0xF0)
                f->drawn = 1;
            s_st.clears++;
            return;
        }
        begin_encoder(f, d);
        ps = get_pipe(PIPE_CLEAR, d != NULL, NULL, mask);
        if (!ps)
            return;
        sc.x = x0 * S; sc.y = y0 * S; sc.width = (x1 - x0) * S; sc.height = (y1 - y0) * S;
        [s_enc setViewport:(MTLViewport){ 0.0, 0.0, (double)(f->w * S), (double)(f->h * S), 0.0, 1.0 }];
        [s_enc setScissorRect:sc];
        [s_enc setRenderPipelineState:ps];
        [s_enc setDepthStencilState:get_dss((flags & 1) != 0, 0x207, (flags & 1) != 0,
                                            (flags & 2) != 0, 0x207, 0xFF, 0xFF,
                                            0x1E01, 0x1E01, 0x1E01)];
        [s_enc setStencilReferenceValue:zstencil & 0xFF];
        cu.color[0] = ((argb >> 16) & 0xFF) / 255.0f;
        cu.color[1] = ((argb >> 8) & 0xFF) / 255.0f;
        cu.color[2] = (argb & 0xFF) / 255.0f;
        cu.color[3] = ((argb >> 24) & 0xFF) / 255.0f;
        cu.p0 = cu.p1 = cu.p2 = 0.0f;
        [s_enc setVertexBytes:&cu length:sizeof cu atIndex:0];
        [s_enc setFragmentBytes:&cu length:sizeof cu atIndex:0];
        [s_enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        if (flags & 0xF0)
            f->drawn = 1;
        s_st.clears++;
    }
}

static void alpha_uniform(const Nv2aRenderState *rs, uint32_t *on, uint32_t *func, uint32_t *ref)
{
    *on = rs->alpha_test_enable ? 1u : 0u;
    *func = rs->alpha_func >= 0x200 && rs->alpha_func <= 0x207 ? rs->alpha_func - 0x200 : 7u;
    *ref = rs->alpha_ref & 0xFF;
}

static void mtl_draw(const Nv2aSurface *s, const Nv2aBatch *b)
{
    @autoreleasepool {
        Surf *f;
        Depth *d = NULL;
        id<MTLTexture> tex = s_white;
        id<MTLSamplerState> ss;
        id<MTLRenderPipelineState> ps;
        BU bu;
        uint32_t at;

        if (!b || !b->count || !b->state)
            return;
        f = prepare(s, b->state, &d);
        if (!f)
            return;
        memset(&bu, 0, sizeof bu);
        bu.ts[2] = 0.0f;                  /* untextured */
        ss = get_sampler(3, 3, 0, 0, 0, 0);
        if (b->texture) {
            float sx, sy;
            int alpha_one, mode, mips;
            /* The base interface's coordinates are texels whatever the format. */
            tex = resolve_tex(b->texture, 0, f, &sx, &sy, &alpha_one, &mode, &mips);
            if (s_last_depth && !depth_tex_white()) {
                s_st.depth_tex++;
                return;
            }
            bu.ts[0] = sx;
            bu.ts[1] = sy;
            bu.ts[2] = mode == 1 ? 1.0f : 2.0f;
            bu.ts[3] = alpha_one ? 1.0f : 0.0f;
            ss = get_sampler(b->texture->addr_u, b->texture->addr_v,
                             s_last_alias ? ALIAS_FILTER : b->texture->filter, mips,
                             b->texture->border_src, b->texture->border);
        }
        alpha_uniform(b->state, &bu.alpha_on, &bu.alpha_func, &bu.alpha_ref);
        at = vring_push(b->vertices, (size_t)b->count * sizeof(Nv2aVertex));
        if (at == ~0u)
            return;
        ps = get_pipe(PIPE_BASE, d != NULL, b->state, write_mask(b->state->color_mask));
        if (!ps)
            return;
        begin_encoder(f, d);
        set_common(f, s, b->state);
        [s_enc setRenderPipelineState:ps];
        [s_enc setDepthStencilState:dss_for(b->state, d != NULL)];
        [s_enc setVertexBuffer:s_vring offset:at atIndex:0];
        [s_enc setFragmentBytes:&bu length:sizeof bu atIndex:0];
        [s_enc setFragmentTexture:tex atIndex:0];
        [s_enc setFragmentSamplerState:ss atIndex:0];
        [s_enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:b->count];
        f->drawn = 1;
        s_st.draws++;
    }
}

static void unpack(uint32_t c, float o[4])
{
    o[0] = ((c >> 16) & 0xFF) / 255.0f;
    o[1] = ((c >> 8) & 0xFF) / 255.0f;
    o[2] = (c & 0xFF) / 255.0f;
    o[3] = (c >> 24) / 255.0f;
}

/* What a transformed batch binds for the fragment stage: surfaces, the
 * combiner uniforms and the four stages' textures. 0: nothing to draw. */
typedef struct {
    Surf *f;
    Depth *d;
    RCU u;
    id<MTLTexture> tex[4];
    id<MTLSamplerState> ss[4];
} XPrep;

static int x_prepare(const Nv2aSurface *s, const Nv2aXBatch *b, XPrep *p)
{
    Nv2aCombiner simple;
    const Nv2aCombiner *rc;
    RCU *u = &p->u;
    int st, i;

    p->d = NULL;
    p->f = prepare(s, b->state, &p->d);
    if (!p->f)
        return 0;
    rc = b->rc;
    if (!rc) {
        /* Never programmed: stage 0 times diffuse (or diffuse alone). */
        memset(&simple, 0, sizeof simple);
        simple.control = 1;
        simple.stage_program = b->tex_valid[0] ? 1 : 0;
        simple.color_icw[0] = (b->tex_valid[0] ? 0x08u : 0x20u) << 24 | 0x04u << 16;
        simple.alpha_icw[0] = (b->tex_valid[0] ? 0x18u : 0x30u) << 24 | 0x14u << 16;
        simple.color_ocw[0] = 0x0Cu << 4;
        simple.alpha_ocw[0] = 0x0Cu << 4;
        rc = &simple;
    }
    memset(u, 0, sizeof *u);
    for (i = 0; i < 8; i++) {
        unpack(rc->factor0[i], u->f0[i]);
        unpack(rc->factor1[i], u->f1[i]);
        u->cicw[i] = rc->color_icw[i];
        u->aicw[i] = rc->alpha_icw[i];
        u->cocw[i] = rc->color_ocw[i];
        u->aocw[i] = rc->alpha_ocw[i];
    }
    unpack(rc->final_c0, u->fc0);
    unpack(rc->final_c1, u->fc1);
    u->final0 = rc->final0;
    u->final1 = rc->final1;
    u->has_final = (rc->final0 || rc->final1) ? 1u : 0u;
    u->control = rc->control;
    u->stage_program = rc->stage_program;
    u->clip_plane_mode = b->clip_plane_mode;
    memcpy(u->fogc, b->fogc, sizeof u->fogc);
    alpha_uniform(b->state, &u->alpha_on, &u->alpha_func, &u->alpha_ref);
    for (st = 0; st < 4; st++) {
        uint32_t mode_prog = (rc->stage_program >> (st * 5)) & 0x1F;
        p->tex[st] = s_white;
        p->ss[st] = get_sampler(3, 3, 0, 0, 0, 0);
        if (mode_prog < 1 || mode_prog > 3)
            continue;
        if (!b->tex_valid[st]) {
            p->tex[st] = s_black;
            u->ts[st][2] = 0.0f;          /* disabled stage reads 0 */
            continue;
        }
        {
            float sx, sy;
            int alpha_one, mode, mips;
            p->tex[st] = resolve_tex(&b->tex[st], b->tex_normalized[st], p->f, &sx, &sy, &alpha_one,
                                     &mode, &mips);
            if (s_last_depth) {
                static uint32_t logged;
                if (logged < 4) {
                    const Nv2aRenderState *rs = b->state;
                    logged++;
                    fprintf(stderr, "[METAL] depth buffer sampled as a texture (stage %d, %ux%u fmt 0x%02X,"
                                    " addr %u/%u, blend %s 0x%04X/0x%04X, surface %ux%u)%s\n",
                            st, b->tex[st].width, b->tex[st].height, b->tex[st].color, b->tex[st].addr_u,
                            b->tex[st].addr_v, rs && rs->blend_enable ? "on" : "off",
                            rs ? rs->blend_src : 0, rs ? rs->blend_dst : 0, p->f->w, p->f->h,
                            depth_tex_white() ? ": drawn with white" : ": draw skipped");
                }
                if (!depth_tex_white()) {
                    s_st.depth_tex++;
                    return 0;
                }
            }
            u->ts[st][0] = sx;
            u->ts[st][1] = sy;
            u->ts[st][2] = mode == 1 ? 1.0f : 2.0f;
            u->ts[st][3] = alpha_one ? 1.0f : 0.0f;
            p->ss[st] = get_sampler(b->tex[st].addr_u, b->tex[st].addr_v,
                                    s_last_alias ? ALIAS_FILTER : b->tex[st].filter, mips,
                                    b->tex[st].border_src, b->tex[st].border);
        }
    }
    return 1;
}

static void x_bind_fragment(const XPrep *p)
{
    int st;
    [s_enc setFragmentBytes:&p->u length:sizeof p->u atIndex:0];
    for (st = 0; st < 4; st++) {
        [s_enc setFragmentTexture:p->tex[st] atIndex:st];
        [s_enc setFragmentSamplerState:p->ss[st] atIndex:st];
    }
}

static void mtl_xdraw(const Nv2aSurface *s, const Nv2aXBatch *b)
{
    @autoreleasepool {
        XPrep p;
        id<MTLRenderPipelineState> ps;
        uint32_t at;

        if (!b || !b->count || !b->state)
            return;
        if (!x_prepare(s, b, &p))
            return;
        at = vring_push(b->vertices, (size_t)b->count * sizeof(Nv2aXVertex));
        if (at == ~0u)
            return;
        ps = get_pipe(PIPE_X, p.d != NULL, b->state, write_mask(b->state->color_mask));
        if (!ps)
            return;
        begin_encoder(p.f, p.d);
        set_common(p.f, s, b->state);
        [s_enc setRenderPipelineState:ps];
        [s_enc setDepthStencilState:dss_for(b->state, p.d != NULL)];
        [s_enc setVertexBuffer:s_vring offset:at atIndex:0];
        x_bind_fragment(&p);
        [s_enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:b->count];
        p.f->drawn = 1;
        s_st.xdraws++;
    }
}

/* ---- vertex programs on the GPU (draw_vsh) ----------------------------------------------
 *
 * vsh_msl writes, for one NV2A program, the MSL vertex shader that does what
 * the interpreter (nv2a_vsh_interp.c) does per vertex, rule for rule as
 * halo2-native-tu15/src/gpu/vsh_hlsl.c (itself from Blood Wake's
 * bw_vsh_hlsl.c, MIT): sources read before any write; mux 1 a temp (12 is
 * oPos), 2 an input, 0 or 3 a constant (+a0.x if relative; outside c[0..191]
 * reads c[0]); MAC ops 1-13 and ILU ops 1-7 as run_mac / run_ilu; writes in
 * the interpreter's order; outputs default as there; then the executor's
 * steps after the program (w = +0 becomes 1, the anti-aliasing scale, the
 * w and near-plane clips, the fog unit).
 *
 * Inputs: every input is read from one buffer of 32-bit words (the vertex
 * ring) at word L.in[k].x + vertex * L.in[k].y, converted as fetch_attr
 * converts that format (the conversion is part of the shader; the
 * addresses are per draw). Gathered inputs and constant ones are 4 floats.
 *
 * Built with fast math off and position invariant, so different programs
 * that compute the same position agree exactly (Halo 2 redraws geometry
 * under depth EQUAL with other programs: lights, decals). */

#define VF nv2a_vsh_field
#define VSH_MAX_INSTR 136
#define VSH_SLOTS 4096                  /* power of two */
#define VSH_SRC_CAP (192u << 10)

typedef struct { char *p; size_t n, cap; int overflow; } MBuf;

static void mput(MBuf *b, const char *fmt, ...)
{
    va_list ap;
    int w;
    if (b->overflow)
        return;
    va_start(ap, fmt);
    w = vsnprintf(b->p + b->n, b->cap - b->n, fmt, ap);
    va_end(ap);
    if (w < 0 || (size_t)w >= b->cap - b->n) {
        b->overflow = 1;
        return;
    }
    b->n += (size_t)w;
}

static const char *vmask(uint32_t m, char out[6])
{
    int k = 0;
    out[k++] = '.';
    if (m & 8) out[k++] = 'x';
    if (m & 4) out[k++] = 'y';
    if (m & 2) out[k++] = 'z';
    if (m & 1) out[k++] = 'w';
    out[k] = 0;
    return out;
}

static const char *vtemp(uint32_t t, char out[8])
{
    if (t == 12)
        return "OP";
    snprintf(out, 8, "R%u", t);
    return out;
}

static void vsrc(MBuf *b, const char *var, const uint32_t *ins, int which, uint32_t input_mask)
{
    static const char sw[] = "xyzw";
    uint32_t neg, swz, mux, reg;
    char base[48];

    if (which == 0) {
        neg = VF(ins, 1, 8, 1); swz = VF(ins, 1, 0, 8);
        mux = VF(ins, 2, 26, 2); reg = VF(ins, 2, 28, 4);
    } else if (which == 1) {
        neg = VF(ins, 2, 25, 1); swz = VF(ins, 2, 17, 8);
        mux = VF(ins, 2, 11, 2); reg = VF(ins, 2, 13, 4);
    } else {
        neg = VF(ins, 2, 10, 1); swz = VF(ins, 2, 2, 8);
        mux = VF(ins, 3, 28, 2);
        reg = (VF(ins, 2, 0, 2) << 2) | VF(ins, 3, 30, 2);
    }
    if (mux == 1) {
        if (reg == 12)
            snprintf(base, sizeof base, "OP");
        else
            snprintf(base, sizeof base, "R%u", reg < 12 ? reg : 0u);
    } else if (mux == 2) {
        uint32_t in = VF(ins, 1, 9, 4);
        snprintf(base, sizeof base, "I%u", (unsigned)__builtin_popcount(input_mask & ((1u << in) - 1u)));
    } else {
        uint32_t ci = VF(ins, 1, 13, 8);
        if (VF(ins, 3, 1, 1))
            snprintf(base, sizeof base, "U.k[kix(%u + a0)]", ci);
        else
            snprintf(base, sizeof base, "U.k[%u]", ci < 192 ? ci : 0u);
    }
    mput(b, "    float4 %s = %s%s", var, neg ? "-" : "", base);
    if (swz != 0x1B)
        mput(b, ".%c%c%c%c", sw[(swz >> 6) & 3], sw[(swz >> 4) & 3], sw[(swz >> 2) & 3], sw[swz & 3]);
    mput(b, ";\n");
}

static const char s_vsh_head[] =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct VK { float4 k[192]; float4 vsinfo; float4 foginfo; float4 vu; float4 pad; };\n"
    "struct VL { uint4 in[16]; };\n"
    "struct XVOut { float4 pos [[position, invariant]];\n"
    "  float4 d0 [[center_no_perspective]]; float4 d1 [[center_no_perspective]];\n"
    "  float fog [[center_no_perspective]];\n"
    "  float4 tc0; float4 tc1; float4 tc2; float4 tc3;\n"
    "  float clip [[clip_distance]] [2]; };\n"
    "static uint kix(int i) { return (i < 0 || i >= 192) ? 0u : uint(i); }\n"
    "static float4 vmin(float4 a, float4 b) { return float4(a.x < b.x ? a.x : b.x,\n"
    "  a.y < b.y ? a.y : b.y, a.z < b.z ? a.z : b.z, a.w < b.w ? a.w : b.w); }\n"
    "static float4 vmax(float4 a, float4 b) { return float4(a.x >= b.x ? a.x : b.x,\n"
    "  a.y >= b.y ? a.y : b.y, a.z >= b.z ? a.z : b.z, a.w >= b.w ? a.w : b.w); }\n"
    "static float4 vslt(float4 a, float4 b) { return float4(a.x < b.x ? 1.0 : 0.0,\n"
    "  a.y < b.y ? 1.0 : 0.0, a.z < b.z ? 1.0 : 0.0, a.w < b.w ? 1.0 : 0.0); }\n"
    "static float4 vsge(float4 a, float4 b) { return float4(a.x >= b.x ? 1.0 : 0.0,\n"
    "  a.y >= b.y ? 1.0 : 0.0, a.z >= b.z ? 1.0 : 0.0, a.w >= b.w ? 1.0 : 0.0); }\n"
    "#define VINF as_type<float>(0x7f800000u)\n"
    "static float4 ircp(float x) { return float4(x == 0.0 ? VINF : 1.0 / x); }\n"
    "static float4 ircc(float x) { float f = 1.0 / x;\n"
    "  if (abs(f) < 5.42101e-20) f = f < 0.0 ? -5.42101e-20 : 5.42101e-20;\n"
    "  if (abs(f) > 1.884467e19) f = f < 0.0 ? -1.884467e19 : 1.884467e19;\n"
    "  return float4(f); }\n"
    "static float4 irsq(float x) { return float4(1.0 / sqrt(abs(x))); }\n"
    "static float4 iexp(float x) { float fl = floor(x);\n"
    "  return float4(exp2(fl), x - fl, exp2(x), 1.0); }\n"
    "static float4 ilog(float x) { float ax = abs(x);\n"
    "  if (ax == 0.0) return float4(-VINF, 1.0, -VINF, 1.0);\n"
    "  float e = floor(log2(ax)); return float4(e, ax / exp2(e), log2(ax), 1.0); }\n"
    "static float4 ilit(float4 c) { float nl = c.x > 0.0 ? c.x : 0.0, nh = c.y > 0.0 ? c.y : 0.0;\n"
    "  float p = c.w < -127.9961 ? -127.9961 : (c.w > 127.9961 ? 127.9961 : c.w);\n"
    "  float s = nh == 0.0 ? (p == 0.0 ? 1.0 : (p > 0.0 ? 0.0 : VINF)) : pow(nh, p);\n"
    "  return float4(1.0, nl, c.x > 0.0 ? s : 0.0, 1.0); }\n"
    "static float fogf(float d, constant VK &U) {\n"
    "  if (U.foginfo.x < 0.5) return 1.0;\n"
    "  int m = int(U.foginfo.y); float px = U.foginfo.z, py = U.foginfo.w, f;\n"
    "  if (m == 0x800 || m == 0x802) f = px + exp2(d * py * 16.0) - 1.5;\n"
    "  else if (m == 0x801 || m == 0x803) f = px + exp2(-d * d * py * py * 32.0) - 1.5;\n"
    "  else f = px + d * py - 1.0;\n"
    "  if (m == 0x802 || m == 0x803 || m == 0x804) f = abs(f);\n"
    "  if (f != f) f = 1.0;\n"
    "  return clamp(f, 0.0, 1.0); }\n"
    "vertex XVOut vs_main(uint vid [[vertex_id]], const device uint *W [[buffer(0)]],\n"
    "                     constant VK &U [[buffer(1)]], constant VL &L [[buffer(2)]]) {\n"
    "  const device float *WF = (const device float *)W;\n"
    "  float4 R0 = float4(0.0), R1 = float4(0.0), R2 = float4(0.0), R3 = float4(0.0);\n"
    "  float4 R4 = float4(0.0), R5 = float4(0.0), R6 = float4(0.0), R7 = float4(0.0);\n"
    "  float4 R8 = float4(0.0), R9 = float4(0.0), R10 = float4(0.0), R11 = float4(0.0);\n"
    "  float4 OP = float4(0.0), O5 = float4(0.0);\n"
    "  float4 O3 = float4(0, 0, 0, 1), O4 = float4(0, 0, 0, 1);\n"
    "  float4 O9 = float4(0, 0, 0, 1), O10 = float4(0, 0, 0, 1);\n"
    "  float4 O11 = float4(0, 0, 0, 1), O12 = float4(0, 0, 0, 1);\n"
    "  int a0 = 0;\n";

/* One input, fetched as fetch_attr reads its format (components past the
 * size read 0, 0, 0, 1). */
static void vinput(MBuf *b, uint32_t k, uint8_t conv)
{
    uint32_t type = conv >> 4, sz = conv & 15u, j;
    static const char *def[4] = { "0.0", "0.0", "0.0", "1.0" };

    mput(b, "  float4 I%u;\n  { uint b = L.in[%u].x + vid * L.in[%u].y;\n", k, k, k);
    switch (type) {
    case NV2A_XVS_COLOR:
        mput(b, "    uint w = W[b];\n"
                "    I%u = float4(float((w >> 16) & 255u), float((w >> 8) & 255u), float(w & 255u),"
                " float(w >> 24)) / 255.0; }\n", k);
        return;
    case NV2A_XVS_CMP:
        mput(b, "    uint w = W[b];\n"
                "    I%u = float4(float(as_type<int>(w << 21) >> 21) / 1023.0,"
                " float(as_type<int>(w << 10) >> 21) / 1023.0, float(as_type<int>(w) >> 22) / 511.0, 1.0); }\n",
             k);
        return;
    case NV2A_XVS_UBYTE:
        mput(b, "    uint w = W[b];\n    I%u = float4(", k);
        for (j = 0; j < 4; j++)
            if (j < sz) mput(b, "float((w >> %uu) & 255u) / 255.0%s", 8 * j, j < 3 ? ", " : "");
            else mput(b, "%s%s", def[j], j < 3 ? ", " : "");
        mput(b, "); }\n");
        return;
    case NV2A_XVS_SHORT:
    case NV2A_XVS_SHORT_NORM:
        mput(b, "    I%u = float4(", k);
        for (j = 0; j < 4; j++)
            if (j < sz) mput(b, "float(as_type<short2>(W[b + %uu])[%u])%s%s", j / 2, j & 1,
                             type == NV2A_XVS_SHORT_NORM ? " / 32767.0" : "", j < 3 ? ", " : "");
            else mput(b, "%s%s", def[j], j < 3 ? ", " : "");
        mput(b, "); }\n");
        return;
    default:                            /* floats */
        mput(b, "    I%u = float4(", k);
        for (j = 0; j < 4; j++)
            if (j < sz) mput(b, "WF[b + %uu]%s", j, j < 3 ? ", " : "");
            else mput(b, "%s%s", def[j], j < 3 ? ", " : "");
        mput(b, "); }\n");
        return;
    }
}

static size_t vsh_msl(const uint32_t (*prog)[4], uint32_t n, uint32_t input_mask, const uint8_t *conv,
                      char *out, size_t cap)
{
    MBuf b = { out, 0, cap, 0 };
    uint32_t s, nin = (uint32_t)__builtin_popcount(input_mask);
    char m1[6], tn[8];

    mput(&b, "%s", s_vsh_head);
    for (s = 0; s < nin; s++)
        vinput(&b, s, conv[s]);
    for (s = 0; s < n; s++) {
        const uint32_t *ins = prog[s];
        uint32_t mac = VF(ins, 1, 21, 4), ilu = VF(ins, 1, 25, 3);
        uint32_t mac_mask = VF(ins, 3, 24, 4), ilu_mask = VF(ins, 3, 16, 4);
        uint32_t tdst = VF(ins, 3, 20, 4);
        uint32_t omask = VF(ins, 3, 12, 4), oaddr = VF(ins, 3, 3, 8);
        int ua = mac != 0;
        int ub = mac == 2 || (mac >= 4 && mac <= 12);
        int uc = mac == 3 || mac == 4 || ilu != 0;
        const char *msrc = mac ? "m" : "float4(0.0)";
        const char *isrc = ilu ? "u" : "float4(0.0)";

        mput(&b, "  { /* %u */\n", s);
        if (ua) vsrc(&b, "a", ins, 0, input_mask);
        if (ub) vsrc(&b, "b", ins, 1, input_mask);
        if (uc) vsrc(&b, "c", ins, 2, input_mask);
        switch (mac) {
        case 0:  break;
        case 2:  mput(&b, "    float4 m = a * b;\n"); break;
        case 3:  mput(&b, "    float4 m = a + c;\n"); break;
        case 4:  mput(&b, "    float4 m = a * b + c;\n"); break;
        case 5:  mput(&b, "    float4 m = float4(a.x * b.x + a.y * b.y + a.z * b.z);\n"); break;
        case 6:  mput(&b, "    float4 m = float4(a.x * b.x + a.y * b.y + a.z * b.z + b.w);\n"); break;
        case 7:  mput(&b, "    float4 m = float4(a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w);\n"); break;
        case 8:  mput(&b, "    float4 m = float4(1.0, a.y * b.y, a.z, b.w);\n"); break;
        case 9:  mput(&b, "    float4 m = vmin(a, b);\n"); break;
        case 10: mput(&b, "    float4 m = vmax(a, b);\n"); break;
        case 11: mput(&b, "    float4 m = vslt(a, b);\n"); break;
        case 12: mput(&b, "    float4 m = vsge(a, b);\n"); break;
        default: mput(&b, "    float4 m = a;\n"); break;        /* mov, arl, 14, 15 */
        }
        switch (ilu) {
        case 0: break;
        case 1: mput(&b, "    float4 u = c;\n"); break;
        case 2: mput(&b, "    float4 u = ircp(c.x);\n"); break;
        case 3: mput(&b, "    float4 u = ircc(c.x);\n"); break;
        case 4: mput(&b, "    float4 u = irsq(c.x);\n"); break;
        case 5: mput(&b, "    float4 u = iexp(c.x);\n"); break;
        case 6: mput(&b, "    float4 u = ilog(c.x);\n"); break;
        default: mput(&b, "    float4 u = ilit(c);\n"); break;
        }
        if (mac == 13)                                  /* arl */
            mput(&b, "    a0 = int(floor(a.x + 0.001));\n");
        if (mac && mac != 13 && mac_mask && tdst <= 12) {
            vmask(mac_mask, m1);
            mput(&b, "    %s%s = m%s;\n", vtemp(tdst, tn), m1, m1);
        }
        if (ilu && ilu_mask) {
            uint32_t it = mac ? 1u : tdst;          /* paired: always R1 */
            if (it <= 12) {
                vmask(ilu_mask, m1);
                mput(&b, "    %s%s = u%s;\n", vtemp(it, tn), m1, m1);
            }
        }
        if (omask && VF(ins, 3, 11, 1)) {
            const char *src = VF(ins, 3, 2, 1) ? isrc : msrc;
            vmask(omask, m1);
            if (oaddr == 0)
                mput(&b, "    OP%s = (%s)%s;\n", m1, src, m1);
            else if (oaddr == 3 || oaddr == 4 || oaddr == 5 || (oaddr >= 9 && oaddr <= 12))
                mput(&b, "    O%u%s = (%s)%s;\n", oaddr, m1, src, m1);
        }
        mput(&b, "  }\n");
        if (VF(ins, 3, 0, 1))
            break;
    }
    mput(&b,
        "  XVOut o;\n"
        "  float4 P = OP;\n"
        "  if (as_type<uint>(P.w) == 0u) P.w = 1.0;\n"     /* +0 only; -0 stays behind */
        "  P.x *= U.vsinfo.x; P.y *= U.vsinfo.y;\n"
        "  float w = P.w;\n"
        "  float x = P.x * U.vu.x * 2.0 - 1.0;\n"
        "  float y = 1.0 - P.y * U.vu.y * 2.0;\n"
        "  float z = P.z * U.vu.z;\n"
        "  o.pos = float4(x * w, y * w, z * w, w);\n"
        "  o.clip[0] = w - 1e-3;\n"
        "  o.clip[1] = U.vsinfo.z > 0.5 ? (P.z - U.vsinfo.w) * w : 1.0;\n"
        /* A non-finite vertex: clip it away (the CPU clipper drops its triangle). */
        "  if (!all(isfinite(o.pos))) { o.pos = float4(0.0, 0.0, 0.0, 1.0); o.clip[0] = -1.0; o.clip[1] = -1.0; }\n"
        "  o.d0 = saturate(O3); o.d1 = saturate(O4);\n"
        "  o.fog = fogf(O5.x, U);\n"
        "  o.tc0 = O9; o.tc1 = O10; o.tc2 = O11; o.tc3 = O12;\n"
        "  return o;\n"
        "}\n");
    return b.overflow ? 0 : b.n;
}

typedef struct {
    uint64_t hash;
    uint32_t used, n, mask, id;
    uint8_t conv[16];
    uint32_t words[VSH_MAX_INSTR][4];
    volatile int state;                 /* 1 compiling, 2 ready, -1 failed */
    id<MTLFunction> fn;                 /* retained, set by the compiler's thread */
} Vsh;
static Vsh *s_vsh;
static uint32_t s_nvsh;
static volatile int s_vsh_ready, s_vsh_failed;
static MTLCompileOptions *s_vsh_opt;

/* VK and VL as the MSL above. */
typedef struct { float k[192][4]; float vsinfo[4], foginfo[4], vu[4], pad[4]; } VK;
typedef struct { uint32_t in[16][4]; } VL;

static void vsh_compile(Vsh *v)
{
    char *src = (char *)malloc(VSH_SRC_CAP);
    size_t len;
    NSString *ns;

    if (!src) { v->state = -1; return; }
    len = vsh_msl((const uint32_t (*)[4])v->words, v->n, v->mask, v->conv, src, VSH_SRC_CAP);
    if (!len) {
        free(src);
        v->state = -1;
        return;
    }
    ns = [[NSString alloc] initWithBytes:src length:len encoding:NSUTF8StringEncoding];
    free(src);
    v->state = 1;
    [s_dev newLibraryWithSource:ns options:s_vsh_opt
              completionHandler:^(id<MTLLibrary> lib, NSError *err) {
        id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"vs_main"] : nil;
        if (fn) {
            v->fn = fn;
            __atomic_store_n(&v->state, 2, __ATOMIC_RELEASE);
            __atomic_add_fetch(&s_vsh_ready, 1, __ATOMIC_RELAXED);
            return;
        }
        if (__atomic_add_fetch(&s_vsh_failed, 1, __ATOMIC_RELAXED) <= 3)
            fprintf(stderr, "[METAL] vertex program %u did not compile (stays on the CPU): %s\n",
                    v->id, err ? err.localizedDescription.UTF8String : "no vs_main");
        __atomic_store_n(&v->state, -1, __ATOMIC_RELEASE);
    }];
    [ns release];
}

/* The shader for this program and input layout; started compiling when new. */
static Vsh *vsh_get(const Nv2aXVsBatch *b, const uint8_t conv[16], uint32_t nin)
{
    uint64_t h;
    uint32_t slot, i;
    Vsh *v;

    if (!s_vsh && !(s_vsh = (Vsh *)calloc(VSH_SLOTS, sizeof *s_vsh)))
        return NULL;
    h = hash_bytes((const uint8_t *)b->program, (size_t)b->ninstr * 16, b->input_mask);
    h = hash_bytes(conv, nin, h);
    slot = (uint32_t)(h >> 20) & (VSH_SLOTS - 1);
    for (i = 0; i < VSH_SLOTS; i++, slot = (slot + 1) & (VSH_SLOTS - 1)) {
        v = &s_vsh[slot];
        if (!v->used)
            break;
        if (v->hash == h && v->n == b->ninstr && v->mask == b->input_mask
            && !memcmp(v->conv, conv, nin) && !memcmp(v->words, b->program, (size_t)b->ninstr * 16))
            return v;
    }
    if (s_nvsh >= VSH_SLOTS * 3 / 4)
        return NULL;                    /* full: the rest stay on the CPU */
    v = &s_vsh[slot];
    memset(v, 0, sizeof *v);
    v->used = 1;
    v->hash = h;
    v->n = b->ninstr;
    v->mask = b->input_mask;
    v->id = ++s_nvsh;
    memcpy(v->conv, conv, nin);
    memcpy(v->words, b->program, (size_t)b->ninstr * 16);
    vsh_compile(v);
    return v;
}

static int mtl_vsh_raw_ok(void) { return 1; }

static int mtl_draw_vsh(const Nv2aSurface *s, const Nv2aXVsBatch *b)
{
    @autoreleasepool {
        const Nv2aRenderState *rs;
        uint8_t conv[16];
        uint32_t nin, k, at, spos[NV2A_XVS_MAX_STREAMS], total = 0, ioff;
        int raw, cull = 0;
        Vsh *v;
        XPrep p;
        VK vk;
        VL vl;
        id<MTLRenderPipelineState> ps;

        if (!b || !b->nindices || !b->xb.state || !b->program || !b->ninstr || b->ninstr > VSH_MAX_INSTR
            || !ensure_mem())
            return 0;
        rs = b->xb.state;
        nin = (uint32_t)__builtin_popcount(b->input_mask);
        if (!nin || nin > 16)
            return 0;
        raw = b->nstreams > 0 && !b->inputs;
        if (!raw && !b->inputs)
            return 0;
        memset(conv, 0, sizeof conv);
        for (k = 0; k < nin; k++) {
            uint8_t c = raw ? b->in[k].conv : 0;
            uint32_t type = c >> 4;
            if (!raw || type == NV2A_XVS_GATHERED || type == NV2A_XVS_CONST)
                c = (uint8_t)(NV2A_XVS_FLOAT << 4 | 4);
            else if (type > NV2A_XVS_SHORT_NORM || !(c & 15))
                return 0;
            if (raw && (b->in[k].stream >= b->nstreams || (b->in[k].offset & 3u)
                        || (b->streams[b->in[k].stream].stride & 3u)))
                return 0;
            conv[k] = c;
        }
        v = vsh_get(b, conv, nin);
        if (!v || __atomic_load_n(&v->state, __ATOMIC_ACQUIRE) != 2) {
            s_st.vcpu++;
            return 0;                   /* compiling (or failed): this batch on the CPU */
        }
        if (b->xb.cull && rs->cull_enable) {
            if (rs->cull_face == 0x408u)
                return 1;               /* both faces culled: nothing to draw */
            cull = 1;
        }
        if (!x_prepare(s, &b->xb, &p))
            return 1;                   /* no surface: the CPU path draws nothing either */

        /* Streams (or the gathered floats) and the indices, in one piece of the ring. */
        if (raw) {
            for (k = 0; k < b->nstreams; k++) {
                total = (total + 15u) & ~15u;
                spos[k] = total;
                total += b->streams[k].bytes ? b->streams[k].bytes : 16u;
            }
        } else {
            total = b->nverts * nin * 16u;
        }
        total = (total + 15u) & ~15u;
        ioff = total;
        total += b->nindices * 4u;
        at = vring_alloc(total);
        if (at == ~0u)
            return 0;
        {
            uint8_t *base = (uint8_t *)s_vring.contents + at;
            if (raw) {
                for (k = 0; k < b->nstreams; k++)
                    if (b->streams[k].data && b->streams[k].bytes)
                        memcpy(base + spos[k], b->streams[k].data, b->streams[k].bytes);
            } else {
                memcpy(base, b->inputs, (size_t)b->nverts * nin * 16u);
            }
            memcpy(base + ioff, b->indices, (size_t)b->nindices * 4u);
        }
        memset(&vl, 0, sizeof vl);
        for (k = 0; k < nin; k++) {
            if (raw) {
                const Nv2aXVsStream *st = &b->streams[b->in[k].stream];
                vl.in[k][0] = (at + spos[b->in[k].stream] + b->in[k].offset) / 4u;
                vl.in[k][1] = st->stride / 4u;
            } else {
                vl.in[k][0] = at / 4u + k * 4u;
                vl.in[k][1] = nin * 4u;
            }
        }
        memcpy(vk.k, b->consts, sizeof vk.k);
        vk.vsinfo[0] = b->aa[0];
        vk.vsinfo[1] = b->aa[1];
        vk.vsinfo[2] = b->xb.near_clip ? 1.0f : 0.0f;
        vk.vsinfo[3] = b->xb.near_z;
        vk.foginfo[0] = b->fog_enable ? 1.0f : 0.0f;
        vk.foginfo[1] = (float)b->fog_mode;
        vk.foginfo[2] = b->fog_param[0];
        vk.foginfo[3] = b->fog_param[1];
        vk.vu[0] = 1.0f / (float)p.f->w;
        vk.vu[1] = 1.0f / (float)p.f->h;
        vk.vu[2] = zeta_scale();
        vk.vu[3] = 0.0f;
        memset(vk.pad, 0, sizeof vk.pad);

        ps = get_pipe_v(PIPE_VSH, v->fn, v->id, p.d != NULL, rs, write_mask(rs->color_mask));
        if (!ps)
            return 0;
        begin_encoder(p.f, p.d);
        set_common(p.f, s, rs);
        [s_enc setRenderPipelineState:ps];
        [s_enc setDepthStencilState:dss_for(rs, p.d != NULL)];
        if (cull) {
            /* As the D3D11 back end: GL_FRONT (0x404) culls front faces, else
             * back; GL_CCW (0x901) makes counter-clockwise the front. */
            [s_enc setFrontFacingWinding:rs->front_face == 0x901u ? MTLWindingCounterClockwise
                                                                  : MTLWindingClockwise];
            [s_enc setCullMode:rs->cull_face == 0x404u ? MTLCullModeFront : MTLCullModeBack];
        }
        [s_enc setVertexBuffer:s_vring offset:0 atIndex:0];
        [s_enc setVertexBytes:&vk length:sizeof vk atIndex:1];
        [s_enc setVertexBytes:&vl length:sizeof vl atIndex:2];
        x_bind_fragment(&p);
        [s_enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:b->nindices
                           indexType:MTLIndexTypeUInt32 indexBuffer:s_vring indexBufferOffset:at + ioff];
        if (cull)
            [s_enc setCullMode:MTLCullModeNone];
        p.f->drawn = 1;
        s_st.vdraws++;
        return 1;
    }
}

/* ---- readback and flip ------------------------------------------------------------------
 *
 * One frame late: at a flip the finished surface is copied (on the GPU, in
 * that flip's command buffer) into a staging buffer, and the copy made at
 * the flip before is taken out -- into guest memory, and to the presenter.
 * At a resolution scale the presenter gets the full-size frame and guest
 * memory a box-filtered copy at the title's size. Two staging sets take
 * turns, so the presenter reads one while the GPU fills the other. */

/* ---- the frame on the GPU, straight to the window --------------------------------------
 *
 * With xbox_FramebufferWindowSetGpuPresent the finished surface is copied on
 * the GPU into one of these and drawn by the window into its own present:
 * run9 copied every 1920x1440 frame out to the CPU (11 MB), into the
 * presenter's slot and back up into an SDL texture. Slot states: free,
 * written (in a command buffer), ready, shown, retiring (the window's last
 * present may still read it; freed at the next take). */
#define NPRES 5
enum { PS_FREE, PS_WRITE, PS_READY, PS_SHOWN, PS_RETIRE };
static pthread_mutex_t s_pres_lock = PTHREAD_MUTEX_INITIALIZER;
static id<MTLTexture> s_pres_tex[NPRES];
static int s_pres_state[NPRES];
static uint32_t s_pres_w[NPRES], s_pres_h[NPRES];
static int s_gpu_present_on;
static id<MTLRenderPipelineState> s_pres_ps;
static MTLPixelFormat s_pres_fmt;
static id<MTLSamplerState> s_pres_ss;

static int pres_claim(uint32_t w, uint32_t h)
{
    int k, got = -1;
    pthread_mutex_lock(&s_pres_lock);
    for (k = 0; k < NPRES; k++)
        if (s_pres_state[k] == PS_FREE) { got = k; s_pres_state[k] = PS_WRITE; break; }
    pthread_mutex_unlock(&s_pres_lock);
    if (got < 0)
        return -1;
    if (!s_pres_tex[got] || s_pres_w[got] != w || s_pres_h[got] != h) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        d.storageMode = MTLStorageModePrivate;
        if (s_pres_tex[got]) [s_pres_tex[got] release];
        s_pres_tex[got] = [s_dev newTextureWithDescriptor:d];
        s_pres_w[got] = w;
        s_pres_h[got] = h;
        if (!s_pres_tex[got]) {
            pthread_mutex_lock(&s_pres_lock);
            s_pres_state[got] = PS_FREE;
            pthread_mutex_unlock(&s_pres_lock);
            return -1;
        }
    }
    return got;
}

/* Its command buffer has completed: the newest ready frame wins. */
static void pres_ready(int k)
{
    int i;
    pthread_mutex_lock(&s_pres_lock);
    for (i = 0; i < NPRES; i++)
        if (s_pres_state[i] == PS_READY) s_pres_state[i] = PS_FREE;
    s_pres_state[k] = PS_READY;
    pthread_mutex_unlock(&s_pres_lock);
}

/* ---- MetalFX upscaling and the external display ----------------------------------
 *
 * RECOMP_METALFX=1: the finished frame is upscaled by MetalFX's spatial scaler
 * to the size it is shown at (the window's game rectangle, or the external
 * display's) before it is presented, instead of being stretched by a plain
 * linear filter. The present size comes from the window thread (s_out_*). */
static volatile int s_out_w, s_out_h;

static int fx_wanted(void)
{
    static int v = -1;
    if (v < 0) {
        const char *e = getenv("RECOMP_METALFX");
        v = e && e[0] == '1';
    }
    return v;
}

#if H2_HAVE_FX
static id s_fx;                         /* id<MTLFXSpatialScaler> */
static id<MTLTexture> s_fx_in;
static uint32_t s_fx_iw, s_fx_ih, s_fx_ow, s_fx_oh;
static int s_fx_dead;

static id fx_get(uint32_t iw, uint32_t ih, uint32_t ow, uint32_t oh)
{
    if (s_fx_dead)
        return nil;
    if (s_fx && s_fx_iw == iw && s_fx_ih == ih && s_fx_ow == ow && s_fx_oh == oh)
        return s_fx;
    if (@available(iOS 16.0, *)) {
        MTLFXSpatialScalerDescriptor *d;
        id<MTLFXSpatialScaler> sc;
        MTLTextureDescriptor *td;
        if (![MTLFXSpatialScalerDescriptor supportsDevice:s_dev]) {
            s_fx_dead = 1;
            fprintf(stderr, "[METAL] MetalFX upscaling: not supported on this GPU\n");
            return nil;
        }
        d = [[MTLFXSpatialScalerDescriptor alloc] init];
        d.colorTextureFormat = MTLPixelFormatBGRA8Unorm;
        d.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
        d.inputWidth = iw;
        d.inputHeight = ih;
        d.outputWidth = ow;
        d.outputHeight = oh;
        d.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
        sc = [d newSpatialScalerWithDevice:s_dev];
        [d release];
        if (!sc) {
            s_fx_dead = 1;
            fprintf(stderr, "[METAL] MetalFX upscaling: scaler could not be made\n");
            return nil;
        }
        td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                width:iw height:ih mipmapped:NO];
        td.usage = sc.colorTextureUsage | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        if (s_fx_in) [s_fx_in release];
        s_fx_in = [s_dev newTextureWithDescriptor:td];
        if (s_fx) [s_fx release];
        s_fx = sc;
        s_fx_iw = iw; s_fx_ih = ih; s_fx_ow = ow; s_fx_oh = oh;
        fprintf(stderr, "[METAL] MetalFX upscaling %ux%u -> %ux%u\n", iw, ih, ow, oh);
        return s_fx_in ? s_fx : nil;
    }
    s_fx_dead = 1;
    fprintf(stderr, "[METAL] MetalFX upscaling needs iPadOS 16\n");
    return nil;
}
#endif

/* The external display's layer (game_menu.m), main thread only. While set,
 * the game is drawn there and the iPad shows only its controls. */
static CAMetalLayer *s_ext_layer;

void h2_metal_set_external_layer(void *layer)
{
    CAMetalLayer *l = (CAMetalLayer *)layer;
    if (l) {
        [l retain];
        l.device = s_dev;
        l.pixelFormat = MTLPixelFormatBGRA8Unorm;
        l.framebufferOnly = YES;
    }
    if (s_ext_layer) [s_ext_layer release];
    s_ext_layer = l;
}

static id<MTLRenderPipelineState> pres_pipe(MTLPixelFormat fmt)
{
    static id<MTLRenderPipelineState> ps[2];
    static MTLPixelFormat pf[2];
    int i;
    NSError *err = nil;
    MTLRenderPipelineDescriptor *pd;
    for (i = 0; i < 2; i++)
        if (ps[i] && pf[i] == fmt)
            return ps[i];
    i = ps[0] ? 1 : 0;
    if (ps[i]) [ps[i] release];
    pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.vertexFunction = s_fn_pres_vs;
    pd.fragmentFunction = s_fn_pres_fs;
    pd.colorAttachments[0].pixelFormat = fmt;
    ps[i] = [s_dev newRenderPipelineStateWithDescriptor:pd error:&err];
    [pd release];
    pf[i] = fmt;
    if (!ps[i])
        fprintf(stderr, "[METAL] present pipeline failed: %s\n", err.localizedDescription.UTF8String);
    return ps[i];
}

/* The game on the external display, 4:3 in the middle, black around it. */
static int ext_present(id<MTLTexture> t)
{
    CAMetalLayer *l = s_ext_layer;
    CGSize ds;
    double w, h, x, y;
    id<CAMetalDrawable> dr;
    id<MTLCommandBuffer> cb;
    id<MTLRenderCommandEncoder> e;
    id<MTLRenderPipelineState> ps;
    MTLRenderPassDescriptor *rp;

    if (!l)
        return 0;
    if (!l.device)
        l.device = s_dev;
    ds = l.drawableSize;
    if (ds.width < 16 || ds.height < 16)
        return 0;
    h = ds.height;
    w = h * 4.0 / 3.0;
    if (w > ds.width) { w = ds.width; h = w * 3.0 / 4.0; }
    x = floor((ds.width - w) / 2.0);
    y = floor((ds.height - h) / 2.0);
    s_out_w = (int)w;
    s_out_h = (int)h;
    ps = pres_pipe(l.pixelFormat);
    if (!ps)
        return 0;
    dr = [l nextDrawable];
    if (!dr)
        return 0;
    cb = [s_queue commandBuffer];
    rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dr.texture;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setViewport:(MTLViewport){ x, y, w, h, 0.0, 1.0 }];
    [e setRenderPipelineState:ps];
    [e setFragmentTexture:t atIndex:0];
    [e setFragmentSamplerState:s_pres_ss atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [e endEncoding];
    [cb presentDrawable:dr];
    [cb commit];
    return 1;
}

/* Window thread: draw the newest frame into SDL's present. */
static int gpu_present(SDL_Renderer *ren, const SDL_Rect *dst)
{
    @autoreleasepool {
        CAMetalLayer *layer = (CAMetalLayer *)SDL_RenderGetMetalLayer(ren);
        id<MTLRenderCommandEncoder> enc;
        id<MTLTexture> t = nil;
        int i, ready = -1, shown = -1;

        if (!layer || layer.device != s_dev)
            return 0;
        if (!s_ext_layer) {
            s_out_w = dst->w;
            s_out_h = dst->h;
        }
        pthread_mutex_lock(&s_pres_lock);
        for (i = 0; i < NPRES; i++) {
            if (s_pres_state[i] == PS_READY) ready = i;
            if (s_pres_state[i] == PS_SHOWN) shown = i;
        }
        if (ready >= 0) {
            for (i = 0; i < NPRES; i++)
                if (s_pres_state[i] == PS_RETIRE) s_pres_state[i] = PS_FREE;
            if (shown >= 0) s_pres_state[shown] = PS_RETIRE;
            s_pres_state[ready] = PS_SHOWN;
            shown = ready;
        }
        if (shown >= 0)
            t = [[s_pres_tex[shown] retain] autorelease];
        pthread_mutex_unlock(&s_pres_lock);
        if (!t)
            return 0;
        if (!s_pres_ps || s_pres_fmt != layer.pixelFormat) {
            MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
            NSError *err = nil;
            pd.vertexFunction = s_fn_pres_vs;
            pd.fragmentFunction = s_fn_pres_fs;
            pd.colorAttachments[0].pixelFormat = layer.pixelFormat;
            if (s_pres_ps) [s_pres_ps release];
            s_pres_ps = [s_dev newRenderPipelineStateWithDescriptor:pd error:&err];
            [pd release];
            s_pres_fmt = layer.pixelFormat;
            if (!s_pres_ps) {
                fprintf(stderr, "[METAL] present pipeline failed: %s\n", err.localizedDescription.UTF8String);
                return 0;
            }
        }
        if (!s_pres_ss) {
            MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
            sd.minFilter = MTLSamplerMinMagFilterLinear;
            sd.magFilter = MTLSamplerMinMagFilterLinear;
            sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
            sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
            s_pres_ss = [s_dev newSamplerStateWithDescriptor:sd];
            [sd release];
        }
        /* External display: the game goes there; the iPad keeps a black
         * screen under its controls. */
        if (s_ext_layer && ext_present(t))
            return 1;
        /* Flushes SDL's queued clear: the encoder is the present's own. */
        enc = (id<MTLRenderCommandEncoder>)SDL_RenderGetMetalCommandEncoder(ren);
        if (!enc)
            return 0;
        [enc setViewport:(MTLViewport){ (double)dst->x, (double)dst->y, (double)dst->w, (double)dst->h, 0.0, 1.0 }];
        [enc setScissorRect:(MTLScissorRect){ 0, 0, (NSUInteger)layer.drawableSize.width,
                                              (NSUInteger)layer.drawableSize.height }];
        [enc setRenderPipelineState:s_pres_ps];
        [enc setFragmentTexture:t atIndex:0];
        [enc setFragmentSamplerState:s_pres_ss atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        return 1;
    }
}

static id<MTLBuffer> s_stage_lo[2], s_stage_hi[2];
static id<MTLTexture> s_down;
static uint32_t s_down_w, s_down_h;
static struct {
    int on, set, pres;                  /* pres: present slot written, or -1 */
    id<MTLCommandBuffer> cb;            /* retained */
    uint32_t va, pitch, bpp, cols, rows;
} s_rbp;

static int stage_ensure(id<MTLBuffer> *b, size_t n)
{
    if (*b && (*b).length >= n)
        return 1;
    if (*b)
        [*b release];
    *b = [s_dev newBufferWithLength:n options:MTLResourceStorageModeShared];
    return *b != nil;
}

/* Take out the copy made at the last flip. show: hand it to the presenter. */
static int rb_finish(int show)
{
    const uint8_t *lo;
    uint32_t y;
    int ok;

    if (!s_rbp.on)
        return 0;
    s_rbp.on = 0;
    wait_cb(s_rbp.cb);
    ok = s_rbp.cb.status == MTLCommandBufferStatusCompleted;
    [s_rbp.cb release];
    s_rbp.cb = nil;
    if (!ok) {
        if (s_rbp.pres >= 0) {
            pthread_mutex_lock(&s_pres_lock);
            s_pres_state[s_rbp.pres] = PS_FREE;
            pthread_mutex_unlock(&s_pres_lock);
        }
        return 0;
    }
    lo = (const uint8_t *)s_stage_lo[s_rbp.set].contents;
    for (y = 0; y < s_rbp.rows; y++) {
        uint8_t *dst = s_mem + s_rbp.va + (size_t)y * s_rbp.pitch;
        const uint8_t *src = lo + (size_t)y * s_rbp.cols * 4;
        if (s_rbp.bpp == 4)
            memcpy(dst, src, (size_t)s_rbp.cols * 4);
        else
            bgra_to_rgb565((const uint32_t *)src, (uint16_t *)dst, s_rbp.cols);
    }
    if (s_rbp.pres >= 0) {
        pres_ready(s_rbp.pres);
        if (show && xbox_FramebufferWindowFrame)
            xbox_FramebufferWindowFrame(NULL, s_rbp.cols * S, s_rbp.rows * S, 4);
    } else if (show && xbox_FramebufferWindowFrame) {
        if (S > 1)
            xbox_FramebufferWindowFrame(s_stage_hi[s_rbp.set].contents, s_rbp.cols * S, s_rbp.rows * S, 4);
        else
            xbox_FramebufferWindowFrame(lo, s_rbp.cols, s_rbp.rows, 4);
    }
    return 1;
}

static int mtl_readback(uint32_t color_va)
{
    @autoreleasepool {
        Surf *f;
        uint32_t cols, rows, set;
        int had;
        id<MTLBlitCommandEncoder> bl;

        if (!ensure_mem())
            return 0;
        f = find_surf(color_va);
        had = rb_finish(f != NULL);
        if (!f || f->swz || !f->pitch) {
            submit();
            return 0;
        }
        cols = f->pitch / f->bpp;
        if (cols > f->w) cols = f->w;
        rows = f->h;
        set = s_rbp.set ^ 1u;
        if (!stage_ensure(&s_stage_lo[set], (size_t)cols * rows * 4)
            || (S > 1 && !s_gpu_present_on && !stage_ensure(&s_stage_hi[set], (size_t)cols * S * rows * S * 4))) {
            submit();
            return had;
        }
        end_encoder();
        ensure_cb();
        if (S > 1) {
            id<MTLRenderPipelineState> ps = get_pipe(PIPE_DOWN, 0, NULL, MTLColorWriteMaskAll);
            if (!s_down || s_down_w != cols || s_down_h != rows) {
                MTLTextureDescriptor *d = [MTLTextureDescriptor
                    texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:cols height:rows mipmapped:NO];
                d.usage = MTLTextureUsageRenderTarget;
                d.storageMode = MTLStorageModePrivate;
                if (s_down) [s_down release];
                s_down = [s_dev newTextureWithDescriptor:d];
                s_down_w = cols;
                s_down_h = rows;
            }
            if (!ps || !s_down) {
                submit();
                return had;
            }
            {
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                id<MTLRenderCommandEncoder> e;
                uint32_t du[4] = { S, 0, 0, 0 };
                rp.colorAttachments[0].texture = s_down;
                rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                e = [s_cb renderCommandEncoderWithDescriptor:rp];
                [e setRenderPipelineState:ps];
                [e setFragmentBytes:du length:sizeof du atIndex:0];
                [e setFragmentTexture:f->tex atIndex:0];
                [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [e endEncoding];
            }
        }
        bl = [s_cb blitCommandEncoder];
        [bl copyFromTexture:S > 1 ? s_down : f->tex sourceSlice:0 sourceLevel:0
               sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(cols, rows, 1)
                   toBuffer:s_stage_lo[set] destinationOffset:0 destinationBytesPerRow:cols * 4
    destinationBytesPerImage:(NSUInteger)cols * rows * 4];
        s_rbp.pres = -1;
#if H2_HAVE_FX
        if (s_gpu_present_on && fx_wanted() && s_out_w > (int)(cols * S) && s_out_h > (int)(rows * S)) {
            uint32_t ow = (uint32_t)s_out_w, oh = (uint32_t)s_out_h;
            id fx = fx_get(cols * S, rows * S, ow, oh);
            int k = fx ? pres_claim(ow, oh) : -1;
            if (k >= 0) {
                [bl copyFromTexture:f->tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                         sourceSize:MTLSizeMake(cols * S, rows * S, 1) toTexture:s_fx_in
                   destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [bl endEncoding];
                bl = nil;
                if (@available(iOS 16.0, *)) {
                    id<MTLFXSpatialScaler> sc = (id<MTLFXSpatialScaler>)fx;
                    sc.colorTexture = s_fx_in;
                    sc.outputTexture = s_pres_tex[k];
                    sc.inputContentWidth = cols * S;
                    sc.inputContentHeight = rows * S;
                    [sc encodeToCommandBuffer:s_cb];
                }
                s_rbp.pres = k;
            }
        }
#endif
        if (!bl) {
            /* MetalFX took the present copy; its encoder is closed. */
        } else if (s_gpu_present_on) {
            int k = pres_claim(cols * S, rows * S);
            if (k >= 0) {
                [bl copyFromTexture:f->tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                         sourceSize:MTLSizeMake(cols * S, rows * S, 1) toTexture:s_pres_tex[k]
                   destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                s_rbp.pres = k;
            }
        } else if (S > 1)
            [bl copyFromTexture:f->tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                     sourceSize:MTLSizeMake(cols * S, rows * S, 1) toBuffer:s_stage_hi[set]
              destinationOffset:0 destinationBytesPerRow:cols * S * 4
       destinationBytesPerImage:(NSUInteger)cols * S * rows * S * 4];
        if (bl)
            [bl endEncoding];
        s_rbp.on = 1;
        s_rbp.set = (int)set;
        s_rbp.cb = [s_cb retain];
        s_rbp.va = f->va;
        s_rbp.pitch = f->pitch;
        s_rbp.bpp = f->bpp;
        s_rbp.cols = cols;
        s_rbp.rows = rows;
        submit();
        s_st.readbacks++;
        return had;
    }
}

static void mtl_flip(void)
{
    @autoreleasepool {
        static double last;
        double t;
        if (s_cb)
            submit();
        else
            s_epoch++;
        s_flips++;
        tex_sweep();
        {
            /* GPU ms per frame, smoothed over the last half second or so. */
            static double acc_frames;
            static int nfl;
            double a;
            pthread_mutex_lock(&s_gt_lock);
            a = s_gt_acc;
            s_gt_acc = 0.0;
            pthread_mutex_unlock(&s_gt_lock);
            acc_frames += a;
            if (++nfl >= 30) {
                s_gpu_ms = acc_frames * 1000.0 / nfl;
                acc_frames = 0.0;
                nfl = 0;
            }
        }
        t = now_ms();
        if (!last) last = t;
        if (t - last >= 5000.0) {
            double sec = (t - last) / 1000.0;
            uint32_t fr = s_st.readbacks ? s_st.readbacks : 1;
            fprintf(stderr, "[METAL] %.1f fps | per frame: %u draws, %u xdraws, %u gpu-vsh draws, %u vsh->cpu,"
                            " %u clears, %u alias, %u depth-tex skipped, gpu wait %.1f ms | %u tex uploads, %u evicted |"
                            " %u surfaces, %u textures (%zu MB), %d pipelines, %u/%u programs ready (%d failed),"
                            " scale %ux\n",
                    s_st.readbacks / sec, s_st.draws / fr, s_st.xdraws / fr, s_st.vdraws / fr, s_st.vcpu / fr,
                    s_st.clears / fr, s_st.alias / fr, s_st.depth_tex / fr, s_st.gpu_wait_ms / fr, s_st.tex_uploads, s_st.tex_evicts,
                    (unsigned)({ int n = 0, i; for (i = 0; i < MAX_SURF; i++) n += s_surf[i].tex != nil; n; }),
                    s_ntex, s_tex_bytes >> 20, s_npipe, (unsigned)s_vsh_ready, s_nvsh, (int)s_vsh_failed, S);
            memset(&s_st, 0, sizeof s_st);
            last = t;
        }
    }
}

static void mtl_zpass(int op) { (void)op; }
static uint32_t mtl_zpass_count(void) { return 4096; }   /* stage 1: always visible */

static const Nv2aBackend s_backend = { mtl_clear, mtl_draw, mtl_flip };
static const Nv2aBackendExt s_backend_ext = {
    mtl_xdraw, mtl_draw_vsh, NULL, mtl_vsh_raw_ok, mtl_readback, mtl_zpass, mtl_zpass_count, NULL, NULL, 0
};

static id<MTLTexture> solid_tex(uint32_t argb)
{
    MTLTextureDescriptor *d = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:1 height:1 mipmapped:NO];
    id<MTLTexture> t;
    d.usage = MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModeShared;
    t = [s_dev newTextureWithDescriptor:d];
    [t replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&argb bytesPerRow:4];
    return t;
}

/* For the performance HUD (any thread; values are approximate). */
double h2_metal_gpu_ms(void) { return s_gpu_ms; }
unsigned long long h2_metal_gpu_bytes(void) { return s_dev ? (unsigned long long)s_dev.currentAllocatedSize : 0; }
void h2_metal_render_size(int *w, int *h) { *w = (int)(640 * S); *h = (int)(480 * S); }

int h2_metal_install(void)
{
    @autoreleasepool {
        NSError *err = nil;
        id<MTLLibrary> lib;
        MTLCompileOptions *opt;

        if (s_dev)
            return 1;
        s_dev = MTLCreateSystemDefaultDevice();
        if (!s_dev) {
            fprintf(stderr, "[METAL] no Metal device\n");
            return 0;
        }
        s_queue = [s_dev newCommandQueue];
        opt = [[MTLCompileOptions alloc] init];
        opt.fastMathEnabled = YES;
        lib = [s_dev newLibraryWithSource:[NSString stringWithUTF8String:s_msl] options:opt error:&err];
        [opt release];
        if (!lib) {
            fprintf(stderr, "[METAL] shader compile failed: %s\n", err.localizedDescription.UTF8String);
            [s_queue release]; s_queue = nil;
            [s_dev release]; s_dev = nil;
            return 0;
        }
        s_fn_base_vs = [lib newFunctionWithName:@"base_vs"];
        s_fn_base_fs = [lib newFunctionWithName:@"base_fs"];
        s_fn_x_vs = [lib newFunctionWithName:@"x_vs"];
        s_fn_x_fs = [lib newFunctionWithName:@"x_fs"];
        s_fn_clear_vs = [lib newFunctionWithName:@"clear_vs"];
        s_fn_clear_fs = [lib newFunctionWithName:@"clear_fs"];
        s_fn_down_vs = [lib newFunctionWithName:@"down_vs"];
        s_fn_down_fs = [lib newFunctionWithName:@"down_fs"];
        s_fn_pres_vs = [lib newFunctionWithName:@"pres_vs"];
        s_fn_pres_fs = [lib newFunctionWithName:@"pres_fs"];
        [lib release];
        if (!s_fn_base_vs || !s_fn_base_fs || !s_fn_x_vs || !s_fn_x_fs || !s_fn_clear_vs || !s_fn_clear_fs
            || !s_fn_down_vs || !s_fn_down_fs) {
            fprintf(stderr, "[METAL] shader functions missing\n");
            return 0;
        }
        {
            int i;
            for (i = 0; i < NRING; i++)
                s_ring[i] = [s_dev newBufferWithLength:VRING_BYTES options:MTLResourceStorageModeShared
                                                     | MTLResourceCPUCacheModeWriteCombined];
            s_vring = s_ring[0];
            for (i = 0; i < NRING; i++)
                if (!s_ring[i]) s_vring = nil;
        }
        /* Vertex programs: exact maths (see vsh_msl). */
        s_vsh_opt = [[MTLCompileOptions alloc] init];
        s_vsh_opt.fastMathEnabled = NO;
        if (@available(iOS 14.0, macOS 11.0, *))
            s_vsh_opt.preserveInvariance = YES;
        {
            const char *e = getenv("RECOMP_RES_SCALE");
            int v = e ? atoi(e) : 1;
            S = v >= 4 ? 4u : v == 3 ? 3u : v == 2 ? 2u : 1u;
        }
        s_white = solid_tex(0xFFFFFFFFu);
        s_black = solid_tex(0x00000000u);
        if (!s_vring || !s_white || !s_black) {
            fprintf(stderr, "[METAL] out of memory at start\n");
            return 0;
        }
        /* Extended first: registering the base one checks for it. */
        nv2a_backend_ext_register(&s_backend_ext);
        nv2a_backend_register(&s_backend);
        if (s_fn_pres_vs && s_fn_pres_fs && xbox_FramebufferWindowSetGpuPresent) {
            xbox_FramebufferWindowSetGpuPresent(gpu_present);
            s_gpu_present_on = 1;
        }
        fprintf(stderr, "[METAL] frames go to the screen %s\n",
                s_gpu_present_on ? "straight from the GPU (no CPU copy)" : "through a CPU copy");
        fprintf(stderr, "[METAL] GPU renderer on: %s, resolution %ux (%ux%u), GPU vertex programs %s\n",
                s_dev.name.UTF8String, S, 640 * S, 480 * S,
                getenv("RECOMP_GPU_VSH") && getenv("RECOMP_GPU_VSH")[0] == '0' ? "off" : "on");
#if TARGET_OS_IPHONE
        {
            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil
                        usingBlock:^(NSNotification *n) {
                (void)n;
                __atomic_store_n(&s_paused, 1, __ATOMIC_RELEASE);
                __atomic_store_n(&g_xbox_host_paused, 1, __ATOMIC_RELEASE);
            }];
            [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil
                        usingBlock:^(NSNotification *n) {
                (void)n;
                __atomic_store_n(&s_paused, 0, __ATOMIC_RELEASE);
                __atomic_store_n(&g_xbox_host_paused, 0, __ATOMIC_RELEASE);
            }];
        }
#endif
        return 1;
    }
}
