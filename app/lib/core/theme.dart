import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// XPlay's colours, as a set that can be swapped wholesale.
///
/// Carried on [ThemeData] as an extension rather than read from constants, so
/// the same widget renders correctly in either brightness without knowing
/// which one it is in. Read it with [XColors.of].
///
/// Both palettes name exactly the same roles: a widget asks for
/// `colors.textSecondary`, never for a hex value, so adding or retuning a
/// palette is a change to this file alone.
@immutable
class XPalette extends ThemeExtension<XPalette> {
  const XPalette({
    required this.brightness,
    required this.background,
    required this.surface,
    required this.surfaceRaised,
    required this.surfaceHover,
    required this.divider,
    required this.scrim,
    required this.accent,
    required this.accentBright,
    required this.accentDim,
    required this.accentWash,
    required this.textPrimary,
    required this.textSecondary,
    required this.textTertiary,
    required this.textOnAccent,
    required this.error,
    required this.warning,
    required this.success,
    required this.info,
  });

  final Brightness brightness;

  // Backgrounds, furthest back to closest.
  final Color background;
  final Color surface;
  final Color surfaceRaised;
  final Color surfaceHover;
  final Color divider;

  /// Laid over artwork so an icon stays legible on top of it, whatever the
  /// cover happens to look like.
  final Color scrim;

  /// The accent. Warm orange-yellow, used for the active state, progress, and
  /// exactly one primary action per screen.
  final Color accent;
  final Color accentBright;
  final Color accentDim;

  /// Accent at low opacity, for selected rows and filter chips.
  final Color accentWash;

  // Text.
  final Color textPrimary;
  final Color textSecondary;
  final Color textTertiary;
  final Color textOnAccent;

  // Status.
  final Color error;
  final Color warning;
  final Color success;
  final Color info;

  bool get isDark => brightness == Brightness.dark;

  /// The original near-black theme.
  static const XPalette dark = XPalette(
    brightness: Brightness.dark,
    background: Color(0xFF0D0D0F),
    surface: Color(0xFF16161A),
    surfaceRaised: Color(0xFF1D1D22),
    surfaceHover: Color(0xFF25252C),
    divider: Color(0xFF2A2A31),
    scrim: Color(0xB30D0D0F),
    accent: Color(0xFFFFAA1D),
    accentBright: Color(0xFFFFC857),
    accentDim: Color(0xFFB8791A),
    accentWash: Color(0x1FFFAA1D),
    textPrimary: Color(0xFFF3F3F5),
    textSecondary: Color(0xFFA2A2AC),
    textTertiary: Color(0xFF6B6B76),
    textOnAccent: Color(0xFF17110A),
    error: Color(0xFFFF6B5B),
    warning: Color(0xFFFFB84D),
    success: Color(0xFF5BD08A),
    info: Color(0xFF6BA8FF),
  );

  /// The same design on paper white.
  ///
  /// The accent is darkened from the brand orange: `#FFAA1D` on white is around
  /// 1.9:1, which is unreadable as text or an icon. The darker tone keeps the
  /// same hue while clearing the contrast bar, and [accentBright] holds the
  /// original for large filled shapes where contrast is not the issue.
  static const XPalette light = XPalette(
    brightness: Brightness.light,
    background: Color(0xFFFBFBFC),
    surface: Color(0xFFFFFFFF),
    surfaceRaised: Color(0xFFF1F1F4),
    surfaceHover: Color(0xFFE6E6EB),
    divider: Color(0xFFDCDCE3),
    scrim: Color(0xD9FFFFFF),
    accent: Color(0xFF9A6200),
    accentBright: Color(0xFFFFAA1D),
    accentDim: Color(0xFFC98F2A),
    accentWash: Color(0x1F9A6200),
    textPrimary: Color(0xFF16161A),
    textSecondary: Color(0xFF55555F),
    textTertiary: Color(0xFF7C7C88),
    textOnAccent: Color(0xFFFFFFFF),
    error: Color(0xFFB3261E),
    warning: Color(0xFF8A5300),
    success: Color(0xFF15703F),
    info: Color(0xFF1A56B8),
  );

  @override
  XPalette copyWith({
    Brightness? brightness,
    Color? background,
    Color? surface,
    Color? surfaceRaised,
    Color? surfaceHover,
    Color? divider,
    Color? scrim,
    Color? accent,
    Color? accentBright,
    Color? accentDim,
    Color? accentWash,
    Color? textPrimary,
    Color? textSecondary,
    Color? textTertiary,
    Color? textOnAccent,
    Color? error,
    Color? warning,
    Color? success,
    Color? info,
  }) =>
      XPalette(
        brightness: brightness ?? this.brightness,
        background: background ?? this.background,
        surface: surface ?? this.surface,
        surfaceRaised: surfaceRaised ?? this.surfaceRaised,
        surfaceHover: surfaceHover ?? this.surfaceHover,
        divider: divider ?? this.divider,
        scrim: scrim ?? this.scrim,
        accent: accent ?? this.accent,
        accentBright: accentBright ?? this.accentBright,
        accentDim: accentDim ?? this.accentDim,
        accentWash: accentWash ?? this.accentWash,
        textPrimary: textPrimary ?? this.textPrimary,
        textSecondary: textSecondary ?? this.textSecondary,
        textTertiary: textTertiary ?? this.textTertiary,
        textOnAccent: textOnAccent ?? this.textOnAccent,
        error: error ?? this.error,
        warning: warning ?? this.warning,
        success: success ?? this.success,
        info: info ?? this.info,
      );

  /// This palette with its accent taken from [seed], the colour the user picked
  /// for the whole system.
  ///
  /// The hue and saturation are kept and only the lightness moves, just far
  /// enough to stay legible: a system accent is chosen to look good on a
  /// taskbar, and can be anything from near-black to pale yellow. On dark it is
  /// lightened until it reads against the surfaces, on light darkened.
  XPalette withAccent(Color seed) {
    final hsl = HSLColor.fromColor(seed.withValues(alpha: 1));
    Color at(double lightness) =>
        hsl.withLightness(lightness.clamp(0.0, 1.0)).toColor();

    bool legible(Color color) =>
        contrast(color, background) >= 4.5 &&
        contrast(color, surfaceRaised) >= 4.5 &&
        contrast(color, textOnAccent) >= 4.5;

    var lightness = hsl.lightness;
    while (!legible(at(lightness)) && (isDark ? lightness < 1 : lightness > 0)) {
      lightness += isDark ? 0.01 : -0.01;
    }
    final accent = at(lightness);
    return copyWith(
      accent: accent,
      // Drawn as a fill, not read: as vivid as the theme allows.
      accentBright: at(
        isDark ? math.min(lightness + 0.12, 0.92) : math.max(lightness, 0.5),
      ),
      accentDim: at(isDark ? lightness * 0.7 : (lightness + 0.5) / 2),
      accentWash: accent.withValues(alpha: 0x1F / 0xFF),
    );
  }

  /// WCAG contrast between two opaque colours, 1 to 21.
  static double contrast(Color a, Color b) {
    final la = a.computeLuminance();
    final lb = b.computeLuminance();
    return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
  }

  /// Switches outright at the halfway point rather than blending.
  ///
  /// The app runs with animations disabled, so a theme change is a single
  /// instant repaint and there is nothing to interpolate.
  @override
  XPalette lerp(ThemeExtension<XPalette>? other, double t) {
    if (other is! XPalette) return this;
    return t < 0.5 ? this : other;
  }
}

/// Access to the palette in scope.
abstract final class XColors {
  /// The palette for the current theme.
  ///
  /// Falls back to [XPalette.dark] so a widget pulled into a bare `MaterialApp`
  /// in a test still renders rather than throwing.
  static XPalette of(BuildContext context) =>
      Theme.of(context).extension<XPalette>() ?? XPalette.dark;
}

/// `context.colors.textSecondary` — the form every widget uses.
///
/// Short enough to sit inline in an expression-bodied `build`, which is most
/// of them, so no widget has to restructure itself to read a colour.
extension XPaletteContext on BuildContext {
  XPalette get colors => XColors.of(this);
}

/// Spacing scale. Using a scale rather than arbitrary numbers is what keeps a
/// dense, information-heavy UI from looking accidental.
abstract final class XSpace {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;
  static const double xxl = 32;

  /// Height of a track row. Deliberately compact: more music per screen.
  static const double rowHeight = 52;

  /// Height of the persistent player bar.
  static const double playerBarHeight = 72;

  /// Width of the desktop navigation rail, before the user has dragged it.
  static const double railWidth = 216;

  /// How far the rail may be dragged.
  ///
  /// The lower bound is where a playlist's cover, its name and its row menu
  /// still fit; below that the rail is not narrow, it is broken. The upper one
  /// is generous — some people keep long playlist names — but not so generous
  /// that the rail can eat the window it lives in.
  static const double minRailWidth = 150;
  static const double maxRailWidth = 460;

  /// Below this width the app switches to the mobile layout.
  static const double compactBreakpoint = 720;

  /// The width a screen actually has: the window, less the rail beside it.
  ///
  /// A screen that asks the window how wide it is gets an answer a rail's worth
  /// too generous on every desktop layout, which is how header rows came to
  /// overflow on windows only a little over the breakpoint.
  ///
  /// [rail] is the rail's current width, which the user can drag. Callers that
  /// do not have it to hand get the default, which is what the constant was
  /// before the rail could be resized.
  static double contentWidth(BuildContext context, {double rail = railWidth}) {
    final width = MediaQuery.sizeOf(context).width;
    return width >= compactBreakpoint ? width - rail : width;
  }
}

abstract final class XRadius {
  static const Radius small = Radius.circular(4);
  static const Radius medium = Radius.circular(6);
  static const Radius large = Radius.circular(10);

  static const BorderRadius allSmall = BorderRadius.all(small);
  static const BorderRadius allMedium = BorderRadius.all(medium);
  static const BorderRadius allLarge = BorderRadius.all(large);
}

/// Replaces every route transition with an instant cut.
///
/// The user asked for no animation except scrolling, and route transitions are
/// the single largest source of motion in a Material app.
class _InstantPageTransitions extends PageTransitionsBuilder {
  const _InstantPageTransitions();

  @override
  Widget buildTransitions<T>(
    PageRoute<T>? route,
    BuildContext? context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) =>
      child;
}

abstract final class XTheme {
  /// Null means the platform's own font. The screenshot tool names one,
  /// because Flutter's test engine draws every glyph as a box otherwise.
  @visibleForTesting
  static String? fontFamily;

  /// Zero-duration page transitions on every platform.
  static const PageTransitionsTheme _pageTransitions = PageTransitionsTheme(
    builders: {
      TargetPlatform.android: _InstantPageTransitions(),
      TargetPlatform.windows: _InstantPageTransitions(),
      TargetPlatform.linux: _InstantPageTransitions(),
      TargetPlatform.macOS: _InstantPageTransitions(),
      TargetPlatform.iOS: _InstantPageTransitions(),
      TargetPlatform.fuchsia: _InstantPageTransitions(),
    },
  );

  /// [accent] replaces XPlay's own orange; see [XPalette.withAccent].
  static ThemeData dark({Color? accent}) => _with(XPalette.dark, accent);

  static ThemeData light({Color? accent}) => _with(XPalette.light, accent);

  static ThemeData _with(XPalette palette, Color? accent) =>
      build(accent == null ? palette : palette.withAccent(accent));

  /// Builds the whole theme from one palette.
  static ThemeData build(XPalette colors) {
    final isDark = colors.isDark;

    final colorScheme = ColorScheme(
      brightness: colors.brightness,
      primary: colors.accent,
      onPrimary: colors.textOnAccent,
      secondary: colors.accentBright,
      onSecondary: colors.textOnAccent,
      surface: colors.surface,
      onSurface: colors.textPrimary,
      error: colors.error,
      onError: isDark ? colors.textOnAccent : const Color(0xFFFFFFFF),
      outline: colors.divider,
      surfaceContainerHighest: colors.surfaceRaised,
    );

    final base = ThemeData(
      useMaterial3: true,
      fontFamily: fontFamily,
      brightness: colors.brightness,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: colors.background,
      canvasColor: colors.background,
      pageTransitionsTheme: _pageTransitions,

      // Kill Material's touch feedback animations outright. A flat colour
      // change on hover reads as more responsive than an expanding ripple,
      // and costs nothing to render.
      splashFactory: NoSplash.splashFactory,
      splashColor: Colors.transparent,
      highlightColor: Colors.transparent,
      hoverColor: colors.surfaceHover,

      dividerColor: colors.divider,
      dividerTheme: DividerThemeData(
        color: colors.divider,
        thickness: 1,
        space: 1,
      ),
      extensions: [colors],
    );

    return base.copyWith(
      textTheme: _textTheme(base.textTheme, colors)
          .apply(fontFamily: fontFamily),
      appBarTheme: AppBarTheme(
        backgroundColor: colors.background,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: TextStyle(
          fontFamily: fontFamily,
          color: colors.textPrimary,
          fontSize: 17,
          fontWeight: FontWeight.w600,
        ),
        iconTheme: IconThemeData(color: colors.textSecondary, size: 20),
        systemOverlayStyle: SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          statusBarIconBrightness:
              isDark ? Brightness.light : Brightness.dark,
          statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
          systemNavigationBarColor: colors.background,
          systemNavigationBarIconBrightness:
              isDark ? Brightness.light : Brightness.dark,
        ),
      ),
      iconTheme: IconThemeData(color: colors.textSecondary, size: 20),
      listTileTheme: ListTileThemeData(
        dense: true,
        horizontalTitleGap: XSpace.md,
        iconColor: colors.textSecondary,
        textColor: colors.textPrimary,
        selectedColor: colors.accent,
        selectedTileColor: colors.accentWash,
      ),
      sliderTheme: SliderThemeData(
        activeTrackColor: colors.accent,
        inactiveTrackColor: colors.divider,
        thumbColor: isDark ? colors.accentBright : colors.accent,
        overlayColor: Colors.transparent,
        trackHeight: 3,
        thumbShape: const RoundSliderThumbShape(
          enabledThumbRadius: 6,
          // No growth on press: that is an animation.
          pressedElevation: 0,
          elevation: 0,
        ),
        overlayShape: SliderComponentShape.noOverlay,
        showValueIndicator: ShowValueIndicator.never,
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: colors.accent,
        linearTrackColor: colors.divider,
        linearMinHeight: 3,
      ),
      chipTheme: ChipThemeData(
        backgroundColor: colors.surfaceRaised,
        selectedColor: colors.accentWash,
        checkmarkColor: colors.accent,
        side: BorderSide(color: colors.divider),
        labelStyle: TextStyle(
          fontFamily: fontFamily,
          color: colors.textSecondary,
          fontSize: 12.5,
          fontWeight: FontWeight.w500,
        ),
        secondaryLabelStyle: TextStyle(
          fontFamily: fontFamily,
          color: colors.accent,
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
        ),
        padding: const EdgeInsets.symmetric(horizontal: XSpace.sm, vertical: 2),
        shape: const RoundedRectangleBorder(borderRadius: XRadius.allSmall),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: colors.surfaceRaised,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: XSpace.md,
          vertical: XSpace.md,
        ),
        hintStyle: TextStyle(fontFamily: fontFamily, color: colors.textTertiary, fontSize: 14),
        border: OutlineInputBorder(
          borderRadius: XRadius.allMedium,
          borderSide: BorderSide(color: colors.divider),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: XRadius.allMedium,
          borderSide: BorderSide(color: colors.divider),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: XRadius.allMedium,
          borderSide: BorderSide(color: colors.accent, width: 1.5),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: XRadius.allMedium,
          borderSide: BorderSide(color: colors.error),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: colors.accent,
          foregroundColor: colors.textOnAccent,
          disabledBackgroundColor: colors.surfaceHover,
          disabledForegroundColor: colors.textTertiary,
          elevation: 0,
          shape: const RoundedRectangleBorder(borderRadius: XRadius.allMedium),
          padding: const EdgeInsets.symmetric(
            horizontal: XSpace.lg,
            vertical: XSpace.md,
          ),
          textStyle: TextStyle(fontFamily: fontFamily, fontSize: 14, fontWeight: FontWeight.w600),
          animationDuration: Duration.zero,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: colors.textPrimary,
          side: BorderSide(color: colors.divider),
          shape: const RoundedRectangleBorder(borderRadius: XRadius.allMedium),
          padding: const EdgeInsets.symmetric(
            horizontal: XSpace.lg,
            vertical: XSpace.md,
          ),
          textStyle: TextStyle(fontFamily: fontFamily, fontSize: 14, fontWeight: FontWeight.w500),
          animationDuration: Duration.zero,
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: colors.accent,
          shape: const RoundedRectangleBorder(borderRadius: XRadius.allSmall),
          textStyle: TextStyle(fontFamily: fontFamily, fontSize: 14, fontWeight: FontWeight.w500),
          animationDuration: Duration.zero,
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: colors.surfaceRaised,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: const RoundedRectangleBorder(borderRadius: XRadius.allLarge),
        titleTextStyle: TextStyle(
          fontFamily: fontFamily,
          color: colors.textPrimary,
          fontSize: 17,
          fontWeight: FontWeight.w600,
        ),
        contentTextStyle: TextStyle(
          fontFamily: fontFamily,
          color: colors.textSecondary,
          fontSize: 14,
          height: 1.45,
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: colors.surfaceRaised,
        surfaceTintColor: Colors.transparent,
        elevation: 4,
        shape: const RoundedRectangleBorder(borderRadius: XRadius.allMedium),
        textStyle: TextStyle(fontFamily: fontFamily, color: colors.textPrimary, fontSize: 13.5),
      ),
      tooltipTheme: TooltipThemeData(
        waitDuration: const Duration(milliseconds: 600),
        decoration: BoxDecoration(
          color: colors.surfaceHover,
          borderRadius: XRadius.allSmall,
        ),
        textStyle: TextStyle(fontFamily: fontFamily, color: colors.textPrimary, fontSize: 12),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: colors.surfaceRaised,
        contentTextStyle: TextStyle(fontFamily: fontFamily, color: colors.textPrimary, fontSize: 13.5),
        actionTextColor: colors.accent,
        behavior: SnackBarBehavior.floating,
        elevation: 0,
        shape: const RoundedRectangleBorder(borderRadius: XRadius.allMedium),
      ),
      scrollbarTheme: ScrollbarThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.hovered)
              ? colors.textTertiary
              : colors.divider,
        ),
        thickness: const WidgetStatePropertyAll(8),
        radius: XRadius.small,
        // Fading the scrollbar in and out is motion; keep it visible.
        thumbVisibility: const WidgetStatePropertyAll(true),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? colors.accent
              : colors.textTertiary,
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? colors.accentWash
              : colors.surfaceHover,
        ),
        trackOutlineColor: WidgetStatePropertyAll(colors.divider),
      ),
      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? colors.accent
              : Colors.transparent,
        ),
        checkColor: WidgetStatePropertyAll(colors.textOnAccent),
        side: BorderSide(color: colors.textTertiary, width: 1.5),
        shape: const RoundedRectangleBorder(borderRadius: XRadius.allSmall),
      ),
    );
  }

  static TextTheme _textTheme(TextTheme base, XPalette colors) => base.copyWith(
        titleLarge: TextStyle(
          color: colors.textPrimary,
          fontSize: 22,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.3,
        ),
        titleMedium: TextStyle(
          color: colors.textPrimary,
          fontSize: 16,
          fontWeight: FontWeight.w600,
        ),
        titleSmall: TextStyle(
          color: colors.textPrimary,
          fontSize: 14,
          fontWeight: FontWeight.w600,
        ),
        bodyLarge: TextStyle(color: colors.textPrimary, fontSize: 14.5),
        bodyMedium: TextStyle(color: colors.textSecondary, fontSize: 13.5),
        bodySmall: TextStyle(color: colors.textTertiary, fontSize: 12),
        labelLarge: TextStyle(
          color: colors.textPrimary,
          fontSize: 13.5,
          fontWeight: FontWeight.w500,
        ),
        labelMedium: TextStyle(
          color: colors.textSecondary,
          fontSize: 12,
          fontWeight: FontWeight.w500,
          letterSpacing: 0.2,
        ),
        labelSmall: TextStyle(
          color: colors.textTertiary,
          fontSize: 11,
          fontWeight: FontWeight.w500,
          letterSpacing: 0.4,
        ),
      );
}

/// Scroll behaviour that keeps scrolling smooth while everything else stays
/// still, and enables mouse drag on desktop.
class XScrollBehavior extends MaterialScrollBehavior {
  const XScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => const {
        PointerDeviceKind.touch,
        PointerDeviceKind.mouse,
        PointerDeviceKind.trackpad,
        PointerDeviceKind.stylus,
      };

  /// No overscroll glow or stretch: both are animations.
  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) =>
      child;
}
