"""Build The Sims 2 Legacy Collection static library for iPadOS / iOS (ARM64)."""
import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import hashlib, json, os, re, shutil, subprocess, sys, time, zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
os.environ.setdefault("LOCALAPPDATA", "/tmp")
import build_android as B

def xcrun_path(tool, sdk="iphoneos"):
    return Path(subprocess.check_output(["xcrun", "--sdk", sdk, "--find", tool], text=True).strip())

def xcrun_sdk(sdk="iphoneos"):
    return Path(subprocess.check_output(["xcrun", "--sdk", sdk, "--show-sdk-path"], text=True).strip())

def patch_darwin_text(name: str, text: str) -> str:
    # 1. Mach-O section format ("__DATA,__void_shims")
    text = text.replace('section("void_shims")', 'section("__DATA,__void_shims")')
    if name == "recomp_types.h":
        text = text.replace(
            "#define ADDR(va)     ((uintptr_t)(uint32_t)(va) + (uintptr_t)VOID_GUEST_BASE)",
            "#define ADDR(va)     ((uintptr_t)(uint32_t)(va) + (uintptr_t)g_mem_base)"
        )
        text = text.replace(
            "#define GVA(p)       ((uint32_t)((uintptr_t)(p) - (uintptr_t)VOID_GUEST_BASE))",
            "#define GVA(p)       ((uint32_t)((uintptr_t)(p) - (uintptr_t)g_mem_base))"
        )
    if name == "memory.c":
        text = text.replace(
            "if (fault < (uintptr_t)VOID_GUEST_BASE ||\n        fault >= (uintptr_t)VOID_GUEST_BASE + (uintptr_t)VOID_GUEST_SPAN) return 0;\n    *guest_va = (uint32_t)(fault - (uintptr_t)VOID_GUEST_BASE);",
            "if (fault < (uintptr_t)g_mem_base ||\n        fault >= (uintptr_t)g_mem_base + (uintptr_t)VOID_GUEST_SPAN) return 0;\n    *guest_va = (uint32_t)(fault - (uintptr_t)g_mem_base);"
        )
        text = text.replace(
            """    if (got != want) {
        void_log("[void] guest window landed at %p instead of %p", got, want);
        munmap(got, VOID_GUEST_SPAN);
        return 0;
    }""",
            """    g_mem_base = (ptrdiff_t)(uintptr_t)got;
    if (got != want) {
        void_log("[void] guest window relocated dynamically to %p (requested %p)", got, want);
    }"""
        )
    if name == "main.c":
        text = text.replace(
            "uint32_t entry = base + MEM32(base + MEM32(base + 0x3C) + 0x28);",
            "uint32_t entry = base + MEM32(base + MEM32(base + 0x3C) + 0x28);\n"
            "        if (base == 0xA0000000u && entry != 0xA08248A3u) {\n"
            "            void_log(\"[void] main: overriding SteamStub entry %08X -> A08248A3\", entry);\n"
            "            entry = 0xA08248A3u;\n"
            "        }",
            1
        )
    if name == "pe.c":
        text = text.replace(
            "static int image_matches(",
            '#include <CommonCrypto/CommonCryptor.h>\n\nstatic void try_decrypt_steamstub31(uint32_t image_base, uint32_t orig_entry)\n{\n    uint32_t hdr_va = orig_entry - 0xF0u;\n    uint32_t enc[60], dec[60];\n    memcpy(enc, GPTR(hdr_va), sizeof(enc));\n\n    uint32_t key = enc[0];\n    if ((enc[1] ^ key) != 0xC0DEC0DFu) {\n        void_log("[void] steamstub: signature mismatch at %08X", hdr_va);\n        return;\n    }\n\n    dec[0] = key;\n    uint32_t k = key;\n    for (int i = 1; i < 60; ++i) {\n        dec[i] = enc[i] ^ k;\n        k = enc[i];\n    }\n\n    uint32_t oep_rva   = dec[8];\n    uint32_t flags     = dec[15];\n    uint32_t text_rva  = dec[18];\n    uint32_t text_size = dec[20];\n    void_log("[void] steamstub 3.1: oep=%08X appid=%u flags=%08X text=%08X+%08X",\n             oep_rva, dec[14], flags, text_rva, text_size);\n\n    if ((flags & 1u) || !text_rva || !text_size || (text_size % 16u) != 0u) return;\n\n    const uint8_t *hdr_bytes = (const uint8_t *)dec;\n    const uint8_t *aes_key   = hdr_bytes + 0x58;\n    const uint8_t *iv_enc    = hdr_bytes + 0x78;\n    const uint8_t *stolen    = hdr_bytes + 0x88;\n\n    uint8_t aes_iv[16];\n    size_t out_n = 0;\n    if (CCCrypt(kCCDecrypt, kCCAlgorithmAES, kCCOptionECBMode,\n                aes_key, kCCKeySizeAES256, NULL,\n                iv_enc, 16, aes_iv, 16, &out_n) != kCCSuccess) {\n        void_log("[void] steamstub: IV decrypt failed");\n        return;\n    }\n\n    size_t total = (size_t)text_size + 16u;\n    uint8_t *buf = (uint8_t *)malloc(total);\n    if (!buf) {\n        void_log("[void] steamstub: malloc(%zu) failed", total);\n        return;\n    }\n    uint8_t *dst = (uint8_t *)GPTR(image_base + text_rva);\n    memcpy(buf, stolen, 16u);\n    memcpy(buf + 16u, dst, text_size);\n\n    size_t dec_len = 0;\n    CCCryptorStatus st = CCCrypt(\n        kCCDecrypt, kCCAlgorithmAES, 0,\n        aes_key, kCCKeySizeAES256, aes_iv,\n        buf, total, buf, total, &dec_len\n    );\n    if (st == kCCSuccess) {\n        memcpy(dst, buf, text_size);\n    }\n    free(buf);\n    void_log("[void] steamstub AES-256 decrypt: status=%d out=%zu probe(A082E28E)=%02X",\n             (int)st, dec_len, (unsigned)MEM8(0xA082E28Eu));\n}\n\n' + "\nstatic int image_matches(",
            1
        )
        text = text.replace(
            "m->entry = entry_rva ? image_base + entry_rva : 0;",
            "m->entry = entry_rva ? image_base + entry_rva : 0;\n    if (spec->exe && m->entry != 0xA08248A3u) {\n        void_log(\"[void] overriding SteamStub entry %08X -> %08X\", m->entry, 0xA08248A3u);\n        try_decrypt_steamstub31(image_base, m->entry);\n        m->entry = 0xA08248A3u;\n    }",
            1
        )
        text = text.replace(
            "void_log(\"[void] unsupported image %s: restore the matching Legacy Collection 2025 images\", m->name);",
            "void_log(\"[void] unsupported image %s (got size=%zu crc=0x%08X, expected size=%u crc=0x%08X): restore the matching Legacy Collection 2025 images\", m->name, file_size, (uint32_t)crc32(0, file, (uInt)file_size), spec->bytes, spec->crc);"
        )
        text = text.replace('return size == spec->bytes && (uint32_t)crc32(0, data, (uInt)size) == spec->crc;', 'return (size == spec->bytes && (uint32_t)crc32(0, data, (uInt)size) == spec->crc) || (spec->exe && size == 18476376u && (uint32_t)crc32(0, data, (uInt)size) == 0x73A8AA0Fu) || (spec->exe && size == 18662696u && (uint32_t)crc32(0, data, (uInt)size) == 0xA7375602u);')
        text = text.replace(
            "extern const void_shim __start_void_shims[], __stop_void_shims[];",
            "#define __start_void_shims ((const void_shim *)s2_macho_shims_start)\n"
            "#define __stop_void_shims  ((const void_shim *)s2_macho_shims_stop)"
        )
    # 2. Mach-O __attribute__((alias("target"))) -> wrapper function
    text = re.sub(
        r'void\s+(sub_[0-9A-Fa-f]+)\s*\(\s*void\s*\)\s*__attribute__\(\(alias\("([^"]+)"\)\)\)\s*;',
        r'void \1(void) { \2(); }',
        text
    )
    # 3. Darwin pthread_setname_np takes 1 arg (current thread only)
    text = re.sub(r'pthread_setname_np\(\s*[^,]+,\s*([^)]+)\)', r'pthread_setname_np(\1)', text)
    # 4. Darwin threads.c signal/mcontext/stack compatibility
    if name == "s2r_core.c":
        text = text.replace(
            "        int swap = img->render_target;\n"
            "        for (uint32_t y = 0; y < h; ++y) {\n"
            "            const uint8_t *s = buf + (size_t)y * w * 4;\n"
            "            uint8_t *d = (uint8_t *)GPTR(dst_mem + y * dst_pitch);\n"
            "            for (uint32_t x = 0; x < w; ++x) {\n"
            "                d[4 * x] = s[4 * x + (swap ? 2 : 0)]; d[4 * x + 1] = s[4 * x + 1];\n"
            "                d[4 * x + 2] = s[4 * x + (swap ? 0 : 2)]; d[4 * x + 3] = src->format == 22 ? 255 : s[4 * x + 3];\n"
            "            }\n"
            "        }",
            "        int swap = img->render_target;\n"
            "        int offscreen_thumb = (src->format == 21) && img->render_target && !img->is_backbuffer && !img->screen_sized && w <= 512 && h <= 512;\n"
            "        for (uint32_t y = 0; y < h; ++y) {\n"
            "            const uint8_t *s = buf + (size_t)y * w * 4;\n"
            "            uint8_t *d = (uint8_t *)GPTR(dst_mem + y * dst_pitch);\n"
            "            for (uint32_t x = 0; x < w; ++x) {\n"
            "                uint8_t b = s[4 * x + (swap ? 2 : 0)];\n"
            "                uint8_t g = s[4 * x + 1];\n"
            "                uint8_t r = s[4 * x + (swap ? 0 : 2)];\n"
            "                uint8_t a = src->format == 22 ? 255 : s[4 * x + 3];\n"
            "                if (offscreen_thumb) {\n"
            "                    if (r <= 24 && g >= 240 && b <= 24) {\n"
            "                        r = 0; g = 0; b = 0; a = 0;\n"
            "                    } else {\n"
            "                        uint8_t _m = r > g ? r : g;\n"
            "                        if (b > _m) _m = b;\n"
            "                        if (_m > a) a = _m;\n"
            "                    }\n"
            "                }\n"
            "                d[4 * x] = b; d[4 * x + 1] = g;\n"
            "                d[4 * x + 2] = r; d[4 * x + 3] = a;\n"
            "            }\n"
            "        }",
            1
        )
        text = text.replace(
            "        if (px && s2r_read_rgba(src, rect, px)) {\n"
            "            ok = 1;",
            "        if (px && s2r_read_rgba(src, rect, px)) {\n"
            "            s2r_target _rt;\n"
            "            if (src->format == 21 && s2r_surface_target(src, &_rt) && _rt.img && _rt.img->render_target && !_rt.img->is_backbuffer && !_rt.img->screen_sized && w <= 512 && h <= 512) {\n"
            "                for (size_t _i = 0; _i < (size_t)w * (size_t)h; ++_i) {\n"
            "                    float _r = px[4 * _i], _g = px[4 * _i + 1], _b = px[4 * _i + 2], _a = px[4 * _i + 3];\n"
            "                    if (_r <= (24.0f / 255.0f) && _g >= (240.0f / 255.0f) && _b <= (24.0f / 255.0f)) {\n"
            "                        px[4 * _i] = 0.0f; px[4 * _i + 1] = 0.0f; px[4 * _i + 2] = 0.0f; px[4 * _i + 3] = 0.0f;\n"
            "                    } else {\n"
            "                        float _m = _r > _g ? _r : _g;\n"
            "                        if (_b > _m) _m = _b;\n"
            "                        if (_m > _a) px[4 * _i + 3] = _m;\n"
            "                    }\n"
            "                }\n"
            "            }\n"
            "            ok = 1;",
            1
        )
        text += "\nvoid s2r_set_cache_dir(const char *p) { if (p) snprintf(cache_dir, sizeof cache_dir, \"%s\", p); }\n"
    if name == "sims2_settings.c":
        text = text.replace(
            "static int render_scale = 100;",
            "static _Atomic int render_scale = 100;\nstatic _Atomic int ios_aspect_mode = 0;",
            1
        )
        text = text.replace(
            "static int ui_fsr,render_aa,render_upscaler;",
            "static _Atomic int ui_fsr;\nstatic _Atomic int render_aa;\nstatic _Atomic int render_upscaler;",
            1
        )
        text = text.replace(
            "int s2_fps_limit(void) { return fps_limit; }",
            "static int ios_live_sim_speed(void) {\n"
            "    unsigned ctx = atomic_load(&touch_context);\n"
            "    if (!(ctx & S2_TOUCH_LIVE) || (ctx & (S2_TOUCH_MODAL | S2_TOUCH_OPTIONS | S2_TOUCH_LOADING | S2_TOUCH_BUY | S2_TOUCH_BUILD))) return 0;\n"
            "    if (!void_vm_readable(0xA10CC2ACu, 4)) return 0;\n"
            "    uint32_t sim = MEM32(0xA10CC2ACu);\n"
            "    if (!sim || !void_vm_readable(sim, 0x40) || MEM32(sim) != 0xA0DCA99Cu) return 0;\n"
            "    uint32_t state = MEM32(sim + 0x3C), spd = state & 65535u;\n"
            "    return (state >> 16) ? 0 : (spd >= 2u && spd <= 4u ? (int)spd - 1 : 0);\n"
            "}\n"
            "int s2_fps_limit(void) {\n"
            "    int base = atomic_load(&fps_limit);\n"
            "    int spd = ios_live_sim_speed();\n"
            "    if (spd >= 2) return (base <= 0 || base > 30) ? 30 : base;\n"
            "    return base;\n"
            "}\n"
            "int s2_ios_effective_fps_limit(void) { return s2_fps_limit(); }",
            1
        )
        text = text.replace(
            "    /* UI magnification uses the game's own layout/drawing transform, never D3D Reset. */\n"
            "    *w = phys_w & ~1;\n"
            "    *h = phys_h & ~1;",
            "    /* UI magnification uses the game's own layout/drawing transform, never D3D Reset. */\n"
            "    int mode = atomic_load(&ios_aspect_mode);\n"
            "    int bw = phys_w & ~1, bh = phys_h & ~1;\n"
            "    if (mode == 1 && bw > 0 && bh > 0) {\n"
            "        if ((int64_t)bw * 3 >= (int64_t)bh * 4) { *h = bh; *w = (int)(((int64_t)bh * 4 / 3) & ~1); }\n"
            "        else { *w = bw; *h = (int)(((int64_t)bw * 3 / 4) & ~1); }\n"
            "    } else if (mode == 2 && bw > 0 && bh > 0) {\n"
            "        if ((int64_t)bw * 9 >= (int64_t)bh * 16) { *h = bh; *w = (int)(((int64_t)bh * 16 / 9) & ~1); }\n"
            "        else { *w = bw; *h = (int)(((int64_t)bw * 9 / 16) & ~1); }\n"
            "    } else {\n"
            "        *w = bw;\n"
            "        *h = bh;\n"
            "    }",
            1
        )
        text = text.replace(
            "    if (render_override) render_scale = clamp(atoi(render_override), 25, 200);",
            "    if (render_override) render_scale = clamp(atoi(render_override), 25, 200);\n"
            "    const char *aspect_override = getenv(\"S2_ASPECT_MODE\");\n"
            "    if (aspect_override) { int am = atoi(aspect_override); atomic_store(&ios_aspect_mode, am >= 0 && am <= 2 ? am : 0); }\n"
            "    const char *upscaler_override = getenv(\"S2_UPSCALER\");\n"
            "    if (upscaler_override) { int up = atoi(upscaler_override) != 0 ? 1 : 0; atomic_store(&render_upscaler, up); atomic_store(&ui_fsr, up); }\n"
            "    const char *fxaa_override = getenv(\"S2_FXAA\");\n"
            "    if (fxaa_override) { atomic_store(&render_aa, atoi(fxaa_override) != 0 ? 1 : 0); }\n"
            "    const char *msaa_override = getenv(\"S2_MSAA\");\n"
            "    if (msaa_override) { int ms = atoi(msaa_override); atomic_store(&render_msaa, (ms == 2 || ms == 4) ? ms : 0); }",
            1
        )
        text += (
            "\nvoid s2_ios_set_fps_limit(int fps) {\n"
            "    int v = fps <= 0 ? 0 : (fps < 15 ? 15 : (fps > 240 ? 240 : fps));\n"
            "    atomic_store(&fps_limit, v);\n"
            "    void_log(\"[ios-gfx] fps_limit=%d\", v);\n"
            "}\n"
            "void s2_ios_set_render_scale(int pct) {\n"
            "    int v = pct < 25 ? 25 : (pct > 200 ? 200 : pct);\n"
            "    atomic_store(&render_scale, v);\n"
            "    void_log(\"[ios-gfx] render_scale=%d%%\", v);\n"
            "}\n"
            "void s2_ios_set_upscaler(int enabled) {\n"
            "    int v = enabled ? 1 : 0;\n"
            "    atomic_store(&render_upscaler, v);\n"
            "    atomic_store(&ui_fsr, v);\n"
            "    void_log(\"[ios-gfx] upscaler=%d (ui_fsr=%d)\", v, v);\n"
            "}\n"
            "void s2_ios_set_fxaa(int enabled) {\n"
            "    int v = enabled ? 1 : 0;\n"
            "    atomic_store(&render_aa, v);\n"
            "    void_log(\"[ios-gfx] fxaa=%d\", v);\n"
            "}\n"
            "void s2_ios_set_msaa(int samples) {\n"
            "    int v = (samples == 2 || samples == 4) ? samples : 0;\n"
            "    atomic_store(&render_msaa, v);\n"
            "    void_log(\"[ios-gfx] msaa=%dx\", v);\n"
            "}\n"
            "int s2_ios_get_aspect_mode(void) { return atomic_load(&ios_aspect_mode); }\n"
            "void s2_ios_set_aspect_mode(int mode) {\n"
            "    int v = (mode >= 0 && mode <= 2) ? mode : 0;\n"
            "    atomic_store(&ios_aspect_mode, v);\n"
            "    ui_layout_pending = 1;\n"
            "    s2_ui_scale_requested(ui_scale);\n"
            "    void_log(\"[ios-gfx] aspect_mode=%d\", v);\n"
            "}\n"
            "void s2_ios_set_ui_scale_mode(int large) {\n"
            "    int v = large ? 235 : 175;\n"
            "    ui_scale_choice = v;\n"
            "    atomic_store(&ui_scale, v);\n"
            "    ui_layout_pending = 1;\n"
            "    s2_touch_reset_cas_pan();\n"
            "    s2_ui_scale_requested(v);\n"
            "    void_log(\"[ios-gfx] ui_scale=%d%% (%s)\", v, large ? \"Large\" : \"Normal\");\n"
            "}\n"
            "void s2_ios_update_physical_size(int w, int h) {\n"
            "    if (w <= 0 || h <= 0) return;\n"
            "    int lw = w > h ? w : h, lh = w > h ? h : w;\n"
            "    if (lw == phys_w && lh == phys_h) return;\n"
            "    phys_w = lw; phys_h = lh;\n"
            "    ui_layout_pending = 1;\n"
            "    s2_ui_scale_requested(ui_scale);\n"
            "    void_log(\"[ios-gfx] physical_size=%dx%d\", phys_w, phys_h);\n"
            "}\n"
        )
    if name == "d3d9_resource.c":
        text = text.replace(
            "d3d_read_surface(NULL, s, mem, s->pitch);",
            "d3d_read_surface(s->dev, s, mem, s->pitch);",
            1
        )
    if name == "d3d9_device.c":
        text = text.replace(
            "    uint32_t requested_w = dev->pp[0], requested_h = dev->pp[1];",
            "    uint32_t requested_w = dev->pp[0], requested_h = dev->pp[1];\n"
            "    {\n"
            "        int gw = 0, gh = 0;\n"
            "        s2_game_resolution(&gw, &gh);\n"
            "        if (gw > 0 && gh > 0) { dev->pp[0] = (uint32_t)gw; dev->pp[1] = (uint32_t)gh; }\n"
            "    }",
            1
        )
    if name == "s2r_internal.h":
        text = text.replace(
            "uint32_t s2r_ff_sampler_mask(const s2r_ff_key *key);",
            "uint32_t s2r_ff_sampler_mask(const s2r_ff_key *key);\n"
            "int s2r_ff_stage_kind(const s2r_ff_key *key, uint32_t stage);",
            1
        )
    if name == "s2r_ff.c":
        text = text.replace(
            "    return mask;\n}",
            "    return mask;\n}\n"
            "int s2r_ff_stage_kind(const s2r_ff_key *key, uint32_t stage)\n"
            "{\n"
            "    const ff_pkey *k = (const ff_pkey *)key->ps;\n"
            "    return (stage < 8 && stage < k->stages) ? (int)k->st[stage].sampler : 0;\n"
            "}",
            1
        )
    if name == "s2r_filter.c":
        text = text.replace(
            "    if (upscaler) { passes[n++] = S2R_FILTER_EASU; passes[n++] = S2R_FILTER_RCAS; }",
            "    if (upscaler) {\n"
            "        if (in_w != out_w || in_h != out_h) passes[n++] = S2R_FILTER_EASU;\n"
            "        passes[n++] = S2R_FILTER_RCAS;\n"
            "    }",
            1
        )
    if name == "s2r_gles.c":
        text = "#include \"ios_gles30_helper.h\"\n" + text
        text = text.replace("minor >= 1 && !G.context", "minor >= 0 && !G.context")
        text = text.replace(
            "    GLsync fence[RING_CHUNKS];\n} gl_ring;",
            "    GLsync fence[RING_CHUNKS];\n"
            "    GLuint slot_buf[RING_CHUNKS];\n"
            "    uint8_t *slot_ptr[RING_CHUNKS];\n"
            "} gl_ring;",
            1
        )
        text = text.replace(
            "    int compressed, depth;",
            "    int compressed, depth, has_stencil, mips_dirty, ms_dirty, ms_stale;",
            1
        )
        text = text.replace(
            "    GLuint ms_rb;                 /* a screen-sized depth surface's multisampled twin (scene MSAA) */\n"
            "    uint32_t ms_samples;",
            "    GLuint ms_rb, color_ms_rb;    /* multisampled depth/color twins (scene MSAA) */\n"
            "    uint32_t ms_samples, color_ms_samples;",
            1
        )
        text = text.replace(
            "    GLuint depth_rb;\n    uint32_t samples;",
            "    GLuint depth_rb;\n    uint32_t samples;\n    uint8_t depth_stencil, core_msaa;",
            1
        )
        text = text.replace(
            "    uint32_t raster_cache[48];",
            "    uint32_t raster_cache[64];",
            1
        )
        text = text.replace(
            "    uint32_t target_colors;       /* colour attachments bound (MRT) */",
            "    uint32_t target_colors;       /* colour attachments bound (MRT) */\n"
            "    int target_offscreen_rt, target_has_depth, target_depth_bits;\n"
            "    uint32_t target_d3dfmt;",
            1
        )
        text = text.replace(
            "    uint32_t msaa_samples, msaa_limit;",
            "    uint32_t msaa_samples, msaa_limit;\n"
            "    int msaa_core;\n"
            "    GLuint seed_prog;\n"
            "    GLint seed_image_loc;",
            1
        )
        text = text.replace(
            "    glGenBuffers(1, &r->name);\n"
            "    glBindBuffer(GL_COPY_WRITE_BUFFER, r->name);\n"
            "    if (G.buffer_storage) {\n"
            "        const GLbitfield flags = GL_MAP_WRITE_BIT | GL_MAP_PERSISTENT_BIT_EXT | GL_MAP_COHERENT_BIT_EXT;\n"
            "        G.buffer_storage(GL_COPY_WRITE_BUFFER, r->size, NULL, flags);\n"
            "        r->ptr = (uint8_t *)glMapBufferRange(GL_COPY_WRITE_BUFFER, 0, r->size, flags);\n"
            "        if (!r->ptr) {\n"
            "            glDeleteBuffers(1, &r->name);\n"
            "            glGenBuffers(1, &r->name);\n"
            "            glBindBuffer(GL_COPY_WRITE_BUFFER, r->name);\n"
            "        }\n"
            "    }\n"
            "    if (!r->ptr) glBufferData(GL_COPY_WRITE_BUFFER, r->size, NULL, GL_DYNAMIC_DRAW);\n"
            "    return 1;",
            "    /* Apple Silicon unified memory (MTLResourceStorageModeShared): allocate independent\n"
            "     * triple-buffered ring slots so CPU writes hit a GPU-idle shared Metal buffer with\n"
            "     * zero staging copies or stalls. */\n"
            "    glGenBuffers((GLsizei)r->chunks, r->slot_buf);\n"
            "    for (uint32_t i = 0; i < r->chunks; ++i) {\n"
            "        glBindBuffer(GL_COPY_WRITE_BUFFER, r->slot_buf[i]);\n"
            "        if (G.buffer_storage) {\n"
            "            const GLbitfield flags = GL_MAP_WRITE_BIT | GL_MAP_PERSISTENT_BIT_EXT | GL_MAP_COHERENT_BIT_EXT;\n"
            "            G.buffer_storage(GL_COPY_WRITE_BUFFER, r->chunk_size, NULL, flags);\n"
            "            r->slot_ptr[i] = (uint8_t *)glMapBufferRange(GL_COPY_WRITE_BUFFER, 0, r->chunk_size, flags);\n"
            "            if (!r->slot_ptr[i]) {\n"
            "                glDeleteBuffers(1, &r->slot_buf[i]);\n"
            "                glGenBuffers(1, &r->slot_buf[i]);\n"
            "                glBindBuffer(GL_COPY_WRITE_BUFFER, r->slot_buf[i]);\n"
            "            }\n"
            "        }\n"
            "        if (!r->slot_ptr[i]) glBufferData(GL_COPY_WRITE_BUFFER, r->chunk_size, NULL, GL_STREAM_DRAW);\n"
            "    }\n"
            "    r->name = r->slot_buf[0];\n"
            "    r->ptr = r->slot_ptr[0];\n"
            "    r->used = 0;\n"
            "    return 1;",
            1
        )
        text = text.replace(
            "    r->chunk = next;\n"
            "    r->used = next * r->chunk_size;\n"
            "    if (r == &G.uniforms) memset(G.last_block_size, 0, sizeof G.last_block_size);",
            "    r->chunk = next;\n"
            "    r->name = r->slot_buf[next];\n"
            "    r->ptr = r->slot_ptr[next];\n"
            "    r->used = 0;\n"
            "    if (r == &G.uniforms) memset(G.last_block_size, 0, sizeof G.last_block_size);",
            1
        )
        text = text.replace(
            "    if (at + aligned > (r->chunk + 1) * r->chunk_size) { ring_next_chunk(r); at = r->used; }",
            "    if (at + aligned > r->chunk_size) { ring_next_chunk(r); at = 0; }",
            1
        )
        text = text.replace(
            "        int powervr = renderer && strstr(renderer, \"PowerVR\") != NULL;\n"
            "        G.persistent_buffers = G.buffer_storage && (!strcmp(choice, \"persistent\") || (powervr && strcmp(choice, \"plain\")));",
            "        G.persistent_buffers = G.buffer_storage && strcmp(choice, \"plain\") != 0;",
            1
        )
        text = text.replace(
            "    ring_create(&G.uniforms, GL_UNIFORM_BUFFER, RING_CHUNK, 8, align > 0 ? (uint32_t)align : 256);\n"
            "    /* DrawPrimitiveUP data: the interface's quads, a few KiB a frame (8 MiB; 32 before) */\n"
            "    ring_create(&G.stream, GL_ARRAY_BUFFER, 1u << 20, 8, 16);",
            "    ring_create(&G.uniforms, GL_UNIFORM_BUFFER, 4u << 20, 3, align > 0 ? (uint32_t)align : 256);\n"
            "    /* Triple-buffered DrawPrimitiveUP shared-memory ring (3 x 2 MiB) */\n"
            "    ring_create(&G.stream, GL_ARRAY_BUFFER, 2u << 20, 3, 16);",
            1
        )
        text = text.replace(
            "    G.frame_fence[slot] = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);\n"
            "    G.frame_fence_serial[slot] = G.frame;\n"
            "    ++G.frame;",
            "    if (G.uniforms.used > 0) ring_next_chunk(&G.uniforms);\n"
            "    if (G.stream.used > 0) ring_next_chunk(&G.stream);\n"
            "    G.frame_fence[slot] = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);\n"
            "    G.frame_fence_serial[slot] = G.frame;\n"
            "    ++G.frame;",
            1
        )
        text = text.replace(
            "            glMemoryBarrier(GL_CLIENT_MAPPED_BUFFER_BARRIER_BIT_EXT | GL_VERTEX_ATTRIB_ARRAY_BARRIER_BIT | GL_ELEMENT_ARRAY_BARRIER_BIT);",
            "            if (G.gles_minor >= 1) glMemoryBarrier(GL_CLIENT_MAPPED_BUFFER_BARRIER_BIT_EXT | GL_VERTEX_ATTRIB_ARRAY_BARRIER_BIT | GL_ELEMENT_ARRAY_BARRIER_BIT);",
            1
        )
        text = text.replace(
            "    glBindBuffer(GL_COPY_WRITE_BUFFER, g->name);\n"
            "    if (mode == S2R_WRITE_DISCARD) glBufferData(GL_COPY_WRITE_BUFFER, g->size, NULL, g->dynamic ? GL_DYNAMIC_DRAW : GL_STATIC_DRAW);",
            "    if (mode == S2R_WRITE_DISCARD && g->dynamic) {\n"
            "        /* Triple-buffer dynamic VB/IB across 3 shared-memory Metal buffers to avoid per-frame reallocations. */\n"
            "        GLsync fence = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);\n"
            "        int free_slot = -1, ready = -1;\n"
            "        for (int i = 0; i < 2; ++i) {\n"
            "            if (!g->spare[i]) { if (free_slot < 0) free_slot = i; continue; }\n"
            "            if (ready >= 0) continue;\n"
            "            GLenum r = g->spare_fence[i] ? glClientWaitSync(g->spare_fence[i], 0, 0) : GL_ALREADY_SIGNALED;\n"
            "            if (r == GL_ALREADY_SIGNALED || r == GL_CONDITION_SATISFIED) ready = i;\n"
            "        }\n"
            "        GLuint next_buf = 0;\n"
            "        if (ready >= 0) {\n"
            "            next_buf = g->spare[ready];\n"
            "            if (g->spare_fence[ready]) glDeleteSync(g->spare_fence[ready]);\n"
            "            g->spare[ready] = 0; g->spare_fence[ready] = 0;\n"
            "            if (free_slot < 0) free_slot = ready;\n"
            "        } else if (free_slot >= 0) {\n"
            "            glGenBuffers(1, &next_buf);\n"
            "            glBindBuffer(GL_COPY_WRITE_BUFFER, next_buf);\n"
            "            glBufferData(GL_COPY_WRITE_BUFFER, g->size, NULL, GL_DYNAMIC_DRAW);\n"
            "        } else {\n"
            "            /* All 3 slots busy: wait briefly on oldest slot rather than reallocating. */\n"
            "            free_slot = 0;\n"
            "            next_buf = g->spare[0];\n"
            "            if (g->spare_fence[0]) {\n"
            "                while (glClientWaitSync(g->spare_fence[0], GL_SYNC_FLUSH_COMMANDS_BIT, 100000000ull) == GL_TIMEOUT_EXPIRED) {}\n"
            "                glDeleteSync(g->spare_fence[0]);\n"
            "                g->spare_fence[0] = 0;\n"
            "            }\n"
            "            g->spare[0] = 0;\n"
            "        }\n"
            "        g->spare[free_slot] = g->name;\n"
            "        g->spare_fence[free_slot] = fence;\n"
            "        g->name = next_buf;\n"
            "        glBindBuffer(GL_COPY_WRITE_BUFFER, g->name);\n"
            "    } else {\n"
            "        glBindBuffer(GL_COPY_WRITE_BUFFER, g->name);\n"
            "        if (mode == S2R_WRITE_DISCARD) glBufferData(GL_COPY_WRITE_BUFFER, g->size, NULL, GL_STATIC_DRAW);\n"
            "    }",
            1
        )
        text = text.replace(
            "    if (draw->up_vertices) {\n"
            "        up = ring_put(&G.stream, draw->up_vertices, draw->up_vertex_bytes);",
            "    if (draw->up_vertices) {\n"
            "        uint32_t need = draw->up_vertex_bytes + (draw->up_indices ? draw->up_index_bytes : 0u) + 64u;\n"
            "        if (G.stream.used + need > G.stream.chunk_size) ring_next_chunk(&G.stream);\n"
            "        up = ring_put(&G.stream, draw->up_vertices, draw->up_vertex_bytes);",
            1
        )
        text = text.replace(
            "    G.msaa_limit = G.msaa_samples;\n"
            "    G.msaa_samples = (uint32_t)s2r_msaa_samples();\n"
            "    if (G.msaa_samples > G.msaa_limit) G.msaa_samples = G.msaa_limit;\n"
            "    LOGGL(\"scene MSAA supported %ux, selected %ux\", G.msaa_limit, G.msaa_samples);",
            "    if (!G.msaa_samples && want) {\n"
            "        GLint limit = 0;\n"
            "        glGetIntegerv(GL_MAX_SAMPLES, &limit);\n"
            "        if (limit >= 2) { G.msaa_core = 1; G.msaa_samples = want <= (uint32_t)limit ? want : 2; }\n"
            "    }\n"
            "    G.msaa_limit = G.msaa_samples;\n"
            "    G.msaa_samples = (uint32_t)s2r_msaa_samples();\n"
            "    if (G.msaa_samples > G.msaa_limit) G.msaa_samples = G.msaa_limit;\n"
            "    LOGGL(\"scene MSAA supported %ux (%s), selected %ux\", G.msaa_limit, G.msaa_core ? \"core-resolve\" : \"ext-tile\", G.msaa_samples);",
            1
        )
        text = text.replace(
            "    if (G.display == EGL_NO_DISPLAY) return;\n    linkers_stop();",
            "    if (G.display == EGL_NO_DISPLAY) return;\n"
            "    for (uint32_t _i = 0; _i < G.uniforms.chunks; ++_i) {\n"
            "        if (G.uniforms.slot_buf[_i]) glDeleteBuffers(1, &G.uniforms.slot_buf[_i]);\n"
            "        if (G.uniforms.fence[_i]) glDeleteSync(G.uniforms.fence[_i]);\n"
            "    }\n"
            "    for (uint32_t _i = 0; _i < G.stream.chunks; ++_i) {\n"
            "        if (G.stream.slot_buf[_i]) glDeleteBuffers(1, &G.stream.slot_buf[_i]);\n"
            "        if (G.stream.fence[_i]) glDeleteSync(G.stream.fence[_i]);\n"
            "    }\n"
            "    if (G.seed_prog) { glDeleteProgram(G.seed_prog); G.seed_prog = 0; }\n"
            "    s2_ios_metalfx_reset();\n"
            "    s2_ios_offscreen_depth_reset();\n"
            "    linkers_stop();",
            1
        )
        text = text.replace(
            "    t->depth = img->depth_stencil;",
            "    t->depth = img->depth_stencil;\n    t->has_stencil = img->has_stencil;",
            1
        )
        text = text.replace(
            "    tilesafe_initialize(img, t);\n    img->backend = t;",
            "    tilesafe_initialize(img, t);\n"
            "    if (!s2r_tilesafe && img->render_target && !img->screen_sized && !img->depth_stencil) {\n"
            "        s2_ios_clear_rt(t->target, t->name, t->levels);\n"
            "        G.cur_fbo = (GLuint)-1; G.raster_valid = 0;\n"
            "    }\n"
            "    img->backend = t;",
            1
        )
        text = text.replace(
            "    for (int u = 0; u < 32; ++u) if (name && G.tex_unit[u] == name) G.tex_unit[u] = 0;\n}",
            "    for (int u = 0; u < 32; ++u) if (name && G.tex_unit[u] == name) G.tex_unit[u] = 0;\n"
            "}\n"
            "static void forget_color_rb(GLuint rb)\n"
            "{\n"
            "    if (!rb) return;\n"
            "    for (int i = 0; i < G.fbo_count; ++i) {\n"
            "        if (G.fbos[i].key.core_msaa && G.fbos[i].key.color[0] == rb) {\n"
            "            if (G.cur_fbo == G.fbos[i].fbo) { glBindFramebuffer(GL_FRAMEBUFFER, 0); G.cur_fbo = (GLuint)-1; }\n"
            "            glDeleteFramebuffers(1, &G.fbos[i].fbo);\n"
            "            G.fbos[i] = G.fbos[--G.fbo_count];\n"
            "            --i;\n"
            "        }\n"
            "    }\n"
            "}",
            1
        )
        text = text.replace(
            "    if (t->ms_rb) { forget_texture(0, t->ms_rb); glDeleteRenderbuffers(1, &t->ms_rb); }",
            "    if (t->ms_rb) { forget_texture(0, t->ms_rb); glDeleteRenderbuffers(1, &t->ms_rb); }\n"
            "    if (t->color_ms_rb) { forget_color_rb(t->color_ms_rb); glDeleteRenderbuffers(1, &t->color_ms_rb); }",
            1
        )
        text = text.replace(
            "        if (i == 0 && k->samples)\n"
            "            G.msaa_texture(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, target, k->color[0], (GLint)k->level[0], (GLsizei)k->samples);\n"
            "        else glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0 + (GLenum)i, target, k->color[i], (GLint)k->level[i]);",
            "        if (i == 0 && k->samples) {\n"
            "            if (k->core_msaa) glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, k->color[0]);\n"
            "            else G.msaa_texture(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, target, k->color[0], (GLint)k->level[0], (GLsizei)k->samples);\n"
            "        } else glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0 + (GLenum)i, target, k->color[i], (GLint)k->level[i]);",
            1
        )
        text = text.replace(
            "    if (k->depth_rb) glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_STENCIL_ATTACHMENT, GL_RENDERBUFFER, k->depth_rb);",
            "    if (k->depth_rb) glFramebufferRenderbuffer(GL_FRAMEBUFFER, k->depth_stencil ? GL_DEPTH_STENCIL_ATTACHMENT : GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, k->depth_rb);",
            1
        )
        text = text.replace(
            "    G.msaa_storage(GL_RENDERBUFFER, (GLsizei)samples, t->internal, (GLsizei)t->width, (GLsizei)t->height);\n"
            "    t->ms_samples = samples;\n"
            "    return t->ms_rb;\n}",
            "    if (G.msaa_core) glRenderbufferStorageMultisample(GL_RENDERBUFFER, (GLsizei)samples, t->internal, (GLsizei)t->width, (GLsizei)t->height);\n"
            "    else G.msaa_storage(GL_RENDERBUFFER, (GLsizei)samples, t->internal, (GLsizei)t->width, (GLsizei)t->height);\n"
            "    t->ms_samples = samples;\n"
            "    return t->ms_rb;\n"
            "}\n"
            "static GLuint link_program(const char *vs_src, const char *fs_src);\n"
            "static GLuint color_ms(gl_tex *t, uint32_t samples)\n"
            "{\n"
            "    if (t->color_ms_rb && t->color_ms_samples == samples) return t->color_ms_rb;\n"
            "    if (t->color_ms_rb) { forget_color_rb(t->color_ms_rb); glDeleteRenderbuffers(1, &t->color_ms_rb); }\n"
            "    glGenRenderbuffers(1, &t->color_ms_rb);\n"
            "    glBindRenderbuffer(GL_RENDERBUFFER, t->color_ms_rb);\n"
            "    glRenderbufferStorageMultisample(GL_RENDERBUFFER, (GLsizei)samples, t->internal, (GLsizei)t->width, (GLsizei)t->height);\n"
            "    t->color_ms_samples = samples;\n"
            "    if (t->write_serial > 0) t->ms_stale = 1;\n"
            "    return t->color_ms_rb;\n"
            "}\n"
            "static void resolve_core_msaa(gl_tex *t)\n"
            "{\n"
            "    if (!G.msaa_core || !t || !t->ms_dirty || !t->color_ms_rb || !t->name) return;\n"
            "    gl_fbo_key rk, dk;\n"
            "    memset(&rk, 0, sizeof rk); memset(&dk, 0, sizeof dk);\n"
            "    rk.color[0] = t->color_ms_rb; rk.samples = t->color_ms_samples; rk.core_msaa = 1;\n"
            "    dk.color[0] = t->name; dk.ctarget[0] = GL_TEXTURE_2D;\n"
            "    GLuint rf = fbo_for(&rk, NULL), df = fbo_for(&dk, NULL);\n"
            "    glBindFramebuffer(GL_READ_FRAMEBUFFER, rf);\n"
            "    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, df);\n"
            "    glDisable(GL_SCISSOR_TEST);\n"
            "    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);\n"
            "    glBlitFramebuffer(0, 0, (GLint)t->width, (GLint)t->height, 0, 0, (GLint)t->width, (GLint)t->height,\n"
            "        GL_COLOR_BUFFER_BIT, GL_NEAREST);\n"
            "    glBindFramebuffer(GL_FRAMEBUFFER, 0);\n"
            "    t->ms_dirty = 0;\n"
            "    t->ms_stale = 0;\n"
            "    G.cur_fbo = (GLuint)-1;\n"
            "    G.raster_valid = 0;\n"
            "}\n"
            "static void seed_core_msaa(gl_tex *t)\n"
            "{\n"
            "    if (!G.msaa_core || !t || !t->ms_stale || !t->color_ms_rb || !t->name) return;\n"
            "    if (!G.seed_prog) {\n"
            "        static const char *svs = \"#version 300 es\\nvoid main(){vec2 p=vec2(gl_VertexID&1,gl_VertexID>>1);gl_Position=vec4(p*2.0-1.0,0,1);}\";\n"
            "        static const char *sfs = \"#version 300 es\\nprecision highp float;\\nuniform highp sampler2D image;layout(location=0)out vec4 color;\\nvoid main(){color=texelFetch(image,ivec2(gl_FragCoord.xy),0);}\";\n"
            "        G.seed_prog = link_program(svs, sfs);\n"
            "        if (G.seed_prog) G.seed_image_loc = glGetUniformLocation(G.seed_prog, \"image\");\n"
            "    }\n"
            "    if (!G.seed_prog) { t->ms_stale = 0; return; }\n"
            "    if (!G.present_vao) glGenVertexArrays(1, &G.present_vao);\n"
            "    gl_fbo_key dk;\n"
            "    memset(&dk, 0, sizeof dk);\n"
            "    dk.color[0] = t->color_ms_rb; dk.samples = t->color_ms_samples; dk.core_msaa = 1;\n"
            "    GLuint df = fbo_for(&dk, NULL);\n"
            "    glBindFramebuffer(GL_FRAMEBUFFER, df);\n"
            "    glDisable(GL_BLEND); glDisable(GL_DEPTH_TEST); glDisable(GL_STENCIL_TEST); glDisable(GL_CULL_FACE);\n"
            "    glDisable(GL_SCISSOR_TEST); glDisable(GL_POLYGON_OFFSET_FILL);\n"
            "    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);\n"
            "    glViewport(0, 0, (GLsizei)t->width, (GLsizei)t->height);\n"
            "    bind_unit_texture(31, GL_TEXTURE_2D, t->name);\n"
            "    if (G.sampler_unit[31]) { glBindSampler(31, 0); G.sampler_unit[31] = 0; }\n"
            "    glUseProgram(G.seed_prog);\n"
            "    G.cur_program = G.seed_prog;\n"
            "    glUniform1i(G.seed_image_loc, 31);\n"
            "    glBindVertexArray(G.present_vao);\n"
            "    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);\n"
            "    glBindVertexArray(G.vao);\n"
            "    glBindFramebuffer(GL_FRAMEBUFFER, 0);\n"
            "    t->ms_stale = 0;\n"
            "    t->ms_dirty = 1;\n"
            "    G.cur_fbo = (GLuint)-1;\n"
            "    G.raster_valid = 0;\n"
            "}",
            1
        )
        text = text.replace(
            "    if (!zt && have && held_z && held_img && held_z->width >= tw && held_z->height >= th && held_z->rb) {",
            "    int offscreen_rt = have && c[0].img && !c[0].img->screen_sized && !c[0].img->is_backbuffer && !c[0].img->depth_stencil;\n"
            "    if (!zt && have && c[0].img && c[0].img->screen_sized && held_z && held_img && held_img->screen_sized && held_z->width == tw && held_z->height == th && held_z->rb) {",
            1
        )
        text = text.replace(
            "    if (selected != G.msaa_samples) {\n"
            "        LOGGL(\"scene MSAA requested %ux, using %ux\", requested, selected);\n"
            "        G.msaa_samples = selected;\n"
            "    }\n"
            "    /* Same rule as Vulkan target_of: one 2D colour, matching the depth's live sample count. */\n"
            "    int depth_live = zt && zt->ms_rb && zt->ms_samples > 1;",
            "    if (selected != G.msaa_samples) {\n"
            "        LOGGL(\"scene MSAA requested %ux, using %ux\", requested, selected);\n"
            "        if (c[0].img && c[0].img->backend) resolve_core_msaa((gl_tex *)c[0].img->backend);\n"
            "        G.msaa_samples = selected;\n"
            "    }\n"
            "    if (zt && zt->ms_rb && zt->ms_samples != G.msaa_samples) {\n"
            "        forget_texture(0, zt->ms_rb); glDeleteRenderbuffers(1, &zt->ms_rb);\n"
            "        zt->ms_rb = 0; zt->ms_samples = 0;\n"
            "    }\n"
            "    if (held_z && held_z != zt && held_z->ms_rb && held_z->ms_samples != G.msaa_samples) {\n"
            "        forget_texture(0, held_z->ms_rb); glDeleteRenderbuffers(1, &held_z->ms_rb);\n"
            "        held_z->ms_rb = 0; held_z->ms_samples = 0;\n"
            "    }\n"
            "    if (c[0].img && c[0].img->backend) {\n"
            "        gl_tex *_ct0 = (gl_tex *)c[0].img->backend;\n"
            "        if (_ct0->color_ms_rb && _ct0->color_ms_samples != G.msaa_samples) {\n"
            "            resolve_core_msaa(_ct0);\n"
            "            forget_color_rb(_ct0->color_ms_rb); glDeleteRenderbuffers(1, &_ct0->color_ms_rb);\n"
            "            _ct0->color_ms_rb = 0; _ct0->color_ms_samples = 0; _ct0->ms_stale = 0;\n"
            "        }\n"
            "    }\n"
            "    /* Same rule as Vulkan target_of: one 2D colour, matching the depth's live sample count. */\n"
            "    int depth_live = !offscreen_rt && zt && zt->ms_rb && zt->ms_samples > 1;",
            1
        )
        text = text.replace(
            "    } else if (want && one_color && depth_join && (scene || depth_live)) samples = want;",
            "    } else if (!offscreen_rt && want && one_color && depth_join && (scene || depth_live)) samples = want;",
            1
        )
        text = text.replace(
            "    k.samples = samples;\n"
            "    if (zt) k.depth_rb = samples ? depth_ms(zt, samples) : zt->rb;",
            "    k.samples = samples;\n"
            "    if (samples && G.msaa_core && c[0].img && c[0].img->backend) {\n"
            "        gl_tex *_ct0 = (gl_tex *)c[0].img->backend;\n"
            "        k.color[0] = color_ms(_ct0, samples);\n"
            "        k.core_msaa = 1;\n"
            "        if (_ct0->ms_stale) seed_core_msaa(_ct0);\n"
            "    } else if (!samples && G.msaa_core && c[0].img && c[0].img->backend) {\n"
            "        resolve_core_msaa((gl_tex *)c[0].img->backend);\n"
            "    }\n"
            "    if (offscreen_rt) {\n"
            "        if (zt && zt->width == tw && zt->height == th && zt->ms_samples <= 1) {\n"
            "            k.depth_rb = zt->rb; k.depth_stencil = (uint8_t)(zt->has_stencil != 0);\n"
            "        } else if (zt) {\n"
            "            GLuint _ev = 0;\n"
            "            GLuint _orb = s2_ios_offscreen_depth_rb(tw, th, &_ev);\n"
            "            if (_ev) forget_texture(0, _ev);\n"
            "            if (_orb) { k.depth_rb = _orb; k.depth_stencil = 1; }\n"
            "        }\n"
            "    } else if (zt) {\n"
            "        k.depth_rb = samples ? depth_ms(zt, samples) : zt->rb;\n"
            "        k.depth_stencil = (uint8_t)(zt->has_stencil != 0);\n"
            "    }",
            1
        )
        text = text.replace(
            "        k.samples = 0;\n"
            "        samples = 0;\n"
            "        /* The old multisampled depth is not a 1x attachment. Leave it for a later matching pass. */\n"
            "        if (zt && zt->ms_samples > 1) { k.depth_rb = 0; zt = NULL; }\n"
            "        else if (zt) k.depth_rb = zt->rb;",
            "        k.samples = 0;\n"
            "        k.core_msaa = 0;\n"
            "        if (c[0].img && c[0].img->backend) k.color[0] = ((gl_tex *)c[0].img->backend)->name;\n"
            "        samples = 0;\n"
            "        /* The old multisampled depth is not a 1x attachment. Leave it for a later matching pass. */\n"
            "        if (zt && zt->ms_samples > 1) { k.depth_rb = 0; k.depth_stencil = 0; zt = NULL; }\n"
            "        else if (zt) { k.depth_rb = zt->rb; k.depth_stencil = (uint8_t)(zt->has_stencil != 0); }",
            1
        )
        text = text.replace(
            "    G.target_w = tw; G.target_h = th;\n"
            "    G.target_scale = scale;\n"
            "    G.target_colors = colors;",
            "    G.target_w = tw; G.target_h = th;\n"
            "    G.target_scale = offscreen_rt ? 1.0f : scale;\n"
            "    G.target_colors = colors;\n"
            "    G.target_offscreen_rt = offscreen_rt;\n"
            "    G.target_d3dfmt = (have && c[0].img) ? c[0].img->d3dfmt : 0;\n"
            "    G.target_has_depth = (k.depth_rb != 0);\n"
            "    G.target_depth_bits = (k.depth_rb != 0) ? ((zimg && zimg->gpu == S2R_GPU_D16) ? 16 : (zimg && zimg->gpu == S2R_GPU_D32F) ? 32 : 24) : 0;",
            1
        )
        text = text.replace(
            "        else want_kind = img ? (uint32_t)img->kind : 0u;",
            "        else if (pixel && !draw->ps && i < 8) want_kind = (uint32_t)s2r_ff_stage_kind(&draw->ff, i);\n"
            "        else want_kind = img ? (uint32_t)img->kind : 0u;",
            1
        )
        text = text.replace(
            "        if (sample_resolved) {\n"
            "            if (!ms_finished) { finish_ms_target(); ms_finished = 1; }",
            "        if (sample_resolved) {\n"
            "            if (G.msaa_core) { resolve_core_msaa(g); bind_targets(d); }\n"
            "            else if (!ms_finished) { finish_ms_target(); ms_finished = 1; }",
            1
        )
        text = text.replace(
            "        if (!g || !g->name || g->target != want || bound) {\n"
            "            bind_unit_texture(unit, want, G.dummy[want_kind > 2 ? 0 : want_kind]);\n"
            "            continue;\n"
            "        }",
            "        if (!g || !g->name || g->target != want || bound) {\n"
            "            bind_unit_texture(unit, want, G.dummy[want_kind > 2 ? 0 : want_kind]);\n"
            "            if (G.sampler_unit[unit]) { glBindSampler(unit, 0); G.sampler_unit[unit] = 0; }\n"
            "            continue;\n"
            "        }",
            1
        )
        text = text.replace(
            "        bind_unit_texture(unit, g->target, g->name);",
            "        if (g->ms_dirty) { resolve_core_msaa(g); bind_targets(d); }\n"
            "        if (g->mips_dirty && !g->compressed && g->levels > 1) { g->mips_dirty = 0; gl_image_mips(d, img); }\n"
            "        bind_unit_texture(unit, g->target, g->name);",
            1
        )
        text = text.replace(
            "    uint32_t key[48];",
            "    uint32_t key[64];",
            1
        )
        text = text.replace(
            "    float raster_scale = G.target_scale * (d->dev->ui_scale > 0.0f ? d->dev->ui_scale : 1.0f);\n"
            "    memcpy(&key[n++], &raster_scale, 4);\n"
            "    key[n++] = G.target_colors;",
            "    float raster_scale = G.target_offscreen_rt ? 1.0f : (G.target_scale * (d->dev->ui_scale > 0.0f ? d->dev->ui_scale : 1.0f));\n"
            "    int offscreen_alpha_rt = G.target_offscreen_rt && (G.target_d3dfmt == 21);\n"
            "    memcpy(&key[n++], &raster_scale, 4);\n"
            "    key[n++] = G.target_colors;\n"
            "    key[n++] = (uint32_t)offscreen_alpha_rt;\n"
            "    key[n++] = (uint32_t)G.target_depth_bits;",
            1
        )
        text = text.replace(
            "        } else {\n"
            "            glBlendFunc(gl_blend(rs[19]), gl_blend(rs[20]));\n"
            "            glBlendEquation(gl_blend_op(rs[171]));\n"
            "        }",
            "        } else if (offscreen_alpha_rt) {\n"
            "            GLenum srgb = gl_blend(rs[19]), drgb = gl_blend(rs[20]);\n"
            "            GLenum ceq = gl_blend_op(rs[171]), aeq = ceq;\n"
            "            GLenum sa = GL_ONE, da = GL_ONE_MINUS_SRC_ALPHA;\n"
            "            if (rs[19] == 5 && rs[20] == 6) { sa = GL_ONE; da = GL_ONE_MINUS_SRC_ALPHA; }\n"
            "            else if (rs[20] == 2 || rs[19] == 2) { sa = GL_ZERO; da = GL_ONE; aeq = GL_FUNC_ADD; }\n"
            "            else if (rs[19] == 1 || rs[20] == 1 || rs[19] == 9 || rs[19] == 10 || rs[20] == 3 || rs[20] == 4) { sa = GL_ZERO; da = GL_ONE; }\n"
            "            if (rs[171] == 2 || rs[171] == 3) { sa = GL_ZERO; da = GL_ONE; aeq = GL_FUNC_ADD; }\n"
            "            glBlendFuncSeparate(srgb, drgb, sa, da);\n"
            "            glBlendEquationSeparate(ceq, aeq);\n"
            "        } else {\n"
            "            glBlendFunc(gl_blend(rs[19]), gl_blend(rs[20]));\n"
            "            glBlendEquation(gl_blend_op(rs[171]));\n"
            "        }",
            1
        )
        text = text.replace(
            "    uint32_t cw = rs[168];\n"
            "    glColorMask((cw & 1) != 0, (cw & 2) != 0, (cw & 4) != 0, (cw & 8) != 0);",
            "    uint32_t cw = rs[168];\n"
            "    int mask_additive_alpha = offscreen_alpha_rt && rs[27] && (rs[20] == 2 || rs[19] == 2);\n"
            "    glColorMask((cw & 1) != 0, (cw & 2) != 0, (cw & 4) != 0, (!mask_additive_alpha) && ((cw & 8) != 0));",
            1
        )
        text = text.replace(
            "    if (has_depth && (bias != 0.0f || slope != 0.0f)) {\n"
            "        glEnable(GL_POLYGON_OFFSET_FILL);\n"
            "        glPolygonOffset(slope, bias * 16777215.0f);\n"
            "    } else glDisable(GL_POLYGON_OFFSET_FILL);",
            "    if (!(bias == bias) || bias > 1.0f || bias < -1.0f) bias = 0.0f;\n"
            "    if (!(slope == slope) || slope > 64.0f || slope < -64.0f) slope = 0.0f;\n"
            "    if (has_depth && (bias != 0.0f || slope != 0.0f)) {\n"
            "        float gl_units, gl_slope = slope;\n"
            "        if (G.target_depth_bits == 16) {\n"
            "            gl_units = bias * 65535.0f;\n"
            "        } else if (bias < 0.0f) {\n"
            "            /* Apple Silicon Metal backs GL_DEPTH24_STENCIL8 with Depth32Float_Stencil8,\n"
            "             * where setDepthBias: scales by float32 ULP r(z) = 2^(floor(log2|z|)-23).\n"
            "             * Compensate for zoomed-in z < 0.5 and GLES->Metal Z-remap so shadows,\n"
            "             * rugs, and puddles sit cleanly above terrain/floors without Z-fighting. */\n"
            "            gl_units = bias * 33554432.0f;\n"
            "            if (gl_units > -4.0f) gl_units = -4.0f;\n"
            "            if (gl_slope > -1.0f && gl_slope <= 0.0f) gl_slope = -1.0f;\n"
            "        } else if (bias == 0.0f && slope < 0.0f) {\n"
            "            gl_units = -2.0f;\n"
            "        } else {\n"
            "            gl_units = bias * 16777216.0f;\n"
            "        }\n"
            "        glEnable(GL_POLYGON_OFFSET_FILL);\n"
            "        glPolygonOffset(gl_slope, gl_units);\n"
            "    } else {\n"
            "        glDisable(GL_POLYGON_OFFSET_FILL);\n"
            "        glPolygonOffset(0.0f, 0.0f);\n"
            "    }",
            1
        )
        text = text.replace(
            "    own_thread();\n    bind_targets(d);\n    const d3d_state *ds = &d->dev->st;",
            "    own_thread();\n"
            "    const d3d_state *ds = &d->dev->st;\n"
            "    if (G.msaa_core && !count && (flags & 1u) && !ds->rs[174] && ds->viewport[0] == 0 && ds->viewport[1] == 0) {\n"
            "        s2r_target _cc[4], _cz;\n"
            "        if (s2r_targets(d, _cc, &_cz) > 0 && _cc[0].img && _cc[0].img->backend &&\n"
            "            ds->viewport[2] >= _cc[0].img->d3d_width && ds->viewport[3] >= _cc[0].img->d3d_height) {\n"
            "            ((gl_tex *)_cc[0].img->backend)->ms_stale = 0;\n"
            "        }\n"
            "    }\n"
            "    bind_targets(d);",
            1
        )
        text = text.replace(
            "    clear_rects(flags, clipped, n, color, z, stencil, G.target_colors != 0, zt.img != NULL);",
            "    if ((flags & 1u) && G.target_offscreen_rt && G.target_d3dfmt == 21 && G.target_w <= 512 && G.target_h <= 512) {\n"
            "        uint32_t _cr = (color >> 16) & 255u, _cg = (color >> 8) & 255u, _cb = color & 255u;\n"
            "        if ((_cr == 0u && _cg == 0u && _cb == 0u) || (_cr <= 24u && _cg >= 240u && _cb <= 24u)) color = 0x00000000u;\n"
            "    }\n"
            "    clear_rects(flags, clipped, n, color, z, stencil, G.target_colors != 0, zt.img != NULL || G.target_has_depth);",
            1
        )
        text = text.replace(
            "        if (written) ++written->write_serial;",
            "        if (written) { ++written->write_serial; if (G.msaa_core && current_pass_samples() > 1) { written->ms_dirty = 1; written->ms_stale = 0; } else if (G.msaa_core && written->color_ms_rb) written->ms_stale = 1; if (!written->depth && !written->compressed && written->levels > 1) written->mips_dirty = 1; }",
            1
        )
        text = text.replace(
            "    GLuint fbo = target_fbo(dst, &w, &h);",
            "    if (dst && dst->img && dst->img->backend) resolve_core_msaa((gl_tex *)dst->img->backend);\n"
            "    GLuint fbo = target_fbo(dst, &w, &h);",
            1
        )
        text = text.replace(
            "    clear_rects(1, r, 1, color, 1.0f, 0, 1, 0);",
            "    if (dst && dst->img && dst->img->render_target && !dst->img->is_backbuffer && !dst->img->screen_sized && dst->img->d3dfmt == 21 && w <= 512 && h <= 512) {\n"
            "        uint32_t _cr = (color >> 16) & 255u, _cg = (color >> 8) & 255u, _cb = color & 255u;\n"
            "        if ((_cr == 0u && _cg == 0u && _cb == 0u) || (_cr <= 24u && _cg >= 240u && _cb <= 24u)) color = 0x00000000u;\n"
            "    }\n"
            "    clear_rects(1, r, 1, color, 1.0f, 0, 1, 0);",
            1
        )
        text = text.replace(
            "    if (written) ++written->write_serial;\n    if (s2r_tilesafe) glFinish();",
            "    if (written) { ++written->write_serial; if (G.msaa_core && written->color_ms_rb) written->ms_stale = 1; if (!written->depth && !written->compressed && written->levels > 1) written->mips_dirty = 1; }\n    if (s2r_tilesafe) glFinish();",
            1
        )
        text = text.replace(
            "    if (G.cur_fbo != fbo) {\n"
            "        GLuint old_fbo = G.cur_fbo;",
            "    if (G.cur_fbo != fbo) {\n"
            "        if (G.target_offscreen_rt && G.cur_fbo != (GLuint)-1) glFlush();\n"
            "        GLuint old_fbo = G.cur_fbo;",
            1
        )
        text = text.replace(
            "    gl_program *p = program_get(d, draw, !(c[0].img && c[0].img->screen_sized));",
            "    int _sync_link = !(c[0].img && c[0].img->is_backbuffer) || (d->dev->st.viewport[2] < G.target_w || d->dev->st.viewport[3] < G.target_h);\n"
            "    gl_program *p = program_get(d, draw, _sync_link);",
            1
        )
        text = text.replace(
            "    apply_raster(d, zt_gl != NULL);",
            "    apply_raster(d, zt_gl != NULL || G.target_has_depth);",
            1
        )
        text = text.replace(
            "    gl_tex *written = c[0].img ? (gl_tex *)c[0].img->backend : NULL;\n"
            "    if (written) ++written->write_serial;",
            "    int _ms_pass = G.msaa_core && current_pass_samples() > 1;\n"
            "    for (int _ci = 0; _ci < 4; ++_ci) {\n"
            "        gl_tex *written = c[_ci].img ? (gl_tex *)c[_ci].img->backend : NULL;\n"
            "        if (written) { ++written->write_serial; if (_ci == 0 && _ms_pass) { written->ms_dirty = 1; written->ms_stale = 0; } else if (G.msaa_core && written->color_ms_rb) written->ms_stale = 1; if (!written->depth && !written->compressed && written->levels > 1) written->mips_dirty = 1; }\n"
            "    }",
            1
        )
        text = text.replace(
            "    if (!s || !t || s->compressed || t->compressed || s->depth != t->depth) return 0;",
            "    if (!s || !t || s->compressed || t->compressed || s->depth != t->depth) return 0;\n"
            "    resolve_core_msaa(s);\n"
            "    resolve_core_msaa(t);\n"
            "    if (!src->img->is_backbuffer || !dst->img->is_backbuffer) {\n"
            "        glBindFramebuffer(GL_FRAMEBUFFER, 0);\n"
            "        G.cur_fbo = (GLuint)-1;\n"
            "        G.raster_valid = 0;\n"
            "        glFlush();\n"
            "        glFinish();\n"
            "    }",
            1
        )
        text = text.replace(
            "    zk.depth_rb = s->rb;\n"
            "    GLuint sf = s->depth ? fbo_for(&zk, NULL) : target_fbo(src, &w, &h);\n"
            "    zk.depth_rb = t->rb;\n"
            "    GLuint tf = bound ? bound : t->depth ? fbo_for(&zk, NULL) : target_fbo(dst, &w, &h);",
            "    zk.depth_rb = s->rb; zk.depth_stencil = (uint8_t)(s->has_stencil != 0);\n"
            "    GLuint sf = s->depth ? fbo_for(&zk, NULL) : target_fbo(src, &w, &h);\n"
            "    zk.depth_rb = t->rb; zk.depth_stencil = (uint8_t)(t->has_stencil != 0);\n"
            "    GLuint tf = bound ? bound : t->depth ? fbo_for(&zk, NULL) : target_fbo(dst, &w, &h);",
            1
        )
        text = text.replace(
            "    glBlitFramebuffer(a[0], a[1], a[2], a[3], b[0], b[1], b[2], b[3],\n"
            "        s->depth ? GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT : GL_COLOR_BUFFER_BIT,",
            "    glBlitFramebuffer(a[0], a[1], a[2], a[3], b[0], b[1], b[2], b[3],\n"
            "        s->depth ? (GL_DEPTH_BUFFER_BIT | ((s->has_stencil && t->has_stencil) ? GL_STENCIL_BUFFER_BIT : 0)) : GL_COLOR_BUFFER_BIT,",
            1
        )
        text = text.replace(
            "    glBindFramebuffer(GL_FRAMEBUFFER, 0);\n"
            "    G.cur_fbo = (GLuint)-1;\n"
            "    G.raster_valid = 0;\n"
            "    if (s2r_tilesafe) glFinish();\n"
            "    gl_check(\"StretchRect\");",
            "    ++t->write_serial;\n"
            "    if (G.msaa_core && t->color_ms_rb) t->ms_stale = 1;\n"
            "    if (!t->depth && !t->compressed && t->levels > 1) t->mips_dirty = 1;\n"
            "    glBindFramebuffer(GL_FRAMEBUFFER, 0);\n"
            "    G.cur_fbo = (GLuint)-1;\n"
            "    G.raster_valid = 0;\n"
            "    if (s2r_tilesafe || !dst->img->is_backbuffer) { glFlush(); glFinish(); }\n"
            "    gl_check(\"StretchRect\");",
            1
        )
        text = text.replace(
            "    if (!t || !t->name || t->compressed || t->depth) return 0;\n    own_thread();",
            "    if (!t || !t->name || t->compressed || t->depth) return 0;\n"
            "    own_thread();\n"
            "    resolve_core_msaa(t);\n"
            "    /* End active Metal render encoder and wait for GPU completion before CPU pixel readback. */\n"
            "    glBindFramebuffer(GL_FRAMEBUFFER, 0);\n"
            "    G.cur_fbo = (GLuint)-1;\n"
            "    G.raster_valid = 0;\n"
            "    glFlush();\n"
            "    glFinish();",
            1
        )
        text = text.replace(
            "        uint32_t bpp = s2r_gpu_texel_bytes(img->gpu);\n"
            "        glPixelStorei(GL_PACK_ALIGNMENT, 1);\n"
            "        glPixelStorei(GL_PACK_ROW_LENGTH, (GLint)(pitch / bpp));\n"
            "        glReadPixels((GLint)rect[0], (GLint)rect[1], (GLsizei)(rect[2] - rect[0]), (GLsizei)(rect[3] - rect[1]), t->format, t->type, out);\n"
            "        glPixelStorei(GL_PACK_ROW_LENGTH, 0);",
            "        uint32_t bpp = s2r_gpu_texel_bytes(img->gpu);\n"
            "        s2_ios_read_pixels(t->internal, t->format, t->type, bpp, (GLint)rect[0], (GLint)rect[1], (GLsizei)(rect[2] - rect[0]), (GLsizei)(rect[3] - rect[1]), out, pitch);",
            1
        )
        text = text.replace(
            "    glBindFramebuffer(GL_FRAMEBUFFER, 0);\n"
            "    G.cur_fbo = (GLuint)-1;\n"
            "    gl_check(\"read\");",
            "    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, target, 0, 0);\n"
            "    glBindFramebuffer(GL_FRAMEBUFFER, 0);\n"
            "    G.cur_fbo = (GLuint)-1;\n"
            "    gl_check(\"read\");",
            1
        )
        text = text.replace(
            "    gl_tex *bb = (gl_tex *)shown->backend;\n"
            "    gl_fbo_key fk;",
            "    if (s2_ios_consume_memory_trim()) {\n"
            "        s2_ios_metalfx_reset();\n"
            "        s2_ios_offscreen_depth_reset();\n"
            "        glFlush();\n"
            "        glFinish();\n"
            "    }\n"
            "    gl_tex *bb = (gl_tex *)shown->backend;\n"
            "    resolve_core_msaa(bb);\n"
            "    gl_fbo_key fk;",
            1
        )
        text = text.replace(
            "    int passes[3];\n"
            "    int count = w > 0 && h > 0 ? s2r_filter_chain(bb->width, bb->height, (uint32_t)w, (uint32_t)h, passes) : 0;\n"
            "    if (count) {\n"
            "        GLuint filtered = run_filters(bb->name, passes, count, (uint32_t)w, (uint32_t)h);",
            "    int used_metalfx = 0;\n"
            "    if (!G.present_failed && w > 0 && h > 0 && s2_render_upscaler() && bb->width <= (uint32_t)w && bb->height <= (uint32_t)h && (bb->width < (uint32_t)w || bb->height < (uint32_t)h)) {\n"
            "        GLuint mfx_tex = s2_ios_metalfx_upscale(G.display, G.config, bb->name, bb->width, bb->height, (uint32_t)w, (uint32_t)h);\n"
            "        G.cur_fbo = (GLuint)-1; G.raster_valid = 0; G.tex_unit[31] = 0; G.active_unit = (GLuint)-1;\n"
            "        if (mfx_tex) {\n"
            "            image = mfx_tex; image_w = (uint32_t)w; image_h = (uint32_t)h;\n"
            "            used_metalfx = 1;\n"
            "        }\n"
            "    }\n"
            "    int passes[3];\n"
            "    int count = 0;\n"
            "    if (w > 0 && h > 0) {\n"
            "        if (used_metalfx) {\n"
            "            if (s2_render_aa()) { passes[0] = S2R_FILTER_FXAA; count = 1; }\n"
            "        } else {\n"
            "            count = s2r_filter_chain(bb->width, bb->height, (uint32_t)w, (uint32_t)h, passes);\n"
            "        }\n"
            "    }\n"
            "    if (count) {\n"
            "        GLuint filtered = run_filters(image, passes, count, (uint32_t)w, (uint32_t)h);",
            1
        )
        text = text.replace(
            "    /* RGBA8888 window buffers, as the Direct3D 9 layer asks (d3d9_gl.c) */",
            "    s2_ios_install_blob_cache(G.display);\n"
            "    /* RGBA8888 window buffers, as the Direct3D 9 layer asks (d3d9_gl.c) */",
            1
        )
        text = text.replace(
            "glShaderSource(sh, 1, &src, NULL);",
            "{ char *_rw = s2_ios_rewrite_glsl300(src); const char *_p = _rw ? _rw : src; glShaderSource(sh, 1, &_p, NULL); free(_rw); }"
        )
        text = text.replace(
            "glGetProgramiv(prog, GL_LINK_STATUS, &ok);",
            "glGetProgramiv(prog, GL_LINK_STATUS, &ok); if (ok) s2_ios_bind_gles30_slots(prog);"
        )
        text = text.replace(
            "GLuint prog = d3d_program_cache_load(key);",
            "GLuint prog = d3d_program_cache_load(key); if (prog) s2_ios_bind_gles30_slots(prog);",
            1
        )
        text = text.replace(
            "            uint64_t at = now + (until - now);\n"
            "            struct timespec ts = { (time_t)(at / 1000000000ull), (long)(at % 1000000000ull) };\n"
            "            pthread_cond_timedwait(&L.done, &L.lock, &ts);",
            "            uint64_t rem = until - now;\n"
            "            struct timespec ts = { (time_t)(rem / 1000000000ull), (long)(rem % 1000000000ull) };\n"
            "            pthread_cond_timedwait_relative_np(&L.done, &L.lock, &ts);",
            1
        )
        text = text.replace("LOGGL(\"msaa pass", "if (0) LOGGL(\"msaa pass"
        )
    if name == "d3d9_gl.c":
        text = text.replace("EGL_CONTEXT_MINOR_VERSION_KHR, 2", "EGL_CONTEXT_MINOR_VERSION_KHR, 0")
        text = text.replace(
            "    float k = (float)sw / (float)(gw > 0 ? gw : sw) * (float)s2_render_scale() / 100.0f;",
            "    float kx = (float)sw / (float)(gw > 0 ? gw : sw);\n"
            "    float ky = (float)sh / (float)(gh > 0 ? gh : sh);\n"
            "    float k = (kx < ky ? kx : ky) * (float)s2_render_scale() / 100.0f;",
            1
        )
    if name == "threads.c":
        text = text.replace("#define HOLD_SAMPLE_SIGNAL (SIGRTMIN + 8)", "#define HOLD_SAMPLE_SIGNAL SIGUSR1")
        text = text.replace("syscall(SYS_tgkill, getpid(), tid, HOLD_SAMPLE_SIGNAL)", "kill(getpid(), HOLD_SAMPLE_SIGNAL)")
        text = text.replace("uc->uc_mcontext.pc", "uc->uc_mcontext->__ss.__pc")
        text = text.replace("uc->uc_mcontext.regs[30]", "uc->uc_mcontext->__ss.__lr")
        text = text.replace("uc->uc_mcontext.regs[8]", "uc->uc_mcontext->__ss.__x[8]")
        text = text.replace("uc->uc_mcontext.regs[29]", "uc->uc_mcontext->__ss.__fp")
        text = text.replace(
            "if (!pthread_getattr_np(pthread_self(), &attr)) {",
            "if (0) { (void)attr;"
        )
    if name == "files.c":
        text = text.replace("syscall(__NR_renameat2, AT_FDCWD, a, AT_FDCWD, b, 1u)", "renameat(AT_FDCWD, a, AT_FDCWD, b)")
    if name == "sims2_shims.c":
        text = text.replace("syscall(SYS_getrandom, chunk, (size_t)n, 0u)", "getrandom(chunk, (size_t)n, 0u)")
    # 5. Darwin zip_files.c memfd_create -> tmpfile() fd
    if name == "zip_files.c":
        text = text.replace(
            'int fd = (int)syscall(__NR_memfd_create, "sims2-zip-view", MFD_CLOEXEC);',
            'FILE *_tf = tmpfile(); int fd = _tf ? dup(fileno(_tf)) : -1; if (_tf) fclose(_tf);'
        )
    # 6. Do not emit printable WM_CHAR while VK_CONTROL is held (e.g. Ctrl+Shift+C cheat console)
    if name == "input.c":
        text = text.replace(
            "int shift = vk_down[0x10] != 0;",
            "if (vk_down[0x11]) return 0;\n    int shift = vk_down[0x10] != 0;",
            1
        )
    return text

def stage_all_host_headers(stage_dir: Path):
    for sub in ("android/host", "android/runtime", "android/render", "android/launcher/native"):
        src_dir = B.ROOT / sub
        if not src_dir.is_dir():
            continue
        for f in src_dir.glob("*"):
            if f.suffix in (".h", ".inc"):
                dst = stage_dir / f.relative_to(B.ROOT)
                dst.parent.mkdir(parents=True, exist_ok=True)
                txt = patch_darwin_text(f.name, f.read_text(encoding="utf-8", errors="replace"))
                if not dst.exists() or dst.read_text(encoding="utf-8") != txt:
                    dst.write_text(txt, encoding="utf-8")

def stage_darwin_source(src: Path, stage_dir: Path) -> Path:
    if not src.is_relative_to(B.ROOT / "android"):
        return src
    dst = stage_dir / src.relative_to(B.ROOT)
    dst.parent.mkdir(parents=True, exist_ok=True)
    txt = patch_darwin_text(src.name, src.read_text(encoding="utf-8", errors="replace"))
    if not dst.exists() or dst.read_text(encoding="utf-8") != txt:
        dst.write_text(txt, encoding="utf-8")
    return dst

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--jobs", type=int, default=8)
    p.add_argument("--opt", choices=("1", "2", "3"), default="3")
    p.add_argument("--host-only", action="store_true")
    a = p.parse_args()

    os.chdir(B.ROOT)
    B.OUT = B.ROOT / "build/ios-arm64"
    B.RENDER_GEN = B.OUT / "gen"
    stage_dir = B.OUT / "staged_src"
    B.OUT.mkdir(parents=True, exist_ok=True)
    B.RENDER_GEN.mkdir(parents=True, exist_ok=True)
    stage_dir.mkdir(parents=True, exist_ok=True)
    stage_all_host_headers(stage_dir)

    sdk_path = xcrun_sdk("iphoneos")
    B.CLANG = xcrun_path("clang", "iphoneos")
    B.CLANGXX = xcrun_path("clang++", "iphoneos")
    libtool = xcrun_path("libtool", "iphoneos")

    target = "arm64-apple-ios15.0"
    common_flags = [
        "-target", target, "-isysroot", str(sdk_path), "-D_DARWIN_C_SOURCE", "-DVOID_GUEST_BASE=0x7000000000ull", "-D_XOPEN_SOURCE",
        "-fno-strict-aliasing", "-fwrapv", "-ffp-contract=off", "-fno-math-errno",
        "-flto=thin", "-fvisibility=hidden", "-ffunction-sections", "-fdata-sections",
        "-include", "ios/include/ios_compat.h", "-Iios/include",
        "-I" + str(stage_dir / "android/host"),
        "-I" + str(stage_dir / "android/runtime"),
        "-I" + str(stage_dir / "android/render"),
        "-Iandroid/runtime", "-Iandroid/host",
    ]
    B.GENERATED_FLAGS = common_flags + ["-O" + a.opt, "-w", "-DRECOMP_GENERATED_CODE", "-DRECOMP_LOCAL_REGS"]
    host_flags = common_flags + ["-O" + a.opt, "-std=gnu11", "-Wno-macro-redefined", "-Wno-unused-function", "-Wno-unused-variable", "-DVOID_ANDROID_APP"]
    objc_flags = host_flags + ["-fobjc-arc"]

    builtins = B.render_builtins()
    btxt = builtins.read_text(encoding="utf-8")
    btxt = btxt.replace(
        "float m = 2.0 * sqrt(r.x * r.x + r.y * r.y + (r.z + 1.0) * (r.z + 1.0));",
        "float m = max(2.0 * sqrt(r.x * r.x + r.y * r.y + (r.z + 1.0) * (r.z + 1.0)), 1e-6);",
    )
    btxt = btxt.replace(
        "else if (mode == 3) v = vec4(reflect(normalize(ec), nrm), 1.0);",
        "else if (mode == 3) { vec3 _ed = length(ec) > 1e-6 ? normalize(ec) : vec3(0.0, 0.0, 1.0); vec3 _rn = length(nrm) > 1e-6 ? normalize(nrm) : vec3(0.0, 0.0, 1.0); v = vec4(reflect(_ed, _rn), 1.0); }",
    )
    btxt = btxt.replace(
        "else if (mode == 4) v = ff_sphere(reflect(normalize(ec), nrm));",
        "else if (mode == 4) { vec3 _ed = length(ec) > 1e-6 ? normalize(ec) : vec3(0.0, 0.0, 1.0); vec3 _rn = length(nrm) > 1e-6 ? normalize(nrm) : vec3(0.0, 0.0, 1.0); v = ff_sphere(reflect(_ed, _rn)); }",
    )
    builtins.write_text(btxt, encoding="utf-8")
    headers = (
        list((B.ROOT / "ios/include").rglob("*.h"))
        + list((stage_dir / "android").rglob("*.h"))
        + [builtins]
    )
    digest = hashlib.sha256("".join(B.sha_file(h) for h in sorted(headers)).encode()).hexdigest()
    compilers = {str(c): B.sha_file(c) for c in (B.CLANG, B.CLANGXX)}
    cache_path = B.OUT / "objects.json"
    cache = json.loads(cache_path.read_text()) if cache_path.exists() else {}
    objects = []

    def job(source, flags):
        rel_src = source.relative_to(stage_dir) if source.is_relative_to(stage_dir) else source.relative_to(B.ROOT)
        obj = B.OUT / "obj" / rel_src.with_suffix(".o")
        compiler = B.CLANGXX if source.suffix == ".cpp" else B.CLANG
        fragments = [builtins] if source.name == "s2r_shaderlib.c" else B.included_fragments(B.ROOT / rel_src)
        fp = hashlib.sha256(json.dumps([
            B.sha_file(source), digest, compilers[str(compiler)], flags,
            [(str(f), B.sha_file(f)) for f in fragments]
        ]).encode()).hexdigest()
        return source, obj, flags, fp

    def compile_group(jobs, label):
        started = time.monotonic()
        counts = {"compiled": 0, "reused": 0}
        failures = []
        with ThreadPoolExecutor(max_workers=a.jobs) as pool:
            pending = {pool.submit(B.compile_one, *j, cache): j for j in jobs}
            for f in as_completed(pending):
                try:
                    rel, status, elapsed, entry = f.result()
                except RuntimeError as error:
                    failures.append(str(error))
                    print(str(error), flush=True)
                    continue
                counts[status] += 1
                cache[rel] = entry
                done = sum(counts.values())
                if done % 25 == 0 or done == len(jobs):
                    print(f"[{label}] {done}/{len(jobs)} {counts} ({int(time.monotonic() - started)}s)", flush=True)
                    cache_path.write_text(json.dumps(cache, indent=1))
        cache_path.write_text(json.dumps(cache, indent=1))
        objects.extend(j[1] for j in jobs)
        if failures:
            raise SystemExit(f"iOS compilation failed ({label}): {len(failures)} source(s)")

    skip_android = {"audio.c", "android_main.c"}
    host_srcs = [stage_darwin_source(s, stage_dir) for s in B.host_sources() if s.name not in skip_android]
    jobs = [job(s, host_flags) for s in host_srcs]
    jobs.append(job(B.ROOT / "ios/ios_audio.c", host_flags))
    jobs.append(job(B.ROOT / "ios/ios_platform.m", objc_flags))
    

    mojo_defs = [f for f in B.MOJO_FLAGS if f.startswith("-D")]
    jobs += [job(B.ROOT / B.MOJO_DIR / n, common_flags + mojo_defs + ["-O" + a.opt, "-w", "-I" + B.MOJO_DIR]) for n in B.MOJO_SOURCES]
    jobs += [
        job(stage_darwin_source(s, stage_dir), host_flags + ["-I" + str(B.RENDER_GEN), "-I" + B.MOJO_DIR])
        for s in sorted(B.RENDER_DIR.glob("*.c"))
        if s.name not in ("s2r_vulkan.c", "s2r_vkdriver.c")
    ]
    native_enum = B.resource_enumeration_source(local_xmm=True)
    if native_enum:
        jobs.append(job(native_enum, B.GENERATED_FLAGS))
    compile_group(jobs, "host+render")

    if not a.host_only:
        gen_jobs = []
        for origin in B.generated_sources():
            source, extra = B.override_source(origin, local_xmm=True)
            gen_jobs.append(job(source, B.GENERATED_FLAGS + extra))
        compile_group(sorted(gen_jobs, key=lambda j: -j[0].stat().st_size), "lifted-c")
    else:
        for origin in B.generated_sources():
            source, _ = B.override_source(origin, local_xmm=True)
            objects.append(B.OUT / "obj" / source.relative_to(B.ROOT).with_suffix(".o"))

    rsp = B.OUT / "libtool.rsp"
    objects = list(dict.fromkeys(objects))
    rsp.write_text("\n".join(str(o) for o in objects))
    archive = B.OUT / "libsims2_ios.a"
    subprocess.run([str(libtool), "-static", "-o", str(archive), "-filelist", str(rsp)], check=True)
    print(f"Created {archive} ({archive.stat().st_size / 1e6:.1f} MB)", flush=True)

if __name__ == "__main__":
    main()
