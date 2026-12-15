/* The game's window on iOS (the port of macos/window.m): SDL3 on the main thread, which UIKit
 * owns - SDL's main (host.c includes SDL_main.h) starts UIKit and calls the runtime's main from
 * inside it, and this file's event loop then runs for good, SDL pumping UIKit's run loop.
 *
 * The screen is the window: full screen, landscape only. The renderer draws into SDL's
 * CAMetalLayer (rt_metal_layer), BGRA8 in sRGB at the screen's size in pixels.
 *
 * Controls. Bluetooth controllers (Xbox, PlayStation, Switch Pro, MFi) are SDL's, read by
 * hle_pad.c as on the Mac. For touch, this file makes a virtual gamepad with SDL
 * (SDL_AttachVirtualJoystick): hle_pad.c sees it as one more controller, so it is configured,
 * assigned a player and read as any other. The on-screen controls are a transparent UIKit view
 * over SDL's that sets the virtual pad's buttons and stick:
 *   left half       a floating stick: it centres where the thumb lands; a quick flick past
 *                   most of its travel is a smash input
 *   right, diamond  A (attack) right, B (special) bottom, X (jump) top, Y (jump) left - the
 *                   console's positions (hle_pad.c's positional layout)
 *   above it        ZR (shield) and R (grab)
 *   top centre      + (pause / menus)
 *   top left corner a double tap opens the settings menu (gpu_menu.c), and closes it again, as Esc
 *                   or a controller's Home button does; touches there never move the stick
 * They hide while a controller other than the virtual one is connected, and come back when it
 * goes. Touches also drive the settings menu (gpu_menu.c) while it is open: a tap is a click.
 *
 * Display pacing (rt_window_wait_vblank) is a CADisplayLink on a thread of its own; the
 * software keyboard (rt_window_ask_text) a UIAlertController with a text field. */
#import <UIKit/UIKit.h>
#import <Metal/MTLPixelFormat.h>
#import <QuartzCore/CAMetalLayer.h>
#include <SDL3/SDL.h>
#include <SDL3/SDL_metal.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <time.h>

#include "../display.h"
#include "account.h"
#include "../gpu_menu.h"

/* (the Win32 shim's, runtime/linux/include/windows.h, whose BOOL is not Objective-C's) */
__attribute__((noreturn)) void ExitProcess(unsigned code);
enum { VK_BACK = 0x08, VK_TAB = 0x09, VK_RETURN = 0x0D, VK_SHIFT = 0x10, VK_CONTROL = 0x11, VK_MENU = 0x12,
       VK_ESCAPE = 0x1B, VK_SPACE = 0x20, VK_LEFT = 0x25, VK_UP = 0x26, VK_RIGHT = 0x27, VK_DOWN = 0x28,
       VK_DELETE = 0x2E, VK_LWIN = 0x5B, VK_RWIN = 0x5C, VK_F1 = 0x70 };

void gfx_hotkey(int n);      /* (the renderer) F1 + n was pressed */
void rt_upnp_remove(void);   /* (linux/upnp.c) */

static SDL_Window *window;
static UIWindow *uiwindow;
static SDL_MetalView view;
static CAMetalLayer *layer;
static volatile int focused;
static const bool *keys;
static int nkeys;

/* ---- the screen ------------------------------------------------------------------------------ */
static void note_size(void) {
    int w = 0, h = 0;
    SDL_GetWindowSizeInPixels(window, &w, &h);
    float density = SDL_GetWindowPixelDensity(window);
    if (w <= 0 || h <= 0) return;
    if (density > 0) layer.contentsScale = density;
    layer.drawableSize = CGSizeMake(w, h);
    display_note_size((unsigned)w, (unsigned)h);
}

static void note_refresh(void) {
    UIScreen *screen = uiwindow.windowScene.screen ?: UIScreen.mainScreen;
    display_note_refresh((int)screen.maximumFramesPerSecond);   /* (60, or 120 on ProMotion screens) */
}

/* ---- the keyboard (a hardware keyboard: iPad, or an iPhone with one connected) --------------- */
static SDL_Scancode scancode_of(int vk) {
    if (vk >= 'A' && vk <= 'Z') return (SDL_Scancode)(SDL_SCANCODE_A + (vk - 'A'));
    if (vk >= '1' && vk <= '9') return (SDL_Scancode)(SDL_SCANCODE_1 + (vk - '1'));
    if (vk == '0') return SDL_SCANCODE_0;
    if (vk >= VK_F1 && vk <= VK_F1 + 11) return (SDL_Scancode)(SDL_SCANCODE_F1 + (vk - VK_F1));
    if (vk == 0x60) return SDL_SCANCODE_KP_0;
    if (vk > 0x60 && vk <= 0x69) return (SDL_Scancode)(SDL_SCANCODE_KP_1 + (vk - 0x61));
    switch (vk) {
    case VK_RETURN: return SDL_SCANCODE_RETURN;
    case VK_BACK: return SDL_SCANCODE_BACKSPACE;
    case VK_DELETE: return SDL_SCANCODE_DELETE;
    case VK_TAB: return SDL_SCANCODE_TAB;
    case VK_ESCAPE: return SDL_SCANCODE_ESCAPE;
    case VK_SPACE: return SDL_SCANCODE_SPACE;
    case VK_LEFT: return SDL_SCANCODE_LEFT;
    case VK_RIGHT: return SDL_SCANCODE_RIGHT;
    case VK_UP: return SDL_SCANCODE_UP;
    case VK_DOWN: return SDL_SCANCODE_DOWN;
    case VK_SHIFT: return SDL_SCANCODE_LSHIFT;
    case VK_CONTROL: return SDL_SCANCODE_LCTRL;
    case VK_MENU: return SDL_SCANCODE_LALT;
    case VK_LWIN: return SDL_SCANCODE_LGUI;
    case VK_RWIN: return SDL_SCANCODE_RGUI;
    }
    return SDL_SCANCODE_UNKNOWN;
}

short GetAsyncKeyState(int vk) {
    if (!keys) return 0;
    SDL_Scancode s = scancode_of(vk);
    int down = s != SDL_SCANCODE_UNKNOWN && (int)s < nkeys && keys[s];
    if (vk == VK_RETURN) down |= keys[SDL_SCANCODE_KP_ENTER];
    if (vk == VK_SHIFT) down |= keys[SDL_SCANCODE_RSHIFT];
    if (vk == VK_CONTROL) down |= keys[SDL_SCANCODE_RCTRL];
    if (vk == VK_MENU) down |= keys[SDL_SCANCODE_RALT];
    return down ? (short)0x8000 : 0;
}

void *GetForegroundWindow(void) { return focused ? (void *)window : NULL; }
void *rt_window(void) { return window; }
void *rt_metal_layer(void) { return (__bridge void *)layer; }

static void key_down(const SDL_KeyboardEvent *k) {
    SDL_Scancode s = k->scancode;
    int cmd = (k->mod & SDL_KMOD_GUI) != 0;
    if (s >= SDL_SCANCODE_F1 && s <= SDL_SCANCODE_F6) gfx_hotkey(s - SDL_SCANCODE_F1);
    else if (cmd && s >= SDL_SCANCODE_1 && s <= SDL_SCANCODE_6) gfx_hotkey(s - SDL_SCANCODE_1);
}

static void menu_key_of(const SDL_KeyboardEvent *k) {
    int key = 0;
    switch (k->scancode) {
    case SDL_SCANCODE_ESCAPE: if (!k->repeat) key = MENU_KEY_ESC; break;
    case SDL_SCANCODE_UP: key = MENU_KEY_UP; break;
    case SDL_SCANCODE_DOWN: key = MENU_KEY_DOWN; break;
    case SDL_SCANCODE_LEFT: key = MENU_KEY_LEFT; break;
    case SDL_SCANCODE_RIGHT: key = MENU_KEY_RIGHT; break;
    case SDL_SCANCODE_RETURN: case SDL_SCANCODE_KP_ENTER: if (!k->repeat) key = MENU_KEY_ENTER; break;
    case SDL_SCANCODE_BACKSPACE: key = MENU_KEY_BACKSPACE; break;
    case SDL_SCANCODE_DELETE: key = MENU_KEY_DELETE; break;
    case SDL_SCANCODE_TAB: if (!k->repeat) key = k->mod & SDL_KMOD_SHIFT ? MENU_KEY_SHIFT_TAB : MENU_KEY_TAB; break;
    default: break;
    }
    if (key && (key == MENU_KEY_ESC || menu_is_open())) menu_key(key);
}

/* ---- the virtual gamepad ------------------------------------------------------------------- */
static SDL_JoystickID vpad_id;
static SDL_Joystick *vpad;

static void vpad_attach(void) {
    if (!SDL_InitSubSystem(SDL_INIT_JOYSTICK)) { fprintf(stderr, "[input] no joysticks: %s\n", SDL_GetError()); return; }
    SDL_VirtualJoystickDesc d;
    SDL_INIT_INTERFACE(&d);
    d.type = SDL_JOYSTICK_TYPE_GAMEPAD;
    d.naxes = SDL_GAMEPAD_AXIS_COUNT;
    d.nbuttons = SDL_GAMEPAD_BUTTON_COUNT;
    /* Every axis and button declared: SDL numbers a virtual pad's declared ones in order (its mapping), so with a
     * partial mask button n is not SDL_GAMEPAD_BUTTON n - R came out as D-pad left (a taunt) and the shield trigger as
     * nothing. With all of them, the numbers vpad_button / vpad_axis send are the gamepad's own. */
    d.axis_mask = (1u << SDL_GAMEPAD_AXIS_COUNT) - 1;
    d.button_mask = (1u << SDL_GAMEPAD_BUTTON_COUNT) - 1;
    d.name = "Touch controls";
    vpad_id = SDL_AttachVirtualJoystick(&d);
    vpad = vpad_id ? SDL_OpenJoystick(vpad_id) : NULL;
    fprintf(stderr, "[input] touch controls %s\n", vpad ? "ready" : SDL_GetError());
}

static void vpad_button(int b, int down) { if (vpad) SDL_SetJoystickVirtualButton(vpad, b, down); }
static void vpad_axis(int a, float v) {
    if (!vpad) return;
    if (v > 1) v = 1;
    if (v < -1) v = -1;
    SDL_SetJoystickVirtualAxis(vpad, a, (Sint16)lrintf(v * 32767));
}

/* Whether a controller other than the touch one is connected (then the touch controls hide). */
static int other_pad(void) {
    int n = 0, other = 0;
    SDL_JoystickID *ids = SDL_GetJoysticks(&n);
    for (int i = 0; ids && i < n; i++) if (ids[i] != vpad_id) other = 1;
    SDL_free(ids);
    return other;
}

/* ---- the on-screen controls ------------------------------------------------------------------ */
typedef struct TouchButton { const char *label, *caption; int button, axis; CGPoint at; CGFloat r; } TouchButton;
enum { NO_AXIS = -1 };

@interface TouchControls : UIView
@end

@implementation TouchControls {
    TouchButton buttons[8];
    int nbuttons;
    CAShapeLayer *button_layers[8];
    CAShapeLayer *stick_base, *stick_knob;
    UITouch *stick_touch;
    CGPoint stick_origin;
    CFTimeInterval stick_started;
    NSMapTable<UITouch *, NSNumber *> *held;   /* touch -> button index */
    int pressed[8];
    CFTimeInterval corner_tapped;   /* when the top left corner was last tapped (a second tap soon after: the menu) */
    BOOL buttons_off;               /* another controller plays: the buttons and stick hidden, the corner still listens */
}

/* The buttons and stick shown or not (another controller connected); the corner's double tap works either way. */
- (void)showButtons:(BOOL)on {
    if (buttons_off == !on) return;
    buttons_off = !on;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (int i = 0; i < 8; i++) if (button_layers[i]) button_layers[i].hidden = !on;
    if (!on) {   /* (let go of whatever was held) */
        for (int i = 0; i < nbuttons; i++) [self set:i down:0];
        [held removeAllObjects];
        if (stick_touch) { stick_touch = nil; vpad_axis(SDL_GAMEPAD_AXIS_LEFTX, 0); vpad_axis(SDL_GAMEPAD_AXIS_LEFTY, 0); }
        stick_base.hidden = stick_knob.hidden = YES;
    }
    [CATransaction commit];
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.multipleTouchEnabled = YES;
    self.backgroundColor = UIColor.clearColor;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    held = [NSMapTable strongToStrongObjectsMapTable];
    stick_base = [self circle:60 fill:0.10 stroke:0.35];
    stick_knob = [self circle:28 fill:0.35 stroke:0.6];
    stick_base.hidden = stick_knob.hidden = YES;
    return self;
}

- (CAShapeLayer *)circle:(CGFloat)r fill:(CGFloat)fill stroke:(CGFloat)stroke {
    CAShapeLayer *l = [CAShapeLayer layer];
    l.path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(-r, -r, 2 * r, 2 * r)].CGPath;
    l.fillColor = [UIColor colorWithWhite:1 alpha:fill].CGColor;
    l.strokeColor = [UIColor colorWithWhite:1 alpha:stroke].CGColor;
    l.lineWidth = 2;
    [self.layer addSublayer:l];
    return l;
}

/* The buttons, placed for the view's size (points, landscape). */
- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize s = self.bounds.size;
    UIEdgeInsets safe = self.safeAreaInsets;
    CGFloat right = s.width - safe.right - 24, bottom = s.height - safe.bottom - 24;
    CGFloat r = 30, gap = 62;
    CGPoint c = CGPointMake(right - r - gap, bottom - r - gap);   /* the diamond's centre */
    nbuttons = 0;
    buttons[nbuttons++] = (TouchButton){"A", "attack", SDL_GAMEPAD_BUTTON_EAST, NO_AXIS, CGPointMake(c.x + gap, c.y), r};
    buttons[nbuttons++] = (TouchButton){"B", "special", SDL_GAMEPAD_BUTTON_SOUTH, NO_AXIS, CGPointMake(c.x, c.y + gap), r};
    buttons[nbuttons++] = (TouchButton){"X", "jump", SDL_GAMEPAD_BUTTON_NORTH, NO_AXIS, CGPointMake(c.x, c.y - gap), r};
    buttons[nbuttons++] = (TouchButton){"Y", "jump", SDL_GAMEPAD_BUTTON_WEST, NO_AXIS, CGPointMake(c.x - gap, c.y), r};
    buttons[nbuttons++] = (TouchButton){"ZR", "shield", -1, SDL_GAMEPAD_AXIS_RIGHT_TRIGGER, CGPointMake(c.x + gap, c.y - 2.4 * gap), 26};
    buttons[nbuttons++] = (TouchButton){"R", "grab", SDL_GAMEPAD_BUTTON_RIGHT_SHOULDER, NO_AXIS, CGPointMake(c.x - gap * 0.2, c.y - 2.4 * gap), 26};
    buttons[nbuttons++] = (TouchButton){"+", "", SDL_GAMEPAD_BUTTON_START, NO_AXIS, CGPointMake(s.width / 2, safe.top + 30), 20};
    for (int i = 0; i < nbuttons; i++) {
        if (!button_layers[i]) {
            button_layers[i] = [self circle:buttons[i].r fill:0.12 stroke:0.45];
            CATextLayer *t = [CATextLayer layer];
            t.string = [NSString stringWithFormat:@"%s\n%s", buttons[i].label, buttons[i].caption];
            t.fontSize = 13;
            t.alignmentMode = kCAAlignmentCenter;
            t.foregroundColor = [UIColor colorWithWhite:1 alpha:0.8].CGColor;
            t.contentsScale = UIScreen.mainScreen.scale;
            t.frame = CGRectMake(-buttons[i].r, -16, 2 * buttons[i].r, 34);
            [button_layers[i] addSublayer:t];
            button_layers[i].hidden = buttons_off;
        }
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        button_layers[i].position = buttons[i].at;
        [CATransaction commit];
    }
}

- (int)buttonAt:(CGPoint)p {
    for (int i = 0; i < nbuttons; i++)
        if (hypot(p.x - buttons[i].at.x, p.y - buttons[i].at.y) <= buttons[i].r * 1.35) return i;
    return -1;
}

- (void)set:(int)i down:(int)down {
    if (i < 0 || pressed[i] == down) return;
    pressed[i] = down;
    if (buttons[i].axis != NO_AXIS) vpad_axis(buttons[i].axis, down ? 1 : 0);
    else vpad_button(buttons[i].button, down);
    button_layers[i].fillColor = [UIColor colorWithWhite:1 alpha:down ? 0.4 : 0.12].CGColor;
}

- (void)stickTo:(CGPoint)p {
    CGFloat dx = p.x - stick_origin.x, dy = p.y - stick_origin.y, len = hypot(dx, dy), travel = 60;
    if (len > travel) { dx *= travel / len; dy *= travel / len; }
    vpad_axis(SDL_GAMEPAD_AXIS_LEFTX, (float)(dx / travel));
    vpad_axis(SDL_GAMEPAD_AXIS_LEFTY, (float)(dy / travel));
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    stick_knob.position = CGPointMake(stick_origin.x + dx, stick_origin.y + dy);
    [CATransaction commit];
}

/* (the settings menu takes touches as clicks while it is open, in the window's pixels) */
- (BOOL)menuTouch:(UITouch *)t began:(BOOL)began {
    if (!menu_is_open()) return NO;
    CGPoint p = [t locationInView:self];
    CGSize s = self.bounds.size;
    menu_mouse_move((int)p.x, (int)p.y, (int)s.width, (int)s.height);
    if (began) menu_key(MENU_MOUSE_LEFT);
    return YES;
}

/* The top left corner, where a double tap opens the settings menu. */
- (BOOL)inCorner:(CGPoint)p {
    UIEdgeInsets safe = self.safeAreaInsets;
    return p.x < safe.left + 110 && p.y < safe.top + 90;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:self];
        if ([self inCorner:p]) {   /* (a double tap: the menu opened, or closed when it is open - Esc either way) */
            if (t.timestamp - corner_tapped < 0.35) { corner_tapped = 0; menu_key(MENU_KEY_ESC); continue; }
            corner_tapped = t.timestamp;
            if (!menu_is_open()) continue;   /* (with the menu open a single tap is still a click there) */
        }
        if ([self menuTouch:t began:YES]) continue;
        if (buttons_off) continue;
        int b = [self buttonAt:p];
        if (b >= 0) { [held setObject:@(b) forKey:t]; [self set:b down:1]; continue; }
        if (!stick_touch && p.x < self.bounds.size.width * 0.45) {
            stick_touch = t;
            stick_origin = p;
            stick_started = t.timestamp;
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            stick_base.position = stick_knob.position = p;
            stick_base.hidden = stick_knob.hidden = NO;
            [CATransaction commit];
        }
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *t in touches) {
        if ([self menuTouch:t began:NO]) continue;
        if (t == stick_touch) { [self stickTo:[t locationInView:self]]; continue; }
        NSNumber *was = [held objectForKey:t];   /* (a thumb sliding between buttons) */
        int now = [self buttonAt:[t locationInView:self]];
        if (was && now >= 0 && now != was.intValue) {
            [self set:was.intValue down:0];
            [held setObject:@(now) forKey:t];
            [self set:now down:1];
        }
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *t in touches) {
        if (t == stick_touch) {
            stick_touch = nil;
            vpad_axis(SDL_GAMEPAD_AXIS_LEFTX, 0);
            vpad_axis(SDL_GAMEPAD_AXIS_LEFTY, 0);
            stick_base.hidden = stick_knob.hidden = YES;
            continue;
        }
        NSNumber *was = [held objectForKey:t];
        if (was) { [self set:was.intValue down:0]; [held removeObjectForKey:t]; }
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self touchesEnded:touches withEvent:event]; }
@end

static TouchControls *controls;

static void controls_update(void) {
    static int shown = -1;
    int want = !other_pad() || menu_is_open();
    if (!controls || want == shown) return;
    shown = want;
    [controls showButtons:want];   /* (the view itself stays: its top left corner opens the menu with a controller too) */
}

/* ---- start-up and the event loop ------------------------------------------------------------ */
int rt_window_init(void) {
    if (!pthread_main_np()) { fprintf(stderr, "[gfx] the window must be made on the main thread\n"); return 0; }
    SDL_SetHint(SDL_HINT_APP_NAME, "Super Smash Bros. Ultimate");
    SDL_SetHint(SDL_HINT_JOYSTICK_ALLOW_BACKGROUND_EVENTS, "1");
    SDL_SetHint(SDL_HINT_AUTO_UPDATE_JOYSTICKS, "0");              /* hle_pad.c's input thread reads the pads */
    SDL_SetHint(SDL_HINT_ORIENTATIONS, "LandscapeLeft LandscapeRight");
    SDL_SetHint(SDL_HINT_IOS_HIDE_HOME_INDICATOR, "2");           /* (a swipe must be made twice: thumbs live there) */
    SDL_SetHint(SDL_HINT_TOUCH_MOUSE_EVENTS, "0");
    SDL_SetHint(SDL_HINT_AUDIO_CATEGORY, "playback");             /* (plays with the silent switch on) */
    if (!SDL_Init(SDL_INIT_VIDEO | SDL_INIT_EVENTS)) {
        fprintf(stderr, "[gfx] SDL could not start the video system: %s\n", SDL_GetError());
        return 0;
    }
    if (!SDL_InitSubSystem(SDL_INIT_AUDIO)) fprintf(stderr, "[audio] SDL could not start audio: %s\n", SDL_GetError());
    window = SDL_CreateWindow("Super Smash Bros. Ultimate", 0, 0,
                              SDL_WINDOW_METAL | SDL_WINDOW_FULLSCREEN | SDL_WINDOW_BORDERLESS | SDL_WINDOW_HIGH_PIXEL_DENSITY);
    if (!window) {
        fprintf(stderr, "[gfx] cannot create the window: %s\n", SDL_GetError());
        return 0;
    }
    view = SDL_Metal_CreateView(window);
    layer = view ? (__bridge CAMetalLayer *)SDL_Metal_GetLayer(view) : nil;
    if (!layer) {
        fprintf(stderr, "[gfx] cannot give the window a Metal layer: %s\n", SDL_GetError());
        SDL_DestroyWindow(window);
        window = NULL;
        return 0;
    }
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    layer.colorspace = srgb;
    CGColorSpaceRelease(srgb);
    layer.framebufferOnly = NO;
    layer.opaque = YES;
    uiwindow = (__bridge UIWindow *)SDL_GetPointerProperty(SDL_GetWindowProperties(window), SDL_PROP_WINDOW_UIKIT_WINDOW_POINTER, NULL);
    UIView *top = uiwindow.rootViewController.view;
    if (top) {
        controls = [[TouchControls alloc] initWithFrame:top.bounds];
        [top addSubview:controls];
    }
    vpad_attach();
    ios_account_start();   /* (a session kept from before: the lobby ticket fetched and kept fresh) */
    SDL_ShowWindow(window);
    note_size();
    note_refresh();
    keys = SDL_GetKeyboardState(&nkeys);
    focused = 1;
    UIApplication.sharedApplication.idleTimerDisabled = YES;   /* (no screen lock mid-match) */
    int pw = 0, ph = 0, w = 0, h = 0;
    SDL_GetWindowSize(window, &w, &h);
    SDL_GetWindowSizeInPixels(window, &pw, &ph);
    fprintf(stderr, "[gfx] window ready (SDL %s video driver, %dx%d points, %dx%d pixels)\n",
            SDL_GetCurrentVideoDriver() ? SDL_GetCurrentVideoDriver() : "?", w, h, pw, ph);
    return 1;
}

_Noreturn void rt_window_loop(int every, void (*status)(void)) {
    Uint64 last = SDL_GetTicks();
    for (;;) {
        SDL_Event e;
        int got = 0;
        if (window) got = SDL_WaitEventTimeout(&e, 8);
        else CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
        while (got) {
            switch (e.type) {
            case SDL_EVENT_QUIT:
            case SDL_EVENT_TERMINATING:
                fprintf(stderr, "[gfx] the app is ending\n");
                rt_upnp_remove();
                ExitProcess(0);
            /* (iOS stops a backgrounded app's GPU work: the game keeps time, its frames are dropped) */
            case SDL_EVENT_WILL_ENTER_BACKGROUND: focused = 0; fprintf(stderr, "[gfx] in the background\n"); break;
            case SDL_EVENT_DID_ENTER_FOREGROUND: focused = 1; fprintf(stderr, "[gfx] in the foreground\n"); break;
            case SDL_EVENT_LOW_MEMORY: fprintf(stderr, "[mem] iOS says memory is low\n"); break;
            case SDL_EVENT_WINDOW_FOCUS_GAINED: focused = 1; break;
            case SDL_EVENT_WINDOW_FOCUS_LOST: focused = 0; break;
            case SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED:
            case SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED: note_size(); break;
            case SDL_EVENT_WINDOW_DISPLAY_CHANGED:
            case SDL_EVENT_DISPLAY_CURRENT_MODE_CHANGED: note_refresh(); break;
            case SDL_EVENT_TEXT_INPUT:
                if (menu_is_open())
                    for (const char *c = e.text.text; c && *c; c++) menu_char((unsigned char)*c);
                break;
            case SDL_EVENT_KEY_DOWN:
                menu_key_of(&e.key);
                if (!e.key.repeat) key_down(&e.key);
                break;
            }
            got = SDL_PollEvent(&e);
        }
        Uint64 now = SDL_GetTicks();
        (void)display_take_mode();   /* (always full screen) */
        controls_update();
        if (every > 0 && status && now - last >= (Uint64)every * 1000) {
            last = now;
            status();
        }
    }
}

/* ---- the display's refreshes (display.ini's pacing = display) ------------------------------- */
static pthread_mutex_t vblank_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t vblank_cond = PTHREAD_COND_INITIALIZER;
static unsigned long long vblanks;

@interface VBlank : NSObject
@end
@implementation VBlank
- (void)tick:(CADisplayLink *)link {
    pthread_mutex_lock(&vblank_lock);
    vblanks++;
    pthread_cond_broadcast(&vblank_cond);
    pthread_mutex_unlock(&vblank_lock);
}
@end

static void *vblank_thread(void *unused) {
    (void)unused;
    pthread_setname_np("vblank");
    @autoreleasepool {
        VBlank *target = [VBlank new];
        CADisplayLink *link = [CADisplayLink displayLinkWithTarget:target selector:@selector(tick:)];
        float hz = (float)UIScreen.mainScreen.maximumFramesPerSecond;
        link.preferredFrameRateRange = CAFrameRateRangeMake(hz, hz, hz);
        [link addToRunLoop:NSRunLoop.currentRunLoop forMode:NSRunLoopCommonModes];
        for (;;) [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:NSDate.distantFuture];
    }
    return NULL;
}

static void vblank_start(void) {
    pthread_t t;
    if (!pthread_create(&t, NULL, vblank_thread, NULL)) pthread_detach(t);
}

int rt_window_wait_vblank(int n, int timeout_ms) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    if (n <= 0 || !window) return 0;
    pthread_once(&once, vblank_start);
    unsigned long long end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + (unsigned long long)timeout_ms * 1000000;
    int ok = 0;
    pthread_mutex_lock(&vblank_lock);
    for (unsigned long long until = vblanks + (unsigned)n;;) {
        if (vblanks >= until) { ok = 1; break; }
        unsigned long long t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (t >= end) break;
        struct timespec left = {(time_t)((end - t) / 1000000000), (long)((end - t) % 1000000000)};
        pthread_cond_timedwait_relative_np(&vblank_cond, &vblank_lock, &left);
    }
    pthread_mutex_unlock(&vblank_lock);
    return ok;
}

/* ---- the software keyboard (hle_applet.c) ---------------------------------------------------- */
/* An alert with a text field over the game: 1 OK (the answer in text), 0 cancelled, -1 with no
 * window. From any thread but the main one, which shows it and goes on running its loop; the
 * caller waits for the answer. */
int rt_window_ask_text(const char *prompt, const char *initial, char *text, size_t cap) {
    if (!window || pthread_main_np()) return -1;
    NSString *question = [NSString stringWithUTF8String:prompt] ?: @"Enter text", *start = [NSString stringWithUTF8String:initial] ?: @"";
    __block int ok = 0;
    __block NSString *answer = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *a = [UIAlertController alertControllerWithTitle:question message:nil preferredStyle:UIAlertControllerStyleAlert];
        [a addTextFieldWithConfigurationHandler:^(UITextField *f) { f.text = start; }];
        [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) {
            dispatch_semaphore_signal(done);
        }]];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            ok = 1;
            answer = a.textFields.firstObject.text;
            dispatch_semaphore_signal(done);
        }]];
        UIViewController *vc = uiwindow.rootViewController;
        while (vc.presentedViewController) vc = vc.presentedViewController;
        if (vc) [vc presentViewController:a animated:YES completion:nil];
        else dispatch_semaphore_signal(done);
    });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (ok) snprintf(text, cap, "%s", answer.UTF8String ? answer.UTF8String : "");
    return ok;
}
