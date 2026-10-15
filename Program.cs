// player — a video/music player built on dotcl + Avalonia + LibVLCSharp.
//
// This file only handles startup: preload the Avalonia / LibVLCSharp assemblies →
// load the dotcl manifest → RUN-PLAYA. The UI/logic lives in src/*.lisp.
using System;
using System.IO;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Themes.Fluent;
using DotCL;

namespace Playa;

internal static class Program
{
    [STAThread]
    private static void Main()
    {
        try
        {
            // Single-instance handling (Windows): if the main process is already running,
            // send the file paths to the existing process and exit immediately (= don't open a new window).
            var args = Environment.GetCommandLineArgs();
            var files = args.Length > 1 ? args[1..] : Array.Empty<string>();
            if (OperatingSystem.IsWindows() && !SingleInstance.TryAcquire(files))
                return; // Secondary: already sent. Avalonia is not started.

            // Load the required assemblies into the AppDomain before dotcl resolves the types.
            _ = typeof(Avalonia.Application).Assembly;
            _ = typeof(Avalonia.Controls.Window).Assembly;
            _ = typeof(Avalonia.AppBuilderDesktopExtensions).Assembly; // Avalonia.Desktop
            _ = typeof(Avalonia.Themes.Fluent.FluentTheme).Assembly;
            _ = typeof(LibVLCSharp.Shared.LibVLC).Assembly;            // LibVLCSharp.Shared
            _ = typeof(LibVLCSharp.Avalonia.VideoView).Assembly;       // LibVLCSharp.Avalonia

            DotclHost.Initialize();
            // Load the build-time artifacts of precompiling player.asd (dotcl.core + the fasl files) in manifest order.
            var manifest = Path.Combine(AppContext.BaseDirectory, "dotcl-fasl", "dotcl-deps.txt");
            DotclHost.LoadFromManifest(manifest);

            // Smoke test for CI: loading the manifest above evaluates every top-level form in the
            // fasl, which is where a broken load order shows up (a defparameter that takes #'f by
            // value before f is defined compiles fine and only fails here). Getting this far proves
            // that, and unlike starting the UI it needs no desktop session -- a CI runner cannot
            // create the VideoView's native control host.
            if (!string.IsNullOrEmpty(Environment.GetEnvironmentVariable("PLAYA_LOAD_ONLY")))
            {
                Console.WriteLine("playa: fasl loaded (PLAYA_LOAD_ONLY), not starting the UI");
                return;
            }

            // Pass the first argument (optional: a file to open at startup). run-player blocks until the window is closed.
            object? target = files.Length > 0 ? files[0] : null;
            DotclHost.Call("PLAYA:RUN-PLAYA", target);
        }
        catch (Exception ex)
        {
            try
            {
                var log = Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "playa-boot.log");
                File.WriteAllText(log, ex.ToString());
            }
            catch { }
            Console.Error.WriteLine(ex);
            throw;
        }
    }
}
