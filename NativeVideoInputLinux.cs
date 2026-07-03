// NativeVideoInputLinux.cs — Linux/X11: intercept mouse events over the VLC video surface.
//
// On Windows, WH_MOUSE_LL receives all mouse events before delivery to any window.
// The X11 equivalent is XInput2 *raw* events (XI_RawButtonPress, XI_RawButtonRelease,
// XI_RawMotion) selected on the root window — these bypass the normal event-delivery
// hierarchy, so we receive them even though the libvlc native child windows consume the
// regular pointer events that Avalonia never sees.
//
// For the cursor position we call XQueryPointer (a synchronous round-trip) rather than
// accumulating raw motion deltas, which keeps the implementation simple.
//
// Unlike WH_MOUSE_LL we cannot suppress event delivery to other windows. Right-clicks
// therefore also reach libvlc, but in SDK-embedded mode (libvlc_media_player_set_xwindow)
// libvlc does not show its own context menu, so this is harmless in practice.
//
// On Wayland native, mp.XWindow returns 0, so Ensure() is a no-op and this class does
// nothing. XWayland works because Avalonia falls back to X11 there.
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;

namespace Playa;

public static class NativeVideoInputLinux
{
    // ── XInput2 constants (XI2.h) ────────────────────────────────────────────
    const int GenericEvent        = 35;   // XEvent.type for XInput2
    const int XI_RawKeyPress      = 13;
    const int XI_RawButtonPress   = 15;
    const int XI_RawButtonRelease = 16;
    const int XI_RawMotion        = 17;
    const int Button1             = 1;
    const int Button3             = 3;
    const int XIAllMasterDevices  = 1;

    // X11 keyboard modifier mask bits (from XQueryPointer's returned mask).
    const uint ShiftMask   = 1 << 0;
    const uint ControlMask = 1 << 2;
    const uint Mod1Mask    = 1 << 3;   // Alt

    // ── Byte offsets in XEvent (64-bit Linux, XGenericEventCookie layout) ────
    // XEvent is a union of 24 longs = 192 bytes on 64-bit.
    // XGenericEventCookie at the start:
    //   int type @ 0, [pad 4], ulong serial @ 8, int send_event @ 16, [pad 4],
    //   Display* @ 24, int extension @ 32, int evtype @ 36,
    //   uint cookie @ 40, [pad 4], void* data @ 48
    const int CookieExtOffset  = 32;
    const int CookieEvtOffset  = 36;
    const int CookieDataOffset = 48;

    // ── Byte offsets in XIRawEvent (64-bit Linux) ────────────────────────────
    // XIRawEvent:
    //   int type @ 0, [pad 4], ulong serial @ 8, int send_event @ 16, [pad 4],
    //   Display* @ 24, int extension @ 32, int evtype @ 36, Time(ulong) @ 40,
    //   int deviceid @ 48, int sourceid @ 52, int detail @ 56, int flags @ 60
    // "detail" = button number for XIRawButtonPress/Release; 0 for XIRawMotion.
    const int RawDetailOffset = 56;

    // XEvent buffer size (24 * sizeof(long) on 64-bit)
    const int XEventSize = 192;

    // ── libX11 P/Invoke ──────────────────────────────────────────────────────
    [DllImport("libX11.so.6")] static extern IntPtr XOpenDisplay(IntPtr display);
    [DllImport("libX11.so.6")] static extern int    XCloseDisplay(IntPtr display);
    [DllImport("libX11.so.6")] static extern IntPtr XDefaultRootWindow(IntPtr display);
    [DllImport("libX11.so.6")] static extern int    XQueryExtension(IntPtr dpy, string name, out int opcode, out int ev, out int err);
    [DllImport("libX11.so.6", EntryPoint="XNextEvent"   )] static extern int  XNextEventRaw    (IntPtr dpy, IntPtr evt);
    [DllImport("libX11.so.6", EntryPoint="XGetEventData" )] static extern bool XGetEventDataRaw (IntPtr dpy, IntPtr cookie);
    [DllImport("libX11.so.6", EntryPoint="XFreeEventData")] static extern void XFreeEventDataRaw(IntPtr dpy, IntPtr cookie);
    [DllImport("libX11.so.6")] static extern int    XGetGeometry(IntPtr dpy, IntPtr d, out IntPtr root, out int x, out int y, out uint w, out uint h, out uint bw, out uint depth);
    [DllImport("libX11.so.6")] static extern bool   XTranslateCoordinates(IntPtr dpy, IntPtr src, IntPtr dst, int sx, int sy, out int dx, out int dy, out IntPtr child);
    [DllImport("libX11.so.6")] static extern bool   XQueryPointer(IntPtr dpy, IntPtr w, out IntPtr root, out IntPtr child, out int rx, out int ry, out int wx, out int wy, out uint mask);
    [DllImport("libX11.so.6")] static extern IntPtr XSetErrorHandler(XErrorHandlerDelegate? handler);
    // Keyboard: keycode -> keysym, and the current input-focus window (for gating).
    [DllImport("libX11.so.6")] static extern IntPtr XkbKeycodeToKeysym(IntPtr dpy, int kc, int group, int level);
    [DllImport("libX11.so.6")] static extern int    XGetInputFocus(IntPtr dpy, out IntPtr focus, out int revertTo);
    [DllImport("libX11.so.6")] static extern int    XQueryTree(IntPtr dpy, IntPtr w, out IntPtr root, out IntPtr parent, out IntPtr children, out int nchildren);
    // XDND / atom helpers
    [DllImport("libX11.so.6")] static extern IntPtr XCreateSimpleWindow(IntPtr dpy, IntPtr parent, int x, int y, uint w, uint h, uint bw, ulong border, ulong bg);
    [DllImport("libX11.so.6")] static extern void   XDestroyWindow(IntPtr dpy, IntPtr w);
    [DllImport("libX11.so.6")] static extern IntPtr XInternAtom(IntPtr dpy, string name, bool onlyIfExists);
    [DllImport("libX11.so.6")] static extern int    XChangeProperty(IntPtr dpy, IntPtr w, IntPtr prop, IntPtr type, int format, int mode, IntPtr data, int nElems);
    [DllImport("libX11.so.6")] static extern int    XConvertSelection(IntPtr dpy, IntPtr sel, IntPtr tgt, IntPtr prop, IntPtr req, ulong t);
    [DllImport("libX11.so.6")] static extern int    XGetWindowProperty(IntPtr dpy, IntPtr w, IntPtr prop, long off, long len, bool del, IntPtr reqType, out IntPtr aType, out int aFmt, out long nItems, out long after, out IntPtr propReturn);
    [DllImport("libX11.so.6")] static extern void   XFree(IntPtr ptr);
    [DllImport("libX11.so.6")] static extern int    XSendEvent(IntPtr dpy, IntPtr w, bool propagate, long mask, IntPtr ev);
    [DllImport("libX11.so.6")] static extern int    XFlush(IntPtr dpy);

    delegate int XErrorHandlerDelegate(IntPtr dpy, IntPtr errEvent);
    static readonly XErrorHandlerDelegate _suppressErrors = (_, __) => 0;  // keep from GC

    // ── libXi P/Invoke ───────────────────────────────────────────────────────
    [DllImport("libXi.so.6")] static extern int XIQueryVersion  (IntPtr dpy, ref int major, ref int minor);
    [DllImport("libXi.so.6", EntryPoint="XISelectEvents")] static extern int XISelectEventsRaw(IntPtr dpy, IntPtr win, IntPtr masks, int num);

    // ── XDND event type constants ─────────────────────────────────────────────
    const int ClientMessage   = 33;
    const int SelectionNotify = 31;
    const int PropModeReplace = 0;

    // ── State ────────────────────────────────────────────────────────────────
    sealed class Target { public IntPtr XWindow; public Action? OnLeft; public Action? OnRight; }
    sealed class PRect  { public int Id, L, T, R, B; }

    static readonly List<Target> _targets    = new();
    static readonly object       _lock       = new();
    static volatile bool         _running;
    static Action?               _onActivity;
    static long                  _lastMove;
    static long                  _lastFire;

    // ── XDND state ────────────────────────────────────────────────────────────
    static volatile IntPtr _avaloniaXWin;
    static volatile bool   _xdndStarted;
    static readonly ManualResetEventSlim _xdndReady = new(false);
    static Action<string, int>? _onFileDrop;
    static int _xdndX, _xdndY;
    static int _xdndOverId = -1;

    // File-drag pane highlight: reuse the pane-swap drag-over callback so the pane
    // under an external XDND drag lights up the same way as during a pane-swap drag.
    static void XdndHighlight(int id)
    {
        if (id == _xdndOverId) return;
        _xdndOverId = id;
        try { _onDragOver?.Invoke(id); } catch { }
    }

    public static int DragThreshold = 6;
    static List<PRect> _paneRects    = new();
    static List<PRect> _paneRectsTmp = new();
    static Action<int>?      _onDragOver;
    static Action<int, int>? _onDrop;
    static bool _down;
    static int  _downX, _downY, _fromId = -1, _overId = -1;
    static bool _dragging;

    public static int LastX, LastY;

    static readonly bool _debug = Environment.GetEnvironmentVariable("PLAYA_DEBUG") is { Length: > 0 };
    static void Log(string m)
    {
        if (!_debug) return;
        try { File.AppendAllText(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "playa-error.log"), "[xi2] " + m + "\n"); }
        catch { }
    }

    // ── Public API ────────────────────────────────────────────────────────────
    public static bool IsX11Available()
    {
        if (!System.OperatingSystem.IsLinux()) return false;
        return !string.IsNullOrEmpty(Environment.GetEnvironmentVariable("DISPLAY"));
    }

    public static void SetActivityHandler(Action h) => _onActivity = h;

    // Keyboard hook: the libvlc video surface prevents Avalonia from raising KeyDown, so
    // vi-keys are captured here from XI2 raw key events and forwarded as normalized names
    // ("B", "Shift+B", "Control+O", "D3", "Space" …) matching the Lisp keymap. Only fired
    // while the Avalonia window (SetAvaloniaWindow) holds the X11 input focus, so keystrokes
    // typed into other applications are never hijacked.
    static Action<string>? _onKey;
    public static void SetKeyHandler(Action<string> h) => _onKey = h;

    public static void SetDragHandlers(Action<int> onOver, Action<int, int> onDrop)
    { _onDragOver = onOver; _onDrop = onDrop; }

    // ── XDND file-drop public API ─────────────────────────────────────────────
    // Call SetAvaloniaWindow with the X11 Window ID of the Avalonia top-level window
    // (from TopLevel.TryGetPlatformHandle().Handle), then SetFileDropHandler with a
    // callback that receives (newline-joined paths, pane-index) where pane-index is
    // resolved via PaneIdAt — the same coordinate lookup used by pane-swap drag.
    public static void SetAvaloniaWindow(IntPtr handle)
    {
        _avaloniaXWin = handle;
        _xdndReady.Set();
        StartXdndThread();
    }

    public static void SetFileDropHandler(Action<string, int> handler)
    {
        _onFileDrop = handler;
        StartXdndThread();
    }

    static void StartXdndThread()
    {
        if (_xdndStarted) return;
        _xdndStarted = true;
        new Thread(XdndLoop) { IsBackground = true, Name = "XDND" }.Start();
    }

    public static void BeginPaneRects()  => _paneRectsTmp = new();
    public static void AddPaneRect(int id, int l, int t, int r, int b)
        => _paneRectsTmp.Add(new PRect { Id = id, L = l, T = t, R = r, B = b });
    public static void CommitPaneRects() { lock (_lock) { _paneRects = _paneRectsTmp; } }

    // Start the XI2 raw-input thread up front (independent of any video), so the keyboard hook
    // works on audio-only / empty panes too. Idempotent.
    public static void StartInput()
    {
        lock (_lock) EnsureEventThread();
    }

    // Register (or update callbacks for) a pane's X11 video window (XID from mp.XWindow).
    // Starts the background event thread on the first call. Safe to call every timer tick.
    public static void Ensure(uint xwindow, Action onLeft, Action onRight)
    {
        if (xwindow == 0) return;
        var win = new IntPtr((long)xwindow);
        lock (_lock)
        {
            var t = _targets.Find(x => x.XWindow == win);
            if (t == null) _targets.Add(new Target { XWindow = win, OnLeft = onLeft, OnRight = onRight });
            else { t.OnLeft = onLeft; t.OnRight = onRight; }
            EnsureEventThread();
            Log($"registered xwindow={win}");
        }
    }

    // Caller must hold _lock.
    static void EnsureEventThread()
    {
        if (_running) return;
        _running = true;
        Log("starting XI2 thread");
        new Thread(EventLoop) { IsBackground = true, Name = "XI2-hook" }.Start();
    }

    public static void Remove(uint xwindow)
    {
        var win = new IntPtr((long)xwindow);
        lock (_lock) _targets.RemoveAll(t => t.XWindow == win);
    }

    // ── Helpers ───────────────────────────────────────────────────────────────
    static int PaneIdAt(int x, int y)
    {
        lock (_lock)
            foreach (var p in _paneRects)
                if (x >= p.L && x < p.R && y >= p.T && y < p.B) return p.Id;
        return -1;
    }

    // Screen rectangle of an X11 window in physical pixels.
    // Returns (0,0,0,0) if the window no longer exists (BadWindow error suppressed by _suppressErrors).
    static (int L, int T, int R, int B) GetWindowScreenRect(IntPtr dpy, IntPtr root, IntPtr win)
    {
        if (XGetGeometry(dpy, win, out _, out _, out _, out uint w, out uint h, out _, out _) == 0 || w == 0 || h == 0)
            return (0, 0, 0, 0);
        XTranslateCoordinates(dpy, win, root, 0, 0, out int rx, out int ry, out _);
        return (rx, ry, rx + (int)w, ry + (int)h);
    }

    // ── XI2 event loop (background thread) ───────────────────────────────────
    static void EventLoop()
    {
        IntPtr dpy = XOpenDisplay(IntPtr.Zero);
        if (dpy == IntPtr.Zero) { Log("XOpenDisplay failed"); return; }

        // Suppress BadWindow and other non-fatal X errors on our private display connection.
        // This prevents stale XIDs (closed pane windows) from aborting the process.
        XSetErrorHandler(_suppressErrors);

        try
        {
            if (XQueryExtension(dpy, "XInputExtension", out int xiOpcode, out _, out _) == 0)
            { Log("XInput extension not available"); return; }
            int major = 2, minor = 1; // raw events require XI 2.1+
            if (XIQueryVersion(dpy, ref major, ref minor) != 0)
            { Log($"XIQueryVersion failed (need 2.1, got {major}.{minor})"); return; }
            Log($"XI2 {major}.{minor} ok, opcode={xiOpcode}");

            IntPtr root = XDefaultRootWindow(dpy);

            // Mask bits for XI_RawKeyPress(13), XI_RawButtonPress(15), XI_RawButtonRelease(16),
            // XI_RawMotion(17). Bit N lives in byte[N/8] at bit (N%8).
            byte[] maskArr = new byte[3];
            maskArr[XI_RawKeyPress      / 8] |= (byte)(1 << (XI_RawKeyPress      % 8)); // byte[1] |= 0x20
            maskArr[XI_RawButtonPress   / 8] |= (byte)(1 << (XI_RawButtonPress   % 8)); // byte[1] |= 0x80
            maskArr[XI_RawButtonRelease / 8] |= (byte)(1 << (XI_RawButtonRelease % 8)); // byte[2] = 0x01
            maskArr[XI_RawMotion        / 8] |= (byte)(1 << (XI_RawMotion        % 8)); // byte[2] |= 0x02

            // XIEventMask layout on 64-bit: int deviceid @0, int mask_len @4, uchar* mask @8 (total 16).
            IntPtr xiMask = Marshal.AllocHGlobal(16);
            GCHandle maskPin = GCHandle.Alloc(maskArr, GCHandleType.Pinned);
            try
            {
                Marshal.WriteInt32(xiMask, 0, XIAllMasterDevices);
                Marshal.WriteInt32(xiMask, 4, maskArr.Length);
                Marshal.WriteIntPtr(xiMask, 8, maskPin.AddrOfPinnedObject());
                XISelectEventsRaw(dpy, root, xiMask, 1);
            }
            finally
            {
                maskPin.Free();
                Marshal.FreeHGlobal(xiMask);
            }

            Log("XISelectEvents done, entering event loop");
            IntPtr evtBuf = Marshal.AllocHGlobal(XEventSize);
            try
            {
                while (_running)
                {
                    XNextEventRaw(dpy, evtBuf);

                    if (Marshal.ReadInt32(evtBuf, 0) != GenericEvent) continue;
                    if (Marshal.ReadInt32(evtBuf, CookieExtOffset) != xiOpcode) continue;
                    int evtype = Marshal.ReadInt32(evtBuf, CookieEvtOffset);
                    if (evtype != XI_RawKeyPress && evtype != XI_RawButtonPress &&
                        evtype != XI_RawButtonRelease && evtype != XI_RawMotion) continue;

                    if (!XGetEventDataRaw(dpy, evtBuf)) continue;
                    try
                    {
                        IntPtr data = Marshal.ReadIntPtr(evtBuf, CookieDataOffset);
                        if (data == IntPtr.Zero) continue;
                        int detail = Marshal.ReadInt32(data, RawDetailOffset);

                        if (evtype == XI_RawKeyPress)
                        {
                            HandleKey(dpy, root, detail);
                        }
                        else
                        {
                            XQueryPointer(dpy, root, out _, out _, out int rx, out int ry, out _, out _, out _);
                            HandleEvent(dpy, root, evtype, detail, rx, ry);
                        }
                    }
                    finally { XFreeEventDataRaw(dpy, evtBuf); }
                }
            }
            finally { Marshal.FreeHGlobal(evtBuf); }
        }
        finally { XCloseDisplay(dpy); }
    }

    // ── XDND drop-target loop (separate X11 connection, separate background thread) ──────────
    // Strategy: create a 1×1 invisible proxy window on our connection, then on the Avalonia
    // window set XdndAware=5 and XdndProxy=proxy. File managers read XdndProxy and send all
    // XDND ClientMessages to the proxy, which our event loop handles.  No overlay needed.
    static void XdndLoop()
    {
        // Wait until both the Avalonia window and drop handler are provided (up to 60s).
        _xdndReady.Wait(TimeSpan.FromSeconds(60));
        for (int i = 0; i < 200 && (_avaloniaXWin == IntPtr.Zero || _onFileDrop == null); i++)
            Thread.Sleep(100);

        IntPtr avWin = _avaloniaXWin;
        if (avWin == IntPtr.Zero || _onFileDrop == null) { Log("XDND: missing window or handler"); return; }

        IntPtr dpy = XOpenDisplay(IntPtr.Zero);
        if (dpy == IntPtr.Zero) { Log("XDND: XOpenDisplay failed"); return; }
        XSetErrorHandler(_suppressErrors);

        IntPtr root  = XDefaultRootWindow(dpy);
        IntPtr proxy = XCreateSimpleWindow(dpy, root, 0, 0, 1, 1, 0, 0, 0);
        Log($"XDND: proxy={proxy:X} avaloniaWin={avWin:X}");

        // Intern XDND atoms.
        IntPtr A(string n) => XInternAtom(dpy, n, false);
        IntPtr XdndAware      = A("XdndAware");
        IntPtr XdndProxy      = A("XdndProxy");
        IntPtr XdndEnter      = A("XdndEnter");
        IntPtr XdndPosition   = A("XdndPosition");
        IntPtr XdndStatus     = A("XdndStatus");
        IntPtr XdndLeave      = A("XdndLeave");
        IntPtr XdndDrop       = A("XdndDrop");
        IntPtr XdndFinished   = A("XdndFinished");
        IntPtr XdndSelection  = A("XdndSelection");
        IntPtr XdndActionCopy = A("XdndActionCopy");
        IntPtr TextUriList    = A("text/uri-list");
        IntPtr AtomAtom       = A("ATOM");
        IntPtr AtomWindow     = A("WINDOW");

        // Advertise XDND version 5 on both the proxy and the Avalonia window.
        // Set XdndProxy on the Avalonia window → proxy so file managers redirect there.
        XdndSetLong(dpy, proxy, XdndAware,  AtomAtom,   5);
        XdndSetLong(dpy, avWin, XdndAware,  AtomAtom,   5);
        XdndSetLong(dpy, avWin, XdndProxy,  AtomWindow, proxy.ToInt64());
        XdndSetLong(dpy, proxy, XdndProxy,  AtomWindow, proxy.ToInt64()); // some impls require self-ref
        XFlush(dpy);
        Log("XDND: setup done");

        IntPtr evBuf = Marshal.AllocHGlobal(XEventSize);
        IntPtr src   = IntPtr.Zero;  // XDND source window
        try
        {
            // Run for the lifetime of the app — this is a background thread so it is
            // killed automatically when the process exits.  Do NOT reuse _running here:
            // that flag is only set true by Ensure() (when a video plays) so it would
            // be false on an empty pane and cause the loop to exit immediately.
            while (true)
            {
                XNextEventRaw(dpy, evBuf);
                int evtype = Marshal.ReadInt32(evBuf, 0);

                if (evtype == ClientMessage)
                {
                    // XClientMessageEvent (64-bit): window@32, message_type@40, format@48, data.l[0..4]@56..88
                    IntPtr msgType = Marshal.ReadIntPtr(evBuf, 40);
                    long   l0      = Marshal.ReadInt64 (evBuf, 56);

                    if (msgType == XdndEnter)
                    {
                        src = new IntPtr(l0);
                        Log($"XDND: Enter from {src:X}");
                    }
                    else if (msgType == XdndPosition)
                    {
                        src = new IntPtr(l0);
                        long coords = Marshal.ReadInt64(evBuf, 72); // data.l[2] = (x<<16)|y
                        _xdndX = (int)((uint)(coords >> 16));
                        _xdndY = (int)((uint)(coords & 0xFFFF));
                        XdndHighlight(PaneIdAt(_xdndX, _xdndY));
                        // data.l[0] must echo the UNPROXIED target (the Avalonia window):
                        // GDK matches it against drop_xid = the original window, not the proxy.
                        XdndSendStatus(dpy, evBuf, src, avWin, XdndStatus, XdndActionCopy);
                    }
                    else if (msgType == XdndLeave)
                    {
                        src = IntPtr.Zero;
                        XdndHighlight(-1);
                    }
                    else if (msgType == XdndDrop)
                    {
                        src  = new IntPtr(l0);
                        ulong t = (ulong)Marshal.ReadInt64(evBuf, 72); // data.l[2] = timestamp
                        XConvertSelection(dpy, XdndSelection, TextUriList, XdndSelection, proxy, t);
                        XFlush(dpy);
                    }
                }
                else if (evtype == SelectionNotify)
                {
                    // XSelectionEvent (64-bit): property@56
                    IntPtr   prop  = Marshal.ReadIntPtr(evBuf, 56);
                    string[] paths = Array.Empty<string>();

                    if (prop != IntPtr.Zero)
                    {
                        XGetWindowProperty(dpy, proxy, XdndSelection, 0, 65536, true,
                            IntPtr.Zero, out _, out _, out long nItems, out _, out IntPtr pData);
                        if (pData != IntPtr.Zero)
                        {
                            if (nItems > 0)
                            {
                                string raw = Marshal.PtrToStringAnsi(pData, (int)nItems) ?? "";
                                paths = XdndParseUriList(raw);
                            }
                            XFree(pData);
                        }
                    }

                    if (src != IntPtr.Zero)
                        XdndSendFinished(dpy, evBuf, src, avWin, XdndFinished, XdndActionCopy, paths.Length > 0);
                    src = IntPtr.Zero;
                    XdndHighlight(-1);

                    if (paths.Length > 0)
                    {
                        int paneId = PaneIdAt(_xdndX, _xdndY);
                        string joined = string.Join("\n", paths);
                        Log($"XDND: drop {paths.Length} files at ({_xdndX},{_xdndY}) pane={paneId}");
                        try { _onFileDrop?.Invoke(joined, paneId); } catch { }
                    }
                }
            }
        }
        finally
        {
            Marshal.FreeHGlobal(evBuf);
            if (proxy != IntPtr.Zero) XDestroyWindow(dpy, proxy);
            XCloseDisplay(dpy);
        }
    }

    static void XdndSetLong(IntPtr dpy, IntPtr w, IntPtr prop, IntPtr type, long value)
    {
        var arr = new long[] { value };
        var h   = GCHandle.Alloc(arr, GCHandleType.Pinned);
        try { XChangeProperty(dpy, w, prop, type, 32, PropModeReplace, h.AddrOfPinnedObject(), 1); }
        finally { h.Free(); }
    }

    // XdndStatus: inform the source we accept a Copy action.
    // ClientMessage layout: window(32)=src, message_type(40)=XdndStatus, format(48)=32,
    //   data.l[0](56)=target, data.l[1](64)=1(accept), data.l[4](88)=XdndActionCopy.
    // target must be the UNPROXIED window (the one carrying XdndProxy), not the proxy:
    // GDK's gdk_drag_context_find matches data.l[0] against drop_xid = the original window,
    // and silently drops the message otherwise, stalling the source in MOTION_WAIT.
    static void XdndSendStatus(IntPtr dpy, IntPtr evBuf,
        IntPtr src, IntPtr target, IntPtr XdndStatus, IntPtr XdndActionCopy)
    {
        byte[] ev = new byte[XEventSize];
        XdndWriteInt (ev,  0, ClientMessage);
        XdndWritePtr (ev, 32, src);
        XdndWritePtr (ev, 40, XdndStatus);
        XdndWriteInt (ev, 48, 32);
        XdndWriteLong(ev, 56, target.ToInt64());     // data.l[0] = unproxied target window
        XdndWriteLong(ev, 64, 1L);                   // data.l[1] = accept
        XdndWriteLong(ev, 88, XdndActionCopy.ToInt64()); // data.l[4] = action
        XdndSend(dpy, src, ev);
    }

    // XdndFinished: acknowledge the drop. Same data.l[0] rule as XdndStatus.
    static void XdndSendFinished(IntPtr dpy, IntPtr evBuf,
        IntPtr src, IntPtr target, IntPtr XdndFinished, IntPtr XdndActionCopy, bool success)
    {
        byte[] ev = new byte[XEventSize];
        XdndWriteInt (ev,  0, ClientMessage);
        XdndWritePtr (ev, 32, src);
        XdndWritePtr (ev, 40, XdndFinished);
        XdndWriteInt (ev, 48, 32);
        XdndWriteLong(ev, 56, target.ToInt64());
        XdndWriteLong(ev, 64, success ? 1L : 0L);
        XdndWriteLong(ev, 72, success ? XdndActionCopy.ToInt64() : 0L);
        XdndSend(dpy, src, ev);
    }

    static void XdndSend(IntPtr dpy, IntPtr dst, byte[] ev)
    {
        var h = GCHandle.Alloc(ev, GCHandleType.Pinned);
        try { XSendEvent(dpy, dst, false, 0, h.AddrOfPinnedObject()); XFlush(dpy); }
        finally { h.Free(); }
    }

    static void XdndWriteInt (byte[] b, int o, int v)    => BitConverter.TryWriteBytes(b.AsSpan(o), v);
    static void XdndWriteLong(byte[] b, int o, long v)   => BitConverter.TryWriteBytes(b.AsSpan(o), v);
    static void XdndWritePtr (byte[] b, int o, IntPtr v) => BitConverter.TryWriteBytes(b.AsSpan(o), v.ToInt64());

    static string[] XdndParseUriList(string raw)
    {
        var paths = new List<string>();
        foreach (var line in raw.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries))
        {
            if (line.StartsWith('#')) continue;
            try
            {
                var uri = new Uri(line.Trim());
                if (uri.IsFile && uri.IsLoopback) paths.Add(uri.LocalPath);
            }
            catch { }
        }
        return paths.ToArray();
    }

    static void HandleEvent(IntPtr dpy, IntPtr root, int evtype, int detail, int x, int y)
    {
        bool isPress   = evtype == XI_RawButtonPress;
        bool isRelease = evtype == XI_RawButtonRelease;
        bool isMotion  = evtype == XI_RawMotion;

        // Mouse movement over the video → wake from idle-hide (150ms throttle)
        if (isMotion && _onActivity != null)
        {
            long now = Environment.TickCount64;
            if (now - _lastMove >= 150)
            {
                bool over = false;
                lock (_lock)
                {
                    foreach (var t in _targets)
                    {
                        var (l, top, r, b) = GetWindowScreenRect(dpy, root, t.XWindow);
                        if (r > l && x >= l && x < r && y >= top && y < b) { over = true; break; }
                    }
                }
                if (over) { _lastMove = now; try { _onActivity(); } catch { } }
            }
        }

        // Pane drag&drop: track left-press → move(threshold) → release against pane rectangles
        if (_onDrop != null && (isPress || isMotion || isRelease))
        {
            if (isPress && detail == Button1)
            {
                int id = PaneIdAt(x, y);
                _down = id >= 0; _fromId = id; _downX = x; _downY = y; _dragging = false; _overId = -1;
            }
            else if (isMotion && _down)
            {
                if (!_dragging && (Math.Abs(x - _downX) > DragThreshold || Math.Abs(y - _downY) > DragThreshold))
                    _dragging = true;
                if (_dragging)
                {
                    int id = PaneIdAt(x, y);
                    if (id != _overId) { _overId = id; try { _onDragOver?.Invoke(id); } catch { } }
                }
            }
            else if (isRelease && detail == Button1 && _down)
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

        // Click callbacks: left (Button1) and right (Button3)
        if (isPress && (detail == Button1 || detail == Button3))
        {
            Target? hit = null; int hl = 0, ht = 0;
            lock (_lock)
            {
                foreach (var t in _targets)
                {
                    var (l, top, r, b) = GetWindowScreenRect(dpy, root, t.XWindow);
                    if (r > l && x >= l && x < r && y >= top && y < b) { hit = t; hl = l; ht = top; break; }
                }
            }
            if (hit != null)
            {
                long now = Environment.TickCount64;
                if (now - _lastFire >= 120)
                {
                    _lastFire = now;
                    LastX = x - hl; LastY = y - ht;
                    try { (detail == Button3 ? hit.OnRight : hit.OnLeft)?.Invoke(); } catch { }
                }
            }
        }
    }

    // ── Keyboard hook ─────────────────────────────────────────────────────────
    static void HandleKey(IntPtr dpy, IntPtr root, int keycode)
    {
        if (_onKey == null) return;
        if (!FocusIsOurs(dpy)) return;   // only when the main Avalonia window is focused

        // Unshifted keysym (group 0, level 0) so Shift+b still resolves to base "B";
        // the Shift/Control/Alt prefix comes from the live modifier mask instead.
        IntPtr ks = XkbKeycodeToKeysym(dpy, keycode, 0, 0);
        string? name = KeysymToAvalonia((ulong)ks.ToInt64());
        if (name == null) return;        // modifier-only key or unmapped

        XQueryPointer(dpy, root, out _, out _, out _, out _, out _, out _, out uint mask);
        string prefix = "";
        if ((mask & ControlMask) != 0) prefix += "Control+";
        if ((mask & ShiftMask)   != 0) prefix += "Shift+";
        if ((mask & Mod1Mask)    != 0) prefix += "Alt+";
        try { _onKey(prefix + name); } catch { }
    }

    // True while the X11 input focus is the Avalonia main window (or a descendant of it),
    // so keystrokes into other apps / separate dialog windows are not hijacked.
    static bool FocusIsOurs(IntPtr dpy)
    {
        IntPtr av = _avaloniaXWin;
        if (av == IntPtr.Zero) return false;
        if (XGetInputFocus(dpy, out IntPtr focus, out _) == 0) return false;
        for (IntPtr w = focus; w != IntPtr.Zero; )
        {
            if (w == av) return true;
            if (XQueryTree(dpy, w, out _, out IntPtr parent, out IntPtr children, out _) == 0) break;
            if (children != IntPtr.Zero) XFree(children);
            if (parent == w || parent == IntPtr.Zero) break;
            w = parent;
        }
        return false;
    }

    // Map an X11 keysym to the Avalonia Key.ToString() name the Lisp keymap expects.
    // Returns null for keys playa never binds (incl. bare modifiers), which are ignored.
    static string? KeysymToAvalonia(ulong ks)
    {
        if (ks >= 'a' && ks <= 'z') return ((char)(ks - 32)).ToString();  // "A".."Z"
        if (ks >= 'A' && ks <= 'Z') return ((char)ks).ToString();
        if (ks >= '0' && ks <= '9') return "D" + (char)ks;                // "D0".."D9"
        if (ks >= 0xffb0 && ks <= 0xffb9) return "NumPad" + (char)('0' + (ks - 0xffb0));
        switch (ks)
        {
            case 0x20:   return "Space";
            case 0xff0d: return "Return";
            case 0xff8d: return "Return";   // KP_Enter
            case 0xff1b: return "Escape";
            case 0xff09: return "Tab";
            case 0xffff: return "Delete";
            case 0xff08: return "Back";
            case 0xff51: return "Left";
            case 0xff52: return "Up";
            case 0xff53: return "Right";
            case 0xff54: return "Down";
            default:     return null;
        }
    }
}
