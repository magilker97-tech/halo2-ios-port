/*
 * On-screen controller for the iPad port.
 *
 * Drawn by the SDL framebuffer window as an overlay
 * (xbox_FramebufferWindowSetOverlay) and fed to the game as player 1's pad
 * (xbox_InputSetVirtualPad), merged with any real controller.
 *
 *   Landscape: the 4:3 picture in the middle, the controls over it and the
 *   side bars. Portrait: the picture across the top, the controls under it.
 *   left        movement stick (touch anywhere near it), LS click, D-pad
 *   right       swipe anywhere free to look (right stick), A B X Y,
 *               LB RB (the Xbox black/white buttons), LT RT, RS click
 *   top         BACK, START
 * The gear menu and the performance HUD are UIKit (game_menu.m); its
 * settings live here (touch_controls.h) and in Documents/controls.txt.
 * Edit controls: drag any button or the stick, then DONE.
 *
 * The controls hide by themselves while a real game controller is attached.
 */
#include <SDL.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <xbox/xboxrecomp.h>
#include "input/xinput_xbox.h"
#include "video/video_player.h"
#include "touch_controls.h"

#define PREFS_FILE "controls.txt"     /* in Documents (the working directory) */

void game_menu_attach(SDL_Window *win);   /* game_menu.m */
void game_menu_tick(void);

/* ── 5x7 pixel font (bit 4 is the left column) ─────────────── */

static const unsigned char *glyph(char c)
{
    static const unsigned char digits[10][7] = {
        {0x0E,0x11,0x13,0x15,0x19,0x11,0x0E}, {0x04,0x0C,0x04,0x04,0x04,0x04,0x0E},
        {0x0E,0x11,0x01,0x02,0x04,0x08,0x1F}, {0x1F,0x02,0x04,0x02,0x01,0x11,0x0E},
        {0x02,0x06,0x0A,0x12,0x1F,0x02,0x02}, {0x1F,0x10,0x1E,0x01,0x01,0x11,0x0E},
        {0x06,0x08,0x10,0x1E,0x11,0x11,0x0E}, {0x1F,0x01,0x02,0x04,0x08,0x08,0x08},
        {0x0E,0x11,0x11,0x0E,0x11,0x11,0x0E}, {0x0E,0x11,0x11,0x0F,0x01,0x02,0x0C},
    };
    static const unsigned char letters[26][7] = {
        {0x0E,0x11,0x11,0x1F,0x11,0x11,0x11}, {0x1E,0x11,0x11,0x1E,0x11,0x11,0x1E},
        {0x0E,0x11,0x10,0x10,0x10,0x11,0x0E}, {0x1C,0x12,0x11,0x11,0x11,0x12,0x1C},
        {0x1F,0x10,0x10,0x1E,0x10,0x10,0x1F}, {0x1F,0x10,0x10,0x1E,0x10,0x10,0x10},
        {0x0E,0x11,0x10,0x17,0x11,0x11,0x0F}, {0x11,0x11,0x11,0x1F,0x11,0x11,0x11},
        {0x0E,0x04,0x04,0x04,0x04,0x04,0x0E}, {0x07,0x02,0x02,0x02,0x02,0x12,0x0C},
        {0x11,0x12,0x14,0x18,0x14,0x12,0x11}, {0x10,0x10,0x10,0x10,0x10,0x10,0x1F},
        {0x11,0x1B,0x15,0x15,0x11,0x11,0x11}, {0x11,0x11,0x19,0x15,0x13,0x11,0x11},
        {0x0E,0x11,0x11,0x11,0x11,0x11,0x0E}, {0x1E,0x11,0x11,0x1E,0x10,0x10,0x10},
        {0x0E,0x11,0x11,0x11,0x15,0x12,0x0D}, {0x1E,0x11,0x11,0x1E,0x14,0x12,0x11},
        {0x0F,0x10,0x10,0x0E,0x01,0x01,0x1E}, {0x1F,0x04,0x04,0x04,0x04,0x04,0x04},
        {0x11,0x11,0x11,0x11,0x11,0x11,0x0E}, {0x11,0x11,0x11,0x11,0x11,0x0A,0x04},
        {0x11,0x11,0x11,0x15,0x15,0x15,0x0A}, {0x11,0x11,0x0A,0x04,0x0A,0x11,0x11},
        {0x11,0x11,0x11,0x0A,0x04,0x04,0x04}, {0x1F,0x01,0x02,0x04,0x08,0x10,0x1F},
    };
    static const unsigned char dot[7]   = {0,0,0,0,0,0x0C,0x0C};
    static const unsigned char colon[7] = {0,0x0C,0x0C,0,0x0C,0x0C,0};
    static const unsigned char slash[7] = {0x01,0x01,0x02,0x04,0x08,0x10,0x10};
    static const unsigned char dash[7]  = {0,0,0,0x1F,0,0,0};
    static const unsigned char pct[7]   = {0x18,0x19,0x02,0x04,0x08,0x13,0x03};
    static const unsigned char blank[7] = {0};

    if (c >= '0' && c <= '9') return digits[c - '0'];
    if (c >= 'a' && c <= 'z') c = (char)(c - 'a' + 'A');
    if (c >= 'A' && c <= 'Z') return letters[c - 'A'];
    switch (c) {
    case '.': return dot;
    case ':': return colon;
    case '/': return slash;
    case '-': return dash;
    case '%': return pct;
    default:  return blank;
    }
}

static int text_width(const char *s, int px)
{
    return (int)strlen(s) * 6 * px - px;
}

static void draw_text(SDL_Renderer *r, const char *s, int x, int y, int px,
                      SDL_Color c)
{
    SDL_SetRenderDrawColor(r, c.r, c.g, c.b, c.a);
    for (; *s; s++, x += 6 * px) {
        const unsigned char *g = glyph(*s);
        for (int row = 0; row < 7; row++)
            for (int col = 0; col < 5; col++)
                if (g[row] & (0x10 >> col)) {
                    SDL_Rect q = { x + col * px, y + row * px, px, px };
                    SDL_RenderFillRect(r, &q);
                }
    }
}

static void draw_text_centered(SDL_Renderer *r, const char *s, float cx, float cy,
                               int px, SDL_Color c)
{
    draw_text(r, s, (int)(cx - text_width(s, px) / 2.0f), (int)(cy - 3.5f * px), px, c);
}

/* ── Shapes (SDL_RenderGeometry) ───────────────────────────── */

#define SEGS 40

static void disc(SDL_Renderer *r, float cx, float cy, float rad, SDL_Color c)
{
    SDL_Vertex v[SEGS + 2];
    int idx[SEGS * 3];
    v[0].position.x = cx; v[0].position.y = cy; v[0].color = c;
    for (int i = 0; i <= SEGS; i++) {
        float a = (float)i * 6.2831853f / SEGS;
        v[i + 1].position.x = cx + cosf(a) * rad;
        v[i + 1].position.y = cy + sinf(a) * rad;
        v[i + 1].color = c;
    }
    for (int i = 0; i < SEGS; i++) {
        idx[i * 3] = 0; idx[i * 3 + 1] = i + 1; idx[i * 3 + 2] = i + 2;
    }
    SDL_RenderGeometry(r, NULL, v, SEGS + 2, idx, SEGS * 3);
}

static void ring(SDL_Renderer *r, float cx, float cy, float rad, float thick,
                 SDL_Color c)
{
    SDL_Vertex v[(SEGS + 1) * 2];
    int idx[SEGS * 6];
    float ri = rad - thick;
    for (int i = 0; i <= SEGS; i++) {
        float a = (float)i * 6.2831853f / SEGS, ca = cosf(a), sa = sinf(a);
        v[i * 2].position.x = cx + ca * rad; v[i * 2].position.y = cy + sa * rad;
        v[i * 2 + 1].position.x = cx + ca * ri; v[i * 2 + 1].position.y = cy + sa * ri;
        v[i * 2].color = v[i * 2 + 1].color = c;
    }
    for (int i = 0; i < SEGS; i++) {
        int o = i * 2;
        idx[i * 6 + 0] = o;     idx[i * 6 + 1] = o + 1; idx[i * 6 + 2] = o + 2;
        idx[i * 6 + 3] = o + 1; idx[i * 6 + 4] = o + 3; idx[i * 6 + 5] = o + 2;
    }
    SDL_RenderGeometry(r, NULL, v, (SEGS + 1) * 2, idx, SEGS * 6);
}

static void triangle(SDL_Renderer *r, float x0, float y0, float x1, float y1,
                     float x2, float y2, SDL_Color c)
{
    SDL_Vertex v[3] = {
        { { x0, y0 }, c, { 0, 0 } }, { { x1, y1 }, c, { 0, 0 } }, { { x2, y2 }, c, { 0, 0 } },
    };
    SDL_RenderGeometry(r, NULL, v, 3, NULL, 0);
}

/* ── Settings ──────────────────────────────────────────────── */

enum {
    B_A, B_B, B_X, B_Y, B_LB, B_RB, B_LT, B_RT, B_BACK, B_START, B_LS, B_RS,
    B_UP, B_DOWN, B_LEFT, B_RIGHT, B_COUNT
};
#define N_MOVABLE (B_COUNT + 1)          /* the buttons and the stick */
#define I_STICK   B_COUNT

static TouchPrefs s_prefs = { 1, 1, 0, 1, 0, 1, 1 };
/* Dragged positions: offsets from the default, in layout units, per
 * orientation (0 landscape, 1 portrait). */
static float s_off_x[2][N_MOVABLE], s_off_y[2][N_MOVABLE];

static const char *const k_btn_key[N_MOVABLE] = {
    "A", "B", "X", "Y", "LB", "RB", "LT", "RT", "BACK", "START", "LS", "RS",
    "UP", "DOWN", "LEFT", "RIGHT", "STICK",
};

TouchPrefs *touch_prefs(void) { return &s_prefs; }

void touch_prefs_save(void)
{
    FILE *f = fopen(PREFS_FILE, "w");
    int o, i;
    if (!f)
        return;
    fprintf(f, "# Written by the gear menu.\n");
    fprintf(f, "look=%d\nsize=%d\nstyle=%d\naim_fire=%d\ninvert=%d\ncontrols=%d\nhud=%d\n",
            s_prefs.look, s_prefs.size, s_prefs.style, s_prefs.aim_fire, s_prefs.invert,
            s_prefs.controls, s_prefs.hud);
    for (o = 0; o < 2; o++)
        for (i = 0; i < N_MOVABLE; i++)
            if (s_off_x[o][i] != 0.0f || s_off_y[o][i] != 0.0f)
                fprintf(f, "%s.%s=%.4f,%.4f\n", o ? "port" : "land", k_btn_key[i],
                        s_off_x[o][i], s_off_y[o][i]);
    fclose(f);
}

static void prefs_load(void)
{
    FILE *f = fopen(PREFS_FILE, "r");
    char line[128];
    if (!f)
        return;
    while (fgets(line, sizeof line, f)) {
        char *eq = strchr(line, '=');
        int v, o, i;
        if (!eq || line[0] == '#')
            continue;
        *eq = 0;
        v = atoi(eq + 1);
        if (!strcmp(line, "look")) s_prefs.look = v < 0 ? 0 : v > 3 ? 3 : v;
        else if (!strcmp(line, "size")) s_prefs.size = v < 0 ? 0 : v > 3 ? 3 : v;
        else if (!strcmp(line, "style")) s_prefs.style = v < 0 ? 0 : v > 2 ? 2 : v;
        else if (!strcmp(line, "aim_fire")) s_prefs.aim_fire = v != 0;
        else if (!strcmp(line, "invert")) s_prefs.invert = v != 0;
        else if (!strcmp(line, "controls")) s_prefs.controls = v != 0;
        else if (!strcmp(line, "hud")) s_prefs.hud = v != 0;
        else {
            o = !strncmp(line, "port.", 5) ? 1 : !strncmp(line, "land.", 5) ? 0 : -1;
            if (o < 0)
                continue;
            for (i = 0; i < N_MOVABLE; i++)
                if (!strcmp(line + 5, k_btn_key[i])) {
                    float x = 0, y = 0;
                    if (sscanf(eq + 1, "%f,%f", &x, &y) == 2) {
                        s_off_x[o][i] = x;
                        s_off_y[o][i] = y;
                    }
                }
        }
    }
    fclose(f);
}

/* ── Layout ────────────────────────────────────────────────── */

typedef struct { float x, y, r; const char *label; SDL_Color accent; } Button;

static Button s_btn[B_COUNT];
static float  s_stick_x, s_stick_y, s_stick_r;
static float  s_unit;                    /* layout unit (px) the offsets use */
static int    s_portrait;
static SDL_Rect s_game;                  /* where the picture is */
static SDL_Rect s_done;                  /* edit mode: the DONE pill */

static float size_factor(void)
{
    static const float k[4] = { 0.8f, 1.0f, 1.2f, 1.4f };
    return k[s_prefs.size];
}

static void layout(int w, int h)
{
    const SDL_Color white = { 235, 235, 235, 255 };
    const SDL_Color green = { 90, 200, 90, 255 }, red = { 230, 70, 60, 255 };
    const SDL_Color blue = { 70, 130, 240, 255 }, yellow = { 240, 200, 50, 255 };
    float sf = size_factor(), u;
    int o, i;

    xbox_FramebufferWindowGameRect(w, h, &s_game);
    s_portrait = h > w;
#define SET(i, X, Y, R, L, C) s_btn[i] = (Button){ (X), (Y), (R) * sf, (L), (C) }
    if (!s_portrait) {
        /* Landscape, in units of the height. */
        u = (float)h;
        SET(B_A,     w - 0.20f * u, 0.89f * u, 0.052f * u, "A", green);
        SET(B_B,     w - 0.09f * u, 0.78f * u, 0.052f * u, "B", red);
        SET(B_X,     w - 0.31f * u, 0.78f * u, 0.052f * u, "X", blue);
        SET(B_Y,     w - 0.20f * u, 0.67f * u, 0.052f * u, "Y", yellow);
        SET(B_RB,    w - 0.09f * u, 0.22f * u, 0.050f * u, "RB", white);
        SET(B_LB,    w - 0.23f * u, 0.22f * u, 0.050f * u, "LB", white);
        SET(B_RT,    w - 0.11f * u, 0.45f * u, 0.070f * u, "RT", white);
        SET(B_LT,    w - 0.30f * u, 0.47f * u, 0.058f * u, "LT", white);
        SET(B_RS,    w - 0.43f * u, 0.86f * u, 0.045f * u, "RS", white);
        SET(B_LS,    0.07f * u,     0.47f * u, 0.045f * u, "LS", white);
        SET(B_BACK,  w * 0.5f - 0.11f * u, 0.07f * u, 0.045f * u, "BACK", white);
        SET(B_START, w * 0.5f + 0.11f * u, 0.07f * u, 0.045f * u, "START", white);
        {
            float dx = 0.50f * u, dy = 0.84f * u, off = 0.085f * u, r = 0.040f * u;
            SET(B_UP,    dx,       dy - off, r, "", white);
            SET(B_DOWN,  dx,       dy + off, r, "", white);
            SET(B_LEFT,  dx - off, dy,       r, "", white);
            SET(B_RIGHT, dx + off, dy,       r, "", white);
        }
        s_stick_x = 0.20f * u;
        s_stick_y = 0.77f * u;
    } else {
        /* Portrait: under the picture, in units of the width; y from the
         * bottom edge (b). */
        float b = (float)h;
        u = (float)w;
        SET(B_A,     w - 0.20f * u, b - 0.12f * u, 0.060f * u, "A", green);
        SET(B_B,     w - 0.08f * u, b - 0.24f * u, 0.060f * u, "B", red);
        SET(B_X,     w - 0.32f * u, b - 0.24f * u, 0.060f * u, "X", blue);
        SET(B_Y,     w - 0.20f * u, b - 0.36f * u, 0.060f * u, "Y", yellow);
        SET(B_RT,    w - 0.10f * u, b - 0.52f * u, 0.070f * u, "RT", white);
        SET(B_LT,    w - 0.29f * u, b - 0.52f * u, 0.060f * u, "LT", white);
        SET(B_RB,    w - 0.09f * u, b - 0.68f * u, 0.052f * u, "RB", white);
        SET(B_LB,    w - 0.25f * u, b - 0.68f * u, 0.052f * u, "LB", white);
        SET(B_RS,    w - 0.46f * u, b - 0.40f * u, 0.050f * u, "RS", white);
        SET(B_LS,    0.08f * u,     b - 0.52f * u, 0.050f * u, "LS", white);
        SET(B_BACK,  0.10f * u,     b - 0.68f * u, 0.050f * u, "BACK", white);
        SET(B_START, 0.24f * u,     b - 0.68f * u, 0.050f * u, "START", white);
        {
            float dx = 0.48f * u, dy = b - 0.16f * u, off = 0.085f * u, r = 0.045f * u;
            SET(B_UP,    dx,       dy - off, r, "", white);
            SET(B_DOWN,  dx,       dy + off, r, "", white);
            SET(B_LEFT,  dx - off, dy,       r, "", white);
            SET(B_RIGHT, dx + off, dy,       r, "", white);
        }
        s_stick_x = 0.22f * u;
        s_stick_y = b - 0.25f * u;
    }
#undef SET
    s_stick_r = 0.13f * u * sf;
    s_unit = u;
    o = s_portrait;
    for (i = 0; i < B_COUNT; i++) {
        s_btn[i].x += s_off_x[o][i] * u;
        s_btn[i].y += s_off_y[o][i] * u;
    }
    s_stick_x += s_off_x[o][I_STICK] * u;
    s_stick_y += s_off_y[o][I_STICK] * u;
}

/* ── Touch state ───────────────────────────────────────────── */

enum { F_NONE, F_BUTTON, F_STICK, F_LOOK, F_IGNORE, F_DRAG };
#define MAX_FINGERS 10

typedef struct {
    SDL_FingerID id;
    int kind, button;
    float x, y;
} Finger;

static Finger s_fingers[MAX_FINGERS];
static int    s_edit;
static float  s_look_dx, s_look_dy;      /* swipe since the last frame, pixels */
static float  s_stick_vx, s_stick_vy;    /* -1..1 */
static int    s_last_w, s_last_h, s_relayout = 1;

static void relayout_if(int w, int h)
{
    if (w != s_last_w || h != s_last_h || s_relayout) {
        layout(w, h);
        s_last_w = w;
        s_last_h = h;
        s_relayout = 0;
    }
}

void touch_edit_begin(void)
{
    s_edit = 1;
    memset(s_fingers, 0, sizeof s_fingers);
    s_stick_vx = s_stick_vy = 0;
}

int touch_editing(void) { return s_edit; }

void touch_reset_layout(void)
{
    memset(s_off_x, 0, sizeof s_off_x);
    memset(s_off_y, 0, sizeof s_off_y);
    s_relayout = 1;
    touch_prefs_save();
}

static Finger *finger_find(SDL_FingerID id)
{
    for (int i = 0; i < MAX_FINGERS; i++)
        if (s_fingers[i].kind != F_NONE && s_fingers[i].id == id)
            return &s_fingers[i];
    return NULL;
}

static Finger *finger_new(SDL_FingerID id)
{
    for (int i = 0; i < MAX_FINGERS; i++)
        if (s_fingers[i].kind == F_NONE) {
            memset(&s_fingers[i], 0, sizeof s_fingers[i]);
            s_fingers[i].id = id;
            return &s_fingers[i];
        }
    return NULL;
}

static int hit_button(float x, float y)
{
    int best = -1;
    float best_d = 1e30f;
    for (int i = 0; i < B_COUNT; i++) {
        float dx = x - s_btn[i].x, dy = y - s_btn[i].y;
        float d = dx * dx + dy * dy, reach = s_btn[i].r * 1.25f;
        if (d <= reach * reach && d < best_d) {
            best = i;
            best_d = d;
        }
    }
    return best;
}

static int pad_attached(void)
{
    for (int i = 0; i < SDL_NumJoysticks(); i++)
        if (SDL_IsGameController(i))
            return 1;
    return 0;
}

static int controls_active(void)
{
    return (s_prefs.controls && !pad_attached()) || s_edit;
}

static void update_stick(Finger *f)
{
    float vx = (f->x - s_stick_x) / s_stick_r, vy = (f->y - s_stick_y) / s_stick_r;
    float len = sqrtf(vx * vx + vy * vy);
    if (len > 1.0f) { vx /= len; vy /= len; }
    s_stick_vx = vx;
    s_stick_vy = vy;
}

/* A tap shorter than one game frame would be down and up between two reads
 * of the pad, and the game would never see it. So a press stays held until
 * the game has drawn two frames since it began (capped at 1.5 s in case the
 * game is not drawing at all). */
static unsigned long long s_cur_flips;
static unsigned long long s_press_flip[B_COUNT];
static Uint64 s_press_ms[B_COUNT];
static int s_latched[B_COUNT];

static void button_pressed(int b)
{
    s_press_flip[b] = s_cur_flips;
    s_press_ms[b] = SDL_GetTicks64();
    s_latched[b] = 1;
    printf("[TOUCH] %s pressed (game frame %llu)\n", k_btn_key[b], s_cur_flips);
    fflush(stdout);
}

static int button_held(int b)
{
    if (s_edit)
        return 0;
    for (int i = 0; i < MAX_FINGERS; i++)
        if (s_fingers[i].kind == F_BUTTON && s_fingers[i].button == b)
            return 1;
    if (s_latched[b]) {
        if (s_cur_flips < s_press_flip[b] + 2
                && SDL_GetTicks64() - s_press_ms[b] < 1500)
            return 1;
        s_latched[b] = 0;
    }
    return 0;
}

static SHORT axis(float v)
{
    if (v > 1.0f) v = 1.0f;
    if (v < -1.0f) v = -1.0f;
    return (SHORT)(v * 32767.0f);
}

/* Build player 1's pad from the fingers and the swipe since the last frame. */
static void publish_pad(void)
{
    static const float k_speed[4] = { 0.6f, 1.0f, 1.5f, 2.2f };
    XBOX_INPUT_STATE st;
    WORD w = 0;
    float look_full;

    if (!controls_active() || s_edit) {
        xbox_InputSetVirtualPad(NULL);
        s_look_dx = s_look_dy = 0;
        return;
    }
    memset(&st, 0, sizeof st);
    if (button_held(B_UP))    w |= XBOX_GAMEPAD_DPAD_UP;
    if (button_held(B_DOWN))  w |= XBOX_GAMEPAD_DPAD_DOWN;
    if (button_held(B_LEFT))  w |= XBOX_GAMEPAD_DPAD_LEFT;
    if (button_held(B_RIGHT)) w |= XBOX_GAMEPAD_DPAD_RIGHT;
    if (button_held(B_START)) w |= XBOX_GAMEPAD_START;
    if (button_held(B_BACK))  w |= XBOX_GAMEPAD_BACK;
    if (button_held(B_LS))    w |= XBOX_GAMEPAD_LEFT_THUMB;
    if (button_held(B_RS))    w |= XBOX_GAMEPAD_RIGHT_THUMB;
    st.Gamepad.wButtons = w;
    st.Gamepad.bAnalogButtons[XBOX_BUTTON_A] = button_held(B_A) ? 255 : 0;
    st.Gamepad.bAnalogButtons[XBOX_BUTTON_B] = button_held(B_B) ? 255 : 0;
    st.Gamepad.bAnalogButtons[XBOX_BUTTON_X] = button_held(B_X) ? 255 : 0;
    st.Gamepad.bAnalogButtons[XBOX_BUTTON_Y] = button_held(B_Y) ? 255 : 0;
    st.Gamepad.bAnalogButtons[XBOX_BUTTON_BLACK] = button_held(B_LB) ? 255 : 0;
    st.Gamepad.bAnalogButtons[XBOX_BUTTON_WHITE] = button_held(B_RB) ? 255 : 0;
    st.Gamepad.bAnalogButtons[XBOX_BUTTON_LTRIGGER] = button_held(B_LT) ? 255 : 0;
    st.Gamepad.bAnalogButtons[XBOX_BUTTON_RTRIGGER] = button_held(B_RT) ? 255 : 0;
    /* Xbox Y points up; screen y points down. */
    st.Gamepad.sThumbLX = axis(s_stick_vx);
    st.Gamepad.sThumbLY = axis(-s_stick_vy);
    /* Look: a swipe of 1.2% of the layout unit in one frame is full tilt,
     * scaled by the look speed. */
    look_full = 0.012f * (s_unit > 0 ? s_unit : 1000.0f) / k_speed[s_prefs.look];
    st.Gamepad.sThumbRX = axis(s_look_dx / look_full);
    st.Gamepad.sThumbRY = axis((s_prefs.invert ? s_look_dy : -s_look_dy) / look_full);
    s_look_dx = s_look_dy = 0;
    xbox_InputSetVirtualPad(&st);
}

/* A finger that is not on a button or the stick: does it look around? */
static int is_look_area(float x, float y, int w)
{
    if (s_portrait && y < s_game.y + s_game.h)
        return 1;                       /* the picture itself */
    return x > w * 0.45f;
}

static void edit_event(int type, Finger *f, float x, float y)
{
    if (type == SDL_FINGERDOWN) {
        int b;
        if (x >= s_done.x && x < s_done.x + s_done.w && y >= s_done.y && y < s_done.y + s_done.h) {
            s_edit = 0;
            f->kind = F_IGNORE;
            touch_prefs_save();
            return;
        }
        b = hit_button(x, y);
        if (b < 0) {
            float dx = x - s_stick_x, dy = y - s_stick_y;
            if (dx * dx + dy * dy <= s_stick_r * s_stick_r)
                b = I_STICK;
        }
        f->kind = b >= 0 ? F_DRAG : F_IGNORE;
        f->button = b;
        f->x = x; f->y = y;
        return;
    }
    if (type == SDL_FINGERMOTION && f->kind == F_DRAG && s_unit > 0) {
        float dx = x - f->x, dy = y - f->y;
        int o = s_portrait, i = f->button;
        s_off_x[o][i] += dx / s_unit;
        s_off_y[o][i] += dy / s_unit;
        if (i == I_STICK) { s_stick_x += dx; s_stick_y += dy; }
        else { s_btn[i].x += dx; s_btn[i].y += dy; }
        f->x = x; f->y = y;
        return;
    }
    if (type == SDL_FINGERUP)
        f->kind = F_NONE;
}

static int overlay_event(const SDL_Event *ev, int w, int h)
{
    float x, y;
    Finger *f;

    if (ev->type != SDL_FINGERDOWN && ev->type != SDL_FINGERMOTION
            && ev->type != SDL_FINGERUP)
        return 0;
    if (w <= 0 || h <= 0)
        return 0;
    relayout_if(w, h);
    x = ev->tfinger.x * (float)w;
    y = ev->tfinger.y * (float)h;

    if (s_edit) {
        f = ev->type == SDL_FINGERDOWN ? finger_new(ev->tfinger.fingerId) : finger_find(ev->tfinger.fingerId);
        if (f)
            edit_event(ev->type, f, x, y);
        return 1;
    }

    if (ev->type == SDL_FINGERDOWN) {
        int b;
        f = finger_new(ev->tfinger.fingerId);
        if (!f)
            return 0;
        f->x = x; f->y = y;
        if (!controls_active()) {
            f->kind = F_IGNORE;
            return 0;
        }
        b = hit_button(x, y);
        if (b >= 0) {
            f->kind = F_BUTTON;
            f->button = b;
            button_pressed(b);
        } else {
            float dx = x - s_stick_x, dy = y - s_stick_y;
            if (dx * dx + dy * dy <= (s_stick_r * 1.7f) * (s_stick_r * 1.7f)) {
                f->kind = F_STICK;
                update_stick(f);
            } else if (is_look_area(x, y, w)) {
                f->kind = F_LOOK;
            } else {
                f->kind = F_IGNORE;     /* empty left area: ignore */
            }
        }
        publish_pad();
        return 1;
    }

    f = finger_find(ev->tfinger.fingerId);
    if (!f)
        return 0;
    if (ev->type == SDL_FINGERMOTION) {
        /* Aim while firing: a finger on a right-hand button aims as it moves. */
        if (f->kind == F_LOOK
            || (f->kind == F_BUTTON && s_prefs.aim_fire && f->x > w * 0.45f)) {
            s_look_dx += x - f->x;
            s_look_dy += y - f->y;
        }
        f->x = x; f->y = y;
        if (f->kind == F_STICK)
            update_stick(f);
        return f->kind == F_STICK || f->kind == F_LOOK || f->kind == F_BUTTON;
    }
    /* SDL_FINGERUP */
    if (f->kind == F_STICK)
        s_stick_vx = s_stick_vy = 0;
    f->kind = F_NONE;
    publish_pad();
    return 1;
}

/* ── Frame pacing for the HUD ──────────────────────────────── */

#define HIST 120
static double s_fps, s_frame_ms;
static unsigned long long s_fps_flips, s_hist_flips;
static Uint64 s_fps_t0, s_hist_t;
static float s_hist[HIST];
static int s_hist_n, s_hist_head;

static void pacing_update(unsigned long long flips)
{
    Uint64 now = SDL_GetPerformanceCounter();
    double freq = (double)SDL_GetPerformanceFrequency();

    if (!s_fps_t0) {
        s_fps_t0 = s_hist_t = now;
        s_fps_flips = s_hist_flips = flips;
        return;
    }
    if (flips != s_hist_flips) {
        float ms = (float)((double)(now - s_hist_t) * 1000.0 / freq / (double)(flips - s_hist_flips));
        s_hist[s_hist_head] = ms;
        s_hist_head = (s_hist_head + 1) % HIST;
        if (s_hist_n < HIST) s_hist_n++;
        s_hist_t = now;
        s_hist_flips = flips;
    }
    if ((double)(now - s_fps_t0) / freq >= 0.5) {
        double secs = (double)(now - s_fps_t0) / freq;
        s_fps = (double)(flips - s_fps_flips) / secs;
        s_frame_ms = s_fps > 0.0 ? 1000.0 / s_fps : 0.0;
        s_fps_t0 = now;
        s_fps_flips = flips;
    }
}

double touch_fps(void) { return s_fps; }
double touch_frame_ms(void) { return s_frame_ms; }

int touch_frame_history(float *out, int max)
{
    int n = s_hist_n < max ? s_hist_n : max, i;
    for (i = 0; i < n; i++)
        out[i] = s_hist[(s_hist_head - n + i + HIST) % HIST];
    return n;
}

/* ── Drawing ───────────────────────────────────────────────── */

static void draw_button(SDL_Renderer *r, int i, int px)
{
    const Button *b = &s_btn[i];
    int held = button_held(i);
    Uint8 fa = s_prefs.style == 1 ? 190 : s_prefs.style == 2 ? 50 : 110;
    Uint8 ea = s_prefs.style == 2 ? 110 : 200;
    SDL_Color fill = { 20, 20, 24, (Uint8)(held ? 210 : fa) };
    SDL_Color edge = b->accent;
    float thick = b->r * (s_prefs.style == 1 ? 0.06f : 0.10f);

    if (held || s_prefs.style == 1) {
        fill.r = (Uint8)(b->accent.r / (held ? 2 : 4));
        fill.g = (Uint8)(b->accent.g / (held ? 2 : 4));
        fill.b = (Uint8)(b->accent.b / (held ? 2 : 4));
    }
    edge.a = ea;
    disc(r, b->x, b->y, b->r, fill);
    ring(r, b->x, b->y, b->r, thick < 2 ? 2 : thick, edge);
    if (b->label[0]) {
        int lp = px;
        if (strlen(b->label) <= 2 && b->r > 40)
            lp = px + 1;
        draw_text_centered(r, b->label, b->x, b->y, lp, edge);
    }
}

static void draw_dpad_arrows(SDL_Renderer *r)
{
    const SDL_Color c = { 235, 235, 235, (Uint8)(s_prefs.style == 2 ? 120 : 210) };
    for (int i = B_UP; i <= B_RIGHT; i++) {
        float x = s_btn[i].x, y = s_btn[i].y, a = s_btn[i].r * 0.45f;
        switch (i) {
        case B_UP:    triangle(r, x, y - a, x - a, y + a * 0.6f, x + a, y + a * 0.6f, c); break;
        case B_DOWN:  triangle(r, x, y + a, x - a, y - a * 0.6f, x + a, y - a * 0.6f, c); break;
        case B_LEFT:  triangle(r, x - a, y, x + a * 0.6f, y - a, x + a * 0.6f, y + a, c); break;
        case B_RIGHT: triangle(r, x + a, y, x - a * 0.6f, y - a, x - a * 0.6f, y + a, c); break;
        }
    }
}

static void draw_edit_banner(SDL_Renderer *r, int w, int h, int px)
{
    const char *msg = "DRAG THE BUTTONS WHERE YOU WANT THEM";
    const SDL_Color text = { 255, 255, 255, 255 };
    int bp = px + 1, pad = 10 * bp;
    SDL_Rect dim = { 0, 0, w, h };

    SDL_SetRenderDrawColor(r, 0, 0, 0, 90);
    SDL_RenderFillRect(r, &dim);
    s_done.w = text_width("DONE", bp) + pad * 2;
    s_done.h = 7 * bp + pad;
    s_done.x = (w - s_done.w) / 2;
    s_done.y = (int)(h * 0.16f);
    draw_text_centered(r, msg, w * 0.5f, s_done.y - 12.0f * bp, bp, text);
    SDL_SetRenderDrawColor(r, 10, 132, 255, 255);
    SDL_RenderFillRect(r, &s_done);
    draw_text_centered(r, "DONE", s_done.x + s_done.w * 0.5f, s_done.y + s_done.h * 0.5f, bp, text);
}

static void overlay_draw(SDL_Renderer *r, int w, int h, unsigned long long flips)
{
    static int attached;
    int px = (h > w ? w : h) >= 1200 ? 3 : 2;

    if (!attached) {
        attached = 1;
        game_menu_attach(SDL_RenderGetWindow(r));
    }
    s_cur_flips = flips;
    pacing_update(flips);
    relayout_if(w, h);
    publish_pad();

    if (controls_active()) {
        SDL_Color base = { 20, 20, 24, (Uint8)(s_prefs.style == 2 ? 50 : 90) };
        SDL_Color edge = { 235, 235, 235, (Uint8)(s_prefs.style == 2 ? 90 : 150) };
        SDL_Color knob = { 200, 200, 205, (Uint8)(s_prefs.style == 2 ? 100 : 170) };

        if (s_edit)
            draw_edit_banner(r, w, h, px);
        disc(r, s_stick_x, s_stick_y, s_stick_r, base);
        ring(r, s_stick_x, s_stick_y, s_stick_r, s_stick_r * 0.04f, edge);
        disc(r, s_stick_x + s_stick_vx * s_stick_r * 0.6f,
             s_stick_y + s_stick_vy * s_stick_r * 0.6f, s_stick_r * 0.42f, knob);
        for (int i = 0; i < B_COUNT; i++)
            draw_button(r, i, px);
        draw_dpad_arrows(r);
    }
    game_menu_tick();
}

void touch_controls_install(const char *build)
{
    (void)build;
    prefs_load();
    /* Touches are the controls: no synthetic mouse clicks from them. */
    SDL_SetHint(SDL_HINT_TOUCH_MOUSE_EVENTS, "0");
    xbox_FramebufferWindowSetOverlay(overlay_draw, overlay_event);
}

/* Size changes (rotation, a new button size) lay the controls out again. */
void touch_controls_relayout(void) { s_relayout = 1; }

/* The start screen shows (and edits) these before the game starts. */
void touch_prefs_load(void) { prefs_load(); }
