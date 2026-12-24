/*
 * dfguard.so -- Deskflow X11 client-side modifier guard
 *
 * Problem
 * -------
 * The Windows server keeps a shadow keyboard state (MSWindowsHook::g_keyState).
 * When a Ctrl key-up is swallowed (desktop switch, UAC, lock screen, RDP, ...)
 * that shadow keeps VK_CONTROL marked as pressed forever, so every key the
 * server forwards afterwards carries KeyModifierControl in its mask.
 *
 * The Linux client trusts that mask.  KeyState::fakeKeyDown() ->
 * KeyMap::keysForModifierState() sees currentState=0 but requiredState=Control
 * and synthesises a Ctrl key-down immediately followed by the real key-down
 * (KeyState::fakeKeys() has no sleep between keystrokes).  The X server now has
 * Ctrl latched down and every letter becomes Ctrl+letter.
 *
 * Restarting the client does not help because the mask keeps arriving, and
 * releasing Ctrl out of band does not help either: the next key re-synthesises
 * it.  Only restarting the *server* clears g_keyState.
 *
 * Fix
 * ---
 * Interpose XTestFakeKeyEvent (the single injection point used by
 * XWindowsKeyState::fakeKey) and XNextEvent (the boundary between two server
 * messages).
 *
 * A guarded modifier key-down that is followed by a non-modifier key-down
 * *before the next XNextEvent* cannot come from a human: the user's Ctrl-down
 * always arrives as its own server message, so it is always separated from the
 * following key by at least one XNextEvent.  Such a modifier is the synthetic
 * one keysForModifierState() added to satisfy a stale mask.
 *
 * The modifier down is held back.  If the matching modifier up arrives in the
 * same batch the pair is dropped (pollution confirmed, keystroke is clean).
 * Otherwise the down is emitted at the batch boundary, so a genuine
 * "Ctrl already held when entering the client" still works.
 *
 * Only libc/libdl are required; Xlib entry points are resolved with dlsym so
 * the object can be preloaded into any Flatpak runtime.
 *
 * Environment:
 *   DFGUARD_GUARD_MODS    comma list of control,shift,mod1,mod4,mod5 or "all"
 *                         (default "control")
 *   DFGUARD_BATCH_US      max age of a held-back modifier (default 100000)
 *   DFGUARD_DEBUG=1       enable logging
 *   DFGUARD_LOG           log path (default $HOME/.local/share/dfguard.log)
 */

#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

typedef int DBool;
typedef unsigned char DKeyCode;
typedef struct _XDisplay DDisplay;
typedef struct
{
  int max_keypermod;
  DKeyCode *modifiermap;
} DModifierKeymap;
typedef struct
{
  int type;
  unsigned long serial;
  DBool send_event;
  void *display;
  unsigned long window;
  unsigned long root;
  unsigned long subwindow;
  unsigned long time;
  int x, y, x_root, y_root;
  unsigned int state;
  unsigned int keycode;
  DBool same_screen;
} DKeyEvent;
typedef union
{
  int type;
  DKeyEvent xkey;
  long pad[24];
} DEvent;

typedef DBool (*fake_fn_t)(DDisplay *, unsigned int, DBool, unsigned long);
typedef int (*nextevent_fn_t)(DDisplay *, DEvent *);
typedef DModifierKeymap *(*getmodmap_fn_t)(DDisplay *);
typedef int (*freemodmap_fn_t)(DModifierKeymap *);

#define MAX_KC 256
#define MAX_MOD 64

#define XM_SHIFT 0
#define XM_LOCK 1
#define XM_CONTROL 2
#define XM_MOD1 3
#define XM_MOD2 4
#define XM_MOD3 5
#define XM_MOD4 6
#define XM_MOD5 7

static fake_fn_t g_fake = NULL;
static nextevent_fn_t g_nextevent = NULL;
static getmodmap_fn_t g_getmodmap = NULL;
static freemodmap_fn_t g_freemodmap = NULL;

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_once_t g_once = PTHREAD_ONCE_INIT;

static DDisplay *g_dpy = NULL;

static unsigned int g_mod[MAX_MOD];
static int g_mod_n = -1;
static signed char g_mod_idx[MAX_KC];
static unsigned char g_guard_mod[8];

/* held-back modifier key-down */
static unsigned int g_pend_kc = 0;
static long long g_pend_ts = 0;

/* The thread that injects keys.  XWindowsClipboard runs its own XNextEvent
 * loop on a second thread but never calls XTestFakeKeyEvent, so only the
 * injecting thread's XNextEvent marks a batch end. */
static pthread_t g_inject_thread;
static int g_inject_thread_set = 0;
static int g_nextevent_seen = 0;

static long long g_batch_us = 100000;
static int g_debug = 0;
static int g_logfd = -1;

static long long now_us(void)
{
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (long long)ts.tv_sec * 1000000LL + (long long)(ts.tv_nsec / 1000);
}

static void dlog_impl(int verbose_only, const char *fmt, va_list ap_in);

static void dlog(const char *fmt, ...)
{
  va_list ap;
  va_start(ap, fmt);
  dlog_impl(0, fmt, ap);
  va_end(ap);
}

static void dlog_verbose(const char *fmt, ...)
{
  va_list ap;
  va_start(ap, fmt);
  dlog_impl(1, fmt, ap);
  va_end(ap);
}

static void dlog_impl(int verbose_only, const char *fmt, va_list ap_in)
{
  if (g_logfd < 0)
    return;
  if (verbose_only && !g_debug)
    return;

  char buf[512];
  struct timespec ts;
  clock_gettime(CLOCK_REALTIME, &ts);
  struct tm tmv;
  localtime_r(&ts.tv_sec, &tmv);

  int n = snprintf(
      buf, sizeof(buf), "%04d-%02d-%02d %02d:%02d:%02d.%03ld [dfguard] ", tmv.tm_year + 1900, tmv.tm_mon + 1,
      tmv.tm_mday, tmv.tm_hour, tmv.tm_min, tmv.tm_sec, ts.tv_nsec / 1000000
  );
  if (n < 0 || n >= (int)sizeof(buf) - 2)
    return;

  va_list ap;
  va_copy(ap, ap_in);
  int m = vsnprintf(buf + n, sizeof(buf) - (size_t)n - 2, fmt, ap);
  va_end(ap);
  if (m < 0)
    return;

  n += m;
  if (n > (int)sizeof(buf) - 2)
    n = (int)sizeof(buf) - 2;
  buf[n++] = '\n';

  ssize_t w = write(g_logfd, buf, (size_t)n);
  (void)w;
}

static void *resolve(const char *name, const char *const *libs)
{
  void *p = dlsym(RTLD_NEXT, name);
  if (p != NULL)
    return p;

  for (int i = 0; libs != NULL && libs[i] != NULL; ++i)
  {
    void *h = dlopen(libs[i], RTLD_NOW | RTLD_GLOBAL);
    if (h == NULL)
      continue;
    p = dlsym(h, name);
    if (p != NULL)
      return p;
  }
  return NULL;
}

static int parse_guard_mods(const char *spec)
{
  int any = 0;
  char buf[128];
  snprintf(buf, sizeof(buf), "%s", spec);

  if (strstr(buf, "all") != NULL)
  {
    memset(g_guard_mod, 1, sizeof(g_guard_mod));
    return 1;
  }

  char *save = NULL;
  for (char *tok = strtok_r(buf, ", ", &save); tok != NULL; tok = strtok_r(NULL, ", ", &save))
  {
    int idx = -1;
    if (strcmp(tok, "shift") == 0)
      idx = XM_SHIFT;
    else if (strcmp(tok, "control") == 0 || strcmp(tok, "ctrl") == 0)
      idx = XM_CONTROL;
    else if (strcmp(tok, "mod1") == 0 || strcmp(tok, "alt") == 0)
      idx = XM_MOD1;
    else if (strcmp(tok, "mod4") == 0 || strcmp(tok, "super") == 0)
      idx = XM_MOD4;
    else if (strcmp(tok, "mod5") == 0 || strcmp(tok, "altgr") == 0)
      idx = XM_MOD5;
    if (idx >= 0)
    {
      g_guard_mod[idx] = 1;
      any = 1;
    }
  }
  return any;
}

static void init_env(void)
{
  const char *e;

  if (g_logfd >= 0)
    return;

  if ((e = getenv("DFGUARD_BATCH_US")) != NULL)
  {
    long long v = atoll(e);
    if (v > 0 && v <= 10000000)
      g_batch_us = v;
  }
  if ((e = getenv("DFGUARD_DEBUG")) != NULL && e[0] != '\0' && e[0] != '0')
    g_debug = 1;

  char path[512];
  const char *lp = getenv("DFGUARD_LOG");
  if (lp != NULL && lp[0] != '\0')
  {
    snprintf(path, sizeof(path), "%s", lp);
  }
  else
  {
    const char *h = getenv("HOME");
    snprintf(path, sizeof(path), "%s/.local/share/dfguard.log", (h != NULL && h[0] != '\0') ? h : "/tmp");
  }
  g_logfd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);

  if (!parse_guard_mods((e = getenv("DFGUARD_GUARD_MODS")) != NULL ? e : "control"))
    parse_guard_mods("control");

  dlog_verbose("loaded pid=%d batch=%lldus", (int)getpid(), g_batch_us);
}

static void init_once(void)
{
  init_env();

  static const char *const xtst_libs[] = {"libXtst.so.6", "libXtst.so", NULL};
  static const char *const x11_libs[] = {"libX11.so.6", "libX11.so", NULL};

  g_fake = (fake_fn_t)resolve("XTestFakeKeyEvent", xtst_libs);
  g_nextevent = (nextevent_fn_t)resolve("XNextEvent", x11_libs);
  g_getmodmap = (getmodmap_fn_t)resolve("XGetModifierMapping", x11_libs);
  g_freemodmap = (freemodmap_fn_t)resolve("XFreeModifiermap", x11_libs);

  dlog_verbose("resolved fake=%p nextevent=%p", (void *)g_fake, (void *)g_nextevent);
}

__attribute__((constructor)) static void dfguard_ctor(void)
{
  init_env();
}

/* Build the keycode -> modifier-index table.  Lock (Caps) and Mod2 (Num) are
 * toggles rather than held modifiers, so they are never guarded. */
static void load_modmap(DDisplay *dpy)
{
  if (g_mod_n >= 0)
    return;

  g_mod_n = 0;
  memset(g_mod_idx, -1, sizeof(g_mod_idx));
  if (g_getmodmap != NULL)
  {
    DModifierKeymap *mm = g_getmodmap(dpy);
    if (mm != NULL && mm->modifiermap != NULL && mm->max_keypermod > 0)
    {
      for (int m = 0; m < 8; ++m)
      {
        if (m == XM_LOCK || m == XM_MOD2)
          continue;
        for (int k = 0; k < mm->max_keypermod; ++k)
        {
          DKeyCode kc = mm->modifiermap[m * mm->max_keypermod + k];
          if (kc == 0)
            continue;
          int dup = 0;
          for (int i = 0; i < g_mod_n; ++i)
          {
            if (g_mod[i] == kc)
            {
              dup = 1;
              break;
            }
          }
          if (!dup && g_mod_n < MAX_MOD)
          {
            g_mod[g_mod_n++] = kc;
            g_mod_idx[kc] = (signed char)m;
          }
        }
      }
    }
    if (mm != NULL && g_freemodmap != NULL)
      g_freemodmap(mm);
  }

  if (g_mod_n == 0)
  {
    static const struct
    {
      unsigned int kc;
      int idx;
    } fb[] = {
        {0x25, XM_CONTROL}, {0x69, XM_CONTROL}, {0x32, XM_SHIFT}, {0x3e, XM_SHIFT}, {0x40, XM_MOD1},
        {0x6c, XM_MOD1},    {0x85, XM_MOD4},    {0x86, XM_MOD4},  {0xcd, XM_MOD1},  {0xce, XM_MOD4},
        {0xcf, XM_MOD4},    {0x5c, XM_MOD5},    {0xcb, XM_MOD5},
    };
    for (size_t i = 0; i < sizeof(fb) / sizeof(fb[0]); ++i)
    {
      g_mod[g_mod_n++] = fb[i].kc;
      g_mod_idx[fb[i].kc] = (signed char)fb[i].idx;
    }
  }

  dlog_verbose("modifier keycodes: %d", g_mod_n);
}

static int is_modifier(unsigned int kc)
{
  return kc < MAX_KC && g_mod_idx[kc] >= 0;
}

static int is_guarded(unsigned int kc)
{
  return kc < MAX_KC && g_mod_idx[kc] >= 0 && g_guard_mod[(int)g_mod_idx[kc]];
}

/* Emit a held-back modifier down.  Called with g_lock held. */
static void flush_pending(DDisplay *dpy, const char *why)
{
  if (g_pend_kc == 0)
    return;

  unsigned int kc = g_pend_kc;
  g_pend_kc = 0;
  g_pend_ts = 0;
  g_fake(dpy, kc, 1, 0UL);
  dlog_verbose("emitted held-back modifier 0x%02x (%s)", kc, why);
}

/* Discard a held-back modifier down.  Called with g_lock held. */
static void drop_pending(const char *why)
{
  if (g_pend_kc == 0)
    return;

  unsigned int kc = g_pend_kc;
  long long age = now_us() - g_pend_ts;
  g_pend_kc = 0;
  g_pend_ts = 0;
  dlog("dropped synthetic modifier 0x%02x (%s, batch %lldus)", kc, why, age);
}

DBool XTestFakeKeyEvent(DDisplay *dpy, unsigned int keycode, DBool is_press, unsigned long delay)
{
  pthread_once(&g_once, init_once);

  if (g_fake == NULL)
    return 0;
  if (dpy == NULL || keycode == 0 || keycode >= MAX_KC)
    return g_fake(dpy, keycode, is_press, delay);

  pthread_mutex_lock(&g_lock);
  if (g_dpy == NULL)
    g_dpy = dpy;
  if (!g_inject_thread_set)
  {
    g_inject_thread = pthread_self();
    g_inject_thread_set = 1;
    dlog_verbose("injecting thread registered");
  }
  load_modmap(dpy);

  long long t = now_us();

  /* A held-back modifier that survived this long was not synthetic. */
  if (g_pend_kc != 0 && (t - g_pend_ts) > g_batch_us)
    flush_pending(dpy, "stale");

  int mod = is_modifier(keycode);

  if (is_press)
  {
    if (mod && is_guarded(keycode))
    {
      flush_pending(dpy, "superseded");
      g_pend_kc = keycode;
      g_pend_ts = t;
      pthread_mutex_unlock(&g_lock);
      return 1;
    }
    if (!mod)
      drop_pending("before key");
  }
  else
  {
    if (mod && g_pend_kc == keycode)
    {
      /* The matching up arrived in the same batch: the down was synthetic. */
      drop_pending("paired up");
      pthread_mutex_unlock(&g_lock);
      return 1;
    }
    flush_pending(dpy, "before up");
  }

  pthread_mutex_unlock(&g_lock);

  return g_fake(dpy, keycode, is_press, delay);
}

int XNextEvent(DDisplay *dpy, DEvent *event)
{
  pthread_once(&g_once, init_once);

  if (g_nextevent == NULL)
    return 0;

  if (dpy != NULL)
  {
    pthread_mutex_lock(&g_lock);
    if (!g_nextevent_seen)
    {
      g_nextevent_seen = 1;
      dlog_verbose("XNextEvent intercepted (interposition active)");
    }
    if (g_inject_thread_set && pthread_equal(pthread_self(), g_inject_thread))
      flush_pending(dpy, "batch end");
    pthread_mutex_unlock(&g_lock);
  }

  return g_nextevent(dpy, event);
}
