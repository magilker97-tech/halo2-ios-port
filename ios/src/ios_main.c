/*
 * ios_main.c - Halo 2 recomp entry point for iPad (and the macOS link check).
 *
 * The portable counterpart of halo2-native-tu15/src/main.c. Phase 3a renders
 * on the CPU (the toolkit's pushbuffer executor) and shows frames through the
 * toolkit's SDL window (video/fb_present_sdl.c), which keeps SDL on the main
 * thread and runs the guest on its own pthread (xbox_HostWindowMain).
 *
 * Files, all in the app's Documents folder (Files app, or Finder / the Apple
 * Devices app on Windows with file sharing):
 *   game_files/          the imported disc (default.xbe 1.5 and the maps)
 *   data/                saves and settings, made on first run
 *   halo2-log.txt        this run's log: [CHECK] lines first, then the game's
 *   halo2-log-prev.txt   the run before
 */
#include <errno.h>
#include <execinfo.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/utsname.h>
#include <time.h>
#include <unistd.h>

#include <TargetConditionals.h>
#include <SDL.h>            /* SDL_main on iOS: SDL's UIKit delegate calls main below */

#include <xbox/xboxrecomp.h>
#include <kernel/nvnet.h>
#include <usb/ohci.h>
#include "video/video_player.h"   /* xbox_HostWindowMain */

void touch_controls_install(const char *build);   /* touch_controls.c */
int h2_launcher_run(const char *build);           /* launcher.m: the start screen */

#ifndef H2_PORT_BUILD_ID
#define H2_PORT_BUILD_ID "local"
#endif

#define H2_ENTRY_POINT   0x002DA9DE   /* default.xbe 1.5 (cert 0x803), as main.c */
#define H2_XBE_SIZE_15   4919296u     /* installer/patches/tu15-manifest.json target_size */

extern RECOMP_TLS uint32_t g_esp;
extern ptrdiff_t g_xbox_mem_offset;
extern MCPXAPUState *g_apu_state;
extern int g_halo2_single_vblank;
extern int g_halo2_unlock_levels;   /* h2_port_hooks.c; the hook is in recomp_0039.c */
extern void xbe_entry_point(void);
extern int recomp_dispatch_init(void);
extern void xbox_path_set_ephemeral_cache_maps(int enable);
extern void xbox_path_set_in_memory_partitions(int enable);
extern void nv2a_pb_set_inline_packed_layout(int enable);

static int s_checks_failed;

static void check(int ok, const char *what, const char *detail)
{
    printf("[CHECK] %-4s %s%s%s\n", ok ? "ok" : "FAIL", what, detail ? ": " : "", detail ? detail : "");
    if (!ok) s_checks_failed++;
}

/* ── Log file ──────────────────────────────────────────────── */

static void open_log(const char *docs)
{
    char log[1024], prev[1024];
    snprintf(log, sizeof log, "%s/halo2-log.txt", docs);
    snprintf(prev, sizeof prev, "%s/halo2-log-prev.txt", docs);
    rename(log, prev);
    if (freopen(log, "w", stdout))
        dup2(fileno(stdout), fileno(stderr));
    setvbuf(stdout, NULL, _IONBF, 0);
    setvbuf(stderr, NULL, _IONBF, 0);
}

static void log_header(const char *docs)
{
    struct utsname u;
    time_t now = time(NULL);
    char when[64];
    strftime(when, sizeof when, "%Y-%m-%d %H:%M:%S", localtime(&now));
    printf("=== Halo 2, iPad port (Metal renderer, run15) ===\n");
    printf("[BUILD] %s, started %s\n", H2_PORT_BUILD_ID, when);
    if (uname(&u) == 0)
        printf("[BUILD] device %s, %s %s\n", u.machine, u.sysname, u.release);
    {
        int all = 0, perf = 0, eff = 0;
        size_t n = sizeof all;
        sysctlbyname("hw.logicalcpu", &all, &n, NULL, 0);
        n = sizeof perf;
        sysctlbyname("hw.perflevel0.logicalcpu", &perf, &n, NULL, 0);
        n = sizeof eff;
        sysctlbyname("hw.perflevel1.logicalcpu", &eff, &n, NULL, 0);
        printf("[BUILD] cores %d (performance %d, efficiency %d)\n", all, perf, eff);
    }
    printf("[BUILD] documents %s\n", docs);
}

/* ── Crash reports ─────────────────────────────────────────── */

/* Fatal non-memory signals. SIGSEGV/SIGBUS go to fault_handler below. */
static void crash_handler(int sig)
{
    void *frames[64];
    int n = backtrace(frames, 64);
    static const char head[] = "\n[CRASH] fatal signal, backtrace follows\n";
    write(STDERR_FILENO, head, sizeof head - 1);
    {
        char line[64];
        int len = snprintf(line, sizeof line, "[CRASH] signal %d\n", sig);
        write(STDERR_FILENO, line, (size_t)len);
    }
    backtrace_symbols_fd(frames, n, STDERR_FILENO);
    signal(sig, SIG_DFL);
    raise(sig);
}

/* Guest MMIO traps. The APU, AC'97 bus master and OHCI apertures are
 * protected pages: the title's register accesses fault, and the toolkit
 * emulates the instruction (arm64 decoder, Apple ucontext supported). On
 * Windows main.c routes the VEH through xbox_VehMmioFault; without this
 * handler the first such access killed the app silently (run13). Any other
 * fault is a real crash: report it, then die by the signal. */
extern volatile uint32_t g_icall_trace[16];
extern volatile uint32_t g_icall_trace_idx;
extern volatile uint64_t g_icall_count;

static void fault_handler(int sig, siginfo_t *si, void *ucv)
{
    uintptr_t fault = (uintptr_t)si->si_addr;
    char line[256];
    int len, k;

    if (xbox_PosixMmioFault(ucv, fault))
        return;

    len = snprintf(line, sizeof line,
                   "\n[CRASH] signal %d at host %p", sig, (void *)fault);
    write(STDERR_FILENO, line, (size_t)len);
    if (g_xbox_mem_offset && fault >= (uintptr_t)g_xbox_mem_offset
            && fault - (uintptr_t)g_xbox_mem_offset < 0x100000000ull) {
        len = snprintf(line, sizeof line, " (Xbox VA 0x%08X)",
                       (uint32_t)(fault - (uintptr_t)g_xbox_mem_offset));
        write(STDERR_FILENO, line, (size_t)len);
    }
    len = snprintf(line, sizeof line, "\n[CRASH] guest esp=0x%08X, icalls %llu, recent:",
                   g_esp, (unsigned long long)g_icall_count);
    write(STDERR_FILENO, line, (size_t)len);
    for (k = 0; k < 16; k++) {
        len = snprintf(line, sizeof line, " %08X",
                       g_icall_trace[(g_icall_trace_idx + k) & 15]);
        write(STDERR_FILENO, line, (size_t)len);
    }
    write(STDERR_FILENO, "\n", 1);
    {
        void *frames[64];
        int n = backtrace(frames, 64);
        backtrace_symbols_fd(frames, n, STDERR_FILENO);
    }
    signal(sig, SIG_DFL);   /* returning re-faults and dies by the signal */
}

static void install_fault_handlers(void)
{
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = fault_handler;
    sa.sa_flags = SA_SIGINFO | SA_NODEFER;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGSEGV, &sa, NULL);
    sigaction(SIGBUS, &sa, NULL);
}

static void install_crash_handlers(void)
{
    signal(SIGABRT, crash_handler);
    signal(SIGILL, crash_handler);
    signal(SIGFPE, crash_handler);
    signal(SIGTRAP, crash_handler);
    install_fault_handlers();
}

/* ── Defaults (as main.c) ──────────────────────────────────── */

/* Documents/settings.txt: one KEY=VALUE per line, '#' starts a comment.
 * Read before the defaults below, so a line here wins over them. Lets the
 * player change options from the Files app without a new build, e.g.
 *   RECOMP_SHADE_RATE=4     faster, blurrier 3D (1 sharp, 2 default, 4 fast) */
static void load_settings_file(void)
{
    FILE *f = fopen("settings.txt", "r");
    char line[256];
    if (!f)
        return;
    while (fgets(line, sizeof line, f)) {
        char *eq, *k = line, *v, *end;
        while (*k == ' ' || *k == '\t') k++;
        if (*k == '#' || !(eq = strchr(k, '=')))
            continue;
        *eq = 0;
        v = eq + 1;
        for (end = eq; end > k && (end[-1] == ' ' || end[-1] == '\t'); end--) end[-1] = 0;
        while (*v == ' ' || *v == '\t') v++;
        for (end = v + strlen(v); end > v && (end[-1] == '\n' || end[-1] == '\r'
                                              || end[-1] == ' ' || end[-1] == '\t'); end--)
            end[-1] = 0;
        if (*k) {
            setenv(k, v, 1);
            fprintf(stderr, "[SETTINGS] %s=%s (from settings.txt)\n", k, v);
        }
    }
    fclose(f);
}

/* H2_FPS (launcher): 30 is the retail cadence (two vblanks a frame); 60
 * presents every vblank (needs the Metal renderer to keep up). */
static void apply_frame_rate(void)
{
    const char *f = getenv("H2_FPS");
    g_halo2_single_vblank = f && atoi(f) == 60;
    /* H2_UNLOCK_LEVELS (launcher, default on): Select Level offers every
     * campaign level. Nothing is written to the profile for it. */
    f = getenv("H2_UNLOCK_LEVELS");
    g_halo2_unlock_levels = !(f && f[0] == '0');
}

static void set_default_env(void)
{
    static const char *const kv[][2] = {
        {"RECOMP_SHADE_RATE", "2"},        /* 3D pixels share colour in pairs: ~2x faster drawing */
        {"RECOMP_FB_WINDOW", "1"},         /* the SDL window: on iPad the whole screen */
        {"RECOMP_FULLSCREEN", "1"},
        {"RECOMP_GPU", "metal"},           /* Metal renderer (metal_backend.m); "cpu" = software */
        {"RECOMP_VBLANK", "paced"},
        {"RECOMP_PB_EXEC", "1"},
        {"RECOMP_PB_WALK", "dma"},
        {"RECOMP_PFB_FLUSH_WAIT", "1"},
        {"RECOMP_NV2A_IDLE_WAIT", "1"},
        {"RECOMP_PROGRAM_NEAR_ZERO", "1"},
        {"RECOMP_AC97_READY", "1"},
        {"RECOMP_TITLE_KEVENTS", "1"},
        {"RECOMP_DISPATCH_GATE", "1"},
        {"RECOMP_USB", "1"},
        {"RECOMP_USB_PADS", "4"},
        {"RECOMP_AUDIO_BUF_COUNT", "8"},
        {"RECOMP_HEAP_RECLAIM", "1"},
        {"RECOMP_CONTIG_AVOID_IMAGE", "1"},
        {"RECOMP_INPUT_DIAG", "0"},        /* run8 showed the pad works; set 1 in settings.txt to debug */
        {"RECOMP_LOG_VERBOSE", "0"},
        {"H2_UNLOCK_LEVELS", "1"},         /* every campaign level in Select Level */       /* no per-draw / per-pass / kernel-summary spam (as h2_release.c) */
        /* RECOMP_WATCHDOG_SECS off: it exits after N seconds unconditionally, and
         * since run14 the game runs (menus load) -- 20 s closed it every time. */
    };
    size_t i;
    load_settings_file();
    for (i = 0; i < sizeof kv / sizeof kv[0]; i++)
        setenv(kv[i][0], kv[i][1], 0);
    {
        /* Drawing threads: every core but one. The pool's own default (all
         * cores minus four) leaves an iPad with two; with row bands handed out
         * on demand the efficiency cores now add work instead of waiting. */
        int cores = 0;
        size_t n = sizeof cores;
        char buf[16];
        if (sysctlbyname("hw.logicalcpu", &cores, &n, NULL, 0) == 0 && cores > 2) {
            snprintf(buf, sizeof buf, "%d", cores - 1);
            setenv("RECOMP_RASTER_THREADS", buf, 0);
        }
    }
    apply_frame_rate();
}

/* ── Boot ──────────────────────────────────────────────────── */

static void *s_xbe;
static size_t s_xbe_size;

static int load_xbe(const char *path)
{
    FILE *f = fopen(path, "rb");
    long n;
    if (!f) return 0;
    fseek(f, 0, SEEK_END);
    n = ftell(f);
    fseek(f, 0, SEEK_SET);
    s_xbe = malloc((size_t)n);
    if (!s_xbe || fread(s_xbe, 1, (size_t)n, f) != (size_t)n) {
        fclose(f);
        free(s_xbe);
        s_xbe = NULL;
        return 0;
    }
    fclose(f);
    s_xbe_size = (size_t)n;
    return 1;
}

/* ── GPU fence handlers (as main.c) ────────────────────────── */

/* Halo 2's XDK Direct3D device and its completion fields (TU 1.5). Without
 * these the title waits forever in its present/fence loop: the GPU's
 * semaphore release and the "fence done" software method are how D3D learns
 * the pushbuffer was consumed. No GPU back end here, so work is complete the
 * moment the executor reaches the method: publish at once. */
#define HALO2_D3D_DEVICE_PTR    0x00411568u
#define HALO2_D3D_FENCE_GET_PTR 0x30u
#define HALO2_D3D_FENCE_EVENT   0x1DCCu
#define HALO2_D3D_FENCE_NOTIFY  5u

extern void nv2a_pb_set_semaphore_handler(int (*handle)(uint32_t value));
extern void nv2a_pb_set_software_method_handler(int (*handle)(uint32_t value));

static unsigned s_sem_count, s_fence_count;

static int halo2_gpu_semaphore(uint32_t value)
{
    uint32_t device = *(const volatile uint32_t *)
        ((uintptr_t)g_xbox_mem_offset + HALO2_D3D_DEVICE_PTR);
    if (!device)
        return 0;
    uint32_t address = *(const volatile uint32_t *)
        ((uintptr_t)g_xbox_mem_offset + device + HALO2_D3D_FENCE_GET_PTR);
    if (address < 0x80000000u || address > 0x83FFFFFCu || (address & 3u))
        return 0;
    __atomic_store_n((volatile uint32_t *)((uintptr_t)g_xbox_mem_offset + address),
                     value, __ATOMIC_SEQ_CST);
    if (++s_sem_count <= 3)
        printf("[GPU] fence semaphore %u -> 0x%08X\n", value, address);
    return 1;
}

static int halo2_gpu_software_method(uint32_t value)
{
    if (value != HALO2_D3D_FENCE_NOTIFY)
        return 0;
    uint32_t device = *(const volatile uint32_t *)
        ((uintptr_t)g_xbox_mem_offset + HALO2_D3D_DEVICE_PTR);
    if (++s_fence_count <= 3)
        printf("[GPU] fence notify #%u (device 0x%08X)\n", s_fence_count, device);
    return device && xbox_KeSignalGuestEvent(device + HALO2_D3D_FENCE_EVENT);
}

/* Runs on the guest-main pthread (xbox_HostWindowMain). */
static int guest_main(void)
{
    char detail[128];

    if (!xbox_MemoryLayoutInit(s_xbe, s_xbe_size)) {
        check(0, "Xbox memory layout", "xbox_MemoryLayoutInit failed (address space reservation?)");
        return 1;
    }
    g_xbox_mem_offset = xbox_GetMemoryOffset();
    snprintf(detail, sizeof detail, "offset 0x%llX", (unsigned long long)g_xbox_mem_offset);
    check(1, "Xbox memory layout", detail);

    nv2a_pb_set_semaphore_handler(halo2_gpu_semaphore);
    nv2a_pb_set_software_method_handler(halo2_gpu_software_method);
    check(1, "GPU fence handlers (semaphore + notify)", NULL);
    nv2a_pb_set_inline_packed_layout(1);
    {
        /* RECOMP_GPU=metal: draw with the GPU (metal_backend.m). Without it,
         * or if Metal fails to start, the CPU rasteriser draws. */
        extern int h2_metal_install(void);
        const char *gpu = getenv("RECOMP_GPU");
        if (gpu && strcmp(gpu, "metal") == 0)
        {
            int ok = h2_metal_install();
            check(ok, "Metal GPU renderer", ok ? NULL : "failed: drawing on the CPU instead");
        }
        else
            check(1, "CPU renderer (RECOMP_GPU=cpu)", NULL);
    }

    g_apu_state = mcpx_apu_init_standalone((uint8_t *)xbox_GetMemoryBase());
    check(g_apu_state != NULL, "emulated audio chip (APU)", NULL);

    xbox_kernel_init();
    xbox_path_set_ephemeral_cache_maps(1);
    xbox_path_set_in_memory_partitions(1);
    xbox_path_init("game_files", "data");
    xbox_kernel_bridge_init();
    xbox_OhciInit();
    xbox_NvnetInit();
    check(1, "kernel, file paths, USB, network", NULL);

    g_esp = XBOX_STACK_TOP;
    check(recomp_dispatch_init() != 0, "flat dispatch table", NULL);
    xbox_WatchdogStart();

    printf("[CHECK] %d check(s) failed before the game started\n", s_checks_failed);
    printf("\n=== Starting game at 0x%08X ===\n", H2_ENTRY_POINT);
    xbe_entry_point();
    printf("\n=== Game returned ===\n");
    xbox_kernel_shutdown();
    xbox_MemoryLayoutShutdown();
    return 0;
}

int main(int argc, char **argv)
{
    const char *home = getenv("HOME");
    char docs[1024], detail[256];
    struct stat st;
    (void)argc; (void)argv;

#if TARGET_OS_IPHONE
    snprintf(docs, sizeof docs, "%s/Documents", home ? home : ".");
#else
    snprintf(docs, sizeof docs, "%s", (getenv("H2_DOCS") ? getenv("H2_DOCS") : "."));
#endif
    mkdir(docs, 0755);
    if (chdir(docs) != 0) {
        fprintf(stderr, "cannot enter %s: %s\n", docs, strerror(errno));
        return 1;
    }
    open_log(docs);
    log_header(docs);
    install_crash_handlers();
    set_default_env();
    /* The start screen: resolution, frame rate, renderer. Its choices go
     * over settings.txt and the defaults. */
    if (h2_launcher_run(H2_PORT_BUILD_ID))
        apply_frame_rate();
    /* Both ways round: landscape puts the 4:3 picture in the middle,
     * portrait puts it across the top with the controls under it. */
    SDL_SetHint(SDL_HINT_ORIENTATIONS, "LandscapeLeft LandscapeRight Portrait PortraitUpsideDown");
    /* Home indicator hidden, no edge deferral: SDL's default for a
     * fullscreen window holds back the swipe up from the bottom edge, so
     * leaving the app took several tries (run9). */
    SDL_SetHint(SDL_HINT_IOS_HIDE_HOME_INDICATOR, "1");
    {
        /* With Metal drawing, the software rasteriser's thread pool only
         * idles: no pool at all (1 = off). */
        const char *gpu = getenv("RECOMP_GPU");
        if (gpu && strcmp(gpu, "metal") == 0)
            setenv("RECOMP_RASTER_THREADS", "1", 1);
    }
    printf("[LAUNCH] campaign levels: %s\n",
           g_halo2_unlock_levels ? "all unlocked" : "as far as the profile has reached");
    printf("[LAUNCH] renderer %s, resolution %sx, %s fps, GPU vertex programs %s\n",
           getenv("RECOMP_GPU") ? getenv("RECOMP_GPU") : "cpu",
           getenv("RECOMP_RES_SCALE") ? getenv("RECOMP_RES_SCALE") : "1",
           g_halo2_single_vblank ? "60" : "30",
           getenv("RECOMP_GPU_VSH") && getenv("RECOMP_GPU_VSH")[0] == '0' ? "off" : "on");

    check(stat("game_files", &st) == 0 && S_ISDIR(st.st_mode), "game_files folder in Documents",
          "copy halo2-native-tu15/game from your PC as Documents/game_files");
    mkdir("data", 0755);
    check(stat("data", &st) == 0, "data folder (saves, settings)", NULL);

    if (!load_xbe("game_files/default.xbe")) {
        check(0, "game_files/default.xbe", strerror(errno));
        printf("[CHECK] cannot start without the game files. See the README in the release.\n");
        SDL_ShowSimpleMessageBox(SDL_MESSAGEBOX_ERROR, "Halo 2",
            "No game files found.\n\nCopy the game_files folder into this app's Documents "
            "folder (Files app or Apple Devices on Windows), then start again.\n\n"
            "Details: Documents/halo2-log.txt", NULL);
        return 1;
    }
    snprintf(detail, sizeof detail, "%zu bytes%s", s_xbe_size,
             s_xbe_size == H2_XBE_SIZE_15 ? " (title update 1.5)" : " -- NOT the 1.5 build, expect a crash");
    check(s_xbe_size == H2_XBE_SIZE_15, "game_files/default.xbe", detail);

    touch_controls_install(H2_PORT_BUILD_ID);
    return xbox_HostWindowMain(guest_main);
}
