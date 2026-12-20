using System.Diagnostics;
using System.Text.Json;
using FlowPCC.Models;

namespace FlowPCC.Services;

public sealed class FlowApiService
{
    private readonly HttpClient _http;
    public string BaseUrl { get; set; } = "http://127.0.0.1:3001";

    public FlowApiService()
    {
        _http = new HttpClient
        {
            Timeout = TimeSpan.FromSeconds(8)
        };
    }

    private string Url(string path) => $"{BaseUrl.TrimEnd('/')}{path}";

    public async Task<HealthSnapshot> GetHealthAsync(CancellationToken ct = default)
    {
        var sw = Stopwatch.StartNew();
        var snap = new HealthSnapshot();
        try
        {
            var raw = await _http.GetStringAsync(Url("/api/health"), ct);
            sw.Stop();
            snap.LatencyMs = sw.ElapsedMilliseconds;

            using var doc = JsonDocument.Parse(raw);
            var root = doc.RootElement;
            snap.Status = GetStr(root, "status") ?? "ok";
            snap.Engine = GetStr(root, "engine") ?? "rust";
            snap.CacheAge = GetStr(root, "cacheAge") ?? "";
            snap.ConnectedClients = GetInt(root, "connectedClients");
            snap.LiveTrainsCount = GetInt(root, "live_trains_count");
            snap.TimetablesCached = GetInt(root, "timetables_cached_on_disk");
            snap.LastUpdate = GetStr(root, "lastUpdate") ?? "";

            if (root.TryGetProperty("quotas", out var qObj) && qObj.ValueKind == JsonValueKind.Object)
            {
                var seen = new HashSet<string>();
                foreach (var prop in qObj.EnumerateObject())
                {
                    if (prop.Value.ValueKind != JsonValueKind.Object) continue;
                    string label = GetStr(prop.Value, "label") ?? prop.Name;
                    if (!seen.Add(label)) continue; // évite les alias navitiaGeneric/navitiaGeneral
                    snap.Quotas.Add(new QuotaEntry
                    {
                        Key = prop.Name,
                        Label = label,
                        LocalUsed = GetLong(prop.Value, "localUsed"),
                        LocalLimit = GetLong(prop.Value, "localLimit"),
                        RemoteRemaining = TryGetLong(prop.Value, "remoteRemaining"),
                        RemoteLimit = TryGetLong(prop.Value, "remoteLimit"),
                        CircuitOpen = GetBool(prop.Value, "circuitOpen")
                    });
                }
            }

            if (root.TryGetProperty("regional_quotas", out var rqObj) && rqObj.ValueKind == JsonValueKind.Object)
            {
                foreach (var prop in rqObj.EnumerateObject())
                {
                    if (prop.Value.ValueKind != JsonValueKind.Object) continue;
                    snap.RegionalQuotas.Add(new QuotaEntry
                    {
                        Key = prop.Name,
                        Label = GetStr(prop.Value, "label") ?? prop.Name,
                        LocalUsed = GetLong(prop.Value, "localUsed"),
                        LocalLimit = GetLong(prop.Value, "localLimit"),
                        CircuitOpen = GetBool(prop.Value, "circuitOpen")
                    });
                }
            }
        }
        catch
        {
            sw.Stop();
            snap.Status = "offline";
            snap.LatencyMs = sw.ElapsedMilliseconds;
        }
        return snap;
    }

    public async Task<LiveTrainsResponse> GetLiveTrainsAsync(CancellationToken ct = default)
    {
        var raw = await _http.GetStringAsync(Url("/api/live-trains"), ct);
        using var doc = JsonDocument.Parse(raw);
        var root = doc.RootElement;

        var res = new LiveTrainsResponse
        {
            Count = GetInt(root, "count"),
            Mode = GetStr(root, "mode") ?? "",
            UpdatedAt = GetStr(root, "updated_at")
        };

        if (root.TryGetProperty("trains", out var arr) && arr.ValueKind == JsonValueKind.Array)
        {
            var opts = new JsonSerializerOptions { PropertyNameCaseInsensitive = true };
            foreach (var el in arr.EnumerateArray())
            {
                var train = el.Deserialize<LiveTrain>(opts);
                if (train == null) continue;
                train.RawJson = JsonSerializer.Serialize(el, new JsonSerializerOptions { WriteIndented = true });
                res.Trains.Add(train);
            }
        }
        return res;
    }

    public async Task<List<TrafficItem>> GetTrafficAsync(CancellationToken ct = default)
    {
        var list = new List<TrafficItem>();
        var raw = await _http.GetStringAsync(Url("/api/traffic"), ct);
        using var doc = JsonDocument.Parse(raw);
        JsonElement arr = doc.RootElement;
        if (arr.ValueKind == JsonValueKind.Object)
        {
            if (arr.TryGetProperty("disruptions", out var d)) arr = d;
            else if (arr.TryGetProperty("data", out var d2)) arr = d2;
        }
        if (arr.ValueKind != JsonValueKind.Array) return list;

        foreach (var el in arr.EnumerateArray())
        {
            string title = GetStr(el, "title") ?? GetStr(el, "cause") ?? "";
            string msg = GetStr(el, "message") ?? GetStr(el, "text") ?? "";
            if (string.IsNullOrWhiteSpace(title) && el.TryGetProperty("messages", out var msgs) && msgs.ValueKind == JsonValueKind.Array && msgs.GetArrayLength() > 0)
            {
                var m0 = msgs[0];
                if (m0.TryGetProperty("text", out var txt)) msg = txt.GetString() ?? "";
            }
            string severity = "";
            if (el.TryGetProperty("severity", out var sev))
            {
                severity = sev.ValueKind == JsonValueKind.String
                    ? sev.GetString() ?? ""
                    : GetStr(sev, "name") ?? GetStr(sev, "effect") ?? "";
            }
            string line = GetStr(el, "line") ?? GetStr(el, "line_code") ?? "";
            if (string.IsNullOrWhiteSpace(line) && el.TryGetProperty("impacted_objects", out var imp) && imp.ValueKind == JsonValueKind.Array && imp.GetArrayLength() > 0)
            {
                var obj = imp[0];
                if (obj.TryGetProperty("pt_object", out var pt))
                    line = GetStr(pt, "name") ?? "";
            }
            list.Add(new TrafficItem
            {
                Id = GetStr(el, "id") ?? "",
                Line = line,
                Severity = severity,
                Title = string.IsNullOrWhiteSpace(title) ? "Perturbation" : title,
                Message = StripHtml(msg),
                Status = GetStr(el, "status") ?? ""
            });
        }
        return list;
    }

    public async Task<List<ScreenMessageItem>> GetScreenMessagesAsync(CancellationToken ct = default)
    {
        var list = new List<ScreenMessageItem>();
        var raw = await _http.GetStringAsync(Url("/api/screen-messages"), ct);
        using var doc = JsonDocument.Parse(raw);
        JsonElement arr = doc.RootElement;
        if (arr.ValueKind == JsonValueKind.Object && arr.TryGetProperty("messages", out var m))
            arr = m;
        if (arr.ValueKind != JsonValueKind.Array) return list;

        foreach (var el in arr.EnumerateArray())
        {
            list.Add(new ScreenMessageItem
            {
                Line = GetStr(el, "line") ?? GetStr(el, "lineCode") ?? GetStr(el, "line_code") ?? "",
                Title = GetStr(el, "title") ?? GetStr(el, "summary") ?? "Message écran",
                Body = StripHtml(GetStr(el, "message") ?? GetStr(el, "content") ?? GetStr(el, "text") ?? ""),
                Severity = GetStr(el, "severity") ?? GetStr(el, "category") ?? ""
            });
        }
        return list;
    }

    public async Task<List<string>> GetServerLogsAsync(CancellationToken ct = default)
    {
        try
        {
            var raw = await _http.GetStringAsync(Url("/api/logs"), ct);
            using var doc = JsonDocument.Parse(raw);
            JsonElement arr = doc.RootElement;
            if (arr.ValueKind == JsonValueKind.Object && arr.TryGetProperty("logs", out var l))
                arr = l;
            if (arr.ValueKind == JsonValueKind.Array)
                return arr.EnumerateArray().Select(e => e.GetString() ?? e.ToString()).ToList();
            return new List<string> { raw };
        }
        catch (Exception ex)
        {
            return new List<string> { $"[PCC] /api/logs indisponible (auth admin requise ou hors ligne) : {ex.Message}" };
        }
    }

    public async Task<string> TriggerActionAsync(string action, string? adminKey = null)
    {
        using var req = new HttpRequestMessage(HttpMethod.Post, Url($"/api/admin/trigger/{action}"));
        if (!string.IsNullOrWhiteSpace(adminKey))
            req.Headers.TryAddWithoutValidation("x-admin-key", adminKey);
        var resp = await _http.SendAsync(req);
        var body = await resp.Content.ReadAsStringAsync();
        return $"HTTP {(int)resp.StatusCode} — {body}";
    }

    public async Task<LlmStatusSnapshot> GetLlmStatusAsync(CancellationToken ct = default)
    {
        var snap = new LlmStatusSnapshot();
        var raw = await _http.GetStringAsync(Url("/api/llm/status"), ct);
        using var doc = JsonDocument.Parse(raw);
        var r = doc.RootElement;
        snap.Enabled = GetBool(r, "enabled");
        snap.BaseUrl = GetStr(r, "base_url") ?? "";
        snap.Model = GetStr(r, "model") ?? "";
        snap.MaxConcurrency = GetInt(r, "max_concurrency");
        snap.CycleRunning = GetBool(r, "cycle_running");
        snap.InFlight = GetInt(r, "in_flight");
        snap.QueueSize = GetInt(r, "queue_size");
        snap.BatchCount = GetInt(r, "batch_count");
        snap.AvgLatencyMs = GetLong(r, "avg_latency_ms");
        snap.TotalOk = GetLong(r, "total_ok");
        snap.TotalHashHits = GetLong(r, "total_hash_hits");
        snap.TotalFallbacks = GetLong(r, "total_fallbacks");
        snap.TotalErrors = GetLong(r, "total_errors");
        return snap;
    }

    public async Task<List<LlmBatchCompare>> GetLlmCompareAsync(CancellationToken ct = default)
    {
        var list = new List<LlmBatchCompare>();
        var raw = await _http.GetStringAsync(Url("/api/llm/compare"), ct);
        using var doc = JsonDocument.Parse(raw);
        if (doc.RootElement.TryGetProperty("batches", out var arr) && arr.ValueKind == JsonValueKind.Array)
        {
            var opts = new JsonSerializerOptions { PropertyNameCaseInsensitive = true };
            foreach (var el in arr.EnumerateArray())
            {
                var item = el.Deserialize<LlmBatchCompare>(opts);
                if (item != null) list.Add(item);
            }
        }
        return list;
    }

    public async Task<string> TriggerLlmCycleAsync()
    {
        using var req = new HttpRequestMessage(HttpMethod.Post, Url("/api/llm/trigger"));
        var resp = await _http.SendAsync(req);
        var body = await resp.Content.ReadAsStringAsync();
        return $"HTTP {(int)resp.StatusCode} — {body}";
    }

    private static string StripHtml(string s)
    {
        if (string.IsNullOrEmpty(s)) return "";
        return System.Text.RegularExpressions.Regex.Replace(s, "<[^>]+>", " ").Replace("  ", " ").Trim();
    }

    private static string? GetStr(JsonElement el, string prop)
        => el.TryGetProperty(prop, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;

    private static int GetInt(JsonElement el, string prop)
        => el.TryGetProperty(prop, out var v) && v.ValueKind == JsonValueKind.Number && v.TryGetInt32(out int i) ? i : 0;

    private static long GetLong(JsonElement el, string prop)
        => el.TryGetProperty(prop, out var v) && v.ValueKind == JsonValueKind.Number && v.TryGetInt64(out long i) ? i : 0;

    private static long? TryGetLong(JsonElement el, string prop)
        => el.TryGetProperty(prop, out var v) && v.ValueKind == JsonValueKind.Number && v.TryGetInt64(out long i) ? i : null;

    private static bool GetBool(JsonElement el, string prop)
        => el.TryGetProperty(prop, out var v) && v.ValueKind == JsonValueKind.True;
}
