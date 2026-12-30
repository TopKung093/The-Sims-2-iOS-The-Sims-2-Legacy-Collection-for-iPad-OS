/* Native Metal backend for The Sims 2 on iOS / iPadOS.
 *
 * Implements all 21 hooks of `s2r_backend` (android/render/s2r_internal.h)
 * directly on Apple Metal, eliminating the OpenGL ES -> ANGLE translation layer
 * when enabled (opt-in via S2_IOS_BACKEND=metal or debug.s2.renderer=metal).
 *
 * Default remains S2R_BACKEND_GLES (ANGLE) until verified on real iOS hardware.
 *
 * Architecture:
 *   - Game shaders: s2r_translate GLSL ES 310 -> MSL (ios/s2r_metal_glsl.c)
 *   - Fixed-function & utilities: hand-written MSL (ios/s2r_metal_shaders.h)
 *     using [[function_constant]] specialization for FF_* & S2R_IN_*
 *   - Persistent PSO cache: MTLBinaryArchive on disk (iOS 14+)
 *   - Unified memory triple-buffered streaming ring (MTLResourceStorageModeShared)
 *   - Dynamic buffer ring / copy-on-write on DISCARD / in-flight PLAIN writes
 *   - MTLTextureSwizzleChannels views for BGRA / XRGB / L8 / A8 texture order
 *   - Same-queue MTLFXSpatialScaler present (ZERO glFinish / cross-queue stall)
 *   - Real EVENT & OCCLUSION queries (visibilityResultBuffer)
 */
#ifdef __APPLE__

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <TargetConditionals.h>

#if __has_include(<MetalFX/MetalFX.h>)
#import <MetalFX/MetalFX.h>
#define S2_MTL_HAS_METALFX_SDK 1
#else
#define S2_MTL_HAS_METALFX_SDK 0
#endif

#if S2_MTL_HAS_METALFX_SDK && __has_include(<MetalFX/MTLFXFrameInterpolator.h>)
#import <MetalFX/MTLFXFrameInterpolator.h>
#define S2_MTL_HAS_METALFX_FG_SDK 1
#else
#define S2_MTL_HAS_METALFX_FG_SDK 0
#endif

#include "../android/render/s2r_internal.h"
#include "../android/render/s2r_spec.h"
#include "../android/host/sims2_settings.h"
#include "s2r_metal_glsl.h"
#include "s2r_metal_shaders.h"
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

extern void *void_android_window_current(uint32_t *serial, int wait);
extern void void_android_window_ack(uint32_t serial);
extern void void_android_gpu_strings(const char *renderer, const char *vendor);
extern void void_android_frame_presented(void);
extern int s2_ios_framegen_active(void);
extern int s2_ios_framegen_should_emit(uint64_t frame_dt_ns);
extern void s2r_fail_note(const char *format, ...);

#define S2_MTL_RING 3
#define S2_MTL_STREAM_SLOT_BYTES (8u * 1024u * 1024u) /* 8 MB * 3 = 24 MB shared ring */
#define S2_MTL_VIS_SLOTS 1024u
#define S2_MTL_STAGE_BUCKETS 256u
#define S2_MTL_PSO_BUCKETS 256u
#define S2_MTL_MAX_SAMPLERS 256
#define S2_MTL_MAX_DS_STATES 128
#define S2_MTL_FAST_CACHE 64u
#if TARGET_OS_IOS && !TARGET_OS_SIMULATOR
#define S2_MTL_CB_ALIGN 16u
#else
#define S2_MTL_CB_ALIGN 256u
#endif

/* ----------------------------------------------------------- backend types */
typedef struct s2_mtl_tex {
    __unsafe_unretained id<MTLTexture> tex;        /* raw storage (RT/blit/upload/read) */
    __unsafe_unretained id<MTLTexture> sample_tex; /* swizzled view (or == tex) */
    CFTypeRef tex_ref;
    CFTypeRef sample_ref;
    MTLPixelFormat format;
    uint32_t width, height, depth, levels, layers;
    int kind;
    int compressed;
    int depth_fmt;
    int has_stencil;
    uint32_t samples;
    uint64_t write_serial;
    uint64_t last_cb_serial;
} s2_mtl_tex;

#define S2_MTL_BUF_SLOTS 4
typedef struct s2_mtl_buf {
    __unsafe_unretained id<MTLBuffer> buf;
    CFTypeRef buf_ref;
    uint32_t size;
    uint64_t last_used_frame;
    struct {
        CFTypeRef ref;
        uint64_t used_frame;
    } spare[S2_MTL_BUF_SLOTS];
    uint32_t spare_idx;
} s2_mtl_buf;

typedef struct s2_mtl_query {
    uint32_t type;       /* 8: EVENT, 9: OCCLUSION */
    uint64_t issued_frame;
    int active;
    int ended;
    int vis_slot;        /* -1 if none */
} s2_mtl_query;

typedef struct s2_mtl_stage {
    int pixel;
    const s2r_lib_shader *lib; /* NULL: fixed-function */
    uint64_t variant;
    uint8_t ff[96];
    CFTypeRef fn_ref;          /* id<MTLFunction> */
    __unsafe_unretained id<MTLFunction> fn;
    uint32_t tex_mask_ps, tex_mask_vs, attr_mask, ubuf_mask;
    int writes_depth;
    int failed;
    uint32_t uid;
    struct s2_mtl_stage *next;
} s2_mtl_stage;

typedef struct s2_mtl_pso_key {
    uint32_t vs_uid, ps_uid;
    uint32_t color_fmt[4];
    uint32_t color_mask[4];
    uint32_t depth_fmt;
    uint32_t samples;
    uint32_t color_count;
    uint32_t blend_enable;
    uint32_t blend_sep;
    uint32_t src_rgb, dst_rgb, op_rgb;
    uint32_t src_a, dst_a, op_a;
    uint32_t vdecl_hash;
    uint32_t prim_class; /* 0: point, 1: line, 2: triangle */
} s2_mtl_pso_key;

typedef struct s2_mtl_pso {
    s2_mtl_pso_key key;
    CFTypeRef pso_ref;
    __unsafe_unretained id<MTLRenderPipelineState> pso;
    struct s2_mtl_pso *next;
} s2_mtl_pso;

typedef struct s2_mtl_pass_key {
    __unsafe_unretained id<MTLTexture> color[4];
    uint32_t c_level[4], c_slice[4];
    __unsafe_unretained id<MTLTexture> depth;
    uint32_t d_level, d_slice;
    uint32_t width, height;
    uint32_t color_count;
    uint32_t samples;
    int has_depth;
    int has_stencil;
} s2_mtl_pass_key;

typedef struct s2_mtl_enc_state {
    const void *pso;
    const void *ds;
    int has_stencil_ref;
    uint32_t stencil_ref;
    int has_blend_color;
    uint32_t blend_color;
    int has_cull;
    uint32_t cull;
    int has_winding;
    int has_depth_bias;
    float bias, slope;
    int has_vp;
    MTLViewport vp;
    int has_sc;
    MTLScissorRect sc;
    int vis_mode; /* -1: unset, 0: disabled, 1: counting */
    NSUInteger vis_offset;
    const void *vs_buf[20];
    NSUInteger vs_off[20];
    uint8_t vs_buf_set[20];
    const void *ps_buf[4];
    NSUInteger ps_off[4];
    uint8_t ps_buf_set[4];
    const void *ps_tex[24];
    uint8_t ps_tex_set[24];
    const void *ps_smp[16];
    uint8_t ps_smp_set[16];
    const void *vs_tex[4];
    uint8_t vs_tex_set[4];
    const void *vs_smp[4];
    uint8_t vs_smp_set[4];
} s2_mtl_enc_state;

/* ----------------------------------------------------------- global state */
static struct {
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    CAMetalLayer *layer;
    dispatch_semaphore_t inflight;
    id<MTLCommandBuffer> pending_cb;
    id<MTLRenderCommandEncoder> enc;
    s2_mtl_pass_key enc_pass;
    s2_mtl_enc_state enc_state;
    int enc_has_vis;

    /* Streaming ring buffer (triple-buffered shared unified memory). */
    id<MTLBuffer> stream[S2_MTL_RING];
    uint8_t *stream_ptr[S2_MTL_RING];
    uint32_t stream_off;
    uint32_t ring_slot;

    /* Built-in libraries & utility pipelines. */
    id<MTLLibrary> ff_vs_lib;
    id<MTLLibrary> ff_ps_lib;
    id<MTLLibrary> util_lib;
    id<MTLFunction> blit_vs_fn, blit_fs_fn;
    id<MTLFunction> present_vs_fn, present_fs_fn;
    id<MTLFunction> clear_vs_fn, clear_fs_fn, clear_mrt_fs_fn;
    id<MTLRenderPipelineState> present_pso;
    id<MTLRenderPipelineState> blit_pso_cache[8];
    MTLPixelFormat blit_pso_fmt[8];
    uint32_t blit_pso_count;
    id<MTLRenderPipelineState> clear_pso_cache[8];
    uint64_t clear_pso_key[8];
    uint32_t clear_pso_count;
    id<MTLDepthStencilState> clear_ds_state[4]; /* bits: writeZ, writeS */

    /* Dummy fallback textures (2D, Cube, 3D) and gamma LUT texture. */
    id<MTLTexture> dummy_2d;
    id<MTLTexture> dummy_cube;
    id<MTLTexture> dummy_3d;
    id<MTLTexture> gamma_lut_tex;
    uint32_t gamma_serial;
    id<MTLSamplerState> linear_smp;
    id<MTLSamplerState> nearest_smp;

    /* Feedback snapshot texture for shaders sampling bound RT0. */
    id<MTLTexture> feedback_tex;
    uint32_t feedback_w, feedback_h;
    MTLPixelFormat feedback_fmt;
    s2r_image *feedback_img;
    uint64_t feedback_serial;

    /* Visibility query buffer (OCCLUSION): 0 free, 1 owned, 2 retired pending GPU completion. */
    id<MTLBuffer> vis_buf;
    uint8_t vis_used[S2_MTL_VIS_SLOTS];
    uint64_t vis_retire[S2_MTL_VIS_SLOTS];
    int active_vis_slot;

    /* Persistent pipeline archive (iOS 14+). */
    id archive; /* id<MTLBinaryArchive> */
    char archive_path[700];
    int archive_dirty;

    /* Caches. */
    s2_mtl_stage *stages[S2_MTL_STAGE_BUCKETS];
    s2_mtl_stage *last_vs_stage;
    s2_mtl_stage *last_ps_stage;
    s2_mtl_pso *psos[S2_MTL_PSO_BUCKETS];
    s2_mtl_pso *last_pso;
    uint32_t next_uid;
    struct { uint64_t key; CFTypeRef ref; } samplers[S2_MTL_MAX_SAMPLERS];
    int sampler_fast[S2_MTL_FAST_CACHE];
    int sampler_count;
    struct { uint64_t key[4]; CFTypeRef ref; } ds_states[S2_MTL_MAX_DS_STATES];
    int ds_fast[S2_MTL_FAST_CACHE];
    int ds_count;

#if S2_MTL_HAS_METALFX_SDK
    id scaler; /* id<MTLFXSpatialScaler> on iOS 16+ */
    id<MTLTexture> mfx_out;
    uint32_t scaler_in_w, scaler_in_h, scaler_out_w, scaler_out_h;
    MTLPixelFormat scaler_fmt;
#endif

    id<MTLComputePipelineState> fg_motion_pso;
    id<MTLComputePipelineState> fg_pso;
    id<MTLTexture> fg_prev_tex;
    id<MTLTexture> fg_mid_tex;
    id<MTLTexture> fg_motion_tex;
    id<MTLTexture> fg_depth_out_tex;
    id<MTLTexture> fg_depth_snap;
    id<MTLTexture> fg_scene_depth_src;
#if S2_MTL_HAS_METALFX_FG_SDK
    id fg_mfx_interp; /* id<MTLFXFrameInterpolator> on iOS 26+ */
#endif
    uint32_t fg_w, fg_h;
    MTLPixelFormat fg_fmt;
    uint32_t fg_scene_depth_w, fg_scene_depth_h;
    int fg_scene_depth_matched_bb;
    int fg_scene_depth_valid;
    int fg_depth_snapped;
    float fg_curr_view[16];
    float fg_curr_proj[16];
    float fg_prev_view[16];
    float fg_prev_proj[16];
    float fg_prev_vp[16];
    int fg_has_cam;
    int fg_has_prev_cam;
    float fg_cam_near, fg_cam_far, fg_cam_fov_deg, fg_cam_aspect;
    int fg_has_prev;
    int fg_logged_path;
    uint64_t fg_last_ns;
    _Atomic int fg_inflight_drawables;

    uint32_t win_serial;
    uint64_t frame_seq;
    uint64_t cb_serial;
    _Atomic uint64_t completed_frame;
    int initialized;
    uint32_t draws_since_archive_save;
    uint32_t log_shader_fails;
} M;

/* ----------------------------------------------------------- helpers */
static inline void s2_mtl_record_completed(uint64_t seq) {
    uint64_t cur = atomic_load_explicit(&M.completed_frame, memory_order_acquire);
    while (seq > cur) {
        if (atomic_compare_exchange_weak_explicit(&M.completed_frame, &cur, seq,
                                                  memory_order_release, memory_order_acquire)) {
            break;
        }
    }
}

static uint32_t s2_hash_bytes(const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    uint32_t h = 2166136261u;
    for (size_t i = 0; i < len; ++i) h = (h ^ p[i]) * 16777619u;
    return h ? h : 1u;
}

static MTLPixelFormat s2_mtl_pixel_format(uint8_t gpu) {
    switch (gpu) {
    case S2R_GPU_RGBA8:        return MTLPixelFormatRGBA8Unorm;
    case S2R_GPU_RG8:          return MTLPixelFormatRG8Unorm;
    case S2R_GPU_R8:           return MTLPixelFormatR8Unorm;
    case S2R_GPU_RG8_SNORM:    return MTLPixelFormatRG8Snorm;
    case S2R_GPU_RGBA8_SNORM:  return MTLPixelFormatRGBA8Snorm;
    case S2R_GPU_RGB565:       return MTLPixelFormatB5G6R5Unorm;
    case S2R_GPU_RGBA4:        return MTLPixelFormatABGR4Unorm;
    case S2R_GPU_RGB5A1:       return MTLPixelFormatBGR5A1Unorm;
    case S2R_GPU_RGB10A2:      return MTLPixelFormatRGB10A2Unorm;
    case S2R_GPU_R16F:         return MTLPixelFormatR16Float;
    case S2R_GPU_RG16F:        return MTLPixelFormatRG16Float;
    case S2R_GPU_RGBA16F:      return MTLPixelFormatRGBA16Float;
    case S2R_GPU_R32F:         return MTLPixelFormatR32Float;
    case S2R_GPU_RG32F:        return MTLPixelFormatRG32Float;
    case S2R_GPU_RGBA32F:      return MTLPixelFormatRGBA32Float;
    case S2R_GPU_D16:          return MTLPixelFormatDepth16Unorm;
    case S2R_GPU_D24S8:
    case S2R_GPU_D24X8:        return MTLPixelFormatDepth32Float_Stencil8;
    case S2R_GPU_D32F:         return MTLPixelFormatDepth32Float;
    case S2R_GPU_BC1:
#if TARGET_OS_OSX || TARGET_OS_MACCATALYST
        return MTLPixelFormatBC1_RGBA;
#elif defined(__IPHONE_16_4) && __IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_16_4
        if (@available(iOS 16.4, *)) return MTLPixelFormatBC1_RGBA;
#endif
        return MTLPixelFormatInvalid;
    case S2R_GPU_BC2:
#if TARGET_OS_OSX || TARGET_OS_MACCATALYST
        return MTLPixelFormatBC2_RGBA;
#elif defined(__IPHONE_16_4) && __IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_16_4
        if (@available(iOS 16.4, *)) return MTLPixelFormatBC2_RGBA;
#endif
        return MTLPixelFormatInvalid;
    case S2R_GPU_BC3:
#if TARGET_OS_OSX || TARGET_OS_MACCATALYST
        return MTLPixelFormatBC3_RGBA;
#elif defined(__IPHONE_16_4) && __IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_16_4
        if (@available(iOS 16.4, *)) return MTLPixelFormatBC3_RGBA;
#endif
        return MTLPixelFormatInvalid;
    case S2R_GPU_ETC2_RGB:     return MTLPixelFormatETC2_RGB8;
    case S2R_GPU_ETC2_RGBA:    return MTLPixelFormatEAC_RGBA8;
    case S2R_GPU_ASTC_4x4:     return MTLPixelFormatASTC_4x4_LDR;
    case S2R_GPU_ASTC_5x5:     return MTLPixelFormatASTC_5x5_LDR;
    case S2R_GPU_ASTC_6x6:     return MTLPixelFormatASTC_6x6_LDR;
    default:                   return MTLPixelFormatInvalid;
    }
}

static int s2_mtl_is_compressed(uint8_t gpu) {
    uint32_t bw, bh, bytes;
    return s2r_gpu_block(gpu, &bw, &bh, &bytes);
}

static int s2_mtl_mip_gen_supported(MTLPixelFormat fmt) {
    switch (fmt) {
    case MTLPixelFormatRGBA8Unorm:
    case MTLPixelFormatBGRA8Unorm:
    case MTLPixelFormatRG8Unorm:
    case MTLPixelFormatR8Unorm:
    case MTLPixelFormatRGBA16Float:
    case MTLPixelFormatRG16Float:
    case MTLPixelFormatR16Float:
    case MTLPixelFormatRGB10A2Unorm:
    case MTLPixelFormatB5G6R5Unorm:
    case MTLPixelFormatABGR4Unorm:
    case MTLPixelFormatBGR5A1Unorm:
        return 1;
    default:
        return 0;
    }
}

static MTLTextureSwizzle s2_mtl_sw(uint8_t sw) {
    switch (sw) {
    case S2R_SW_R:    return MTLTextureSwizzleRed;
    case S2R_SW_G:    return MTLTextureSwizzleGreen;
    case S2R_SW_B:    return MTLTextureSwizzleBlue;
    case S2R_SW_A:    return MTLTextureSwizzleAlpha;
    case S2R_SW_ZERO: return MTLTextureSwizzleZero;
    default:          return MTLTextureSwizzleOne;
    }
}

static MTLVertexFormat s2_mtl_vertex_format(uint8_t type) {
    switch (type) {
    case 0:  return MTLVertexFormatFloat;
    case 1:  return MTLVertexFormatFloat2;
    case 2:  return MTLVertexFormatFloat3;
    case 3:  return MTLVertexFormatFloat4;
    case 4:  return MTLVertexFormatUChar4Normalized; /* D3DCOLOR (BGRA via S2R_DECODE_BGRA) */
    case 5:  return MTLVertexFormatUChar4Normalized; /* UBYTE4 via S2R_DECODE_UBYTE4 */
    case 6:  return MTLVertexFormatShort2Normalized; /* SHORT2 via S2R_DECODE_SHORT2 */
    case 7:  return MTLVertexFormatShort4Normalized; /* SHORT4 via S2R_DECODE_SHORT4 */
    case 8:  return MTLVertexFormatUChar4Normalized; /* UBYTE4N */
    case 9:  return MTLVertexFormatShort2Normalized; /* SHORT2N */
    case 10: return MTLVertexFormatShort4Normalized; /* SHORT4N */
    case 11: return MTLVertexFormatUShort2Normalized; /* USHORT2N */
    case 12: return MTLVertexFormatUShort4Normalized; /* USHORT4N */
    case 13: return MTLVertexFormatUInt1010102Normalized; /* UDEC3 via S2R_DECODE_UDEC3 */
    case 14: return MTLVertexFormatInt1010102Normalized;  /* DEC3N */
    case 15: return MTLVertexFormatHalf2;
    case 16: return MTLVertexFormatHalf4;
    default: return MTLVertexFormatInvalid;
    }
}

static MTLCompareFunction s2_mtl_cmp(uint32_t f) {
    switch (f) {
    case 1: return MTLCompareFunctionNever;
    case 2: return MTLCompareFunctionLess;
    case 3: return MTLCompareFunctionEqual;
    case 4: return MTLCompareFunctionLessEqual;
    case 5: return MTLCompareFunctionGreater;
    case 6: return MTLCompareFunctionNotEqual;
    case 7: return MTLCompareFunctionGreaterEqual;
    default: return MTLCompareFunctionAlways;
    }
}

static MTLStencilOperation s2_mtl_stencil_op(uint32_t op) {
    switch (op) {
    case 2: return MTLStencilOperationZero;
    case 3: return MTLStencilOperationReplace;
    case 4: return MTLStencilOperationIncrementClamp;
    case 5: return MTLStencilOperationDecrementClamp;
    case 6: return MTLStencilOperationInvert;
    case 7: return MTLStencilOperationIncrementWrap;
    case 8: return MTLStencilOperationDecrementWrap;
    default: return MTLStencilOperationKeep;
    }
}

static MTLBlendFactor s2_mtl_blend(uint32_t b) {
    switch (b) {
    case 1:  return MTLBlendFactorZero;
    case 2:  return MTLBlendFactorOne;
    case 3:  return MTLBlendFactorSourceColor;
    case 4:  return MTLBlendFactorOneMinusSourceColor;
    case 5:  return MTLBlendFactorSourceAlpha;
    case 6:  return MTLBlendFactorOneMinusSourceAlpha;
    case 7:  return MTLBlendFactorDestinationAlpha;
    case 8:  return MTLBlendFactorOneMinusDestinationAlpha;
    case 9:  return MTLBlendFactorDestinationColor;
    case 10: return MTLBlendFactorOneMinusDestinationColor;
    case 11: return MTLBlendFactorSourceAlphaSaturated;
    case 14: return MTLBlendFactorBlendColor;
    case 15: return MTLBlendFactorOneMinusBlendColor;
    default: return MTLBlendFactorOne;
    }
}

static MTLBlendOperation s2_mtl_blend_op(uint32_t op) {
    switch (op) {
    case 2: return MTLBlendOperationSubtract;
    case 3: return MTLBlendOperationReverseSubtract;
    case 4: return MTLBlendOperationMin;
    case 5: return MTLBlendOperationMax;
    default: return MTLBlendOperationAdd;
    }
}

static MTLColorWriteMask s2_mtl_cwmask(uint32_t cw) {
    MTLColorWriteMask m = MTLColorWriteMaskNone;
    if (cw & 1u) m |= MTLColorWriteMaskRed;
    if (cw & 2u) m |= MTLColorWriteMaskGreen;
    if (cw & 4u) m |= MTLColorWriteMaskBlue;
    if (cw & 8u) m |= MTLColorWriteMaskAlpha;
    return m;
}

static MTLSamplerAddressMode s2_mtl_addr(uint32_t a) {
    switch (a) {
    case 2: return MTLSamplerAddressModeMirrorRepeat;
    case 3: return MTLSamplerAddressModeClampToEdge;
    case 4: return MTLSamplerAddressModeClampToEdge;
    case 5: return MTLSamplerAddressModeMirrorClampToEdge;
    default: return MTLSamplerAddressModeRepeat;
    }
}

/* ----------------------------------------------------------- command buffers */
static inline void s2_mtl_reset_enc_state(void) {
    memset(&M.enc_state, 0, sizeof M.enc_state);
    M.enc_state.vis_mode = -1;
}

static void s2_mtl_end_encoder(void) {
    if (M.enc) {
        [M.enc endEncoding];
        M.enc = nil;
        memset(&M.enc_pass, 0, sizeof M.enc_pass);
        s2_mtl_reset_enc_state();
        M.enc_has_vis = 0;
    }
}

static id<MTLCommandBuffer> s2_mtl_cmd(void) {
    if (!M.pending_cb && M.queue) {
        M.pending_cb = [M.queue commandBuffer];
    }
    return M.pending_cb;
}

static void s2_mtl_commit(int wait_done, dispatch_semaphore_t signal_sem) {
    s2_mtl_end_encoder();
    id<MTLCommandBuffer> cb = M.pending_cb;
    if (!cb) {
        if (signal_sem) dispatch_semaphore_signal(signal_sem);
        return;
    }
    M.pending_cb = nil;
    uint64_t seq = M.frame_seq;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        (void)completed;
        s2_mtl_record_completed(seq);
        if (signal_sem) dispatch_semaphore_signal(signal_sem);
    }];
    [cb commit];
    M.cb_serial++;
    if (!M.cb_serial) M.cb_serial = 1;
    if (wait_done) {
        [cb waitUntilCompleted];
        s2_mtl_record_completed(seq);
    }
}

/* Triple-buffered shared-memory streaming allocation (16B on iOS Apple Silicon, 256B elsewhere). */
static uint32_t s2_mtl_stream_alloc(const void *data, uint32_t size, id<MTLBuffer> __unsafe_unretained *out_buf) {
    if (!size || size > S2_MTL_STREAM_SLOT_BYTES) return UINT32_MAX;
    uint32_t align = S2_MTL_CB_ALIGN;
    uint32_t off = (M.stream_off + (align - 1u)) & ~(align - 1u);
    if (off + size > S2_MTL_STREAM_SLOT_BYTES) {
        /* Rare spill: flush current command buffer and advance ring slot safely. */
        dispatch_semaphore_t sem = M.inflight;
        if (sem) dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        s2_mtl_commit(0, sem);
        M.ring_slot = (M.ring_slot + 1u) % S2_MTL_RING;
        M.stream_off = 0;
        off = 0;
    }
    __unsafe_unretained id<MTLBuffer> b = M.stream[M.ring_slot];
    if (!b || !M.stream_ptr[M.ring_slot]) return UINT32_MAX;
    if (data) memcpy(M.stream_ptr[M.ring_slot] + off, data, size);
    M.stream_off = off + size;
    if (out_buf) *out_buf = b;
    return off;
}

/* ----------------------------------------------------------- archive & dummies */
static void s2_mtl_archive_save(void) {
    if (!M.archive_dirty || !M.archive_path[0]) return;
    if (@available(iOS 14.0, *)) {
        id<MTLBinaryArchive> arch = (id<MTLBinaryArchive>)M.archive;
        if (!arch) return;
        NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:M.archive_path]];
        NSError *err = nil;
        if ([arch serializeToURL:url error:&err]) {
            M.archive_dirty = 0;
        }
    }
}

static void s2_mtl_init_dummies(void) {
    static const uint8_t white[4] = { 0, 0, 0, 255 };

    MTLTextureDescriptor *d2 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:1 height:1 mipmapped:NO];
    d2.usage = MTLTextureUsageShaderRead;
    d2.storageMode = MTLStorageModeShared;
    M.dummy_2d = [M.device newTextureWithDescriptor:d2];
    [M.dummy_2d replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:white bytesPerRow:4];

    MTLTextureDescriptor *dc = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                     size:1 mipmapped:NO];
    dc.usage = MTLTextureUsageShaderRead;
    dc.storageMode = MTLStorageModeShared;
    M.dummy_cube = [M.device newTextureWithDescriptor:dc];
    for (NSUInteger face = 0; face < 6; ++face) {
        [M.dummy_cube replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 slice:face withBytes:white bytesPerRow:4 bytesPerImage:4];
    }

    MTLTextureDescriptor *d3 = [[MTLTextureDescriptor alloc] init];
    d3.textureType = MTLTextureType3D;
    d3.pixelFormat = MTLPixelFormatRGBA8Unorm;
    d3.width = 1; d3.height = 1; d3.depth = 1;
    d3.usage = MTLTextureUsageShaderRead;
    d3.storageMode = MTLStorageModeShared;
    M.dummy_3d = [M.device newTextureWithDescriptor:d3];
    [M.dummy_3d replaceRegion:MTLRegionMake3D(0, 0, 0, 1, 1, 1) mipmapLevel:0 slice:0 withBytes:white bytesPerRow:4 bytesPerImage:4];

    MTLTextureDescriptor *dl = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:256 height:1 mipmapped:NO];
    dl.usage = MTLTextureUsageShaderRead;
    dl.storageMode = MTLStorageModeShared;
    M.gamma_lut_tex = [M.device newTextureWithDescriptor:dl];
    uint8_t ident[256 * 4];
    for (int i = 0; i < 256; ++i) {
        ident[4 * i] = ident[4 * i + 1] = ident[4 * i + 2] = (uint8_t)i;
        ident[4 * i + 3] = 255;
    }
    [M.gamma_lut_tex replaceRegion:MTLRegionMake2D(0, 0, 256, 1) mipmapLevel:0 withBytes:ident bytesPerRow:256 * 4];
    M.gamma_serial = 0;

    MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    M.linear_smp = [M.device newSamplerStateWithDescriptor:sd];

    sd.minFilter = MTLSamplerMinMagFilterNearest;
    sd.magFilter = MTLSamplerMinMagFilterNearest;
    M.nearest_smp = [M.device newSamplerStateWithDescriptor:sd];
}

static int s2_mtl_init_libraries(void) {
    NSError *err = nil;
    MTLCompileOptions *opts = [[MTLCompileOptions alloc] init];
    M.ff_vs_lib = [M.device newLibraryWithSource:kS2RMetalFFVS options:opts error:&err];
    if (!M.ff_vs_lib) {
        s2r_fail_note("Metal: FF VS compile failed: %s", err ? err.localizedDescription.UTF8String : "unknown");
        return 0;
    }
    err = nil;
    M.ff_ps_lib = [M.device newLibraryWithSource:kS2RMetalFFPS options:opts error:&err];
    if (!M.ff_ps_lib) {
        s2r_fail_note("Metal: FF PS compile failed: %s", err ? err.localizedDescription.UTF8String : "unknown");
        return 0;
    }
    err = nil;
    M.util_lib = [M.device newLibraryWithSource:kS2RMetalUtilityMSL options:opts error:&err];
    if (!M.util_lib) {
        s2r_fail_note("Metal: utility library compile failed: %s", err ? err.localizedDescription.UTF8String : "unknown");
        return 0;
    }
    M.blit_vs_fn      = [M.util_lib newFunctionWithName:@"s2r_blit_vs"];
    M.blit_fs_fn      = [M.util_lib newFunctionWithName:@"s2r_blit_fs"];
    M.present_vs_fn   = [M.util_lib newFunctionWithName:@"s2r_present_vs"];
    M.present_fs_fn   = [M.util_lib newFunctionWithName:@"s2r_present_fs"];
    M.clear_vs_fn     = [M.util_lib newFunctionWithName:@"s2r_clear_vs"];
    M.clear_fs_fn     = [M.util_lib newFunctionWithName:@"s2r_clear_fs"];
    M.clear_mrt_fs_fn = [M.util_lib newFunctionWithName:@"s2r_clear_mrt_fs"];
    if (!M.blit_vs_fn || !M.blit_fs_fn || !M.present_vs_fn || !M.present_fs_fn ||
        !M.clear_vs_fn || !M.clear_fs_fn || !M.clear_mrt_fs_fn) {
        s2r_fail_note("Metal: missing utility shader entry point");
        return 0;
    }

    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.vertexFunction = M.present_vs_fn;
    pd.fragmentFunction = M.present_fs_fn;
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    err = nil;
    M.present_pso = [M.device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!M.present_pso) {
        s2r_fail_note("Metal: present PSO failed: %s", err ? err.localizedDescription.UTF8String : "unknown");
        return 0;
    }
    id<MTLFunction> fg_mv_fn = [M.util_lib newFunctionWithName:@"s2r_fg_motion_vec"];
    if (fg_mv_fn) {
        NSError *mvErr = nil;
        M.fg_motion_pso = [M.device newComputePipelineStateWithFunction:fg_mv_fn error:&mvErr];
        if (!M.fg_motion_pso) {
            S2R_LOG("[metal-fg] motion-vector PSO failed: %s", mvErr ? mvErr.localizedDescription.UTF8String : "unknown");
        }
    }
    id<MTLFunction> fg_fn = [M.util_lib newFunctionWithName:@"s2r_fg_interp"];
    if (fg_fn) {
        NSError *fgErr = nil;
        M.fg_pso = [M.device newComputePipelineStateWithFunction:fg_fn error:&fgErr];
        if (!M.fg_pso) {
            S2R_LOG("[metal-fg] compute PSO failed: %s", fgErr ? fgErr.localizedDescription.UTF8String : "unknown");
        } else {
            S2R_LOG("[metal-fg] depth-reprojection Frame Gen ready (mfx_fg_sdk=%d)", S2_MTL_HAS_METALFX_FG_SDK);
        }
    }
    for (int i = 0; i < 4; ++i) {
        MTLDepthStencilDescriptor *dd = [[MTLDepthStencilDescriptor alloc] init];
        dd.depthCompareFunction = MTLCompareFunctionAlways;
        dd.depthWriteEnabled = (i & 1) != 0;
        if (i & 2) {
            MTLStencilDescriptor *st = [[MTLStencilDescriptor alloc] init];
            st.stencilCompareFunction = MTLCompareFunctionAlways;
            st.depthStencilPassOperation = MTLStencilOperationReplace;
            st.writeMask = 0xFF;
            dd.frontFaceStencil = st;
            dd.backFaceStencil = st;
        }
        M.clear_ds_state[i] = [M.device newDepthStencilStateWithDescriptor:dd];
    }
    return 1;
}

/* ----------------------------------------------------------- init / shutdown */
static int mtl_init(s2r_device *d) {
    (void)d;
    @autoreleasepool {
        if (M.initialized) return 1;
        uint32_t serial = 0;
        void *win = void_android_window_current(&serial, 1);
        CAMetalLayer *layer = (__bridge CAMetalLayer *)win;
        if (!layer) {
            s2r_fail_note("Metal: CAMetalLayer unavailable");
            return 0;
        }
        /* Reuse layer.device configured on main thread by ios_metal_view.m
         * to avoid mutating CAMetalLayer properties off the main thread. */
        id<MTLDevice> dev = layer.device;
        if (!dev) {
            dev = MTLCreateSystemDefaultDevice();
            if (!dev) {
                s2r_fail_note("Metal: MTLCreateSystemDefaultDevice returned nil");
                return 0;
            }
            if ([NSThread isMainThread]) {
                layer.device = dev;
                layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
                layer.framebufferOnly = NO;
                layer.maximumDrawableCount = S2_MTL_RING;
            } else {
                S2R_LOG("[metal] warning: CAMetalLayer had no device on main thread; rendering via internal backbuffer");
            }
        }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!q) {
            s2r_fail_note("Metal: newCommandQueue returned nil");
            return 0;
        }
        M.device = dev;
        M.queue = q;
        M.layer = layer;
        M.win_serial = serial;
        M.inflight = dispatch_semaphore_create(S2_MTL_RING);
        M.frame_seq = 1;
        M.cb_serial = 1;
        s2_mtl_reset_enc_state();
        for (uint32_t i = 0; i < S2_MTL_FAST_CACHE; ++i) {
            M.sampler_fast[i] = -1;
            M.ds_fast[i] = -1;
        }
        atomic_store_explicit(&M.completed_frame, 0, memory_order_release);
        atomic_store_explicit(&M.fg_inflight_drawables, 0, memory_order_release);
        M.active_vis_slot = -1;

        for (int i = 0; i < S2_MTL_RING; ++i) {
            M.stream[i] = [dev newBufferWithLength:S2_MTL_STREAM_SLOT_BYTES
                                           options:MTLResourceStorageModeShared];
            if (!M.stream[i]) {
                s2r_fail_note("Metal: failed to allocate streaming ring slot %d", i);
                return 0;
            }
            M.stream_ptr[i] = (uint8_t *)M.stream[i].contents;
        }
        M.vis_buf = [dev newBufferWithLength:(size_t)S2_MTL_VIS_SLOTS * 8u
                                     options:MTLResourceStorageModeShared];
        if (M.vis_buf) memset(M.vis_buf.contents, 0, (size_t)S2_MTL_VIS_SLOTS * 8u);

        const char *cdir = s2r_cache_dir();
        if (cdir && cdir[0]) {
            snprintf(M.archive_path, sizeof M.archive_path, "%s/s2r_metal_pso.archive", cdir);
            if (@available(iOS 14.0, *)) {
                MTLBinaryArchiveDescriptor *ad = [[MTLBinaryArchiveDescriptor alloc] init];
                NSString *nsPath = [NSString stringWithUTF8String:M.archive_path];
                if ([[NSFileManager defaultManager] fileExistsAtPath:nsPath]) {
                    ad.url = [NSURL fileURLWithPath:nsPath];
                }
                NSError *aerr = nil;
                M.archive = [dev newBinaryArchiveWithDescriptor:ad error:&aerr];
                if (!M.archive && ad.url) {
                    ad.url = nil;
                    M.archive = [dev newBinaryArchiveWithDescriptor:ad error:nil];
                }
            }
        }

        s2_mtl_init_dummies();
        if (!s2_mtl_init_libraries()) {
            M.device = nil;
            M.queue = nil;
            M.layer = nil;
            M.inflight = nil;
            return 0;
        }

        int dxt_mask = 0;
#if TARGET_OS_OSX || TARGET_OS_MACCATALYST
        dxt_mask = S2R_DXT_ALL;
#elif defined(__IPHONE_16_4) && __IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_16_4
        if (@available(iOS 16.4, *)) {
            if ([dev supportsBCTextureCompression]) {
                dxt_mask = S2R_DXT_ALL;
            }
        }
#endif
        s2r_set_native_support(dxt_mask, 1, 1);
        M.initialized = 1;
        void_android_window_ack(serial);
        void_android_gpu_strings(dev.name ? dev.name.UTF8String : "Apple GPU", "Metal (Native s2r_metal)");
        S2R_LOG("[metal] initialized on %s (dxt=%s, archive=%s)",
                dev.name ? dev.name.UTF8String : "Apple GPU",
                s2r_dxt_names(dxt_mask),
                M.archive ? "on" : "off");
        return 1;
    }
}

static void mtl_shutdown(s2r_device *d) {
    (void)d;
    @autoreleasepool {
        s2_mtl_commit(1, nil);
        /* Drain all in-flight command buffers before releasing resources. */
        if (M.inflight) {
            for (int i = 0; i < S2_MTL_RING; ++i) {
                dispatch_semaphore_wait(M.inflight, DISPATCH_TIME_FOREVER);
            }
            for (int i = 0; i < S2_MTL_RING; ++i) {
                dispatch_semaphore_signal(M.inflight);
            }
        }
        s2_mtl_archive_save();

        for (uint32_t i = 0; i < S2_MTL_STAGE_BUCKETS; ++i) {
            for (s2_mtl_stage *s = M.stages[i]; s;) {
                s2_mtl_stage *n = s->next;
                if (s->fn_ref) CFRelease(s->fn_ref);
                free(s);
                s = n;
            }
            M.stages[i] = NULL;
        }
        for (uint32_t i = 0; i < S2_MTL_PSO_BUCKETS; ++i) {
            for (s2_mtl_pso *p = M.psos[i]; p;) {
                s2_mtl_pso *n = p->next;
                if (p->pso_ref) CFRelease(p->pso_ref);
                free(p);
                p = n;
            }
            M.psos[i] = NULL;
        }
        M.last_vs_stage = NULL;
        M.last_ps_stage = NULL;
        M.last_pso = NULL;
        for (int i = 0; i < M.sampler_count; ++i) {
            if (M.samplers[i].ref) CFRelease(M.samplers[i].ref);
            M.samplers[i].ref = NULL;
        }
        M.sampler_count = 0;
        for (int i = 0; i < M.ds_count; ++i) {
            if (M.ds_states[i].ref) CFRelease(M.ds_states[i].ref);
            M.ds_states[i].ref = NULL;
        }
        M.ds_count = 0;
        for (uint32_t i = 0; i < S2_MTL_FAST_CACHE; ++i) {
            M.sampler_fast[i] = -1;
            M.ds_fast[i] = -1;
        }
        for (int i = 0; i < S2_MTL_RING; ++i) {
            M.stream[i] = nil;
            M.stream_ptr[i] = NULL;
        }
        for (int i = 0; i < 8; ++i) { M.blit_pso_cache[i] = nil; M.clear_pso_cache[i] = nil; }
        for (int i = 0; i < 4; ++i) M.clear_ds_state[i] = nil;
#if S2_MTL_HAS_METALFX_SDK
        M.scaler = nil;
        M.mfx_out = nil;
        M.scaler_in_w = M.scaler_in_h = M.scaler_out_w = M.scaler_out_h = 0;
#endif
        M.fg_motion_pso = nil;
        M.fg_pso = nil;
        M.fg_prev_tex = nil;
        M.fg_mid_tex = nil;
        M.fg_motion_tex = nil;
        M.fg_depth_out_tex = nil;
        M.fg_depth_snap = nil;
        M.fg_scene_depth_src = nil;
#if S2_MTL_HAS_METALFX_FG_SDK
        M.fg_mfx_interp = nil;
#endif
        M.fg_w = M.fg_h = 0;
        M.fg_fmt = MTLPixelFormatInvalid;
        M.fg_scene_depth_w = M.fg_scene_depth_h = 0;
        M.fg_scene_depth_matched_bb = 0;
        M.fg_scene_depth_valid = 0;
        M.fg_depth_snapped = 0;
        M.fg_has_cam = 0;
        M.fg_has_prev_cam = 0;
        M.fg_has_prev = 0;
        M.fg_logged_path = 0;
        M.fg_last_ns = 0;
        atomic_store_explicit(&M.fg_inflight_drawables, 0, memory_order_release);
        M.feedback_tex = nil;
        M.feedback_img = NULL;
        M.vis_buf = nil;
        M.dummy_2d = M.dummy_cube = M.dummy_3d = M.gamma_lut_tex = nil;
        M.linear_smp = M.nearest_smp = nil;
        M.present_pso = nil;
        M.blit_vs_fn = M.blit_fs_fn = M.present_vs_fn = M.present_fs_fn = nil;
        M.clear_vs_fn = M.clear_fs_fn = M.clear_mrt_fs_fn = nil;
        M.ff_vs_lib = M.ff_ps_lib = M.util_lib = nil;
        M.archive = nil;
        M.layer = nil;
        M.queue = nil;
        M.device = nil;
        M.inflight = nil;
        M.initialized = 0;
    }
}

/* ----------------------------------------------------------- images */
static int mtl_image_create(s2r_device *d, s2r_image *img) {
    (void)d;
    if (!M.device || !img || img->width == 0 || img->height == 0) return 0;
    @autoreleasepool {
        MTLPixelFormat fmt = s2_mtl_pixel_format(img->gpu);
        if (fmt == MTLPixelFormatInvalid) return 0;
        int compressed = s2_mtl_is_compressed(img->gpu);

        MTLTextureDescriptor *desc = [[MTLTextureDescriptor alloc] init];
        desc.pixelFormat = fmt;
        desc.width = img->width;
        desc.height = img->height;
        desc.mipmapLevelCount = img->levels > 0 ? img->levels : 1;
        desc.sampleCount = (!compressed && (img->samples == 2 || img->samples == 4)) ? img->samples : 1;

        if (img->kind == S2R_TEX_CUBE) {
            desc.textureType = MTLTextureTypeCube;
            desc.depth = 1;
        } else if (img->kind == S2R_TEX_3D) {
            desc.textureType = MTLTextureType3D;
            desc.depth = img->depth > 0 ? img->depth : 1;
        } else {
            desc.textureType = desc.sampleCount > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
            desc.depth = 1;
        }

        MTLTextureUsage usage = MTLTextureUsageShaderRead;
        if (!compressed && (img->render_target || img->depth_stencil)) {
            usage |= MTLTextureUsageRenderTarget;
        }
        desc.usage = usage;
        desc.storageMode = (img->depth_stencil || desc.sampleCount > 1)
                               ? MTLStorageModePrivate
                               : MTLStorageModeShared;

        id<MTLTexture> tex = [M.device newTextureWithDescriptor:desc];
        if (!tex) return 0;

        int is_ident = (img->swizzle[0] == S2R_SW_R && img->swizzle[1] == S2R_SW_G &&
                        img->swizzle[2] == S2R_SW_B && img->swizzle[3] == S2R_SW_A);
        id<MTLTexture> sample_tex = tex;
        CFTypeRef sample_ref = NULL;
        if (!is_ident && !img->depth_stencil && desc.sampleCount == 1) {
            if (@available(iOS 13.0, *)) {
                MTLTextureSwizzleChannels sw = MTLTextureSwizzleChannelsMake(
                    s2_mtl_sw(img->swizzle[0]), s2_mtl_sw(img->swizzle[1]),
                    s2_mtl_sw(img->swizzle[2]), s2_mtl_sw(img->swizzle[3]));
                NSRange lvls = NSMakeRange(0, desc.mipmapLevelCount);
                NSRange sls = NSMakeRange(0, img->kind == S2R_TEX_CUBE ? 6 : 1);
                id<MTLTexture> view = [tex newTextureViewWithPixelFormat:fmt
                                                             textureType:desc.textureType
                                                                  levels:lvls
                                                                  slices:sls
                                                                 swizzle:sw];
                if (view) {
                    sample_ref = CFBridgingRetain(view);
                    sample_tex = (__bridge id<MTLTexture>)sample_ref;
                }
            }
        }

        s2_mtl_tex *mt = (s2_mtl_tex *)calloc(1, sizeof *mt);
        if (!mt) {
            if (sample_ref) CFRelease(sample_ref);
            return 0;
        }
        mt->tex_ref = CFBridgingRetain(tex);
        mt->tex = (__bridge id<MTLTexture>)mt->tex_ref;
        mt->sample_ref = sample_ref;
        mt->sample_tex = sample_tex;
        mt->format = fmt;
        mt->width = img->width;
        mt->height = img->height;
        mt->depth = (uint32_t)desc.depth;
        mt->levels = (uint32_t)desc.mipmapLevelCount;
        mt->layers = img->kind == S2R_TEX_CUBE ? 6 : 1;
        mt->kind = img->kind;
        mt->compressed = compressed;
        mt->depth_fmt = img->depth_stencil;
        mt->has_stencil = img->has_stencil;
        mt->samples = (uint32_t)desc.sampleCount;
        img->backend = mt;
        return 1;
    }
}

static void mtl_image_destroy(s2r_device *d, s2r_image *img) {
    (void)d;
    if (!img || !img->backend) return;
    s2_mtl_tex *mt = (s2_mtl_tex *)img->backend;
    if (M.enc) {
        int hit_rt = 0;
        for (int i = 0; i < 4; ++i) if (M.enc_pass.color[i] == mt->tex) { hit_rt = 1; break; }
        if (!hit_rt && M.enc_pass.depth == mt->tex) hit_rt = 1;
        if (hit_rt) s2_mtl_end_encoder();
        else s2_mtl_reset_enc_state();
    }
    if (M.feedback_img == img) { M.feedback_img = NULL; M.feedback_serial = 0; }
    if (mt->sample_ref) {
        CFRelease(mt->sample_ref);
        mt->sample_ref = NULL;
    }
    mt->sample_tex = nil;
    if (mt->tex_ref) {
        CFRelease(mt->tex_ref);
        mt->tex_ref = NULL;
    }
    mt->tex = nil;
    free(mt);
    img->backend = NULL;
}

static void mtl_image_upload(s2r_device *d, s2r_image *img, uint32_t face, uint32_t level,
                             uint32_t x, uint32_t y, uint32_t w, uint32_t h, uint32_t depth,
                             const void *data, uint32_t pitch, uint32_t slice) {
    (void)d;
    if (!img || !img->backend || !data || w == 0 || h == 0) return;
    s2_mtl_tex *mt = (s2_mtl_tex *)img->backend;
    if (!mt->tex || mt->tex.storageMode == MTLStorageModePrivate) return;
    if (level >= mt->levels) return;
    if (img->kind == S2R_TEX_CUBE && face >= 6) return;
    /* Only end active TBDR render pass if this texture was already referenced in the current command buffer. */
    if (M.enc) {
        int used_in_cb = (mt->last_cb_serial != 0 && mt->last_cb_serial == M.cb_serial);
        if (!used_in_cb) {
            for (int i = 0; i < 4; ++i) if (M.enc_pass.color[i] == mt->tex) { used_in_cb = 1; break; }
            if (!used_in_cb && M.enc_pass.depth == mt->tex) used_in_cb = 1;
        }
        if (used_in_cb) s2_mtl_end_encoder();
    }
    MTLRegion region = MTLRegionMake3D(x, y, 0, w, h, img->kind == S2R_TEX_3D ? (depth ? depth : 1) : 1);
    NSUInteger sliceIdx = (img->kind == S2R_TEX_CUBE) ? face : 0;
    [mt->tex replaceRegion:region mipmapLevel:level slice:sliceIdx withBytes:data bytesPerRow:pitch bytesPerImage:slice];
    mt->write_serial++;
}

static void mtl_image_mips(s2r_device *d, s2r_image *img) {
    (void)d;
    if (!img || !img->backend || img->levels <= 1) return;
    s2_mtl_tex *mt = (s2_mtl_tex *)img->backend;
    if (!mt->tex || mt->compressed || mt->depth_fmt || mt->samples > 1) return;
    if (!s2_mtl_mip_gen_supported(mt->format)) return;
    @autoreleasepool {
        s2_mtl_end_encoder();
        id<MTLCommandBuffer> cb = s2_mtl_cmd();
        id<MTLBlitCommandEncoder> be = cb ? [cb blitCommandEncoder] : nil;
        if (be) {
            [be generateMipmapsForTexture:mt->tex];
            [be endEncoding];
            mt->write_serial++;
        }
    }
}

static int mtl_image_read(s2r_device *d, s2r_image *img, uint32_t face, uint32_t level,
                          const uint32_t *rect, void *out, uint32_t pitch) {
    (void)d;
    if (!img || !img->backend || !out || !pitch) return 0;
    s2_mtl_tex *mt = (s2_mtl_tex *)img->backend;
    if (!mt->tex || mt->compressed || mt->depth_fmt || mt->samples > 1) return 0;
    if (level >= mt->levels) return 0;
    uint32_t lw = 0, lh = 0, ld = 0;
    s2r_level_size(img, level, &lw, &lh, &ld);
    uint32_t x0 = rect ? rect[0] : 0;
    uint32_t y0 = rect ? rect[1] : 0;
    uint32_t x1 = rect ? rect[2] : lw;
    uint32_t y1 = rect ? rect[3] : lh;
    if (x1 <= x0 || y1 <= y0 || x1 > lw || y1 > lh) return 0;
    uint32_t w = x1 - x0, h = y1 - y0;
    uint32_t bpp = s2r_gpu_texel_bytes(img->gpu);
    if (!bpp || (uint64_t)w * bpp > pitch) return 0;
    NSUInteger sliceIdx = (img->kind == S2R_TEX_CUBE) ? face : 0;
    if (img->kind == S2R_TEX_CUBE && sliceIdx >= 6) return 0;

    @autoreleasepool {
        if (mt->tex.storageMode == MTLStorageModePrivate) {
            size_t total = (size_t)pitch * h;
            id<MTLBuffer> stage = [M.device newBufferWithLength:total options:MTLResourceStorageModeShared];
            if (!stage) return 0;
            s2_mtl_end_encoder();
            id<MTLCommandBuffer> cb = s2_mtl_cmd();
            id<MTLBlitCommandEncoder> be = cb ? [cb blitCommandEncoder] : nil;
            if (!be) return 0;
            [be copyFromTexture:mt->tex
                    sourceSlice:sliceIdx
                    sourceLevel:level
                   sourceOrigin:MTLOriginMake(x0, y0, 0)
                     sourceSize:MTLSizeMake(w, h, 1)
                       toBuffer:stage
              destinationOffset:0
         destinationBytesPerRow:pitch
       destinationBytesPerImage:total];
            [be endEncoding];
            s2_mtl_commit(1, nil);
            memcpy(out, stage.contents, total);
            return 1;
        }
        /* Synchronize GPU before CPU readback (eliminates thumbnail readback race). */
        s2_mtl_commit(1, nil);
        MTLRegion region = MTLRegionMake2D(x0, y0, w, h);
        [mt->tex getBytes:out bytesPerRow:pitch bytesPerImage:(NSUInteger)pitch * h fromRegion:region mipmapLevel:level slice:sliceIdx];
        return 1;
    }
}

/* ----------------------------------------------------------- buffers */
static void *mtl_buffer_create(s2r_device *d, s2r_buffer *b) {
    (void)d;
    if (!M.device || !b || b->size == 0) return NULL;
    @autoreleasepool {
        id<MTLBuffer> buf = [M.device newBufferWithLength:b->size options:MTLResourceStorageModeShared];
        if (!buf) return NULL;
        s2_mtl_buf *mb = (s2_mtl_buf *)calloc(1, sizeof *mb);
        if (!mb) return NULL;
        mb->buf_ref = CFBridgingRetain(buf);
        mb->buf = (__bridge id<MTLBuffer>)mb->buf_ref;
        mb->size = b->size;
        return mb;
    }
}

static void s2_mtl_buf_rotate(s2_mtl_buf *mb, int copy_old) {
    uint64_t done = atomic_load_explicit(&M.completed_frame, memory_order_acquire);
    id<MTLBuffer> next = nil;
    CFTypeRef next_ref = NULL;
    for (int i = 0; i < S2_MTL_BUF_SLOTS; ++i) {
        uint32_t idx = (mb->spare_idx + (uint32_t)i) % S2_MTL_BUF_SLOTS;
        if (mb->spare[idx].ref && mb->spare[idx].used_frame <= done) {
            next_ref = mb->spare[idx].ref;
            next = (__bridge id<MTLBuffer>)next_ref;
            mb->spare[idx].ref = NULL;
            mb->spare[idx].used_frame = 0;
            mb->spare_idx = (idx + 1u) % S2_MTL_BUF_SLOTS;
            break;
        }
    }
    if (!next) {
        next = [M.device newBufferWithLength:mb->size options:MTLResourceStorageModeShared];
        if (!next) return;
        next_ref = CFBridgingRetain(next);
    }
    if (copy_old && mb->buf && mb->size) {
        memcpy(next.contents, mb->buf.contents, mb->size);
    }
    /* Park retired buffer in spare ring (released immediately if all slots busy). */
    CFTypeRef old_ref = mb->buf_ref;
    uint64_t old_used = mb->last_used_frame;
    int parked = 0;
    for (int i = 0; i < S2_MTL_BUF_SLOTS; ++i) {
        if (!mb->spare[i].ref) {
            mb->spare[i].ref = old_ref;
            mb->spare[i].used_frame = old_used;
            parked = 1;
            break;
        }
    }
    if (!parked && old_ref) CFRelease(old_ref);
    mb->buf_ref = next_ref;
    mb->buf = (__bridge id<MTLBuffer>)next_ref;
    mb->last_used_frame = 0;
}

static void mtl_buffer_write(s2r_device *d, s2r_buffer *b, uint32_t offset, uint32_t size,
                             const void *data, int mode) {
    (void)d;
    if (!b || !b->backend || !data || size == 0) return;
    s2_mtl_buf *mb = (s2_mtl_buf *)b->backend;
    if (!mb->buf || size > mb->size || offset > mb->size - size) return;
    uint64_t done = atomic_load_explicit(&M.completed_frame, memory_order_acquire);
    int in_flight = (mb->last_used_frame > done);
    if (in_flight && (mode == S2R_WRITE_DISCARD || mode == S2R_WRITE_PLAIN)) {
        @autoreleasepool {
            s2_mtl_buf_rotate(mb, (mode == S2R_WRITE_PLAIN) && (offset != 0 || size != mb->size));
        }
    }
    memcpy((uint8_t *)mb->buf.contents + offset, data, size);
}

static void mtl_buffer_destroy(s2r_device *d, s2r_buffer *b) {
    (void)d;
    if (!b || !b->backend) return;
    if (M.enc) s2_mtl_reset_enc_state();
    s2_mtl_buf *mb = (s2_mtl_buf *)b->backend;
    for (int i = 0; i < S2_MTL_BUF_SLOTS; ++i) {
        if (mb->spare[i].ref) {
            CFRelease(mb->spare[i].ref);
            mb->spare[i].ref = NULL;
        }
    }
    if (mb->buf_ref) {
        CFRelease(mb->buf_ref);
        mb->buf_ref = NULL;
    }
    mb->buf = nil;
    free(mb);
    b->backend = NULL;
}

/* ----------------------------------------------------------- render pass */
static int s2_mtl_build_pass_key(s2r_device *d, s2_mtl_pass_key *k) {
    memset(k, 0, sizeof *k);
    s2r_target c[4], z;
    int n = s2r_targets(d, c, &z);
    for (int i = 0; i < 4; ++i) {
        if (!c[i].img || !c[i].img->backend) continue;
        s2_mtl_tex *mt = (s2_mtl_tex *)c[i].img->backend;
        if (!mt->tex || mt->compressed || mt->depth_fmt) continue;
        k->color[i] = mt->tex;
        k->c_level[i] = c[i].level;
        k->c_slice[i] = mt->kind == S2R_TEX_CUBE ? c[i].face : 0;
        mt->last_cb_serial = M.cb_serial;
        if (!k->width) {
            uint32_t lw, lh;
            s2r_level_size(c[i].img, c[i].level, &lw, &lh, NULL);
            k->width = lw; k->height = lh;
            k->samples = mt->samples;
        }
        k->color_count = (uint32_t)(i + 1);
    }
    if (z.img && z.img->backend) {
        s2_mtl_tex *mz = (s2_mtl_tex *)z.img->backend;
        if (mz->tex && mz->depth_fmt) {
            k->depth = mz->tex;
            k->d_level = z.level;
            k->d_slice = mz->kind == S2R_TEX_CUBE ? z.face : 0;
            mz->last_cb_serial = M.cb_serial;
            k->has_depth = 1;
            k->has_stencil = mz->has_stencil;
            if (!k->width) {
                uint32_t lw, lh;
                s2r_level_size(z.img, z.level, &lw, &lh, NULL);
                k->width = lw; k->height = lh;
                k->samples = mz->samples;
            }
        }
    }
    return (n > 0 && k->color_count > 0) || k->has_depth;
}

static __unsafe_unretained id<MTLRenderCommandEncoder> s2_mtl_begin_pass(const s2_mtl_pass_key *k,
                                                                        uint32_t clear_flags,
                                                                        uint32_t clear_color,
                                                                        float clear_z,
                                                                        uint32_t clear_stencil) {
    if (M.enc && !clear_flags && !memcmp(&M.enc_pass, k, sizeof *k)) {
        if (M.active_vis_slot < 0 || M.enc_has_vis) {
            return M.enc;
        }
    }
    @autoreleasepool {
        s2_mtl_end_encoder();
        id<MTLCommandBuffer> cb = s2_mtl_cmd();
        if (!cb) return nil;

        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        double cr = (double)((clear_color >> 16) & 255u) / 255.0;
        double cg = (double)((clear_color >> 8) & 255u) / 255.0;
        double cb_c = (double)(clear_color & 255u) / 255.0;
        double ca = (double)(clear_color >> 24) / 255.0;
        for (uint32_t i = 0; i < k->color_count && i < 4; ++i) {
            if (!k->color[i]) continue;
            MTLRenderPassColorAttachmentDescriptor *ca_d = rpd.colorAttachments[i];
            ca_d.texture = k->color[i];
            ca_d.level = k->c_level[i];
            ca_d.slice = k->c_slice[i];
            if (clear_flags & 1u) {
                ca_d.loadAction = MTLLoadActionClear;
                ca_d.clearColor = MTLClearColorMake(cr, cg, cb_c, ca);
            } else {
                ca_d.loadAction = MTLLoadActionLoad;
            }
            ca_d.storeAction = MTLStoreActionStore;
        }
        if (k->has_depth && k->depth) {
            rpd.depthAttachment.texture = k->depth;
            rpd.depthAttachment.level = k->d_level;
            rpd.depthAttachment.slice = k->d_slice;
            if (clear_flags & 2u) {
                rpd.depthAttachment.loadAction = MTLLoadActionClear;
                rpd.depthAttachment.clearDepth = (double)clear_z;
            } else {
                rpd.depthAttachment.loadAction = MTLLoadActionLoad;
            }
            rpd.depthAttachment.storeAction = MTLStoreActionStore;
            if (k->has_stencil) {
                rpd.stencilAttachment.texture = k->depth;
                rpd.stencilAttachment.level = k->d_level;
                rpd.stencilAttachment.slice = k->d_slice;
                if (clear_flags & 4u) {
                    rpd.stencilAttachment.loadAction = MTLLoadActionClear;
                    rpd.stencilAttachment.clearStencil = clear_stencil & 0xFFu;
                } else {
                    rpd.stencilAttachment.loadAction = MTLLoadActionLoad;
                }
                rpd.stencilAttachment.storeAction = MTLStoreActionStore;
            }
        }
        /* Only attach visibilityResultBuffer when an occlusion query is actively counting. */
        if (M.vis_buf && M.active_vis_slot >= 0) {
            rpd.visibilityResultBuffer = M.vis_buf;
            M.enc_has_vis = 1;
        }
        M.enc = [cb renderCommandEncoderWithDescriptor:rpd];
        if (M.enc) {
            M.enc_pass = *k;
            s2_mtl_reset_enc_state();
        }
    }
    return M.enc;
}

/* ----------------------------------------------------------- clear / fill */
typedef struct s2_clear_params {
    float rect[4];
    float color[4];
    float zpad[4];
} s2_clear_params;

static id<MTLRenderPipelineState> s2_mtl_clear_pso(const s2_mtl_pass_key *k, int write_color) {
    uint64_t key = (uint64_t)(k->color_count & 7u) | ((uint64_t)(write_color ? 1 : 0) << 3) |
                   ((uint64_t)(k->samples & 7u) << 4) |
                   ((uint64_t)(k->has_depth ? (uint32_t)k->depth.pixelFormat : 0u) << 8) |
                   ((uint64_t)(k->color[0] ? (uint32_t)k->color[0].pixelFormat : 0u) << 32);
    for (uint32_t i = 0; i < M.clear_pso_count; ++i) {
        if (M.clear_pso_key[i] == key) return M.clear_pso_cache[i];
    }
    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.vertexFunction = M.clear_vs_fn;
    pd.fragmentFunction = (k->color_count > 1) ? M.clear_mrt_fs_fn : M.clear_fs_fn;
    pd.sampleCount = k->samples > 0 ? k->samples : 1;
    for (uint32_t i = 0; i < k->color_count && i < 4; ++i) {
        if (!k->color[i]) continue;
        pd.colorAttachments[i].pixelFormat = k->color[i].pixelFormat;
        pd.colorAttachments[i].writeMask = write_color ? MTLColorWriteMaskAll : MTLColorWriteMaskNone;
    }
    if (k->has_depth && k->depth) {
        pd.depthAttachmentPixelFormat = k->depth.pixelFormat;
        if (k->has_stencil) pd.stencilAttachmentPixelFormat = k->depth.pixelFormat;
    }
    NSError *err = nil;
    id<MTLRenderPipelineState> pso = [M.device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (pso && M.clear_pso_count < 8) {
        M.clear_pso_key[M.clear_pso_count] = key;
        M.clear_pso_cache[M.clear_pso_count] = pso;
        M.clear_pso_count++;
    }
    return pso;
}

static void s2_mtl_clear_rects(const s2_mtl_pass_key *k, uint32_t flags, const int32_t *rects,
                               uint32_t count, uint32_t color, float z, uint32_t stencil) {
    if (!k->color_count) flags &= ~1u;
    if (!k->has_depth) flags &= ~2u;
    if (!k->has_stencil) flags &= ~4u;
    if (!flags || !count) return;

    /* Fast path: single full-target clear uses MTLLoadActionClear. */
    if (count == 1 && rects[0] <= 0 && rects[1] <= 0 &&
        rects[2] >= (int32_t)k->width && rects[3] >= (int32_t)k->height) {
        s2_mtl_begin_pass(k, flags, color, z, stencil);
        return;
    }

    id<MTLRenderCommandEncoder> enc = s2_mtl_begin_pass(k, 0, 0, 1.0f, 0);
    if (!enc) return;
    id<MTLRenderPipelineState> pso = s2_mtl_clear_pso(k, (flags & 1u) != 0);
    if (!pso) return;
    [enc setRenderPipelineState:pso];
    int ds_idx = ((flags & 2u) ? 1 : 0) | ((flags & 4u) ? 2 : 0);
    [enc setDepthStencilState:M.clear_ds_state[ds_idx]];
    [enc setStencilReferenceValue:stencil & 0xFFu];
    [enc setCullMode:MTLCullModeNone];
    MTLViewport vp = { 0.0, 0.0, (double)k->width, (double)k->height, 0.0, 1.0 };
    [enc setViewport:vp];
    MTLScissorRect sc = { 0, 0, k->width, k->height };
    [enc setScissorRect:sc];

    float inv_w = k->width ? 1.0f / (float)k->width : 0.0f;
    float inv_h = k->height ? 1.0f / (float)k->height : 0.0f;
    float cz = z < 0.0f ? 0.0f : (z > 1.0f ? 1.0f : z);
    for (uint32_t i = 0; i < count; ++i) {
        int32_t x0 = rects[4 * i], y0 = rects[4 * i + 1], x1 = rects[4 * i + 2], y1 = rects[4 * i + 3];
        if (x0 < 0) x0 = 0;
        if (y0 < 0) y0 = 0;
        if (x1 > (int32_t)k->width) x1 = (int32_t)k->width;
        if (y1 > (int32_t)k->height) y1 = (int32_t)k->height;
        if (x1 <= x0 || y1 <= y0) continue;
        s2_clear_params p;
        p.rect[0] = (float)x0 * inv_w; p.rect[1] = (float)y0 * inv_h;
        p.rect[2] = (float)x1 * inv_w; p.rect[3] = (float)y1 * inv_h;
        p.color[0] = (float)((color >> 16) & 255u) / 255.0f;
        p.color[1] = (float)((color >> 8) & 255u) / 255.0f;
        p.color[2] = (float)(color & 255u) / 255.0f;
        p.color[3] = (float)(color >> 24) / 255.0f;
        p.zpad[0] = cz; p.zpad[1] = p.zpad[2] = p.zpad[3] = 0.0f;
        [enc setVertexBytes:&p length:sizeof p atIndex:0];
        [enc setFragmentBytes:&p length:sizeof p atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    }
    s2_mtl_reset_enc_state();
}

static void s2_mtl_snapshot_scene_depth(void) {
    id<MTLTexture> src = M.fg_scene_depth_src;
    if (!src || !M.device || src.textureType != MTLTextureType2D || src.sampleCount != 1) return;
    if (!M.fg_depth_snap || M.fg_depth_snap.width != src.width ||
        M.fg_depth_snap.height != src.height || M.fg_depth_snap.pixelFormat != src.pixelFormat) {
        MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat
                                                                                      width:src.width
                                                                                     height:src.height
                                                                                  mipmapped:NO];
        dd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        dd.storageMode = MTLStorageModePrivate;
        M.fg_depth_snap = [M.device newTextureWithDescriptor:dd];
        if (!M.fg_depth_snap) return;
    }
    s2_mtl_end_encoder();
    id<MTLCommandBuffer> cb = s2_mtl_cmd();
    if (!cb) return;
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    if (!be) return;
    [be copyFromTexture:src sourceSlice:0 sourceLevel:0
           sourceOrigin:MTLOriginMake(0, 0, 0)
             sourceSize:MTLSizeMake(src.width, src.height, 1)
              toTexture:M.fg_depth_snap destinationSlice:0 destinationLevel:0
      destinationOrigin:MTLOriginMake(0, 0, 0)];
    [be endEncoding];
    M.fg_depth_snapped = 1;
}

static int s2_fg_is_perspective(const float *m) {
    if (!m) return 0;
    if (!isfinite(m[0]) || !isfinite(m[5]) || !isfinite(m[10]) || !isfinite(m[11]) ||
        !isfinite(m[14]) || !isfinite(m[15])) return 0;
    return (fabsf(m[11]) > 0.5f && fabsf(m[15]) < 0.05f && fabsf(m[0]) > 0.01f && fabsf(m[5]) > 0.01f);
}

static void mtl_clear(s2r_device *d, uint32_t count, const int32_t *rects, uint32_t flags,
                      uint32_t color, float z, uint32_t stencil) {
    @autoreleasepool {
        s2_mtl_pass_key k;
        if (!s2_mtl_build_pass_key(d, &k)) return;
        const d3d_state *ds = &d->dev->st;
        int32_t x0 = (int32_t)ds->viewport[0], y0 = (int32_t)ds->viewport[1];
        int32_t x1 = x0 + (int32_t)ds->viewport[2], y1 = y0 + (int32_t)ds->viewport[3];
        if (ds->rs[174]) {
            int32_t sl = (int32_t)ds->scissor[0], st = (int32_t)ds->scissor[1];
            int32_t sr = sl + (int32_t)ds->scissor[2], sb = st + (int32_t)ds->scissor[3];
            if (sl > x0) x0 = sl;
            if (st > y0) y0 = st;
            if (sr < x1) x1 = sr;
            if (sb < y1) y1 = sb;
        }
        int32_t clipped[64 * 4];
        uint32_t n = 0;
        if (!count) {
            clipped[0] = x0; clipped[1] = y0; clipped[2] = x1; clipped[3] = y1;
            n = 1;
        } else {
            for (uint32_t i = 0; i < count && i < 64; ++i) {
                int32_t a = rects[4 * i] > x0 ? rects[4 * i] : x0;
                int32_t b = rects[4 * i + 1] > y0 ? rects[4 * i + 1] : y0;
                int32_t c = rects[4 * i + 2] < x1 ? rects[4 * i + 2] : x1;
                int32_t e = rects[4 * i + 3] < y1 ? rects[4 * i + 3] : y1;
                if (c <= a || e <= b) continue;
                clipped[4 * n] = a; clipped[4 * n + 1] = b; clipped[4 * n + 2] = c; clipped[4 * n + 3] = e;
                ++n;
            }
        }
        s2r_target ct[4], zt;
        s2r_targets(d, ct, &zt);
        float scale = ct[0].img ? s2r_scale_of(ct[0].img) : (zt.img ? s2r_scale_of(zt.img) : 1.0f);
        for (uint32_t i = 0; i < 4 * n; ++i) clipped[i] = s2r_scaled(clipped[i], scale);
        if (n && (flags & 2u) && s2_ios_framegen_active() && M.fg_scene_depth_valid &&
            !M.fg_depth_snapped && k.has_depth && k.depth == M.fg_scene_depth_src) {
            s2_mtl_snapshot_scene_depth();
        }
        s2_mtl_clear_rects(&k, flags, clipped, n, color, z, stencil);
        if (n && (flags & 1u) && ct[0].img && ct[0].img->backend) {
            ((s2_mtl_tex *)ct[0].img->backend)->write_serial++;
        }
    }
}

static void mtl_fill(s2r_device *d, const s2r_target *dst, const uint32_t *rect, uint32_t color) {
    (void)d;
    if (!dst || !dst->img || !dst->img->backend || !rect) return;
    s2_mtl_tex *mt = (s2_mtl_tex *)dst->img->backend;
    if (!mt->tex || mt->compressed || mt->depth_fmt) return;
    @autoreleasepool {
        uint32_t lw, lh;
        s2r_level_size(dst->img, dst->level, &lw, &lh, NULL);
        s2_mtl_pass_key k;
        memset(&k, 0, sizeof k);
        k.color[0] = mt->tex;
        k.c_level[0] = dst->level;
        k.c_slice[0] = mt->kind == S2R_TEX_CUBE ? dst->face : 0;
        k.width = lw; k.height = lh;
        k.color_count = 1;
        k.samples = mt->samples;
        float sc = s2r_scale_of(dst->img);
        int32_t r[4] = {
            s2r_scaled((int32_t)rect[0], sc), s2r_scaled((int32_t)rect[1], sc),
            s2r_scaled((int32_t)rect[2], sc), s2r_scaled((int32_t)rect[3], sc)
        };
        s2_mtl_clear_rects(&k, 1u, r, 1u, color, 1.0f, 0u);
        mt->write_serial++;
    }
}

/* ----------------------------------------------------------- blit / stretch */
static id<MTLRenderPipelineState> s2_mtl_blit_pso(MTLPixelFormat dst_fmt) {
    for (uint32_t i = 0; i < M.blit_pso_count; ++i) {
        if (M.blit_pso_fmt[i] == dst_fmt) return M.blit_pso_cache[i];
    }
    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.vertexFunction = M.blit_vs_fn;
    pd.fragmentFunction = M.blit_fs_fn;
    pd.colorAttachments[0].pixelFormat = dst_fmt;
    NSError *err = nil;
    id<MTLRenderPipelineState> pso = [M.device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (pso && M.blit_pso_count < 8) {
        M.blit_pso_fmt[M.blit_pso_count] = dst_fmt;
        M.blit_pso_cache[M.blit_pso_count] = pso;
        M.blit_pso_count++;
    }
    return pso;
}

static int mtl_blit(s2r_device *d, const s2r_target *src, const uint32_t *sr,
                    const s2r_target *dst, const uint32_t *dr, int linear) {
    (void)d;
    if (!src || !src->img || !src->img->backend || !dst || !dst->img || !dst->img->backend) return 0;
    s2_mtl_tex *ms = (s2_mtl_tex *)src->img->backend;
    s2_mtl_tex *md = (s2_mtl_tex *)dst->img->backend;
    if (!ms->tex || !md->tex || ms->compressed || md->compressed || ms->depth_fmt != md->depth_fmt) return 0;

    uint32_t sw_max, sh_max, dw_max, dh_max;
    s2r_level_size(src->img, src->level, &sw_max, &sh_max, NULL);
    s2r_level_size(dst->img, dst->level, &dw_max, &dh_max, NULL);

    float ks = s2r_scale_of(src->img), kd = s2r_scale_of(dst->img);
    int32_t sx0 = sr ? s2r_scaled((int32_t)sr[0], ks) : 0;
    int32_t sy0 = sr ? s2r_scaled((int32_t)sr[1], ks) : 0;
    int32_t sx1 = sr ? s2r_scaled((int32_t)sr[2], ks) : (int32_t)sw_max;
    int32_t sy1 = sr ? s2r_scaled((int32_t)sr[3], ks) : (int32_t)sh_max;
    int32_t dx0 = dr ? s2r_scaled((int32_t)dr[0], kd) : 0;
    int32_t dy0 = dr ? s2r_scaled((int32_t)dr[1], kd) : 0;
    int32_t dx1 = dr ? s2r_scaled((int32_t)dr[2], kd) : (int32_t)dw_max;
    int32_t dy1 = dr ? s2r_scaled((int32_t)dr[3], kd) : (int32_t)dh_max;

    if (sx0 < 0 || sy0 < 0 || sx1 <= sx0 || sy1 <= sy0 || sx1 > (int32_t)sw_max || sy1 > (int32_t)sh_max) return 0;
    if (dx0 < 0 || dy0 < 0 || dx1 <= dx0 || dy1 <= dy0 || dx1 > (int32_t)dw_max || dy1 > (int32_t)dh_max) return 0;

    uint32_t sw = (uint32_t)(sx1 - sx0), sh = (uint32_t)(sy1 - sy0);
    uint32_t dw = (uint32_t)(dx1 - dx0), dh = (uint32_t)(dy1 - dy0);
    NSUInteger sslice = ms->kind == S2R_TEX_CUBE ? src->face : 0;
    NSUInteger dslice = md->kind == S2R_TEX_CUBE ? dst->face : 0;
    int same_surf = (ms->tex == md->tex && src->level == dst->level && sslice == dslice);
    int overlap = same_surf && sx0 < dx1 && dx0 < sx1 && sy0 < dy1 && dy0 < sy1;
    if (same_surf && sx0 == dx0 && sy0 == dy0 && sx1 == dx1 && sy1 == dy1) return 1;

    @autoreleasepool {
        s2_mtl_end_encoder();
        id<MTLCommandBuffer> cb = s2_mtl_cmd();
        if (!cb) return 0;

        /* Fast path: exact 1:1 copy with matching format and no overlap. */
        ms->last_cb_serial = M.cb_serial;
        md->last_cb_serial = M.cb_serial;
        if (sw == dw && sh == dh && ms->format == md->format && !overlap && ms->samples == md->samples) {
            id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
            if (!be) return 0;
            [be copyFromTexture:ms->tex
                    sourceSlice:sslice
                    sourceLevel:src->level
                   sourceOrigin:MTLOriginMake((NSUInteger)sx0, (NSUInteger)sy0, 0)
                     sourceSize:MTLSizeMake(sw, sh, 1)
                      toTexture:md->tex
               destinationSlice:dslice
               destinationLevel:dst->level
              destinationOrigin:MTLOriginMake((NSUInteger)dx0, (NSUInteger)dy0, 0)];
            [be endEncoding];
            md->write_serial++;
            return 1;
        }

        /* Depth stretch/overlap is unsupported via color shader blit. */
        if (ms->depth_fmt || md->depth_fmt || ms->samples > 1 || md->samples > 1) return 0;

        id<MTLTexture> sample_src = ms->tex;
        int32_t ux0 = sx0, uy0 = sy0, ux1 = sx1, uy1 = sy1;
        uint32_t uw = sw_max, uh = sh_max;
        if (same_surf) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:ms->format
                                                                                          width:sw height:sh mipmapped:NO];
            td.usage = MTLTextureUsageShaderRead;
            td.storageMode = MTLStorageModePrivate;
            id<MTLTexture> tmp = [M.device newTextureWithDescriptor:td];
            if (!tmp) return 0;
            id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
            if (!be) return 0;
            [be copyFromTexture:ms->tex sourceSlice:sslice sourceLevel:src->level
                   sourceOrigin:MTLOriginMake((NSUInteger)sx0, (NSUInteger)sy0, 0)
                     sourceSize:MTLSizeMake(sw, sh, 1)
                      toTexture:tmp destinationSlice:0 destinationLevel:0
              destinationOrigin:MTLOriginMake(0, 0, 0)];
            [be endEncoding];
            sample_src = tmp;
            ux0 = 0; uy0 = 0; ux1 = (int32_t)sw; uy1 = (int32_t)sh;
            uw = sw; uh = sh;
        }

        id<MTLRenderPipelineState> pso = s2_mtl_blit_pso(md->format);
        if (!pso) return 0;
        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture = md->tex;
        rpd.colorAttachments[0].level = dst->level;
        rpd.colorAttachments[0].slice = dslice;
        rpd.colorAttachments[0].loadAction = (dx0 == 0 && dy0 == 0 && dw == dw_max && dh == dh_max)
                                                 ? MTLLoadActionDontCare : MTLLoadActionLoad;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
        if (!enc) return 0;
        struct { float src_rect[4]; float inv_src[4]; } bp = {
            { (float)ux0, (float)uy0, (float)ux1, (float)uy1 },
            { 1.0f / (float)uw, 1.0f / (float)uh, 0.0f, 0.0f }
        };
        MTLViewport vp = { (double)dx0, (double)dy0, (double)dw, (double)dh, 0.0, 1.0 };
        MTLScissorRect sc = { (NSUInteger)dx0, (NSUInteger)dy0, dw, dh };
        [enc setRenderPipelineState:pso];
        [enc setViewport:vp];
        [enc setScissorRect:sc];
        [enc setVertexBytes:&bp length:sizeof bp atIndex:0];
        [enc setFragmentTexture:sample_src atIndex:0];
        [enc setFragmentSamplerState:linear ? M.linear_smp : M.nearest_smp atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];
        md->write_serial++;
        return 1;
    }
}

/* ----------------------------------------------------------- stages & PSOs */
static s2_mtl_stage *s2_mtl_stage_get(int pixel, const s2r_lib_shader *lib, uint64_t variant,
                                      const uint8_t *ff, size_t ff_size,
                                      const s2r_draw *draw, const uint8_t modes[16]) {
    s2_mtl_stage *mru = pixel ? M.last_ps_stage : M.last_vs_stage;
    if (mru && mru->pixel == pixel && mru->lib == lib && mru->variant == variant &&
        (lib || !memcmp(mru->ff, ff, ff_size))) {
        return mru->failed ? NULL : mru;
    }
    uint32_t bucket = ((uint32_t)(uintptr_t)lib * 2654435761u ^ (uint32_t)variant ^ (uint32_t)(variant >> 32) ^
                       (lib ? 0u : (pixel ? draw->ff.ps_hash : draw->ff.vs_hash)) ^ (uint32_t)pixel) &
                      (S2_MTL_STAGE_BUCKETS - 1u);
    for (s2_mtl_stage *s = M.stages[bucket]; s; s = s->next) {
        if (s->pixel != pixel || s->lib != lib || s->variant != variant) continue;
        if (!lib && memcmp(s->ff, ff, ff_size)) continue;
        if (pixel) M.last_ps_stage = s;
        else M.last_vs_stage = s;
        return s->failed ? NULL : s;
    }

    s2_mtl_stage *s = (s2_mtl_stage *)calloc(1, sizeof *s);
    if (!s) return NULL;
    s->pixel = pixel;
    s->lib = lib;
    s->variant = variant;
    if (!lib) memcpy(s->ff, ff, ff_size);
    s->uid = ++M.next_uid;
    s->next = M.stages[bucket];
    M.stages[bucket] = s;

    @autoreleasepool {
        NSError *err = nil;
        id<MTLFunction> fn = nil;
        if (!lib) {
            if (!s2r_ff_valid(&draw->ff, pixel)) { s->failed = 1; return NULL; }
            MTLFunctionConstantValues *fcv = [[MTLFunctionConstantValues alloc] init];
            uint32_t ids[128];
            int32_t vals[128];
            int n = s2r_ff_spec(&draw->ff, pixel, ids, vals, 128);
            for (int i = 0; i < n; ++i) {
                int32_t v = vals[i];
                [fcv setConstantValue:&v type:MTLDataTypeInt atIndex:(NSUInteger)ids[i]];
            }
            if (!pixel) {
                for (int i = 0; i < 14; ++i) {
                    int32_t mv = modes ? (int32_t)modes[i] : 0;
                    [fcv setConstantValue:&mv type:MTLDataTypeInt atIndex:(NSUInteger)i];
                }
                fn = [M.ff_vs_lib newFunctionWithName:@"s2r_ff_vs" constantValues:fcv error:&err];
            } else {
                fn = [M.ff_ps_lib newFunctionWithName:@"s2r_ff_ps" constantValues:fcv error:&err];
            }
            s->attr_mask = S2R_FF_INPUTS;
            s->tex_mask_ps = pixel ? 0xFFu : 0u;
            s->ubuf_mask = (1u << 2) | (1u << 3);
        } else {
            if (!lib->text) { s->failed = 1; return NULL; }
            char defines[4096];
            s2r_shader_defines(defines, sizeof defines, pixel, modes,
                               draw->alpha_func, draw->fog, draw->fog_depth);
            s2r_msl_result res;
            char xerr[256] = "";
            if (!s2r_glsl_to_msl(pixel, defines, lib->text, &res, xerr, sizeof xerr)) {
                if (M.log_shader_fails++ < 16) {
                    S2R_LOG("[metal] GLSL->MSL failed (%s %016llx): %s",
                            pixel ? "ps" : "vs", (unsigned long long)lib->hash, xerr);
                }
                s->failed = 1;
                return NULL;
            }
            MTLCompileOptions *opts = [[MTLCompileOptions alloc] init];
            NSString *mslStr = [NSString stringWithUTF8String:res.msl];
            id<MTLLibrary> mlib = [M.device newLibraryWithSource:mslStr options:opts error:&err];
            if (!mlib) {
                if (M.log_shader_fails++ < 16) {
                    S2R_LOG("[metal] MSL compile failed (%s %016llx): %s",
                            pixel ? "ps" : "vs", (unsigned long long)lib->hash,
                            err ? err.localizedDescription.UTF8String : "unknown");
                }
                s2r_msl_result_free(&res);
                s->failed = 1;
                return NULL;
            }
            fn = [mlib newFunctionWithName:pixel ? @"s2r_ps_main" : @"s2r_vs_main"];
            s->tex_mask_ps = res.tex_mask_ps;
            s->tex_mask_vs = res.tex_mask_vs;
            s->attr_mask = res.attr_mask;
            s->ubuf_mask = res.ubuf_mask;
            s->writes_depth = res.writes_depth;
            s2r_msl_result_free(&res);
        }
        if (!fn) {
            if (M.log_shader_fails++ < 16) {
                S2R_LOG("[metal] function create failed (%s): %s",
                        pixel ? "ps" : "vs", err ? err.localizedDescription.UTF8String : "unknown");
            }
            s->failed = 1;
            return NULL;
        }
        s->fn_ref = CFBridgingRetain(fn);
        s->fn = (__bridge id<MTLFunction>)s->fn_ref;
        return s;
    }
}

static __unsafe_unretained id<MTLRenderPipelineState> s2_mtl_pso_get(s2r_device *d, const s2r_draw *draw,
                                                                     const s2_mtl_pass_key *pk,
                                                                     s2_mtl_stage *vs, s2_mtl_stage *ps) {
    const uint32_t *rs = d->dev->st.rs;
    s2_mtl_pso_key key;
    memset(&key, 0, sizeof key);
    key.vs_uid = vs->uid;
    key.ps_uid = ps->uid;
    key.color_count = pk->color_count;
    key.samples = pk->samples ? pk->samples : 1;
    key.depth_fmt = pk->has_depth && pk->depth ? (uint32_t)pk->depth.pixelFormat : 0u;
    for (uint32_t i = 0; i < pk->color_count && i < 4; ++i) {
        key.color_fmt[i] = pk->color[i] ? (uint32_t)pk->color[i].pixelFormat : 0u;
        uint32_t cw = (i == 0) ? rs[168] : rs[189 + i];
        key.color_mask[i] = cw & 0xFu;
    }
    key.blend_enable = rs[27] ? 1u : 0u;
    if (key.blend_enable) {
        key.blend_sep = rs[206] ? 1u : 0u;
        key.src_rgb = rs[19]; key.dst_rgb = rs[20]; key.op_rgb = rs[171];
        key.src_a = key.blend_sep ? rs[207] : rs[19];
        key.dst_a = key.blend_sep ? rs[208] : rs[20];
        key.op_a  = key.blend_sep ? rs[209] : rs[171];
    }
    key.prim_class = (draw->primitive == 1) ? 0u : (draw->primitive == 2 || draw->primitive == 3) ? 1u : 2u;

    /* Vertex layout hash across active inputs. */
    struct { uint8_t type, stream, offset, div; uint32_t stride; } vinfo[16];
    memset(vinfo, 0, sizeof vinfo);
    uint32_t inputs = draw->vs ? vs->attr_mask : S2R_FF_INPUTS;
    for (uint32_t loc = 0; loc < 16; ++loc) {
        if (!(inputs & (1u << loc))) continue;
        const d3d_vertex_element *e = s2r_input_element(d, draw->vs, loc);
        if (!e) continue;
        uint32_t stride = draw->up_vertices ? draw->up_stride : (e->stream < 16 ? d->dev->st.stream_stride[e->stream] : 0);
        uint8_t div = (draw->instances && e->stream < 16 && (d->dev->st.stream_freq[e->stream] & 0x80000000u)) ? 1u : 0u;
        vinfo[loc].type = e->type;
        vinfo[loc].stream = e->stream;
        vinfo[loc].offset = e->offset;
        vinfo[loc].div = div;
        vinfo[loc].stride = stride;
    }
    key.vdecl_hash = s2_hash_bytes(vinfo, sizeof vinfo);

    if (M.last_pso && !memcmp(&M.last_pso->key, &key, sizeof key)) {
        return M.last_pso->pso;
    }
    uint32_t bucket = s2_hash_bytes(&key, sizeof key) & (S2_MTL_PSO_BUCKETS - 1u);
    for (s2_mtl_pso *p = M.psos[bucket]; p; p = p->next) {
        if (!memcmp(&p->key, &key, sizeof key)) {
            M.last_pso = p;
            return p->pso;
        }
    }

    s2_mtl_pso *created = NULL;
    @autoreleasepool {
        MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
        pd.vertexFunction = vs->fn;
        pd.fragmentFunction = ps->fn;
        pd.sampleCount = key.samples;
#if TARGET_OS_OSX
        if (key.prim_class == 0) pd.inputPrimitiveTopology = MTLPrimitiveTopologyClassPoint;
        else if (key.prim_class == 1) pd.inputPrimitiveTopology = MTLPrimitiveTopologyClassLine;
        else pd.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
#endif

        MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
        uint32_t active_streams = 0;
        for (uint32_t loc = 0; loc < 16; ++loc) {
            if (!(inputs & (1u << loc))) continue;
            const d3d_vertex_element *e = s2r_input_element(d, draw->vs, loc);
            if (!e || e->stream >= 16) continue;
            if (draw->up_vertices && e->stream != 0) continue;
            MTLVertexFormat vf = s2_mtl_vertex_format(e->type);
            if (vf == MTLVertexFormatInvalid) continue;
            NSUInteger bi = 4u + e->stream;
            vd.attributes[loc].format = vf;
            vd.attributes[loc].offset = e->offset;
            vd.attributes[loc].bufferIndex = bi;
            if (!(active_streams & (1u << e->stream))) {
                uint32_t stride = vinfo[loc].stride;
                vd.layouts[bi].stride = stride ? stride : 4u;
                vd.layouts[bi].stepFunction = vinfo[loc].div
                                                  ? MTLVertexStepFunctionPerInstance
                                                  : MTLVertexStepFunctionPerVertex;
                vd.layouts[bi].stepRate = 1;
                active_streams |= 1u << e->stream;
            }
        }
        pd.vertexDescriptor = vd;

        for (uint32_t i = 0; i < pk->color_count && i < 4; ++i) {
            if (!pk->color[i]) continue;
            MTLRenderPipelineColorAttachmentDescriptor *ca = pd.colorAttachments[i];
            ca.pixelFormat = pk->color[i].pixelFormat;
            ca.writeMask = s2_mtl_cwmask(key.color_mask[i]);
            ca.blendingEnabled = key.blend_enable != 0;
            if (key.blend_enable) {
                ca.sourceRGBBlendFactor = s2_mtl_blend(key.src_rgb);
                ca.destinationRGBBlendFactor = s2_mtl_blend(key.dst_rgb);
                ca.rgbBlendOperation = s2_mtl_blend_op(key.op_rgb);
                ca.sourceAlphaBlendFactor = s2_mtl_blend(key.src_a);
                ca.destinationAlphaBlendFactor = s2_mtl_blend(key.dst_a);
                ca.alphaBlendOperation = s2_mtl_blend_op(key.op_a);
            }
        }
        if (pk->has_depth && pk->depth) {
            pd.depthAttachmentPixelFormat = pk->depth.pixelFormat;
            if (pk->has_stencil) pd.stencilAttachmentPixelFormat = pk->depth.pixelFormat;
        }
        if (@available(iOS 14.0, *)) {
            if (M.archive) pd.binaryArchives = @[ (id<MTLBinaryArchive>)M.archive ];
        }

        NSError *err = nil;
        id<MTLRenderPipelineState> pso = [M.device newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!pso) {
            if (M.log_shader_fails++ < 16) {
                S2R_LOG("[metal] PSO create failed: %s", err ? err.localizedDescription.UTF8String : "unknown");
            }
            return nil;
        }
        if (@available(iOS 14.0, *)) {
            if (M.archive) {
                [(id<MTLBinaryArchive>)M.archive addRenderPipelineFunctionsWithDescriptor:pd error:nil];
                M.archive_dirty = 1;
            }
        }
        s2_mtl_pso *node = (s2_mtl_pso *)calloc(1, sizeof *node);
        if (!node) return nil;
        node->key = key;
        node->pso_ref = CFBridgingRetain(pso);
        node->pso = (__bridge id<MTLRenderPipelineState>)node->pso_ref;
        node->next = M.psos[bucket];
        M.psos[bucket] = node;
        M.last_pso = node;
        created = node;
    }
    return created ? created->pso : nil;
}

/* ----------------------------------------------------------- samplers & DS */
static __unsafe_unretained id<MTLSamplerState> s2_mtl_sampler_for(const uint32_t *ss, uint32_t levels, uint32_t first_level) {
    uint32_t mag = ss[5], min = ss[6], mip = levels > 1 ? ss[7] : 0;
    uint32_t au = ss[1], av = ss[2], aw = ss[3];
    uint32_t aniso = (min == 3 || mag == 3) ? (ss[10] ? ss[10] : 1) : 1;
    if (aniso > 16) aniso = 16;
    uint64_t key = (uint64_t)mag | ((uint64_t)min << 4) | ((uint64_t)mip << 8) |
                   ((uint64_t)au << 12) | ((uint64_t)av << 16) | ((uint64_t)aw << 20) |
                   ((uint64_t)aniso << 24) | ((uint64_t)(first_level & 15u) << 32);
    uint32_t fast_slot = (uint32_t)(key ^ (key >> 17) ^ (key >> 32)) & (S2_MTL_FAST_CACHE - 1u);
    int fi = M.sampler_fast[fast_slot];
    if (fi >= 0 && fi < M.sampler_count && M.samplers[fi].key == key) {
        return (__bridge id<MTLSamplerState>)M.samplers[fi].ref;
    }
    for (int i = 0; i < M.sampler_count; ++i) {
        if (M.samplers[i].key == key) {
            M.sampler_fast[fast_slot] = i;
            return (__bridge id<MTLSamplerState>)M.samplers[i].ref;
        }
    }
    int inserted = -1;
    @autoreleasepool {
        MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
        sd.magFilter = (mag == 1) ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
        sd.minFilter = (min == 1) ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
        sd.mipFilter = (mip == 0) ? MTLSamplerMipFilterNotMipmapped
                     : (mip == 1) ? MTLSamplerMipFilterNearest : MTLSamplerMipFilterLinear;
        sd.sAddressMode = s2_mtl_addr(au);
        sd.tAddressMode = s2_mtl_addr(av);
        sd.rAddressMode = s2_mtl_addr(aw);
        sd.maxAnisotropy = aniso;
        sd.lodMinClamp = (float)first_level;
        sd.lodMaxClamp = levels > 1 ? (float)(levels - 1) : 0.0f;
        id<MTLSamplerState> s = [M.device newSamplerStateWithDescriptor:sd];
        if (!s) return M.linear_smp;
        if (M.sampler_count >= S2_MTL_MAX_SAMPLERS) {
            CFRelease(M.samplers[0].ref);
            memmove(&M.samplers[0], &M.samplers[1], (size_t)(S2_MTL_MAX_SAMPLERS - 1) * sizeof M.samplers[0]);
            M.sampler_count--;
            for (uint32_t j = 0; j < S2_MTL_FAST_CACHE; ++j) M.sampler_fast[j] = -1;
        }
        inserted = M.sampler_count;
        M.samplers[inserted].key = key;
        M.samplers[inserted].ref = CFBridgingRetain(s);
        M.sampler_count++;
        M.sampler_fast[fast_slot] = inserted;
    }
    return (inserted >= 0) ? (__bridge id<MTLSamplerState>)M.samplers[inserted].ref : M.linear_smp;
}

static __unsafe_unretained id<MTLDepthStencilState> s2_mtl_ds_for(const uint32_t *rs, int has_depth, int has_stencil) {
    uint64_t key[4] = { 0, 0, 0, 0 };
    if (has_depth && rs[7]) key[0] |= 1ull | ((uint64_t)(rs[23] & 15u) << 1);
    if (has_depth && rs[14]) key[0] |= 1ull << 8;
    if (has_stencil && rs[52]) {
        key[0] |= 1ull << 9;
        key[1] = (uint64_t)(rs[56] & 15u) | ((uint64_t)(rs[53] & 15u) << 4) |
                 ((uint64_t)(rs[54] & 15u) << 8) | ((uint64_t)(rs[55] & 15u) << 12) |
                 ((uint64_t)(rs[58] & 255u) << 16) | ((uint64_t)(rs[59] & 255u) << 24);
        if (rs[185]) {
            key[2] = 1ull | ((uint64_t)(rs[189] & 15u) << 1) | ((uint64_t)(rs[186] & 15u) << 5) |
                     ((uint64_t)(rs[187] & 15u) << 9) | ((uint64_t)(rs[188] & 15u) << 13);
        }
    }
    uint64_t dh = key[0] ^ (key[1] * 11400714819323198485ull) ^ (key[2] * 14029467366897019727ull);
    uint32_t fast_slot = (uint32_t)(dh ^ (dh >> 32)) & (S2_MTL_FAST_CACHE - 1u);
    int fi = M.ds_fast[fast_slot];
    if (fi >= 0 && fi < M.ds_count && !memcmp(M.ds_states[fi].key, key, sizeof key)) {
        return (__bridge id<MTLDepthStencilState>)M.ds_states[fi].ref;
    }
    for (int i = 0; i < M.ds_count; ++i) {
        if (!memcmp(M.ds_states[i].key, key, sizeof key)) {
            M.ds_fast[fast_slot] = i;
            return (__bridge id<MTLDepthStencilState>)M.ds_states[i].ref;
        }
    }
    int inserted = -1;
    @autoreleasepool {
        MTLDepthStencilDescriptor *dd = [[MTLDepthStencilDescriptor alloc] init];
        dd.depthCompareFunction = (has_depth && rs[7]) ? s2_mtl_cmp(rs[23]) : MTLCompareFunctionAlways;
        dd.depthWriteEnabled = (has_depth && rs[14]) != 0;
        if (has_stencil && rs[52]) {
            MTLStencilDescriptor *f = [[MTLStencilDescriptor alloc] init];
            f.stencilCompareFunction = s2_mtl_cmp(rs[56]);
            f.stencilFailureOperation = s2_mtl_stencil_op(rs[53]);
            f.depthFailureOperation = s2_mtl_stencil_op(rs[54]);
            f.depthStencilPassOperation = s2_mtl_stencil_op(rs[55]);
            f.readMask = rs[58] & 0xFFu;
            f.writeMask = rs[59] & 0xFFu;
            dd.frontFaceStencil = f;
            if (rs[185]) {
                MTLStencilDescriptor *b = [[MTLStencilDescriptor alloc] init];
                b.stencilCompareFunction = s2_mtl_cmp(rs[189]);
                b.stencilFailureOperation = s2_mtl_stencil_op(rs[186]);
                b.depthFailureOperation = s2_mtl_stencil_op(rs[187]);
                b.depthStencilPassOperation = s2_mtl_stencil_op(rs[188]);
                b.readMask = rs[58] & 0xFFu;
                b.writeMask = rs[59] & 0xFFu;
                dd.backFaceStencil = b;
            } else {
                dd.backFaceStencil = f;
            }
        }
        id<MTLDepthStencilState> ds = [M.device newDepthStencilStateWithDescriptor:dd];
        if (!ds) return nil;
        if (M.ds_count >= S2_MTL_MAX_DS_STATES) {
            CFRelease(M.ds_states[0].ref);
            memmove(&M.ds_states[0], &M.ds_states[1], (size_t)(S2_MTL_MAX_DS_STATES - 1) * sizeof M.ds_states[0]);
            M.ds_count--;
            for (uint32_t j = 0; j < S2_MTL_FAST_CACHE; ++j) M.ds_fast[j] = -1;
        }
        inserted = M.ds_count;
        memcpy(M.ds_states[inserted].key, key, sizeof key);
        M.ds_states[inserted].ref = CFBridgingRetain(ds);
        M.ds_count++;
        M.ds_fast[fast_slot] = inserted;
    }
    return (inserted >= 0) ? (__bridge id<MTLDepthStencilState>)M.ds_states[inserted].ref : nil;
}

static __unsafe_unretained id<MTLTexture> s2_mtl_feedback_snapshot(s2r_image *img, s2_mtl_tex *mt) {
    if (!img || !mt || !mt->tex || mt->depth_fmt || mt->compressed || mt->samples > 1) return nil;
    if (!M.feedback_tex || M.feedback_w != mt->width || M.feedback_h != mt->height || M.feedback_fmt != mt->format ||
        M.feedback_img != img || M.feedback_serial != mt->write_serial) {
        @autoreleasepool {
            if (!M.feedback_tex || M.feedback_w != mt->width || M.feedback_h != mt->height || M.feedback_fmt != mt->format) {
                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:mt->format
                                                                                              width:mt->width height:mt->height mipmapped:NO];
                td.usage = MTLTextureUsageShaderRead;
                td.storageMode = MTLStorageModePrivate;
                M.feedback_tex = [M.device newTextureWithDescriptor:td];
                M.feedback_w = mt->width; M.feedback_h = mt->height; M.feedback_fmt = mt->format;
                M.feedback_img = NULL;
            }
            if (!M.feedback_tex) return nil;
            if (M.feedback_img != img || M.feedback_serial != mt->write_serial) {
                s2_mtl_end_encoder();
                id<MTLCommandBuffer> cb = s2_mtl_cmd();
                id<MTLBlitCommandEncoder> be = cb ? [cb blitCommandEncoder] : nil;
                if (be) {
                    [be copyFromTexture:mt->tex sourceSlice:0 sourceLevel:0
                           sourceOrigin:MTLOriginMake(0, 0, 0)
                             sourceSize:MTLSizeMake(mt->width, mt->height, 1)
                              toTexture:M.feedback_tex destinationSlice:0 destinationLevel:0
                      destinationOrigin:MTLOriginMake(0, 0, 0)];
                    [be endEncoding];
                    M.feedback_img = img;
                    M.feedback_serial = mt->write_serial;
                    mt->last_cb_serial = M.cb_serial;
                }
            }
        }
    }
    return M.feedback_tex;
}

/* ----------------------------------------------------------- draw */
static void mtl_draw(s2r_device *d, const s2r_draw *draw) {
    if (!M.initialized || !draw || !draw->count) return;
    s2_mtl_pass_key pk;
    if (!s2_mtl_build_pass_key(d, &pk)) return;

    s2r_target ct[4], zt;
    s2r_targets(d, ct, &zt);

    if (s2_ios_framegen_active() && pk.has_depth && pk.color_count > 0 && pk.depth &&
        pk.d_level == 0 && pk.d_slice == 0 && pk.depth.textureType == MTLTextureType2D &&
        pk.depth.sampleCount == 1 && pk.width >= 256u && pk.height >= 256u) {
        const float *proj = d->dev->st.transforms[3];
        if (s2_fg_is_perspective(proj)) {
            int match_bb = (ct[0].img && ct[0].img == s2r_backbuffer_image(d));
            uint64_t area = (uint64_t)pk.width * (uint64_t)pk.height;
            uint64_t cur_area = (uint64_t)M.fg_scene_depth_w * (uint64_t)M.fg_scene_depth_h;
            if (!M.fg_has_cam || (match_bb && !M.fg_scene_depth_matched_bb) ||
                (match_bb == M.fg_scene_depth_matched_bb && area >= cur_area)) {
                memcpy(M.fg_curr_view, d->dev->st.transforms[2], 64);
                memcpy(M.fg_curr_proj, proj, 64);
                M.fg_scene_depth_src = pk.depth;
                M.fg_scene_depth_w = pk.width;
                M.fg_scene_depth_h = pk.height;
                M.fg_scene_depth_matched_bb = match_bb;
                M.fg_scene_depth_valid = 1;
                M.fg_depth_snapped = 0;
                M.fg_has_cam = 1;
            }
        }
    }

    uint8_t modes[16];
    uint64_t vs_var = s2r_decode_modes(d, draw->vs, 1, modes) | ((uint64_t)(draw->fog_depth != 0) << 48);
    uint64_t ps_var = (uint64_t)(draw->alpha_func & 15u) | ((uint64_t)(draw->fog & 15u) << 4);
    s2_mtl_stage *vs = s2_mtl_stage_get(0, draw->vs, vs_var, draw->ff.vs, sizeof draw->ff.vs, draw, modes);
    s2_mtl_stage *ps = s2_mtl_stage_get(1, draw->ps, ps_var, draw->ff.ps, sizeof draw->ff.ps, draw, NULL);
    if (!vs || !ps) return;

    __unsafe_unretained id<MTLRenderPipelineState> pso = s2_mtl_pso_get(d, draw, &pk, vs, ps);
    if (!pso) return;

    /* Pre-snapshot RT0 before beginning the encoder if PS samples bound RT0. */
    __unsafe_unretained id<MTLTexture> fb_snap = nil;
    uint32_t ps_mask = draw->ps ? ps->tex_mask_ps : 0xFFu;
    for (uint32_t stage = 0; stage < 8; ++stage) {
        if (!(ps_mask & (1u << stage))) continue;
        s2r_image *img = s2r_stage_image(d, stage);
        if (img && ct[0].img == img && ct[0].level == 0 && img->backend) {
            fb_snap = s2_mtl_feedback_snapshot(img, (s2_mtl_tex *)img->backend);
            break;
        }
    }

    /* Pre-reserve streaming ring space before opening the render encoder so a
     * ring wrap never commits and invalidates `enc` mid-draw. */
    {
        uint32_t need = 0;
        if (draw->vs) need += 256u * 16u + 64u * 16u + 256u;
        if (draw->ps) need += 256u * 16u + 64u * 16u + 256u;
        if (!draw->vs || !draw->ps) need += (uint32_t)sizeof(s2r_ff_uniforms) + 256u;
        need += (uint32_t)sizeof(s2r_port_block) + 256u;
        if (draw->up_vertices) need += draw->up_vertex_bytes + 256u;
        if (draw->up_indices) need += draw->up_index_bytes + 256u;
        if (draw->primitive == 6 && draw->count >= 3) need += (draw->count - 2u) * 12u + 256u;
        if (need > S2_MTL_STREAM_SLOT_BYTES) return;
        uint32_t aligned_off = (M.stream_off + (S2_MTL_CB_ALIGN - 1u)) & ~(S2_MTL_CB_ALIGN - 1u);
        if (aligned_off + need > S2_MTL_STREAM_SLOT_BYTES) {
            dispatch_semaphore_t sem = M.inflight;
            if (sem) dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
            s2_mtl_commit(0, sem);
            M.ring_slot = (M.ring_slot + 1u) % S2_MTL_RING;
            M.stream_off = 0;
        }
    }

    __unsafe_unretained id<MTLRenderCommandEncoder> enc = s2_mtl_begin_pass(&pk, 0, 0, 1.0f, 0);
    if (!enc) return;

    const uint32_t *rs = d->dev->st.rs;
    s2_mtl_enc_state *es = &M.enc_state;
    const void *pso_ptr = (__bridge const void *)pso;
    if (es->pso != pso_ptr) {
        [enc setRenderPipelineState:pso];
        es->pso = pso_ptr;
    }

    __unsafe_unretained id<MTLDepthStencilState> ds_state = s2_mtl_ds_for(rs, pk.has_depth, pk.has_stencil);
    if (ds_state) {
        const void *ds_ptr = (__bridge const void *)ds_state;
        if (es->ds != ds_ptr) {
            [enc setDepthStencilState:ds_state];
            es->ds = ds_ptr;
        }
    }
    uint32_t sref = rs[57] & 0xFFu;
    if (!es->has_stencil_ref || es->stencil_ref != sref) {
        [enc setStencilReferenceValue:sref];
        es->has_stencil_ref = 1;
        es->stencil_ref = sref;
    }
    if (rs[27]) {
        uint32_t bf = rs[193];
        if (!es->has_blend_color || es->blend_color != bf) {
            [enc setBlendColorRed:(float)((bf >> 16) & 255u) / 255.0f
                            green:(float)((bf >> 8) & 255u) / 255.0f
                             blue:(float)(bf & 255u) / 255.0f
                            alpha:(float)(bf >> 24) / 255.0f];
            es->has_blend_color = 1;
            es->blend_color = bf;
        }
    }
    /* Targets are top-down: D3D CW front faces map to Metal CCW winding. */
    if (!es->has_winding) {
        [enc setFrontFacingWinding:MTLWindingCounterClockwise];
        es->has_winding = 1;
    }
    uint32_t cull = rs[22];
    if (!es->has_cull || es->cull != cull) {
        [enc setCullMode:cull == 1 ? MTLCullModeNone : (cull == 2 ? MTLCullModeFront : MTLCullModeBack)];
        es->has_cull = 1;
        es->cull = cull;
    }

    float bias = 0.0f, slope = 0.0f;
    if (pk.has_depth) {
        memcpy(&bias, &rs[195], 4);
        memcpy(&slope, &rs[175], 4);
        bias *= 16777215.0f;
    }
    if (!es->has_depth_bias || es->bias != bias || es->slope != slope) {
        [enc setDepthBias:bias slopeScale:slope clamp:0.0f];
        es->has_depth_bias = 1;
        es->bias = bias;
        es->slope = slope;
    }

    float scale = (ct[0].img ? s2r_scale_of(ct[0].img) : 1.0f) *
                  (d->dev->ui_scale > 0.0f ? d->dev->ui_scale : 1.0f);
    int32_t vx = s2r_scaled((int32_t)d->dev->st.viewport[0], scale);
    int32_t vy = s2r_scaled((int32_t)d->dev->st.viewport[1], scale);
    int32_t vw = s2r_scaled((int32_t)(d->dev->st.viewport[0] + d->dev->st.viewport[2]), scale) - vx;
    int32_t vh = s2r_scaled((int32_t)(d->dev->st.viewport[1] + d->dev->st.viewport[3]), scale) - vy;
    if (vw <= 0 || vh <= 0) return;
    MTLViewport vp = { (double)vx, (double)vy, (double)vw, (double)vh,
                       (double)d->dev->st.viewport_z[0], (double)d->dev->st.viewport_z[1] };
    if (!es->has_vp || es->vp.originX != vp.originX || es->vp.originY != vp.originY ||
        es->vp.width != vp.width || es->vp.height != vp.height ||
        es->vp.znear != vp.znear || es->vp.zfar != vp.zfar) {
        [enc setViewport:vp];
        es->has_vp = 1;
        es->vp = vp;
    }

    MTLScissorRect sc = { 0, 0, pk.width, pk.height };
    if (rs[174]) {
        int32_t sx0 = s2r_scaled((int32_t)d->dev->st.scissor[0], scale);
        int32_t sy0 = s2r_scaled((int32_t)d->dev->st.scissor[1], scale);
        int32_t sx1 = s2r_scaled((int32_t)(d->dev->st.scissor[0] + d->dev->st.scissor[2]), scale);
        int32_t sy1 = s2r_scaled((int32_t)(d->dev->st.scissor[1] + d->dev->st.scissor[3]), scale);
        if (sx0 < 0) sx0 = 0;
        if (sy0 < 0) sy0 = 0;
        if (sx1 > (int32_t)pk.width) sx1 = (int32_t)pk.width;
        if (sy1 > (int32_t)pk.height) sy1 = (int32_t)pk.height;
        if (sx1 <= sx0 || sy1 <= sy0) return;
        sc = (MTLScissorRect){ (NSUInteger)sx0, (NSUInteger)sy0, (NSUInteger)(sx1 - sx0), (NSUInteger)(sy1 - sy0) };
    }
    if (!es->has_sc || es->sc.x != sc.x || es->sc.y != sc.y ||
        es->sc.width != sc.width || es->sc.height != sc.height) {
        [enc setScissorRect:sc];
        es->has_sc = 1;
        es->sc = sc;
    }

    /* Constants: VS(0), PS(1), FF(2), PORT(3). */
    uint8_t constants[256 * 16 + 64 * 16];
    __unsafe_unretained id<MTLBuffer> tmp_buf = nil;
    if (draw->vs) {
        uint32_t bytes = s2r_pack_constants(draw->vs, &d->dev->st, constants, sizeof constants);
        if (bytes) {
            uint32_t off = s2_mtl_stream_alloc(constants, bytes, &tmp_buf);
            if (off == UINT32_MAX) return;
            [enc setVertexBuffer:tmp_buf offset:off atIndex:0];
            es->vs_buf[0] = (__bridge const void *)tmp_buf;
            es->vs_off[0] = off;
            es->vs_buf_set[0] = 1;
        }
    }
    if (draw->ps) {
        uint32_t bytes = s2r_pack_constants(draw->ps, &d->dev->st, constants, sizeof constants);
        if (bytes) {
            uint32_t off = s2_mtl_stream_alloc(constants, bytes, &tmp_buf);
            if (off == UINT32_MAX) return;
            [enc setFragmentBuffer:tmp_buf offset:off atIndex:1];
            es->ps_buf[1] = (__bridge const void *)tmp_buf;
            es->ps_off[1] = off;
            es->ps_buf_set[1] = 1;
        }
    }
    if (!draw->vs || !draw->ps) {
        s2r_ff_uniforms ff;
        s2r_ff_uniforms_fill(d, draw, &ff);
        uint32_t off = s2_mtl_stream_alloc(&ff, sizeof ff, &tmp_buf);
        if (off == UINT32_MAX) return;
        const void *bptr = (__bridge const void *)tmp_buf;
        if (!draw->vs) {
            [enc setVertexBuffer:tmp_buf offset:off atIndex:2];
            es->vs_buf[2] = bptr;
            es->vs_off[2] = off;
            es->vs_buf_set[2] = 1;
        }
        if (!draw->ps) {
            [enc setFragmentBuffer:tmp_buf offset:off atIndex:2];
            es->ps_buf[2] = bptr;
            es->ps_off[2] = off;
            es->ps_buf_set[2] = 1;
        }
    }
    s2r_port_block port;
    s2r_port_block_fill(d, draw, ct[0].img ? s2r_scale_of(ct[0].img) : 1.0f, pk.height, &port);
    {
        uint32_t off = s2_mtl_stream_alloc(&port, sizeof port, &tmp_buf);
        if (off == UINT32_MAX) return;
        const void *bptr = (__bridge const void *)tmp_buf;
        [enc setVertexBuffer:tmp_buf offset:off atIndex:3];
        [enc setFragmentBuffer:tmp_buf offset:off atIndex:3];
        es->vs_buf[3] = bptr;
        es->vs_off[3] = off;
        es->vs_buf_set[3] = 1;
        es->ps_buf[3] = bptr;
        es->ps_off[3] = off;
        es->ps_buf_set[3] = 1;
    }

    /* Bind vertex streams (buffer indices 4..19). */
    uint32_t bound_streams = 0;
    uint32_t inputs = draw->vs ? vs->attr_mask : S2R_FF_INPUTS;
    if (draw->up_vertices) {
        uint32_t off = s2_mtl_stream_alloc(draw->up_vertices, draw->up_vertex_bytes, &tmp_buf);
        if (off == UINT32_MAX) return;
        [enc setVertexBuffer:tmp_buf offset:off atIndex:4];
        es->vs_buf[4] = (__bridge const void *)tmp_buf;
        es->vs_off[4] = off;
        es->vs_buf_set[4] = 1;
    } else {
        for (uint32_t loc = 0; loc < 16; ++loc) {
            if (!(inputs & (1u << loc))) continue;
            const d3d_vertex_element *e = s2r_input_element(d, draw->vs, loc);
            if (!e || e->stream >= 16 || (bound_streams & (1u << e->stream))) continue;
            s2r_buffer *sb = s2r_buffer_of((d3d_buffer *)d->dev->st.streams[e->stream]);
            s2_mtl_buf *mb = sb ? (s2_mtl_buf *)sb->backend : NULL;
            if (!mb || !mb->buf) continue;
            uint32_t soff = d->dev->st.stream_offset[e->stream];
            NSUInteger bi = 4u + e->stream;
            const void *bptr = (__bridge const void *)mb->buf;
            if (!es->vs_buf_set[bi] || es->vs_buf[bi] != bptr || es->vs_off[bi] != soff) {
                [enc setVertexBuffer:mb->buf offset:soff atIndex:bi];
                es->vs_buf[bi] = bptr;
                es->vs_off[bi] = soff;
                es->vs_buf_set[bi] = 1;
            }
            mb->last_used_frame = M.frame_seq;
            bound_streams |= 1u << e->stream;
        }
    }

    /* Bind textures & samplers (cached per encoder). */
    if (!draw->ps) {
        /* Fixed-function PS expects slots 0..7 (2D), 8..15 (Cube), 16..23 (3D). */
        for (uint32_t s = 0; s < 8; ++s) {
            s2r_image *img = s2r_stage_image(d, s);
            s2_mtl_tex *mt = img ? (s2_mtl_tex *)img->backend : NULL;
            __unsafe_unretained id<MTLTexture> t2 = M.dummy_2d, tc = M.dummy_cube, t3 = M.dummy_3d;
            if (mt && mt->sample_tex && img != zt.img) {
                __unsafe_unretained id<MTLTexture> use = (img == ct[0].img && fb_snap) ? fb_snap : mt->sample_tex;
                mt->last_cb_serial = M.cb_serial;
                if (mt->kind == S2R_TEX_CUBE) tc = use;
                else if (mt->kind == S2R_TEX_3D) t3 = use;
                else t2 = use;
            }
            const void *p2 = (__bridge const void *)t2;
            const void *pc = (__bridge const void *)tc;
            const void *p3 = (__bridge const void *)t3;
            if (!es->ps_tex_set[s] || es->ps_tex[s] != p2) {
                [enc setFragmentTexture:t2 atIndex:s];
                es->ps_tex[s] = p2; es->ps_tex_set[s] = 1;
            }
            if (!es->ps_tex_set[8u + s] || es->ps_tex[8u + s] != pc) {
                [enc setFragmentTexture:tc atIndex:8u + s];
                es->ps_tex[8u + s] = pc; es->ps_tex_set[8u + s] = 1;
            }
            if (!es->ps_tex_set[16u + s] || es->ps_tex[16u + s] != p3) {
                [enc setFragmentTexture:t3 atIndex:16u + s];
                es->ps_tex[16u + s] = p3; es->ps_tex_set[16u + s] = 1;
            }
            __unsafe_unretained id<MTLSamplerState> smp = img
                ? s2_mtl_sampler_for(d->dev->st.ss[s], img->levels, s2r_stage_first_level(d, s, img->levels))
                : M.linear_smp;
            const void *ps_ptr = (__bridge const void *)smp;
            if (!es->ps_smp_set[s] || es->ps_smp[s] != ps_ptr) {
                [enc setFragmentSamplerState:smp atIndex:s];
                es->ps_smp[s] = ps_ptr; es->ps_smp_set[s] = 1;
            }
        }
    } else {
        for (uint32_t s = 0; s < 16; ++s) {
            if (!(ps->tex_mask_ps & (1u << s))) continue;
            s2r_image *img = s2r_stage_image(d, s);
            s2_mtl_tex *mt = img ? (s2_mtl_tex *)img->backend : NULL;
            uint32_t want = (draw->ps->sampler_types >> (2 * s)) & 3u;
            __unsafe_unretained id<MTLTexture> tex = (want == 1) ? M.dummy_cube : (want == 2) ? M.dummy_3d : M.dummy_2d;
            if (mt && mt->sample_tex && (uint32_t)mt->kind == want && img != zt.img) {
                tex = (img == ct[0].img && fb_snap) ? fb_snap : mt->sample_tex;
                mt->last_cb_serial = M.cb_serial;
            }
            const void *pt = (__bridge const void *)tex;
            if (!es->ps_tex_set[s] || es->ps_tex[s] != pt) {
                [enc setFragmentTexture:tex atIndex:s];
                es->ps_tex[s] = pt; es->ps_tex_set[s] = 1;
            }
            __unsafe_unretained id<MTLSamplerState> smp = img
                ? s2_mtl_sampler_for(d->dev->st.ss[s], img->levels, s2r_stage_first_level(d, s, img->levels))
                : M.linear_smp;
            const void *ps_ptr = (__bridge const void *)smp;
            if (!es->ps_smp_set[s] || es->ps_smp[s] != ps_ptr) {
                [enc setFragmentSamplerState:smp atIndex:s];
                es->ps_smp[s] = ps_ptr; es->ps_smp_set[s] = 1;
            }
        }
    }
    if (draw->vs && vs->tex_mask_vs) {
        for (uint32_t s = 0; s < 4; ++s) {
            if (!(vs->tex_mask_vs & (1u << s))) continue;
            s2r_image *img = s2r_stage_image(d, 16u + s);
            s2_mtl_tex *mt = img ? (s2_mtl_tex *)img->backend : NULL;
            uint32_t want = (draw->vs->sampler_types >> (2 * s)) & 3u;
            __unsafe_unretained id<MTLTexture> tex = (want == 1) ? M.dummy_cube : (want == 2) ? M.dummy_3d : M.dummy_2d;
            if (mt && mt->sample_tex && (uint32_t)mt->kind == want) {
                tex = mt->sample_tex;
                mt->last_cb_serial = M.cb_serial;
            }
            const void *pt = (__bridge const void *)tex;
            if (!es->vs_tex_set[s] || es->vs_tex[s] != pt) {
                [enc setVertexTexture:tex atIndex:s];
                es->vs_tex[s] = pt; es->vs_tex_set[s] = 1;
            }
            __unsafe_unretained id<MTLSamplerState> smp = img
                ? s2_mtl_sampler_for(d->dev->st.ss[16u + s], img->levels, s2r_stage_first_level(d, 16u + s, img->levels))
                : M.linear_smp;
            const void *vs_ptr = (__bridge const void *)smp;
            if (!es->vs_smp_set[s] || es->vs_smp[s] != vs_ptr) {
                [enc setVertexSamplerState:smp atIndex:s];
                es->vs_smp[s] = vs_ptr; es->vs_smp_set[s] = 1;
            }
        }
    }

    if (M.enc_has_vis) {
        int want_mode = (M.active_vis_slot >= 0) ? 1 : 0;
        NSUInteger want_off = want_mode ? ((NSUInteger)M.active_vis_slot * 8u) : 0u;
        if (es->vis_mode != want_mode || es->vis_offset != want_off) {
            [enc setVisibilityResultMode:want_mode ? MTLVisibilityResultModeCounting : MTLVisibilityResultModeDisabled
                                  offset:want_off];
            es->vis_mode = want_mode;
            es->vis_offset = want_off;
        }
    }

    MTLPrimitiveType prim = MTLPrimitiveTypeTriangle;
    switch (draw->primitive) {
    case 1: prim = MTLPrimitiveTypePoint; break;
    case 2: prim = MTLPrimitiveTypeLine; break;
    case 3: prim = MTLPrimitiveTypeLineStrip; break;
    case 5: prim = MTLPrimitiveTypeTriangleStrip; break;
    default: prim = MTLPrimitiveTypeTriangle; break;
    }
    NSUInteger inst = draw->instances ? draw->instances : 1;

    /* Metal has no TriangleFan: expand (0, i, i+1) into TriangleList. */
    if (draw->primitive == 6 && draw->count >= 3) {
        uint32_t tris = draw->count - 2u;
        uint32_t out_count = tris * 3u;
        uint32_t bytes = out_count * 4u;
        __unsafe_unretained id<MTLBuffer> ibuf = nil;
        uint32_t off = s2_mtl_stream_alloc(NULL, bytes, &ibuf);
        if (off == UINT32_MAX) return;
        uint32_t *dst_i = (uint32_t *)(M.stream_ptr[M.ring_slot] + off);
        if (draw->indexed) {
            const uint8_t *src_i = NULL;
            int is32 = 0;
            if (draw->up_indices) {
                src_i = (const uint8_t *)draw->up_indices;
                is32 = draw->up_index32;
            } else {
                s2r_buffer *ib = s2r_buffer_of((d3d_buffer *)d->dev->st.indices);
                s2_mtl_buf *mb = ib ? (s2_mtl_buf *)ib->backend : NULL;
                if (!mb || !mb->buf) return;
                is32 = (ib->format == 102);
                src_i = (const uint8_t *)mb->buf.contents + (size_t)draw->start * (is32 ? 4u : 2u);
                mb->last_used_frame = M.frame_seq;
            }
            uint32_t i0 = is32 ? ((const uint32_t *)src_i)[0] : ((const uint16_t *)src_i)[0];
            for (uint32_t t = 0; t < tris; ++t) {
                uint32_t i1 = is32 ? ((const uint32_t *)src_i)[t + 1] : ((const uint16_t *)src_i)[t + 1];
                uint32_t i2 = is32 ? ((const uint32_t *)src_i)[t + 2] : ((const uint16_t *)src_i)[t + 2];
                dst_i[3 * t] = i0; dst_i[3 * t + 1] = i1; dst_i[3 * t + 2] = i2;
            }
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                            indexCount:out_count
                             indexType:MTLIndexTypeUInt32
                           indexBuffer:ibuf
                     indexBufferOffset:off
                         instanceCount:inst
                            baseVertex:draw->up_indices ? 0 : draw->base_vertex
                          baseInstance:0];
        } else {
            uint32_t v0 = draw->up_vertices ? 0u : draw->start;
            for (uint32_t t = 0; t < tris; ++t) {
                dst_i[3 * t] = v0; dst_i[3 * t + 1] = v0 + t + 1u; dst_i[3 * t + 2] = v0 + t + 2u;
            }
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                            indexCount:out_count
                             indexType:MTLIndexTypeUInt32
                           indexBuffer:ibuf
                     indexBufferOffset:off
                         instanceCount:inst
                            baseVertex:0
                          baseInstance:0];
        }
    } else if (draw->indexed) {
        __unsafe_unretained id<MTLBuffer> ibuf = nil;
        MTLIndexType itype = MTLIndexTypeUInt16;
        NSUInteger ioff = 0;
        NSInteger base_v = 0;
        if (draw->up_indices) {
            uint32_t off = s2_mtl_stream_alloc(draw->up_indices, draw->up_index_bytes, &ibuf);
            if (off == UINT32_MAX) return;
            itype = draw->up_index32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
            ioff = off;
            base_v = 0;
        } else {
            s2r_buffer *ib = s2r_buffer_of((d3d_buffer *)d->dev->st.indices);
            s2_mtl_buf *mb = ib ? (s2_mtl_buf *)ib->backend : NULL;
            if (!mb || !mb->buf) return;
            ibuf = mb->buf;
            int is32 = (ib->format == 102);
            itype = is32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
            ioff = (NSUInteger)draw->start * (is32 ? 4u : 2u);
            base_v = draw->base_vertex;
            mb->last_used_frame = M.frame_seq;
        }
        [enc drawIndexedPrimitives:prim
                        indexCount:draw->count
                         indexType:itype
                       indexBuffer:ibuf
                 indexBufferOffset:ioff
                     instanceCount:inst
                        baseVertex:base_v
                      baseInstance:0];
    } else {
        [enc drawPrimitives:prim
                vertexStart:draw->up_vertices ? 0u : draw->start
                vertexCount:draw->count
              instanceCount:inst
               baseInstance:0];
    }

    if (ct[0].img && ct[0].img->backend) {
        ((s2_mtl_tex *)ct[0].img->backend)->write_serial++;
    }
}

/* ----------------------------------------------------------- present */
static void s2_mtl_update_gamma(s2r_device *d) {
    if (d->gamma_identity || !M.gamma_lut_tex || d->gamma_serial == M.gamma_serial) return;
    [M.gamma_lut_tex replaceRegion:MTLRegionMake2D(0, 0, 256, 1)
                       mipmapLevel:0
                         withBytes:d->gamma_lut
                       bytesPerRow:256 * 4];
    M.gamma_serial = d->gamma_serial;
}

static void s2_fg_mat4_mul(const float *a, const float *b, float *out) {
    for (int r = 0; r < 4; ++r) {
        for (int c = 0; c < 4; ++c) {
            out[r * 4 + c] = a[r * 4 + 0] * b[0 * 4 + c] +
                             a[r * 4 + 1] * b[1 * 4 + c] +
                             a[r * 4 + 2] * b[2 * 4 + c] +
                             a[r * 4 + 3] * b[3 * 4 + c];
        }
    }
}

static int s2_fg_mat4_invert(const float *m, float *invOut) {
    float inv[16];
    inv[0] = m[5]*m[10]*m[15] - m[5]*m[11]*m[14] - m[9]*m[6]*m[15] + m[9]*m[7]*m[14] + m[13]*m[6]*m[11] - m[13]*m[7]*m[10];
    inv[4] = -m[4]*m[10]*m[15] + m[4]*m[11]*m[14] + m[8]*m[6]*m[15] - m[8]*m[7]*m[14] - m[12]*m[6]*m[11] + m[12]*m[7]*m[10];
    inv[8] = m[4]*m[9]*m[15] - m[4]*m[11]*m[13] - m[8]*m[5]*m[15] + m[8]*m[7]*m[13] + m[12]*m[5]*m[11] - m[12]*m[7]*m[9];
    inv[12] = -m[4]*m[9]*m[14] + m[4]*m[10]*m[13] + m[8]*m[5]*m[14] - m[8]*m[6]*m[13] - m[12]*m[5]*m[10] + m[12]*m[6]*m[9];
    inv[1] = -m[1]*m[10]*m[15] + m[1]*m[11]*m[14] + m[9]*m[2]*m[15] - m[9]*m[3]*m[14] - m[13]*m[2]*m[11] + m[13]*m[3]*m[10];
    inv[5] = m[0]*m[10]*m[15] - m[0]*m[11]*m[14] - m[8]*m[2]*m[15] + m[8]*m[3]*m[14] + m[12]*m[2]*m[11] - m[12]*m[3]*m[10];
    inv[9] = -m[0]*m[9]*m[15] + m[0]*m[11]*m[13] + m[8]*m[1]*m[15] - m[8]*m[3]*m[13] - m[12]*m[1]*m[11] + m[12]*m[3]*m[9];
    inv[13] = m[0]*m[9]*m[14] - m[0]*m[10]*m[13] - m[8]*m[1]*m[14] + m[8]*m[2]*m[13] + m[12]*m[1]*m[10] - m[12]*m[2]*m[9];
    inv[2] = m[1]*m[6]*m[15] - m[1]*m[7]*m[14] - m[5]*m[2]*m[15] + m[5]*m[3]*m[14] + m[13]*m[2]*m[7] - m[13]*m[3]*m[6];
    inv[6] = -m[0]*m[6]*m[15] + m[0]*m[7]*m[14] + m[4]*m[2]*m[15] - m[4]*m[3]*m[14] - m[12]*m[2]*m[7] + m[12]*m[3]*m[6];
    inv[10] = m[0]*m[5]*m[15] - m[0]*m[7]*m[13] - m[4]*m[1]*m[15] + m[4]*m[3]*m[13] + m[12]*m[1]*m[7] - m[12]*m[3]*m[5];
    inv[14] = -m[0]*m[5]*m[14] + m[0]*m[6]*m[13] + m[4]*m[1]*m[14] - m[4]*m[2]*m[13] - m[12]*m[1]*m[6] + m[12]*m[2]*m[5];
    inv[3] = -m[1]*m[6]*m[11] + m[1]*m[7]*m[10] + m[5]*m[2]*m[11] - m[5]*m[3]*m[10] - m[9]*m[2]*m[7] + m[9]*m[3]*m[6];
    inv[7] = m[0]*m[6]*m[11] - m[0]*m[7]*m[10] - m[4]*m[2]*m[11] + m[4]*m[3]*m[10] + m[8]*m[2]*m[7] - m[8]*m[3]*m[6];
    inv[11] = -m[0]*m[5]*m[11] + m[0]*m[7]*m[9] + m[4]*m[1]*m[11] - m[4]*m[3]*m[9] - m[8]*m[1]*m[7] + m[8]*m[3]*m[5];
    inv[15] = m[0]*m[5]*m[10] - m[0]*m[6]*m[9] - m[4]*m[1]*m[10] + m[4]*m[2]*m[9] + m[8]*m[1]*m[6] - m[8]*m[2]*m[5];
    float det = m[0]*inv[0] + m[1]*inv[4] + m[2]*inv[8] + m[3]*inv[12];
    if (!isfinite(det) || fabsf(det) < 1e-12f) return 0;
    float rcp = 1.0f / det;
    for (int i = 0; i < 16; ++i) {
        invOut[i] = inv[i] * rcp;
        if (!isfinite(invOut[i])) return 0;
    }
    return 1;
}

static void s2_fg_extract_proj(const float *p, uint32_t w, uint32_t h,
                               float *near_out, float *far_out,
                               float *fov_deg_out, float *aspect_out) {
    float zn = 0.1f, zf = 1000.0f, fov_deg = 45.0f;
    float aspect = (h > 0) ? ((float)w / (float)h) : (16.0f / 9.0f);
    if (s2_fg_is_perspective(p)) {
        float fy = fabsf(p[5]);
        float fx = fabsf(p[0]);
        if (fy > 0.01f) fov_deg = 2.0f * atanf(1.0f / fy) * (180.0f / 3.14159265f);
        if (fx > 0.01f && fy > 0.01f) aspect = fy / fx;
        if (p[11] > 0.5f && fabsf(p[10]) > 1e-4f && fabsf(p[10] - 1.0f) > 1e-5f) {
            zn = -p[14] / p[10];
            zf = (p[10] * zn) / (p[10] - 1.0f);
        } else if (p[11] < -0.5f && fabsf(p[10]) > 1e-4f && fabsf(p[10] + 1.0f) > 1e-5f) {
            zn = p[14] / p[10];
            zf = (p[10] * zn) / (p[10] + 1.0f);
        }
    }
    if (!isfinite(zn) || zn < 0.01f) zn = 0.1f;
    if (!isfinite(zf) || zf <= zn + 0.1f || zf > 10000.0f) zf = 1000.0f;
    if (!isfinite(fov_deg) || fov_deg < 10.0f || fov_deg > 140.0f) fov_deg = 45.0f;
    if (!isfinite(aspect) || aspect < 0.25f || aspect > 4.0f) aspect = (h > 0) ? ((float)w / (float)h) : (16.0f / 9.0f);
    *near_out = zn; *far_out = zf; *fov_deg_out = fov_deg; *aspect_out = aspect;
}

static int s2_fg_is_camera_cut(const float *prev_v, const float *curr_v,
                               const float *prev_p, const float *curr_p) {
    if (fabsf(prev_p[5] - curr_p[5]) > 0.20f) return 1;
    if (fabsf(prev_p[0] - curr_p[0]) > 0.20f) return 1;
    float dt_x = curr_v[12] - prev_v[12];
    float dt_y = curr_v[13] - prev_v[13];
    float dt_z = curr_v[14] - prev_v[14];
    if (dt_x * dt_x + dt_y * dt_y + dt_z * dt_z > 625.0f) return 1; /* >25 world units */
    /* Forward axis dot product check (column 2 in D3D row-major view matrix). */
    float dot_f = prev_v[2]*curr_v[2] + prev_v[6]*curr_v[6] + prev_v[10]*curr_v[10];
    if (dot_f < 0.70f) return 1; /* >45 deg instantaneous camera jump */
    return 0;
}

static void s2_mtl_track_drawable_cb(id<MTLCommandBuffer> cb) {
    if (!cb) return;
    atomic_fetch_add_explicit(&M.fg_inflight_drawables, 1, memory_order_relaxed);
    [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        (void)completed;
        atomic_fetch_sub_explicit(&M.fg_inflight_drawables, 1, memory_order_release);
    }];
}

static int s2_mtl_ensure_fg_targets(id<MTLTexture> src) {
    if (!src || !M.device || !M.fg_pso) return 0;
    uint32_t w = (uint32_t)src.width;
    uint32_t h = (uint32_t)src.height;
    MTLPixelFormat fmt = src.pixelFormat;
    if (!w || !h) return 0;
    if (M.fg_prev_tex && M.fg_mid_tex && M.fg_motion_tex && M.fg_depth_out_tex &&
        M.fg_w == w && M.fg_h == h && M.fg_fmt == fmt) {
        return 1;
    }
    MTLTextureUsage mid_usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
#if S2_MTL_HAS_METALFX_FG_SDK
    M.fg_mfx_interp = nil;
    if (@available(iOS 26.0, *)) {
        if ([MTLFXFrameInterpolatorDescriptor supportsDevice:M.device]) {
            MTLFXFrameInterpolatorDescriptor *fd = [[MTLFXFrameInterpolatorDescriptor alloc] init];
            fd.inputWidth = w;
            fd.inputHeight = h;
            fd.outputWidth = w;
            fd.outputHeight = h;
            fd.colorTextureFormat = fmt;
            fd.outputTextureFormat = fmt;
            fd.depthTextureFormat = MTLPixelFormatR32Float;
            fd.motionTextureFormat = MTLPixelFormatRG16Float;
            id<MTLFXFrameInterpolator> fi = [fd newFrameInterpolatorWithDevice:M.device];
            if (fi) {
                M.fg_mfx_interp = fi;
                mid_usage |= fi.outputTextureUsage;
            }
        }
    }
#endif
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    td.storageMode = MTLStorageModePrivate;
    MTLTextureDescriptor *midD = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    midD.usage = mid_usage;
    midD.storageMode = MTLStorageModePrivate;
    MTLTextureDescriptor *mvD = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:w height:h mipmapped:NO];
    mvD.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    mvD.storageMode = MTLStorageModePrivate;
    MTLTextureDescriptor *dpD = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:w height:h mipmapped:NO];
    dpD.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    dpD.storageMode = MTLStorageModePrivate;
    id<MTLTexture> prevT = [M.device newTextureWithDescriptor:td];
    id<MTLTexture> midT = [M.device newTextureWithDescriptor:midD];
    id<MTLTexture> mvT = [M.device newTextureWithDescriptor:mvD];
    id<MTLTexture> dpT = [M.device newTextureWithDescriptor:dpD];
    if (!prevT || !midT || !mvT || !dpT) {
        M.fg_prev_tex = nil;
        M.fg_mid_tex = nil;
        M.fg_motion_tex = nil;
        M.fg_depth_out_tex = nil;
#if S2_MTL_HAS_METALFX_FG_SDK
        M.fg_mfx_interp = nil;
#endif
        M.fg_w = M.fg_h = 0;
        M.fg_has_prev = 0;
        M.fg_has_prev_cam = 0;
        return 0;
    }
    M.fg_prev_tex = prevT;
    M.fg_mid_tex = midT;
    M.fg_motion_tex = mvT;
    M.fg_depth_out_tex = dpT;
    M.fg_w = w;
    M.fg_h = h;
    M.fg_fmt = fmt;
    M.fg_has_prev = 0;
    M.fg_has_prev_cam = 0;
    return 1;
}

static void s2_mtl_encode_present(id<MTLCommandBuffer> cb, id<MTLTexture> src, id<MTLTexture> dst,
                                  uint32_t out_w, uint32_t out_h, int gamma_on, int want_fxaa) {
    if (!cb || !src || !dst || !M.present_pso) return;
    float src_aspect = (float)src.width / (float)(src.height ? src.height : 1u);
    float dst_aspect = (float)out_w / (float)(out_h ? out_h : 1u);
    float x0 = 0.0f, y0 = 0.0f, x1 = 1.0f, y1 = 1.0f;
    if (dst_aspect > src_aspect) {
        float w = src_aspect / dst_aspect;
        x0 = 0.5f * (1.0f - w); x1 = x0 + w;
    } else if (src_aspect > dst_aspect) {
        float h = dst_aspect / src_aspect;
        y0 = 0.5f * (1.0f - h); y1 = y0 + h;
    }
    BOOL full_cover = (x0 <= 0.0f && y0 <= 0.0f && x1 >= 1.0f && y1 >= 1.0f);
    MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
    rpd.colorAttachments[0].texture = dst;
    rpd.colorAttachments[0].loadAction = full_cover ? MTLLoadActionDontCare : MTLLoadActionClear;
    rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
    if (enc) {
        struct { float dst_rect[4]; float flags[4]; } pp = {
            { x0, y0, x1, y1 },
            { gamma_on ? 1.0f : 0.0f, want_fxaa ? 1.0f : 0.0f, 0.0f, 0.0f }
        };
        [enc setRenderPipelineState:M.present_pso];
        [enc setVertexBytes:&pp length:sizeof pp atIndex:0];
        [enc setFragmentBytes:&pp length:sizeof pp atIndex:0];
        [enc setFragmentTexture:src atIndex:0];
        [enc setFragmentTexture:M.gamma_lut_tex atIndex:1];
        [enc setFragmentSamplerState:M.linear_smp atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];
    }
}

static void mtl_present(s2r_device *d) {
    if (!M.initialized || !M.queue) return;
    @autoreleasepool {
        /* Respect app suspend state: never call nextDrawable while suspended. */
        uint32_t serial = 0;
        void *win = void_android_window_current(&serial, 0);
        if (!win) {
            s2_mtl_commit(0, nil);
            return;
        }
        M.layer = (__bridge CAMetalLayer *)win;
        if (M.inflight) dispatch_semaphore_wait(M.inflight, DISPATCH_TIME_FOREVER);
        id<CAMetalDrawable> drawable = [M.layer nextDrawable];
        if (!drawable || !drawable.texture) {
            s2_mtl_commit(0, M.inflight);
            return;
        }

        s2r_image *bb = s2r_backbuffer_image(d);
        s2_mtl_tex *bb_mt = (bb && bb->backend) ? (s2_mtl_tex *)bb->backend : NULL;
        id<MTLTexture> present_src = (bb_mt && bb_mt->tex) ? bb_mt->tex : nil;

        s2_mtl_end_encoder();
        id<MTLCommandBuffer> cb = s2_mtl_cmd();
        if (!cb) {
            if (M.inflight) dispatch_semaphore_signal(M.inflight);
            return;
        }

        uint32_t out_w = (uint32_t)drawable.texture.width;
        uint32_t out_h = (uint32_t)drawable.texture.height;
        int want_fxaa = (s2_render_aa() == 1);

#if S2_MTL_HAS_METALFX_SDK
        /* Same-queue MetalFX spatial upscaling (zero glFinish / cross-queue stall). */
        if (present_src && s2_render_upscaler() > 0 &&
            (present_src.width < out_w || present_src.height < out_h)) {
            if (@available(iOS 16.0, *)) {
                if (!M.scaler || !M.mfx_out ||
                    M.scaler_in_w != (uint32_t)present_src.width ||
                    M.scaler_in_h != (uint32_t)present_src.height ||
                    M.scaler_out_w != out_w || M.scaler_out_h != out_h ||
                    M.scaler_fmt != present_src.pixelFormat) {
                    MTLFXSpatialScalerDescriptor *sd = [[MTLFXSpatialScalerDescriptor alloc] init];
                    sd.inputWidth = present_src.width;
                    sd.inputHeight = present_src.height;
                    sd.outputWidth = out_w;
                    sd.outputHeight = out_h;
                    sd.colorTextureFormat = present_src.pixelFormat;
                    sd.outputTextureFormat = drawable.texture.pixelFormat;
                    sd.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
                    id<MTLFXSpatialScaler> sc = [sd newSpatialScalerWithDevice:M.device];
                    if (sc) {
                        MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:drawable.texture.pixelFormat
                                                                                                      width:out_w height:out_h mipmapped:NO];
                        od.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite;
                        od.storageMode = MTLStorageModePrivate;
                        M.mfx_out = [M.device newTextureWithDescriptor:od];
                        M.scaler = M.mfx_out ? sc : nil;
                        M.scaler_in_w = (uint32_t)present_src.width;
                        M.scaler_in_h = (uint32_t)present_src.height;
                        M.scaler_out_w = out_w;
                        M.scaler_out_h = out_h;
                        M.scaler_fmt = present_src.pixelFormat;
                    }
                }
                if (M.scaler && M.mfx_out) {
                    id<MTLFXSpatialScaler> sc = (id<MTLFXSpatialScaler>)M.scaler;
                    sc.colorTexture = present_src;
                    sc.outputTexture = M.mfx_out;
                    [sc encodeToCommandBuffer:cb];
                    present_src = M.mfx_out;
                    want_fxaa = 0; /* MetalFX handles edge reconstruction */
                }
            }
        }
#endif

        int gamma_on = !d->gamma_identity;
        if (present_src && M.present_pso) s2_mtl_update_gamma(d);

        int fg_on = s2_ios_framegen_active();
        int fg_ready = 0;
        uint64_t fg_dt = 0;
        if (fg_on && present_src && M.present_pso && s2_mtl_ensure_fg_targets(present_src)) {
            uint64_t fg_now = s2r_now_ns();
            fg_dt = M.fg_last_ns ? (fg_now - M.fg_last_ns) : 0;
            M.fg_last_ns = fg_now;
            fg_ready = 1;
        } else if (!fg_on) {
            M.fg_has_prev = 0;
            M.fg_has_prev_cam = 0;
            M.fg_has_cam = 0;
            M.fg_scene_depth_valid = 0;
            M.fg_depth_snapped = 0;
            M.fg_scene_depth_src = nil;
            M.fg_last_ns = 0;
        }

        /* Prepare camera reprojection matrices and scene depth source for this frame. */
        id<MTLTexture> fg_depth_src = M.fg_depth_snapped ? M.fg_depth_snap : M.fg_scene_depth_src;
        float curr_vp[16], reproj[16];
        int curr_cam_valid = 0, mv_valid = 0, cam_cut = 0;
        if (fg_ready && M.fg_has_cam) {
            s2_fg_mat4_mul(M.fg_curr_view, M.fg_curr_proj, curr_vp);
            s2_fg_extract_proj(M.fg_curr_proj, M.fg_w, M.fg_h,
                               &M.fg_cam_near, &M.fg_cam_far, &M.fg_cam_fov_deg, &M.fg_cam_aspect);
            curr_cam_valid = 1;
            if (M.fg_has_prev_cam) {
                cam_cut = s2_fg_is_camera_cut(M.fg_prev_view, M.fg_curr_view, M.fg_prev_proj, M.fg_curr_proj);
                if (!cam_cut && fg_depth_src && M.fg_motion_pso) {
                    float curr_inv_vp[16];
                    if (s2_fg_mat4_invert(curr_vp, curr_inv_vp)) {
                        s2_fg_mat4_mul(curr_inv_vp, M.fg_prev_vp, reproj);
                        mv_valid = 1;
                    }
                }
            }
        }

        int fg_inflight = atomic_load_explicit(&M.fg_inflight_drawables, memory_order_acquire);
        if (fg_ready && M.fg_has_prev && !cam_cut && fg_inflight <= 1 && s2_ios_framegen_should_emit(fg_dt)) {
            id<CAMetalDrawable> mid_drawable = [M.layer nextDrawable];
            if (mid_drawable && mid_drawable.texture) {
                MTLSize tg = MTLSizeMake(16, 16, 1);
                MTLSize groups = MTLSizeMake((M.fg_w + 15u) / 16u, (M.fg_h + 15u) / 16u, 1);
                /* 1. Compute RG16Float motion vectors + matching-size R32Float depth when valid. */
                if (mv_valid) {
                    id<MTLComputeCommandEncoder> mve = [cb computeCommandEncoder];
                    if (mve) {
                        struct { float reproj[16]; float dims[4]; } mp;
                        memcpy(mp.reproj, reproj, 64);
                        mp.dims[0] = (float)M.fg_w;
                        mp.dims[1] = (float)M.fg_h;
                        mp.dims[2] = 1.0f;
                        mp.dims[3] = 1.0f;
                        [mve setComputePipelineState:M.fg_motion_pso];
                        [mve setTexture:fg_depth_src atIndex:0];
                        [mve setTexture:M.fg_motion_tex atIndex:1];
                        [mve setTexture:M.fg_depth_out_tex atIndex:2];
                        [mve setBytes:&mp length:sizeof mp atIndex:0];
                        [mve dispatchThreadgroups:groups threadsPerThreadgroup:tg];
                        [mve endEncoding];
                    }
                }
                /* 2. Prefer Apple MTLFXFrameInterpolator (iOS 26+ SDK/OS) when motion+depth are valid. */
                int used_mfx_fg = 0;
#if S2_MTL_HAS_METALFX_FG_SDK
                if (mv_valid && M.fg_mfx_interp) {
                    if (@available(iOS 26.0, *)) {
                        id<MTLFXFrameInterpolator> fi = (id<MTLFXFrameInterpolator>)M.fg_mfx_interp;
                        fi.colorTexture = present_src;
                        fi.prevColorTexture = M.fg_prev_tex;
                        fi.depthTexture = M.fg_depth_out_tex;
                        fi.motionTexture = M.fg_motion_tex;
                        fi.outputTexture = M.fg_mid_tex;
                        fi.motionVectorScaleX = 1.0f;
                        fi.motionVectorScaleY = 1.0f;
                        fi.deltaTime = (fg_dt > 0) ? (float)((double)fg_dt * 1e-9) : (1.0f / 30.0f);
                        fi.nearPlane = M.fg_cam_near;
                        fi.farPlane = M.fg_cam_far;
                        fi.fieldOfView = M.fg_cam_fov_deg;
                        fi.aspectRatio = M.fg_cam_aspect;
                        fi.jitterOffsetX = 0.0f;
                        fi.jitterOffsetY = 0.0f;
                        fi.depthReversed = NO;
                        fi.shouldResetHistory = NO;
                        [fi encodeToCommandBuffer:cb];
                        used_mfx_fg = 1;
                        if (!M.fg_logged_path) {
                            M.fg_logged_path = 1;
                            S2R_LOG("[metal-fg] active path: MTLFXFrameInterpolator (depth+camera MV)");
                        }
                    }
                }
#endif
                if (!used_mfx_fg) {
                    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                    if (ce) {
                        struct { float dims[4]; } ip = { { (float)M.fg_w, (float)M.fg_h, mv_valid ? 1.0f : 0.0f, 1.0f } };
                        [ce setComputePipelineState:M.fg_pso];
                        [ce setTexture:M.fg_prev_tex atIndex:0];
                        [ce setTexture:present_src atIndex:1];
                        [ce setTexture:M.fg_motion_tex atIndex:2];
                        [ce setTexture:M.fg_mid_tex atIndex:3];
                        [ce setBytes:&ip length:sizeof ip atIndex:0];
                        [ce dispatchThreadgroups:groups threadsPerThreadgroup:tg];
                        [ce endEncoding];
                    }
                    if (!M.fg_logged_path && mv_valid) {
                        M.fg_logged_path = 1;
                        S2R_LOG("[metal-fg] active path: GPU depth-reprojection MV fallback (Xcode < 26 SDK or iOS < 26)");
                    }
                }
                /* 3. Render midpoint frame into mid_drawable. */
                s2_mtl_encode_present(cb, M.fg_mid_tex, mid_drawable.texture, out_w, out_h, gamma_on, want_fxaa);
                /* 4. Snapshot current frame into fg_prev_tex for next frame's history. */
                id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
                if (be) {
                    [be copyFromTexture:present_src sourceSlice:0 sourceLevel:0
                           sourceOrigin:MTLOriginMake(0, 0, 0)
                             sourceSize:MTLSizeMake(M.fg_w, M.fg_h, 1)
                              toTexture:M.fg_prev_tex destinationSlice:0 destinationLevel:0
                      destinationOrigin:MTLOriginMake(0, 0, 0)];
                    [be endEncoding];
                }
                if (curr_cam_valid) {
                    memcpy(M.fg_prev_vp, curr_vp, 64);
                    memcpy(M.fg_prev_view, M.fg_curr_view, 64);
                    memcpy(M.fg_prev_proj, M.fg_curr_proj, 64);
                    M.fg_has_prev_cam = 1;
                } else {
                    M.fg_has_prev_cam = 0;
                }
                M.fg_has_cam = 0;
                M.fg_scene_depth_valid = 0;
                M.fg_depth_snapped = 0;
                M.fg_scene_depth_src = nil;

                int base_fps = s2_fps_limit();
                double half_dur = (base_fps > 0) ? (0.5 / (double)base_fps) : (1.0 / 60.0);
                s2r_pace();
                s2_mtl_track_drawable_cb(cb);
                [cb presentDrawable:mid_drawable afterMinimumDuration:half_dur];
                s2_mtl_commit(0, nil);

                /* 5. Present the real frame right after midpoint on the same queue (FIFO, async). */
                id<MTLCommandBuffer> cb_real = [M.queue commandBuffer];
                if (cb_real) {
                    s2_mtl_encode_present(cb_real, present_src, drawable.texture, out_w, out_h, gamma_on, want_fxaa);
                    s2_mtl_track_drawable_cb(cb_real);
                    [cb_real presentDrawable:drawable afterMinimumDuration:half_dur];
                    M.frame_seq++;
                    M.ring_slot = (M.ring_slot + 1u) % S2_MTL_RING;
                    M.stream_off = 0;
                    uint64_t seq = M.frame_seq;
                    dispatch_semaphore_t sem = M.inflight;
                    [cb_real addCompletedHandler:^(id<MTLCommandBuffer> completed) {
                        (void)completed;
                        s2_mtl_record_completed(seq);
                        if (sem) dispatch_semaphore_signal(sem);
                    }];
                    [cb_real commit];
                    M.cb_serial++;
                    if (!M.cb_serial) M.cb_serial = 1;
                    void_android_frame_presented(); /* Count interpolated frame accurately in FPS readout. */
                    if (M.archive_dirty && (++M.draws_since_archive_save >= 120u)) {
                        M.draws_since_archive_save = 0;
                        s2_mtl_archive_save();
                    }
                    return;
                }
                /* Rare commandBuffer failure fallback: release inflight semaphore cleanly. */
                if (M.inflight) dispatch_semaphore_signal(M.inflight);
                return;
            }
        }

        s2_mtl_encode_present(cb, present_src, drawable.texture, out_w, out_h, gamma_on, want_fxaa);
        if (fg_ready) {
            id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
            if (be) {
                [be copyFromTexture:present_src sourceSlice:0 sourceLevel:0
                       sourceOrigin:MTLOriginMake(0, 0, 0)
                         sourceSize:MTLSizeMake(M.fg_w, M.fg_h, 1)
                          toTexture:M.fg_prev_tex destinationSlice:0 destinationLevel:0
                  destinationOrigin:MTLOriginMake(0, 0, 0)];
                [be endEncoding];
            }
            M.fg_has_prev = 1;
            if (curr_cam_valid) {
                memcpy(M.fg_prev_vp, curr_vp, 64);
                memcpy(M.fg_prev_view, M.fg_curr_view, 64);
                memcpy(M.fg_prev_proj, M.fg_curr_proj, 64);
                M.fg_has_prev_cam = 1;
            } else {
                M.fg_has_prev_cam = 0;
            }
        }
        M.fg_has_cam = 0;
        M.fg_scene_depth_valid = 0;
        M.fg_depth_snapped = 0;
        M.fg_scene_depth_src = nil;

        s2r_pace();
        s2_mtl_track_drawable_cb(cb);
        [cb presentDrawable:drawable];
        M.frame_seq++;
        M.ring_slot = (M.ring_slot + 1u) % S2_MTL_RING;
        M.stream_off = 0;
        s2_mtl_commit(0, M.inflight);
        if (M.archive_dirty && (++M.draws_since_archive_save >= 120u)) {
            M.draws_since_archive_save = 0;
            s2_mtl_archive_save();
        }
        /* Do NOT call void_android_frame_presented() here: s2r_present() calls it. */
    }
}

/* ----------------------------------------------------------- queries */
static int s2_mtl_alloc_vis_slot(void) {
    if (!M.vis_buf) return -1;
    uint64_t done = atomic_load_explicit(&M.completed_frame, memory_order_acquire);
    for (uint32_t i = 0; i < S2_MTL_VIS_SLOTS; ++i) {
        if (!M.vis_used[i] || (M.vis_used[i] == 2 && M.vis_retire[i] <= done)) {
            M.vis_used[i] = 1;
            M.vis_retire[i] = 0;
            ((uint64_t *)M.vis_buf.contents)[i] = 0;
            return (int)i;
        }
    }
    return -1;
}

static void *mtl_query_create(s2r_device *d, uint32_t type) {
    (void)d;
    s2_mtl_query *q = (s2_mtl_query *)calloc(1, sizeof *q);
    if (!q) return NULL;
    q->type = type;
    q->vis_slot = -1;
    return q;
}

static void mtl_query_issue(s2r_device *d, s2r_query *hq, uint32_t flags) {
    (void)d;
    if (!hq || !hq->backend) return;
    s2_mtl_query *q = (s2_mtl_query *)hq->backend;
    if (q->type == 8) { /* D3DQUERYTYPE_EVENT */
        if (flags & 1u) {
            q->issued_frame = M.frame_seq;
            q->ended = 1;
        }
        return;
    }
    if (q->type == 9) { /* D3DQUERYTYPE_OCCLUSION */
        if (flags & 2u) { /* D3DISSUE_BEGIN */
            uint64_t done = atomic_load_explicit(&M.completed_frame, memory_order_acquire);
            if (q->vis_slot >= 0 && q->issued_frame > done) {
                /* Previous sample count still in flight: retire old slot and allocate a fresh one. */
                int old_slot = q->vis_slot;
                int fresh = s2_mtl_alloc_vis_slot();
                if (fresh >= 0) {
                    M.vis_used[old_slot] = 2;
                    M.vis_retire[old_slot] = q->issued_frame;
                    q->vis_slot = fresh;
                }
            }
            if (q->vis_slot < 0) q->vis_slot = s2_mtl_alloc_vis_slot();
            else if (M.vis_buf && q->issued_frame <= done) ((uint64_t *)M.vis_buf.contents)[q->vis_slot] = 0;
            q->active = (q->vis_slot >= 0);
            q->ended = 0;
            if (q->active) M.active_vis_slot = q->vis_slot;
        }
        if ((flags & 1u) && q->active) { /* D3DISSUE_END */
            if (M.active_vis_slot == q->vis_slot) M.active_vis_slot = -1;
            q->active = 0;
            q->ended = 1;
            q->issued_frame = M.frame_seq;
        }
        return;
    }
    if (flags & 1u) {
        q->ended = 1;
        q->issued_frame = M.frame_seq;
    }
}

static int mtl_query_result(s2r_device *d, s2r_query *hq, uint32_t *value, int flush) {
    if (!hq || !hq->backend || !value) return 0;
    s2_mtl_query *q = (s2_mtl_query *)hq->backend;
    if (!q->ended) {
        *value = (q->type == 8) ? 1u : (d->dev->st.viewport[2] * d->dev->st.viewport[3]);
        return 1;
    }
    uint64_t done = atomic_load_explicit(&M.completed_frame, memory_order_acquire);
    if (done < q->issued_frame) {
        if (!flush) return 0;
        s2_mtl_commit(1, nil);
    }
    if (q->type == 8) {
        *value = 1u;
        return 1;
    }
    if (q->type == 9 && q->vis_slot >= 0 && M.vis_buf) {
        uint64_t count = ((const uint64_t *)M.vis_buf.contents)[q->vis_slot];
        *value = count > UINT32_MAX ? UINT32_MAX : (uint32_t)count;
        return 1;
    }
    *value = d->dev->st.viewport[2] * d->dev->st.viewport[3];
    return 1;
}

static void mtl_query_destroy(s2r_device *d, s2r_query *hq) {
    (void)d;
    if (!hq || !hq->backend) return;
    s2_mtl_query *q = (s2_mtl_query *)hq->backend;
    if (q->vis_slot >= 0 && (uint32_t)q->vis_slot < S2_MTL_VIS_SLOTS) {
        if (M.active_vis_slot == q->vis_slot) M.active_vis_slot = -1;
        M.vis_used[q->vis_slot] = 2;
        M.vis_retire[q->vis_slot] = q->issued_frame;
    }
    free(q);
    hq->backend = NULL;
}

static void mtl_backbuffer(s2r_device *d) {
    (void)d;
#if S2_MTL_HAS_METALFX_SDK
    M.scaler = nil;
    M.mfx_out = nil;
    M.scaler_in_w = M.scaler_in_h = M.scaler_out_w = M.scaler_out_h = 0;
#endif
}

static void mtl_finish(s2r_device *d) {
    (void)d;
    @autoreleasepool {
        s2_mtl_commit(1, nil);
    }
}

const s2r_backend s2r_metal_backend = {
    "metal",
    mtl_init,
    mtl_shutdown,
    mtl_image_create,
    mtl_image_destroy,
    mtl_image_upload,
    mtl_image_mips,
    mtl_image_read,
    mtl_buffer_create,
    mtl_buffer_write,
    mtl_buffer_destroy,
    mtl_clear,
    mtl_draw,
    mtl_blit,
    mtl_fill,
    mtl_present,
    mtl_query_create,
    mtl_query_issue,
    mtl_query_result,
    mtl_query_destroy,
    mtl_backbuffer,
    mtl_finish,
};

#endif /* __APPLE__ */
