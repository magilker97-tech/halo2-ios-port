/*
 * touch_controls.h - the on-screen controller's settings, shared with the
 * gear menu and performance HUD (game_menu.m). Main thread only.
 */
#ifndef H2_TOUCH_CONTROLS_H
#define H2_TOUCH_CONTROLS_H

typedef struct {
    int look;        /* look speed: 0 slow, 1 normal, 2 fast, 3 very fast */
    int size;        /* button size: 0 80%, 1 100%, 2 120%, 3 140% */
    int style;       /* 0 outline, 1 solid, 2 faint */
    int aim_fire;    /* dragging a fire button also aims */
    int invert;      /* invert look (up/down) */
    int controls;    /* touch controls shown */
    int hud;         /* performance HUD shown */
} TouchPrefs;

TouchPrefs *touch_prefs(void);
void touch_prefs_load(void);          /* from Documents/controls.txt */
void touch_prefs_save(void);          /* Documents/controls.txt */
void touch_edit_begin(void);          /* drag the buttons; DONE saves */
int  touch_editing(void);
void touch_reset_layout(void);

/* Frame pacing as the window sees it, for the HUD. */
double touch_fps(void);
double touch_frame_ms(void);
/* Recent frame intervals in ms, oldest first; returns the count. */
int  touch_frame_history(float *out, int max);

#endif
