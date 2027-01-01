using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Security.Principal;

[assembly: AssemblyTitle("Nextcloud upload compression")]
[assembly: AssemblyProduct("HomeLab")]
[assembly: AssemblyDescription("Nextcloud upload watch")]

static class UploadWatch
{
    static int Main(string[] args)
    {
        if (args.Length != 0) return 2;
        if (new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator))
            return 5;

        string folder = AppDomain.CurrentDomain.BaseDirectory;
        string worker = Path.Combine(folder, "CompressNextcloudUploads.ps1");
        if (!File.Exists(worker)) return 2;

        var start = new ProcessStartInfo(@"C:\Program Files\HomeLab\Workers\Nextcloud.Compression.exe") {
            UseShellExecute = false,
            CreateNoWindow = true,
            WorkingDirectory = folder,
            Arguments = "-NoLogo -NoProfile -NonInteractive -File \"" + worker + "\" -Mode Watch"
        };
        try
        {
            using (var child = Process.Start(start))
            {
                child.WaitForExit();
                // Watch mode has no successful terminal state. Let Task Scheduler retry a lost worker.
                return child.ExitCode == 0 ? 75 : child.ExitCode;
            }
        }
        catch (System.ComponentModel.Win32Exception ex) { return ex.NativeErrorCode; }
    }
}
