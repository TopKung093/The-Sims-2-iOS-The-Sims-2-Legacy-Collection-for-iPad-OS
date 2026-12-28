/* Pure-C GLSL ES 310 -> Metal Shading Language (MSL) transpiler.
 * See ios/s2r_metal_glsl.h for contract. */
#include "s2r_metal_glsl.h"
#include <ctype.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ----------------------------------------------------------- string buffer */
typedef struct sbuf {
    char *data;
    size_t len, cap;
    int oom;
} sbuf;

static void sb_init(sbuf *b, size_t cap) {
    b->cap = cap ? cap : 256;
    b->data = (char *)malloc(b->cap);
    b->len = 0;
    b->oom = b->data == NULL;
    if (b->data) b->data[0] = '\0';
}

static void sb_free(sbuf *b) {
    free(b->data);
    b->data = NULL;
    b->len = b->cap = 0;
}

static int sb_reserve(sbuf *b, size_t extra) {
    if (b->oom) return 0;
    if (b->len + extra + 1 <= b->cap) return 1;
    size_t ncap = b->cap ? b->cap : 256;
    while (ncap < b->len + extra + 1) {
        if (ncap > ((size_t)-1) / 2) { b->oom = 1; return 0; }
        ncap *= 2;
    }
    char *p = (char *)realloc(b->data, ncap);
    if (!p) { b->oom = 1; return 0; }
    b->data = p;
    b->cap = ncap;
    return 1;
}

static void sb_putn(sbuf *b, const char *s, size_t n) {
    if (!n || !sb_reserve(b, n)) return;
    memcpy(b->data + b->len, s, n);
    b->len += n;
    b->data[b->len] = '\0';
}

static void sb_puts(sbuf *b, const char *s) {
    if (s) sb_putn(b, s, strlen(s));
}

static void sb_putc(sbuf *b, char c) {
    sb_putn(b, &c, 1);
}

static void sb_printf(sbuf *b, const char *fmt, ...) {
    if (b->oom) return;
    va_list ap, ap2;
    va_start(ap, fmt);
    va_copy(ap2, ap);
    int need = vsnprintf(NULL, 0, fmt, ap);
    va_end(ap);
    if (need < 0) { va_end(ap2); return; }
    if (sb_reserve(b, (size_t)need)) {
        vsnprintf(b->data + b->len, (size_t)need + 1, fmt, ap2);
        b->len += (size_t)need;
    }
    va_end(ap2);
}

/* ----------------------------------------------------------- symbol tables */
#define MAX_SYMS 64
#define MAX_BLOCKS 8

typedef struct ublock_field {
    char name[64];
    char type[32];     /* MSL element type */
    int array_len;     /* 0 if scalar/non-array */
    int is_bool_slot;  /* 1 if std140 16-byte bool array */
} ublock_field;

typedef struct ublock_info {
    char struct_name[64];
    char param_name[64];
    int binding;
    ublock_field fields[16];
    int field_count;
} ublock_info;

typedef struct io_var {
    char name[64];
    int loc;
    int is_out;
    int is_float;
} io_var;

typedef struct smp_var {
    char name[64];
    int kind;     /* 0: 2d, 1: cube, 2: 3d, 3: shadow2d */
    int slot;     /* Metal [[texture(slot)]] / [[sampler(slot)]] */
    int binding;  /* GLSL layout(binding = B) */
} smp_var;

typedef struct sym_map {
    char from[136];
    char to[136];
} sym_map;

typedef struct xctx {
    int pixel;
    ublock_info blocks[MAX_BLOCKS];
    int block_count;
    io_var ins[32];
    int in_count;
    io_var outs[32];
    int out_count;
    smp_var smps[32];
    int smp_count;
    sym_map bool_syms[16];
    int bool_sym_count;
    sym_map renames[128];
    int rename_count;
    char vs_rel_type[32];
    int vs_rel_size;
    int has_s2r_rel;
    int has_s2r_epilogue;
    int has_s2r_decode;
    int writes_depth;
    int writes_pointsize;
    uint32_t color_outs;
    uint32_t attr_mask;
    uint32_t tex_mask_ps;
    uint32_t tex_mask_vs;
    uint32_t ubuf_mask;
} xctx;

static int is_ident_start(unsigned char c) {
    return isalpha(c) || c == '_';
}

static int is_ident_char(unsigned char c) {
    return isalnum(c) || c == '_';
}

static const char *skip_ws(const char *p) {
    while (*p && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')) ++p;
    return p;
}

static const char *skip_hws(const char *p) {
    while (*p && (*p == ' ' || *p == '\t')) ++p;
    return p;
}

static void add_rename(xctx *c, const char *from, const char *to) {
    if (c->rename_count >= 128) return;
    snprintf(c->renames[c->rename_count].from, sizeof c->renames[0].from, "%s", from);
    snprintf(c->renames[c->rename_count].to, sizeof c->renames[0].to, "%s", to);
    c->rename_count++;
}

static const char *find_rename(const xctx *c, const char *ident) {
    for (int i = 0; i < c->rename_count; ++i) {
        if (!strcmp(c->renames[i].from, ident)) return c->renames[i].to;
    }
    return NULL;
}

static const smp_var *find_smp(const xctx *c, const char *ident) {
    for (int i = 0; i < c->smp_count; ++i) {
        if (!strcmp(c->smps[i].name, ident)) return &c->smps[i];
    }
    return NULL;
}

static int is_bool_array_sym(const xctx *c, const char *ident) {
    for (int i = 0; i < c->bool_sym_count; ++i) {
        if (!strcmp(c->bool_syms[i].from, ident)) return 1;
    }
    return 0;
}

static const char *glsl_type_to_msl(const char *t) {
    if (!strcmp(t, "vec2")) return "float2";
    if (!strcmp(t, "vec3")) return "float3";
    if (!strcmp(t, "vec4")) return "float4";
    if (!strcmp(t, "ivec2")) return "int2";
    if (!strcmp(t, "ivec3")) return "int3";
    if (!strcmp(t, "ivec4")) return "int4";
    if (!strcmp(t, "uvec2")) return "uint2";
    if (!strcmp(t, "uvec3")) return "uint3";
    if (!strcmp(t, "uvec4")) return "uint4";
    if (!strcmp(t, "bvec2")) return "bool2";
    if (!strcmp(t, "bvec3")) return "bool3";
    if (!strcmp(t, "bvec4")) return "bool4";
    if (!strcmp(t, "mat2")) return "float2x2";
    if (!strcmp(t, "mat3")) return "float3x3";
    if (!strcmp(t, "mat4")) return "float4x4";
    if (!strcmp(t, "float")) return "float";
    if (!strcmp(t, "int")) return "int";
    if (!strcmp(t, "uint")) return "uint";
    if (!strcmp(t, "bool")) return "bool";
    return t;
}

/* ----------------------------------------------------------- helper preamble */
static void emit_preamble(sbuf *out, const xctx *c) {
    sb_puts(out,
        "#include <metal_stdlib>\n"
        "using namespace metal;\n\n"
        "struct s2r_ubool { int x; int _p0; int _p1; int _p2; };\n"
        "static inline float s2r_mod(float x, float y) { return x - y * floor(x / y); }\n"
        "static inline float2 s2r_mod(float2 x, float2 y) { return x - y * floor(x / y); }\n"
        "static inline float3 s2r_mod(float3 x, float3 y) { return x - y * floor(x / y); }\n"
        "static inline float4 s2r_mod(float4 x, float4 y) { return x - y * floor(x / y); }\n"
        "static inline float2 s2r_mod(float2 x, float y) { return x - y * floor(x / y); }\n"
        "static inline float3 s2r_mod(float3 x, float y) { return x - y * floor(x / y); }\n"
        "static inline float4 s2r_mod(float4 x, float y) { return x - y * floor(x / y); }\n"
        "static inline float s2r_atan(float x) { return atan(x); }\n"
        "static inline float2 s2r_atan(float2 x) { return atan(x); }\n"
        "static inline float3 s2r_atan(float3 x) { return atan(x); }\n"
        "static inline float4 s2r_atan(float4 x) { return atan(x); }\n"
        "static inline float s2r_atan(float y, float x) { return atan2(y, x); }\n"
        "static inline float2 s2r_atan(float2 y, float2 x) { return atan2(y, x); }\n"
        "static inline float3 s2r_atan(float3 y, float3 x) { return atan2(y, x); }\n"
        "static inline float4 s2r_atan(float4 y, float4 x) { return atan2(y, x); }\n"
        "static inline float4 s2r_tex(texture2d<float> t, sampler s, float2 uv) { return t.sample(s, uv); }\n"
        "static inline float4 s2r_tex(texture2d<float> t, sampler s, float2 uv, float b) { return t.sample(s, uv, bias(b)); }\n"
        "static inline float4 s2r_tex(texturecube<float> t, sampler s, float3 uv) { return t.sample(s, uv); }\n"
        "static inline float4 s2r_tex(texturecube<float> t, sampler s, float3 uv, float b) { return t.sample(s, uv, bias(b)); }\n"
        "static inline float4 s2r_tex(texture3d<float> t, sampler s, float3 uv) { return t.sample(s, uv); }\n"
        "static inline float4 s2r_tex(texture3d<float> t, sampler s, float3 uv, float b) { return t.sample(s, uv, bias(b)); }\n"
        "static inline float4 s2r_texlod(texture2d<float> t, sampler s, float2 uv, float l) { return t.sample(s, uv, level(l)); }\n"
        "static inline float4 s2r_texlod(texturecube<float> t, sampler s, float3 uv, float l) { return t.sample(s, uv, level(l)); }\n"
        "static inline float4 s2r_texlod(texture3d<float> t, sampler s, float3 uv, float l) { return t.sample(s, uv, level(l)); }\n"
        "static inline float4 s2r_texgrad(texture2d<float> t, sampler s, float2 uv, float2 dx, float2 dy) { return t.sample(s, uv, gradient2d(dx, dy)); }\n"
        "static inline float4 s2r_texgrad(texturecube<float> t, sampler s, float3 uv, float3 dx, float3 dy) { return t.sample(s, uv, gradientcube(dx, dy)); }\n"
        "static inline float4 s2r_texgrad(texture3d<float> t, sampler s, float3 uv, float3 dx, float3 dy) { return t.sample(s, uv, gradient3d(dx, dy)); }\n"
        "static inline float4 s2r_texproj(texture2d<float> t, sampler s, float3 uv) { return t.sample(s, uv.xy / uv.z); }\n"
        "static inline float4 s2r_texproj(texture2d<float> t, sampler s, float4 uv) { return t.sample(s, uv.xy / uv.w); }\n"
        "static inline float4 s2r_texproj(texture3d<float> t, sampler s, float4 uv) { return t.sample(s, uv.xyz / uv.w); }\n"
        "static inline float4 s2r_texproj(texture2d<float> t, sampler s, float3 uv, float b) { return t.sample(s, uv.xy / uv.z, bias(b)); }\n"
        "static inline float4 s2r_texproj(texture2d<float> t, sampler s, float4 uv, float b) { return t.sample(s, uv.xy / uv.w, bias(b)); }\n"
        "static inline int2 s2r_texsize(texture2d<float> t, int l) { return int2(int(t.get_width(uint(l))), int(t.get_height(uint(l)))); }\n"
        "static inline int3 s2r_texsize(texture3d<float> t, int l) { return int3(int(t.get_width(uint(l))), int(t.get_height(uint(l))), int(t.get_depth(uint(l)))); }\n"
        "static inline int2 s2r_texsize(texturecube<float> t, int l) { return int2(int(t.get_width(uint(l))), int(t.get_height(uint(l)))); }\n"
        "static inline float4 s2r_texfetch(texture2d<float> t, int2 p, int l) { return t.read(uint2(max(p, int2(0))), uint(l)); }\n"
        "static inline float4 s2r_texfetch(texture3d<float> t, int3 p, int l) { return t.read(uint3(max(p, int3(0))), uint(l)); }\n"
        "static inline float4 s2r_decode(float4 v, int mode) {\n"
        "    if (mode == 1) return v.zyxw;\n"
        "    if (mode == 2) return floor(v * 255.0f + 0.5f);\n"
        "    if (mode == 3) return float4(floor(v.xy * 32767.0f + 0.5f), 0.0f, 1.0f);\n"
        "    if (mode == 4) return floor(v * 32767.0f + 0.5f);\n"
        "    if (mode == 5) return float4(floor(v.xyz * 1023.0f + 0.5f), 1.0f);\n"
        "    return v;\n"
        "}\n"
        "static inline bool2 s2r_lessThan(float2 a, float2 b) { return a < b; }\n"
        "static inline bool3 s2r_lessThan(float3 a, float3 b) { return a < b; }\n"
        "static inline bool4 s2r_lessThan(float4 a, float4 b) { return a < b; }\n"
        "static inline bool2 s2r_lessThanEqual(float2 a, float2 b) { return a <= b; }\n"
        "static inline bool3 s2r_lessThanEqual(float3 a, float3 b) { return a <= b; }\n"
        "static inline bool4 s2r_lessThanEqual(float4 a, float4 b) { return a <= b; }\n"
        "static inline bool2 s2r_greaterThan(float2 a, float2 b) { return a > b; }\n"
        "static inline bool3 s2r_greaterThan(float3 a, float3 b) { return a > b; }\n"
        "static inline bool4 s2r_greaterThan(float4 a, float4 b) { return a > b; }\n"
        "static inline bool2 s2r_greaterThanEqual(float2 a, float2 b) { return a >= b; }\n"
        "static inline bool3 s2r_greaterThanEqual(float3 a, float3 b) { return a >= b; }\n"
        "static inline bool4 s2r_greaterThanEqual(float4 a, float4 b) { return a >= b; }\n"
        "static inline bool2 s2r_equal(float2 a, float2 b) { return a == b; }\n"
        "static inline bool3 s2r_equal(float3 a, float3 b) { return a == b; }\n"
        "static inline bool4 s2r_equal(float4 a, float4 b) { return a == b; }\n"
        "static inline bool2 s2r_equal(int2 a, int2 b) { return a == b; }\n"
        "static inline bool3 s2r_equal(int3 a, int3 b) { return a == b; }\n"
        "static inline bool4 s2r_equal(int4 a, int4 b) { return a == b; }\n"
        "static inline bool2 s2r_notEqual(float2 a, float2 b) { return a != b; }\n"
        "static inline bool3 s2r_notEqual(float3 a, float3 b) { return a != b; }\n"
        "static inline bool4 s2r_notEqual(float4 a, float4 b) { return a != b; }\n"
        "static inline float4 s2r_mix_b(float4 a, float4 b, bool4 sel) { return select(a, b, sel); }\n"
        "static inline float3 s2r_mix_b(float3 a, float3 b, bool3 sel) { return select(a, b, sel); }\n"
        "static inline float2 s2r_mix_b(float2 a, float2 b, bool2 sel) { return select(a, b, sel); }\n"
        "static inline float s2r_mix_b(float a, float b, bool sel) { return sel ? b : a; }\n"
        "static inline float4 s2r_mix_b(float4 a, float4 b, float4 sel) { return mix(a, b, sel); }\n"
        "static inline float3 s2r_mix_b(float3 a, float3 b, float3 sel) { return mix(a, b, sel); }\n"
        "static inline float2 s2r_mix_b(float2 a, float2 b, float2 sel) { return mix(a, b, sel); }\n"
        "static inline float4 s2r_mix_b(float4 a, float4 b, float sel) { return mix(a, b, sel); }\n"
        "static inline float3 s2r_mix_b(float3 a, float3 b, float sel) { return mix(a, b, sel); }\n"
        "static inline float2 s2r_mix_b(float2 a, float2 b, float sel) { return mix(a, b, sel); }\n"
        "static inline float s2r_mix_b(float a, float b, float sel) { return mix(a, b, sel); }\n"
        "static inline bool2 s2r_not(bool2 v) { return !v; }\n"
        "static inline bool3 s2r_not(bool3 v) { return !v; }\n"
        "static inline bool4 s2r_not(bool4 v) { return !v; }\n"
        "\n");
    (void)c;
}

/* ----------------------------------------------------------- preprocess */
/* Strips #version, precision statements, #ifdef VULKAN ... #endif (taking the
 * Vulkan branch for clip-space Z [0,1] only by dropping GL z-remap, while
 * ignoring constant_id declarations since we emit #define constants). */
static char *preprocess_glsl(const char *defines, const char *body, xctx *c) {
    sbuf out;
    sb_init(&out, (defines ? strlen(defines) : 0) + (body ? strlen(body) : 0) + 1024);
    if (defines && *defines) {
        sb_puts(&out, defines);
        if (defines[strlen(defines) - 1] != '\n') sb_putc(&out, '\n');
    }
    int skip_depth = 0;
    int if_stack[32];
    int if_sp = 0;
    for (const char *p = body ? body : ""; *p;) {
        const char *eol = strchr(p, '\n');
        size_t n = eol ? (size_t)(eol - p + 1) : strlen(p);
        const char *t = skip_hws(p);
        size_t tn = (size_t)(p + n - t);
        if (tn >= 6 && !strncmp(t, "#ifdef", 6) && (tn == 6 || isspace((unsigned char)t[6]))) {
            const char *arg = skip_hws(t + 6);
            int is_vk = !strncmp(arg, "VULKAN", 6) && !is_ident_char((unsigned char)arg[6]);
            if (if_sp < 32) if_stack[if_sp++] = skip_depth;
            if (is_vk) skip_depth++;
            p += n;
            continue;
        }
        if (tn >= 7 && !strncmp(t, "#ifndef", 7) && (tn == 7 || isspace((unsigned char)t[7]))) {
            const char *arg = skip_hws(t + 7);
            int is_vk = !strncmp(arg, "VULKAN", 6) && !is_ident_char((unsigned char)arg[6]);
            if (if_sp < 32) if_stack[if_sp++] = skip_depth;
            if (is_vk) skip_depth++; /* Metal keeps D3D/Vulkan [0,1] depth, so skip GL remap! */
            p += n;
            continue;
        }
        if (tn >= 5 && !strncmp(t, "#else", 5) && (tn == 5 || isspace((unsigned char)t[5]))) {
            if (if_sp > 0) {
                int prev = if_stack[if_sp - 1];
                if (skip_depth > prev) skip_depth = prev;
                else skip_depth = prev + 1;
            }
            p += n;
            continue;
        }
        if (tn >= 6 && !strncmp(t, "#endif", 6) && (tn == 6 || isspace((unsigned char)t[6]))) {
            if (if_sp > 0) skip_depth = if_stack[--if_sp];
            p += n;
            continue;
        }
        if (skip_depth > 0) { p += n; continue; }
        if (tn >= 8 && !strncmp(t, "#version", 8)) { p += n; continue; }
        if (tn >= 10 && !strncmp(t, "precision ", 10)) { p += n; continue; }
        if (tn >= 13 && !strncmp(t, "#extension ", 11)) { p += n; continue; }
        if (strstr(t, "gl_PointSize") && strstr(t, "gl_PointSize") < t + tn) c->writes_pointsize = 1;
        sb_putn(&out, p, n);
        p += n;
    }
    return out.data;
}

/* ----------------------------------------------------------- parse top-level */
static void parse_ublock(xctx *c, const char *decl, const char *body_open, const char *body_close) {
    if (c->block_count >= MAX_BLOCKS) return;
    int binding = -1;
    const char *bp = strstr(decl, "binding");
    if (bp && bp < body_open) {
        bp = strchr(bp, '=');
        if (bp && bp < body_open) binding = atoi(bp + 1);
    }
    const char *up = strstr(decl, "uniform");
    if (!up || up >= body_open) return;
    const char *np = skip_ws(up + 7);
    char sname[64] = "";
    size_t k = 0;
    while (np < body_open && is_ident_char((unsigned char)*np) && k + 1 < sizeof sname) sname[k++] = *np++;
    sname[k] = '\0';
    if (!sname[0] || binding < 0) return;

    ublock_info *ub = &c->blocks[c->block_count++];
    memset(ub, 0, sizeof *ub);
    snprintf(ub->struct_name, sizeof ub->struct_name, "%s", sname);
    snprintf(ub->param_name, sizeof ub->param_name, "s2r_ub_%d", binding);
    ub->binding = binding;
    if (binding >= 0 && binding < 32) c->ubuf_mask |= 1u << binding;

    const char *p = body_open + 1;
    while (p < body_close && ub->field_count < 16) {
        p = skip_ws(p);
        if (p >= body_close) break;
        const char *semi = (const char *)memchr(p, ';', (size_t)(body_close - p));
        if (!semi) break;
        char stmt[256];
        size_t sl = (size_t)(semi - p);
        if (sl >= sizeof stmt) sl = sizeof stmt - 1;
        memcpy(stmt, p, sl);
        stmt[sl] = '\0';
        p = semi + 1;

        char type[32] = "", fname[64] = "";
        unsigned alen = 0;
        const char *sp = skip_ws(stmt);
        /* strip precision qualifiers */
        while (!strncmp(sp, "highp ", 6) || !strncmp(sp, "mediump ", 8) || !strncmp(sp, "lowp ", 5)) {
            while (*sp && !isspace((unsigned char)*sp)) ++sp;
            sp = skip_ws(sp);
        }
        if (sscanf(sp, "%31s %63[A-Za-z0-9_][%u]", type, fname, &alen) == 3) {
            /* array field */
        } else if (sscanf(sp, "%31s %63[A-Za-z0-9_]", type, fname) == 2) {
            alen = 0;
        } else {
            continue;
        }
        ublock_field *f = &ub->fields[ub->field_count++];
        snprintf(f->name, sizeof f->name, "%s", fname);
        f->array_len = (int)alen;
        char pname[64];
        snprintf(pname, sizeof pname, "%s", ub->param_name);
        if (!strcmp(type, "bool")) {
            snprintf(f->type, sizeof f->type, "s2r_ubool");
            f->is_bool_slot = 1;
            if (c->bool_sym_count < 16) {
                snprintf(c->bool_syms[c->bool_sym_count].from, sizeof c->bool_syms[0].from, "%s.%s", pname, fname);
                c->bool_sym_count++;
                /* also register bare field name */
                if (c->bool_sym_count < 16) {
                    snprintf(c->bool_syms[c->bool_sym_count].from, sizeof c->bool_syms[0].from, "%s", fname);
                    c->bool_sym_count++;
                }
            }
        } else {
            snprintf(f->type, sizeof f->type, "%s", glsl_type_to_msl(type));
        }
        char dst[128];
        snprintf(dst, sizeof dst, "%s.%s", pname, fname);
        add_rename(c, fname, dst);
    }
}

/* Converts a GLSL token stream (function body, initializer, or macro RHS) to MSL. */
static void translate_code(sbuf *out, const char *src, size_t len, const xctx *c, int is_macro_rhs) {
    const char *p = src;
    const char *end = src + len;
    while (p < end) {
        /* preserve single-line comments */
        if (p + 1 < end && p[0] == '/' && p[1] == '/') {
            const char *nl = (const char *)memchr(p, '\n', (size_t)(end - p));
            size_t cl = nl ? (size_t)(nl - p + 1) : (size_t)(end - p);
            sb_putn(out, p, cl);
            p += cl;
            continue;
        }
        /* preserve block comments */
        if (p + 1 < end && p[0] == '/' && p[1] == '*') {
            const char *close = strstr(p + 2, "*/");
            if (!close || close >= end) { sb_putn(out, p, (size_t)(end - p)); break; }
            size_t cl = (size_t)(close + 2 - p);
            sb_putn(out, p, cl);
            p += cl;
            continue;
        }
        /* keep #define macro name untouched; translate its RHS */
        if (!is_macro_rhs && *p == '#') {
            const char *nl = (const char *)memchr(p, '\n', (size_t)(end - p));
            const char *lend = nl ? nl + 1 : end;
            const char *dp = skip_hws(p + 1);
            if (!strncmp(dp, "define", 6) && isspace((unsigned char)dp[6])) {
                const char *mp = skip_hws(dp + 6);
                while (mp < lend && is_ident_char((unsigned char)*mp)) ++mp;
                /* function-like macro parameter list */
                if (mp < lend && *mp == '(') {
                    const char *cp = (const char *)memchr(mp, ')', (size_t)(lend - mp));
                    if (cp) mp = cp + 1;
                }
                sb_putn(out, p, (size_t)(mp - p));
                translate_code(out, mp, (size_t)(lend - mp), c, 1);
            } else {
                sb_putn(out, p, (size_t)(lend - p));
            }
            p = lend;
            continue;
        }
        /* handle array constructor syntax: vec4[N]( ... ) -> { ... } */
        if (is_ident_start((unsigned char)*p)) {
            const char *id = p;
            while (p < end && is_ident_char((unsigned char)*p)) ++p;
            size_t idl = (size_t)(p - id);
            char ident[128];
            if (idl >= sizeof ident) idl = sizeof ident - 1;
            memcpy(ident, id, idl);
            ident[idl] = '\0';

            /* drop precision qualifiers */
            if (!strcmp(ident, "highp") || !strcmp(ident, "mediump") || !strcmp(ident, "lowp")) {
                if (p < end && *p == ' ') ++p;
                continue;
            }
            /* const array literal: vec4[N](...) -> {...} */
            if (!strcmp(ident, "vec4") || !strcmp(ident, "vec3") || !strcmp(ident, "vec2") ||
                !strcmp(ident, "ivec4") || !strcmp(ident, "float")) {
                const char *q = skip_hws(p);
                if (q < end && *q == '[') {
                    const char *rb = (const char *)memchr(q, ']', (size_t)(end - q));
                    if (rb) {
                        const char *lp = skip_hws(rb + 1);
                        if (lp < end && *lp == '(') {
                            /* find matching ')' */
                            int depth = 1;
                            const char *rp = lp + 1;
                            while (rp < end && depth > 0) {
                                if (*rp == '(') depth++;
                                else if (*rp == ')') depth--;
                                if (depth > 0) rp++;
                            }
                            if (depth == 0) {
                                sb_putc(out, '{');
                                translate_code(out, lp + 1, (size_t)(rp - (lp + 1)), c, is_macro_rhs);
                                sb_putc(out, '}');
                                p = rp + 1;
                                continue;
                            }
                        }
                    }
                }
            }
            /* const -> constant for global/array declarations is handled by caller;
             * inside code, const is fine in MSL C++14. */
            /* s2r_epilogue() -> s2r_epilogue(s2r_out.ps_oC0, s2r_in.io_11_0, s2r_ub_3) */
            if (!strcmp(ident, "s2r_epilogue")) {
                const char *q = skip_hws(p);
                if (q < end && *q == '(') {
                    const char *rp = (const char *)memchr(q, ')', (size_t)(end - q));
                    if (rp && skip_ws(q + 1) == rp) {
                        sb_puts(out, "s2r_epilogue(s2r_out.ps_oC0, s2r_in.io_11_0, s2r_ub_3)");
                        p = rp + 1;
                        continue;
                    }
                }
            }
            /* s2r_rel(expr) -> s2r_rel(s2r_ub_0.vs_uniforms_vec4, expr) */
            if (!strcmp(ident, "s2r_rel") && c->has_s2r_rel && !c->pixel) {
                const char *q = skip_hws(p);
                if (q < end && *q == '(') {
                    sb_printf(out, "s2r_rel(s2r_ub_0.vs_uniforms_vec4, ");
                    p = q + 1;
                    continue;
                }
            }
            /* handle return; inside entry function */
            if (!is_macro_rhs && !strcmp(ident, "return")) {
                const char *q = skip_hws(p);
                if (q < end && *q == ';') {
                    sb_puts(out, "return s2r_out;");
                    p = q + 1;
                    continue;
                }
            }
            /* handle texture sampling builtins: rewrite first arg `smp` -> `smp, smp_smp` */
            int tex_fn = 0; /* 1: tex, 2: lod, 3: grad, 4: proj, 5: size, 6: fetch */
            if (!strcmp(ident, "texture") || !strcmp(ident, "texture2D") ||
                !strcmp(ident, "textureCube") || !strcmp(ident, "texture3D") ||
                !strcmp(ident, "texture2DBias") || !strcmp(ident, "textureCubeBias") ||
                !strcmp(ident, "texture3DBias")) tex_fn = 1;
            else if (!strcmp(ident, "textureLod") || !strcmp(ident, "texture2DLod") ||
                     !strcmp(ident, "textureCubeLod") || !strcmp(ident, "texture3DLod")) tex_fn = 2;
            else if (!strcmp(ident, "textureGrad") || !strcmp(ident, "texture2DGrad") ||
                     !strcmp(ident, "textureCubeGrad") || !strcmp(ident, "texture3DGrad")) tex_fn = 3;
            else if (!strcmp(ident, "textureProj") || !strcmp(ident, "texture2DProj") ||
                     !strcmp(ident, "texture3DProj")) tex_fn = 4;
            else if (!strcmp(ident, "textureSize")) tex_fn = 5;
            else if (!strcmp(ident, "texelFetch")) tex_fn = 6;
            if (tex_fn) {
                const char *q = skip_hws(p);
                if (q < end && *q == '(') {
                    const char *arg0 = skip_ws(q + 1);
                    const char *aend = arg0;
                    while (aend < end && is_ident_char((unsigned char)*aend)) ++aend;
                    char sname[64];
                    size_t sl = (size_t)(aend - arg0);
                    if (sl < sizeof sname) {
                        memcpy(sname, arg0, sl);
                        sname[sl] = '\0';
                        if (find_smp(c, sname)) {
                            static const char *const map[] = {
                                "", "s2r_tex", "s2r_texlod", "s2r_texgrad", "s2r_texproj", "s2r_texsize", "s2r_texfetch"
                            };
                            sb_puts(out, map[tex_fn]);
                            sb_putc(out, '(');
                            sb_puts(out, sname);
                            if (tex_fn <= 4) {
                                sb_puts(out, "_tex, ");
                                sb_puts(out, sname);
                                sb_puts(out, "_smp");
                            } else {
                                sb_puts(out, "_tex");
                            }
                            p = aend;
                            continue;
                        }
                    }
                }
            }
            /* scalar/vector builtins */
            if (!strcmp(ident, "discard")) { sb_puts(out, "discard_fragment"); continue; }
            if (!strcmp(ident, "inversesqrt")) { sb_puts(out, "rsqrt"); continue; }
            if (!strcmp(ident, "dFdx")) { sb_puts(out, "dfdx"); continue; }
            if (!strcmp(ident, "dFdy")) { sb_puts(out, "dfdy"); continue; }
            if (!strcmp(ident, "mod")) { sb_puts(out, "s2r_mod"); continue; }
            if (!strcmp(ident, "atan")) { sb_puts(out, "s2r_atan"); continue; }
            if (!strcmp(ident, "mix")) { sb_puts(out, "s2r_mix_b"); continue; }
            if (!strcmp(ident, "lessThan")) { sb_puts(out, "s2r_lessThan"); continue; }
            if (!strcmp(ident, "lessThanEqual")) { sb_puts(out, "s2r_lessThanEqual"); continue; }
            if (!strcmp(ident, "greaterThan")) { sb_puts(out, "s2r_greaterThan"); continue; }
            if (!strcmp(ident, "greaterThanEqual")) { sb_puts(out, "s2r_greaterThanEqual"); continue; }
            if (!strcmp(ident, "equal")) { sb_puts(out, "s2r_equal"); continue; }
            if (!strcmp(ident, "notEqual")) { sb_puts(out, "s2r_notEqual"); continue; }
            if (!strcmp(ident, "not")) { sb_puts(out, "s2r_not"); continue; }
            /* bool uniform array subscript: vs_uniforms_bool[idx] -> (s2r_ub_0.vs_uniforms_bool[idx].x != 0) */
            if (is_bool_array_sym(c, ident)) {
                const char *q = skip_hws(p);
                if (q < end && *q == '[') {
                    int depth = 1;
                    const char *rb = q + 1;
                    while (rb < end && depth > 0) {
                        if (*rb == '[') depth++;
                        else if (*rb == ']') depth--;
                        if (depth > 0) rb++;
                    }
                    if (depth == 0) {
                        const char *rn = find_rename(c, ident);
                        sb_putc(out, '(');
                        sb_puts(out, rn ? rn : ident);
                        sb_putc(out, '[');
                        translate_code(out, q + 1, (size_t)(rb - (q + 1)), c, is_macro_rhs);
                        sb_puts(out, "].x != 0)");
                        p = rb + 1;
                        continue;
                    }
                }
            }
            /* check renames (uniform fields, in/out varyings, gl_Position, etc.) */
            const char *rn = find_rename(c, ident);
            if (rn) { sb_puts(out, rn); continue; }
            /* check type renames */
            const char *mt = glsl_type_to_msl(ident);
            sb_puts(out, mt);
            continue;
        }
        /* copy non-ident char verbatim (also handle float literals without 'f' suffix cleanly: MSL accepts double-free float literals) */
        sb_putc(out, *p++);
    }
}

/* ----------------------------------------------------------- main entry */
static void fail_err(char *error, size_t cap, const char *fmt, ...) {
    if (!error || !cap) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(error, cap, fmt, ap);
    va_end(ap);
}

static const char *find_matching_brace(const char *open, const char *end) {
    int depth = 1;
    const char *p = open + 1;
    while (p < end && depth > 0) {
        if (p + 1 < end && p[0] == '/' && p[1] == '/') {
            const char *nl = (const char *)memchr(p, '\n', (size_t)(end - p));
            p = nl ? nl + 1 : end;
            continue;
        }
        if (p + 1 < end && p[0] == '/' && p[1] == '*') {
            const char *cl = strstr(p + 2, "*/");
            p = cl ? cl + 2 : end;
            continue;
        }
        if (*p == '{') depth++;
        else if (*p == '}') depth--;
        if (depth > 0) p++;
    }
    return depth == 0 ? p : NULL;
}

int s2r_glsl_to_msl(int pixel, const char *defines, const char *body,
                    s2r_msl_result *out, char *error, size_t error_cap) {
    if (!out || !body) { fail_err(error, error_cap, "null input"); return 0; }
    memset(out, 0, sizeof *out);

    xctx c;
    memset(&c, 0, sizeof c);
    c.pixel = pixel;

    char *src = preprocess_glsl(defines, body, &c);
    if (!src) { fail_err(error, error_cap, "out of memory"); return 0; }
    size_t src_len = strlen(src);
    const char *src_end = src + src_len;

    if (!pixel) {
        add_rename(&c, "gl_Position", "s2r_out.gl_Position");
        if (c.writes_pointsize) add_rename(&c, "gl_PointSize", "s2r_out.gl_PointSize");
    } else {
        add_rename(&c, "gl_FragCoord", "s2r_in.gl_FragCoord");
        add_rename(&c, "gl_FrontFacing", "s2r_in.gl_FrontFacing");
    }

    sbuf macros_buf, locals_buf, funcs_buf, main_buf, const_buf;
    sb_init(&macros_buf, 1024);
    sb_init(&locals_buf, 1024);
    sb_init(&funcs_buf, 2048);
    sb_init(&main_buf, 4096);
    sb_init(&const_buf, 1024);

    /* Walk top-level statements/declarations */
    const char *p = src;
    int saw_main = 0;
    while (p < src_end) {
        p = skip_ws(p);
        if (p >= src_end) break;

        /* comments */
        if (p + 1 < src_end && p[0] == '/' && p[1] == '/') {
            const char *nl = (const char *)memchr(p, '\n', (size_t)(src_end - p));
            p = nl ? nl + 1 : src_end;
            continue;
        }
        if (p + 1 < src_end && p[0] == '/' && p[1] == '*') {
            const char *cl = strstr(p + 2, "*/");
            p = cl ? cl + 2 : src_end;
            continue;
        }
        /* preprocessor directives (#define, etc.) */
        if (*p == '#') {
            const char *nl = (const char *)memchr(p, '\n', (size_t)(src_end - p));
            size_t ll = nl ? (size_t)(nl - p + 1) : (size_t)(src_end - p);
            sb_putn(&macros_buf, p, ll);
            p += ll;
            continue;
        }
        /* uniform block: layout(std140, binding = N) uniform NAME { ... }; */
        if (!strncmp(p, "layout(", 7)) {
            const char *open = (const char *)memchr(p, '{', (size_t)(src_end - p));
            const char *semi = (const char *)memchr(p, ';', (size_t)(src_end - p));
            const char *std = strstr(p, "std140");
            if (open && (!semi || open < semi) && std && std < open) {
                const char *close = find_matching_brace(open, src_end);
                if (!close) { fail_err(error, error_cap, "unclosed uniform block"); goto fail; }
                parse_ublock(&c, p, open, close);
                const char *after = skip_ws(close + 1);
                p = (after < src_end && *after == ';') ? after + 1 : close + 1;
                continue;
            }
        }
        /* layout(binding = B) uniform [highp] samplerTYPE NAME; */
        if (!strncmp(p, "layout(", 7)) {
            const char *semi = (const char *)memchr(p, ';', (size_t)(src_end - p));
            if (!semi) break;
            char line[512];
            size_t ll = (size_t)(semi - p);
            if (ll >= sizeof line) ll = sizeof line - 1;
            memcpy(line, p, ll);
            line[ll] = '\0';
            p = semi + 1;

            unsigned loc_or_bind = 0;
            char stype[32] = "", name[64] = "";
            if (strstr(line, "binding")) {
                const char *eq = strchr(line, '=');
                if (eq) loc_or_bind = (unsigned)atoi(eq + 1);
                const char *un = strstr(line, "uniform");
                if (un) {
                    const char *q = skip_ws(un + 7);
                    while (!strncmp(q, "highp ", 6) || !strncmp(q, "mediump ", 8) || !strncmp(q, "lowp ", 5)) {
                        while (*q && !isspace((unsigned char)*q)) ++q;
                        q = skip_ws(q);
                    }
                    if (sscanf(q, "%31s %63[A-Za-z0-9_]", stype, name) == 2 && !strncmp(stype, "sampler", 7)) {
                        if (c.smp_count < 32) {
                            smp_var *sv = &c.smps[c.smp_count++];
                            snprintf(sv->name, sizeof sv->name, "%s", name);
                            sv->binding = (int)loc_or_bind;
                            sv->kind = strstr(stype, "Cube") ? 1 : strstr(stype, "3D") ? 2 : strstr(stype, "Shadow") ? 3 : 0;
                            sv->slot = c.pixel ? (int)(loc_or_bind >= 4 ? loc_or_bind - 4 : loc_or_bind)
                                               : (int)(loc_or_bind >= 20 ? loc_or_bind - 20 : loc_or_bind);
                            if (c.pixel && sv->slot >= 0 && sv->slot < 16) c.tex_mask_ps |= 1u << sv->slot;
                            if (!c.pixel && sv->slot >= 0 && sv->slot < 4) c.tex_mask_vs |= 1u << sv->slot;
                        }
                    }
                }
                continue;
            }
            if (strstr(line, "location")) {
                const char *eq = strchr(line, '=');
                if (eq) loc_or_bind = (unsigned)atoi(eq + 1);
                const char *cp = strchr(line, ')');
                if (cp) {
                    const char *q = skip_ws(cp + 1);
                    int is_in = !strncmp(q, "in ", 3);
                    int is_out = !strncmp(q, "out ", 4);
                    if (is_in || is_out) {
                        q = skip_ws(q + (is_in ? 3 : 4));
                        while (!strncmp(q, "highp ", 6) || !strncmp(q, "mediump ", 8) || !strncmp(q, "lowp ", 5) ||
                               !strncmp(q, "flat ", 5) || !strncmp(q, "smooth ", 7) || !strncmp(q, "centroid ", 9)) {
                            while (*q && !isspace((unsigned char)*q)) ++q;
                            q = skip_ws(q);
                        }
                        if (sscanf(q, "%31s %63[A-Za-z0-9_]", stype, name) == 2) {
                            if (is_in && c.in_count < 32) {
                                io_var *v = &c.ins[c.in_count++];
                                snprintf(v->name, sizeof v->name, "%s", name);
                                v->loc = (int)loc_or_bind;
                                v->is_out = 0;
                                v->is_float = !strcmp(stype, "float");
                                if (!c.pixel && v->loc >= 0 && v->loc < 16) c.attr_mask |= 1u << v->loc;
                                char dst[128];
                                snprintf(dst, sizeof dst, "s2r_in.%s", name);
                                add_rename(&c, name, dst);
                            } else if (is_out && c.out_count < 32) {
                                io_var *v = &c.outs[c.out_count++];
                                snprintf(v->name, sizeof v->name, "%s", name);
                                v->loc = (int)loc_or_bind;
                                v->is_out = 1;
                                v->is_float = !strcmp(stype, "float");
                                if (c.pixel && v->loc >= 0 && v->loc < 4) c.color_outs |= 1u << v->loc;
                                char dst[128];
                                snprintf(dst, sizeof dst, "s2r_out.%s", name);
                                add_rename(&c, name, dst);
                            }
                        }
                    }
                }
                continue;
            }
            continue;
        }
        /* bare out vec4 ps_oC0; or out float ps_oDepth; or in highp vec4 io_...; */
        if (!strncmp(p, "out ", 4) || !strncmp(p, "in ", 3)) {
            const char *semi = (const char *)memchr(p, ';', (size_t)(src_end - p));
            if (!semi) break;
            char line[256];
            size_t ll = (size_t)(semi - p);
            if (ll >= sizeof line) ll = sizeof line - 1;
            memcpy(line, p, ll);
            line[ll] = '\0';
            p = semi + 1;
            int is_out = !strncmp(line, "out ", 4);
            const char *q = skip_ws(line + (is_out ? 4 : 3));
            while (!strncmp(q, "highp ", 6) || !strncmp(q, "mediump ", 8) || !strncmp(q, "lowp ", 5)) {
                while (*q && !isspace((unsigned char)*q)) ++q;
                q = skip_ws(q);
            }
            char stype[32] = "", name[64] = "";
            if (sscanf(q, "%31s %63[A-Za-z0-9_]", stype, name) == 2) {
                if (is_out && c.pixel && !strcmp(name, "ps_oDepth")) {
                    c.writes_depth = 1;
                    add_rename(&c, "ps_oDepth", "s2r_out.ps_oDepth");
                } else if (is_out && c.pixel && !strncmp(name, "ps_oC", 5)) {
                    int idx = atoi(name + 5);
                    if (idx >= 0 && idx < 4 && c.out_count < 32) {
                        io_var *v = &c.outs[c.out_count++];
                        snprintf(v->name, sizeof v->name, "%s", name);
                        v->loc = idx;
                        v->is_out = 1;
                        v->is_float = 0;
                        c.color_outs |= 1u << idx;
                        char dst[128];
                        snprintf(dst, sizeof dst, "s2r_out.%s", name);
                        add_rename(&c, name, dst);
                    }
                } else if (!is_out && c.pixel && !strncmp(name, "io_", 3) && c.in_count < 32) {
                    unsigned u = 0, idx = 0;
                    if (sscanf(name, "io_%u_%u", &u, &idx) == 2) {
                        int loc = (u == 10 && idx < 2) ? (int)idx
                                : (u == 5 && idx < 8) ? (2 + (int)idx)
                                : (u == 11 && idx == 0) ? 10
                                : (11 + (int)((u * 3 + idx) % 5));
                        io_var *v = &c.ins[c.in_count++];
                        snprintf(v->name, sizeof v->name, "%s", name);
                        v->loc = loc;
                        v->is_out = 0;
                        v->is_float = !strcmp(stype, "float");
                        char dst[128];
                        snprintf(dst, sizeof dst, "s2r_in.%s", name);
                        add_rename(&c, name, dst);
                    }
                }
            }
            continue;
        }
        /* const array / const scalar at file scope */
        if (!strncmp(p, "const ", 6)) {
            const char *semi = (const char *)memchr(p, ';', (size_t)(src_end - p));
            if (!semi) break;
            sb_puts(&const_buf, "constant ");
            sb_putn(&const_buf, p + 6, (size_t)(semi + 1 - (p + 6)));
            sb_putc(&const_buf, '\n');
            p = semi + 1;
            continue;
        }
        /* functions vs global variable declarations */
        const char *semi = (const char *)memchr(p, ';', (size_t)(src_end - p));
        const char *open = (const char *)memchr(p, '{', (size_t)(src_end - p));
        if (open && (!semi || open < semi)) {
            const char *close = find_matching_brace(open, src_end);
            if (!close) { fail_err(error, error_cap, "unclosed function brace"); goto fail; }
            const char *sig_end = open;
            char sig[256];
            size_t sl = (size_t)(sig_end - p);
            if (sl >= sizeof sig) sl = sizeof sig - 1;
            memcpy(sig, p, sl);
            sig[sl] = '\0';
            if (strstr(sig, "void main")) {
                saw_main = 1;
                sb_putn(&main_buf, open + 1, (size_t)(close - (open + 1)));
            } else if (strstr(sig, "s2r_decode")) {
                c.has_s2r_decode = 1; /* already emitted in preamble */
            } else if (strstr(sig, "s2r_epilogue")) {
                c.has_s2r_epilogue = 1; /* emitted verbatim below without rename clashes */
            } else if (strstr(sig, "s2r_rel")) {
                c.has_s2r_rel = 1;
                const char *lt = strstr(open + 1, "< ");
                if (lt && lt < close) c.vs_rel_size = atoi(lt + 2);
            } else {
                sb_putn(&funcs_buf, p, (size_t)(close + 1 - p));
                sb_putc(&funcs_buf, '\n');
            }
            p = close + 1;
            continue;
        }
        /* global variable declaration -> move inside entry point */
        if (semi) {
            sb_putn(&locals_buf, p, (size_t)(semi + 1 - p));
            sb_putc(&locals_buf, '\n');
            p = semi + 1;
            continue;
        }
        break;
    }

    if (!saw_main) {
        fail_err(error, error_cap, "missing void main()");
        goto fail;
    }

    /* Assemble complete MSL source */
    sbuf msl;
    sb_init(&msl, src_len * 2 + 4096);
    emit_preamble(&msl, &c);

    /* Translated macros (needed by s2r_epilogue and entry body) */
    translate_code(&msl, macros_buf.data, macros_buf.len, &c, 0);
    sb_putc(&msl, '\n');

    /* Uniform structs */
    for (int i = 0; i < c.block_count; ++i) {
        const ublock_info *ub = &c.blocks[i];
        sb_printf(&msl, "struct %s {\n", ub->struct_name);
        for (int j = 0; j < ub->field_count; ++j) {
            const ublock_field *f = &ub->fields[j];
            if (f->array_len > 0)
                sb_printf(&msl, "    %s %s[%d];\n", f->type, f->name, f->array_len);
            else
                sb_printf(&msl, "    %s %s;\n", f->type, f->name);
        }
        sb_puts(&msl, "};\n\n");
    }

    /* Global constant arrays */
    if (const_buf.len > 0) {
        translate_code(&msl, const_buf.data, const_buf.len, &c, 0);
        sb_putc(&msl, '\n');
    }

    /* Stage I/O structs */
    if (!pixel) {
        sb_puts(&msl, "struct S2R_VSIn {\n");
        for (int i = 0; i < c.in_count; ++i) {
            sb_printf(&msl, "    %s %s [[attribute(%d)]];\n",
                      c.ins[i].is_float ? "float" : "float4", c.ins[i].name, c.ins[i].loc);
        }
        sb_puts(&msl, "};\n\nstruct S2R_VSOut {\n    float4 gl_Position [[position]];\n");
        if (c.writes_pointsize) sb_puts(&msl, "    float gl_PointSize [[point_size]];\n");
        for (int i = 0; i < c.out_count; ++i) {
            sb_printf(&msl, "    float4 %s [[user(loc%d)]];\n", c.outs[i].name, c.outs[i].loc);
        }
        sb_puts(&msl, "};\n\n");
    } else {
        int has_fog_in = 0;
        for (int i = 0; i < c.in_count; ++i) {
            if (c.ins[i].loc == 10 || !strcmp(c.ins[i].name, "io_11_0")) { has_fog_in = 1; break; }
        }
        sb_puts(&msl, "struct S2R_PSIn {\n    float4 gl_FragCoord [[position]];\n    bool gl_FrontFacing [[front_facing]];\n");
        for (int i = 0; i < c.in_count; ++i) {
            sb_printf(&msl, "    float4 %s [[user(loc%d)]];\n", c.ins[i].name, c.ins[i].loc);
        }
        if (c.has_s2r_epilogue && !has_fog_in) {
            sb_puts(&msl, "    float4 io_11_0 [[user(loc10)]];\n");
        }
        sb_puts(&msl, "};\n\nstruct S2R_PSOut {\n");
        for (int i = 0; i < c.out_count; ++i) {
            sb_printf(&msl, "    float4 %s [[color(%d)]];\n", c.outs[i].name, c.outs[i].loc);
        }
        if (c.writes_depth) sb_puts(&msl, "    float ps_oDepth [[depth(any)]];\n");
        sb_puts(&msl, "};\n\n");
    }

    /* Emit s2r_rel / s2r_epilogue cleanly without rename clashes */
    if (c.has_s2r_rel && !pixel) {
        sb_printf(&msl,
            "static inline float4 s2r_rel(constant float4 *vs_uniforms_vec4, int i) {\n"
            "    return (i >= 0 && i < %d) ? vs_uniforms_vec4[i] : float4(0.0f);\n"
            "}\n\n", c.vs_rel_size > 0 ? c.vs_rel_size : 256);
    }
    if (c.has_s2r_epilogue && pixel && (c.ubuf_mask & (1u << 3))) {
        sb_puts(&msl,
            "static inline void s2r_epilogue(thread float4 &c0, float4 fog_in, constant S2R_PORT &port) {\n"
            "    if (S2R_FOG != 0) {\n"
            "        float fc = fog_in.x;\n"
            "        float ff = S2R_FOG == 2 ? exp(-port.port_fog.z * fc) :\n"
            "                   S2R_FOG == 3 ? exp(-(port.port_fog.z * fc) * (port.port_fog.z * fc)) :\n"
            "                   (port.port_fog.x - fc) * port.port_fog.y;\n"
            "        c0.rgb = mix(port.port_fog_color.rgb, c0.rgb, clamp(ff, 0.0f, 1.0f));\n"
            "    }\n"
            "    if (S2R_ALPHA_FUNC != 0) {\n"
            "        float a = floor(clamp(c0.a, 0.0f, 1.0f) * 255.0f + 0.5f), r = port.port_alpha.x;\n"
            "        bool pass = S2R_ALPHA_FUNC == 2 ? a < r : S2R_ALPHA_FUNC == 3 ? a == r :\n"
            "                    S2R_ALPHA_FUNC == 4 ? a <= r : S2R_ALPHA_FUNC == 5 ? a > r :\n"
            "                    S2R_ALPHA_FUNC == 6 ? a != r : S2R_ALPHA_FUNC == 7 ? a >= r : false;\n"
            "        if (!pass) discard_fragment();\n"
            "    }\n"
            "}\n\n");
    }

    /* Other helper functions */
    if (funcs_buf.len > 0) {
        translate_code(&msl, funcs_buf.data, funcs_buf.len, &c, 0);
        sb_putc(&msl, '\n');
    }

    /* Entry point signature */
    if (!pixel) {
        sb_puts(&msl, "vertex S2R_VSOut s2r_vs_main(S2R_VSIn s2r_in [[stage_in]]");
    } else {
        sb_puts(&msl, "fragment S2R_PSOut s2r_ps_main(S2R_PSIn s2r_in [[stage_in]]");
    }
    for (int i = 0; i < c.block_count; ++i) {
        const ublock_info *ub = &c.blocks[i];
        sb_printf(&msl, ",\n    constant %s &%s [[buffer(%d)]]", ub->struct_name, ub->param_name, ub->binding);
    }
    for (int i = 0; i < c.smp_count; ++i) {
        const smp_var *sv = &c.smps[i];
        const char *tt = sv->kind == 1 ? "texturecube<float>" : sv->kind == 2 ? "texture3d<float>" : "texture2d<float>";
        sb_printf(&msl, ",\n    %s %s_tex [[texture(%d)]], sampler %s_smp [[sampler(%d)]]",
                  tt, sv->name, sv->slot, sv->name, sv->slot);
    }
    sb_puts(&msl, ") {\n");
    if (!pixel) {
        sb_puts(&msl, "    S2R_VSOut s2r_out;\n    s2r_out.gl_Position = float4(0.0f, 0.0f, 0.0f, 1.0f);\n");
        if (c.writes_pointsize) sb_puts(&msl, "    s2r_out.gl_PointSize = 1.0f;\n");
    } else {
        sb_puts(&msl, "    S2R_PSOut s2r_out;\n");
        for (int i = 0; i < c.out_count; ++i) {
            sb_printf(&msl, "    s2r_out.%s = float4(0.0f);\n", c.outs[i].name);
        }
        if (c.writes_depth) sb_puts(&msl, "    s2r_out.ps_oDepth = 0.0f;\n");
    }

    /* Moved globals as locals inside entry point */
    if (locals_buf.len > 0) {
        translate_code(&msl, locals_buf.data, locals_buf.len, &c, 0);
    }

    /* Main body */
    translate_code(&msl, main_buf.data, main_buf.len, &c, 0);
    sb_puts(&msl, "\n    return s2r_out;\n}\n");

    if (msl.oom) {
        sb_free(&msl);
        fail_err(error, error_cap, "out of memory");
        goto fail;
    }

    out->msl = msl.data;
    out->tex_mask_ps = c.tex_mask_ps;
    out->tex_mask_vs = c.tex_mask_vs;
    out->attr_mask = c.attr_mask;
    out->ubuf_mask = c.ubuf_mask;
    out->writes_depth = c.writes_depth;
    out->writes_pointsize = c.writes_pointsize;
    out->color_outs = c.color_outs;
    out->bool_count = c.bool_sym_count;

    free(src);
    sb_free(&macros_buf);
    sb_free(&locals_buf);
    sb_free(&funcs_buf);
    sb_free(&main_buf);
    sb_free(&const_buf);
    return 1;

fail:
    free(src);
    sb_free(&macros_buf);
    sb_free(&locals_buf);
    sb_free(&funcs_buf);
    sb_free(&main_buf);
    sb_free(&const_buf);
    return 0;
}

void s2r_msl_result_free(s2r_msl_result *res) {
    if (!res) return;
    free(res->msl);
    memset(res, 0, sizeof *res);
}
