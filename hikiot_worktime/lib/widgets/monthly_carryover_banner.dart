import 'package:flutter/material.dart';

import '../models/monthly_report_balance.dart';

/// 统一的均衡后盈余 / 亏欠 / 已平衡提示卡片。
///
/// 供整月建议弹窗、本周批量填报确认弹窗、单日提交确认内联卡片与月底核对弹窗复用，
/// 保持颜色语义、图标与文案口径完全一致。
class MonthlyCarryoverBanner extends StatelessWidget {
  const MonthlyCarryoverBanner({
    super.key,
    required this.summary,
    this.compact = false,
  });

  final MonthlyCarryoverSummary summary;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;

    final Color backgroundColor;
    final Color borderColor;
    final Color accentColor;
    final Color titleColor;
    final Color detailColor;
    final IconData icon;

    if (summary.exceedsLimit) {
      backgroundColor = colors.errorContainer;
      borderColor = colors.error;
      accentColor = colors.error;
      titleColor = colors.onErrorContainer;
      detailColor = colors.onErrorContainer;
      icon = Icons.warning_amber_rounded;
    } else {
      switch (summary.kind) {
        case MonthlyCarryoverKind.balanced:
          backgroundColor = Color.alphaBlend(
            colors.primary.withValues(alpha: dark ? 0.14 : 0.06),
            colors.surfaceContainerLow,
          );
          borderColor = colors.primary.withValues(alpha: 0.35);
          accentColor = colors.primary;
          titleColor = colors.onSurface;
          detailColor = colors.onSurfaceVariant;
          icon = Icons.check_circle_outline_rounded;
        case MonthlyCarryoverKind.surplus:
          backgroundColor = Color.alphaBlend(
            colors.primary.withValues(alpha: dark ? 0.18 : 0.08),
            colors.surfaceContainerLow,
          );
          borderColor = colors.primary.withValues(alpha: 0.45);
          accentColor = colors.primary;
          titleColor = colors.onSurface;
          detailColor = colors.onSurfaceVariant;
          icon = Icons.trending_up_rounded;
        case MonthlyCarryoverKind.deficit:
          final amber = dark
              ? const Color(0xFFFFB74D)
              : const Color(0xFFE65100);
          backgroundColor = Color.alphaBlend(
            amber.withValues(alpha: dark ? 0.18 : 0.09),
            colors.surfaceContainerLow,
          );
          borderColor = amber.withValues(alpha: 0.55);
          accentColor = amber;
          titleColor = colors.onSurface;
          detailColor = colors.onSurfaceVariant;
          icon = Icons.trending_down_rounded;
      }
    }

    return Container(
      width: double.infinity,
      padding: EdgeInsets.all(compact ? 8 : 10),
      decoration: BoxDecoration(
        color: backgroundColor,
        border: Border.all(color: borderColor),
        borderRadius: BorderRadius.circular(compact ? 8 : 10),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: compact ? 16 : 18, color: accentColor),
          ),
          SizedBox(width: compact ? 6 : 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  summary.title,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontSize: compact ? 12.5 : null,
                    fontWeight: FontWeight.w600,
                    color: titleColor,
                  ),
                ),
                SizedBox(height: compact ? 2 : 4),
                Text(
                  summary.detail,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: detailColor,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
