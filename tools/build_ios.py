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
        text += "\nvoid s2r_set_cache_dir(const char *p) { if (p) snprintf(cache_dir, sizeof cache_dir, \"%s\", p); }\n"
    if name == "sims2_settings.c":
        text = text.replace(
            "static int render_scale = 100;",
            "static _Atomic int render_scale = 100;\nstatic _Atomic int ios_aspect_mode = 0;",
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
            "    if (aspect_override) { int am = atoi(aspect_override); atomic_store(&ios_aspect_mode, am >= 0 && am <= 2 ? am : 0); }",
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
            "int s2_ios_get_aspect_mode(void) { return atomic_load(&ios_aspect_mode); }\n"
            "void s2_ios_set_aspect_mode(int mode) {\n"
            "    int v = (mode >= 0 && mode <= 2) ? mode : 0;\n"
            "    atomic_store(&ios_aspect_mode, v);\n"
            "    ui_layout_pending = 1;\n"
            "    s2_ui_scale_requested(ui_scale);\n"
            "    void_log(\"[ios-gfx] aspect_mode=%d\", v);\n"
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
    if name == "s2r_gles.c":
        text = "#include \"ios_gles30_helper.h\"\n" + text
        text = text.replace("minor >= 1 && !G.context", "minor >= 0 && !G.context")
        text = text.replace(
            "    int compressed, depth;",
            "    int compressed, depth, has_stencil, mips_dirty;",
            1
        )
        text = text.replace(
            "    GLuint depth_rb;\n    uint32_t samples;",
            "    GLuint depth_rb;\n    uint32_t samples;\n    uint8_t depth_stencil;",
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
            "    if (k->depth_rb) glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_STENCIL_ATTACHMENT, GL_RENDERBUFFER, k->depth_rb);",
            "    if (k->depth_rb) glFramebufferRenderbuffer(GL_FRAMEBUFFER, k->depth_stencil ? GL_DEPTH_STENCIL_ATTACHMENT : GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, k->depth_rb);",
            1
        )
        text = text.replace(
            "    if (!zt && have && held_z && held_img && held_z->width >= tw && held_z->height >= th && held_z->rb) {",
            "    if (!zt && have && c[0].img && c[0].img->screen_sized && held_z && held_img && held_img->screen_sized && held_z->width == tw && held_z->height == th && held_z->rb) {",
            1
        )
        text = text.replace(
            "    if (zt) k.depth_rb = samples ? depth_ms(zt, samples) : zt->rb;",
            "    if (zt) { k.depth_rb = samples ? depth_ms(zt, samples) : zt->rb; k.depth_stencil = (uint8_t)(zt->has_stencil != 0); }",
            1
        )
        text = text.replace(
            "        if (zt && zt->ms_samples > 1) { k.depth_rb = 0; zt = NULL; }\n"
            "        else if (zt) k.depth_rb = zt->rb;",
            "        if (zt && zt->ms_samples > 1) { k.depth_rb = 0; k.depth_stencil = 0; zt = NULL; }\n"
            "        else if (zt) { k.depth_rb = zt->rb; k.depth_stencil = (uint8_t)(zt->has_stencil != 0); }",
            1
        )
        text = text.replace(
            "        bind_unit_texture(unit, g->target, g->name);",
            "        if (g->mips_dirty && !g->compressed && g->levels > 1) { g->mips_dirty = 0; gl_image_mips(d, img); }\n"
            "        bind_unit_texture(unit, g->target, g->name);",
            1
        )
        text = text.replace(
            "        if (written) ++written->write_serial;",
            "        if (written) { ++written->write_serial; if (!written->depth && !written->compressed && written->levels > 1) written->mips_dirty = 1; }",
            1
        )
        text = text.replace(
            "    if (written) ++written->write_serial;\n    if (s2r_tilesafe) glFinish();",
            "    if (written) { ++written->write_serial; if (!written->depth && !written->compressed && written->levels > 1) written->mips_dirty = 1; }\n    if (s2r_tilesafe) glFinish();",
            1
        )
        text = text.replace(
            "    gl_tex *written = c[0].img ? (gl_tex *)c[0].img->backend : NULL;\n"
            "    if (written) ++written->write_serial;",
            "    for (int _ci = 0; _ci < 4; ++_ci) {\n"
            "        gl_tex *written = c[_ci].img ? (gl_tex *)c[_ci].img->backend : NULL;\n"
            "        if (written) { ++written->write_serial; if (!written->depth && !written->compressed && written->levels > 1) written->mips_dirty = 1; }\n"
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
            "    if (!t->depth && !t->compressed && t->levels > 1) t->mips_dirty = 1;\n"
            "    glBindFramebuffer(GL_FRAMEBUFFER, 0);\n"
            "    G.cur_fbo = (GLuint)-1;\n"
            "    G.raster_valid = 0;\n"
            "    if (s2r_tilesafe) glFinish();\n"
            "    gl_check(\"StretchRect\");",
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
        "-fvisibility=hidden", "-ffunction-sections", "-fdata-sections", 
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
