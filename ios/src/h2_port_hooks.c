/*
 * h2_port_hooks.c - the game-layer functions the lifted code calls, for iPad.
 *
 * The Windows build gets these from src/h2_coop.c (co-op experiment),
 * src/h2_interp.c (smooth motion), src/h2_mouse.c, src/h2_diag.c and
 * src/main.c. On iPad, phase 3a, every feature behind them is off, so each
 * returns what the Windows version returns when its feature is off:
 * co-op gates 0 (the game's own rule), world type passed through, the rest
 * do nothing. The vblank wait is real: an event like main.c's, on pthreads.
 */
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

extern ptrdiff_t g_xbox_mem_offset;
extern void xbox_IrqSafePoint(void);

/* main.c globals */
int g_halo2_single_vblank;   /* set by ios_main.c */
int g_halo2_unlock_levels;   /* set by ios_main.c (H2_UNLOCK_LEVELS, default on) */

/* ── co-op experiment: off ─────────────────────────────────── */
int h2_coop_allow_machines(uint32_t machines) { (void)machines; return 0; }
int h2_coop_allow_players(uint32_t total, uint32_t local) { (void)total; (void)local; return 0; }
int h2_coop_defer_start(uint32_t s, uint32_t o, uint32_t a) { (void)s; (void)o; (void)a; return 0; }
int h2_coop_hold_early(void) { return 0; }
int h2_coop_hold_start(uint32_t session) { (void)session; return 0; }
int h2_coop_hold_ticks(uint32_t world, uint32_t ready) { (void)world; (void)ready; return 0; }
int h2_coop_net_memory(uint32_t options) { (void)options; return 0; }
int h2_coop_tick_gate(uint32_t game) { (void)game; return 0; }
uint32_t h2_coop_world_type(uint32_t type, int becoming_host) { (void)becoming_host; return type; }
void h2_coop_backtrace(const char *w, uint32_t a, uint32_t sp) { (void)w; (void)a; (void)sp; }
void h2_coop_count(int idx, const char *name) { (void)idx; (void)name; }
void h2_coop_decode_failed(void) {}
void h2_coop_game_tick(uint32_t t, uint32_t f, uint32_t tm, uint32_t s) { (void)t; (void)f; (void)tm; (void)s; }
void h2_coop_note_decoder(uint32_t fn) { (void)fn; }
void h2_coop_options(uint32_t va) { (void)va; }
void h2_coop_recv(uint32_t type) { (void)type; }
void h2_coop_send(uint32_t p, uint32_t t, uint32_t s) { (void)p; (void)t; (void)s; }
void h2_coop_send_peer(uint32_t t, uint32_t s, uint32_t c) { (void)t; (void)s; (void)c; }
void h2_coop_sim_update(uint32_t update) { (void)update; }
void h2_coop_sync_build(uint32_t view, uint32_t update) { (void)view; (void)update; }
void h2_coop_sync_decode(uint32_t update) { (void)update; }
void h2_coop_sync_encode(uint32_t update) { (void)update; }
void h2_coop_tick(const char *what) { (void)what; }
void h2_coop_tick_begin(void) {}
void h2_coop_tick_end(void) {}
void h2_coop_trace(const char *w, uint32_t a, uint32_t b, uint32_t r) { (void)w; (void)a; (void)b; (void)r; }
void h2_coop_view_state(uint32_t view, uint32_t state) { (void)view; (void)state; }
void h2_coop_watch(int id, const char *w, uint32_t a, uint32_t b, uint32_t c) { (void)id; (void)w; (void)a; (void)b; (void)c; }
void h2_coop_world_set(uint32_t type) { (void)type; }

/* ── smooth motion (h2_interp.c): off, the game draws its own 30 Hz frames ── */
void h2_interp_camera_copied(void) {}
void h2_interp_first_person(uint32_t sets, uint32_t count) { (void)sets; (void)count; }
void h2_interp_render_begin(void) {}
void h2_interp_render_end(void) {}
void h2_interp_view_objects(int after) { (void)after; }
void h2_interp_view_render(uint32_t c, uint32_t c2) { (void)c; (void)c2; }
void h2_interp_world_updated(void) {}

/* ── widescreen (settings.c): the game's own 4:3 view ── */
float g_h2_wide_fov = 1.0f;
float g_h2_ws_aspect_mul = 4.0f / 3.0f;

/* ── account recovery (h2_account.c, recomp_manual.c's override): off ── */
void (*h2_account_kernel_override(uint32_t xbox_va))(void) { (void)xbox_va; return NULL; }

/* ── mouse aim, centred crosshair, [GAME] screen log: off ──── */
void sub_0018A300_enter(void) {}   /* h2_mouse.c: mouse turn, entry hook of sub_0018A300 */
void h2_mouse_live_menu(int live) { (void)live; }
void h2_view_camera_finish(uint32_t camera) { (void)camera; }
void h2_diag_screen(uint32_t id, uint32_t arg2)
{
    static int lines;
    if (lines < 200) {   /* the screens the game opens: useful in a boot log */
        lines++;
        printf("[GAME] screen 0x%08X (0x%08X)\n", id, arg2);
    }
}

/* ── vblank wait (main.c h2_vblank_signal / h2_vblank_wait) ── */
static pthread_mutex_t s_vbl_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t s_vbl_cond = PTHREAD_COND_INITIALIZER;

void h2_vblank_signal(void)
{
    pthread_mutex_lock(&s_vbl_lock);
    pthread_cond_broadcast(&s_vbl_cond);
    pthread_mutex_unlock(&s_vbl_lock);
}

static uint64_t h2_vblank_count(void)
{
    volatile uint32_t *c = (volatile uint32_t *)((uintptr_t)g_xbox_mem_offset + 0x4922D0u);
    uint32_t hi, lo;
    do {
        hi = c[1];
        lo = c[0];
    } while (hi != c[1]);
    return ((uint64_t)hi << 32) | lo;
}

void h2_vblank_wait(uint32_t target_lo, uint32_t target_hi)
{
    int64_t target = (int64_t)(((uint64_t)target_hi << 32) | target_lo);
    while ((int64_t)h2_vblank_count() < target) {
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        ts.tv_nsec += 2000000;   /* 2 ms backstop, as main.c */
        if (ts.tv_nsec >= 1000000000) { ts.tv_sec++; ts.tv_nsec -= 1000000000; }
        pthread_mutex_lock(&s_vbl_lock);
        pthread_cond_timedwait(&s_vbl_cond, &s_vbl_lock, &ts);
        pthread_mutex_unlock(&s_vbl_lock);
        xbox_IrqSafePoint();
    }
}
