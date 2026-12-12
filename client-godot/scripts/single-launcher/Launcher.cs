using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Security.Principal;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows.Forms;

[assembly: AssemblyTitle("AgentLuo")]
[assembly: AssemblyProduct("AgentLuo")]
[assembly: AssemblyVersion("__ASSEMBLY_VERSION__")]
[assembly: AssemblyFileVersion("__FILE_VERSION__")]
[assembly: AssemblyInformationalVersion("__PRODUCT_VERSION__")]

internal static class Program
{
    private const string Version = "__LAUNCHER_VERSION__";
    private const string Payload = "payload.zip";

    [STAThread]
    private static int Main(string[] args)
    {
        var wait = Array.IndexOf(args, "--launcher-wait") >= 0;
        var local = wait ? Environment.GetEnvironmentVariable("LOCALAPPDATA") :
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        var cache = Path.GetFullPath(Path.Combine(local, "AgentLuo-Single"));
        var root = Path.Combine(cache, Version);
        var forward = Array.FindAll(args, argument => argument != "--launcher-wait");

        try
        {
            using (var process = Start(cache, root, forward))
            {
                if (process == null)
                    return 1;
                if (!wait)
                    return 0;
                process.WaitForExit();
                return process.ExitCode;
            }
        }
        catch (Exception error)
        {
            if (wait)
            {
                Console.Error.WriteLine(error.Message);
                return 1;
            }
            MessageBox.Show(
                "AgentLuo 启动失败：\n" + error.Message,
                "AgentLuo",
                MessageBoxButtons.OK,
                MessageBoxIcon.Error);
            return 1;
        }
    }

    private static Process Start(string cache, string root, string[] forward)
    {
        var mutexName = @"Global\AgentLuo-Single-" + WindowsIdentity.GetCurrent().User.Value;
        using (var mutex = new Mutex(false, mutexName))
        {
            try { mutex.WaitOne(); }
            catch (AbandonedMutexException) { /* The previous launcher exited while extracting. */ }
            try
            {
                var process = ExtractAndStart(cache, root, forward);
                if (process != null)
                    Cleanup(cache, root);
                return process;
            }
            finally { mutex.ReleaseMutex(); }
        }
    }

    private static Process ExtractAndStart(string cache, string root, string[] forward)
    {
        if (!IsCacheDirectory(cache, root))
            throw new IOException("运行目录不能是目录链接或位于解压目录以外。");
        var executable = Path.Combine(root, "agentluo.exe");
        var ready = Path.Combine(root, ".ready");
        if (!File.Exists(ready) || !File.Exists(executable))
        {
            Extract(root);
            File.WriteAllText(ready, DateTime.UtcNow.ToString("o"));
        }
        var start = new ProcessStartInfo(executable)
        {
            WorkingDirectory = root,
            UseShellExecute = false,
        };
        if (forward.Length > 0)
            start.Arguments = string.Join(" ", Array.ConvertAll(forward, Quote));
        return Process.Start(start);
    }

    private static void Cleanup(string cache, string current)
    {
        try
        {
            var running = new List<string>();
            foreach (var process in Process.GetProcessesByName("agentluo"))
            {
                using (process)
                {
                    try { running.Add(Path.GetFullPath(process.MainModule.FileName)); }
                    catch (InvalidOperationException) { /* The process has already exited. */ }
                }
            }
            foreach (var directory in Directory.GetDirectories(cache))
            {
                if (string.Equals(directory, current, StringComparison.OrdinalIgnoreCase)
                    || !Regex.IsMatch(Path.GetFileName(directory), @"^\d+\.\d+\.\d+(\.\d+)?-\d{8}-\d{6}$")
                    || !IsCacheDirectory(cache, directory)
                    || running.Exists(path => path.StartsWith(directory + Path.DirectorySeparatorChar,
                        StringComparison.OrdinalIgnoreCase)))
                    continue;
                try { Directory.Delete(directory, true); }
                catch (IOException error) { Debug.WriteLine(error); }
                catch (UnauthorizedAccessException error) { Debug.WriteLine(error); }
            }
        }
        // If process paths or cache files cannot be inspected, leave old versions for the next launch.
        catch (Win32Exception error) { Debug.WriteLine(error); }
        catch (IOException error) { Debug.WriteLine(error); }
        catch (UnauthorizedAccessException error) { Debug.WriteLine(error); }
    }

    private static bool IsCacheDirectory(string cache, string directory)
    {
        var fullPath = Path.GetFullPath(directory);
        return string.Equals(Path.GetDirectoryName(fullPath), cache, StringComparison.OrdinalIgnoreCase)
            && (!Directory.Exists(cache) || (File.GetAttributes(cache) & FileAttributes.ReparsePoint) == 0)
            && (!Directory.Exists(fullPath) || (File.GetAttributes(fullPath) & FileAttributes.ReparsePoint) == 0);
    }

    private static void Extract(string root)
    {
        if (Directory.Exists(root))
            Directory.Delete(root, true);
        Directory.CreateDirectory(root);

        using (var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream(Payload))
        {
            if (stream == null)
                throw new InvalidOperationException("内置运行文件缺失。");
            using (var archive = new ZipArchive(stream, ZipArchiveMode.Read))
                archive.ExtractToDirectory(root);
        }
    }

    private static string Quote(string value)
    {
        if (string.IsNullOrEmpty(value))
            return "\"\"";
        return "\"" + value.Replace("\"", "\\\"") + "\"";
    }
}
