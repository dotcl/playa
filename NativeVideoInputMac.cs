// NativeVideoInputMac.cs — macOS/Cocoa: intercept mouse & keyboard over the VLC video surface.
//
// On Windows, WH_MOUSE_LL receives every mouse event before window delivery; on Linux the
// equivalent is XInput2 raw events. The macOS analog is a **CGEventTap** (Quartz Event
// Services): a session-level tap sees all mouse/keyboard events before they are delivered to
// any window, so we still get them even though the libvlc NSView (set via
// libvlc_media_player_set_nsobject) swallows the normal AppKit events that Avalonia never sees.
//
// The tap runs on its own thread with a private CFRunLoop. Unlike X11 — and like WH_MOUSE_LL —
// a tap CAN suppress delivery (return NULL from the callback), so right-clicks are captured
// exclusively for our context menu, matching the Windows behavior.
//
// Coordinate spaces:
//   * CGEventGetLocation returns *global* coordinates in points, top-left origin.
//   * Pane rectangles pushed from Lisp (%pane-screen-rect via PointToScreen) and the per-pane
//     NSView frames are in *physical pixels*. We therefore scale the event location by the main
//     screen's backingScaleFactor so all hit-testing happens in one consistent physical-px space.
//
// Per-pane video hit-testing resolves each registered NSView's on-screen frame through AppKit
// (objc_msgSend: view -> window, [window convertRectToScreen:[view frame-in-window]]), flipped
// from AppKit's bottom-left origin to top-left to match CGEvent coordinates, then scaled to px.
//
// Requires Accessibility permission for the keyboard portion of the tap (mouse works without it
// in most configurations, but a listen-only session tap for keys is gated by Accessibility on
// modern macOS). If the tap cannot be created we degrade gracefully (Ensure becomes a no-op).
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;

namespace Playa;

public static class NativeVideoInputMac
{
    // ── CGEventType (CGEventTypes.h) ──────────────────────────────────────────
    const uint kCGEventLeftMouseDown  = 1;
    const uint kCGEventLeftMouseUp    = 2;
    const uint kCGEventRightMouseDown = 3;
    const uint kCGEventRightMouseUp   = 4;
    const uint kCGEventMouseMoved     = 5;
    const uint kCGEventLeftMouseDragged  = 6;
    const uint kCGEventRightMouseDragged = 7;
    const uint kCGEventKeyDown        = 10;
    const uint kCGEventTapDisabledByTimeout    = 0xFFFFFFFE; // -2
    const uint kCGEventTapDisabledByUserInput  = 0xFFFFFFFF; // -1

    // Event field for the virtual keycode of a keyboard event.
    const uint kCGKeyboardEventKeycode = 9;

    // CGEventFlags (modifier bits) — CGEventTypes.h
    const ulong kCGEventFlagMaskShift   = 0x00020000;
    const ulong kCGEventFlagMaskControl = 0x00040000;
    const ulong kCGEventFlagMaskAlternate = 0x00080000; // Option
    const ulong kCGEventFlagMaskCommand = 0x00100000;

    // Tap placement / options
    const uint kCGSessionEventTap        = 1; // CGEventTapLocation
    const uint kCGHeadInsertEventTap     = 0; // CGEventTapPlacement
    const uint kCGEventTapOptionDefault  = 0; // active tap (may modify/suppress)

    // ── CGPoint ───────────────────────────────────────────────────────────────
    [StructLayout(LayoutKind.Sequential)] struct CGPoint { public double X, Y; }
    [StructLayout(LayoutKind.Sequential)] struct CGSize  { public double Width, Height; }
    [StructLayout(LayoutKind.Sequential)] struct CGRect  { public CGPoint Origin; public CGSize Size; }

    // The tap callback signature: CGEventRef (*)(CGEventTapProxy, CGEventType, CGEventRef, void*)
    delegate IntPtr CGEventTapCallBack(IntPtr proxy, uint type, IntPtr @event, IntPtr userInfo);

    // ── ApplicationServices / CoreGraphics P/Invoke ───────────────────────────
    const string CG = "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices";
    [DllImport(CG)] static extern IntPtr CGEventTapCreate(uint tap, uint place, uint options,
        ulong eventsOfInterest, CGEventTapCallBack callback, IntPtr userInfo);
    [DllImport(CG)] static extern void CGEventTapEnable(IntPtr tap, bool enable);
    [DllImport(CG)] static extern CGPoint CGEventGetLocation(IntPtr @event);
    [DllImport(CG)] static extern long CGEventGetIntegerValueField(IntPtr @event, uint field);
    [DllImport(CG)] static extern ulong CGEventGetFlags(IntPtr @event);

    // ── CoreFoundation P/Invoke ───────────────────────────────────────────────
    const string CF = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation";
    [DllImport(CF)] static extern IntPtr CFMachPortCreateRunLoopSource(IntPtr allocator, IntPtr port, IntPtr order);
    [DllImport(CF)] static extern IntPtr CFRunLoopGetCurrent();
    [DllImport(CF)] static extern void CFRunLoopAddSource(IntPtr rl, IntPtr source, IntPtr mode);
    [DllImport(CF)] static extern void CFRunLoopRun();
    [DllImport(CF)] static extern void CFRelease(IntPtr cf);
    static readonly IntPtr kCFRunLoopCommonModes = LoadCFString("kCFRunLoopCommonModes");

    static IntPtr LoadCFString(string symbol)
    {
        // kCFRunLoopCommonModes is an exported CFStringRef* symbol in CoreFoundation.
        var h = NativeLibrary.Load(CF);
        return NativeLibrary.TryGetExport(h, symbol, out var addr) ? Marshal.ReadIntPtr(addr) : IntPtr.Zero;
    }

    // ── libc setenv ────────────────────────────────────────────────────────────
    // .NET's Environment.SetEnvironmentVariable writes to a managed copy that does NOT reach the
    // C runtime's `environ`, so libvlc's getenv("VLC_PLUGIN_PATH") never sees it. Call the real
    // libc setenv so the value lands in `environ` before LibVLC is instantiated.
    [DllImport("libc", EntryPoint = "setenv", SetLastError = true)]
    static extern int setenv_native(string name, string value, int overwrite);
    public static void SetEnv(string name, string value)
    {
        try { setenv_native(name, value, 1); } catch { }
    }

    // ── Objective-C runtime P/Invoke (for NSView → screen frame, frontmost check) ──
    const string OBJC = "/usr/lib/libobjc.A.dylib";
    [DllImport(OBJC, EntryPoint="objc_getClass")]  static extern IntPtr objc_getClass(string name);
    [DllImport(OBJC, EntryPoint="sel_registerName")] static extern IntPtr sel(string name);
    [DllImport(OBJC, EntryPoint="objc_msgSend")] static extern IntPtr msg(IntPtr recv, IntPtr op);
    [DllImport(OBJC, EntryPoint="objc_msgSend")] static extern bool   msgBool(IntPtr recv, IntPtr op);
    [DllImport(OBJC, EntryPoint="objc_msgSend")] static extern double msgDouble(IntPtr recv, IntPtr op);
    [DllImport(OBJC, EntryPoint="objc_msgSend")] static extern CGRect msgRect(IntPtr recv, IntPtr op);

    // On arm64 all struct returns use the normal objc_msgSend (no _stret), so we call msgRect directly.
    static CGRect Frame(IntPtr obj, IntPtr selector) => msgRect(obj, selector);

    // ── State ────────────────────────────────────────────────────────────────
    sealed class Target { public IntPtr View; public Action? OnLeft; public Action? OnRight; }
    sealed class PRect  { public int Id, L, T, R, B; }

    static readonly List<Target> _targets = new();
    static readonly object       _lock    = new();
    static Action?               _onActivity;
    static long                  _lastMove;
    static long                  _lastFire;

    static Action<string>? _onKey;

    static readonly bool _debug = Environment.GetEnvironmentVariable("PLAYA_DEBUG") is { Length: > 0 };
    static void Log(string m)
    {
        if (!_debug) return;
        try { File.AppendAllText(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "playa-error.log"), "[cgtap] " + m + "\n"); }
        catch { }
    }

    // ── Pane-swap drag state (same protocol as Windows/Linux) ─────────────────
    public static int DragThreshold = 6;
    static List<PRect> _paneRects    = new();
    static List<PRect> _paneRectsTmp = new();
    static Action<int>?      _onDragOver;
    static Action<int, int>? _onDrop;
    static bool _down;
    static int  _downX, _downY, _fromId = -1, _overId = -1;
    static bool _dragging;

    public static int LastX, LastY;

    // Kept alive against GC — the tap holds a native function pointer to this delegate.
    static CGEventTapCallBack _tapProc = null!;
    static IntPtr _tap;

    // Backing scale (points → physical px). Refreshed lazily from the main screen.
    // Written/read on the tap thread; a torn read here is harmless (recomputed each RefreshScale).
    static double _scale = 1.0;

    // ── Public API (mirrors NativeVideoInputLinux) ────────────────────────────
    public static bool IsMacAvailable() => OperatingSystem.IsMacOS();

    // Resolve the libvlc NSView handle from a LibVLCSharp.Avalonia.VideoView.
    // On macOS the VideoView is a NativeControlHost: it creates the NSView itself (into which
    // libvlc renders) and keeps it in a private IPlatformHandle field `_platformHandle`, and does
    // NOT populate MediaPlayer.NSObject — so we read that field reflectively. Returns Zero until
    // the native control has been created (i.e. after the view is attached to the visual tree).
    static System.Reflection.FieldInfo? _phField;
    public static IntPtr NSViewOf(object videoView)
    {
        if (videoView == null) return IntPtr.Zero;
        try
        {
            var vt = videoView.GetType();
            _phField ??= vt.GetField("_platformHandle",
                System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance);
            var ph = _phField?.GetValue(videoView);
            if (ph == null) return IntPtr.Zero;
            var handleProp = ph.GetType().GetProperty("Handle");
            return handleProp?.GetValue(ph) is IntPtr h ? h : IntPtr.Zero;
        }
        catch { return IntPtr.Zero; }
    }

    public static void SetActivityHandler(Action h) => _onActivity = h;
    public static void SetKeyHandler(Action<string> h) => _onKey = h;
    public static void SetDragHandlers(Action<int> onOver, Action<int, int> onDrop)
    { _onDragOver = onOver; _onDrop = onDrop; }

    public static void BeginPaneRects()  => _paneRectsTmp = new();
    public static void AddPaneRect(int id, int l, int t, int r, int b)
        => _paneRectsTmp.Add(new PRect { Id = id, L = l, T = t, R = r, B = b });
    public static void CommitPaneRects() { lock (_lock) { _paneRects = _paneRectsTmp; } }

    // Start the tap thread up front (independent of any video) so the keyboard hook works on
    // audio-only / empty panes too. Idempotent.
    public static void StartInput()
    {
        lock (_lock) EnsureEventThread();
    }

    // Register (or update callbacks for) a pane's libvlc NSView (from mp.NSObject).
    // Starts the tap thread on the first call. Safe to call every timer tick.
    public static void Ensure(IntPtr view, Action onLeft, Action onRight)
    {
        if (view == IntPtr.Zero) return;
        lock (_lock)
        {
            var t = _targets.Find(x => x.View == view);
            bool isNew = t == null;
            if (t == null) _targets.Add(new Target { View = view, OnLeft = onLeft, OnRight = onRight });
            else { t.OnLeft = onLeft; t.OnRight = onRight; }
            EnsureEventThread();
            if (isNew) Log($"registered view={view:X}");
        }
    }

    public static void Remove(IntPtr view)
    {
        lock (_lock) _targets.RemoveAll(t => t.View == view);
    }

    // Caller must hold _lock. _started latches on the first attempt so a tap-create failure
    // (e.g. missing Accessibility permission) is not retried on every Ensure()/StartInput() tick.
    static bool _started;
    static void EnsureEventThread()
    {
        if (_started) return;
        _started = true;
        Log("starting CGEventTap thread");
        new Thread(EventLoop) { IsBackground = true, Name = "CGEventTap" }.Start();
    }

    // ── Event tap loop (background thread with a private CFRunLoop) ────────────
    static void EventLoop()
    {
        _tapProc = TapCallback;

        // Mouse only. Keyboard is handled by Avalonia's own KeyDown on macOS (%on-key) — the libvlc
        // NSView does not swallow keys there — so the tap need not watch keys.
        ulong mask =
            (1UL << (int)kCGEventLeftMouseDown)  | (1UL << (int)kCGEventLeftMouseUp)   |
            (1UL << (int)kCGEventRightMouseDown) | (1UL << (int)kCGEventRightMouseUp)  |
            (1UL << (int)kCGEventMouseMoved)     |
            (1UL << (int)kCGEventLeftMouseDragged) | (1UL << (int)kCGEventRightMouseDragged);

        _tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                                mask, _tapProc, IntPtr.Zero);
        if (_tap == IntPtr.Zero)
        {
            // Mouse-over-video click/right-click/drag need Accessibility permission; without it the
            // tap can't be created. Keyboard is unaffected (it goes through Avalonia). Degrade to no-op.
            Log("CGEventTapCreate failed (grant Accessibility permission to playa for mouse-over-video)");
            return;
        }

        IntPtr src = CFMachPortCreateRunLoopSource(IntPtr.Zero, _tap, IntPtr.Zero);
        CFRunLoopAddSource(CFRunLoopGetCurrent(), src, kCFRunLoopCommonModes);
        CGEventTapEnable(_tap, true);
        Log("tap installed, entering run loop");
        RefreshScale();
        CFRunLoopRun();   // blocks for the lifetime of the app (background thread)
        if (src != IntPtr.Zero) CFRelease(src);
    }

    static IntPtr TapCallback(IntPtr proxy, uint type, IntPtr @event, IntPtr userInfo)
    {
        // The system disables the tap after a timeout or on certain user input — re-enable it.
        if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput)
        {
            CGEventTapEnable(_tap, true);
            return @event;
        }

        try
        {
            if (type == kCGEventKeyDown)
            {
                HandleKey(@event);
                return @event;   // never swallow keys
            }

            // Refresh the points→px scale when a new press/interaction begins (cheap, low-frequency)
            // so a DPI change or a not-yet-ready NSApplication at install time can't leave it stale.
            if (type == kCGEventLeftMouseDown || type == kCGEventRightMouseDown) RefreshScale();

            CGPoint p = CGEventGetLocation(@event);
            double sc = _scale <= 0 ? 1.0 : _scale;
            int x = (int)Math.Round(p.X * sc);
            int y = (int)Math.Round(p.Y * sc);

            bool suppress = HandleMouse(type, x, y);
            return suppress ? IntPtr.Zero : @event;
        }
        catch (Exception e) { Log("callback error: " + e.Message); return @event; }
    }

    // Returns true to suppress delivery of this event to the rest of the system.
    static bool HandleMouse(uint type, int x, int y)
    {
        bool moved = type == kCGEventMouseMoved ||
                     type == kCGEventLeftMouseDragged || type == kCGEventRightMouseDragged;

        // Mouse movement over the video → wake from idle-hide (150ms throttle).
        if (moved && _onActivity != null)
        {
            long now = Environment.TickCount64;
            if (now - _lastMove >= 150 && PointOverAnyVideo(x, y))
            { _lastMove = now; try { _onActivity(); } catch { } }
        }

        // Pane drag&drop: track left-press → move(threshold) → release against pushed pane rects.
        if (_onDrop != null)
        {
            if (type == kCGEventLeftMouseDown)
            {
                int id = PaneIdAt(x, y);
                _down = id >= 0; _fromId = id; _downX = x; _downY = y; _dragging = false; _overId = -1;
            }
            else if ((type == kCGEventLeftMouseDragged || type == kCGEventMouseMoved) && _down)
            {
                if (!_dragging && (Math.Abs(x - _downX) > DragThreshold || Math.Abs(y - _downY) > DragThreshold))
                    _dragging = true;
                if (_dragging)
                {
                    int id = PaneIdAt(x, y);
                    if (id != _overId) { _overId = id; try { _onDragOver?.Invoke(id); } catch { } }
                }
            }
            else if (type == kCGEventLeftMouseUp && _down)
            {
                bool wasDrag = _dragging; int from = _fromId, to = PaneIdAt(x, y);
                _down = false; _dragging = false; _fromId = -1; _overId = -1;
                if (wasDrag)
                {
                    try { _onDragOver?.Invoke(-1); } catch { }
                    if (from >= 0 && to >= 0 && to != from) try { _onDrop?.Invoke(from, to); } catch { }
                }
            }
        }

        // Click callbacks over the video surface: left and right.
        if (type == kCGEventLeftMouseDown || type == kCGEventRightMouseDown || type == kCGEventRightMouseUp)
        {
            Target? hit = null; int hl = 0, ht = 0;
            lock (_lock)
            {
                foreach (var t in _targets)
                {
                    var (l, top, r, b) = ViewScreenRect(t.View);
                    if (r > l && x >= l && x < r && y >= top && y < b) { hit = t; hl = l; ht = top; break; }
                }
            }
            if (hit != null)
            {
                if (type == kCGEventRightMouseUp) return true;  // swallow the up too (menu handled on down)
                long now = Environment.TickCount64;
                if (now - _lastFire >= 120)
                {
                    _lastFire = now;
                    LastX = x - hl; LastY = y - ht;
                    try { (type == kCGEventRightMouseDown ? hit.OnRight : hit.OnLeft)?.Invoke(); } catch { }
                }
                if (type == kCGEventRightMouseDown) return true; // capture right-click for the menu
            }
        }
        return false;
    }

    static bool PointOverAnyVideo(int x, int y)
    {
        lock (_lock)
            foreach (var t in _targets)
            {
                var (l, top, r, b) = ViewScreenRect(t.View);
                if (r > l && x >= l && x < r && y >= top && y < b) return true;
            }
        return false;
    }

    static int PaneIdAt(int x, int y)
    {
        lock (_lock)
            foreach (var p in _paneRects)
                if (x >= p.L && x < p.R && y >= p.T && y < p.B) return p.Id;
        return -1;
    }

    // ── AppKit geometry ───────────────────────────────────────────────────────
    // On-screen frame of an NSView in physical pixels, top-left origin (to match CGEvent coords).
    // AppKit is bottom-left origin, so we flip Y against the primary screen height.
    static (int L, int T, int R, int B) ViewScreenRect(IntPtr view)
    {
        if (view == IntPtr.Zero) return (0, 0, 0, 0);
        try
        {
            IntPtr window = msg(view, _selWindow);
            if (window == IntPtr.Zero) return (0, 0, 0, 0);
            // rectInWindow = [view convertRect:[view bounds] toView:nil]
            CGRect bounds = Frame(view, _selBounds);
            CGRect inWin  = ConvertRectToView(view, bounds, IntPtr.Zero);
            // screenRect  = [window convertRectToScreen:rectInWindow]  (points, bottom-left origin)
            CGRect scr    = ConvertRectToScreen(window, inWin);

            double primH = PrimaryScreenHeightPoints();
            double sc = _scale <= 0 ? 1.0 : _scale;
            double left   = scr.Origin.X;
            double topFlp = primH - (scr.Origin.Y + scr.Size.Height); // flip to top-left origin
            int l = (int)Math.Round(left   * sc);
            int t = (int)Math.Round(topFlp * sc);
            int r = (int)Math.Round((left + scr.Size.Width)  * sc);
            int b = (int)Math.Round((topFlp + scr.Size.Height) * sc);
            return (l, t, r, b);
        }
        catch { return (0, 0, 0, 0); }
    }

    // objc_msgSend variants that take/return CGRect by value.
    [DllImport(OBJC, EntryPoint="objc_msgSend")] static extern CGRect msgConvertRectToView(IntPtr recv, IntPtr op, CGRect r, IntPtr view);
    [DllImport(OBJC, EntryPoint="objc_msgSend")] static extern CGRect msgConvertRectToScreen(IntPtr recv, IntPtr op, CGRect r);

    static CGRect ConvertRectToView(IntPtr view, CGRect r, IntPtr toView)
        => msgConvertRectToView(view, _selConvertRectToView, r, toView);
    static CGRect ConvertRectToScreen(IntPtr window, CGRect r)
        => msgConvertRectToScreen(window, _selConvertRectToScreen, r);

    static double PrimaryScreenHeightPoints()
    {
        // [[[NSScreen screens] objectAtIndex:0] frame].size.height — index 0 is the primary
        // screen (the one whose origin is (0,0)), which is the flip reference for global coords.
        IntPtr screens = msg(_clsNSScreen, _selScreens);
        if (screens == IntPtr.Zero) return 0;
        IntPtr s0 = msgIndex(screens, _selObjectAtIndex, IntPtr.Zero);
        if (s0 == IntPtr.Zero) return 0;
        CGRect f = Frame(s0, _selFrame);
        return f.Size.Height;
    }

    [DllImport(OBJC, EntryPoint="objc_msgSend")] static extern IntPtr msgIndex(IntPtr recv, IntPtr op, IntPtr idx);

    static void RefreshScale()
    {
        try
        {
            // backingScaleFactor of the main screen (points → pixels).
            IntPtr scr = msg(_clsNSScreen, _selMainScreen);
            if (scr != IntPtr.Zero)
            {
                double s = msgDouble(scr, _selBackingScaleFactor);
                if (s > 0) _scale = s;
            }
        }
        catch { }
    }

    // ── Keyboard ────────────────────────────────────────────────────────────────
    static void HandleKey(IntPtr @event)
    {
        if (_onKey == null) return;
        if (!AppIsFrontmost()) return;   // don't hijack keys typed into other apps

        long kc = CGEventGetIntegerValueField(@event, kCGKeyboardEventKeycode);
        string? name = KeycodeToAvalonia((int)kc);
        if (name == null) return;

        // Match the Linux hook's modifier vocabulary (Control/Shift/Alt) so keymap lookups line
        // up. Command-key chords are macOS system/menu shortcuts, so we deliberately ignore them.
        ulong flags = CGEventGetFlags(@event);
        if ((flags & kCGEventFlagMaskCommand) != 0) return;
        string prefix = "";
        if ((flags & kCGEventFlagMaskControl)   != 0) prefix += "Control+";
        if ((flags & kCGEventFlagMaskShift)     != 0) prefix += "Shift+";
        if ((flags & kCGEventFlagMaskAlternate) != 0) prefix += "Alt+";
        try { _onKey(prefix + name); } catch { }
    }

    // True while our application is the frontmost (active) app.
    static bool AppIsFrontmost()
    {
        try
        {
            IntPtr app = msg(_clsNSApplication, _selSharedApplication);
            if (app == IntPtr.Zero) return false;
            return msgBool(app, _selIsActive);
        }
        catch { return false; }
    }

    // Map a macOS virtual keycode (kVK_*, Carbon/HIToolbox) to the Avalonia Key.ToString() name
    // the Lisp keymap expects. Returns null for keys playa never binds.
    static string? KeycodeToAvalonia(int kc)
    {
        switch (kc)
        {
            // Letters (ANSI positions, kVK_ANSI_*)
            case 0:  return "A"; case 11: return "B"; case 8:  return "C"; case 2:  return "D";
            case 14: return "E"; case 3:  return "F"; case 5:  return "G"; case 4:  return "H";
            case 34: return "I"; case 38: return "J"; case 40: return "K"; case 37: return "L";
            case 46: return "M"; case 45: return "N"; case 31: return "O"; case 35: return "P";
            case 12: return "Q"; case 15: return "R"; case 1:  return "S"; case 17: return "T";
            case 32: return "U"; case 9:  return "V"; case 13: return "W"; case 7:  return "X";
            case 16: return "Y"; case 6:  return "Z";
            // Number row → "D0".."D9"
            case 29: return "D0"; case 18: return "D1"; case 19: return "D2"; case 20: return "D3";
            case 21: return "D4"; case 23: return "D5"; case 22: return "D6"; case 26: return "D7";
            case 28: return "D8"; case 25: return "D9";
            // Keypad numbers → "NumPad0".."NumPad9"
            case 82: return "NumPad0"; case 83: return "NumPad1"; case 84: return "NumPad2";
            case 85: return "NumPad3"; case 86: return "NumPad4"; case 87: return "NumPad5";
            case 88: return "NumPad6"; case 89: return "NumPad7"; case 91: return "NumPad8";
            case 92: return "NumPad9";
            // Named keys
            case 49: return "Space";
            case 36: return "Return";
            case 76: return "Return";   // keypad Enter
            case 53: return "Escape";
            case 48: return "Tab";
            case 51: return "Back";     // Delete (backspace)
            case 117: return "Delete";  // forward delete
            case 123: return "Left";
            case 124: return "Right";
            case 126: return "Up";
            case 125: return "Down";
            default:  return null;
        }
    }

    // ── Cached selectors / classes ────────────────────────────────────────────
    static readonly IntPtr _selWindow              = sel("window");
    static readonly IntPtr _selBounds              = sel("bounds");
    static readonly IntPtr _selFrame               = sel("frame");
    static readonly IntPtr _selConvertRectToView   = sel("convertRect:toView:");
    static readonly IntPtr _selConvertRectToScreen = sel("convertRectToScreen:");
    static readonly IntPtr _selScreens             = sel("screens");
    static readonly IntPtr _selMainScreen          = sel("mainScreen");
    static readonly IntPtr _selObjectAtIndex       = sel("objectAtIndex:");
    static readonly IntPtr _selBackingScaleFactor  = sel("backingScaleFactor");
    static readonly IntPtr _selSharedApplication   = sel("sharedApplication");
    static readonly IntPtr _selIsActive            = sel("isActive");

    static readonly IntPtr _clsNSScreen            = objc_getClass("NSScreen");
    static readonly IntPtr _clsNSApplication       = objc_getClass("NSApplication");
}
