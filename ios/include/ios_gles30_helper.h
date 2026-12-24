#ifndef S2_IOS_GLES30_HELPER_H
#define S2_IOS_GLES30_HELPER_H
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl32.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

extern const char *void_app_cache_dir(void);
extern int s2_render_upscaler(void);
extern int s2_render_aa(void);
extern int s2_ios_consume_memory_trim(void);
extern GLuint s2_ios_metalfx_upscale(EGLDisplay dpy, EGLConfig cfg, GLuint src_tex,
                                     uint32_t in_w, uint32_t in_h, uint32_t out_w, uint32_t out_h);
extern int s2_ios_framegen_active(void);
extern int s2_ios_framegen_should_emit(uint64_t frame_dt_ns);
extern GLuint s2_ios_framegen_interpolate(EGLDisplay dpy, EGLConfig cfg, GLuint curr_tex,
                                          uint32_t w, uint32_t h);
extern void void_android_frame_presented(void);
extern void s2_ios_metalfx_reset(void);

/* Cached 1x GL_DEPTH24_STENCIL8 renderbuffers for small offscreen UI thumbnail/preview
 * render targets whose bound depth surface is missing, mismatched in size, or MSAA. */
typedef struct {
    uint32_t w, h;
    GLuint rb;
} s2_ios_offscreen_depth_entry;

static s2_ios_offscreen_depth_entry s2_ios_offscreen_depths[16];
static int s2_ios_offscreen_depth_count = 0;

static inline void s2_ios_offscreen_depth_reset(void) {
    for (int i = 0; i < s2_ios_offscreen_depth_count; ++i) {
        if (s2_ios_offscreen_depths[i].rb) glDeleteRenderbuffers(1, &s2_ios_offscreen_depths[i].rb);
    }
    s2_ios_offscreen_depth_count = 0;
}

static inline GLuint s2_ios_offscreen_depth_rb(uint32_t w, uint32_t h, GLuint *evicted_out) {
    if (evicted_out) *evicted_out = 0;
    if (!w || !h) return 0;
    for (int i = 0; i < s2_ios_offscreen_depth_count; ++i) {
        if (s2_ios_offscreen_depths[i].w == w && s2_ios_offscreen_depths[i].h == h) {
            return s2_ios_offscreen_depths[i].rb;
        }
    }
    if (s2_ios_offscreen_depth_count == 16) {
        if (evicted_out) *evicted_out = s2_ios_offscreen_depths[0].rb;
        if (s2_ios_offscreen_depths[0].rb) glDeleteRenderbuffers(1, &s2_ios_offscreen_depths[0].rb);
        memmove(&s2_ios_offscreen_depths[0], &s2_ios_offscreen_depths[1],
                15u * sizeof s2_ios_offscreen_depths[0]);
        s2_ios_offscreen_depth_count = 15;
    }
    GLuint rb = 0;
    glGenRenderbuffers(1, &rb);
    if (!rb) return 0;
    glBindRenderbuffer(GL_RENDERBUFFER, rb);
    glRenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH24_STENCIL8, (GLsizei)w, (GLsizei)h);
    GLuint fb = 0;
    glGenFramebuffers(1, &fb);
    if (fb) {
        glBindFramebuffer(GL_FRAMEBUFFER, fb);
        glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_STENCIL_ATTACHMENT, GL_RENDERBUFFER, rb);
        GLenum none = GL_NONE;
        glDrawBuffers(1, &none);
        glDisable(GL_SCISSOR_TEST);
        glDepthMask(GL_TRUE);
        glStencilMask(0xFF);
        glClearDepthf(1.0f);
        glClearStencil(0);
        if (glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE) {
            glClear(GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT);
        }
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glDeleteFramebuffers(1, &fb);
    }
    while (glGetError() != GL_NO_ERROR) {}
    s2_ios_offscreen_depths[s2_ios_offscreen_depth_count].w = w;
    s2_ios_offscreen_depths[s2_ios_offscreen_depth_count].h = h;
    s2_ios_offscreen_depths[s2_ios_offscreen_depth_count].rb = rb;
    s2_ios_offscreen_depth_count++;
    return rb;
}

static inline char *s2_ios_rewrite_glsl300(const char *src) {
    if (!src) return NULL;
    size_t len = strlen(src);
    char *out = (char *)malloc(len + 64);
    if (!out) return strdup(src);
    const char *p = src;
    char *w = out;
    while (*p) {
        if (!strncmp(p, "#version 310 es", 15)) {
            memcpy(w, "#version 300 es", 15);
            w += 15; p += 15; continue;
        }
        if (!strncmp(p, "layout(std140, binding =", 24)) {
            const char *end = strchr(p, ')');
            if (end) {
                memcpy(w, "layout(std140)", 14);
                w += 14; p = end + 1; continue;
            }
        }
        if (!strncmp(p, "layout(binding =", 16) || !strncmp(p, "layout(binding=", 15)) {
            const char *end = strchr(p, ')');
            if (end) {
                p = end + 1;
                while (*p == ' ') p++;
                continue;
            }
        }
        if (!strncmp(p, "layout(location", 15)) {
            const char *end = strchr(p, ')');
            if (end) {
                const char *after = end + 1;
                while (*after == ' ' || *after == '\t') after++;
                /* Inspect ONLY the current declaration line (up to ';' or '\n'). */
                const char *eol = after;
                while (*eol && *eol != ';' && *eol != '\n') eol++;
                size_t line_len = (size_t)(eol - after);
                int has_io = 0;
                for (size_t i = 0; i + 4 <= line_len; ++i) {
                    if (!memcmp(after + i, " io_", 4)) { has_io = 1; break; }
                }
                int is_uv_var = (line_len >= 7 && !memcmp(eol - 7, "vec2 uv", 7));
                /* In GLSL ES 3.00, layout(location = N) is legal ONLY on vertex shader inputs
                 * and fragment shader color outputs, NEVER on inter-stage varyings (io_* / uv). */
                int is_in = (!strncmp(after, "in ", 3));
                int is_out = (!strncmp(after, "out ", 4));
                int keep = (is_in || is_out) && !has_io && !is_uv_var;
                if (!keep) {
                    p = after;
                    continue;
                }
            }
        }
        *w++ = *p++;
    }
    *w = '\0';
    return out;
}

/* Clear newly allocated small offscreen render-target textures so uninitialized
 * Metal tile memory never leaks into transparent furniture/object catalog icons. */
static inline void s2_ios_clear_rt(GLenum target, GLuint tex, uint32_t levels) {
    if (!tex || target == GL_TEXTURE_3D) return;
    GLuint fb = 0;
    glGenFramebuffers(1, &fb);
    if (!fb) return;
    glBindFramebuffer(GL_FRAMEBUFFER, fb);
    glDisable(GL_SCISSOR_TEST);
    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
    glClearColor(0.0f, 0.0f, 0.0f, 0.0f);
    uint32_t faces = (target == GL_TEXTURE_CUBE_MAP) ? 6u : 1u;
    uint32_t lvls = levels ? levels : 1u;
    for (uint32_t f = 0; f < faces; ++f) {
        GLenum att = (faces == 6u) ? (GL_TEXTURE_CUBE_MAP_POSITIVE_X + f) : GL_TEXTURE_2D;
        for (uint32_t l = 0; l < lvls; ++l) {
            glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, att, tex, (GLint)l);
            if (glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE) {
                glClear(GL_COLOR_BUFFER_BIT);
            }
        }
    }
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(1, &fb);
    while (glGetError() != GL_NO_ERROR) {}
}

/* Metal-synchronized GLES 3.0 compliant readback for GetRenderTargetData / LockRect
 * (used when The Sims 2 captures offscreen catalog icons into CPU memory / thumbnails). */
static inline void s2_ios_read_pixels(GLenum internal, GLenum format, GLenum type, uint32_t bpp,
                                      GLint x, GLint y, GLsizei w, GLsizei h, void *out, uint32_t pitch) {
    if (w <= 0 || h <= 0 || !out) return;
    glReadBuffer(GL_COLOR_ATTACHMENT0);
    glFlush();
    glFinish();
    int needs_rgba_repack = (internal == GL_RGB565 || internal == GL_RGBA4 ||
                             internal == GL_RGB5_A1 || internal == GL_R8 ||
                             internal == GL_RG8 || internal == GL_RGB8);
    if (needs_rgba_repack) {
        size_t total = (size_t)w * (size_t)h * 4u;
        uint8_t *tmp = (uint8_t *)malloc(total);
        if (tmp) {
            glPixelStorei(GL_PACK_ALIGNMENT, 1);
            glPixelStorei(GL_PACK_ROW_LENGTH, 0);
            glReadPixels(x, y, w, h, GL_RGBA, GL_UNSIGNED_BYTE, tmp);
            for (GLsizei row = 0; row < h; ++row) {
                const uint8_t *s = tmp + (size_t)row * (size_t)w * 4u;
                uint8_t *d = (uint8_t *)out + (size_t)row * (size_t)pitch;
                if (internal == GL_RGB565) {
                    uint16_t *d16 = (uint16_t *)d;
                    for (GLsizei col = 0; col < w; ++col) {
                        uint32_t r = s[4 * col + 0], g = s[4 * col + 1], b = s[4 * col + 2];
                        d16[col] = (uint16_t)(((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3));
                    }
                } else if (internal == GL_RGBA4) {
                    uint16_t *d16 = (uint16_t *)d;
                    for (GLsizei col = 0; col < w; ++col) {
                        uint32_t r = s[4 * col + 0], g = s[4 * col + 1], b = s[4 * col + 2], a = s[4 * col + 3];
                        d16[col] = (uint16_t)(((r >> 4) << 12) | ((g >> 4) << 8) | ((b >> 4) << 4) | (a >> 4));
                    }
                } else if (internal == GL_RGB5_A1) {
                    uint16_t *d16 = (uint16_t *)d;
                    for (GLsizei col = 0; col < w; ++col) {
                        uint32_t r = s[4 * col + 0], g = s[4 * col + 1], b = s[4 * col + 2], a = s[4 * col + 3];
                        d16[col] = (uint16_t)(((r >> 3) << 11) | ((g >> 3) << 6) | ((b >> 3) << 1) | (a >= 128u ? 1u : 0u));
                    }
                } else if (internal == GL_R8) {
                    for (GLsizei col = 0; col < w; ++col) d[col] = s[4 * col + 0];
                } else if (internal == GL_RG8) {
                    for (GLsizei col = 0; col < w; ++col) {
                        d[2 * col + 0] = s[4 * col + 0];
                        d[2 * col + 1] = s[4 * col + 1];
                    }
                } else if (internal == GL_RGB8) {
                    for (GLsizei col = 0; col < w; ++col) {
                        d[3 * col + 0] = s[4 * col + 0];
                        d[3 * col + 1] = s[4 * col + 1];
                        d[3 * col + 2] = s[4 * col + 2];
                    }
                }
            }
            free(tmp);
            return;
        }
    }
    glPixelStorei(GL_PACK_ALIGNMENT, 1);
    glPixelStorei(GL_PACK_ROW_LENGTH, bpp ? (GLint)(pitch / bpp) : 0);
    glReadPixels(x, y, w, h, format, type, out);
    glPixelStorei(GL_PACK_ROW_LENGTH, 0);
}

static inline void s2_ios_bind_gles30_slots(GLuint prog) {
    if (!prog) return;
    struct { const char *name; GLuint slot; } ubos[] = {
        {"S2R_VS_CONST", 0}, {"S2R_PS_CONST", 1}, {"S2R_FF", 2}, {"S2R_PORT", 3}
    };
    for (size_t i = 0; i < 4; ++i) {
        GLuint idx = glGetUniformBlockIndex(prog, ubos[i].name);
        if (idx != GL_INVALID_INDEX) glUniformBlockBinding(prog, idx, ubos[i].slot);
    }
    GLint prev = 0;
    glGetIntegerv(GL_CURRENT_PROGRAM, &prev);
    glUseProgram(prog);
    char uname[32];
    for (int i = 0; i < 8; ++i) {
        const char *pfx[3] = {"ff_2d", "ff_cube", "ff_vol"};
        for (int k = 0; k < 3; ++k) {
            snprintf(uname, sizeof uname, "%s%d", pfx[k], i);
            GLint loc = glGetUniformLocation(prog, uname);
            if (loc >= 0) glUniform1i(loc, 4 + i);
        }
    }
    for (int i = 0; i < 16; ++i) {
        snprintf(uname, sizeof uname, "ps_s%d", i);
        GLint loc = glGetUniformLocation(prog, uname);
        if (loc >= 0) glUniform1i(loc, 4 + i);
        snprintf(uname, sizeof uname, "vs_s%d", i);
        loc = glGetUniformLocation(prog, uname);
        if (loc >= 0) glUniform1i(loc, 20 + i);
    }
    glUseProgram((GLuint)prev);
}

/* Disk-backed EGL_ANDROID_blob_cache for ANGLE's Metal shader/pipeline binaries. */
typedef struct {
    uint32_t magic;
    uint32_t version;
    uint32_t key_len;
    uint32_t val_len;
} s2_ios_blob_hdr;

static pthread_mutex_t s2_ios_blob_lock = PTHREAD_MUTEX_INITIALIZER;
static char s2_ios_blob_dir[768];
static uint64_t s2_ios_blob_written = 0;

static void s2_ios_blob_hash(const void *key, size_t n, uint64_t *out_a, uint64_t *out_b) {
    const uint8_t *s = (const uint8_t *)key;
    uint64_t a = 0xCBF29CE484222325ull;
    uint64_t b = 0x6A09E667F3BCC908ull;
    for (size_t i = 0; i < n; ++i) {
        a = (a ^ s[i]) * 0x100000001B3ull;
        b = (b + s[i] + 1u) * 0x9E3779B97F4A7C15ull;
        b ^= b >> 29;
    }
    *out_a = a;
    *out_b = b;
}

static void s2_ios_blob_set(const void *key, EGLsizeiANDROID keySize, const void *value, EGLsizeiANDROID valueSize) {
    if (!key || !value || keySize <= 0 || valueSize <= 0) return;
    if (keySize > 4096 || valueSize > (16 << 20)) return;
    pthread_mutex_lock(&s2_ios_blob_lock);
    if (!s2_ios_blob_dir[0] || s2_ios_blob_written > (96ull << 20)) {
        pthread_mutex_unlock(&s2_ios_blob_lock);
        return;
    }
    uint64_t ha = 0, hb = 0;
    s2_ios_blob_hash(key, (size_t)keySize, &ha, &hb);
    char path[900], tmp[940];
    snprintf(path, sizeof path, "%s/%016llx%016llx.blob",
             s2_ios_blob_dir, (unsigned long long)ha, (unsigned long long)hb);
    snprintf(tmp, sizeof tmp, "%s.%d.tmp", path, (int)gettid());
    s2_ios_blob_hdr hdr = { 0x53324542u, 1u, (uint32_t)keySize, (uint32_t)valueSize };
    FILE *f = fopen(tmp, "wb");
    if (f) {
        int ok = fwrite(&hdr, sizeof hdr, 1, f) == 1 &&
                 fwrite(key, 1, (size_t)keySize, f) == (size_t)keySize &&
                 fwrite(value, 1, (size_t)valueSize, f) == (size_t)valueSize;
        if (fclose(f) != 0) ok = 0;
        if (ok && rename(tmp, path) == 0) {
            s2_ios_blob_written += sizeof hdr + (uint64_t)keySize + (uint64_t)valueSize;
        } else {
            unlink(tmp);
        }
    }
    pthread_mutex_unlock(&s2_ios_blob_lock);
}

static EGLsizeiANDROID s2_ios_blob_get(const void *key, EGLsizeiANDROID keySize, void *value, EGLsizeiANDROID valueSize) {
    if (!key || keySize <= 0 || keySize > 4096) return 0;
    pthread_mutex_lock(&s2_ios_blob_lock);
    if (!s2_ios_blob_dir[0]) {
        pthread_mutex_unlock(&s2_ios_blob_lock);
        return 0;
    }
    uint64_t ha = 0, hb = 0;
    s2_ios_blob_hash(key, (size_t)keySize, &ha, &hb);
    char path[900];
    snprintf(path, sizeof path, "%s/%016llx%016llx.blob",
             s2_ios_blob_dir, (unsigned long long)ha, (unsigned long long)hb);
    FILE *f = fopen(path, "rb");
    if (!f) {
        pthread_mutex_unlock(&s2_ios_blob_lock);
        return 0;
    }
    s2_ios_blob_hdr hdr;
    EGLsizeiANDROID result = 0;
    if (fread(&hdr, sizeof hdr, 1, f) == 1 &&
        hdr.magic == 0x53324542u && hdr.version == 1u &&
        hdr.key_len == (uint32_t)keySize && hdr.val_len > 0 && hdr.val_len <= (16u << 20)) {
        uint8_t *stored_key = (uint8_t *)malloc(hdr.key_len);
        if (stored_key && fread(stored_key, 1, hdr.key_len, f) == hdr.key_len &&
            memcmp(stored_key, key, hdr.key_len) == 0) {
            if (value && valueSize >= (EGLsizeiANDROID)hdr.val_len) {
                if (fread(value, 1, hdr.val_len, f) == hdr.val_len) {
                    result = (EGLsizeiANDROID)hdr.val_len;
                }
            } else {
                result = (EGLsizeiANDROID)hdr.val_len;
            }
        }
        free(stored_key);
    }
    fclose(f);
    pthread_mutex_unlock(&s2_ios_blob_lock);
    return result;
}

static inline void s2_ios_install_blob_cache(EGLDisplay dpy) {
    if (dpy == EGL_NO_DISPLAY) return;
    const char *exts = eglQueryString(dpy, EGL_EXTENSIONS);
    if (!exts || !strstr(exts, "EGL_ANDROID_blob_cache")) return;
    const char *base = void_app_cache_dir();
    if (!base || !*base) return;
    PFNEGLSETBLOBCACHEFUNCSANDROIDPROC set_funcs =
        (PFNEGLSETBLOBCACHEFUNCSANDROIDPROC)eglGetProcAddress("eglSetBlobCacheFuncsANDROID");
    if (!set_funcs) return;
    pthread_mutex_lock(&s2_ios_blob_lock);
    snprintf(s2_ios_blob_dir, sizeof s2_ios_blob_dir, "%s/eglblob", base);
    mkdir(s2_ios_blob_dir, 0700);
    pthread_mutex_unlock(&s2_ios_blob_lock);
    set_funcs(dpy, s2_ios_blob_set, s2_ios_blob_get);
}
#endif
