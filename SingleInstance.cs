// SingleInstance.cs — Windows single-instance handling (Mutex + Named Pipe).
//
// First instance (primary): acquires the Mutex and runs a resident Named Pipe server.
//   The Lisp side registers an Action<string> via SetHandler → it is called when paths are received.
// Second and later instances (secondary): the Mutex can't be acquired → send the command-line arguments
//   (newline-joined) over the Pipe and exit immediately. Avalonia is not started (= no new window appears).
//
// The receiving handler is called on the Pipe server thread, so the Lisp side must post to the UI thread.
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Pipes;
using System.Threading;

namespace Playa;

internal static class SingleInstance
{
    private const string MutexName = @"Local\playa-single-instance";
    private const string PipeName = "playa-ipc";

    private static Mutex? _mutex;
    private static Action<string>? _handler;
    private static readonly object _lock = new object();
    // Buffer messages that arrive before the handler is registered (a race with primary startup).
    private static readonly List<string> _pending = new List<string>();

    // The path-receiving handler registered from Lisp (one or more newline-joined paths).
    // If any messages were buffered before registration, flush them all here.
    public static void SetHandler(Action<string> handler)
    {
        List<string> flush;
        lock (_lock)
        {
            _handler = handler;
            flush = new List<string>(_pending);
            _pending.Clear();
        }
        foreach (var d in flush) handler(d);
    }

    // Returns true if primary (= this process continues starting up as the main instance).
    // If secondary, sends the arguments to the main instance and returns false (= the caller returns immediately).
    public static bool TryAcquire(string[] paths)
    {
        _mutex = new Mutex(true, MutexName, out bool createdNew);
        if (createdNew)
        {
            StartServer();
            return true;
        }
        TrySend(paths);
        return false;
    }

    private static void StartServer()
    {
        var t = new Thread(ServerLoop) { IsBackground = true, Name = "playa-ipc-server" };
        t.Start();
    }

    private static void ServerLoop()
    {
        while (true)
        {
            try
            {
                using var server = new NamedPipeServerStream(
                    PipeName, PipeDirection.In, 1, PipeTransmissionMode.Byte, PipeOptions.None);
                server.WaitForConnection();
                using var reader = new StreamReader(server);
                string data = reader.ReadToEnd();
                if (!string.IsNullOrWhiteSpace(data))
                {
                    Action<string>? h;
                    lock (_lock)
                    {
                        h = _handler;
                        if (h == null) _pending.Add(data); // Buffer it if still waiting for registration
                    }
                    if (h != null) h(data);
                }
            }
            catch
            {
                // Ignore the failure of a single connection and keep listening.
            }
        }
    }

    private static void TrySend(string[] paths)
    {
        if (paths == null || paths.Length == 0) return;
        try
        {
            using var client = new NamedPipeClientStream(".", PipeName, PipeDirection.Out);
            client.Connect(3000); // Wait a bit for the race with the primary bringing up its Pipe
            using var writer = new StreamWriter(client);
            writer.Write(string.Join("\n", paths));
            writer.Flush();
        }
        catch
        {
            // Do nothing if we can't send (a race such as the primary not being up yet).
        }
    }
}
