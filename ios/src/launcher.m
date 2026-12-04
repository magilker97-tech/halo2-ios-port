/*
 * launcher.m - the start screen (iPad).
 *
 * Portrait: one column, icon, title, version and Play on top, then grouped
 * settings. Landscape: icon, title, version and Play centred on the left,
 * the grouped settings scrolling on the right.
 *
 * Sections:
 *   Play style      presets: Best look, Balanced, Cool & battery, Custom
 *   Display         Frame rate, Resolution, MetalFX upscaling, Texture quality
 *   Controls & HUD  the gear menu's settings (touch_controls.h, controls.txt)
 *   Campaign        Unlock all levels
 *   Advanced        GPU vertex shaders
 *
 * The choices are remembered in Documents/launcher.txt (KEY=VALUE, as
 * settings.txt) and set in the environment, over settings.txt and the
 * defaults:
 *   RECOMP_RES_SCALE  1..4        Metal renderer: draw at 640x480 times this
 *   H2_FPS            30, 60      30 is the retail cadence
 *   RECOMP_GPU        metal       (always: the CPU renderer is not offered)
 *   RECOMP_METALFX    1, 0        MetalFX upscaling to the shown size
 *   RECOMP_ANISO      1, 4, 8, 16 texture filtering
 *   RECOMP_GPU_VSH    1, 0        vertex programs on the GPU (Metal)
 *   H2_UNLOCK_LEVELS  1, 0        Select Level offers every campaign level
 *   H2_PRESET         best, balanced, cool, custom (the start screen only)
 * H2_LAUNCHER=0 in settings.txt skips the screen (the remembered choices
 * still apply).
 *
 * SDL calls main() from its UIKit app delegate, inside the main run loop, so
 * this shows a UIKit window and runs the loop until Play is pressed, then
 * hides the window before SDL makes its own. Builds with and without ARC
 * (nothing is released by hand; the screen lives once per launch).
 */
#include <TargetConditionals.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define LAUNCH_FILE "launcher.txt"      /* in Documents (the working directory) */
#include "touch_controls.h"

enum { P_BEST, P_BALANCED, P_COOL, P_CUSTOM, P_COUNT };
static const char *const k_preset_key[P_COUNT] = { "best", "balanced", "cool", "custom" };
/* What each style sets: scale, fps, MetalFX, texture filtering (GPU vertex
 * shaders on). */
static const int k_preset_scale[3] = { 3, 2, 1 };
static const int k_preset_fps[3] = { 60, 60, 30 };
static const int k_preset_fx[3] = { 1, 1, 1 };
static const int k_preset_aniso[3] = { 16, 4, 4 };
static const int k_aniso[4] = { 1, 4, 8, 16 };

typedef struct {
    int scale;      /* 1..4 */
    int fps;        /* 30, 60 */
    int fx;         /* 1 MetalFX upscaling */
    int aniso;      /* 1, 4, 8, 16 */
    int vsh;        /* 1 GPU vertex programs */
    int unlock;     /* 1 every campaign level */
    int preset;     /* P_* */
} LaunchPrefs;

static int prefs_match(const LaunchPrefs *p)
{
    int i;
    if (!p->vsh)
        return P_CUSTOM;
    for (i = 0; i < 3; i++)
        if (p->scale == k_preset_scale[i] && p->fps == k_preset_fps[i] && p->fx == k_preset_fx[i]
            && p->aniso == k_preset_aniso[i])
            return i;
    return P_CUSTOM;
}

static void preset_fill(LaunchPrefs *p, int preset)
{
    p->preset = preset;
    if (preset >= P_CUSTOM)
        return;
    p->scale = k_preset_scale[preset];
    p->fps = k_preset_fps[preset];
    p->fx = k_preset_fx[preset];
    p->aniso = k_preset_aniso[preset];
    p->vsh = 1;
}

static void prefs_load(LaunchPrefs *p)
{
    FILE *f;
    char line[128];
    const char *e;
    int stored = -1;

    preset_fill(p, P_BALANCED);           /* first start: Balanced */
    e = getenv("RECOMP_GPU_VSH");
    if (e) p->vsh = e[0] != '0';
    e = getenv("RECOMP_RES_SCALE");
    if (e) p->scale = atoi(e);
    e = getenv("H2_FPS");
    if (e) p->fps = atoi(e);
    e = getenv("H2_UNLOCK_LEVELS");
    p->unlock = !(e && e[0] == '0');
    if ((f = fopen(LAUNCH_FILE, "r"))) {
        while (fgets(line, sizeof line, f)) {
            char *eq = strchr(line, '='), *val;
            int v, i;
            if (!eq || line[0] == '#') continue;
            *eq = 0;
            val = eq + 1;
            val[strcspn(val, "\r\n")] = 0;
            v = atoi(val);
            if (!strcmp(line, "RECOMP_RES_SCALE")) p->scale = v;
            else if (!strcmp(line, "H2_FPS")) p->fps = v;
            else if (!strcmp(line, "RECOMP_METALFX")) p->fx = v != 0;
            else if (!strcmp(line, "RECOMP_ANISO")) p->aniso = v;
            else if (!strcmp(line, "RECOMP_GPU_VSH")) p->vsh = v != 0;
            else if (!strcmp(line, "H2_UNLOCK_LEVELS")) p->unlock = v != 0;
            else if (!strcmp(line, "H2_PRESET"))
                for (i = 0; i < P_COUNT; i++)
                    if (!strcmp(val, k_preset_key[i])) stored = i;
        }
        fclose(f);
    }
    if (p->scale < 1) p->scale = 1;
    if (p->scale > 4) p->scale = 4;
    p->fps = p->fps == 60 ? 60 : 30;
    p->aniso = p->aniso >= 16 ? 16 : p->aniso >= 8 ? 8 : p->aniso >= 4 ? 4 : 1;
    /* A remembered style holds only while its values still match (someone
     * may have edited launcher.txt); run8's file has none: match it. */
    p->preset = prefs_match(p);
    if (stored == P_CUSTOM)
        p->preset = P_CUSTOM;
}

static void prefs_apply(const LaunchPrefs *p, int save)
{
    char v[16];
    snprintf(v, sizeof v, "%d", p->scale);
    setenv("RECOMP_RES_SCALE", v, 1);
    snprintf(v, sizeof v, "%d", p->fps);
    setenv("H2_FPS", v, 1);
    setenv("RECOMP_GPU", "metal", 1);
    setenv("RECOMP_METALFX", p->fx ? "1" : "0", 1);
    snprintf(v, sizeof v, "%d", p->aniso);
    setenv("RECOMP_ANISO", v, 1);
    setenv("RECOMP_GPU_VSH", p->vsh ? "1" : "0", 1);
    setenv("H2_UNLOCK_LEVELS", p->unlock ? "1" : "0", 1);
    if (save) {
        FILE *f = fopen(LAUNCH_FILE, "w");
        if (f) {
            fprintf(f, "# Written by the start screen; it shows these choices next time.\n");
            fprintf(f, "H2_PRESET=%s\nRECOMP_RES_SCALE=%d\nH2_FPS=%d\nRECOMP_METALFX=%d\nRECOMP_ANISO=%d\n"
                       "RECOMP_GPU_VSH=%d\nH2_UNLOCK_LEVELS=%d\n",
                    k_preset_key[p->preset], p->scale, p->fps, p->fx, p->aniso, p->vsh, p->unlock);
            fclose(f);
        }
    }
}

#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <sys/sysctl.h>

static LaunchPrefs s_prefs;
static volatile int s_go;

static UIColor *rgb(CGFloat r, CGFloat g, CGFloat b) { return [UIColor colorWithRed:r green:g blue:b alpha:1]; }
static UIColor *card_bg(void) { return rgb(0.110, 0.110, 0.118); }      /* grouped inset cell, dark */
static UIColor *dim_text(void) { return [UIColor colorWithWhite:0.60 alpha:1]; }
static UIColor *play_blue(void) { return rgb(0.04, 0.52, 1.00); }

static NSString *const k_res_name[4] = { @"640 × 480 (Xbox)", @"1280 × 960", @"1920 × 1440",
                                         @"2560 × 1920 (very heavy)" };

@interface H2LauncherController : UIViewController
@property (nonatomic, copy) NSString *build;
@property (nonatomic, strong) UIStackView *header, *content;
@property (nonatomic, strong) UIView *leftPane;
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UIImageView *icon;
@property (nonatomic, strong) NSLayoutConstraint *iconSize, *contentWidth;
@property (nonatomic, strong) NSMutableArray *presetChecks;   /* UIImageView per style */
@property (nonatomic, strong) UIButton *fpsMenu, *resMenu, *anisoMenu, *lookMenu, *sizeMenu, *styleMenu;
@property (nonatomic, strong) UISwitch *vsh, *unlock, *fx, *hud, *touch, *aim, *invert;
@property (nonatomic) int landscape;                          /* -1 not laid out yet */
@end

@implementation H2LauncherController

- (UILabel *)label:(NSString *)text size:(CGFloat)size weight:(UIFontWeight)w color:(UIColor *)c
{
    UILabel *l = [[UILabel alloc] init];
    l.text = text;
    l.font = [UIFont systemFontOfSize:size weight:w];
    l.textColor = c;
    l.numberOfLines = 0;
    return l;
}

/* ---- the header: icon, title, version, Play ------------------------------------ */

- (UIStackView *)makeHeader
{
    UIImage *img = [UIImage imageNamed:@"LauncherIcon"];
    UILabel *title, *version;
    UIButton *play;
    UIStackView *s;
    NSString *ver = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];

    self.icon = [[UIImageView alloc] initWithImage:img];
    self.icon.contentMode = UIViewContentModeScaleAspectFill;
    self.icon.clipsToBounds = YES;
    self.icon.layer.cornerRadius = 23;
    if (@available(iOS 13.0, *))
        self.icon.layer.cornerCurve = kCACornerCurveContinuous;
    self.icon.backgroundColor = card_bg();
    self.iconSize = [self.icon.widthAnchor constraintEqualToConstant:104];
    self.iconSize.active = YES;
    [self.icon.heightAnchor constraintEqualToAnchor:self.icon.widthAnchor].active = YES;

    title = [self label:@"Halo 2" size:46 weight:UIFontWeightHeavy color:[UIColor whiteColor]];
    title.textAlignment = NSTextAlignmentCenter;
    version = [self label:[NSString stringWithFormat:@"Version %@ (%@)", ver ? ver : @"0", self.build]
                     size:16 weight:UIFontWeightRegular color:dim_text()];
    version.textAlignment = NSTextAlignmentCenter;

    play = [UIButton buttonWithType:UIButtonTypeSystem];
    [play setTitle:@"Play" forState:UIControlStateNormal];
    play.titleLabel.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBold];
    [play setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    play.backgroundColor = play_blue();
    play.layer.cornerRadius = 26;
    if (@available(iOS 13.0, *))
        play.layer.cornerCurve = kCACornerCurveContinuous;
    [play.heightAnchor constraintEqualToConstant:52].active = YES;
    [play.widthAnchor constraintEqualToConstant:280].active = YES;
    [play addTarget:self action:@selector(play:) forControlEvents:UIControlEventTouchUpInside];

    s = [[UIStackView alloc] initWithArrangedSubviews:@[ self.icon, title, version, play ]];
    s.axis = UILayoutConstraintAxisVertical;
    s.alignment = UIStackViewAlignmentCenter;
    s.spacing = 10;
    [s setCustomSpacing:20 afterView:self.icon];
    [s setCustomSpacing:4 afterView:title];
    [s setCustomSpacing:36 afterView:version];
    return s;
}

/* ---- grouped sections ----------------------------------------------------------- */

/* Title (and optional gray detail) on the left, an accessory on the right. */
- (UIView *)row:(NSString *)title detail:(NSString *)detail accessory:(UIView *)acc
{
    UIStackView *text, *row;
    UILabel *t = [self label:title size:17 weight:UIFontWeightRegular color:[UIColor whiteColor]];
    text = [[UIStackView alloc] initWithArrangedSubviews:@[ t ]];
    text.axis = UILayoutConstraintAxisVertical;
    text.spacing = 3;
    if (detail.length)
        [text addArrangedSubview:[self label:detail size:14 weight:UIFontWeightRegular color:dim_text()]];
    row = [[UIStackView alloc] initWithArrangedSubviews:acc ? @[ text, acc ] : @[ text ]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 16;
    if (acc) {
        [acc setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [acc setContentCompressionResistancePriority:UILayoutPriorityRequired
                                             forAxis:UILayoutConstraintAxisHorizontal];
    }
    row.layoutMarginsRelativeArrangement = YES;
    row.layoutMargins = UIEdgeInsetsMake(14, 20, 14, 20);
    [row.heightAnchor constraintGreaterThanOrEqualToConstant:50].active = YES;
    return row;
}

/* Header, rounded card with hairlines between the rows, footnote. */
- (UIView *)section:(NSString *)title rows:(NSArray *)rows footer:(NSString *)footer
{
    UIStackView *outer, *card;
    UILabel *head = [self label:title size:20 weight:UIFontWeightBold color:dim_text()];
    NSUInteger i;

    card = [[UIStackView alloc] init];
    card.axis = UILayoutConstraintAxisVertical;
    for (i = 0; i < rows.count; i++) {
        if (i) {
            UIView *line = [[UIView alloc] init], *wrap = [[UIView alloc] init];
            line.backgroundColor = [UIColor colorWithWhite:1 alpha:0.14];
            line.translatesAutoresizingMaskIntoConstraints = NO;
            [wrap addSubview:line];
            [NSLayoutConstraint activateConstraints:@[
                [wrap.heightAnchor constraintEqualToConstant:1.0 / [UIScreen mainScreen].scale],
                [line.topAnchor constraintEqualToAnchor:wrap.topAnchor],
                [line.bottomAnchor constraintEqualToAnchor:wrap.bottomAnchor],
                [line.leadingAnchor constraintEqualToAnchor:wrap.leadingAnchor constant:20],
                [line.trailingAnchor constraintEqualToAnchor:wrap.trailingAnchor constant:-20],
            ]];
            [card addArrangedSubview:wrap];
        }
        [card addArrangedSubview:rows[i]];
    }
    card.backgroundColor = card_bg();
    card.layer.cornerRadius = 26;
    if (@available(iOS 13.0, *))
        card.layer.cornerCurve = kCACornerCurveContinuous;
    card.clipsToBounds = YES;

    outer = [[UIStackView alloc] initWithArrangedSubviews:@[ head, card ]];
    outer.axis = UILayoutConstraintAxisVertical;
    outer.spacing = 12;
    head.layoutMargins = UIEdgeInsetsZero;
    if (footer.length) {
        UILabel *f = [self label:footer size:14 weight:UIFontWeightRegular color:dim_text()];
        [outer addArrangedSubview:f];
        [outer setCustomSpacing:10 afterView:card];
    }
    return outer;
}

- (UIView *)presetRow:(int)preset title:(NSString *)title detail:(NSString *)detail
{
    UIImageView *check = [[UIImageView alloc] init];
    UIView *row;
    check.contentMode = UIViewContentModeScaleAspectFit;
    [check.widthAnchor constraintEqualToConstant:30].active = YES;
    [check.heightAnchor constraintEqualToConstant:30].active = YES;
    [self.presetChecks addObject:check];
    row = [self row:title detail:detail accessory:nil];
    [(UIStackView *)row insertArrangedSubview:check atIndex:0];
    row.tag = preset;
    row.userInteractionEnabled = YES;
    [row addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(presetTap:)]];
    return row;
}

/* A pop-up menu: value and the up-down chevrons, choices on tap. */
- (UIButton *)menuButton
{
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    if (@available(iOS 15.0, *)) {
        UIButtonConfiguration *c = [UIButtonConfiguration plainButtonConfiguration];
        c.image = [UIImage systemImageNamed:@"chevron.up.chevron.down"
                          withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:15
                                                                                            weight:UIImageSymbolWeightSemibold]];
        c.imagePlacement = NSDirectionalRectEdgeTrailing;
        c.imagePadding = 8;
        c.baseForegroundColor = dim_text();
        c.contentInsets = NSDirectionalEdgeInsetsMake(6, 6, 6, 0);
        b.configuration = c;
    }
    if (@available(iOS 14.0, *))
        b.showsMenuAsPrimaryAction = YES;
    return b;
}

- (void)setMenuTitle:(UIButton *)b text:(NSString *)t
{
    if (@available(iOS 15.0, *)) {
        UIButtonConfiguration *c = b.configuration;
        c.attributedTitle = [[NSAttributedString alloc] initWithString:t attributes:@{
            NSFontAttributeName : [UIFont systemFontOfSize:17 weight:UIFontWeightRegular] }];
        b.configuration = c;
    } else {
        [b setTitle:t forState:UIControlStateNormal];
    }
}

/* Choices for one menu; picking one runs pick(i) and makes the style Custom. */
- (void)fillMenu:(UIButton *)b items:(NSArray *)items current:(NSInteger)cur pick:(void (^)(NSInteger))pick
{
    [self fillMenu:b items:items current:cur custom:YES pick:pick];
}

- (void)fillMenu:(UIButton *)b items:(NSArray *)items current:(NSInteger)cur custom:(BOOL)custom
            pick:(void (^)(NSInteger))pick
{
    NSMutableArray *acts = [NSMutableArray array];
    NSInteger i;
    if (@available(iOS 14.0, *)) {
        for (i = 0; i < (NSInteger)items.count; i++) {
            NSInteger idx = i;
            UIAction *a = [UIAction actionWithTitle:items[i] image:nil identifier:nil
                                            handler:^(__kindof UIAction *act) {
                (void)act;
                pick(idx);
                if (custom)
                    s_prefs.preset = P_CUSTOM;
                [self refresh];
            }];
            a.state = i == cur ? UIMenuElementStateOn : UIMenuElementStateOff;
            [acts addObject:a];
        }
        b.menu = [UIMenu menuWithTitle:@"" children:acts];
    }
    [self setMenuTitle:b text:items[cur]];
}

- (NSString *)deviceLine
{
    char model[64] = "iPad";
    size_t n = sizeof model;
    unsigned long long gb;
    NSString *chip;
    sysctlbyname("hw.machine", model, &n, NULL, 0);
    gb = ([NSProcessInfo processInfo].physicalMemory + (512ull << 20)) >> 30;
    chip = !strcmp(model, "iPad19,1") ? @"A20 Pro" : [NSString stringWithUTF8String:model];
    return [NSString stringWithFormat:@"This iPad with %@: %lu cores, %llu GB of memory. Recommended: Balanced. "
                                      @"If it runs warm or drops below 60 fps in big fights, use Cool & battery.",
                                      chip, (unsigned long)[NSProcessInfo processInfo].activeProcessorCount, gb];
}

- (void)viewDidLoad
{
    UIView *info;

    [super viewDidLoad];
    self.landscape = -1;
    self.view.backgroundColor = [UIColor blackColor];
    if (@available(iOS 13.0, *))
        self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.presetChecks = [NSMutableArray array];

    self.header = [self makeHeader];

    {
        UIStackView *w = [[UIStackView alloc] initWithArrangedSubviews:@[
            [self label:[self deviceLine] size:15 weight:UIFontWeightRegular color:[UIColor whiteColor]] ]];
        w.layoutMarginsRelativeArrangement = YES;
        w.layoutMargins = UIEdgeInsetsMake(16, 20, 16, 20);
        info = w;
    }

    self.fpsMenu = [self menuButton];
    self.resMenu = [self menuButton];
    self.anisoMenu = [self menuButton];
    self.lookMenu = [self menuButton];
    self.sizeMenu = [self menuButton];
    self.styleMenu = [self menuButton];
    self.vsh = [self makeSwitch];
    self.unlock = [self makeSwitch];
    self.fx = [self makeSwitch];
    self.hud = [self makeSwitch];
    self.touch = [self makeSwitch];
    self.aim = [self makeSwitch];
    self.invert = [self makeSwitch];

    self.content = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self section:@"Play style" rows:@[
            info,
            [self presetRow:P_BEST title:@"Best look"
                     detail:@"1920 × 1440 at 60 fps, MetalFX, 16× textures. The sharpest picture, the most "
                            @"GPU work and heat. Plugged in or short sessions."],
            [self presetRow:P_BALANCED title:@"Balanced"
                     detail:@"1280 × 960 at 60 fps, MetalFX to full screen sharpness, 4× textures. "
                            @"Recommended for this iPad."],
            [self presetRow:P_COOL title:@"Cool & battery"
                     detail:@"640 × 480 at 30 fps, MetalFX, 4× textures: the console's own picture and pace, "
                            @"upscaled. Long sessions or a warm iPad."],
            [self presetRow:P_CUSTOM title:@"Custom" detail:@"Your own Display and Advanced settings below."],
        ] footer:@"A style fills in Display and Advanced below. Changing one of them yourself makes it Custom. "
                  @"Changes apply when you press Play."],
        [self section:@"Display" rows:@[
            [self row:@"Frame rate"
               detail:@"30 is the console's. 60 is smoother, with twice the GPU work and more battery."
            accessory:self.fpsMenu],
            [self row:@"Resolution" detail:@"What the game draws at. Higher is sharper, but more GPU work "
                                           @"and heat. 2560 × 1920 is more than the screen shows: smoothest "
                                           @"edges, often below 60 fps."
            accessory:self.resMenu],
            [self row:@"MetalFX upscaling"
               detail:@"Apple's upscaler brings the picture to the screen's full sharpness instead of "
                      @"stretching it. Almost free."
            accessory:self.fx],
            [self row:@"Texture quality"
               detail:@"Anisotropic filtering: floors and walls stay sharp at a slant. Small GPU cost."
            accessory:self.anisoMenu],
        ] footer:nil],
        [self section:@"Controls & HUD" rows:@[
            [self row:@"Touch controls" detail:@"Hide by themselves while a controller is connected."
            accessory:self.touch],
            [self row:@"Performance HUD" detail:@"FPS, GPU time, memory and heat, top left." accessory:self.hud],
            [self row:@"Look speed" detail:nil accessory:self.lookMenu],
            [self row:@"Button size" detail:nil accessory:self.sizeMenu],
            [self row:@"Button style" detail:nil accessory:self.styleMenu],
            [self row:@"Aim while firing" detail:@"Dragging a fire button also turns the view."
            accessory:self.aim],
            [self row:@"Invert look" detail:nil accessory:self.invert],
            [self resetRow],
        ] footer:@"The same settings as the gear button in the game. To move buttons, use Edit controls "
                  @"in the gear menu while playing. Xbox, PlayStation and MFi controllers work too."],
        [self section:@"Campaign" rows:@[
            [self row:@"Unlock all levels"
               detail:@"Select Level offers every mission. Your profile only records the levels you finish."
            accessory:self.unlock],
        ] footer:nil],
        [self section:@"Advanced" rows:@[
            [self row:@"GPU vertex shaders" detail:@"Faster. Turn off if models look stretched or broken."
            accessory:self.vsh],
        ] footer:@"Your choices are saved in launcher.txt. H2_LAUNCHER=0 in settings.txt skips this screen."],
    ]];
    self.content.axis = UILayoutConstraintAxisVertical;
    self.content.spacing = 30;
    self.content.translatesAutoresizingMaskIntoConstraints = NO;

    self.scroll = [[UIScrollView alloc] init];
    self.scroll.alwaysBounceVertical = YES;
    self.scroll.showsHorizontalScrollIndicator = NO;
    [self.scroll addSubview:self.content];
    [self.view addSubview:self.scroll];
    self.leftPane = [[UIView alloc] init];
    [self.view addSubview:self.leftPane];

    if (@available(iOS 11.0, *)) {
        /* One required width, set in viewDidLayoutSubviews from the
         * scroll view's real width (run9's competing max/fill constraints
         * left the column at about 340 pt on a 756 pt wide screen). */
        self.contentWidth = [self.content.widthAnchor constraintEqualToConstant:600];
        [NSLayoutConstraint activateConstraints:@[
            [self.content.topAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.topAnchor constant:44],
            [self.content.bottomAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.bottomAnchor
                                                      constant:-44],
            [self.content.centerXAnchor constraintEqualToAnchor:self.scroll.frameLayoutGuide.centerXAnchor],
            self.contentWidth,
            [self.scroll.contentLayoutGuide.widthAnchor
                constraintEqualToAnchor:self.scroll.frameLayoutGuide.widthAnchor],
        ]];
    }
    [self refresh];
}

/* Portrait: the header heads the scrolling column. Landscape: it sits
 * centred in the left pane and the settings scroll on the right. */
- (void)viewDidLayoutSubviews
{
    CGSize sz = self.view.bounds.size;
    UIEdgeInsets safe = UIEdgeInsetsZero;
    int land = sz.width > sz.height;

    [super viewDidLayoutSubviews];
    if (@available(iOS 11.0, *))
        safe = self.view.safeAreaInsets;
    if (land != self.landscape) {
        self.landscape = land;
        [self.header removeFromSuperview];
        if (land) {
            self.header.translatesAutoresizingMaskIntoConstraints = NO;
            [self.leftPane addSubview:self.header];
            [NSLayoutConstraint activateConstraints:@[
                [self.header.centerXAnchor constraintEqualToAnchor:self.leftPane.centerXAnchor],
                [self.header.centerYAnchor constraintEqualToAnchor:self.leftPane.centerYAnchor],
                [self.header.widthAnchor constraintLessThanOrEqualToAnchor:self.leftPane.widthAnchor constant:-40],
            ]];
            self.iconSize.constant = 92;
        } else {
            [self.content insertArrangedSubview:self.header atIndex:0];
            [self.content setCustomSpacing:40 afterView:self.header];
            self.iconSize.constant = 104;
        }
    }
    if (land) {
        CGFloat left = floor(sz.width * 0.40);
        self.leftPane.hidden = NO;
        self.leftPane.frame = CGRectMake(safe.left, 0, left - safe.left, sz.height);
        self.scroll.frame = CGRectMake(left, 0, sz.width - left - safe.right, sz.height);
    } else {
        self.leftPane.hidden = YES;
        self.scroll.frame = CGRectMake(safe.left, 0, sz.width - safe.left - safe.right, sz.height);
    }
    {
        CGFloat w = self.scroll.frame.size.width - (land ? 56 : 96);
        if (w > 720) w = 720;
        if (w < 280) w = 280;
        if (self.contentWidth && fabs(self.contentWidth.constant - w) > 0.5)
            self.contentWidth.constant = w;
    }
}

- (void)refresh
{
    NSUInteger i;
    TouchPrefs *tp = touch_prefs();
    int ai;
    for (i = 0; i < self.presetChecks.count; i++) {
        UIImageView *v = self.presetChecks[i];
        BOOL on = (int)i == s_prefs.preset;
        if (@available(iOS 13.0, *)) {
            v.image = [UIImage systemImageNamed:on ? @"checkmark.circle.fill" : @"circle"
                              withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:26
                                                                                                weight:UIImageSymbolWeightRegular]];
        }
        v.tintColor = on ? play_blue() : [UIColor colorWithWhite:0.45 alpha:1];
    }
    [self fillMenu:self.fpsMenu items:@[ @"30 fps", @"60 fps" ] current:s_prefs.fps == 60
              pick:^(NSInteger k) { s_prefs.fps = k ? 60 : 30; }];
    [self fillMenu:self.resMenu items:@[ k_res_name[0], k_res_name[1], k_res_name[2], k_res_name[3] ]
           current:s_prefs.scale - 1
              pick:^(NSInteger k) { s_prefs.scale = (int)k + 1; }];
    for (ai = 0; ai < 3 && k_aniso[ai] != s_prefs.aniso; ai++) {}
    [self fillMenu:self.anisoMenu items:@[ @"Off", @"4×", @"8×", @"16×" ] current:ai
              pick:^(NSInteger k) { s_prefs.aniso = k_aniso[k]; }];
    [self fillMenu:self.lookMenu items:@[ @"Slow", @"Normal", @"Fast", @"Very fast" ] current:tp->look
            custom:NO pick:^(NSInteger k) { touch_prefs()->look = (int)k; touch_prefs_save(); }];
    [self fillMenu:self.sizeMenu items:@[ @"80%", @"100%", @"120%", @"140%" ] current:tp->size
            custom:NO pick:^(NSInteger k) { touch_prefs()->size = (int)k; touch_prefs_save(); }];
    [self fillMenu:self.styleMenu items:@[ @"Outline", @"Solid", @"Faint" ] current:tp->style
            custom:NO pick:^(NSInteger k) { touch_prefs()->style = (int)k; touch_prefs_save(); }];
    [self.vsh setOn:s_prefs.vsh != 0 animated:YES];
    [self.fx setOn:s_prefs.fx != 0 animated:YES];
    [self.hud setOn:tp->hud != 0 animated:YES];
    [self.touch setOn:tp->controls != 0 animated:YES];
    [self.aim setOn:tp->aim_fire != 0 animated:YES];
    [self.invert setOn:tp->invert != 0 animated:YES];
    [self.unlock setOn:s_prefs.unlock != 0 animated:YES];
}

- (void)presetTap:(UITapGestureRecognizer *)g
{
    preset_fill(&s_prefs, (int)g.view.tag);
    [self refresh];
}

- (UISwitch *)makeSwitch
{
    UISwitch *sw = [[UISwitch alloc] init];
    sw.onTintColor = [UIColor systemGreenColor];
    [sw addTarget:self action:@selector(switched:) forControlEvents:UIControlEventValueChanged];
    return sw;
}

- (UIView *)resetRow
{
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:@"Reset control layout" forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightRegular];
    [b setTitleColor:[UIColor systemRedColor] forState:UIControlStateNormal];
    b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    [b addTarget:self action:@selector(resetLayout:) forControlEvents:UIControlEventTouchUpInside];
    return [self row:@"" detail:nil accessory:b];
}

- (void)resetLayout:(UIButton *)b
{
    touch_reset_layout();
    [b setTitle:@"Control layout reset" forState:UIControlStateNormal];
}

- (void)switched:(UISwitch *)sw
{
    TouchPrefs *tp = touch_prefs();
    if (sw == self.vsh || sw == self.fx) {
        if (sw == self.vsh) s_prefs.vsh = sw.on ? 1 : 0;
        else s_prefs.fx = sw.on ? 1 : 0;
        s_prefs.preset = P_CUSTOM;
    } else if (sw == self.unlock) {
        s_prefs.unlock = sw.on ? 1 : 0;   /* not part of a style */
    } else {
        if (sw == self.hud) tp->hud = sw.on;
        else if (sw == self.touch) tp->controls = sw.on;
        else if (sw == self.aim) tp->aim_fire = sw.on;
        else if (sw == self.invert) tp->invert = sw.on;
        touch_prefs_save();
    }
    [self refresh];
}

- (void)play:(id)sender
{
    if ([sender isKindOfClass:[UIButton class]])
        [(UIButton *)sender setTitle:@"Loading…" forState:UIControlStateNormal];
    s_go = 1;
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAll; }

@end

static UIWindow *s_win;
static H2LauncherController *s_vc;

int h2_launcher_run(const char *build)
{
    const char *skip = getenv("H2_LAUNCHER");

    prefs_load(&s_prefs);
    touch_prefs_load();
    if (skip && skip[0] == '0') {
        prefs_apply(&s_prefs, 0);
        printf("[LAUNCH] start screen skipped (H2_LAUNCHER=0)\n");
        return 1;
    }
    @autoreleasepool {
        UIWindowScene *scene = nil;
        if (@available(iOS 13.0, *)) {
            for (UIScene *sc in [UIApplication sharedApplication].connectedScenes)
                if ([sc isKindOfClass:[UIWindowScene class]]) {
                    scene = (UIWindowScene *)sc;
                    break;
                }
        }
        if (scene)
            s_win = [[UIWindow alloc] initWithWindowScene:scene];
        else
            s_win = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
        s_vc = [[H2LauncherController alloc] init];
        s_vc.build = [NSString stringWithUTF8String:build ? build : "local"];
        s_win.rootViewController = s_vc;
        s_win.windowLevel = UIWindowLevelNormal + 2;
        [s_win makeKeyAndVisible];
    }
    printf("[LAUNCH] start screen shown\n");
    while (!s_go) {
        @autoreleasepool {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
        }
    }
    /* The start screen stays up (over SDL's window) until the game's first
     * frame, when game_menu.m calls h2_launcher_dismiss(): hiding it here,
     * while SDL presents its own view controller, gave run8/run9's
     * "Unbalanced calls to begin/end appearance transitions". */
    s_vc.view.userInteractionEnabled = NO;
    prefs_apply(&s_prefs, 1);
    printf("[LAUNCH] play: style %s, resolution %dx, %d fps, MetalFX %s, textures %dx, GPU vertex programs %s, "
           "levels %s\n",
           k_preset_key[s_prefs.preset], s_prefs.scale, s_prefs.fps, s_prefs.fx ? "on" : "off", s_prefs.aniso,
           s_prefs.vsh ? "on" : "off", s_prefs.unlock ? "all unlocked" : "as reached");
    return 1;
}

/* The game's first frame is up: take the start screen away. */
void h2_launcher_dismiss(void)
{
    if (!s_win)
        return;
    @autoreleasepool {
        s_win.hidden = YES;
        s_win.rootViewController = nil;
        s_win = nil;
        s_vc = nil;
    }
    printf("[LAUNCH] start screen closed (first frame)\n");
}

#else  /* macOS link check: no start screen, remembered choices still apply */

int h2_launcher_run(const char *build)
{
    LaunchPrefs p;
    (void)build;
    prefs_load(&p);
    prefs_apply(&p, 0);
    return 1;
}

void h2_launcher_dismiss(void) {}

#endif
