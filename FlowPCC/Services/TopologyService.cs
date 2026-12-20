using System.Text.Json;
using FlowPCC.Models;
using Windows.UI;

namespace FlowPCC.Services;

public sealed class MapSegment
{
    public double Lat1 { get; init; }
    public double Lon1 { get; init; }
    public double Lat2 { get; init; }
    public double Lon2 { get; init; }
    public string Line { get; init; } = "";
    public string Mode { get; init; } = "";
    public Color Color { get; init; }
}

public sealed class TopologyService
{
    public List<TopologyLine> Lines { get; private set; } = new();
    public List<TopologyStop> Stops { get; private set; } = new();
    public List<MapSegment> Segments { get; private set; } = new();
    public Dictionary<string, Color> LineColors { get; private set; } = new(StringComparer.OrdinalIgnoreCase);

    public bool IsLoaded => Stops.Count > 0;

    public void Load()
    {
        var path = FindTopologyPath();
        if (path == null || !File.Exists(path)) return;

        var json = File.ReadAllText(path);
        var root = JsonSerializer.Deserialize<TopologyRoot>(json);
        if (root == null) return;

        Lines = root.Lines;
        Stops = root.Stops;
        LineColors.Clear();
        foreach (var l in Lines)
            LineColors[l.Code] = ColorHelper.ParseHex(l.ColorHex);

        // Construit des segments visuels propres par ligne via plus-proche-voisin avec seuil
        var segs = new List<MapSegment>(Stops.Count * 2);
        var byLine = Stops
            .Where(s => s.Lat > 48.0 && s.Lat < 49.5 && s.Lon > 1.3 && s.Lon < 3.6)
            .GroupBy(s => (s.Line, s.Mode));

        foreach (var grp in byLine)
        {
            var pts = grp.ToList();
            if (pts.Count < 2) continue;
            var color = LineColors.TryGetValue(grp.Key.Line, out var c)
                ? c
                : Color.FromArgb(255, 100, 120, 150);

            // Seuil max de distance (evite de relier deux branches eloignees)
            double maxDistSq = grp.Key.Mode switch
            {
                "metro" => 0.00055,
                "tram" => 0.0008,
                "rer" => 0.0085,
                "transilien" => 0.014,
                _ => 0.006
            };

            var seen = new HashSet<(int, int)>();
            for (int i = 0; i < pts.Count; i++)
            {
                // 2 voisins les plus proches pour representer aussi les fourches/branches
                var nearest = new List<(int idx, double d2)>(4);
                for (int j = 0; j < pts.Count; j++)
                {
                    if (i == j) continue;
                    double d2 = GeoUtils.DistSq(pts[i].Lat, pts[i].Lon, pts[j].Lat, pts[j].Lon);
                    if (d2 <= maxDistSq && d2 > 1e-10)
                        nearest.Add((j, d2));
                }
                nearest.Sort((a, b) => a.d2.CompareTo(b.d2));
                foreach (var (j, _) in nearest.Take(2))
                {
                    int a = Math.Min(i, j);
                    int b = Math.Max(i, j);
                    if (!seen.Add((a, b))) continue;
                    segs.Add(new MapSegment
                    {
                        Lat1 = pts[a].Lat,
                        Lon1 = pts[a].Lon,
                        Lat2 = pts[b].Lat,
                        Lon2 = pts[b].Lon,
                        Line = grp.Key.Line,
                        Mode = grp.Key.Mode,
                        Color = color
                    });
                }
            }
        }
        Segments = segs;
    }

    private static string? FindTopologyPath()
    {
        var candidates = new[]
        {
            Path.Combine(AppContext.BaseDirectory, "idf_topology.json"),
            Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "..", "..", "..", "..", "FlowServerRust", "data", "idf_topology.json")),
            @"C:\Users\PC-Maison\Documents\GitHub\Flow\FlowServerRust\data\idf_topology.json"
        };
        return candidates.FirstOrDefault(File.Exists);
    }
}
