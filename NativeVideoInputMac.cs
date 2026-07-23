// NativeVideoInputMac.cs — small macOS helpers.
//
// playa originally captured mouse/keyboard over the libvlc video surface with a CGEventTap here
// (the macOS analog of Windows' WH_MOUSE_LL and Linux' XI2), mirroring the other platforms. It
// turned out to be unnecessary: unlike Linux' X11 video surface, the libvlc NSView does NOT
// swallow Avalonia input, so KeyDown / PointerPressed / ContextRequested all fire normally over
// the video. macOS input is therefore handled entirely in Avalonia (see %on-key and the pane
// pointer handlers), which also avoids the Accessibility permission a CGEventTap would require.
//
// What remains is only what Avalonia can't do from managed code:
//   • SetEnv — write VLC_PLUGIN_PATH into the C runtime's environ (see below).
//   • IsMacAvailable — the OS predicate the Lisp side keys macOS branches on.
using System;
using System.Runtime.InteropServices;

namespace Playa;

public static class NativeVideoInputMac
{
    public static bool IsMacAvailable() => OperatingSystem.IsMacOS();

    // .NET's Environment.SetEnvironmentVariable writes to a managed copy that does NOT reach the C
    // runtime's `environ`, so libvlc's getenv("VLC_PLUGIN_PATH") never sees it. Call the real libc
    // setenv so the value lands in `environ` before LibVLC is instantiated (see %ensure-libvlc).
    [DllImport("libc", EntryPoint = "setenv", SetLastError = true)]
    static extern int setenv_native(string name, string value, int overwrite);

    public static void SetEnv(string name, string value)
    {
        try { setenv_native(name, value, 1); } catch { }
    }
}
