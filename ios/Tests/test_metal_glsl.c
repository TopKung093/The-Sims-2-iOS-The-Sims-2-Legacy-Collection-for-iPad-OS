/* Host unit tests for ios/s2r_metal_glsl.c (GLSL ES 310 -> MSL transpiler). */
#include "../s2r_metal_glsl.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_pass = 0;
static int g_fail = 0;

#define CHECK(cond, msg) do { \
    if (cond) { g_pass++; } \
    else { fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, msg); g_fail++; } \
} while (0)

static void test_vertex_shader_with_rel_and_bool(void) {
    const char *defs =
        "#define S2R_IN_0 0\n"
        "#define S2R_IN_1 1\n"
        "#define S2R_IN_2 2\n"
        "#define S2R_FOG_DEPTH 0\n";
    const char *body =
        "layout(std140, binding = 3) uniform S2R_PORT { vec4 port_flip; vec4 port_alpha; vec4 port_fog_color; vec4 port_vpos; vec4 port_fog; };\n"
        "#define vpFlip port_flip.x\n"
        "layout(std140, binding = 0) uniform S2R_VS_CONST {\n"
        "\tvec4 vs_uniforms_vec4[120];\n"
        "\tivec4 vs_uniforms_ivec4[2];\n"
        "\tbool vs_uniforms_bool[4];\n"
        "};\n"
        "#define vs_c0 vs_uniforms_vec4[0]\n"
        "#define vs_b0 vs_uniforms_bool[0]\n"
        "layout(location = 0) in vec4 s2r_in_0;\n"
        "vec4 vs_v0;\n"
        "layout(location = 1) in vec4 s2r_in_1;\n"
        "vec4 vs_v1;\n"
        "layout(location = 2) in vec4 s2r_in_2;\n"
        "vec4 vs_v2;\n"
        "layout(location = 0) out highp vec4 io_10_0;\n"
        "layout(location = 2) out highp vec4 io_5_0;\n"
        "layout(location = 10) out highp vec4 io_11_0;\n"
        "ivec4 vs_a0;\n"
        "const vec4 vs_const_array_0_2[2] = vec4[2](vec4(1.0, 2.0, 3.0, 4.0), vec4(0.5, 0.5, 0.5, 1.0));\n"
        "vec4 s2r_decode(vec4 v, int mode) { return v; }\n"
        "vec4 s2r_rel(int i) { return (i >= 0 && i < 120) ? vs_uniforms_vec4[i] : vec4(0.0); }\n"
        "void main() {\n"
        "\tio_10_0 = vec4(1.0);\n"
        "\tio_5_0 = vec4(0.0, 0.0, 0.0, 1.0);\n"
        "\tio_11_0 = vec4(0.0);\n"
        "\tvs_v0 = s2r_decode(s2r_in_0, S2R_IN_0);\n"
        "\tvs_v1 = s2r_decode(s2r_in_1, S2R_IN_1);\n"
        "\tvs_v2 = s2r_decode(s2r_in_2, S2R_IN_2);\n"
        "\tvs_a0.x = int(floor(vs_v2.x));\n"
        "\tvec4 bone = s2r_rel(38 + vs_a0.x * 3);\n"
        "\tif (vs_b0) { io_10_0 = bone + vs_const_array_0_2[0]; }\n"
        "\tgl_Position = vs_v0 * 1.0 + vs_c0;\n"
        "\tif (S2R_FOG_DEPTH != 0) io_11_0 = vec4(gl_Position.z);\n"
        "\tgl_Position.y = gl_Position.y * vpFlip;\n"
        "\tgl_Position.xy += port_flip.yz * gl_Position.w;\n"
        "#ifndef VULKAN\n"
        "\tgl_Position.z = gl_Position.z * 2.0 - gl_Position.w;\n"
        "#endif\n"
        "}\n";

    s2r_msl_result r;
    char err[256] = "";
    int ok = s2r_glsl_to_msl(0, defs, body, &r, err, sizeof err);
    CHECK(ok == 1, err[0] ? err : "vertex shader translation failed");
    if (ok) {
        CHECK(r.attr_mask == 0x7u, "attr_mask should include locations 0,1,2");
        CHECK((r.ubuf_mask & ((1u << 0) | (1u << 3))) == ((1u << 0) | (1u << 3)), "ubuf_mask should include 0 and 3");
        CHECK(r.bool_count > 0, "bool_count should be > 0 for std140 bool array");
        CHECK(strstr(r.msl, "vertex S2R_VSOut s2r_vs_main(") != NULL, "missing vertex entry point");
        CHECK(strstr(r.msl, "s2r_ubool vs_uniforms_bool[4];") != NULL, "bool array must use 16-byte s2r_ubool slots");
        CHECK(strstr(r.msl, ".x != 0)") != NULL, "bool array subscript must compare .x != 0");
        CHECK(strstr(r.msl, "s2r_rel(s2r_ub_0.vs_uniforms_vec4, 38 + vs_a0.x * 3)") != NULL, "s2r_rel call rewritten");
        CHECK(strstr(r.msl, "i < 120") != NULL, "s2r_rel bounds check preserved");
        CHECK(strstr(r.msl, "gl_Position.z * 2.0 - gl_Position.w") == NULL, "GL depth remap must be stripped for Metal [0,1]");
        CHECK(strstr(r.msl, "constant float4 vs_const_array_0_2[2] = {") != NULL, "const array literal converted to MSL");
        CHECK(strstr(r.msl, "s2r_out.gl_Position") != NULL, "gl_Position mapped to s2r_out");
    }
    s2r_msl_result_free(&r);
}

static void test_pixel_shader_with_samplers_and_epilogue(void) {
    const char *defs =
        "#define S2R_ALPHA_FUNC 5\n"
        "#define S2R_FOG 1\n";
    const char *body =
        "layout(std140, binding = 3) uniform S2R_PORT { vec4 port_flip; vec4 port_alpha; vec4 port_fog_color; vec4 port_vpos; vec4 port_fog; };\n"
        "#define vposFlip port_vpos.xy\n"
        "layout(std140, binding = 1) uniform S2R_PS_CONST {\n"
        "\tvec4 ps_uniforms_vec4[8];\n"
        "};\n"
        "#define ps_c0 clamp(ps_uniforms_vec4[0], -1.0, 1.0)\n"
        "layout(binding = 4) uniform highp sampler2D ps_s0;\n"
        "layout(binding = 5) uniform highp samplerCube ps_s1;\n"
        "layout(location = 0) in highp vec4 io_10_0;\n"
        "layout(location = 2) in highp vec4 io_5_0;\n"
        "out highp vec4 ps_oC0;\n"
        "vec4 ps_t0;\n"
        "void s2r_epilogue()\n{\n"
        "\tif (S2R_FOG != 0) { ps_oC0.rgb = mix(port_fog_color.rgb, ps_oC0.rgb, 1.0); }\n"
        "\tif (S2R_ALPHA_FUNC != 0) { discard; }\n"
        "}\n"
        "void main() {\n"
        "\tps_t0 = io_5_0;\n"
        "\tvec4 c = texture2D(ps_s0, ps_t0.xy);\n"
        "\tvec4 env = textureCube(ps_s1, ps_t0.xyz);\n"
        "\tvec2 sz = vec2(textureSize(ps_s0, 0));\n"
        "\tvec4 q = texelFetch(ps_s0, ivec2(0, 0), 0);\n"
        "\tfloat m = mod(ps_t0.x, 1.0);\n"
        "\tfloat a = atan(ps_t0.y, ps_t0.x);\n"
        "\tfloat r = inversesqrt(max(dot(c.xyz, c.xyz), 1e-6));\n"
        "\tvec3 dx = dFdx(c.rgb);\n"
        "\tvec4 vpos = vec4(gl_FragCoord.x * port_vpos.z, (gl_FragCoord.y * port_vpos.z * vposFlip.x) + vposFlip.y, gl_FragCoord.z, gl_FragCoord.w);\n"
        "\tif (gl_FrontFacing && m < -1.0) { s2r_epilogue(); return; }\n"
        "\tps_oC0 = c * env * ps_c0 + q + vec4(dx, a + r + sz.x + vpos.x) * io_10_0;\n"
        "\ts2r_epilogue();\n"
        "}\n";

    s2r_msl_result r;
    char err[256] = "";
    int ok = s2r_glsl_to_msl(1, defs, body, &r, err, sizeof err);
    CHECK(ok == 1, err[0] ? err : "pixel shader translation failed");
    if (ok) {
        CHECK(r.tex_mask_ps == 0x3u, "tex_mask_ps should include slots 0 and 1");
        CHECK(r.color_outs == 0x1u, "color_outs should include RT0");
        CHECK(strstr(r.msl, "fragment S2R_PSOut s2r_ps_main(") != NULL, "missing fragment entry point");
        CHECK(strstr(r.msl, "texture2d<float> ps_s0_tex [[texture(0)]], sampler ps_s0_smp [[sampler(0)]]") != NULL, "sampler0 mapped to slot 0");
        CHECK(strstr(r.msl, "texturecube<float> ps_s1_tex [[texture(1)]], sampler ps_s1_smp [[sampler(1)]]") != NULL, "cube sampler1 mapped to slot 1");
        CHECK(strstr(r.msl, "s2r_tex(ps_s0_tex, ps_s0_smp, ps_t0.xy)") != NULL, "texture2D rewritten to s2r_tex");
        CHECK(strstr(r.msl, "s2r_tex(ps_s1_tex, ps_s1_smp, ps_t0.xyz)") != NULL, "textureCube rewritten to s2r_tex");
        CHECK(strstr(r.msl, "s2r_texsize(ps_s0_tex, 0)") != NULL, "textureSize rewritten to s2r_texsize");
        CHECK(strstr(r.msl, "s2r_texfetch(ps_s0_tex, int2(0, 0), 0)") != NULL, "texelFetch rewritten to s2r_texfetch");
        CHECK(strstr(r.msl, "s2r_mod(") != NULL, "mod rewritten to s2r_mod");
        CHECK(strstr(r.msl, "s2r_atan(") != NULL, "atan rewritten to s2r_atan");
        CHECK(strstr(r.msl, "rsqrt(") != NULL, "inversesqrt rewritten to rsqrt");
        CHECK(strstr(r.msl, "dfdx(") != NULL, "dFdx rewritten to dfdx");
        CHECK(strstr(r.msl, "s2r_in.gl_FragCoord") != NULL, "gl_FragCoord mapped");
        CHECK(strstr(r.msl, "s2r_in.gl_FrontFacing") != NULL, "gl_FrontFacing mapped");
        CHECK(strstr(r.msl, "float4 io_11_0 [[user(loc10)]];") != NULL, "io_11_0 synthesized for s2r_epilogue");
        CHECK(strstr(r.msl, "s2r_epilogue(s2r_out.ps_oC0, s2r_in.io_11_0, s2r_ub_3)") != NULL, "s2r_epilogue call rewritten");
        CHECK(strstr(r.msl, "return s2r_out;") != NULL, "early return rewritten to return s2r_out");
    }
    s2r_msl_result_free(&r);
}

static void test_std140_not_confused_by_later_block(void) {
    /* Regression: layout(location = 0) before layout(std140) must NOT be misparsed. */
    const char *body =
        "layout(location = 0) in vec4 s2r_in_0;\n"
        "layout(std140, binding = 3) uniform S2R_PORT { vec4 port_flip; vec4 port_alpha; vec4 port_fog_color; vec4 port_vpos; vec4 port_fog; };\n"
        "void main() { gl_Position = s2r_in_0 * port_flip; }\n";
    s2r_msl_result r;
    char err[256] = "";
    int ok = s2r_glsl_to_msl(0, "", body, &r, err, sizeof err);
    CHECK(ok == 1, err[0] ? err : "regression shader failed");
    CHECK(r.attr_mask == 1u, "attr_mask must contain bit 0");
    CHECK((r.ubuf_mask & (1u << 3)) != 0, "ubuf_mask must contain bit 3");
    s2r_msl_result_free(&r);
}

static void test_missing_main_fails_cleanly(void) {
    s2r_msl_result r;
    char err[256] = "";
    int ok = s2r_glsl_to_msl(1, "", "vec4 foo;", &r, err, sizeof err);
    CHECK(ok == 0, "missing main must return 0");
    CHECK(err[0] != '\0', "error message must be populated");
}

int main(void) {
    test_vertex_shader_with_rel_and_bool();
    test_pixel_shader_with_samplers_and_epilogue();
    test_std140_not_confused_by_later_block();
    test_missing_main_fails_cleanly();
    printf("test_metal_glsl: %d passed, %d failed\n", g_pass, g_fail);
    return g_fail == 0 ? 0 : 1;
}
