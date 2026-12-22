import 'package:flutter/material.dart';

/// Colors sampled from `assets/store/calarm-feature-graphic-1024x500.png`.
///
/// The native launch and alarm screens repeat the background values in
/// `android/app/src/main/res/values{,-night}/colors.xml` and
/// `ios/Runner/Assets.xcassets/LaunchBackground.colorset`; keep them in sync.
abstract final class CalarmPalette {
  static const navy = Color(0xFF1E262E);
  static const navyTile = Color(0xFF283037);
  static const slate = Color(0xFF495058);
  static const silver = Color(0xFFB3B8BE);
  static const ivory = Color(0xFFF0EEEB);
  static const paper = Color(0xFFF8F7F5);
}

const calarmPanelRadius = 16.0;
const _controlRadius = 12.0;

const _darkScheme = ColorScheme(
  brightness: Brightness.dark,
  primary: CalarmPalette.ivory,
  onPrimary: CalarmPalette.navy,
  primaryContainer: CalarmPalette.silver,
  onPrimaryContainer: CalarmPalette.navy,
  secondary: CalarmPalette.silver,
  onSecondary: CalarmPalette.navy,
  secondaryContainer: CalarmPalette.slate,
  onSecondaryContainer: CalarmPalette.ivory,
  tertiary: CalarmPalette.ivory,
  onTertiary: CalarmPalette.navy,
  tertiaryContainer: CalarmPalette.slate,
  onTertiaryContainer: CalarmPalette.ivory,
  error: Color(0xFFFFB4AB),
  onError: Color(0xFF690005),
  errorContainer: Color(0xFF6B2A2A),
  onErrorContainer: Color(0xFFFFDAD6),
  surface: CalarmPalette.navy,
  onSurface: CalarmPalette.ivory,
  onSurfaceVariant: CalarmPalette.silver,
  surfaceDim: Color(0xFF171E25),
  surfaceBright: Color(0xFF3D464F),
  surfaceContainerLowest: Color(0xFF171E25),
  surfaceContainerLow: Color(0xFF232B33),
  surfaceContainer: CalarmPalette.navyTile,
  surfaceContainerHigh: Color(0xFF303941),
  surfaceContainerHighest: Color(0xFF39424B),
  outline: Color(0xFF858D96),
  outlineVariant: Color(0xFF39424B),
  inverseSurface: CalarmPalette.ivory,
  onInverseSurface: CalarmPalette.navy,
  inversePrimary: CalarmPalette.slate,
  surfaceTint: Colors.transparent,
);

const _lightScheme = ColorScheme(
  brightness: Brightness.light,
  primary: Color(0xFF2B343D),
  onPrimary: CalarmPalette.paper,
  primaryContainer: Color(0xFFC7CCD2),
  onPrimaryContainer: CalarmPalette.navy,
  secondary: CalarmPalette.slate,
  onSecondary: CalarmPalette.paper,
  secondaryContainer: Color(0xFFD5D9DD),
  onSecondaryContainer: CalarmPalette.navy,
  tertiary: Color(0xFF2B343D),
  onTertiary: CalarmPalette.paper,
  tertiaryContainer: Color(0xFFD5D9DD),
  onTertiaryContainer: CalarmPalette.navy,
  error: Color(0xFFB3261E),
  onError: Colors.white,
  errorContainer: Color(0xFFF9DEDC),
  onErrorContainer: Color(0xFF601410),
  surface: CalarmPalette.paper,
  onSurface: CalarmPalette.navy,
  onSurfaceVariant: CalarmPalette.slate,
  surfaceDim: Color(0xFFDDDCDA),
  surfaceBright: Colors.white,
  surfaceContainerLowest: Colors.white,
  surfaceContainerLow: Color(0xFFF3F2F0),
  surfaceContainer: Color(0xFFEDECEA),
  surfaceContainerHigh: Color(0xFFE6E6E5),
  surfaceContainerHighest: Color(0xFFDFE0E1),
  outline: Color(0xFF737B84),
  outlineVariant: Color(0xFFD3D6DA),
  inverseSurface: CalarmPalette.navy,
  onInverseSurface: CalarmPalette.ivory,
  inversePrimary: CalarmPalette.silver,
  surfaceTint: Colors.transparent,
);

/// Built once each: assembling a [ThemeData] is wasteful to redo on every
/// rebuild of the app shell.
final ThemeData calarmLightTheme = _buildTheme(_lightScheme);
final ThemeData calarmDarkTheme = _buildTheme(_darkScheme);

ThemeData _buildTheme(ColorScheme scheme) {
  final controlShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(_controlRadius),
  );
  final buttonStyle = ButtonStyle(shape: WidgetStatePropertyAll(controlShape));

  return ThemeData(
    colorScheme: scheme,
    scaffoldBackgroundColor: scheme.surface,
    appBarTheme: AppBarTheme(
      backgroundColor: scheme.surface,
      foregroundColor: scheme.onSurface,
      scrolledUnderElevation: 0,
    ),
    drawerTheme: DrawerThemeData(backgroundColor: scheme.surface),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: scheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(style: buttonStyle),
    outlinedButtonTheme: OutlinedButtonThemeData(style: buttonStyle),
    textButtonTheme: TextButtonThemeData(style: buttonStyle),
    segmentedButtonTheme: SegmentedButtonThemeData(style: buttonStyle),
    chipTheme: ChipThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    ),
    // Menus open on top of panels, so they need a different tone to stand out
    // where shadows are invisible.
    menuTheme: MenuThemeData(
      style: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(scheme.surfaceContainerHigh),
      ),
    ),
    dividerTheme: DividerThemeData(color: scheme.outlineVariant),
  );
}
