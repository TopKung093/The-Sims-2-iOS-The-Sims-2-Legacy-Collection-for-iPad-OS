/* Pure-C GLSL ES 310 -> Metal Shading Language (MSL) transpiler for The Sims 2
 * native Metal backend (ios/s2r_metal.m).
 *
 * Consumes the exact GLSL body emitted by android/render/s2r_translate.c
 * (with variant #defines prepended) so every MojoShader/Sims 2 fix (TEXCRD,
 * NRM, EXPP, synthetic CTAB, guard_relative, fix_vignette_atlas, texbem,
 * alpha test, fog, vertex decoding) carries over verbatim with zero external
 * dependencies.
 */
#ifndef S2R_METAL_GLSL_H
#define S2R_METAL_GLSL_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct s2r_msl_result {
    char *msl;            /* malloc'd complete MSL source */
    uint32_t tex_mask_ps; /* bit per [[texture(n)]] used by PS (0..15) */
    uint32_t tex_mask_vs; /* bit per [[texture(n)]] used by VS (0..3) */
    uint32_t attr_mask;   /* bit per [[attribute(n)]] declared by VS (0..15) */
    uint32_t ubuf_mask;   /* bit per [[buffer(b)]] uniform block (0..3) */
    int writes_depth;     /* 1 if PS writes ps_oDepth */
    int writes_pointsize; /* 1 if VS writes gl_PointSize */
    uint32_t color_outs;  /* bitmask of color attachments written (bit 0..3) */
    int bool_count;       /* number of bool arrays converted to 16-byte slots */
} s2r_msl_result;

/* Translates a GLSL ES 310 body (plus optional #define lines) into MSL.
 * `pixel`: 0 for vertex shader (entry: s2r_vs_main), 1 for fragment shader
 * (entry: s2r_ps_main). Returns 1 on success, 0 on failure (reason in error). */
int s2r_glsl_to_msl(int pixel, const char *defines, const char *body,
                    s2r_msl_result *out, char *error, size_t error_cap);

void s2r_msl_result_free(s2r_msl_result *res);

#ifdef __cplusplus
}
#endif

#endif /* S2R_METAL_GLSL_H */
