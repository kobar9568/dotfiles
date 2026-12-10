#requires -Version 7.2
# Revision 3: authentication observation uses stderr; no temporary log file.
<#
.SYNOPSIS
Connect to Windows psmux without allocating an SSH server-side ConPTY.
.DESCRIPTION
Native Windows only: PowerShell, .NET, Win32 console APIs and ssh.exe.
Launch in a dedicated process: pwsh -NoProfile -File .\Connect-PsmuxNative.ps1 ...
Supports password authentication through ssh.exe's own console prompt.
Authentication finishes before the raw input relay starts. Passwords are not
read by PowerShell, passed as arguments, or written by this script to a file.
The SSH stderr pipe detects the authentication-complete event; no temporary
log file is created. Password prompts are handled by ssh.exe via the console.
Remote psmux must already have the requested session and be on PATH.
This is an experimental Windows port of the psmux-ssh.sh connection method.
It has not been integration-tested on Windows.
.EXAMPLE
pwsh -NoProfile -File .\Connect-PsmuxNative.ps1 -Destination user@PC1 -Session 0
.EXAMPLE
pwsh -NoProfile -File .\Connect-PsmuxNative.ps1 -Destination user@PC1 -Session test -Namespace ssh-diag -IdentityFile C:\Users\user\.ssh\id_ed25519
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Destination,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_.-]+$')][string]$Session,
    [ValidatePattern('^[A-Za-z0-9_.-]+$')][string]$Namespace,
    [ValidateRange(1,65535)][int]$Port = 22,
    [ValidateSet('Password','Auto','PublicKey')][string]$Authentication = 'Password',
    [string]$IdentityFile,
    [string]$SshPath = "$env:WINDIR\System32\OpenSSH\ssh.exe"
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'This script requires Windows.' }
if ($Destination.StartsWith('-') -or $Destination -match '[\s\x00-\x1f]') {
    throw 'Destination must be one SSH host alias or user@host, without whitespace.'
}
if (-not (Test-Path -LiteralPath $SshPath -PathType Leaf)) { throw "ssh.exe not found: $SshPath" }
if ($IdentityFile) { $IdentityFile = (Resolve-Path -LiteralPath $IdentityFile).Path }

$remoteCommand = 'psmux'
if ($Namespace) { $remoteCommand += " -L $Namespace" }
$remoteCommand += " attach -t $Session"
[string[]]$sshArguments = @(
    '-T', '-e', 'none', '-o', 'RequestTTY=no',
    '-p', [string]$Port
)
switch ($Authentication) {
    'Password' {
        $sshArguments += @(
            '-o', 'BatchMode=no', '-o', 'PubkeyAuthentication=no',
            '-o', 'PasswordAuthentication=yes',
            '-o', 'PreferredAuthentications=keyboard-interactive,password'
        )
    }
    'Auto' { $sshArguments += @('-o', 'BatchMode=no') }
    'PublicKey' { $sshArguments += @('-o', 'BatchMode=yes') }
}
if ($IdentityFile) { $sshArguments += @('-i', $IdentityFile) }
$sshArguments += @($Destination, $remoteCommand)

if (-not ('PsmuxNative.ConsoleRelay' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace PsmuxNative {
    public static class ConsoleRelay {
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern IntPtr GetStdHandle(int which);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool GetConsoleMode(IntPtr handle, out uint mode);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool SetConsoleMode(IntPtr handle, uint mode);
        [DllImport("kernel32.dll")] static extern uint GetConsoleCP();
        [DllImport("kernel32.dll")] static extern uint GetConsoleOutputCP();
        [DllImport("kernel32.dll", SetLastError=true)] static extern bool SetConsoleCP(uint cp);
        [DllImport("kernel32.dll", SetLastError=true)] static extern bool SetConsoleOutputCP(uint cp);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool ReadFile(IntPtr handle, byte[] bytes, uint length, out uint read, IntPtr overlapped);
        [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern IntPtr OpenThread(uint access, bool inherit, uint id);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool CancelSynchronousIo(IntPtr thread);
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);

        static void Check(bool ok, string action) {
            if (!ok) throw new Win32Exception(Marshal.GetLastWin32Error(), action);
        }

        public static int Run(string executable, string[] arguments) {
            IntPtr input = GetStdHandle(-10), output = GetStdHandle(-11);
            uint savedInput, savedOutput;
            Check(GetConsoleMode(input, out savedInput), "An interactive console input is required");
            Check(GetConsoleMode(output, out savedOutput), "An interactive console output is required");
            uint savedInputCP = GetConsoleCP(), savedOutputCP = GetConsoleOutputCP();
            var start = new ProcessStartInfo(executable) {
                UseShellExecute = false,
                RedirectStandardInput = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                // Retain the console so ssh.exe can open CONIN$/CONOUT$ for
                // its own hidden password/host-key/passphrase prompts.
                CreateNoWindow = false
            };
            start.ArgumentList.Add("-v");
            foreach (string argument in arguments) start.ArgumentList.Add(argument);
            using (var process = new Process { StartInfo = start })
            using (var ready = new ManualResetEventSlim(false))
            using (var authenticated = new ManualResetEventSlim(false)) {
                Thread reader = null;
                IntPtr readerHandle = IntPtr.Zero;
                int stopping = 0;
                Exception inputError = null;
                Task outputTask = null;
                Task diagnosticTask = null;
                var diagnostics = new StringBuilder();
                bool started = false;
                try {
                    Check(process.Start(), "Start ssh.exe");
                    started = true;
                    // Read diagnostics through an anonymous pipe, not a log file
                    // that ssh.exe may have opened with exclusive sharing.
                    diagnosticTask = Task.Run(() => {
                        string line;
                        while ((line = process.StandardError.ReadLine()) != null) {
                            diagnostics.AppendLine(line);
                            if (diagnostics.Length > 65536)
                                diagnostics.Remove(0, diagnostics.Length - 65536);
                            if (line.StartsWith("Authenticated to ", StringComparison.Ordinal) ||
                                line.StartsWith("debug1: Authentication succeeded (", StringComparison.Ordinal)) {
                                authenticated.Set();
                            } else if (!line.StartsWith("debug1:", StringComparison.Ordinal) &&
                                       !line.StartsWith("debug2:", StringComparison.Ordinal) &&
                                       !line.StartsWith("debug3:", StringComparison.Ordinal)) {
                                Console.Error.WriteLine(line);
                            }
                        }
                    });
                    diagnosticTask.ContinueWith(t => {
                        try { process.Kill(); } catch { }
                    }, TaskContinuationOptions.OnlyOnFaulted);
                    // During authentication nobody except ssh.exe reads the
                    // console. Hold stdout in the pipe until raw input is ready,
                    // so early terminal queries cannot be echoed locally.
                    while (!authenticated.Wait(50)) {
                        if (process.HasExited) {
                            diagnosticTask.GetAwaiter().GetResult();
                            if (authenticated.IsSet) break;
                            Console.Error.WriteLine("SSH did not complete authentication. Diagnostic output:");
                            Console.Error.WriteLine(diagnostics.ToString());
                            return process.ExitCode == 0 ? 1 : process.ExitCode;
                        }
                    }
                    // Raw VT input: no local echo, line editing, Ctrl+C handling,
                    // QuickEdit or window-event records. Ask the host for mouse input.
                    uint rawInput = (savedInput & ~0x004fu) | 0x0290u;
                    Check(SetConsoleCP(65001), "SetConsoleCP");
                    Check(SetConsoleOutputCP(65001), "SetConsoleOutputCP");
                    Check(SetConsoleMode(output, savedOutput | 0x000fu), "Enable VT output");
                    Check(SetConsoleMode(input, rawInput), "Enable raw VT input");

                    // Both directions bypass PowerShell's text pipeline and ssh's
                    // console-input translator. No decoding/line normalization.
                    Stream destination = Console.OpenStandardOutput();
                    outputTask = process.StandardOutput.BaseStream.CopyToAsync(destination);
                    Stream toSsh = process.StandardInput.BaseStream;
                    reader = new Thread(() => {
                        readerHandle = OpenThread(0x0001, false, GetCurrentThreadId());
                        if (readerHandle == IntPtr.Zero) {
                            inputError = new Win32Exception(Marshal.GetLastWin32Error(), "OpenThread");
                            ready.Set();
                            try { process.Kill(); } catch { }
                            return;
                        }
                        ready.Set();
                        var buffer = new byte[4096];
                        try {
                            while (Volatile.Read(ref stopping) == 0) {
                                uint count;
                                if (!ReadFile(input, buffer, (uint)buffer.Length, out count, IntPtr.Zero)) {
                                    int error = Marshal.GetLastWin32Error();
                                    if (Volatile.Read(ref stopping) != 0 || error == 995) break;
                                    throw new Win32Exception(error, "Read console input");
                                }
                                if (count == 0 || Volatile.Read(ref stopping) != 0) break;
                                toSsh.Write(buffer, 0, (int)count);
                                toSsh.Flush();
                            }
                        } catch (Exception error) {
                            if (Volatile.Read(ref stopping) == 0) {
                                inputError = error;
                                try { process.Kill(); } catch { }
                            }
                        }
                    });
                    reader.IsBackground = true;
                    reader.Name = "psmux-console-input";
                    reader.Start();
                    ready.Wait();
                    // A failed output relay must not leave the main thread waiting
                    // forever on a client whose stdout is no longer being drained.
                    outputTask.ContinueWith(t => {
                        try { process.Kill(); } catch { }
                    }, TaskContinuationOptions.OnlyOnFaulted);
                    process.WaitForExit();
                    Interlocked.Exchange(ref stopping, 1);
                    if (readerHandle != IntPtr.Zero) CancelSynchronousIo(readerHandle);
                    outputTask.GetAwaiter().GetResult();
                    diagnosticTask.GetAwaiter().GetResult();
                    destination.Flush();
                    if (inputError != null) throw new IOException("Console input relay failed", inputError);
                    if (process.ExitCode != 0) Console.Error.WriteLine(diagnostics.ToString());
                    return process.ExitCode;
                } finally {
                    Interlocked.Exchange(ref stopping, 1);
                    if (started) {
                        try { if (!process.HasExited) process.Kill(); } catch { }
                    }
                    // Repeated cancellation covers a read starting just after the
                    // first cancellation. Use a dedicated pwsh process regardless.
                    if (reader != null) {
                        for (int n = 0; n < 30 && reader.IsAlive; n++) {
                            if (readerHandle != IntPtr.Zero) CancelSynchronousIo(readerHandle);
                            reader.Join(50);
                        }
                    }
                    if (readerHandle != IntPtr.Zero) CloseHandle(readerHandle);
                    try {
                        Console.Write("\x1b[?1006l\x1b[?1002l\x1b[?1000l\x1b[?2004l\x1b[?1049l\x1b[0m\x1b[?25h");
                    } catch { }
                    SetConsoleMode(input, savedInput);
                    SetConsoleMode(output, savedOutput);
                    SetConsoleCP(savedInputCP);
                    SetConsoleOutputCP(savedOutputCP);
                    if (started) { try { process.WaitForExit(2000); } catch { } }
                    // The process must close stderr before the observer's event
                    // is disposed. Bound the wait on exceptional shutdown.
                    if (diagnosticTask != null) { try { diagnosticTask.Wait(2000); } catch { } }
                }
            }
        }
    }
}
'@
}
Write-Host "Connecting without a remote PTY ($Authentication authentication). Enter the SSH password when prompted. Detach: Ctrl+b, d."
try {
    $connectionExitCode = [PsmuxNative.ConsoleRelay]::Run($SshPath, $sshArguments)
    if ($connectionExitCode -ne 0) {
        Write-Warning "ssh.exe exited with code $connectionExitCode. Check the SSH diagnostic output above."
    }
    exit $connectionExitCode
} catch {
    [Console]::Error.WriteLine($_.Exception.ToString())
    exit 1
}
