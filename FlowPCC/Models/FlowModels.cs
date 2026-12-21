using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using Windows.UI;

namespace FlowPCC.Models;

// ============================================================
// Topologie Île-de-France (idf_topology.json)
// ============================================================
public sealed class TopologyRoot
{
    [JsonPropertyName("lines")]
    public List<TopologyLine> Lines { get; set; } = new();

    [JsonPropertyName("stops")]
    public List<TopologyStop> Stops { get; set; } = new();
}

public sealed class TopologyLine
{
    [JsonPropertyName("code")]
    public string Code { get; set; } = "";

    [JsonPropertyName("mode")]
    public string Mode { get; set; } = "";

    [JsonPropertyName("color_hex")]
    public string ColorHex { get; set; } = "3B82F6";
}

public sealed class TopologyStop
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = "";

    [JsonPropertyName("num_id")]
    public string NumId { get; set; } = "";

    [JsonPropertyName("line")]
    public string Line { get; set; } = "";

    [JsonPropertyName("mode")]
    public string Mode { get; set; } = "";

    [JsonPropertyName("name")]
    public string Name { get; set; } = "";

    [JsonPropertyName("lat")]
    public double Lat { get; set; }

    [JsonPropertyName("lon")]
    public double Lon { get; set; }
}

// ============================================================
// /api/live-trains
// ============================================================
public sealed class LiveTrainsResponse
{
    [JsonPropertyName("count")]
    public int Count { get; set; }

    [JsonPropertyName("mode")]
    public string Mode { get; set; } = "";

    [JsonPropertyName("updated_at")]
    public string? UpdatedAt { get; set; }

    [JsonPropertyName("trains")]
    public List<LiveTrain> Trains { get; set; } = new();
}

public sealed class LiveTrain
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = "";

    [JsonPropertyName("vehicle_journey_id")]
    public string VehicleJourneyId { get; set; } = "";

    [JsonPropertyName("line_code")]
    public string LineCode { get; set; } = "";

    [JsonPropertyName("mission_code")]
    public string? MissionCode { get; set; } = "";

    [JsonPropertyName("origin_name")]
    public string OriginName { get; set; } = "";

    [JsonPropertyName("terminus_name")]
    public string TerminusName { get; set; } = "";

    [JsonPropertyName("transport_type")]
    public string TransportType { get; set; } = "";

    [JsonPropertyName("color_hex")]
    public string ColorHex { get; set; } = "3B82F6";

    [JsonPropertyName("data_source")]
    public string DataSource { get; set; } = "";

    [JsonPropertyName("departure_time")]
    public string? DepartureTime { get; set; }

    [JsonPropertyName("arrival_time")]
    public string? ArrivalTime { get; set; }

    [JsonPropertyName("theoretical_arrival_time")]
    public string? TheoreticalArrivalTime { get; set; }

    [JsonPropertyName("last_live_update")]
    public long? LastLiveUpdate { get; set; }

    [JsonPropertyName("expires_at_ms")]
    public long ExpiresAtMs { get; set; }

    [JsonPropertyName("skipped_stops")]
    public List<string> SkippedStops { get; set; } = new();

    [JsonPropertyName("interrupted_segments")]
    public List<JsonElement> InterruptedSegments { get; set; } = new();

    [JsonPropertyName("stops")]
    public List<TrainStop> Stops { get; set; } = new();

    [JsonIgnore]
    public string RawJson { get; set; } = "";

    [JsonIgnore]
    public Color LineColor => ColorHelper.ParseHex(ColorHex);

    [JsonIgnore]
    public int DelaySeconds
    {
        get
        {
            if (ArrivalTime != null && TheoreticalArrivalTime != null)
            {
                var a = TimeUtils.ParseHhMmSs(ArrivalTime);
                var b = TimeUtils.ParseHhMmSs(TheoreticalArrivalTime);
                if (a.HasValue && b.HasValue)
                {
                    var diff = (int)Math.Round(TimeUtils.DiffSecondsWrap(a.Value, b.Value));
                    return diff;
                }
            }
            // Sinon max retard observé sur les arrêts
            int max = 0;
            foreach (var s in Stops)
            {
                var d = s.DelaySeconds;
                if (Math.Abs(d) > Math.Abs(max)) max = d;
            }
            return max;
        }
    }

    [JsonIgnore]
    public string DelayLabel
    {
        get
        {
            int s = DelaySeconds;
            if (Math.Abs(s) < 30) return "À l'heure";
            int min = (int)Math.Round(s / 60.0);
            if (min == 0) return s > 0 ? $"+{s}s" : $"{s}s";
            return min > 0 ? $"+{min} min" : $"{min} min";
        }
    }

    [JsonIgnore]
    public bool IsDelayed => DelaySeconds >= 60;

    [JsonIgnore]
    public bool HasIssues => IsDelayed || SkippedStops.Count > 0 || InterruptedSegments.Count > 0;

    [JsonIgnore]
    public string RouteLabel => $"{OriginName} → {TerminusName}";

    [JsonIgnore]
    public string FormattedDeparture => TimeUtils.FormatHhMmSs(DepartureTime);

    [JsonIgnore]
    public string FormattedArrival => TimeUtils.FormatHhMmSs(ArrivalTime);

    [JsonIgnore]
    public string ShortSource => DataSource switch
    {
        "live_siri" => "SIRI",
        "siri_unitary" => "SIRI-U",
        "simulated" => "SIM",
        _ => string.IsNullOrWhiteSpace(DataSource) ? "?" : DataSource
    };

    /// <summary>
    /// Interpole la position GPS réelle du train le long de ses arrêts ordonnés
    /// à l'instant simulé `simTimeSec` (secondes depuis minuit, heure de Paris).
    /// </summary>
    public TrainKinematics? ComputePosition(double simTimeSec)
    {
        if (Stops.Count == 0) return null;

        var timed = new List<(TrainStop Stop, double Arr, double Dep)>(Stops.Count);
        foreach (var s in Stops)
        {
            if (Math.Abs(s.Lat) < 1 || Math.Abs(s.Lon) < 1) continue;
            var arr = TimeUtils.ParseHhMmSs(s.ArrivalTime ?? s.BaseArrivalTime ?? s.DepartureTime ?? s.BaseDepartureTime);
            var dep = TimeUtils.ParseHhMmSs(s.DepartureTime ?? s.BaseDepartureTime ?? s.ArrivalTime ?? s.BaseArrivalTime);
            if (!arr.HasValue && !dep.HasValue) continue;
            double a = arr ?? dep!.Value;
            double d = dep ?? arr!.Value;
            timed.Add((s, a, d));
        }

        if (timed.Count == 0)
        {
            var first = Stops.FirstOrDefault(s => Math.Abs(s.Lat) > 1);
            if (first == null) return null;
            return new TrainKinematics(first.Lat, first.Lon, 0, first.Name, first.Name, "Inconnu", 0);
        }

        // Gère le passage minuit (ex: 23:55 -> 00:05)
        double baseSec = timed[0].Arr;
        double Normalize(double t)
        {
            double diff = t - baseSec;
            if (diff < -43200) return t + 86400;
            if (diff > 43200) return t - 86400;
            return t;
        }

        double nowN = simTimeSec;
        if (nowN - baseSec < -43200) nowN += 86400;
        else if (nowN - baseSec > 43200) nowN -= 86400;

        double firstArr = Normalize(timed[0].Arr);
        double lastArr = Normalize(timed[^1].Arr);

        if (nowN <= firstArr)
        {
            var s0 = timed[0].Stop;
            double h = timed.Count > 1 ? GeoUtils.BearingDeg(s0.Lat, s0.Lon, timed[1].Stop.Lat, timed[1].Stop.Lon) : 0;
            return new TrainKinematics(s0.Lat, s0.Lon, h, s0.Name, timed.Count > 1 ? timed[1].Stop.Name : s0.Name, "En attente départ", 0);
        }

        if (nowN >= lastArr)
        {
            var sl = timed[^1].Stop;
            double h = timed.Count > 1 ? GeoUtils.BearingDeg(timed[^2].Stop.Lat, timed[^2].Stop.Lon, sl.Lat, sl.Lon) : 0;
            return new TrainKinematics(sl.Lat, sl.Lon, h, sl.Name, sl.Name, "À terminus", 1.0);
        }

        for (int i = 0; i < timed.Count; i++)
        {
            double arr = Normalize(timed[i].Arr);
            double dep = Normalize(timed[i].Dep);
            if (dep < arr) dep = arr;

            // À quai
            if (nowN >= arr && nowN <= dep)
            {
                var st = timed[i].Stop;
                string next = i + 1 < timed.Count ? timed[i + 1].Stop.Name : st.Name;
                double h = i + 1 < timed.Count ? GeoUtils.BearingDeg(st.Lat, st.Lon, timed[i + 1].Stop.Lat, timed[i + 1].Stop.Lon) : 0;
                double prog = (nowN - firstArr) / Math.Max(1.0, lastArr - firstArr);
                return new TrainKinematics(st.Lat, st.Lon, h, st.Name, next, "À quai", prog);
            }

            // En trajet entre i et i+1
            if (i + 1 < timed.Count)
            {
                double nextArr = Normalize(timed[i + 1].Arr);
                if (nowN > dep && nowN < nextArr)
                {
                    double frac = (nowN - dep) / Math.Max(1.0, nextArr - dep);
                    var a = timed[i].Stop;
                    var b = timed[i + 1].Stop;
                    double lat = a.Lat + (b.Lat - a.Lat) * frac;
                    double lon = a.Lon + (b.Lon - a.Lon) * frac;
                    double h = GeoUtils.BearingDeg(a.Lat, a.Lon, b.Lat, b.Lon);
                    double prog = (nowN - firstArr) / Math.Max(1.0, lastArr - firstArr);
                    return new TrainKinematics(lat, lon, h, a.Name, b.Name, "En ligne", prog);
                }
            }
        }

        var last = timed[^1].Stop;
        return new TrainKinematics(last.Lat, last.Lon, 0, last.Name, last.Name, "En ligne", 0.5);
    }
}

public sealed record TrainKinematics(
    double Lat,
    double Lon,
    double BearingDeg,
    string CurrentStop,
    string NextStop,
    string Phase,
    double Progress);

public sealed class TrainStop
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = "";

    [JsonPropertyName("name")]
    public string Name { get; set; } = "";

    [JsonPropertyName("lat")]
    public double Lat { get; set; }

    [JsonPropertyName("lon")]
    public double Lon { get; set; }

    [JsonPropertyName("arrival_time")]
    public string? ArrivalTime { get; set; }

    [JsonPropertyName("base_arrival_time")]
    public string? BaseArrivalTime { get; set; }

    [JsonPropertyName("departure_time")]
    public string? DepartureTime { get; set; }

    [JsonPropertyName("base_departure_time")]
    public string? BaseDepartureTime { get; set; }

    [JsonPropertyName("skipped_stop")]
    public bool SkippedStop { get; set; }

    [JsonPropertyName("deleted_stop")]
    public bool DeletedStop { get; set; }

    [JsonIgnore]
    public int DelaySeconds
    {
        get
        {
            var real = TimeUtils.ParseHhMmSs(ArrivalTime ?? DepartureTime);
            var theo = TimeUtils.ParseHhMmSs(BaseArrivalTime ?? BaseDepartureTime);
            if (real.HasValue && theo.HasValue)
                return (int)Math.Round(TimeUtils.DiffSecondsWrap(real.Value, theo.Value));
            return 0;
        }
    }

    [JsonIgnore]
    public string DisplayTime => TimeUtils.FormatHhMmSs(ArrivalTime ?? DepartureTime ?? BaseArrivalTime ?? BaseDepartureTime);

    [JsonIgnore]
    public string BaseDisplayTime => TimeUtils.FormatHhMmSs(BaseArrivalTime ?? BaseDepartureTime);

    [JsonIgnore]
    public string DelayBadge
    {
        get
        {
            if (DeletedStop) return "SUPPR.";
            if (SkippedStop) return "NON DESS.";
            int s = DelaySeconds;
            if (Math.Abs(s) < 30) return "0'";
            int m = (int)Math.Round(s / 60.0);
            if (m == 0) return s > 0 ? $"+{s}s" : $"{s}s";
            return m > 0 ? $"+{m}'" : $"{m}'";
        }
    }
}

// ============================================================
// /api/health
// ============================================================
public sealed class HealthSnapshot
{
    public string Status { get; set; } = "offline";
    public string Engine { get; set; } = "";
    public string CacheAge { get; set; } = "";
    public int ConnectedClients { get; set; }
    public int LiveTrainsCount { get; set; }
    public int TimetablesCached { get; set; }
    public string LastUpdate { get; set; } = "";
    public long LatencyMs { get; set; }
    public List<QuotaEntry> Quotas { get; set; } = new();
    public List<QuotaEntry> RegionalQuotas { get; set; } = new();
}

public sealed class QuotaEntry
{
    public string Key { get; set; } = "";
    public string Label { get; set; } = "";
    public long LocalUsed { get; set; }
    public long LocalLimit { get; set; }
    public long? RemoteRemaining { get; set; }
    public long? RemoteLimit { get; set; }
    public bool CircuitOpen { get; set; }

    public double UsagePercent => LocalLimit > 0 ? Math.Clamp((double)LocalUsed / LocalLimit * 100.0, 0, 100) : 0;
    public string UsageLabel => $"{LocalUsed:N0} / {LocalLimit:N0}";
}

// ============================================================
// Perturbations & messages écrans
// ============================================================
public sealed class TrafficItem
{
    public string Id { get; set; } = "";
    public string Line { get; set; } = "";
    public string Severity { get; set; } = "";
    public string Title { get; set; } = "";
    public string Message { get; set; } = "";
    public string Status { get; set; } = "";
}

public sealed class ScreenMessageItem
{
    public string Line { get; set; } = "";
    public string Title { get; set; } = "";
    public string Body { get; set; } = "";
    public string Severity { get; set; } = "";
}

// ============================================================
// Utilitaires
// ============================================================
public static class TimeUtils
{
    private static readonly TimeZoneInfo ParisTz = GetParisTz();

    private static TimeZoneInfo GetParisTz()
    {
        try { return TimeZoneInfo.FindSystemTimeZoneById("Romance Standard Time"); }
        catch { return TimeZoneInfo.Utc; }
    }

    public static DateTime NowParis() => TimeZoneInfo.ConvertTimeFromUtc(DateTime.UtcNow, ParisTz);

    public static double SecondsOfDayParis()
    {
        var now = NowParis();
        return now.TimeOfDay.TotalSeconds;
    }

    public static double? ParseHhMmSs(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw) || raw.Length < 4) return null;
        string s = raw.Trim();
        if (s.Contains('T') && s.Length >= 15)
        {
            var idx = s.IndexOf('T');
            s = s[(idx + 1)..];
        }
        s = s.Replace(":", "");
        if (s.Length < 4) return null;
        if (!int.TryParse(s[..2], NumberStyles.Integer, CultureInfo.InvariantCulture, out int h)) return null;
        if (!int.TryParse(s.Substring(2, 2), NumberStyles.Integer, CultureInfo.InvariantCulture, out int m)) return null;
        int sec = 0;
        if (s.Length >= 6)
            int.TryParse(s.Substring(4, 2), NumberStyles.Integer, CultureInfo.InvariantCulture, out sec);
        return h * 3600 + m * 60 + sec;
    }

    public static string FormatHhMmSs(string? raw)
    {
        var sec = ParseHhMmSs(raw);
        if (!sec.HasValue) return "--:--";
        return FormatSeconds(sec.Value);
    }

    public static string FormatSeconds(double totalSeconds)
    {
        double wrapped = ((totalSeconds % 86400) + 86400) % 86400;
        var ts = TimeSpan.FromSeconds(wrapped);
        return $"{ts.Hours:00}:{ts.Minutes:00}:{ts.Seconds:00}";
    }

    public static double DiffSecondsWrap(double actual, double baseSec)
    {
        double d = actual - baseSec;
        if (d > 43200) d -= 86400;
        if (d < -43200) d += 86400;
        return d;
    }
}

public static class GeoUtils
{
    public static double BearingDeg(double lat1, double lon1, double lat2, double lon2)
    {
        double dLon = (lon2 - lon1) * Math.PI / 180.0;
        double r1 = lat1 * Math.PI / 180.0;
        double r2 = lat2 * Math.PI / 180.0;
        double y = Math.Sin(dLon) * Math.Cos(r2);
        double x = Math.Cos(r1) * Math.Sin(r2) - Math.Sin(r1) * Math.Cos(r2) * Math.Cos(dLon);
        double brng = Math.Atan2(y, x) * 180.0 / Math.PI;
        return (brng + 360.0) % 360.0;
    }

    public static double DistSq(double lat1, double lon1, double lat2, double lon2)
    {
        double dLat = lat1 - lat2;
        double dLon = (lon1 - lon2) * 0.66; // correction cos(48.85°)
        return dLat * dLat + dLon * dLon;
    }
}

public static class ColorHelper
{
    public static Color ParseHex(string? hex)
    {
        if (string.IsNullOrWhiteSpace(hex)) return Color.FromArgb(255, 59, 130, 246);
        string h = hex.Trim().TrimStart('#');
        if (h.Length == 6 && uint.TryParse(h, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out uint rgb))
        {
            return Color.FromArgb(255, (byte)((rgb >> 16) & 0xFF), (byte)((rgb >> 8) & 0xFF), (byte)(rgb & 0xFF));
        }
        return Color.FromArgb(255, 59, 130, 246);
    }
}

// ============================================================
// LM Studio / IA (/api/llm/status & /api/llm/compare)
// ============================================================
public sealed class LlmStatusSnapshot
{
    public bool Enabled { get; set; }
    public string BaseUrl { get; set; } = "";
    public string Model { get; set; } = "";
    public int MaxConcurrency { get; set; }
    public bool CycleRunning { get; set; }
    public int InFlight { get; set; }
    public int QueueSize { get; set; }
    public int BatchCount { get; set; }
    public long AvgLatencyMs { get; set; }
    public long TotalOk { get; set; }
    public long TotalHashHits { get; set; }
    public long TotalFallbacks { get; set; }
    public long TotalErrors { get; set; }
}

public sealed class LlmBatchCompare
{
    [JsonPropertyName("batch_id")]
    public string BatchId { get; set; } = "";

    [JsonPropertyName("region")]
    public string Region { get; set; } = "";

    [JsonPropertyName("priority")]
    public int Priority { get; set; }

    [JsonPropertyName("priority_label")]
    public string PriorityLabel { get; set; } = "";

    [JsonPropertyName("lines")]
    public List<string> Lines { get; set; } = new();

    [JsonPropertyName("status")]
    public string Status { get; set; } = "";

    [JsonPropertyName("latency_ms")]
    public long LatencyMs { get; set; }

    [JsonPropertyName("train_count")]
    public int TrainCount { get; set; }

    [JsonPropertyName("traffic_count")]
    public int TrafficCount { get; set; }

    [JsonPropertyName("error")]
    public string? Error { get; set; }

    [JsonPropertyName("raw_input_json")]
    public string RawInputJson { get; set; } = "";

    [JsonPropertyName("llm_output_json")]
    public string LlmOutputJson { get; set; } = "";

    [JsonIgnore]
    public string SummaryLine => $"{Status.ToUpperInvariant()} • {LatencyMs} ms • {TrainCount} tr / {TrafficCount} tf";
}
