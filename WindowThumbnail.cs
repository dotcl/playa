// WindowThumbnail.cs — Windows-only: replace the Alt+Tab / taskbar thumbnail and the Aero-Peek
// preview with a *content-free placeholder* (neutral gradient + app icon) instead of the live
// window, so the video frame never leaks into a preview.
//
// Why a placeholder and not a blurred real frame:
//   * Privacy is the priority. Any approach that sources the actual frame (libvlc TakeSnapshot,
//     Windows.Graphics.Capture, …) puts real pixels in the buffer for an instant; a strong blur is
//     *probably* safe but never zero-risk. A placeholder draws nothing from the content, so there is
//     no leak path at all — and no disk I/O and no per-pane compositing to worry about.
//   * PrintWindow (the obvious cheap capture) returns black for libvlc's hardware video surface
//     anyway, so a real-frame preview would need the heavier WGC path. That "pretty" variant is a
//     possible future opt-in; this file deliberately stays on the safe, cheap placeholder.
//
// Mechanism (unchanged): a window opts into app-supplied previews via two DWM attributes, then DWM
// posts WM_DWMSENDICONICTHUMBNAIL / WM_DWMSENDICONICLIVEPREVIEW whenever it needs an image. We
// subclass the Avalonia top-level HWND (SetWindowLongPtr GWLP_WNDPROC) to answer those two and chain
// everything else to Avalonia's original WndProc. Strictly Windows-only.
//
// Note: this is inherently a Windows feature. macOS Cmd+Tab shows only the app icon (nothing leaks)
// and Mission Control thumbnails have no substitution API; Linux/X11 thumbnails belong to the
// compositor and aren't overridable portably. So there is no cross-platform counterpart here.
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;

namespace Playa;

public static class WindowThumbnail
{
    // --- DWM ---------------------------------------------------------------------------------
    const int DWMWA_FORCE_ICONIC_REPRESENTATION = 7;
    const int DWMWA_HAS_ICONIC_BITMAP           = 10;
    const uint WM_DWMSENDICONICTHUMBNAIL   = 0x0323;
    const uint WM_DWMSENDICONICLIVEPREVIEW = 0x0326;

    [DllImport("dwmapi.dll")]
    static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
    [DllImport("dwmapi.dll")]
    static extern int DwmSetIconicThumbnail(IntPtr hwnd, IntPtr hbmp, uint flags);
    [DllImport("dwmapi.dll")]
    static extern int DwmSetIconicLivePreview(IntPtr hwnd, IntPtr hbmp, IntPtr ptClient, uint flags);
    [DllImport("dwmapi.dll")]
    static extern int DwmInvalidateIconicBitmaps(IntPtr hwnd);

    // --- Win32 window / GDI ------------------------------------------------------------------
    const int GWLP_WNDPROC = -4;
    const uint IMAGE_ICON = 1;
    const uint LR_LOADFROMFILE = 0x00000010;
    const uint DI_NORMAL = 0x0003;
    const uint GRADIENT_FILL_RECT_V = 1;

    delegate IntPtr WndProcDelegate(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll", SetLastError = true)]
    static extern IntPtr SetWindowLongPtrW(IntPtr hwnd, int index, WndProcDelegate newProc);
    [DllImport("user32.dll")]
    static extern IntPtr CallWindowProcW(IntPtr prevProc, IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")]
    static extern bool GetWindowRect(IntPtr hwnd, out RECT r);
    [DllImport("user32.dll")]
    static extern IntPtr GetDC(IntPtr hwnd);
    [DllImport("user32.dll")]
    static extern int ReleaseDC(IntPtr hwnd, IntPtr dc);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr LoadImageW(IntPtr hinst, string name, uint type, int cx, int cy, uint load);
    [DllImport("user32.dll")]
    static extern bool DrawIconEx(IntPtr dc, int x, int y, IntPtr icon, int cx, int cy, uint step, IntPtr brush, uint flags);
    [DllImport("user32.dll")]
    static extern bool DestroyIcon(IntPtr icon);

    [DllImport("gdi32.dll")]
    static extern IntPtr CreateCompatibleDC(IntPtr dc);
    [DllImport("gdi32.dll")]
    static extern bool DeleteDC(IntPtr dc);
    [DllImport("gdi32.dll")]
    static extern IntPtr SelectObject(IntPtr dc, IntPtr obj);
    [DllImport("gdi32.dll")]
    static extern bool DeleteObject(IntPtr obj);
    [DllImport("gdi32.dll")]
    static extern IntPtr CreateDIBSection(IntPtr dc, ref BITMAPINFO bmi, uint usage, out IntPtr bits, IntPtr section, uint offset);
    [DllImport("msimg32.dll")]
    static extern bool GradientFill(IntPtr dc, [In] TRIVERTEX[] vertex, uint nVertex, ref GRADIENT_RECT mesh, uint nMesh, uint mode);

    [StructLayout(LayoutKind.Sequential)] struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] struct TRIVERTEX { public int x, y; public ushort Red, Green, Blue, Alpha; }
    [StructLayout(LayoutKind.Sequential)] struct GRADIENT_RECT { public uint UpperLeft, LowerRight; }
    [StructLayout(LayoutKind.Sequential)]
    struct BITMAPINFOHEADER
    {
        public int biSize, biWidth, biHeight;
        public short biPlanes, biBitCount;
        public int biCompression, biSizeImage, biXPelsPerMeter, biYPelsPerMeter, biClrUsed, biClrImportant;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct BITMAPINFO { public BITMAPINFOHEADER h; public int color0; }

    // --- State ---------------------------------------------------------------------------------
    sealed class Hooked { public IntPtr OldProc; public WndProcDelegate Proc = null!; }  // keep delegate alive
    static readonly Dictionary<IntPtr, Hooked> _hooked = new();
    static readonly object _lock = new();

    static readonly bool _debug = Environment.GetEnvironmentVariable("PLAYA_DEBUG") is { Length: > 0 };
    static void Log(string m)
    {
        if (!_debug) return;
        try { File.AppendAllText(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "playa-error.log"), "[thumb] " + m + "\n"); }
        catch { }
    }

    // Enable placeholder previews for a top-level window HWND (call once, after the window is shown).
    public static void Enable(IntPtr hwnd)
    {
        if (hwnd == IntPtr.Zero) return;
        lock (_lock)
        {
            if (_hooked.ContainsKey(hwnd)) return;
            int on = 1;
            DwmSetWindowAttribute(hwnd, DWMWA_HAS_ICONIC_BITMAP, ref on, sizeof(int));
            DwmSetWindowAttribute(hwnd, DWMWA_FORCE_ICONIC_REPRESENTATION, ref on, sizeof(int));
            var h = new Hooked();
            h.Proc = (w, m, wp, lp) => WndProc(w, m, wp, lp);   // instance keeps a strong ref
            h.OldProc = SetWindowLongPtrW(hwnd, GWLP_WNDPROC, h.Proc);
            _hooked[hwnd] = h;
            Log($"enabled {hwnd:X} old={h.OldProc:X}");
        }
    }

    // Tell DWM to drop its cached bitmaps (e.g. after a DPI/size change so aspect is recomputed).
    public static void Invalidate(IntPtr hwnd)
    {
        if (hwnd != IntPtr.Zero) DwmInvalidateIconicBitmaps(hwnd);
    }

    static IntPtr WndProc(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam)
    {
        IntPtr old;
        lock (_lock) old = _hooked.TryGetValue(hwnd, out var h) ? h.OldProc : IntPtr.Zero;

        if (msg == WM_DWMSENDICONICTHUMBNAIL)
        {
            // lParam packs the max size DWM will accept: LOWORD = width, HIWORD = height.
            int maxW = (int)((long)lParam & 0xFFFF);
            int maxH = (int)(((long)lParam >> 16) & 0xFFFF);
            try
            {
                var (tw, th) = FitToWindow(hwnd, maxW, maxH);
                if (tw > 0 && th > 0)
                {
                    IntPtr bmp = RenderPlaceholder(tw, th);
                    if (bmp != IntPtr.Zero) { DwmSetIconicThumbnail(hwnd, bmp, 0); DeleteObject(bmp); }
                }
            }
            catch (Exception e) { Log("thumb " + e.Message); }
            return IntPtr.Zero;
        }
        if (msg == WM_DWMSENDICONICLIVEPREVIEW)
        {
            try
            {
                if (GetWindowRect(hwnd, out var r))
                {
                    int sw = r.Right - r.Left, sh = r.Bottom - r.Top;
                    // Cap the peek image so a maximized 4K window doesn't allocate an enormous DIB.
                    double s = Math.Min(1.0, 1600.0 / Math.Max(Math.Max(sw, sh), 1));
                    int pw = Math.Max(1, (int)(sw * s)), ph = Math.Max(1, (int)(sh * s));
                    IntPtr bmp = RenderPlaceholder(pw, ph);
                    if (bmp != IntPtr.Zero) { DwmSetIconicLivePreview(hwnd, bmp, IntPtr.Zero, 0); DeleteObject(bmp); }
                }
            }
            catch (Exception e) { Log("preview " + e.Message); }
            return IntPtr.Zero;
        }

        return old != IntPtr.Zero ? CallWindowProcW(old, hwnd, msg, wParam, lParam) : IntPtr.Zero;
    }

    // Fit the window's aspect ratio into a (maxW, maxH) box so the placeholder isn't stretched.
    static (int, int) FitToWindow(IntPtr hwnd, int maxW, int maxH)
    {
        if (maxW <= 0 || maxH <= 0 || !GetWindowRect(hwnd, out var r)) return (0, 0);
        int sw = r.Right - r.Left, sh = r.Bottom - r.Top;
        if (sw <= 0 || sh <= 0) return (maxW, maxH);
        double s = Math.Min((double)maxW / sw, (double)maxH / sh);
        return (Math.Max(1, (int)(sw * s)), Math.Max(1, (int)(sh * s)));
    }

    // Draw a content-free placeholder into a 32bpp top-down DIB (HBITMAP) of size outW x outH:
    // a neutral vertical gradient with the app icon centered. No window pixels are read.
    // Caller owns the result and must DeleteObject it after handing it to DWM.
    static IntPtr RenderPlaceholder(int outW, int outH)
    {
        if (outW <= 0 || outH <= 0) return IntPtr.Zero;
        IntPtr screen = GetDC(IntPtr.Zero);
        IntPtr dc = CreateCompatibleDC(screen);
        IntPtr bmp = CreateDib(dc, outW, outH, out IntPtr bits);
        IntPtr old = SelectObject(dc, bmp);
        try
        {
            // Vertical charcoal gradient (top #2b2b30 → bottom #151518). Channels are 16-bit (v<<8).
            var v = new TRIVERTEX[2];
            v[0] = Vertex(0, 0, 0x2b, 0x2b, 0x30);
            v[1] = Vertex(outW, outH, 0x15, 0x15, 0x18);
            var gr = new GRADIENT_RECT { UpperLeft = 0, LowerRight = 1 };
            GradientFill(dc, v, 2, ref gr, 1, GRADIENT_FILL_RECT_V);

            // App icon centered (its own alpha blends onto the gradient). Reliably copied to output.
            int isz = Math.Max(16, (int)(Math.Min(outW, outH) * 0.42));
            string ico = Path.Combine(AppContext.BaseDirectory, "playa.ico");
            IntPtr hicon = LoadImageW(IntPtr.Zero, ico, IMAGE_ICON, isz, isz, LR_LOADFROMFILE);
            if (hicon != IntPtr.Zero)
            {
                DrawIconEx(dc, (outW - isz) / 2, (outH - isz) / 2, hicon, isz, isz, 0, IntPtr.Zero, DI_NORMAL);
                DestroyIcon(hicon);
            }
        }
        finally
        {
            SelectObject(dc, old);
            DeleteDC(dc);
            ReleaseDC(IntPtr.Zero, screen);
        }
        ForceOpaque(bits, outW * outH);   // GDI leaves alpha=0 → DWM would drop the bitmap as transparent
        return bmp;
    }

    static TRIVERTEX Vertex(int x, int y, int r, int g, int b)
        => new TRIVERTEX { x = x, y = y, Red = (ushort)(r << 8), Green = (ushort)(g << 8), Blue = (ushort)(b << 8), Alpha = 0xFFFF };

    static void ForceOpaque(IntPtr bits, int pixels)
    {
        int n = pixels * 4;
        var buf = new byte[n];
        Marshal.Copy(bits, buf, 0, n);
        for (int i = 3; i < n; i += 4) buf[i] = 255;
        Marshal.Copy(buf, 0, bits, n);
    }

    static IntPtr CreateDib(IntPtr dc, int w, int h, out IntPtr bits)
    {
        var bmi = new BITMAPINFO();
        bmi.h.biSize = Marshal.SizeOf<BITMAPINFOHEADER>();
        bmi.h.biWidth = w;
        bmi.h.biHeight = -h;          // negative = top-down (rows in natural order)
        bmi.h.biPlanes = 1;
        bmi.h.biBitCount = 32;
        bmi.h.biCompression = 0;      // BI_RGB
        return CreateDIBSection(dc, ref bmi, 0 /*DIB_RGB_COLORS*/, out bits, IntPtr.Zero, 0);
    }
}
