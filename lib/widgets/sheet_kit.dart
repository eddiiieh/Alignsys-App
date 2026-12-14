// Shared building blocks for the redesigned bottom sheets (profile menu,
// repository switcher, login repository picker) and the Proceed button.
// These were private (_SheetTones etc.) in the home screen file.
// Now they're public so the login screen can use them too.

import 'package:flutter/material.dart';
import 'package:mfiles_app/theme/app_colors.dart';

/// Mode-aware tones for the sheets. Dark mode uses white washes (tonal
/// elevation); light mode falls back to your existing tokens / black washes.
class SheetTones {
  final Color group;
  final Color tile;
  final Color hairline;
  final Color handle;
  final Color topEdge;

  /// Icon colour + tile fill for the "current / selected" vault row.
  final Color vaultIcon;
  final Color vaultTile;

  final Color success;

  /// Solid blue action (Proceed button, selected check) and its quiet
  /// disabled equivalent.
  final Color actionFill;
  final Color disabledFill;
  final Color disabledText;

  const SheetTones({
    required this.group,
    required this.tile,
    required this.hairline,
    required this.handle,
    required this.topEdge,
    required this.vaultIcon,
    required this.vaultTile,
    required this.success,
    required this.actionFill,
    required this.disabledFill,
    required this.disabledText,
  });

  factory SheetTones.of(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final c = context.colors;
    return isDark
        ? SheetTones(
          group: Colors.white.withValues(alpha: 0.05),
          tile: Colors.white.withValues(alpha: 0.07),
          hairline: Colors.white.withValues(alpha: 0.07),
          handle: Colors.white.withValues(alpha: 0.25),
          topEdge: Colors.white.withValues(alpha: 0.08),
          vaultIcon: const Color(0xFF8FA8F8),
          vaultTile: AppColors.primary.withValues(alpha: 0.35),
          success: const Color(0xFF5FD38D),
          actionFill: const Color(0xFF2F63BD),
          disabledFill: Colors.white.withValues(alpha: 0.08),
          disabledText: const Color(0xFF6B7385),
        )
        : SheetTones(
          group: c.surfaceSunken,
          tile: c.surfaceElevated,
          hairline: Colors.black.withValues(alpha: 0.07),
          handle: Colors.black.withValues(alpha: 0.15),
          topEdge: Colors.black.withValues(alpha: 0.05),
          vaultIcon: AppColors.primary,
          vaultTile: c.brandTint,
          success: const Color(0xFF1E8E4A),
          actionFill: AppColors.primary,
          disabledFill: Colors.black.withValues(alpha: 0.06),
          disabledText: const Color(0xFF98A1B3),
        );
  }
}

/// Small translucent 30pt circle button for use on the blue banner.
class CircleIconButton extends StatelessWidget {
  final String tooltip;
  final VoidCallback onTap;
  final Widget child;

  const CircleIconButton({
    super.key,
    required this.tooltip,
    required this.onTap,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.white.withValues(alpha: 0.16),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          customBorder: const CircleBorder(),
          child: SizedBox(
            width: 30,
            height: 30,
            child: Center(child: child),
          ),
        ),
      ),
    );
  }
}

/// Green "Active" status pill (check + label).
class ActivePill extends StatelessWidget {
  const ActivePill({super.key});

  @override
  Widget build(BuildContext context) {
    final color = SheetTones.of(context).success;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.check_rounded, size: 13, color: color),
          const SizedBox(width: 4),
          Text(
            'Active',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

/// One row inside a grouped block: icon tile, title, trailing widget.
/// Must sit under a Material (the group provides it) so the ripple renders.
class SheetRow extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final Color tileColor;
  final String title;
  final Color titleColor;
  final FontWeight titleWeight;
  final Widget trailing;
  final VoidCallback? onTap;

  const SheetRow({
    super.key,
    required this.icon,
    required this.iconColor,
    required this.tileColor,
    required this.title,
    required this.titleColor,
    required this.trailing,
    this.titleWeight = FontWeight.w500,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: tileColor,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(icon, size: 18, color: iconColor),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: titleWeight,
                  color: titleColor,
                ),
              ),
            ),
            const SizedBox(width: 8),
            trailing,
          ],
        ),
      ),
    );
  }
}