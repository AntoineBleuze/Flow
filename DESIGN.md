# DESIGN.md — Flow

Système de design extrait du code source iOS/SwiftUI de **Flow** (application de transport en commun multi-villes : Paris/IDFM, Lyon/TCL, Nantes/Naolib, Marseille, Bordeaux, Toulouse, Lille, Strasbourg, Nice, Rennes, Montpellier, Toulon).

Ce document sert de source de vérité unique pour :
- **Stitch / Figma** (maquettes cohérentes avec l'app existante)
- **SwiftUI (iOS 26+)** (implémentation native Liquid Glass)
- **Android (Jetpack Compose / Material 3)** (correspondances pour le portage)

---

## 1. Identité & Principes directeurs

1. **Verre liquide natif (Liquid Glass iOS 26+)** : inspiration *Apple Localiser (Find My)*. La carte reste plein écran et vivante ; les contrôles flottent au-dessus dans des surfaces translucides concentriques.
2. **Transparence des conteneurs** : aucune `.presentationBackground` opaque sur les sheets modales, aucun fond opaque sur `NavigationStack` / `ScrollView` (`flowAdaptiveBackground()` / `TransparentHostingView`) afin de laisser le matériau système s'exprimer.
3. **Isolation stricte des chartes par ville** : couleurs, libellés, SVG et formes de badges de lignes sont résolus exclusivement par `CityCharter` pour la ville active.
4. **Accessibilité WCAG 2.1 AA** : contraste calculé dynamiquement (`contrastTextColor` / `contrastHexColor` avec seuil de luminance `0.48` dans `FlowTheme` et `0.68` dans `CityCharter`) et couleurs sémantiques différenciées Light/Dark.
5. **Adaptabilité multi-posture** : support natif des écrans simples, pliables et double écran (`DuoDevicePosture` / `DuoSplitView`).

---

## 2. Palette & Couleurs sémantiques

### Surfaces, bordures & teintes de base (`FlowTheme` + `Assets.xcassets`)

| Token | Clair (Light) | Sombre (Dark) | Usage |
|---|---|---|---|
| `cardBackgroundTint` | `#FFFFFF` @ 45% | `#FFFFFF` @ 4% | Teinte de fond des cartes / conteneurs |
| `BorderSpecular` | `#E5E5EA` (`0.898, 0.898, 0.918`) | `#38383A` (`0.220, 0.220, 0.227`) | Bordure spéculaire statique |
| `specularBorder` | Blanc 85% → Noir 4% → Noir 8% | Blanc 24% → Blanc 8% → Blanc 2% | Dégradé diagonal (`topLeading` → `bottomTrailing`) |
| `specularRimLight` | Blanc 65% → Blanc 10% | Blanc 65% → Blanc 10% | Reflet vertical de secours (`top` → `bottom`) |
| `sheetGrabber` | `primary` @ 24% | `primary` @ 24% | Poignée de sheet (`38 × 5 pt`) |
| `accentProminent` | `Color.accentColor` @ 22% (teinte libre : 32%) | Idem | Bouton proéminent Liquid Glass |

### Statuts temps réel & trafic (WCAG 2.1 AA)

| Token | Clair (Light) | Sombre (Dark) | Usage |
|---|---|---|---|
| `liveGreen` | `#008543` | `#30D158` | Horaires et départs en direct |
| `statusWorksColor` | `#B25E00` (ratio > 5:1) | `#FFD60A` (ratio > 12:1) | Travaux sur la ligne |
| `warningMetricColor` | `#B25E00` | `#FFD60A` | Alertes et métriques de marche |
| `LineStatus.interrupted` | `red` (`xmark.octagon.fill`) | `red` | Interruption exceptionnelle |
| `LineStatus.disrupted` | `orange` (`exclamationmark.triangle.fill`) | `orange` | Perturbations / retards |
| `LineStatus.works` | `#B25E00` (`hammer.fill`) | `#FFD60A` | Travaux |
| `LineStatus.information` | `blue` (`info.circle.fill`) | `blue` | Information diverse |
| `LineStatus.normal` | Neutre (`checkmark.circle.fill`) | Neutre | Trafic normal |

### Marques ferroviaires nationales (`CityCharter`)

| Marque | Fond | Texte |
|---|---|---|
| TGV / TGV INOUI | `#930C38` | `#FFFFFF` |
| OUIGO | `#E60075` | `#FFFFFF` |
| TER | `#004494` | `#FFFFFF` |
| Intercités (IC) | `#82BE00` | `#FFFFFF` |
| Lyria / TGV Lyria | `#D11D47` | `#FFFFFF` |

### Couleurs de fallback par mode (`TransportType.accentColor`)
- **Métro** : `.yellow` · **RER** : `.red` · **Train / Transilien** : `.blue` · **Tramway** : `.green` · **Bus** : `#008B5E` · **Câble** : `.gray`
- **Ordre d'affichage des modes** : Tramway → Métro → RER / Transilien / Train → Câble → Bus.

### Charte officielle Paris / IDFM (extrait)
- Métro : M1 `#FFCE00` (`#25303B`), M2 `#0064B0`, M3 `#9F9825`, M4 `#C04191`, M5 `#F28E42` (`#25303B`), M6 `#83C491` (`#25303B`), M7 `#F3A4BA` (`#25303B`), M8 `#CEADD2` (`#25303B`), M9 `#D5C900` (`#25303B`), M10 `#E3B32A` (`#25303B`), M11 `#8D5E2A`, M12 `#00814F`, M13 `#98D4E2` (`#25303B`), M14 `#662483`, M15 `#B90845`, M16 `#F3A4BA` (`#25303B`), M17 `#D5C900` (`#25303B`), M18 `#00A88F`.
- RER : A `#E3051C`, B `#5291CE`, C `#FFCE00` (`#25303B`), D `#00814F`, E `#C04191`.
- Noctilien (Bus `N*`) : `#0A1C3F` (`#FFFFFF`).
- Câble C1 : `#5291CE` (`#FFFFFF`).
- Les villes régionales (Lyon, Nantes, etc.) chargent dynamiquement leurs palettes depuis `RegionalTransitService`.

---

## 3. Typographie

### Police UI principale
- **SF Rounded** (`design: .rounded`) sur toute l'interface SwiftUI.

| Rôle | Taille / Style | Graisse | Usage |
|---|---|---|---|
| Titre de sheet | `28 pt` | Bold | `LiquidGlassSheetHeader` |
| Titre état vide | `.title3` | Bold | `LiquidGlassEmptyState` |
| Bouton principal | `.headline` | Bold | CTA état vide / actions clés |
| Corps / Recherche | `.body` | Regular | `LiquidGlassSearchBar` |
| Sous-titre / Secondaire | `.subheadline` | Regular | Descriptions d'état vide |
| Méta / Sous-titre header | `.caption` | Regular | Sous-titre `LiquidGlassSheetHeader` |
| Icône de recherche | `16 pt` | Medium | `magnifyingglass` |
| Icône bouton circulaire | `16 pt` (défaut) | Semibold | `LiquidGlassCircleButton` |

### Polices embarquées sur-mesure (`FlowWidgets/Fonts`)
- **`IDFVoyageur`** (`Regular`, `Medium`, `Bold`) : badges Bus Paris/IDFM et option de Live Activity.
- **`GrandParis`** (`Regular`, `Medium`, `Bold`) : option typographique pour les Live Activities (`LiveActivityFontStyle` : `system`, `idfVoyageur`, `grandParis`).

---

## 4. Formes, Rayons & Élévation

Tous les rectangles arrondis utilisent `style: .continuous` (squircle Apple).

| Token | Valeur | Usage |
|---|---|---|
| `standardCornerRadius` | `18 pt` | Cartes (`LiquidGlassCard`), conteneurs groupés, barre de recherche |
| `largeCornerRadius` | `24 pt` | Grandes cartes / surfaces principales |
| `sheetCornerRadius` | `28 pt` | Feuilles modales (sheets) |
| Capsule / Pill | `999 pt` (`Capsule`) | Boutons interactifs, badges, barre flottante |
| Cercle | `Circle` | Boutons d'action flottants, icône d'état vide |

### Matériaux Liquid Glass
- Surface passive : `.glassEffect(.regular, in: shape)`
- Surface interactive : `.glassEffect(.regular.interactive(), in: shape)`
- Formes de badges `CityCharterBadgeShape` selon la ville :
  - `circle` (Métro Paris/Marseille/Lille/Rennes, Tram Bordeaux/Strasbourg/Nice)
  - `roundedSquare(cornerRatio: 0.16–0.24)` (RER/Transilien/Bus/Câble Paris, Métro/Tram Lyon, etc.)
  - `capsule` (Bus Lyon/Nantes/Strasbourg/Nice, Tram Marseille/Toulouse/Lille)
  - `tramStripes` (Tramway Paris)
  - `batobus` (Toulon `8M`, `18M`, `28M`)

---

## 5. Espacements, Cibles tactiles & Layout

- **Cibles tactiles minimales** : `44 × 44 pt` (`LiquidGlassCircleControlModifier` par défaut), `40 × 40 pt` pour `LiquidGlassCircleButton` compact.
- **Padding de carte** : `14 pt` (`LiquidGlassCard`).
- **Padding d'en-tête de sheet** : `horizontal: 20 pt`, `top: 18 pt`, `bottom: 8 pt`.
- **Padding de barre de recherche** : `horizontal: 14 pt`, `vertical: 10 pt`, espacement interne `10 pt`.
- **Padding de pastille / badge** : `horizontal: 10 pt`, `vertical: 5 pt`.
- **Padding bouton pill** : `horizontal: 16 pt`, `vertical: 10 pt`.
- **Poignée de sheet** : `38 × 5 pt`, `top: 8 pt`, `bottom: 4 pt`.
- **État vide** : icône dans cercle `76 × 76 pt`, espacement vertical `16 pt`, padding global `24 pt`.

### Layout adaptatif double écran / pliable (`DuoAdaptiveLayout`)
- **Postures** : `foldedSingleScreen`, `foldedDuoOuterScreen`, `unfoldedDualScreen`.
- **Gouttière / charnière (`hingeWidth`)** : `16 pt`.
- **Volet gauche (`primaryPane`)** : min `360 pt`, idéal `420 pt` (ou moitié exacte moins charnière sous `1020 pt` de large).
- **Sheet ancrée `.leading` (déplié)** : largeur entre `346 pt` et `380 pt`, limitée par `divisionFrame.minX - 24`.
- **Rail extérieur droit (plié)** : marge haute calculée dynamiquement entre `96 pt` et `210 pt` (`148 pt` par défaut).

---

## 6. Composants clés

| Composant | Rôle |
|---|---|
| `LiquidGlassCard` | Carte polyvalente (`cornerRadius: 18`, `padding: 14`, `interactive` optionnel). |
| `LiquidGlassGroupedContainer` | Liste groupée verticale sans espacement interne dans un seul panneau de verre. |
| `LiquidGlassSearchBar` | Barre de recherche avec `magnifyingglass` et bouton d'effacement `xmark.circle.fill`. |
| `LiquidGlassCircleButton` | Bouton d'action flottant circulaire (`40 pt` défaut) en verre interactif. |
| `LiquidGlassSheetHeader` | En-tête type *Localiser* : slot leading optionnel, titre `28 pt bold`, sous-titre caption, slot trailing. |
| `LiquidGlassSheetGrabber` | Poignée capsule `38 × 5 pt`. |
| `LiquidGlassEmptyState` | État vide centré : icône `32 pt` dans cercle verre `76 pt`, titre, sous-titre, CTA optionnel. |
| `LiquidGlassBadge` | Pastille d'information compacte en capsule verre. |
| `LiquidGlassInteractiveButtonStyle` / `LiquidGlassPillButtonStyle` | Styles de boutons avec teinte optionnelle, rebond spring et retour haptique. |
| `MorphingPlatterUITabBar` | Barre d'onglets flottante fusionnable dans la sheet réduite, 5 onglets unifiés : **Explorer** (`map.fill`), **Proximité** (`location.circle.fill`), **Favoris** (`star.fill`), **Trafic** (`tram.fill`), **Flow IA** (`sparkles`). |

---

## 7. Motion & Haptique

- **Pression de bouton** : `scaleEffect(isPressed ? 0.96 : 1.0)`.
- **Courbes spring** :
  - `LiquidGlassInteractiveButtonStyle` : `spring(response: 0.25, dampingFraction: 0.72)`
  - `LiquidGlassPillButtonStyle` : `spring(response: 0.22, dampingFraction: 0.70)`
- **Fusion de la tab bar (`MorphingPlatterUITabBar`)** : `duration: 0.24s`, `curveEaseInOut`, `allowUserInteraction`.
- **Retour haptique** : `.sensoryFeedback(.impact(weight: .medium), trigger: configuration.isPressed)` sur les boutons pill.

---

## 8. Équivalences pour le portage Android (Jetpack Compose / Material 3)

| Concept Flow (iOS / SwiftUI) | Équivalent Android (Compose / Material 3) |
|---|---|
| `RoundedRectangle(..., style: .continuous)` `18 / 24 / 28 pt` | `RoundedCornerShape(18.dp / 24.dp / 28.dp)` |
| `.glassEffect(.regular)` | Surface semi-transparente M3 (`surfaceContainerHigh.copy(alpha = 0.85f)`) + `Modifier.blur` optionnel (Android 12+) et bordure `1.dp` subtile |
| `.glassEffect(.regular.interactive())` | `Surface` cliquable avec `ripple` M3 + animation `animateFloatAsState` (scale `0.96f`) |
| `LiquidGlassSheetHeader` / `Grabber` | `ModalBottomSheet` / `BottomSheetScaffold` M3 avec `DragHandle` `38.dp × 5.dp` |
| `MorphingPlatterUITabBar` (5 onglets) | `NavigationBar` ou `FloatingToolbar` M3 flottant (`Explorer`, `Proximité`, `Favoris`, `Trafic`, `Flow IA`) |
| Cible tactile `44 pt` | `48.dp` minimum (standard Material 3) |
| `liveGreen` (`#008543` / `#30D158`) | Token personnalisé dans `FlowColorScheme` |
| `statusWorksColor` (`#B25E00` / `#FFD60A`) | Token personnalisé dans `FlowColorScheme` |
| `DuoSplitView` (`hingeWidth: 16 pt`) | `SupportingPaneScaffold` / `WindowSizeClass` + `FoldingFeature` (Jetpack WindowManager) |
| `SF Rounded` | `Google Sans Rounded` / `Nunito` ou `MaterialTheme.typography` par défaut |
| `IDFVoyageur` / `GrandParis` | Fichiers `.otf` embarqués dans `res/font/` |
| `sensoryFeedback(.impact(weight: .medium))` | `LocalHapticFeedback.current.performHapticFeedback(...)` |

---

## 9. À faire / À éviter

**À faire**
- Utiliser exclusivement `.glassEffect()` et les helpers `FlowTheme` / `LiquidGlassTheme` sur iOS 26+.
- Laisser `TransparentHostingView` / `flowAdaptiveBackground()` sur les écrans embarqués dans une sheet.
- Résoudre toute couleur/forme de ligne via `CityCharter` (jamais de couleur codée en dur pour une ville donnée).
- Garantir le contraste WCAG 2.1 AA en mode clair **et** sombre.

**À éviter**
- Ne pas appliquer `.presentationBackground(...)` sur les sheets modales (casse le verre concentrique natif iOS 26).
- Ne pas empiler de cartes en verre opaques sur du verre (éviter l'effet *glass-on-glass* brouillé).
- Ne pas simuler le Liquid Glass avec des dégradés blancs/flous manuels.
- Ne pas clipper `MorphingPlatterUITabBar` (la dalle réfractive dépasse légèrement au glissement).
