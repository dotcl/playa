// NativeVideoInput.cs — Windows-only: capture mouse input over the video (the native HWND).
//
// VideoView passes MediaPlayer.Hwnd to libvlc, and libvlc creates child windows inside it such as
// "VLC video main" / "VLC video output". Clicks are absorbed by those child windows at the Win32 level
// and never reach Avalonia. Subclassing the child windows (SetWindowLongPtr) + WM_PARENTNOTIFY was also
// tried, but it was unstable for the black bars (clicking video main directly): the child window thread
// does not pump posted messages, and the parent is sometimes NOPARENTNOTIFY.
//
// So this was switched to **WH_MOUSE_LL (a low-level mouse hook)**. It receives all mouse input by
// coordinates before window delivery, determines which pane's video host window (root) rectangle the
// point falls in, and calls that pane's callback. It depends on nothing about the child-window structure,
// threads, or NOPARENTNOTIFY, so the black bars work reliably too. Strictly Windows-only.
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;

namespace Playa;

public static class NativeVideoInput
{
    const int WH_MOUSE_LL = 14;
    const uint WM_MOUSEMOVE   = 0x0200;
    const uint WM_LBUTTONDOWN = 0x0201;
    const uint WM_LBUTTONUP   = 0x0202;
    const uint WM_RBUTTONDOWN = 0x0204;
    const uint WM_RBUTTONUP   = 0x0205;

    delegate IntPtr LowLevelMouseProc(int nCode, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll", SetLastError = true)]
    static extern IntPtr SetWindowsHookEx(int idHook, LowLevelMouseProc proc, IntPtr hMod, uint threadId);
    [DllImport("user32.dll")]
    static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);
    [DllImport("kernel32.dll")]
    static extern IntPtr GetModuleHandle(string? name);
    [DllImport("user32.dll")]
    static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")]
    static extern IntPtr WindowFromPoint(POINT p);
    [DllImport("user32.dll")]
    static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);

    [StructLayout(LayoutKind.Sequential)] struct POINT { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)]
    struct MSLLHOOKSTRUCT { public POINT pt; public uint mouseData; public uint flags; public uint time; public UIntPtr dwExtraInfo; }

    sealed class Target { public IntPtr Root; public Action? OnLeft; public Action? OnRight; }

    static readonly List<Target> _targets = new();
    static readonly object _lock = new();
    static IntPtr _hook;
    static LowLevelMouseProc _proc = null!;   // Prevent GC
    static long _lastFire;
    static long _lastMove;
    static Action? _onActivity;               // Mouse movement over the video = user activity (to wake from idle-hide)

    // The hook is global, so a point inside a pane's rectangle may belong to another app's window stacked
    // on top of playa (e.g. Explorer while dragging a file out of it). Only act when the window actually
    // under the cursor is ours; libvlc's video windows live in this process too.
    static readonly uint _pid = (uint)Environment.ProcessId;
    static bool OwnsPoint(POINT pt)
    {
        var h = WindowFromPoint(pt);
        return h != IntPtr.Zero && GetWindowThreadProcessId(h, out var pid) != 0 && pid == _pid;
    }

    // Handler that reports mouse movement over the video (native child window) as activity. The Lisp side must post to the UI thread.
    public static void SetActivityHandler(Action h) => _onActivity = h;

    // --- Pane drag&drop (swap by dragging the pane body) -------------------------------------------
    // The low-level hook sees every mouse event by screen coordinate (even over the native video
    // surfaces that swallow Avalonia input), so we resolve which pane a point is in via rectangles
    // pushed from the Lisp side. This makes dragging a *playing* pane onto another work reliably.
    public static int DragThreshold = 6;      // physical px before a press becomes a drag
    sealed class PRect { public int Id, L, T, R, B; }
    static List<PRect> _paneRects = new();
    static List<PRect> _paneRectsTmp = new();
    static Action<int>? _onDragOver;          // (paneIndex | -1) while dragging — for highlighting the drop target
    static Action<int, int>? _onDrop;         // (fromIndex, toIndex) on release over a different pane
    static bool _down;
    static int _downX, _downY, _fromId = -1, _overId = -1;
    static bool _dragging;

    public static void SetDragHandlers(Action<int> onOver, Action<int, int> onDrop)
    { _onDragOver = onOver; _onDrop = onDrop; }

    // Pane rectangles are refreshed in bulk: BeginPaneRects -> AddPaneRect* -> CommitPaneRects.
    public static void BeginPaneRects() => _paneRectsTmp = new();
    public static void AddPaneRect(int id, int l, int t, int r, int b)
        => _paneRectsTmp.Add(new PRect { Id = id, L = l, T = t, R = r, B = b });
    public static void CommitPaneRects() { lock (_lock) { _paneRects = _paneRectsTmp; } }

    static int PaneIdAt(int x, int y)
    {
        lock (_lock)
            foreach (var p in _paneRects)
                if (x >= p.L && x < p.R && y >= p.T && y < p.B) return p.Id;
        return -1;
    }

    // Record the click position as a physical-px offset from the top-left of the video host window (root) (Lisp uses it for menu placement).
    static bool _debug = Environment.GetEnvironmentVariable("PLAYA_DEBUG") is { Length: > 0 };
    public static int LastX;
    public static int LastY;

    static void Log(string m)
    {
        if (!_debug) return;
        try { File.AppendAllText(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "playa-error.log"), "[native] " + m + "\n"); }
        catch { }
    }

    // Register/update a pane's video host window (= MediaPlayer.Hwnd) and its callbacks. Idempotent (safe to call every tick).
    // The first call installs the low-level mouse hook (it runs on the message loop of the calling thread = the UI thread).
    public static void Ensure(IntPtr root, Action onLeft, Action onRight)
    {
        if (root == IntPtr.Zero) return;
        lock (_lock)
        {
            var t = _targets.Find(x => x.Root == root);
            if (t == null) _targets.Add(new Target { Root = root, OnLeft = onLeft, OnRight = onRight });
            else { t.OnLeft = onLeft; t.OnRight = onRight; }
            if (_hook == IntPtr.Zero)
            {
                _proc = HookProc;
                _hook = SetWindowsHookEx(WH_MOUSE_LL, _proc, GetModuleHandle(null), 0);
                Log($"LL hook installed {_hook:X}");
            }
        }
    }

    static IntPtr HookProc(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode >= 0)
        {
            uint msg = (uint)wParam;
            // Mouse movement over the video → activity notification (150ms throttle, only within a registered pane's rectangle).
            // Non-video areas are picked up by Avalonia's PointerMoved, so this covers the video where native child windows eat the input.
            if (msg == WM_MOUSEMOVE && _onActivity != null)
            {
                long now = Environment.TickCount64;
                if (now - _lastMove >= 150)
                {
                    var mm = Marshal.PtrToStructure<MSLLHOOKSTRUCT>(lParam);
                    int mx = mm.pt.X, my = mm.pt.Y;
                    bool over = false;
                    lock (_lock)
                    {
                        foreach (var t in _targets)
                            if (GetWindowRect(t.Root, out var r) && mx >= r.Left && mx < r.Right && my >= r.Top && my < r.Bottom)
                            { over = true; break; }
                    }
                    if (over && OwnsPoint(mm.pt)) { _lastMove = now; try { _onActivity(); } catch { } }
                }
            }
            // Pane drag&drop: track press -> move(threshold) -> release against pushed pane rectangles.
            if (_onDrop != null && (msg == WM_LBUTTONDOWN || msg == WM_MOUSEMOVE || msg == WM_LBUTTONUP))
            {
                var dm = Marshal.PtrToStructure<MSLLHOOKSTRUCT>(lParam);
                int x = dm.pt.X, y = dm.pt.Y;
                if (msg == WM_LBUTTONDOWN)
                {
                    int id = OwnsPoint(dm.pt) ? PaneIdAt(x, y) : -1;
                    _down = id >= 0; _fromId = id; _downX = x; _downY = y; _dragging = false; _overId = -1;
                }
                else if (msg == WM_MOUSEMOVE && _down)
                {
                    if (!_dragging && (Math.Abs(x - _downX) > DragThreshold || Math.Abs(y - _downY) > DragThreshold))
                        _dragging = true;
                    if (_dragging)
                    {
                        int id = PaneIdAt(x, y);
                        if (id != _overId) { _overId = id; try { _onDragOver?.Invoke(id); } catch { } }
                    }
                }
                else if (msg == WM_LBUTTONUP && _down)
                {
                    bool wasDrag = _dragging; int from = _fromId, to = OwnsPoint(dm.pt) ? PaneIdAt(x, y) : -1;
                    _down = false; _dragging = false; _fromId = -1; _overId = -1;
                    if (wasDrag)
                    {
                        try { _onDragOver?.Invoke(-1); } catch { }
                        if (from >= 0 && to >= 0 && to != from) { try { _onDrop?.Invoke(from, to); } catch { } }
                    }
                }
            }
            if (msg == WM_LBUTTONDOWN || msg == WM_RBUTTONDOWN || msg == WM_RBUTTONUP)
            {
                var ms = Marshal.PtrToStructure<MSLLHOOKSTRUCT>(lParam);
                int x = ms.pt.X, y = ms.pt.Y;
                Target? hit = null; RECT hr = default;
                if (OwnsPoint(ms.pt))
                lock (_lock)
                {
                    foreach (var t in _targets)
                        if (GetWindowRect(t.Root, out var r) && x >= r.Left && x < r.Right && y >= r.Top && y < r.Bottom)
                        { hit = t; hr = r; break; }
                }
                if (hit != null)
                {
                    if (msg == WM_RBUTTONUP) return (IntPtr)1;   // For right-click, don't pass the up to libvlc either (handled on down)
                    long now = Environment.TickCount64;
                    if (now - _lastFire >= 120)                  // Prevent multiple firing
                    {
                        _lastFire = now;
                        LastX = x - hr.Left; LastY = y - hr.Top;
                        try { (msg == WM_RBUTTONDOWN ? hit.OnRight : hit.OnLeft)?.Invoke(); } catch { }
                    }
                    if (msg == WM_RBUTTONDOWN) return (IntPtr)1; // Capture right-click exclusively for the menu
                }
            }
        }
        return CallNextHookEx(_hook, nCode, wParam, lParam);
    }
}
