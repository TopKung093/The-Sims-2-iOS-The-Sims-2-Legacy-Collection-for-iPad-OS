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
        if (!strncmp(p, "layout(binding =", 16)) {
            const char *end = strchr(p, ')');
            if (end) {
                p = end + 1;
                while (*p == ' ') p++;
                continue;
            }
        }
        if (!strncmp(p, "layout(location =", 17)) {
            const char *end = strchr(p, ')');
            if (end) {
                const char *after = end + 1;
                while (*after == ' ' || *after == '\t') after++;
                /* Keep layout(location = N) ONLY on vertex inputs (in vec4) and fragment color outputs (not io_ varyings) */
                int keep = (!strncmp(after, "in vec4 ", 8)) ||
                           (!strncmp(after, "out ", 4) && !strstr(after, " io_"));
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
