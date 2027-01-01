/* Input state: what Android touch controls (or a test script) produce, kept
 * as Win32 virtual keys, DirectInput scan codes, a relative mouse and an
 * absolute cursor. Host threads record events; guest message APIs and
 * DirectInput read them under the machine lock. */
#include "host.h"
#include "input.h"
#include "sims2_settings.h"
#ifdef VOID_HAS_CASTAWAY
#include "sims2_cs_drag.h"
#endif

static pthread_mutex_t input_lock = PTHREAD_MUTEX_INITIALIZER;
#ifdef VOID_HAS_CASTAWAY
int s2_cs_movie_escape(void) __attribute__((weak));
#endif
static pthread_mutex_t pump_lock = PTHREAD_MUTEX_INITIALIZER;
static int screen_w = 1280, screen_h = 720;
static int cursor_x = 640, cursor_y = 360;
static uint8_t vk_down[256], vk_toggle[256];
static uint8_t dik_down[256];
/* Pressed since the last snapshot: a tap shorter than a frame (a touch
 * button, a slow map frame) is still seen once by a game that polls with
 * GetDeviceState, as GetAsyncKeyState's "pressed since" bit does on Windows. */
static uint8_t dik_latched[256], mouse_latched[8];
static int32_t mouse_dx, mouse_dy, mouse_dz;
static uint8_t mouse_buttons[8];
static uint32_t sequence;

#define RING 256
typedef struct { void_input_event e[RING]; int head, count; } ring_t;
static ring_t key_ring, mouse_ring;

typedef struct { uint32_t msg, wparam, lparam, warp_hwnd; } pending_t;
static pending_t pending[512];
static int pending_count;
#ifdef VOID_HAS_CASTAWAY
static uint64_t pointer_generation = 1;
#endif

static int pending_limit(void)
{
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway()) return 511; /* one slot for guest recenter feedback */
#endif
    return 512;
}

void void_input_screen_size(int *w, int *h)
{
    pthread_mutex_lock(&input_lock);
    *w = screen_w; *h = screen_h;
    pthread_mutex_unlock(&input_lock);
}
void void_input_set_screen_size(int w, int h)
{
    pthread_mutex_lock(&input_lock);
#ifdef VOID_HAS_CASTAWAY
    int changed = w != screen_w || h != screen_h;
#endif
    screen_w = w; screen_h = h;
    if (cursor_x >= w) cursor_x = w / 2;
    if (cursor_y >= h) cursor_y = h / 2;
    pthread_mutex_unlock(&input_lock);
#ifdef VOID_HAS_CASTAWAY
    /* Producer order is pick_lock -> input_lock, never the reverse. */
    if (changed && s2_is_castaway()) s2_touch_cs_invalidate();
#endif
}

void void_input_cursor(uint32_t *x, uint32_t *y)
{
    pthread_mutex_lock(&input_lock);
    *x = (uint32_t)cursor_x; *y = (uint32_t)cursor_y;
    pthread_mutex_unlock(&input_lock);
}

void void_input_set_cursor(int x, int y)
{
    pthread_mutex_lock(&input_lock);
    cursor_x = x < 0 ? 0 : x >= screen_w ? screen_w - 1 : x;
    cursor_y = y < 0 ? 0 : y >= screen_h ? screen_h - 1 : y;
    pthread_mutex_unlock(&input_lock);
}

int16_t void_input_key_state(uint32_t vk)
{
    pthread_mutex_lock(&input_lock);
    int16_t s = (int16_t)((vk_down[vk & 0xFF] ? 0x8000 : 0) | (vk_toggle[vk & 0xFF] & 1));
    pthread_mutex_unlock(&input_lock);
    return s;
}

uint32_t void_input_vk_char(uint32_t vk)
{
    int shift = vk_down[0x10] != 0;
    if (vk >= 'A' && vk <= 'Z') return shift ? vk : vk + 32;
    if (vk >= '0' && vk <= '9') return vk;
    switch (vk) {
    case 0x20: return ' ';
    case 0x0D: return '\r';
    case 0x08: return 8;
    case 0x1B: return 27;
    case 0x09: return '\t';
    case 0xBD: return shift ? '_' : '-';
    case 0xBB: return shift ? '+' : '=';
    case 0xBE: return shift ? '>' : '.';
    case 0xBC: return shift ? '<' : ',';
    case 0xBF: return shift ? '?' : '/';
    case 0xBA: return shift ? ':' : ';';
    case 0xDE: return shift ? '"' : '\'';
    case 0xC0: return shift ? '~' : '`';
    default: return 0;
    }
}

/* Virtual key -> DirectInput scan code (DIK_*). */
uint32_t void_vk_to_dik(uint32_t vk)
{
    static const uint8_t letters[26] = {
        0x1E,0x30,0x2E,0x20,0x12,0x21,0x22,0x23,0x17,0x24,0x25,0x26,0x32,
        0x31,0x18,0x19,0x10,0x13,0x1F,0x14,0x16,0x2F,0x11,0x2D,0x15,0x2C };
    static const uint8_t digits[10] = { 0x0B,0x02,0x03,0x04,0x05,0x06,0x07,0x08,0x09,0x0A };
    if (vk >= 'A' && vk <= 'Z') return letters[vk - 'A'];
    if (vk >= '0' && vk <= '9') return digits[vk - '0'];
    if (vk >= 0x70 && vk <= 0x79) return 0x3B + (vk - 0x70);   /* F1..F10 */
    switch (vk) {
    case 0x7A: return 0x57;   /* F11 */
    case 0x7B: return 0x58;   /* F12 */
    case 0x1B: return 0x01;   /* ESCAPE */
    case 0x0D: return 0x1C;   /* RETURN */
    case 0x20: return 0x39;   /* SPACE */
    case 0x09: return 0x0F;   /* TAB */
    case 0x08: return 0x0E;   /* BACK */
    case 0x10: case 0xA0: return 0x2A;   /* LSHIFT */
    case 0xA1: return 0x36;   /* RSHIFT */
    case 0x11: case 0xA2: return 0x1D;   /* LCONTROL */
    case 0xA3: return 0x9D;   /* RCONTROL */
    case 0x12: case 0xA4: return 0x38;   /* LMENU */
    case 0xA5: return 0xB8;   /* RMENU */
    case 0x25: return 0xCB;   /* LEFT */
    case 0x26: return 0xC8;   /* UP */
    case 0x27: return 0xCD;   /* RIGHT */
    case 0x28: return 0xD0;   /* DOWN */
    case 0x21: return 0xC9;   /* PRIOR (Page Up) */
    case 0x22: return 0xD1;   /* NEXT (Page Down) */
    case 0x24: return 0xC7;   /* HOME */
    case 0x23: return 0xCF;   /* END */
    case 0x2D: return 0xD2;   /* INSERT */
    case 0x2E: return 0xD3;   /* DELETE */
    case 0xBD: return 0x0C;   /* MINUS */
    case 0xBB: return 0x0D;   /* EQUALS */
    case 0xC0: return 0x29;   /* GRAVE */
    case 0xBA: return 0x27;   /* SEMICOLON */
    case 0xDE: return 0x28;   /* APOSTROPHE */
    case 0xBC: return 0x33;   /* COMMA */
    case 0xBE: return 0x34;   /* PERIOD */
    case 0xBF: return 0x35;   /* SLASH */
    case 0xDB: return 0x1A;   /* LBRACKET */
    case 0xDD: return 0x1B;   /* RBRACKET */
    case 0xDC: return 0x2B;   /* BACKSLASH */
    case 0x13: return 0xC5;   /* PAUSE */
    default: return 0;
    }
}

static void ring_push(ring_t *r, uint32_t ofs, uint32_t data)
{
    void_input_event *e = &r->e[(r->head + r->count) % RING];
    if (r->count == RING) { r->head = (r->head + 1) % RING; --r->count; e = &r->e[(r->head + r->count) % RING]; }
    e->ofs = ofs; e->data = data; e->time = void_tick_ms(); e->seq = ++sequence;
    ++r->count;
}

static int ring_take(ring_t *r, void_input_event *out, int max, int peek)
{
    pthread_mutex_lock(&input_lock);
    int n = r->count < max ? r->count : max;
    for (int i = 0; i < n; ++i) out[i] = r->e[(r->head + i) % RING];
    if (!peek) { r->head = (r->head + n) % RING; r->count -= n; }
    pthread_mutex_unlock(&input_lock);
    return n;
}

/* The MK_* key state Windows puts in a mouse message's wParam: buttons
 * (left 0x1, right 0x2, middle 0x10) and Shift 0x4 / Ctrl 0x8 as they are
 * once the message's own change applied. Called with input_lock held. */
static uint32_t mouse_key_state(void)
{
    return (vk_down[0x01] ? 0x0001u : 0) | (vk_down[0x02] ? 0x0002u : 0) | (vk_down[0x04] ? 0x0010u : 0) |
           (vk_down[0x10] ? 0x0004u : 0) | (vk_down[0x11] ? 0x0008u : 0);
}

static void pend(uint32_t msg, uint32_t wparam, uint32_t lparam)
{
#ifdef __APPLE__
    /* Coalesce consecutive WM_MOUSEMOVE entries with identical button/modifier state so
     * 120Hz touch drags do not queue multiple redundant raycasts/road-snaps per game tick. */
    if (msg == 0x0200u && pending_count > 0 &&
        pending[pending_count - 1].msg == 0x0200u &&
        pending[pending_count - 1].wparam == wparam &&
        pending[pending_count - 1].warp_hwnd == 0) {
        pending[pending_count - 1].lparam = lparam;
        return;
    }
#endif
    if (pending_count < pending_limit()) pending[pending_count++] = (pending_t){msg, wparam, lparam, 0};
}

#ifdef VOID_HAS_CASTAWAY
int void_input_cs_point_barrier(unsigned serial)
{
    pthread_mutex_lock(&input_lock);
    int accepted = pending_count < pending_limit();
    if (accepted) pend(VOID_TOUCH_QUERY_MESSAGE, VOID_CS_POINT_COOKIE, serial);
    pthread_mutex_unlock(&input_lock);
    return accepted;
}

uint64_t void_input_cs_idle_generation(void)
{
    pthread_mutex_lock(&input_lock);
    /* Orbit bindings also consult the asynchronous modifiers, including Alt. */
    uint64_t generation = (mouse_key_state() || vk_down[0x12]) ? 0 : pointer_generation;
    pthread_mutex_unlock(&input_lock);
    return generation;
}

int void_input_cs_position(uint64_t generation, int width, int height, int x, int y)
{
    pthread_mutex_lock(&input_lock);
    int ok = generation == pointer_generation && !mouse_key_state() && !vk_down[0x12] &&
        width == screen_w && height == screen_h;
    if (ok) { cursor_x = x; cursor_y = y; }
    pthread_mutex_unlock(&input_lock);
    return ok;
}

void void_input_cs_recenter(uint32_t hwnd, int x, int y)
{
    pthread_mutex_lock(&input_lock);
    x = x < 0 ? 0 : x >= screen_w ? screen_w - 1 : x;
    y = y < 0 ? 0 : y >= screen_h ? screen_h - 1 : y;
    int moved = x != cursor_x || y != cursor_y;
    cursor_x = x;
    cursor_y = y;
    /* A guest warp is not DirectInput motion or another physical sample.
     * If a physical up is already pending, don't manufacture a held move. */
    if (moved && (mouse_key_state() & 0x10u) && pending_count < 512)
        pending[pending_count++] = (pending_t){0x0200u, mouse_key_state(),
            ((uint32_t)y << 16) | (uint16_t)x, hwnd};
    pthread_mutex_unlock(&input_lock);
}
#endif

int void_input_touch_barrier(uint32_t serial)
{
    pthread_mutex_lock(&input_lock);
    int accepted = pending_count < pending_limit();
    if (accepted) pend(VOID_TOUCH_QUERY_MESSAGE, VOID_TOUCH_QUERY_COOKIE, serial);
    pthread_mutex_unlock(&input_lock);
    return accepted;
}

/* The game's character handler consumes UTF-8 bytes. Reserve a whole commit
 * so a busy game cannot receive half a name or half a multibyte character. */
int void_input_text(const uint16_t *text, uint32_t length)
{
    if (length > 128 || (!text && length)) return 0;
    char bytes[128 * 3];
    uint32_t count = 0;
    for (uint32_t i = 0; i < length; ++i) {
        uint32_t ch = text[i];
        if (ch >= 0xD800 && ch <= 0xDBFF && i + 1 < length && text[i + 1] >= 0xDC00 && text[i + 1] <= 0xDFFF) {
            ch = 0x10000u + ((ch - 0xD800u) << 10) + (text[++i] - 0xDC00u);
        } else if (ch >= 0xD800 && ch <= 0xDFFF) ch = 0xFFFD;
        count += (uint32_t)void_utf8_encode(ch, bytes + count);
    }
    pthread_mutex_lock(&input_lock);
    int room = pending_limit() - pending_count;
    int accepted = room >= 0 && count <= (uint32_t)room;
    if (accepted)
        for (uint32_t i = 0; i < count; ++i) pend(0x0102u, (uint8_t)bytes[i], 1u);
    pthread_mutex_unlock(&input_lock);
    return accepted;
}

/* A modifier arrives as its generic VK (VK_CONTROL from a scan code or a
 * script) or a sided one; a keyboard's key is a sided key. Windows keeps the
 * sided and the generic state (GetAsyncKeyState answers both) and posts the
 * generic VK in WM_KEYDOWN/UP. */
void void_input_key(uint32_t vk, int down)
{
    vk &= 0xFF;
#ifdef VOID_HAS_CASTAWAY
    if (vk == 0x1B && down && s2_is_castaway() && s2_cs_movie_escape) s2_cs_movie_escape();
#endif
    if (vk >= 0x10 && vk <= 0x12) vk = 0xA0 + 2 * (vk - 0x10);   /* SHIFT, CONTROL, MENU -> left */
    uint32_t message_vk = vk >= 0xA0 && vk <= 0xA5 ? 0x10 + (vk - 0xA0) / 2 : vk;
    pthread_mutex_lock(&input_lock);
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway() && (s2_cs_drag_busy() || message_vk == 1 || message_vk == 2 || message_vk == 4 ||
        (message_vk >= 0x10 && message_vk <= 0x12))) ++pointer_generation;
#endif
    int was = vk_down[vk];
    vk_down[vk] = (uint8_t)(down != 0);
    if (down && !was) vk_toggle[vk] ^= 1;
    uint32_t dik = void_vk_to_dik(vk);
    if (dik) {
        dik_down[dik] = down ? 0x80 : 0;
        if (down) dik_latched[dik] = 0x80;
        ring_push(&key_ring, dik, down ? 0x80u : 0u);
    }
    if (vk == 0xA0 || vk == 0xA1) vk_down[0x10] = vk_down[0xA0] | vk_down[0xA1];
    if (vk == 0xA2 || vk == 0xA3) vk_down[0x11] = vk_down[0xA2] | vk_down[0xA3];
    if (vk == 0xA4 || vk == 0xA5) vk_down[0x12] = vk_down[0xA4] | vk_down[0xA5];
    uint32_t lparam = 1u | (dik << 16) | (down ? 0u : 0xC0000000u) | (was && down ? 0x40000000u : 0u);
    pend(down ? 0x0100u : 0x0101u, message_vk, lparam);
    pthread_mutex_unlock(&input_lock);
}

void void_input_mouse_move(int dx, int dy)
{
    if (!dx && !dy) return;
    pthread_mutex_lock(&input_lock);
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway()) ++pointer_generation;
#endif
    mouse_dx += dx; mouse_dy += dy;
    cursor_x += dx; cursor_y += dy;
    if (cursor_x < 0) cursor_x = 0;
    if (cursor_y < 0) cursor_y = 0;
    if (cursor_x >= screen_w) cursor_x = screen_w - 1;
    if (cursor_y >= screen_h) cursor_y = screen_h - 1;
    if (dx) ring_push(&mouse_ring, 0, (uint32_t)dx);     /* DIMOFS_X */
    if (dy) ring_push(&mouse_ring, 4, (uint32_t)dy);     /* DIMOFS_Y */
    pend(0x0200u, mouse_key_state(), ((uint32_t)(cursor_y & 0xFFFF) << 16) | (uint32_t)(cursor_x & 0xFFFF));
    pthread_mutex_unlock(&input_lock);
}

void void_input_mouse_move_to(int x0, int y0, int x1, int y1)
{
    pthread_mutex_lock(&input_lock);
    int w = screen_w, h = screen_h;
    if (w <= 0 || h <= 0) {
        pthread_mutex_unlock(&input_lock);
        return;
    }
    int cx0 = x0 < 0 ? 0 : (x0 >= w ? w - 1 : x0);
    int cy0 = y0 < 0 ? 0 : (y0 >= h ? h - 1 : y0);
    int cx1 = x1 < 0 ? 0 : (x1 >= w ? w - 1 : x1);
    int cy1 = y1 < 0 ? 0 : (y1 >= h ? h - 1 : y1);
    int dx = cx1 - cx0;
    int dy = cy1 - cy0;
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway()) ++pointer_generation;
#endif
    cursor_x = cx1;
    cursor_y = cy1;
    if (dx || dy) {
        mouse_dx += dx;
        mouse_dy += dy;
        if (dx) ring_push(&mouse_ring, 0, (uint32_t)dx);     /* DIMOFS_X */
        if (dy) ring_push(&mouse_ring, 4, (uint32_t)dy);     /* DIMOFS_Y */
    }
    pend(0x0200u, mouse_key_state(), ((uint32_t)(cursor_y & 0xFFFF) << 16) | (uint32_t)(cursor_x & 0xFFFF));
    pthread_mutex_unlock(&input_lock);
}

void void_input_mouse_warp(int x, int y)
{
    pthread_mutex_lock(&input_lock);
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway()) ++pointer_generation;
#endif
    cursor_x = x < 0 ? 0 : x >= screen_w ? screen_w - 1 : x;
    cursor_y = y < 0 ? 0 : y >= screen_h ? screen_h - 1 : y;
    pend(0x0200u, mouse_key_state(), ((uint32_t)(cursor_y & 0xFFFF) << 16) | (uint32_t)(cursor_x & 0xFFFF));
    pthread_mutex_unlock(&input_lock);
}

void void_input_mouse_button(int button, int down)
{
    if (button < 0 || button > 7) return;
    VLOG("[input] button %d %s at %d,%d (%.3f s)", button, down ? "down" : "up", cursor_x, cursor_y,
         (double)void_monotonic_ns() / 1e9);
    pthread_mutex_lock(&input_lock);
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway()) ++pointer_generation;
#endif
    mouse_buttons[button] = down ? 0x80 : 0;
    if (down) mouse_latched[button] = 0x80;
    static const uint8_t vks[3] = { 0x01, 0x02, 0x04 };
    if (button < 3) vk_down[vks[button]] = (uint8_t)(down != 0);
    ring_push(&mouse_ring, 12u + (uint32_t)button, down ? 0x80u : 0u);   /* DIMOFS_BUTTON0.. */
    static const uint32_t downs[3] = { 0x0201, 0x0204, 0x0207 }, ups[3] = { 0x0202, 0x0205, 0x0208 };
    if (button < 3) pend(down ? downs[button] : ups[button], mouse_key_state(),
                         ((uint32_t)(cursor_y & 0xFFFF) << 16) | (uint32_t)(cursor_x & 0xFFFF));
    pthread_mutex_unlock(&input_lock);
}

void void_input_mouse_wheel(int delta)
{
    pthread_mutex_lock(&input_lock);
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway()) ++pointer_generation;
#endif
    mouse_dz += delta;
    ring_push(&mouse_ring, 8, (uint32_t)delta);
    pend(0x020Au, ((uint32_t)(delta & 0xFFFF) << 16) | mouse_key_state(),
         ((uint32_t)(cursor_y & 0xFFFF) << 16) | (uint32_t)(cursor_x & 0xFFFF));
    pthread_mutex_unlock(&input_lock);
}

void void_input_keyboard_snapshot(uint8_t keys[256])
{
    pthread_mutex_lock(&input_lock);
    for (int i = 0; i < 256; ++i) keys[i] = dik_down[i] | dik_latched[i];
    memset(dik_latched, 0, sizeof dik_latched);
    pthread_mutex_unlock(&input_lock);
}

void void_input_mouse_snapshot(int32_t *dx, int32_t *dy, int32_t *dz, uint8_t buttons[8])
{
    pthread_mutex_lock(&input_lock);
    *dx = mouse_dx; *dy = mouse_dy; *dz = mouse_dz;
    mouse_dx = mouse_dy = mouse_dz = 0;
    for (int i = 0; i < 8; ++i) buttons[i] = mouse_buttons[i] | mouse_latched[i];
    memset(mouse_latched, 0, sizeof mouse_latched);
    pthread_mutex_unlock(&input_lock);
}

int void_input_keyboard_events(void_input_event *out, int max, int peek) { return ring_take(&key_ring, out, max, peek); }
int void_input_mouse_events(void_input_event *out, int max, int peek) { return ring_take(&mouse_ring, out, max, peek); }

int void_input_active(void)
{
    pthread_mutex_lock(&input_lock);
    int active = pending_count != 0;
    for (unsigned i = 0; !active && i < sizeof vk_down; ++i) active = vk_down[i] != 0;
    for (unsigned i = 0; !active && i < sizeof mouse_buttons; ++i) active = mouse_buttons[i] != 0;
    pthread_mutex_unlock(&input_lock);
    return active;
}

void void_input_pump(void)
{
    /* Keep detached batches ordered when multiple guest threads pump input. */
    pthread_mutex_lock(&pump_lock);
    s2_touch_pump();
    pending_t local[512];
    int n;
    pthread_mutex_lock(&input_lock);
    n = pending_count;
    memcpy(local, pending, sizeof(pending_t) * (size_t)n);
    pending_count = 0;
    pthread_mutex_unlock(&input_lock);
    uint32_t hwnd = void_window_main();
    for (int i = 0; i < n; ++i) {
        const pending_t *p = &local[i];
#ifdef VOID_HAS_CASTAWAY
        if (p->warp_hwnd) { void_cs_post_recenter(p->warp_hwnd, p->wparam, p->lparam); continue; }
        if (s2_is_castaway()) {
            if (hwnd) void_cs_post_input(hwnd, p->msg, p->wparam, p->lparam);
            else if (p->msg == VOID_TOUCH_QUERY_MESSAGE && p->wparam == VOID_TOUCH_QUERY_COOKIE)
                s2_touch_cs_drop_marker(p->lparam);
            continue;
        }
#endif
        if (hwnd) void_post_message(hwnd, p->msg, p->wparam, p->lparam);
    }
    pthread_mutex_unlock(&pump_lock);
}
