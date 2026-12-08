using System;
using System.Diagnostics;
using System.IO;
using System.Net.Sockets;
using System.Runtime;
using System.Text.Json;
using System.Threading;

// Loaded only by the optional profiling run through DOTNET_STARTUP_HOOKS.
internal static class StartupHook
{
    public static void Initialize()
    {
        if (!OperatingSystem.IsLinux()) throw new PlatformNotSupportedException("Linux replay tool");
        string path = Path.Combine("/tmp", $"nethermind-expb-{Environment.ProcessId}.sock");
        Socket listener = new(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
        listener.Bind(new UnixDomainSocketEndPoint(path));
        File.SetUnixFileMode(path, UnixFileMode.UserRead | UnixFileMode.UserWrite);
        listener.Listen(1);
        new Thread(() => Serve(listener)) { IsBackground = true, Name = "EXPB runtime stats" }.Start();
        AppDomain.CurrentDomain.ProcessExit += (_, _) => File.Delete(path);
    }

    private static void Serve(Socket listener)
    {
        while (true)
        {
            using Socket socket = listener.Accept();
            using NetworkStream stream = new(socket);
            try
            {
                // Capture before serializing: first-use JSON work belongs outside measured replay.
                long stamp = Stopwatch.GetTimestamp();
                TimeSpan compilation = JitInfo.GetCompilationTime();
                long methods = JitInfo.GetCompiledMethodCount();
                long ilBytes = JitInfo.GetCompiledILBytes();
                TimeSpan pause = GC.GetTotalPauseDuration();
                long allocated = GC.GetTotalAllocatedBytes();
                GCMemoryInfo lastCollection = GC.GetGCMemoryInfo();
                long completed = ThreadPool.CompletedWorkItemCount;
                var values = new {
                    pid = Environment.ProcessId, timestamp = stamp, frequency = Stopwatch.Frequency,
                    jitCompilationTicks100ns = compilation.Ticks, jitCompiledMethods = methods, jitIlBytes = ilBytes,
                    gcPauseTicks100ns = pause.Ticks, gcAllocatedBytes = allocated,
                    gcGen0Collections = GC.CollectionCount(0), gcGen1Collections = GC.CollectionCount(1),
                    gcGen2Collections = GC.CollectionCount(2), managedHeapBytes = GC.GetTotalMemory(false),
                    lastCompletedGcIndex = lastCollection.Index, lastCompletedGcGeneration = lastCollection.Generation,
                    lastGcPause1Ticks100ns = lastCollection.PauseDurations[0].Ticks,
                    lastGcPause2Ticks100ns = lastCollection.PauseDurations[1].Ticks,
                    poolThreads = ThreadPool.ThreadCount, poolPending = ThreadPool.PendingWorkItemCount,
                    poolCompleted = completed,
                };
                JsonSerializer.Serialize(stream, values);
            }
            catch (IOException error)
            {
                Console.Error.WriteLine($"EXPB runtime counter sample failed ({error.GetType().Name}).");
            }
        }
    }
}
