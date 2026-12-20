using System.Collections.Concurrent;
using System.Diagnostics;

namespace FlowPCC.Services;

public sealed record ProcStatus(bool Running, int Pid, double RamMb, string Mode);

public sealed class ServerProcessService
{
    private Process? _managedFlowProcess;
    private Process? _managedCaddyProcess;
    private readonly ConcurrentQueue<string> _logQueue = new();
    private const int MaxBufferedLogs = 2000;

    public string ServerDir { get; } = @"C:\Users\PC-Maison\Documents\GitHub\Flow\FlowServerRust";
    public string ExePath => Path.Combine(ServerDir, "target", "release", "flow-server.exe");
    public string CaddyConfigPath => Path.Combine(ServerDir, "Caddyfile.windows");

    public event Action<string>? LogReceived;

    public ProcStatus GetStatus() => InspectProcess("flow-server", _managedFlowProcess);
    public ProcStatus GetCaddyStatus() => InspectProcess("caddy", _managedCaddyProcess);

    private static ProcStatus InspectProcess(string name, Process? managed)
    {
        try
        {
            var procs = Process.GetProcessesByName(name);
            if (procs.Length == 0) return new ProcStatus(false, 0, 0, "Arrêté");
            var p = procs[0];
            double ramMb = p.WorkingSet64 / (1024.0 * 1024.0);
            string mode = (managed != null && !managed.HasExited && managed.Id == p.Id)
                ? "Géré par PCC"
                : "Externe";
            return new ProcStatus(true, p.Id, ramMb, mode);
        }
        catch
        {
            return new ProcStatus(false, 0, 0, "Inconnu");
        }
    }

    public List<string> GetBufferedLogs() => _logQueue.ToList();

    // ============================================================
    // flow-server.exe (Rust High-RAM)
    // ============================================================
    public void StartHighRam()
    {
        if (GetStatus().Running)
        {
            AppendLog("[PCC] flow-server.exe est déjà en cours d'exécution.");
            return;
        }
        if (!File.Exists(ExePath))
        {
            AppendLog($"[PCC] ERREUR: Binaire introuvable : {ExePath}");
            return;
        }

        var psi = new ProcessStartInfo
        {
            FileName = ExePath,
            WorkingDirectory = ServerDir,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };
        psi.Environment["PORT"] = "3001";
        psi.Environment["RAM_ONLY_CACHE"] = "1";
        psi.Environment["MAX_DEPARTURES_CACHE_ENTRIES"] = "100000";
        psi.Environment["MAX_JOURNEYS_CACHE_ENTRIES"] = "20000";
        psi.Environment["MAX_CONCURRENT_REQUESTS"] = "32";
        psi.Environment["MAX_LOG_LINES"] = "50000";

        var p = new Process { StartInfo = psi, EnableRaisingEvents = true };
        p.OutputDataReceived += (_, e) => { if (e.Data != null) AppendLog(e.Data); };
        p.ErrorDataReceived += (_, e) => { if (e.Data != null) AppendLog($"[ERR] {e.Data}"); };
        p.Exited += (_, _) => AppendLog("[PCC] Processus flow-server.exe arrêté.");

        p.Start();
        p.BeginOutputReadLine();
        p.BeginErrorReadLine();
        _managedFlowProcess = p;
        AppendLog($"[PCC] flow-server.exe démarré (PID {p.Id}) en mode High-RAM.");
    }

    public void StopAll() => KillByName("flow-server", ref _managedFlowProcess);

    public async Task RestartHighRamAsync()
    {
        StopAll();
        await Task.Delay(700);
        StartHighRam();
    }

    // ============================================================
    // caddy.exe (HTTPS Reverse Proxy)
    // ============================================================
    public void StartCaddy()
    {
        if (GetCaddyStatus().Running)
        {
            AppendLog("[PCC] Caddy est déjà en cours d'exécution.");
            return;
        }
        var caddyExe = FindCaddyExe();
        if (caddyExe == null)
        {
            AppendLog("[PCC] ERREUR: caddy.exe introuvable dans le PATH ou WinGet.");
            return;
        }
        if (!File.Exists(CaddyConfigPath))
        {
            AppendLog($"[PCC] ERREUR: Caddyfile introuvable : {CaddyConfigPath}");
            return;
        }

        var psi = new ProcessStartInfo
        {
            FileName = caddyExe,
            Arguments = $"run --config \"{CaddyConfigPath}\"",
            WorkingDirectory = ServerDir,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };

        var p = new Process { StartInfo = psi, EnableRaisingEvents = true };
        p.OutputDataReceived += (_, e) => { if (e.Data != null) AppendLog($"[CADDY] {e.Data}"); };
        p.ErrorDataReceived += (_, e) => { if (e.Data != null) AppendLog($"[CADDY] {e.Data}"); };
        p.Exited += (_, _) => AppendLog("[PCC] Processus caddy.exe arrêté.");

        p.Start();
        p.BeginOutputReadLine();
        p.BeginErrorReadLine();
        _managedCaddyProcess = p;
        AppendLog($"[PCC] Caddy HTTPS démarré (PID {p.Id}).");
    }

    public void StopCaddy() => KillByName("caddy", ref _managedCaddyProcess);

    public async Task RestartCaddyAsync()
    {
        StopCaddy();
        await Task.Delay(600);
        StartCaddy();
    }

    // ============================================================
    // Contrôle global (flow-server + Caddy)
    // ============================================================
    public void StartStack()
    {
        StartHighRam();
        StartCaddy();
    }

    public void StopStack()
    {
        StopCaddy();
        StopAll();
    }

    private void KillByName(string name, ref Process? managed)
    {
        try
        {
            foreach (var p in Process.GetProcessesByName(name))
            {
                p.Kill(true);
                p.WaitForExit(3000);
                AppendLog($"[PCC] Processus {name} (PID {p.Id}) stoppé.");
            }
            managed = null;
        }
        catch (Exception ex)
        {
            AppendLog($"[PCC] Erreur lors de l'arrêt de {name} : {ex.Message}");
        }
    }

    private static string? FindCaddyExe()
    {
        var pathEnv = Environment.GetEnvironmentVariable("PATH", EnvironmentVariableTarget.Machine)
                      + ";" + Environment.GetEnvironmentVariable("PATH", EnvironmentVariableTarget.User);
        foreach (var dir in pathEnv.Split(';', StringSplitOptions.RemoveEmptyEntries))
        {
            var candidate = Path.Combine(dir.Trim(), "caddy.exe");
            if (File.Exists(candidate)) return candidate;
        }
        var wingetDir = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Microsoft", "WinGet", "Packages");
        if (Directory.Exists(wingetDir))
        {
            return Directory.GetFiles(wingetDir, "caddy.exe", SearchOption.AllDirectories).FirstOrDefault();
        }
        return null;
    }

    private void AppendLog(string line)
    {
        _logQueue.Enqueue(line);
        while (_logQueue.Count > MaxBufferedLogs && _logQueue.TryDequeue(out _)) { }
        LogReceived?.Invoke(line);
    }
}
