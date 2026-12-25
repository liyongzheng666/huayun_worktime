import 'package:flutter/material.dart';

import '../core/theme/legacy_theme_colors.dart';
import '../core/theme/theme.dart';
import '../models/attendance_anomaly.dart';
import '../utils/haptic_utils.dart';

/// 三页共用的「问题日期」异常提示横幅。
///
/// 统一呈现具体异常原因，并提供「修改上班时长」与「确认如实记录」快捷动作。
class AttendanceAnomalyBanner extends StatelessWidget {
  const AttendanceAnomalyBanner({
    super.key,
    required this.anomaly,
    required this.onCorrectDuration,
    this.onDismissAnomaly,
    this.compact = false,
  });

  final AttendanceAnomaly anomaly;
  final VoidCallback onCorrectDuration;
  final VoidCallback? onDismissAnomaly;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final isMissing = anomaly.isMissingPunch;
    final accentColor = isMissing ? AppColors.error : AppColors.warningDark;
    final borderColor = isMissing
        ? AppColors.error.withValues(alpha: 0.55)
        : AppColors.warning.withValues(alpha: 0.7);
    final bgColor = LegacyThemeColors.panel(
      context,
      isMissing ? const Color(0xFFFFF3F2) : AppColors.warningLight,
    );

    return Container(
      key: ValueKey('attendance-anomaly-banner-${anomaly.dateStr}'),
      width: double.infinity,
      padding: EdgeInsets.all(compact ? 11 : 13),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: borderColor, width: 1.2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                isMissing
                    ? Icons.error_outline_rounded
                    : Icons.warning_amber_rounded,
                size: compact ? 18 : 20,
                color: accentColor,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '问题日期 · ${anomaly.headline}',
                      style: TextStyle(
                        fontSize: compact ? 13 : 13.5,
                        fontWeight: FontWeight.w700,
                        color: accentColor,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      anomaly.detail,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.4,
                        color: accentColor.withValues(alpha: 0.92),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              FilledButton.icon(
                key: ValueKey('anomaly-correct-btn-${anomaly.dateStr}'),
                onPressed: () {
                  HapticUtils.lightImpact();
                  onCorrectDuration();
                },
                style: FilledButton.styleFrom(
                  backgroundColor: accentColor,
                  foregroundColor: Colors.white,
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  textStyle: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                icon: const Icon(Icons.edit_calendar_outlined, size: 15),
                label: const Text('修改上班时长'),
              ),
              if (onDismissAnomaly != null)
                OutlinedButton.icon(
                  key: ValueKey('anomaly-dismiss-btn-${anomaly.dateStr}'),
                  onPressed: () {
                    HapticUtils.selectionClick();
                    onDismissAnomaly!();
                  },
                  style: OutlinedButton.styleFrom(
                    foregroundColor: accentColor,
                    side: BorderSide(color: borderColor),
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    textStyle: const TextStyle(fontSize: 12),
                  ),
                  icon: const Icon(Icons.check_circle_outline, size: 15),
                  label: const Text('确认如实记录'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
