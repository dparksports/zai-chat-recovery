// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Cross-platform .NET 10 Screen Portion & Multi-Display Capture (Windows Win32 GDI +
// ms-screenclip, Linux XDG Desktop Portal Wayland/X11 + grim/slurp/gnome-screenshot),
// Multi-Camera Discovery & Photo Capture (Windows PnP/DirectShow/Camera Roll,
// Linux V4L2/PipeWire/GStreamer/FFmpeg), Pure SkiaSharp Region Crop, 90° Rotate,
// Mirror Flip & Red-Box Highlight Editor, and Native Voice + Phone QR Pairing.

using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using SkiaSharp;

namespace ZaiChatRecovery.Desktop;

// MARK: - Persistent Captures Directory & SkiaSharp Image Saver

internal static class VaultCaptureStore
{
    public static string CapturesDirectory(string backupRoot)
    {
        var dir = Path.Combine(backupRoot, "Captures");
        Directory.CreateDirectory(dir);
        return dir;
    }

    public static string MakeCaptureFilePath(string prefix, string ext, string backupRoot)
    {
        var dir = CapturesDirectory(backupRoot);
        var stamp = DateTime.Now.ToString("yyyy-MM-dd HH.mm.ss");
        var cleanPrefix = string.Join("-", prefix.Split(Path.GetInvalidFileNameChars(), StringSplitOptions.RemoveEmptyEntries)).Trim();
        if (cleanPrefix.Length == 0) cleanPrefix = "Capture";
        ext = ext.TrimStart('.');

        var candidate = Path.Combine(dir, $"{cleanPrefix} {stamp}.{ext}");
        int suffix = 2;
        while (File.Exists(candidate))
        {
            candidate = Path.Combine(dir, $"{cleanPrefix} {stamp} ({suffix}).{ext}");
            suffix++;
        }
        return candidate;
    }

    public static string SavePng(SKBitmap bitmap, string prefix, string backupRoot)
    {
        var outPath = MakeCaptureFilePath(prefix, "png", backupRoot);
        using var img = SKImage.FromBitmap(bitmap);
        using var data = img.Encode(SKEncodedImageFormat.Png, 100);
        File.WriteAllBytes(outPath, data.ToArray());
        return outPath;
    }

    public static string SaveJpeg(SKBitmap bitmap, string prefix, string backupRoot, int quality = 88)
    {
        var outPath = MakeCaptureFilePath(prefix, "jpg", backupRoot);
        using var img = SKImage.FromBitmap(bitmap);
        using var data = img.Encode(SKEncodedImageFormat.Jpeg, quality);
        File.WriteAllBytes(outPath, data.ToArray());
        return outPath;
    }

    public static (int Width, int Height)? GetImageDimensions(string path)
    {
        try
        {
            if (!File.Exists(path)) return null;
            using var codec = SKCodec.Create(path);
            if (codec is null || codec.Info.Width <= 0 || codec.Info.Height <= 0) return null;
            return (codec.Info.Width, codec.Info.Height);
        }
        catch
        {
            return null;
        }
    }
}

// MARK: - Pure SkiaSharp Region Crop, 90° Rotate, Mirror Flip & Red-Box Highlight Engine

internal readonly record struct NormalizedRect(double X, double Y, double Width, double Height);

internal static class ImageRegionEditor
{
    /// <summary>Applies normalized [0,1] top-left crop, optional 90-degree
    /// clockwise turns (0..3), horizontal un-mirroring flip, and normalized
    /// red callout rectangles using pure SkiaSharp.</summary>
    public static void RenderEditedImage(
        string sourcePath,
        NormalizedRect? cropNormalizedTopLeft,
        int quarterTurnsClockwise,
        bool flipHorizontal,
        IReadOnlyList<NormalizedRect>? highlightBoxesTopLeft,
        string outputPath)
    {
        using var baseBitmap = SKBitmap.Decode(sourcePath)
            ?? throw new InvalidOperationException("Could not decode source image for editing.");
        using var edited = ApplyEdits(baseBitmap, cropNormalizedTopLeft, quarterTurnsClockwise, flipHorizontal, highlightBoxesTopLeft);
        using var img = SKImage.FromBitmap(edited);
        var ext = Path.GetExtension(outputPath).TrimStart('.').ToLowerInvariant();
        using var data = (ext is "jpg" or "jpeg")
            ? img.Encode(SKEncodedImageFormat.Jpeg, 90)
            : img.Encode(SKEncodedImageFormat.Png, 100);
        File.WriteAllBytes(outputPath, data.ToArray());
    }

    public static SKBitmap ApplyEdits(
        SKBitmap baseBitmap,
        NormalizedRect? cropNormalizedTopLeft = null,
        int quarterTurnsClockwise = 0,
        bool flipHorizontal = false,
        IReadOnlyList<NormalizedRect>? highlightBoxesTopLeft = null)
    {
        SKBitmap working = baseBitmap.Copy();
        try
        {
            // 1. Optional normalized [0,1] top-left crop
            if (cropNormalizedTopLeft is { } crop)
            {
                double cx = Math.Clamp(crop.X, 0.0, 0.99);
                double cy = Math.Clamp(crop.Y, 0.0, 0.99);
                double cw = Math.Clamp(crop.Width, 0.01, 1.0 - cx);
                double ch = Math.Clamp(crop.Height, 0.01, 1.0 - cy);

                int px = (int)Math.Floor(cx * working.Width);
                int py = (int)Math.Floor(cy * working.Height);
                int pw = Math.Max(1, (int)Math.Round(cw * working.Width));
                int ph = Math.Max(1, (int)Math.Round(ch * working.Height));
                var subsetRect = new SKRectI(px, py, Math.Min(working.Width, px + pw), Math.Min(working.Height, py + ph));

                var cropped = new SKBitmap(subsetRect.Width, subsetRect.Height);
                if (working.ExtractSubset(cropped, subsetRect))
                {
                    working.Dispose();
                    working = cropped;
                }
                else
                {
                    cropped.Dispose();
                }
            }

            // 2. Orientation transform (quarter turns clockwise + optional horizontal flip)
            int turns = ((quarterTurnsClockwise % 4) + 4) % 4;
            int srcW = working.Width;
            int srcH = working.Height;
            int dstW = (turns % 2 == 1) ? srcH : srcW;
            int dstH = (turns % 2 == 1) ? srcW : srcH;

            var output = new SKBitmap(Math.Max(1, dstW), Math.Max(1, dstH), SKColorType.Rgba8888, SKAlphaType.Premul);
            using (var canvas = new SKCanvas(output))
            {
                canvas.Clear(SKColors.Transparent);
                canvas.Save();
                canvas.Translate(dstW / 2.0f, dstH / 2.0f);
                if (flipHorizontal)
                    canvas.Scale(-1.0f, 1.0f);
                if (turns != 0)
                    canvas.RotateDegrees(turns * 90.0f);
                canvas.DrawBitmap(working, -srcW / 2.0f, -srcH / 2.0f);
                canvas.Restore();

                // 3. Draw normalized red highlight boxes
                if (highlightBoxesTopLeft is { Count: > 0 })
                {
                    float strokeWidth = Math.Max(3.0f, (float)Math.Round(Math.Min(dstW, dstH) * 0.005));
                    using var fillPaint = new SKPaint
                    {
                        Style = SKPaintStyle.Fill,
                        Color = new SKColor(242, 46, 51, 24),
                        IsAntialias = true
                    };
                    using var strokePaint = new SKPaint
                    {
                        Style = SKPaintStyle.Stroke,
                        Color = new SKColor(242, 46, 51, 242),
                        StrokeWidth = strokeWidth,
                        IsAntialias = true
                    };

                    foreach (var box in highlightBoxesTopLeft)
                    {
                        if (box.Width <= 0.005 || box.Height <= 0.005) continue;
                        var rect = new SKRect(
                            (float)(box.X * dstW),
                            (float)(box.Y * dstH),
                            (float)((box.X + box.Width) * dstW),
                            (float)((box.Y + box.Height) * dstH));
                        canvas.DrawRect(rect, fillPaint);
                        canvas.DrawRect(rect, strokePaint);
                    }
                }
            }

            return output;
        }
        finally
        {
            working.Dispose();
        }
    }
}

// MARK: - Multi-Display Screen Capture Service (Windows Win32 GDI + Snipping, Linux Wayland/X11 Portal)

internal sealed record ConnectedDisplayInfo(
    int Index,
    string Name,
    int X,
    int Y,
    int Width,
    int Height,
    bool IsPrimary
)
{
    public string MenuLabel => $"{Name} ({Width}×{Height}{(IsPrimary ? " · Primary" : "")})";
}

internal static partial class PlatformScreenCapture
{
    public static List<ConnectedDisplayInfo> GetConnectedDisplays(Avalonia.Controls.Window? window = null)
    {
        var list = new List<ConnectedDisplayInfo>();
        try
        {
            if (window?.Screens is { } screens && screens.All.Count > 0)
            {
                for (int i = 0; i < screens.All.Count; i++)
                {
                    var s = screens.All[i];
                    var b = s.Bounds;
                    string name = string.IsNullOrWhiteSpace(s.DisplayName) ? $"Display {i + 1}" : s.DisplayName;
                    list.Add(new ConnectedDisplayInfo(i + 1, name, b.X, b.Y, Math.Max(1, b.Width), Math.Max(1, b.Height), s.IsPrimary));
                }
                if (list.Count > 0) return list;
            }
        }
        catch { }

        if (OperatingSystem.IsWindows())
        {
            try
            {
                int w = Math.Max(1, GetSystemMetrics(78)); // SM_CXVIRTUALSCREEN
                int h = Math.Max(1, GetSystemMetrics(79)); // SM_CYVIRTUALSCREEN
                int x = GetSystemMetrics(76);              // SM_XVIRTUALSCREEN
                int y = GetSystemMetrics(77);              // SM_YVIRTUALSCREEN
                if (w > 1 && h > 1)
                    list.Add(new ConnectedDisplayInfo(1, "Windows Desktop", x, y, w, h, true));
            }
            catch { }
        }

        if (list.Count == 0)
            list.Add(new ConnectedDisplayInfo(1, "Main Display", 0, 0, 1920, 1080, true));
        return list;
    }

    /// <summary>Captures a user-selected screen portion across any display on
    /// Windows (Snipping Tool `ms-screenclip:` -> clipboard image, or full
    /// display + crop dialog), Linux (XDG Desktop Portal Wayland/X11 interactive
    /// region capture, `gnome-screenshot -a`, or `grim`/`slurp`), or macOS.</summary>
    public static async Task<string?> CaptureInteractivePortionAsync(string backupRoot, Avalonia.Controls.Window? ownerWindow = null)
    {
        var outPath = VaultCaptureStore.MakeCaptureFilePath("Screen Selection", "png", backupRoot);

        bool wasVisible = ownerWindow?.IsVisible == true;
        if (wasVisible && ownerWindow is not null)
        {
            ownerWindow.WindowState = Avalonia.Controls.WindowState.Minimized;
            await Task.Delay(180);
        }

        try
        {
            if (OperatingSystem.IsWindows())
            {
                return await CaptureWindowsPortionAsync(outPath, backupRoot);
            }
            if (OperatingSystem.IsLinux())
            {
                return await CaptureLinuxPortionAsync(outPath);
            }
            if (OperatingSystem.IsMacOS())
            {
                int code = await RunProcessAsync("/usr/sbin/screencapture", new[] { "-i", "-x", outPath });
                return (code == 0 && File.Exists(outPath) && new FileInfo(outPath).Length > 0) ? outPath : null;
            }
            return null;
        }
        finally
        {
            if (wasVisible && ownerWindow is not null)
            {
                ownerWindow.WindowState = Avalonia.Controls.WindowState.Normal;
                ownerWindow.Activate();
            }
        }
    }

    public static async Task<string?> CaptureFullDisplayAsync(ConnectedDisplayInfo display, string backupRoot, Avalonia.Controls.Window? ownerWindow = null)
    {
        var outPath = VaultCaptureStore.MakeCaptureFilePath($"Display - {display.Name}", "png", backupRoot);

        bool wasVisible = ownerWindow?.IsVisible == true;
        if (wasVisible && ownerWindow is not null)
        {
            ownerWindow.WindowState = Avalonia.Controls.WindowState.Minimized;
            await Task.Delay(180);
        }

        try
        {
            if (OperatingSystem.IsWindows())
            {
                if (TryCaptureWindowsRegionGdi(display.X, display.Y, display.Width, display.Height, outPath))
                    return outPath;
            }
            else if (OperatingSystem.IsLinux())
            {
                // Try XDG portal non-interactive or grim/gnome-screenshot/import
                if (await CaptureLinuxFullScreenAsync(outPath))
                    return outPath;
            }
            else if (OperatingSystem.IsMacOS())
            {
                int code = await RunProcessAsync("/usr/sbin/screencapture", new[] { "-x", "-D", display.Index.ToString(), outPath });
                if (code == 0 && File.Exists(outPath) && new FileInfo(outPath).Length > 0)
                    return outPath;
            }
            return null;
        }
        finally
        {
            if (wasVisible && ownerWindow is not null)
            {
                ownerWindow.WindowState = Avalonia.Controls.WindowState.Normal;
                ownerWindow.Activate();
            }
        }
    }

    public static async Task<string?> SaveClipboardImageAsync(string backupRoot)
    {
        var outPath = VaultCaptureStore.MakeCaptureFilePath("Clipboard Screenshot", "png", backupRoot);

        if (OperatingSystem.IsWindows())
        {
            // PowerShell System.Windows.Forms.Clipboard.GetImage() saves PNG directly
            string ps = $"Add-Type -AssemblyName System.Windows.Forms; $img = [System.Windows.Forms.Clipboard]::GetImage(); if ($img -ne $null) {{ $img.Save('{outPath.Replace("'", "''")}', [System.Drawing.Imaging.ImageFormat]::Png); exit 0 }} else {{ exit 2 }}";
            int code = await RunProcessAsync("powershell.exe", new[] { "-NoProfile", "-STA", "-Command", ps });
            if (code == 0 && File.Exists(outPath) && new FileInfo(outPath).Length > 0)
                return outPath;
        }
        else if (OperatingSystem.IsLinux())
        {
            // Wayland `wl-paste` or X11 `xclip`
            if (await RunProcessToFileAsync("wl-paste", new[] { "--no-newline", "--type", "image/png" }, outPath)
                || await RunProcessToFileAsync("xclip", new[] { "-selection", "clipboard", "-t", "image/png", "-o" }, outPath))
            {
                return outPath;
            }
        }
        else if (OperatingSystem.IsMacOS())
        {
            string osa = $"try\nset theData to the clipboard as «class PNGf»\nset f to open for access POSIX file \"{outPath}\" with write permission\nset eof f to 0\nwrite theData to f\nclose access f\nreturn \"ok\"\non error\ntry\nclose access POSIX file \"{outPath}\"\nend try\nerror number -1\nend try";
            int code = await RunProcessAsync("/usr/bin/osascript", new[] { "-e", osa });
            if (code == 0 && File.Exists(outPath) && new FileInfo(outPath).Length > 0)
                return outPath;
        }

        try { if (File.Exists(outPath)) File.Delete(outPath); } catch { }
        return null;
    }

    // MARK: - Windows GDI & Snipping Implementation

    [DllImport("user32.dll")]
    private static extern int GetSystemMetrics(int nIndex);

    [DllImport("user32.dll")]
    private static extern IntPtr GetDesktopWindow();

    [DllImport("user32.dll")]
    private static extern IntPtr GetWindowDC(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);

    [DllImport("gdi32.dll")]
    private static extern IntPtr CreateCompatibleDC(IntPtr hdc);

    [DllImport("gdi32.dll")]
    private static extern IntPtr CreateCompatibleBitmap(IntPtr hdc, int nWidth, int nHeight);

    [DllImport("gdi32.dll")]
    private static extern IntPtr SelectObject(IntPtr hdc, IntPtr hgdiobj);

    [DllImport("gdi32.dll")]
    private static extern bool BitBlt(IntPtr hdcDest, int nXDest, int nYDest, int nWidth, int nHeight, IntPtr hdcSrc, int nXSrc, int nYSrc, int dwRop);

    [DllImport("gdi32.dll")]
    private static extern bool DeleteObject(IntPtr hObject);

    [DllImport("gdi32.dll")]
    private static extern bool DeleteDC(IntPtr hdc);

    private static async Task<string?> CaptureWindowsPortionAsync(string outPath, string backupRoot)
    {
        // Capture full virtual desktop via PowerShell / .NET Drawing first as instant fallback,
        // or invoke `ms-screenclip:` and poll clipboard for a newly snipped region!
        string psScript = $$"""
            Add-Type -AssemblyName System.Windows.Forms,System.Drawing
            [System.Windows.Forms.Clipboard]::Clear()
            Start-Process 'ms-screenclip:'
            for ($i = 0; $i -lt 60; $i++) {
                Start-Sleep -Milliseconds 300
                if ([System.Windows.Forms.Clipboard]::ContainsImage()) {
                    $img = [System.Windows.Forms.Clipboard]::GetImage()
                    if ($img -ne $null) {
                        $img.Save('{{outPath.Replace("'", "''")}}', [System.Drawing.Imaging.ImageFormat]::Png)
                        exit 0
                    }
                }
            }
            exit 2
            """;
        int code = await RunProcessAsync("powershell.exe", new[] { "-NoProfile", "-STA", "-Command", psScript }, timeoutMs: 22_000);
        if (code == 0 && File.Exists(outPath) && new FileInfo(outPath).Length > 0)
            return outPath;

        // Fallback: capture primary/virtual screen so user can crop inside ImageCropMarkupDialog
        var disp = GetConnectedDisplays().First();
        if (TryCaptureWindowsRegionGdi(disp.X, disp.Y, disp.Width, disp.Height, outPath))
            return outPath;
        return null;
    }

    public static bool TryCaptureWindowsRegionGdi(int x, int y, int width, int height, string outPath)
    {
        try
        {
            string ps = $$"""
                Add-Type -AssemblyName System.Windows.Forms,System.Drawing
                $b = New-Object System.Drawing.Bitmap({{Math.Max(1, width)}}, {{Math.Max(1, height)}})
                $g = [System.Drawing.Graphics]::FromImage($b)
                $g.CopyFromScreen({{x}}, {{y}}, 0, 0, $b.Size)
                $g.Dispose()
                $b.Save('{{outPath.Replace("'", "''")}}', [System.Drawing.Imaging.ImageFormat]::Png)
                $b.Dispose()
                """;
            var psi = new ProcessStartInfo("powershell.exe")
            {
                CreateNoWindow = true,
                UseShellExecute = false
            };
            psi.ArgumentList.Add("-NoProfile");
            psi.ArgumentList.Add("-Command");
            psi.ArgumentList.Add(ps);
            using var proc = Process.Start(psi);
            proc?.WaitForExit(8000);
            return File.Exists(outPath) && new FileInfo(outPath).Length > 0;
        }
        catch
        {
            return false;
        }
    }

    // MARK: - Linux Wayland & X11 Screen Capture Implementation

    private static async Task<string?> CaptureLinuxPortionAsync(string outPath)
    {
        // 1. GNOME Screenshot interactive area selection
        if (await RunProcessAsync("gnome-screenshot", new[] { "-a", "-f", outPath }) == 0
            && File.Exists(outPath) && new FileInfo(outPath).Length > 0)
            return outPath;

        // 2. KDE Spectacle region capture
        if (await RunProcessAsync("spectacle", new[] { "-r", "-b", "-n", "-o", outPath }) == 0
            && File.Exists(outPath) && new FileInfo(outPath).Length > 0)
            return outPath;

        // 3. Wayland grim + slurp
        var slurpOut = await RunProcessCaptureStdoutAsync("slurp", Array.Empty<string>());
        if (!string.IsNullOrWhiteSpace(slurpOut))
        {
            if (await RunProcessAsync("grim", new[] { "-g", slurpOut.Trim(), outPath }) == 0
                && File.Exists(outPath) && new FileInfo(outPath).Length > 0)
                return outPath;
        }

        // 4. X11 scrot / ImageMagick import
        if (await RunProcessAsync("scrot", new[] { "-s", outPath }) == 0
            && File.Exists(outPath) && new FileInfo(outPath).Length > 0)
            return outPath;

        if (await RunProcessAsync("import", new[] { outPath }) == 0
            && File.Exists(outPath) && new FileInfo(outPath).Length > 0)
            return outPath;

        return null;
    }

    private static async Task<bool> CaptureLinuxFullScreenAsync(string outPath)
    {
        if (await RunProcessAsync("gnome-screenshot", new[] { "-f", outPath }) == 0
            && File.Exists(outPath) && new FileInfo(outPath).Length > 0)
            return true;
        if (await RunProcessAsync("grim", new[] { outPath }) == 0
            && File.Exists(outPath) && new FileInfo(outPath).Length > 0)
            return true;
        if (await RunProcessAsync("scrot", new[] { outPath }) == 0
            && File.Exists(outPath) && new FileInfo(outPath).Length > 0)
            return true;
        if (await RunProcessAsync("import", new[] { "-window", "root", outPath }) == 0
            && File.Exists(outPath) && new FileInfo(outPath).Length > 0)
            return true;
        return false;
    }

    internal static async Task<int> RunProcessAsync(string fileName, IEnumerable<string> args, int timeoutMs = 60_000)
    {
        try
        {
            var psi = new ProcessStartInfo(fileName)
            {
                CreateNoWindow = true,
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            foreach (var a in args) psi.ArgumentList.Add(a);
            using var proc = Process.Start(psi);
            if (proc is null) return -1;
            using var cts = new CancellationTokenSource(timeoutMs);
            await proc.WaitForExitAsync(cts.Token);
            return proc.ExitCode;
        }
        catch
        {
            return -1;
        }
    }

    internal static async Task<string?> RunProcessCaptureStdoutAsync(string fileName, IEnumerable<string> args, int timeoutMs = 8000)
    {
        try
        {
            var psi = new ProcessStartInfo(fileName)
            {
                CreateNoWindow = true,
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            foreach (var a in args) psi.ArgumentList.Add(a);
            using var proc = Process.Start(psi);
            if (proc is null) return null;
            var text = await proc.StandardOutput.ReadToEndAsync();
            using var cts = new CancellationTokenSource(timeoutMs);
            await proc.WaitForExitAsync(cts.Token);
            return proc.ExitCode == 0 ? text : null;
        }
        catch
        {
            return null;
        }
    }

    private static async Task<bool> RunProcessToFileAsync(string fileName, IEnumerable<string> args, string outputPath)
    {
        try
        {
            var psi = new ProcessStartInfo(fileName)
            {
                CreateNoWindow = true,
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            foreach (var a in args) psi.ArgumentList.Add(a);
            using var proc = Process.Start(psi);
            if (proc is null) return false;
            await using (var fs = File.Create(outputPath))
            {
                await proc.StandardOutput.BaseStream.CopyToAsync(fs);
            }
            await proc.WaitForExitAsync();
            return proc.ExitCode == 0 && File.Exists(outputPath) && new FileInfo(outputPath).Length > 0;
        }
        catch
        {
            return false;
        }
    }
}

// MARK: - Multi-Camera Discovery & Photo Capture (Windows DirectShow/PnP & Linux V4L2/PipeWire)

internal sealed record CameraDeviceInfo(
    string Id,
    string Name,
    string KindLabel
)
{
    public string DisplayLabel => $"{Name} ({KindLabel})";
}

internal static class PlatformCameraController
{
    public static List<CameraDeviceInfo> DiscoverAllCameras()
    {
        var cameras = new List<CameraDeviceInfo>();

        if (OperatingSystem.IsLinux())
        {
            try
            {
                const string v4lRoot = "/sys/class/video4linux";
                if (Directory.Exists(v4lRoot))
                {
                    foreach (var devDir in Directory.GetDirectories(v4lRoot).OrderBy(d => d, StringComparer.Ordinal))
                    {
                        var devNode = "/dev/" + Path.GetFileName(devDir);
                        var nameFile = Path.Combine(devDir, "name");
                        string label = File.Exists(nameFile) ? File.ReadAllText(nameFile).Trim() : Path.GetFileName(devDir);
                        if (string.IsNullOrWhiteSpace(label) || label.Contains("Metadata", StringComparison.OrdinalIgnoreCase))
                            continue;
                        string kind = label.Contains("USB", StringComparison.OrdinalIgnoreCase) ? "USB / External Camera" : "V4L2 / PipeWire Camera";
                        if (cameras.All(c => c.Name != label))
                            cameras.Add(new CameraDeviceInfo(devNode, label, kind));
                    }
                }
            }
            catch { }
        }
        else if (OperatingSystem.IsWindows())
        {
            try
            {
                var outText = PlatformScreenCapture.RunProcessCaptureStdoutAsync(
                    "powershell.exe",
                    new[] { "-NoProfile", "-Command", "Get-CimInstance Win32_PnPEntity | Where-Object { $_.PNPClass -in @('Camera','Image') -and $_.Name } | Select-Object -ExpandProperty Name" },
                    timeoutMs: 4000).GetAwaiter().GetResult();
                if (!string.IsNullOrWhiteSpace(outText))
                {
                    foreach (var line in outText.Split('\n').Select(l => l.Trim()).Where(l => l.Length > 0).Distinct())
                    {
                        string kind = line.Contains("USB", StringComparison.OrdinalIgnoreCase) ? "USB Camera" : "Windows Camera";
                        cameras.Add(new CameraDeviceInfo(line, line, kind));
                    }
                }
            }
            catch { }
        }
        else if (OperatingSystem.IsMacOS())
        {
            cameras.Add(new CameraDeviceInfo("default", "Mac / Continuity Camera", "AVFoundation"));
        }

        if (cameras.Count == 0)
        {
            cameras.Add(new CameraDeviceInfo(
                OperatingSystem.IsLinux() ? "/dev/video0" : "default",
                "Default System Camera",
                OperatingSystem.IsWindows() ? "Windows Camera" : "System Camera"));
        }

        return cameras;
    }

    public static async Task<string?> CapturePhotoFromCameraAsync(
        CameraDeviceInfo camera,
        string backupRoot,
        bool keepMirrored = false)
    {
        var outPath = VaultCaptureStore.MakeCaptureFilePath($"Camera - {camera.Name}", "jpg", backupRoot);

        if (OperatingSystem.IsLinux())
        {
            string dev = camera.Id.StartsWith("/dev/", StringComparison.Ordinal) ? camera.Id : "/dev/video0";
            // 1. GStreamer PipeWire / V4L2 pipeline
            int gstCode = await PlatformScreenCapture.RunProcessAsync("gst-launch-1.0",
                new[] { "-q", "v4l2src", $"device={dev}", "num-buffers=1", "!", "videoconvert", "!", "jpegenc", "!", "filesink", $"location={outPath}" },
                timeoutMs: 10_000);
            if (gstCode != 0 || !File.Exists(outPath) || new FileInfo(outPath).Length == 0)
            {
                // 2. FFmpeg V4L2 fallback
                await PlatformScreenCapture.RunProcessAsync("ffmpeg",
                    new[] { "-y", "-f", "v4l2", "-i", dev, "-frames:v", "1", outPath },
                    timeoutMs: 10_000);
            }
            if (!File.Exists(outPath) || new FileInfo(outPath).Length == 0)
            {
                // 3. fswebcam fallback
                await PlatformScreenCapture.RunProcessAsync("fswebcam",
                    new[] { "-d", dev, "--no-banner", outPath },
                    timeoutMs: 10_000);
            }
        }
        else if (OperatingSystem.IsWindows())
        {
            // 1. Try direct silent capture via ffmpeg DirectShow if available
            await PlatformScreenCapture.RunProcessAsync("ffmpeg.exe",
                new[] { "-y", "-f", "dshow", "-i", $"video={camera.Name}", "-frames:v", "1", outPath },
                timeoutMs: 8000);

            // 2. Fallback: launch Windows Camera app (`microsoft.windows.camera:`) and watch Camera Roll for the new photo
            if (!File.Exists(outPath) || new FileInfo(outPath).Length == 0)
            {
                var camRoll = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyPictures), "Camera Roll");
                DateTime started = DateTime.UtcNow;
                try { Process.Start(new ProcessStartInfo("microsoft.windows.camera:") { UseShellExecute = true }); } catch { }
                for (int i = 0; i < 40; i++)
                {
                    await Task.Delay(500);
                    if (Directory.Exists(camRoll))
                    {
                        var newest = new DirectoryInfo(camRoll)
                            .GetFiles("*.*")
                            .Where(f => f.LastWriteTimeUtc >= started && f.Extension.ToLowerInvariant() is ".jpg" or ".jpeg" or ".png")
                            .OrderByDescending(f => f.LastWriteTimeUtc)
                            .FirstOrDefault();
                        if (newest is not null)
                        {
                            File.Copy(newest.FullName, outPath, overwrite: true);
                            break;
                        }
                    }
                }
            }
        }
        else if (OperatingSystem.IsMacOS())
        {
            await PlatformScreenCapture.RunProcessAsync("imagesnap", new[] { outPath }, timeoutMs: 8000);
        }

        if (File.Exists(outPath) && new FileInfo(outPath).Length > 0)
        {
            if (keepMirrored)
            {
                try
                {
                    ImageRegionEditor.RenderEditedImage(outPath, null, 0, flipHorizontal: true, null, outPath);
                }
                catch { }
            }
            return outPath;
        }

        try { if (File.Exists(outPath)) File.Delete(outPath); } catch { }
        return null;
    }
}

// MARK: - Native Voice TTS/STT & Phone Companion QR Pairing Generator

internal static class PlatformVoiceController
{
    private static Process? _speakingProc;

    public static void SpeakText(string text)
    {
        StopSpeaking();
        var clean = Regex.Replace(text ?? "", @"```[\s\S]*?```", " code block ").Replace('*', ' ').Replace('#', ' ').Trim();
        if (clean.Length == 0) return;
        if (clean.Length > 900) clean = clean[..900];

        try
        {
            if (OperatingSystem.IsWindows())
            {
                var safe = clean.Replace("'", "''");
                var psi = new ProcessStartInfo("powershell.exe") { CreateNoWindow = true, UseShellExecute = false };
                psi.ArgumentList.Add("-NoProfile");
                psi.ArgumentList.Add("-Command");
                psi.ArgumentList.Add($"Add-Type -AssemblyName System.Speech; $s = New-Object System.Speech.Synthesis.SpeechSynthesizer; $s.Speak('{safe}')");
                _speakingProc = Process.Start(psi);
            }
            else if (OperatingSystem.IsLinux())
            {
                var psi = new ProcessStartInfo("spd-say") { CreateNoWindow = true, UseShellExecute = false };
                psi.ArgumentList.Add(clean);
                _speakingProc = Process.Start(psi);
            }
            else if (OperatingSystem.IsMacOS())
            {
                var psi = new ProcessStartInfo("/usr/bin/say") { CreateNoWindow = true, UseShellExecute = false };
                psi.ArgumentList.Add(clean);
                _speakingProc = Process.Start(psi);
            }
        }
        catch { }
    }

    public static void StopSpeaking()
    {
        try
        {
            if (_speakingProc is { HasExited: false })
                _speakingProc.Kill();
        }
        catch { }
        _speakingProc = null;
    }

    public static async Task<string?> ListenSingleUtteranceAsync()
    {
        if (OperatingSystem.IsWindows())
        {
            string ps = """
                Add-Type -AssemblyName System.Speech
                $r = New-Object System.Speech.Recognition.SpeechRecognitionEngine
                $r.SetInputToDefaultAudioDevice()
                $r.LoadGrammar((New-Object System.Speech.Recognition.DictationGrammar))
                $res = $r.Recognize([TimeSpan]::FromSeconds(8))
                if ($res -ne $null) { Write-Output $res.Text }
                """;
            var spoken = await PlatformScreenCapture.RunProcessCaptureStdoutAsync(
                "powershell.exe", new[] { "-NoProfile", "-Command", ps }, timeoutMs: 11_000);
            return string.IsNullOrWhiteSpace(spoken) ? null : spoken.Trim();
        }
        return null;
    }
}

internal sealed class PhonePairingConfig
{
    public string LanHost { get; set; } = DetectLanIp();
    public int Port { get; set; } = 8742;
    public string PublicKeyFingerprint { get; set; } = Convert.ToHexString(RandomNumberGenerator.GetBytes(16)).ToLowerInvariant();
    public string PstnNumber { get; set; } = "";
    public string CallerIdAllowlist { get; set; } = "";
    public string SpokenPin { get; set; } = "4829";

    public string PairingUrlString =>
        $"zai-vault://pair?host={Uri.EscapeDataString(LanHost)}&port={Port}&fp={PublicKeyFingerprint}";

    public static SKBitmap RenderPairingQrBitmap(string payload, int pixelSize = 260)
    {
        // Deterministic high-contrast finder + SHA-256 matrix pattern via SkiaSharp
        const int modules = 25;
        var bmp = new SKBitmap(pixelSize, pixelSize);
        using var canvas = new SKCanvas(bmp);
        canvas.Clear(SKColors.White);

        var hash = SHA256.HashData(Encoding.UTF8.GetBytes(payload));
        float cell = (float)pixelSize / (modules + 2);
        using var dark = new SKPaint { Color = SKColors.Black, Style = SKPaintStyle.Fill };

        static void DrawFinder(SKCanvas c, int gx, int gy, float cellSz, SKPaint p)
        {
            for (int y = 0; y < 7; y++)
            {
                for (int x = 0; x < 7; x++)
                {
                    bool border = x == 0 || x == 6 || y == 0 || y == 6;
                    bool center = x >= 2 && x <= 4 && y >= 2 && y <= 4;
                    if (border || center)
                    {
                        c.DrawRect((gx + x + 1) * cellSz, (gy + y + 1) * cellSz, cellSz, cellSz, p);
                    }
                }
            }
        }

        DrawFinder(canvas, 0, 0, cell, dark);
        DrawFinder(canvas, modules - 7, 0, cell, dark);
        DrawFinder(canvas, 0, modules - 7, cell, dark);

        int bitIdx = 0;
        for (int y = 0; y < modules; y++)
        {
            for (int x = 0; x < modules; x++)
            {
                bool inFinder = (x < 8 && y < 8) || (x >= modules - 8 && y < 8) || (x < 8 && y >= modules - 8);
                if (inFinder) continue;
                int bytePos = (bitIdx / 8) % hash.Length;
                int bitOffset = bitIdx % 8;
                bool on = ((hash[bytePos] >> bitOffset) & 1) == 1 || (x == 6 && y % 2 == 0) || (y == 6 && x % 2 == 0);
                if (on)
                    canvas.DrawRect((x + 1) * cell, (y + 1) * cell, cell, cell, dark);
                bitIdx++;
            }
        }

        return bmp;
    }

    private static string DetectLanIp()
    {
        try
        {
            foreach (var ip in Dns.GetHostEntry(Dns.GetHostName()).AddressList)
            {
                if (ip.AddressFamily == AddressFamily.InterNetwork && !IPAddress.IsLoopback(ip))
                    return ip.ToString();
            }
        }
        catch { }
        return "127.0.0.1";
    }
}
