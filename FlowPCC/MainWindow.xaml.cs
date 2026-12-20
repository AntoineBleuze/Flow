using FlowPCC.Models;
using FlowPCC.Services;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.Foundation;
using Windows.UI;

namespace FlowPCC;

public sealed partial class MainWindow : Window
{
    private readonly FlowApiService _api = new();
    private readonly ServerProcessService _proc = new();
    private readonly TopologyService _topo = new();

    private readonly DispatcherTimer _pollTimer = new();
    private readonly DispatcherTimer _simTimer = new();

    private List<LiveTrain> _trains = new();
    private List<TrafficItem> _traffic = new();
    private List<ScreenMessageItem> _screens = new();
    private List<string> _serverLogs = new();
    private List<LlmBatchCompare> _llmBatches = new();
    private LiveTrain? _selectedTrain;

    // État carte / simulation
    private double _centerLat = 48.8566;
    private double _centerLon = 2.3522;
    private double _zoom = 1.0; // 1.0 = IDF complète
    private bool _isDragging;
    private Point _dragStart;
    private double _dragStartLat;
    private double _dragStartLon;

    private bool _simPlaying = true;
    private double _simSpeed = 1.0;
    private double _simOffsetSeconds = 0.0;
    private DateTime _lastTickUtc = DateTime.UtcNow;

    // Cache de la couche carte statique (lignes + gares) pour éviter de redessiner 1872 gares toutes les 100ms
    private bool _staticMapDirty = true;
    private bool _isPolling;

    public MainWindow()
    {
        InitializeComponent();
        Title = "Flow PCC — Poste de Commandement";

        _topo.Load();
        _proc.LogReceived += _ => DispatcherQueue.TryEnqueue(RefreshLogsViewIfVisible);

        // Polling API toutes les 4s
        _pollTimer.Interval = TimeSpan.FromSeconds(4);
        _pollTimer.Tick += async (_, _) => await PollAllAsync();
        _pollTimer.Start();

        // Animation simulation carte toutes les 100ms (10 FPS fluides et ultra légers CPU)
        _simTimer.Interval = TimeSpan.FromMilliseconds(100);
        _simTimer.Tick += SimTimer_Tick;
        _simTimer.Start();

        // Premier chargement immédiat
        _ = PollAllAsync();
        _ = RefreshTrafficAndScreensAsync();
    }

    // ============================================================
    // Navigation & Barre supérieure
    // ============================================================
    private void NavView_SelectionChanged(NavigationView sender, NavigationViewSelectionChangedEventArgs args)
    {
        var tag = (args.SelectedItemContainer as NavigationViewItem)?.Tag?.ToString() ?? "dashboard";
        DashboardView.Visibility = tag == "dashboard" ? Visibility.Visible : Visibility.Collapsed;
        MapView.Visibility = tag == "map" ? Visibility.Visible : Visibility.Collapsed;
        TrainsView.Visibility = tag == "trains" ? Visibility.Visible : Visibility.Collapsed;
        DataView.Visibility = tag == "data" ? Visibility.Visible : Visibility.Collapsed;
        LlmView.Visibility = tag == "llm" ? Visibility.Visible : Visibility.Collapsed;

        if (tag == "map") RedrawMap();
        if (tag == "data") RefreshDataTab();
        if (tag == "llm") _ = RefreshLlmAsync();
    }

    private async void TargetSelector_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_api == null) return;
        if (TargetSelector.SelectedItem is ComboBoxItem item && item.Tag is string url)
        {
            _api.BaseUrl = url;
            await PollAllAsync();
            await RefreshTrafficAndScreensAsync();
        }
    }

    private async void RefreshNow_Click(object sender, RoutedEventArgs e)
    {
        await PollAllAsync();
        await RefreshTrafficAndScreensAsync();
    }

    // ============================================================
    // Polling serveur & mise à jour UI
    // ============================================================
    private async Task PollAllAsync()
    {
        if (_isPolling) return;
        _isPolling = true;
        try
        {
            // État processus locaux (flow-server + Caddy)
            var fs = _proc.GetStatus();
            ProcInfoText.Text = fs.Running
                ? $"Actif • PID {fs.Pid} • {fs.RamMb:F1} Mo • {fs.Mode}"
                : "Arrêté";
            BtnStartServer.IsEnabled = !fs.Running;
            BtnStopServer.IsEnabled = fs.Running;

            var cs = _proc.GetCaddyStatus();
            CaddyInfoText.Text = cs.Running
                ? $"Actif • PID {cs.Pid} • {cs.RamMb:F1} Mo • {cs.Mode}"
                : "Arrêté";
            BtnStartCaddy.IsEnabled = !cs.Running;
            BtnStopCaddy.IsEnabled = cs.Running;

            BtnStartAll.IsEnabled = !fs.Running || !cs.Running;
            BtnStopAll.IsEnabled = fs.Running || cs.Running;

            var health = await _api.GetHealthAsync();
            if (health.Status == "ok")
            {
                StatusDot.Fill = new SolidColorBrush(Color.FromArgb(255, 34, 197, 94));
                StatusText.Text = $"EN LIGNE • {health.LatencyMs} ms";
                KpiClients.Text = health.ConnectedClients.ToString();
                KpiCacheAge.Text = $"Cache: {health.CacheAge}";
                KpiLatency.Text = $"{health.LatencyMs} ms";
                KpiTimetables.Text = $"Horaires: {health.TimetablesCached}";
                QuotasList.ItemsSource = health.Quotas;
                RegionalQuotasList.ItemsSource = health.RegionalQuotas;

                var lt = await _api.GetLiveTrainsAsync();
                _trains = lt.Trains;
                int onTime = _trains.Count(t => !t.HasIssues);
                int delayed = _trains.Count(t => t.HasIssues);

                KpiTrains.Text = _trains.Count.ToString();
                KpiTrainsSub.Text = $"{lt.Mode} • {lt.UpdatedAt?.Split('T').LastOrDefault()?.Split('.').FirstOrDefault() ?? "live"}";
                KpiOnTime.Text = onTime.ToString();
                KpiDelayed.Text = delayed.ToString();

                ApplyTrainFilter();

                // Garde la sélection synchronisée si le train existe toujours
                if (_selectedTrain != null)
                {
                    var updated = _trains.FirstOrDefault(t => t.Id == _selectedTrain.Id);
                    if (updated != null)
                    {
                        _selectedTrain = updated;
                        UpdateInspector(_selectedTrain);
                    }
                }

                // Auto-refresh onglet LM Studio quand il est ouvert
                if (LlmView.Visibility == Visibility.Visible)
                {
                    await RefreshLlmAsync();
                }
            }
            else
            {
                StatusDot.Fill = new SolidColorBrush(Color.FromArgb(255, 239, 68, 68));
                StatusText.Text = "HORS LIGNE";
                KpiLatency.Text = "—";
            }
        }
        catch
        {
            StatusDot.Fill = new SolidColorBrush(Color.FromArgb(255, 239, 68, 68));
            StatusText.Text = "ERREUR API";
        }
        finally
        {
            _isPolling = false;
        }
    }

    private async Task RefreshTrafficAndScreensAsync()
    {
        try
        {
            _traffic = await _api.GetTrafficAsync();
            KpiTraffic.Text = _traffic.Count.ToString();
        }
        catch { }
        try
        {
            _screens = await _api.GetScreenMessagesAsync();
        }
        catch { }
        try
        {
            _serverLogs = await _api.GetServerLogsAsync();
        }
        catch { }

        if (DataView.Visibility == Visibility.Visible) RefreshDataTab();
    }

    // ============================================================
    // Contrôle du processus serveur local
    // ============================================================
    private async void StartServer_Click(object sender, RoutedEventArgs e)
    {
        _proc.StartHighRam();
        await Task.Delay(1200);
        await PollAllAsync();
    }

    private async void RestartServer_Click(object sender, RoutedEventArgs e)
    {
        await _proc.RestartHighRamAsync();
        await Task.Delay(1200);
        await PollAllAsync();
    }

    private async void StopServer_Click(object sender, RoutedEventArgs e)
    {
        _proc.StopAll();
        await Task.Delay(400);
        await PollAllAsync();
    }

    private async void StartCaddy_Click(object sender, RoutedEventArgs e)
    {
        _proc.StartCaddy();
        await Task.Delay(800);
        await PollAllAsync();
    }

    private async void RestartCaddy_Click(object sender, RoutedEventArgs e)
    {
        await _proc.RestartCaddyAsync();
        await Task.Delay(800);
        await PollAllAsync();
    }

    private async void StopCaddy_Click(object sender, RoutedEventArgs e)
    {
        _proc.StopCaddy();
        await Task.Delay(400);
        await PollAllAsync();
    }

    private async void StartStack_Click(object sender, RoutedEventArgs e)
    {
        _proc.StartStack();
        await Task.Delay(1400);
        await PollAllAsync();
    }

    private async void StopStack_Click(object sender, RoutedEventArgs e)
    {
        _proc.StopStack();
        await Task.Delay(500);
        await PollAllAsync();
    }

    private async void Trigger_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button b && b.Tag is string action)
        {
            TriggerResultText.Text = $"Envoi de '{action}'...";
            try
            {
                var res = await _api.TriggerActionAsync(action, AdminKeyBox.Password);
                TriggerResultText.Text = res;
                await PollAllAsync();
                await RefreshTrafficAndScreensAsync();
            }
            catch (Exception ex)
            {
                TriggerResultText.Text = $"Erreur : {ex.Message}";
            }
        }
    }

    // ============================================================
    // Simulation horloge & Carte PCC interactive
    // ============================================================
    private double CurrentSimSeconds()
    {
        return TimeUtils.SecondsOfDayParis() + _simOffsetSeconds;
    }

    private void SimTimer_Tick(object? sender, object e)
    {
        var nowUtc = DateTime.UtcNow;
        double dt = (nowUtc - _lastTickUtc).TotalSeconds;
        _lastTickUtc = nowUtc;

        ClockText.Text = TimeUtils.NowParis().ToString("HH:mm:ss");

        if (_simPlaying)
        {
            _simOffsetSeconds += dt * (_simSpeed - 1.0);
        }
        else
        {
            _simOffsetSeconds -= dt; // fige l'horloge simulée par rapport au mur réel
        }

        double simSec = CurrentSimSeconds();
        SimClockText.Text = TimeUtils.FormatSeconds(simSec);

        if (MapView.Visibility == Visibility.Visible)
        {
            RedrawMap();
        }
    }

    private void SimPlay_Click(object sender, RoutedEventArgs e)
    {
        _simPlaying = !_simPlaying;
        BtnSimPlay.Content = _simPlaying ? "Pause" : "Lecture";
    }

    private void SimStepBack_Click(object sender, RoutedEventArgs e) => _simOffsetSeconds -= 300;
    private void SimStepFwd_Click(object sender, RoutedEventArgs e) => _simOffsetSeconds += 300;

    private void SimReset_Click(object sender, RoutedEventArgs e)
    {
        _simOffsetSeconds = 0;
        _simSpeed = 1.0;
        _simPlaying = true;
        BtnSimPlay.Content = "Pause";
        SimSpeedBox.SelectedIndex = 0;
    }

    private void SimSpeed_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (SimSpeedBox.SelectedItem is ComboBoxItem item && item.Tag is string s && double.TryParse(s, out double v))
        {
            _simSpeed = v;
        }
    }

    private void LayerToggle_Click(object sender, RoutedEventArgs e) { _staticMapDirty = true; RedrawMap(); }
    private void ZoomIn_Click(object sender, RoutedEventArgs e) { _zoom = Math.Min(18.0, _zoom * 1.35); _staticMapDirty = true; RedrawMap(); }
    private void ZoomOut_Click(object sender, RoutedEventArgs e) { _zoom = Math.Max(0.45, _zoom / 1.35); _staticMapDirty = true; RedrawMap(); }
    private void Recenter_Click(object sender, RoutedEventArgs e) { _centerLat = 48.8566; _centerLon = 2.3522; _zoom = 1.0; _staticMapDirty = true; RedrawMap(); }

    private void MapHost_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        _staticMapDirty = true;
        if (MapView.Visibility == Visibility.Visible) RedrawMap();
    }

    private void MapHost_PointerWheelChanged(object sender, PointerRoutedEventArgs e)
    {
        var delta = e.GetCurrentPoint(MapHost).Properties.MouseWheelDelta;
        double factor = delta > 0 ? 1.22 : 1.0 / 1.22;
        _zoom = Math.Clamp(_zoom * factor, 0.45, 22.0);
        _staticMapDirty = true;
        RedrawMap();
    }

    private void MapHost_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        _isDragging = true;
        _dragStart = e.GetCurrentPoint(MapHost).Position;
        _dragStartLat = _centerLat;
        _dragStartLon = _centerLon;
        MapHost.CapturePointer(e.Pointer);
    }

    private void MapHost_PointerMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!_isDragging) return;
        var pos = e.GetCurrentPoint(MapHost).Position;
        double dx = pos.X - _dragStart.X;
        double dy = pos.Y - _dragStart.Y;
        var (scaleLon, scaleLat) = GetScales();
        _centerLon = _dragStartLon - dx / scaleLon;
        _centerLat = _dragStartLat + dy / scaleLat;
        _staticMapDirty = true;
        RedrawMap();
    }

    private void MapHost_PointerReleased(object sender, PointerRoutedEventArgs e)
    {
        _isDragging = false;
        MapHost.ReleasePointerCapture(e.Pointer);
    }

    private (double ScaleLon, double ScaleLat) GetScales()
    {
        double w = Math.Max(100, MapHost.ActualWidth);
        double h = Math.Max(100, MapHost.ActualHeight);
        // Fenêtre IDF de base ~0.9° lon x ~0.55° lat
        double baseScale = Math.Min(w / 0.85, h / 0.52) * _zoom;
        return (baseScale * 0.66, baseScale);
    }

    private Point Project(double lat, double lon)
    {
        double w = Math.Max(100, MapHost.ActualWidth);
        double h = Math.Max(100, MapHost.ActualHeight);
        var (scaleLon, scaleLat) = GetScales();
        double x = w / 2.0 + (lon - _centerLon) * scaleLon;
        double y = h / 2.0 - (lat - _centerLat) * scaleLat;
        return new Point(x, y);
    }

    private void RedrawMap()
    {
        double w = MapHost.ActualWidth;
        double h = MapHost.ActualHeight;
        if (w < 50 || h < 50) return;

        MapCanvas.Children.Clear();

        bool showRer = TgRer.IsChecked == true;
        bool showTrans = TgTransilien.IsChecked == true;
        bool showMetro = TgMetro.IsChecked == true;
        bool showTram = TgTram.IsChecked == true;
        bool showLabels = TgLabels.IsChecked == true;
        bool delayedOnly = TgDelayedOnly.IsChecked == true;

        bool ModeVisible(string mode) => mode.ToLowerInvariant() switch
        {
            "rer" => showRer,
            "transilien" => showTrans,
            "metro" => showMetro,
            "tram" => showTram,
            _ => true
        };

        // 1 & 2 & 3. Couche statique (grille + réseau + gares) redessinée UNIQUEMENT quand dirty
        if (_staticMapDirty)
        {
            _staticMapDirty = false;
            MapStaticCanvas.Children.Clear();

            var gridBrush = new SolidColorBrush(Color.FromArgb(40, 56, 80, 115));
            for (double lon = 1.6; lon <= 3.1; lon += 0.1)
            {
                var p1 = Project(48.4, lon);
                var p2 = Project(49.2, lon);
                MapStaticCanvas.Children.Add(new Line { X1 = p1.X, Y1 = p1.Y, X2 = p2.X, Y2 = p2.Y, Stroke = gridBrush, StrokeThickness = 1 });
            }
            for (double lat = 48.5; lat <= 49.2; lat += 0.05)
            {
                var p1 = Project(lat, 1.5);
                var p2 = Project(lat, 3.2);
                MapStaticCanvas.Children.Add(new Line { X1 = p1.X, Y1 = p1.Y, X2 = p2.X, Y2 = p2.Y, Stroke = gridBrush, StrokeThickness = 1 });
            }

            foreach (var seg in _topo.Segments)
            {
                if (!ModeVisible(seg.Mode)) continue;
                var p1 = Project(seg.Lat1, seg.Lon1);
                var p2 = Project(seg.Lat2, seg.Lon2);
                if ((p1.X < -20 && p2.X < -20) || (p1.X > w + 20 && p2.X > w + 20) ||
                    (p1.Y < -20 && p2.Y < -20) || (p1.Y > h + 20 && p2.Y > h + 20)) continue;

                byte alpha = seg.Mode == "metro" ? (byte)110 : (byte)145;
                double thick = seg.Mode == "rer" || seg.Mode == "transilien" ? 2.0 : 1.3;
                MapStaticCanvas.Children.Add(new Line
                {
                    X1 = p1.X, Y1 = p1.Y, X2 = p2.X, Y2 = p2.Y,
                    Stroke = new SolidColorBrush(Color.FromArgb(alpha, seg.Color.R, seg.Color.G, seg.Color.B)),
                    StrokeThickness = thick
                });
            }

            if (_zoom >= 1.2 || showLabels)
            {
                var dotBrush = new SolidColorBrush(Color.FromArgb(180, 148, 163, 184));
                var labelBrush = new SolidColorBrush(Color.FromArgb(200, 203, 213, 225));
                int labelCount = 0;
                foreach (var st in _topo.Stops)
                {
                    if (!ModeVisible(st.Mode)) continue;
                    var p = Project(st.Lat, st.Lon);
                    if (p.X < 0 || p.X > w || p.Y < 0 || p.Y > h) continue;
                    var dot = new Ellipse { Width = 3.5, Height = 3.5, Fill = dotBrush };
                    Canvas.SetLeft(dot, p.X - 1.75);
                    Canvas.SetTop(dot, p.Y - 1.75);
                    MapStaticCanvas.Children.Add(dot);

                    if (showLabels && labelCount < 160 && (_zoom >= 2.2 || st.Mode is "rer" or "transilien"))
                    {
                        var tb = new TextBlock { Text = st.Name, FontSize = 9.5, Foreground = labelBrush };
                        Canvas.SetLeft(tb, p.X + 4);
                        Canvas.SetTop(tb, p.Y - 6);
                        MapStaticCanvas.Children.Add(tb);
                        labelCount++;
                    }
                }
            }
        }

        // 4. Trajet du train sélectionné (surlignage lumineux)
        if (_selectedTrain != null && _selectedTrain.Stops.Count > 1)
        {
            var c = _selectedTrain.LineColor;
            var poly = new Polyline
            {
                Stroke = new SolidColorBrush(Color.FromArgb(255, c.R, c.G, c.B)),
                StrokeThickness = 4.2,
                Opacity = 0.95
            };
            foreach (var s in _selectedTrain.Stops)
            {
                if (Math.Abs(s.Lat) < 1) continue;
                var p = Project(s.Lat, s.Lon);
                poly.Points.Add(p);
            }
            MapCanvas.Children.Add(poly);

            foreach (var s in _selectedTrain.Stops)
            {
                if (Math.Abs(s.Lat) < 1) continue;
                var p = Project(s.Lat, s.Lon);
                var ring = new Ellipse
                {
                    Width = 8,
                    Height = 8,
                    Fill = new SolidColorBrush(s.SkippedStop || s.DeletedStop ? Color.FromArgb(255, 239, 68, 68) : Colors.White),
                    Stroke = new SolidColorBrush(c),
                    StrokeThickness = 2
                };
                Canvas.SetLeft(ring, p.X - 4);
                Canvas.SetTop(ring, p.Y - 4);
                MapCanvas.Children.Add(ring);
            }
        }

        // 5. Trains en temps réel interpolés
        double simSec = CurrentSimSeconds();
        int drawn = 0;
        foreach (var train in _trains)
        {
            if (!ModeVisible(train.TransportType)) continue;
            if (delayedOnly && !train.HasIssues) continue;

            var kin = train.ComputePosition(simSec);
            if (kin == null) continue;
            var p = Project(kin.Lat, kin.Lon);
            if (p.X < -24 || p.X > w + 24 || p.Y < -24 || p.Y > h + 24) continue;

            bool isSelected = _selectedTrain?.Id == train.Id;
            double sz = isSelected ? 18 : (train.HasIssues ? 14 : 11);
            var col = train.LineColor;

            // Halo si retard ou sélectionné
            if (isSelected || train.IsDelayed)
            {
                double haloSz = sz + 10;
                var halo = new Ellipse
                {
                    Width = haloSz,
                    Height = haloSz,
                    Fill = new SolidColorBrush(Color.FromArgb(isSelected ? (byte)110 : (byte)70,
                        isSelected ? (byte)255 : (byte)245,
                        isSelected ? (byte)255 : (byte)158,
                        isSelected ? (byte)255 : (byte)11))
                };
                Canvas.SetLeft(halo, p.X - haloSz / 2);
                Canvas.SetTop(halo, p.Y - haloSz / 2);
                MapCanvas.Children.Add(halo);
            }

            var border = new Border
            {
                Width = sz + 8,
                Height = sz + 4,
                CornerRadius = new CornerRadius(5),
                Background = new SolidColorBrush(col),
                BorderBrush = new SolidColorBrush(isSelected ? Colors.White : (train.IsDelayed ? Color.FromArgb(255, 251, 191, 36) : Color.FromArgb(220, 15, 23, 42))),
                BorderThickness = new Thickness(isSelected ? 2 : 1.2),
                Tag = train,
                Child = new TextBlock
                {
                    Text = train.LineCode,
                    FontSize = isSelected ? 10 : 8.5,
                    FontWeight = FontWeights.Bold,
                    Foreground = new SolidColorBrush(Colors.White),
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center
                }
            };
            border.PointerPressed += (s, ev) =>
            {
                ev.Handled = true;
                if (s is Border b && b.Tag is LiveTrain t)
                {
                    SelectTrain(t, recenter: false);
                }
            };
            Canvas.SetLeft(border, p.X - (sz + 8) / 2);
            Canvas.SetTop(border, p.Y - (sz + 4) / 2);
            MapCanvas.Children.Add(border);
            drawn++;
        }

        MapHudText.Text = $"Zoom {_zoom:F2}× • {drawn} trains affichés / {_trains.Count} • Molette: zoom • Glisser: déplacer • Cliquer un train: inspecter";
    }

    private void SelectTrain(LiveTrain train, bool recenter)
    {
        _selectedTrain = train;
        UpdateInspector(train);
        if (recenter)
        {
            var kin = train.ComputePosition(CurrentSimSeconds());
            if (kin != null)
            {
                _centerLat = kin.Lat;
                _centerLon = kin.Lon;
                _zoom = Math.Max(_zoom, 2.2);
            }
        }
        RedrawMap();
    }

    private void UpdateInspector(LiveTrain t)
    {
        InspectorHint.Visibility = Visibility.Collapsed;
        InspectorPanel.Visibility = Visibility.Visible;

        var c = t.LineColor;
        InspLineBadge.Background = new SolidColorBrush(c);
        InspLineCode.Text = t.LineCode;
        InspMission.Text = string.IsNullOrWhiteSpace(t.MissionCode) ? "—" : t.MissionCode;
        InspDelayText.Text = t.DelayLabel;
        InspDelayText.Foreground = new SolidColorBrush(t.IsDelayed
            ? Color.FromArgb(255, 251, 191, 36)
            : Color.FromArgb(255, 34, 197, 94));
        InspRoute.Text = t.RouteLabel;

        var kin = t.ComputePosition(CurrentSimSeconds());
        InspMeta.Text = kin != null
            ? $"Source: {t.DataSource} • Phase: {kin.Phase}\nActuel: {kin.CurrentStop} → {kin.NextStop}\nGPS: {kin.Lat:F5}, {kin.Lon:F5} • Cap: {kin.BearingDeg:F0}°\nArrêts: {t.Stops.Count} • ID: {t.VehicleJourneyId}"
            : $"Source: {t.DataSource} • Arrêts: {t.Stops.Count}\nID: {t.VehicleJourneyId}";
        InspProgress.Value = kin != null ? kin.Progress * 100.0 : 0;

        InspStopsList.ItemsSource = t.Stops;
        InspJsonBox.Text = t.RawJson;
    }

    private void ToggleJson_Click(object sender, RoutedEventArgs e)
    {
        InspJsonBox.Visibility = BtnToggleJson.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
    }

    // ============================================================
    // Liste des trains en temps réel
    // ============================================================
    private void TrainFilter_Changed(object sender, object e) => ApplyTrainFilter();

    private void ApplyTrainFilter()
    {
        if (TrainsListView == null) return;
        string q = TrainSearchBox.Text?.Trim().ToLowerInvariant() ?? "";
        string mode = (TrainModeFilter.SelectedItem as ComboBoxItem)?.Tag?.ToString() ?? "all";
        bool delayedOnly = TrainDelayedOnly.IsOn;

        var filtered = _trains.Where(t =>
        {
            if (mode != "all" && !t.TransportType.Equals(mode, StringComparison.OrdinalIgnoreCase)) return false;
            if (delayedOnly && !t.HasIssues) return false;
            if (q.Length > 0)
            {
                bool match = t.LineCode.ToLowerInvariant().Contains(q)
                    || t.MissionCode.ToLowerInvariant().Contains(q)
                    || t.OriginName.ToLowerInvariant().Contains(q)
                    || t.TerminusName.ToLowerInvariant().Contains(q)
                    || t.Id.ToLowerInvariant().Contains(q)
                    || t.Stops.Any(s => s.Name.ToLowerInvariant().Contains(q));
                if (!match) return false;
            }
            return true;
        }).OrderByDescending(t => t.DelaySeconds).ThenBy(t => t.LineCode).ToList();

        TrainsListView.ItemsSource = filtered;
        TrainCountText.Text = $"{filtered.Count} / {_trains.Count} trains";
    }

    private void LocateTrain_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button b && b.Tag is string id)
        {
            var t = _trains.FirstOrDefault(x => x.Id == id);
            if (t != null) JumpToMapWithTrain(t);
        }
    }

    private void TrainsListView_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (TrainsListView.SelectedItem is LiveTrain t)
            JumpToMapWithTrain(t);
    }

    private void JumpToMapWithTrain(LiveTrain t)
    {
        NavView.SelectedItem = NavView.MenuItems[1];
        SelectTrain(t, recenter: true);
    }

    // ============================================================
    // Données & Logs
    // ============================================================
    private void DataTab_Changed(object sender, SelectionChangedEventArgs e) => RefreshDataTab();
    private void DataSearch_Changed(object sender, TextChangedEventArgs e) => RefreshDataTab();

    private async void RefreshDataTab_Click(object sender, RoutedEventArgs e)
    {
        await RefreshTrafficAndScreensAsync();
        RefreshDataTab();
    }

    private void RefreshLogsViewIfVisible()
    {
        if (DataView.Visibility == Visibility.Visible &&
            (DataTabSelector.SelectedItem as ComboBoxItem)?.Tag?.ToString() == "logs")
        {
            RefreshDataTab();
        }
    }

    private void RefreshDataTab()
    {
        if (TrafficListView == null) return;
        string tab = (DataTabSelector.SelectedItem as ComboBoxItem)?.Tag?.ToString() ?? "traffic";
        string q = DataSearchBox.Text?.Trim().ToLowerInvariant() ?? "";

        TrafficListView.Visibility = tab == "traffic" ? Visibility.Visible : Visibility.Collapsed;
        ScreensListView.Visibility = tab == "screens" ? Visibility.Visible : Visibility.Collapsed;
        LogsTextBox.Visibility = tab == "logs" ? Visibility.Visible : Visibility.Collapsed;

        if (tab == "traffic")
        {
            TrafficListView.ItemsSource = string.IsNullOrEmpty(q)
                ? _traffic
                : _traffic.Where(x => x.Line.ToLowerInvariant().Contains(q) || x.Title.ToLowerInvariant().Contains(q) || x.Message.ToLowerInvariant().Contains(q)).ToList();
        }
        else if (tab == "screens")
        {
            ScreensListView.ItemsSource = string.IsNullOrEmpty(q)
                ? _screens
                : _screens.Where(x => x.Line.ToLowerInvariant().Contains(q) || x.Title.ToLowerInvariant().Contains(q) || x.Body.ToLowerInvariant().Contains(q)).ToList();
        }
        else
        {
            var combined = _proc.GetBufferedLogs().Concat(_serverLogs).ToList();
            if (!string.IsNullOrEmpty(q))
                combined = combined.Where(l => l.ToLowerInvariant().Contains(q)).ToList();
            LogsTextBox.Text = combined.Count > 0 ? string.Join(Environment.NewLine, combined.TakeLast(400)) : "(Aucun log disponible)";
        }
    }

    // ============================================================
    // LM Studio / IA Comparateur
    // ============================================================
    private async void RefreshLlm_Click(object sender, RoutedEventArgs e) => await RefreshLlmAsync();

    private async void TriggerLlm_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            LlmStatsText.Text = "Cycle IA déclenché...";
            await _api.TriggerLlmCycleAsync();
            await Task.Delay(1200);
            await RefreshLlmAsync();
        }
        catch (Exception ex)
        {
            LlmStatsText.Text = $"Erreur trigger IA : {ex.Message}";
        }
    }

    private async Task RefreshLlmAsync()
    {
        try
        {
            var st = await _api.GetLlmStatusAsync();
            LlmHeaderText.Text = $"LM Studio — {st.Model} ({st.BaseUrl})";
            LlmStatsText.Text =
                $"Actifs: {st.InFlight}/{st.MaxConcurrency} • File: {st.QueueSize} • Lots: {st.BatchCount} • " +
                $"OK: {st.TotalOk} • Hash hits: {st.TotalHashHits} • Fallbacks: {st.TotalFallbacks} • " +
                $"Latence moy: {st.AvgLatencyMs} ms" + (st.CycleRunning ? " • [CYCLE EN COURS]" : "");

            var prevId = (LlmBatchesListView.SelectedItem as LlmBatchCompare)?.BatchId;
            _llmBatches = await _api.GetLlmCompareAsync();
            LlmBatchesListView.ItemsSource = _llmBatches;

            if (prevId != null)
            {
                var found = _llmBatches.FirstOrDefault(b => b.BatchId == prevId);
                if (found != null) LlmBatchesListView.SelectedItem = found;
            }
            else if (_llmBatches.Count > 0)
            {
                LlmBatchesListView.SelectedIndex = 0;
            }
        }
        catch (Exception ex)
        {
            LlmStatsText.Text = $"API /api/llm indisponible : {ex.Message}";
        }
    }

    private void LlmBatch_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (LlmBatchesListView.SelectedItem is LlmBatchCompare b)
        {
            LlmRawJsonBox.Text = b.RawInputJson;
            LlmOutJsonBox.Text = string.IsNullOrWhiteSpace(b.Error)
                ? b.LlmOutputJson
                : $"// FALLBACK RUST — Erreur LM Studio : {b.Error}\n{b.LlmOutputJson}";
        }
    }
}
