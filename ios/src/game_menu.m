/*
 * game_menu.m - the in-game gear menu and performance HUD (iPad).
 *
 * UIKit views on top of SDL's game view, added at the first overlay draw:
 *   top right  a gear button; its menu: Edit controls, Look speed, Button
 *              size, Button style, Aim while firing, Invert look, Touch
 *              controls, Performance HUD, Reset control layout
 *   top left   the performance HUD: chip, screen, iPadOS, render size, GPU
 *              and app memory, Low Power Mode, heat, FPS, GPU time, frame
 *              interval and a frame-time graph
 *   centre     a notice while the game is on an external display, and a
 *              short one when a controller connects or disconnects
 * External display: a window on the other screen holds a CAMetalLayer the
 * Metal back end presents the game into (h2_metal_set_external_layer); the
 * iPad keeps its touch controls, so it works as the controller.
 * The settings live in touch_controls.c (touch_controls.h). Main thread only;
 * builds with and without ARC (nothing is released by hand: the views live
 * as long as the app).
 */
#include <TargetConditionals.h>
#include <SDL.h>

#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#include <SDL_syswm.h>
#include <mach/mach.h>
#include <sys/sysctl.h>
#include "touch_controls.h"

extern double h2_metal_gpu_ms(void);
extern unsigned long long h2_metal_gpu_bytes(void);
extern void h2_metal_render_size(int *w, int *h);
extern void touch_controls_relayout(void);
extern void h2_launcher_dismiss(void);
extern void h2_metal_set_external_layer(void *layer);

static UIButton *s_gear;
static UIView *s_hud;
static UILabel *s_hud_l, *s_hud_r, *s_hud_foot;
static NSString *s_build = @"";

/* ---- external display --------------------------------------------------------- */

@interface H2ExtView : UIView
@end

@implementation H2ExtView
+ (Class)layerClass { return [CAMetalLayer class]; }
- (void)layoutSubviews
{
    CGFloat sc = self.window.screen ? self.window.screen.scale : 1.0;
    [super layoutSubviews];
    self.layer.contentsScale = sc;
    ((CAMetalLayer *)self.layer).drawableSize = CGSizeMake(self.bounds.size.width * sc,
                                                           self.bounds.size.height * sc);
}
@end

static UIWindow *s_ext_win;
static UIScreen *s_ext_screen;
static UILabel *s_ext_note;

static void ext_note_show(int on)
{
    if (s_ext_note)
        s_ext_note.hidden = !on;
}

static void ext_attach(UIScreen *scr)
{
    H2ExtView *v;
    UIViewController *vc;
    UIWindowScene *scene = nil;

    if (!scr || scr == [UIScreen mainScreen] || s_ext_win)
        return;
    if (@available(iOS 13.0, *)) {
        for (UIScene *sc in [UIApplication sharedApplication].connectedScenes)
            if ([sc isKindOfClass:[UIWindowScene class]] && ((UIWindowScene *)sc).screen == scr)
                scene = (UIWindowScene *)sc;
    }
    s_ext_win = scene ? [[UIWindow alloc] initWithWindowScene:scene]
                      : [[UIWindow alloc] initWithFrame:scr.bounds];
    if (!scene) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        s_ext_win.screen = scr;
#pragma clang diagnostic pop
    }
    s_ext_win.frame = scr.bounds;
    vc = [[UIViewController alloc] init];
    v = [[H2ExtView alloc] initWithFrame:scr.bounds];
    v.backgroundColor = [UIColor blackColor];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    vc.view = v;
    s_ext_win.rootViewController = vc;
    s_ext_win.hidden = NO;
    [v layoutIfNeeded];
    s_ext_screen = scr;
    h2_metal_set_external_layer((__bridge void *)v.layer);
    ext_note_show(1);
    printf("[DISPLAY] external display %.0fx%.0f (scale %.0f): the game is shown there, "
           "the iPad keeps the controls\n",
           scr.bounds.size.width * scr.scale, scr.bounds.size.height * scr.scale, scr.scale);
}

static void ext_detach(void)
{
    if (!s_ext_win)
        return;
    h2_metal_set_external_layer(NULL);
    s_ext_win.hidden = YES;
    s_ext_win.rootViewController = nil;
    s_ext_win = nil;
    s_ext_screen = nil;
    ext_note_show(0);
    printf("[DISPLAY] external display gone: the game is back on the iPad\n");
}

static void ext_watch(void)
{
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [nc addObserverForName:UIScreenDidConnectNotification object:nil queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *n) { ext_attach((UIScreen *)n.object); }];
    [nc addObserverForName:UIScreenDidDisconnectNotification object:nil queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *n) {
        if (n.object == s_ext_screen) ext_detach();
    }];
    for (UIScreen *scr in [UIScreen screens])
        if (scr != [UIScreen mainScreen]) { ext_attach(scr); break; }
#pragma clang diagnostic pop
    if (@available(iOS 13.0, *)) {
        [nc addObserverForName:UISceneWillConnectNotification object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *n) {
            if ([n.object isKindOfClass:[UIWindowScene class]]) {
                UIScreen *scr = ((UIWindowScene *)n.object).screen;
                if (scr != [UIScreen mainScreen]) ext_attach(scr);
            }
        }];
    }
}

/* ---- controller notice --------------------------------------------------------- */

static UILabel *s_toast;
static Uint64 s_toast_until;

static void toast(NSString *text)
{
    if (!s_toast)
        return;
    s_toast.text = [NSString stringWithFormat:@"  %@  ", text];
    [s_toast sizeToFit];
    {
        CGRect b = s_toast.superview.bounds;
        CGRect f = s_toast.frame;
        f.size.width += 24;
        f.size.height += 16;
        f.origin.x = (b.size.width - f.size.width) / 2;
        f.origin.y = s_toast.superview.safeAreaInsets.top + 16;
        s_toast.frame = f;
    }
    s_toast.hidden = NO;
    s_toast_until = SDL_GetTicks64() + 2500;
}

static void pads_tick(void)
{
    static int last = -1;
    static char names[8][64];
    int n = 0, i;
    char now[8][64];
    memset(now, 0, sizeof now);
    for (i = 0; i < SDL_NumJoysticks() && n < 8; i++)
        if (SDL_IsGameController(i)) {
            const char *nm = SDL_GameControllerNameForIndex(i);
            snprintf(now[n++], 64, "%s", nm ? nm : "Controller");
        }
    if (last >= 0 && n != last) {
        if (n > last) {
            toast([NSString stringWithFormat:@"%s connected", now[n - 1]]);
            printf("[INPUT] controller connected: %s (%d now)\n", now[n - 1], n);
        } else {
            toast(n ? @"Controller disconnected" : @"Controller disconnected: touch controls are back");
            printf("[INPUT] controller disconnected (%d now)\n", n);
        }
    }
    last = n;
    memcpy(names, now, sizeof names);
    if (s_toast && !s_toast.hidden && SDL_GetTicks64() > s_toast_until)
        s_toast.hidden = YES;
}

/* ---- the frame-time graph ------------------------------------------------------- */

@interface H2FrameGraph : UIView
@end

@implementation H2FrameGraph
- (void)drawRect:(CGRect)rect
{
    float hist[120];
    int n = touch_frame_history(hist, 120), i;
    CGContextRef c = UIGraphicsGetCurrentContext();
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height, top = 50.0; /* ms at the top */
    CGFloat dash[2] = { 3, 3 }, y60 = h - h * (16.67 / top);
    (void)rect;
    /* grid */
    CGContextSetStrokeColorWithColor(c, [UIColor colorWithWhite:1 alpha:0.12].CGColor);
    CGContextSetLineWidth(c, 1);
    for (i = 1; i < 4; i++) {
        CGContextMoveToPoint(c, w * i / 4, 0);
        CGContextAddLineToPoint(c, w * i / 4, h);
    }
    CGContextStrokePath(c);
    /* the 60 fps line, dashed green */
    CGContextSetStrokeColorWithColor(c, [UIColor colorWithRed:0.3 green:0.85 blue:0.4 alpha:0.7].CGColor);
    CGContextSetLineDash(c, 0, dash, 2);
    CGContextMoveToPoint(c, 0, y60);
    CGContextAddLineToPoint(c, w, y60);
    CGContextStrokePath(c);
    CGContextSetLineDash(c, 0, NULL, 0);
    if (n < 2)
        return;
    CGContextSetStrokeColorWithColor(c, [UIColor colorWithRed:0.25 green:0.6 blue:1.0 alpha:1].CGColor);
    CGContextSetLineWidth(c, 1.5);
    for (i = 0; i < n; i++) {
        CGFloat x = w * i / 119.0, v = hist[i] > top ? top : hist[i];
        CGFloat y = h - h * (v / top);
        if (i == 0) CGContextMoveToPoint(c, x, y);
        else CGContextAddLineToPoint(c, x, y);
    }
    CGContextStrokePath(c);
}
@end

static H2FrameGraph *s_graph;

/* ---- HUD -------------------------------------------------------------------------- */

static NSString *chip_name(void)
{
    char model[64] = "iPad";
    size_t n = sizeof model;
    sysctlbyname("hw.machine", model, &n, NULL, 0);
    if (!strcmp(model, "iPad19,1")) return @"A20 Pro";
    return [NSString stringWithUTF8String:model];
}

static double app_gb(void)
{
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS)
        return 0.0;
    return (double)info.phys_footprint / (1024.0 * 1024.0 * 1024.0);
}

static NSString *heat(void)
{
    switch ([NSProcessInfo processInfo].thermalState) {
    case NSProcessInfoThermalStateNominal:  return @"Cool";
    case NSProcessInfoThermalStateFair:     return @"Warm";
    case NSProcessInfoThermalStateSerious:  return @"Hot";
    default:                                return @"Too hot";
    }
}

static void hud_layout(void)
{
    CGSize l, r;
    CGFloat pad = 8, gap = 18, gh = 46;
    UIEdgeInsets safe = s_hud.superview.safeAreaInsets;
    [s_hud_l sizeToFit];
    [s_hud_r sizeToFit];
    [s_hud_foot sizeToFit];
    l = s_hud_l.bounds.size;
    r = s_hud_r.bounds.size;
    {
        CGFloat w = pad * 2 + l.width + gap + r.width, th = l.height > r.height ? l.height : r.height;
        if (w < 230) w = 230;
        s_hud.frame = CGRectMake(safe.left + 10, safe.top + 10, w,
                                 pad + th + 6 + gh + 4 + s_hud_foot.bounds.size.height + pad);
        s_hud_l.frame = CGRectMake(pad, pad, l.width, l.height);
        s_hud_r.frame = CGRectMake(w - pad - r.width, pad, r.width, r.height);
        s_graph.frame = CGRectMake(pad, pad + th + 6, w - pad * 2, gh);
        s_hud_foot.frame = CGRectMake(pad, pad + th + 6 + gh + 4, w - pad * 2, s_hud_foot.bounds.size.height);
    }
}

static NSAttributedString *rows(NSArray *items)
{
    /* items: pairs of (text, UIColor) */
    NSMutableAttributedString *s = [[NSMutableAttributedString alloc] init];
    UIFont *f = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightMedium];
    NSUInteger i;
    for (i = 0; i + 1 < items.count; i += 2) {
        NSString *t = [items[i] stringByAppendingString:i + 2 < items.count ? @"\n" : @""];
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:t attributes:@{
            NSFontAttributeName : f, NSForegroundColorAttributeName : items[i + 1] }]];
    }
    return s;
}

static void hud_update(void)
{
    UIColor *w = [UIColor colorWithWhite:0.92 alpha:1], *orange = [UIColor colorWithRed:1 green:0.6 blue:0.2 alpha:1];
    UIColor *yellow = [UIColor colorWithRed:1 green:0.85 blue:0.2 alpha:1];
    UIScreen *scr = [UIScreen mainScreen];
    CGSize px = CGSizeMake(s_hud.superview.bounds.size.width * scr.scale,
                           s_hud.superview.bounds.size.height * scr.scale);
    int rw = 640, rh = 480;
    double fps = touch_fps();

    h2_metal_render_size(&rw, &rh);
    s_hud_l.attributedText = rows(@[
        chip_name(), w,
        [NSString stringWithFormat:@"%.0fx%.0f", px.width, px.height], w,
        [NSString stringWithFormat:@"Metal: %.2fGB", h2_metal_gpu_bytes() / 1073741824.0], w,
        @"Low Power Mode", w,
        @"Heat", w,
        @" ", w,
        @"FPS", w,
        @"GPU", w,
        @"Frame Interval", w,
    ]);
    s_hud_r.attributedText = rows(@[
        [NSString stringWithFormat:@"iPadOS %@", [UIDevice currentDevice].systemVersion], w,
        [NSString stringWithFormat:@"Render %dx%d", rw, rh], orange,
        [NSString stringWithFormat:@"App: %.2fGB", app_gb()], w,
        [NSProcessInfo processInfo].lowPowerModeEnabled ? @"On" : @"Off", w,
        heat(), w,
        @" ", w,
        [NSString stringWithFormat:@"%.2f", fps], fps >= 55.0 ? w : yellow,
        [NSString stringWithFormat:@"%.2fms", h2_metal_gpu_ms()], w,
        [NSString stringWithFormat:@"%.2fms", touch_frame_ms()], w,
    ]);
    s_hud_r.textAlignment = NSTextAlignmentRight;
    hud_layout();
    [s_graph setNeedsDisplay];
}

/* ---- the gear menu ------------------------------------------------------------------ */

static void rebuild_menu(void);

static UIAction *toggle(NSString *title, NSString *img, int on, void (^fn)(void))
{
    UIAction *a = [UIAction actionWithTitle:title image:[UIImage systemImageNamed:img] identifier:nil
                                    handler:^(__kindof UIAction *act) {
        (void)act;
        fn();
        touch_prefs_save();
        rebuild_menu();
    }];
    a.state = on ? UIMenuElementStateOn : UIMenuElementStateOff;
    return a;
}

static UIMenu *choice(NSString *title, NSString *img, NSArray *names, int cur, void (^fn)(int))
{
    NSMutableArray *acts = [NSMutableArray array];
    NSUInteger i;
    for (i = 0; i < names.count; i++) {
        int k = (int)i;
        UIAction *a = [UIAction actionWithTitle:names[i] image:nil identifier:nil
                                        handler:^(__kindof UIAction *act) {
            (void)act;
            fn(k);
            touch_prefs_save();
            rebuild_menu();
        }];
        a.state = (int)i == cur ? UIMenuElementStateOn : UIMenuElementStateOff;
        [acts addObject:a];
    }
    return [UIMenu menuWithTitle:title image:[UIImage systemImageNamed:img] identifier:nil
                         options:0 children:acts];
}

static void rebuild_menu(void)
{
    TouchPrefs *p = touch_prefs();
    UIAction *edit, *reset;
    UIMenu *top, *mid, *bottom;

    edit = [UIAction actionWithTitle:@"Edit controls" image:[UIImage systemImageNamed:@"hand.draw"]
                          identifier:nil handler:^(__kindof UIAction *a) {
        (void)a;
        if (!touch_prefs()->controls) { touch_prefs()->controls = 1; touch_prefs_save(); }
        touch_edit_begin();
        rebuild_menu();
    }];
    reset = [UIAction actionWithTitle:@"Reset control layout"
                                image:[UIImage systemImageNamed:@"arrow.counterclockwise"]
                           identifier:nil handler:^(__kindof UIAction *a) {
        (void)a;
        touch_reset_layout();
    }];
    reset.attributes = UIMenuElementAttributesDestructive;

    top = [UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[
        edit,
        choice(@"Look speed", @"slider.horizontal.3", @[ @"Slow", @"Normal", @"Fast", @"Very fast" ], p->look,
               ^(int k) { touch_prefs()->look = k; }),
        choice(@"Button size", @"circle.grid.2x2", @[ @"80%", @"100%", @"120%", @"140%" ], p->size,
               ^(int k) { touch_prefs()->size = k; touch_controls_relayout(); }),
        choice(@"Button style", @"paintpalette", @[ @"Outline", @"Solid", @"Faint" ], p->style,
               ^(int k) { touch_prefs()->style = k; }),
        toggle(@"Aim while firing", @"scope", p->aim_fire, ^{ touch_prefs()->aim_fire = !touch_prefs()->aim_fire; }),
        toggle(@"Invert look", @"arrow.up.arrow.down", p->invert, ^{ touch_prefs()->invert = !touch_prefs()->invert; }),
    ]];
    mid = [UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[
        toggle(@"Touch controls", @"hand.tap", p->controls, ^{ touch_prefs()->controls = !touch_prefs()->controls; }),
        toggle(@"Performance HUD", @"chart.bar.xaxis", p->hud, ^{
            touch_prefs()->hud = !touch_prefs()->hud;
            s_hud.hidden = !touch_prefs()->hud;
        }),
    ]];
    bottom = [UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline
                          children:@[ reset ]];
    s_gear.menu = [UIMenu menuWithTitle:@"" children:@[ top, mid, bottom ]];
}

/* ---- attach --------------------------------------------------------------------------- */

void game_menu_attach(SDL_Window *win)
{
    SDL_SysWMinfo info;
    UIView *root;
    UIImageSymbolConfiguration *cfg;

    h2_launcher_dismiss();
    SDL_VERSION(&info.version);
    if (!win || !SDL_GetWindowWMInfo(win, &info) || info.subsystem != SDL_SYSWM_UIKIT)
        return;
    root = info.info.uikit.window.rootViewController.view;
    if (!root)
        return;
    s_build = [NSString stringWithUTF8String:H2_PORT_BUILD_ID];

    /* gear, top right: a dark disc like the Halo 3 port's */
    s_gear = [UIButton buttonWithType:UIButtonTypeSystem];
    cfg = [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightSemibold];
    [s_gear setImage:[UIImage systemImageNamed:@"gearshape.fill" withConfiguration:cfg] forState:UIControlStateNormal];
    s_gear.tintColor = [UIColor colorWithWhite:0.9 alpha:1];
    s_gear.backgroundColor = [UIColor colorWithWhite:0.2 alpha:0.75];
    s_gear.layer.cornerRadius = 24;
    s_gear.showsMenuAsPrimaryAction = YES;
    s_gear.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:s_gear];
    [NSLayoutConstraint activateConstraints:@[
        [s_gear.widthAnchor constraintEqualToConstant:48],
        [s_gear.heightAnchor constraintEqualToConstant:48],
        [s_gear.topAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.topAnchor constant:12],
        [s_gear.trailingAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.trailingAnchor constant:-12],
    ]];
    rebuild_menu();

    /* HUD, top left */
    s_hud = [[UIView alloc] init];
    s_hud.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    s_hud.layer.cornerRadius = 8;
    s_hud.userInteractionEnabled = NO;
    s_hud_l = [[UILabel alloc] init];
    s_hud_l.numberOfLines = 0;
    s_hud_r = [[UILabel alloc] init];
    s_hud_r.numberOfLines = 0;
    s_graph = [[H2FrameGraph alloc] init];
    s_graph.backgroundColor = [UIColor colorWithWhite:0 alpha:0.35];
    s_graph.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.15].CGColor;
    s_graph.layer.borderWidth = 1;
    s_hud_foot = [[UILabel alloc] init];
    s_hud_foot.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    s_hud_foot.textColor = [UIColor colorWithWhite:0.6 alpha:1];
    s_hud_foot.text = [NSString stringWithFormat:@"Halo 2   %@", s_build];
    [s_hud addSubview:s_hud_l];
    [s_hud addSubview:s_hud_r];
    [s_hud addSubview:s_graph];
    [s_hud addSubview:s_hud_foot];
    [root addSubview:s_hud];
    s_hud.hidden = !touch_prefs()->hud;
    hud_update();

    /* Notices: the external display one in the middle, controller ones at the top. */
    s_ext_note = [[UILabel alloc] init];
    s_ext_note.text = @"Halo 2 is playing on the external display.\nThis iPad is your controller.";
    s_ext_note.numberOfLines = 0;
    s_ext_note.textAlignment = NSTextAlignmentCenter;
    s_ext_note.textColor = [UIColor colorWithWhite:0.75 alpha:1];
    s_ext_note.font = [UIFont systemFontOfSize:20 weight:UIFontWeightSemibold];
    s_ext_note.userInteractionEnabled = NO;
    s_ext_note.translatesAutoresizingMaskIntoConstraints = NO;
    s_ext_note.hidden = YES;
    [root insertSubview:s_ext_note belowSubview:s_hud];
    [NSLayoutConstraint activateConstraints:@[
        [s_ext_note.centerXAnchor constraintEqualToAnchor:root.centerXAnchor],
        [s_ext_note.topAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.topAnchor constant:90],
        [s_ext_note.widthAnchor constraintLessThanOrEqualToAnchor:root.widthAnchor constant:-40],
    ]];
    s_toast = [[UILabel alloc] init];
    s_toast.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.9];
    s_toast.textColor = [UIColor whiteColor];
    s_toast.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    s_toast.textAlignment = NSTextAlignmentCenter;
    s_toast.layer.cornerRadius = 14;
    s_toast.clipsToBounds = YES;
    s_toast.userInteractionEnabled = NO;
    s_toast.hidden = YES;
    [root addSubview:s_toast];
    ext_watch();
}

/* Every overlay draw; the HUD refreshes four times a second. */
void game_menu_tick(void)
{
    static Uint64 last, last_pads;
    Uint64 now = SDL_GetTicks64();
    if (s_toast && now - last_pads >= 250) {
        last_pads = now;
        @autoreleasepool {
            pads_tick();
        }
    }
    if (!s_hud || s_hud.hidden || now - last < 250)
        return;
    last = now;
    @autoreleasepool {
        hud_update();
    }
}

#else  /* macOS link check: no menu */

void game_menu_attach(SDL_Window *win) { (void)win; }
void game_menu_tick(void) {}

#endif
