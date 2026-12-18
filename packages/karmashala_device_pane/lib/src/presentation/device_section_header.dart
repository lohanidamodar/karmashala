import 'package:flutter/material.dart';

import 'package:karmashala_ui/icons.dart';
import 'package:karmashala_ui/panes.dart';
import 'package:karmashala_ui/rows.dart';
import 'package:karmashala_ui/tokens.dart';

import 'device_list_row.dart';

/// The heading over one group of devices — the app's group label, as in the
/// Explorer and Settings — with the one control that governs the group at the
/// right, in the column the rows' own actions end in.
class DeviceSectionHeader extends StatelessWidget {
  const DeviceSectionHeader({required this.title, this.action, super.key});

  /// Written in any case; drawn uppercase.
  final String title;

  /// The group's own control — a [DeviceSectionAction]. On the heading because
  /// it decides how everything in the group will start, not how one row will.
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final density = UiDensity.of(context);
    return Padding(
      padding: EdgeInsets.only(
        left: DeviceListMetrics.inset,
        right: action == null
            ? DeviceListMetrics.inset
            : DeviceListMetrics.inset - DeviceListMetrics.glyphMargin(density),
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: ExplorerRow.slotOf(density)),
        child: Row(
          children: [
            Expanded(child: EyebrowLabel(title, maxLines: 1)),
            ?action,
          ],
        ),
      ),
    );
  }
}

/// The settings of a group of devices, behind a gear in a row action's slot.
class DeviceSectionAction extends StatelessWidget {
  const DeviceSectionAction({
    required this.tooltip,
    required this.onPressed,
    this.icon = AppIcons.gearSix,
    super.key,
  });

  final String tooltip;
  final VoidCallback onPressed;
  final IconData icon;

  @override
  Widget build(BuildContext context) =>
      ExplorerRowAction(tooltip: tooltip, icon: icon, onPressed: onPressed);
}

/// The heading over one machine's devices, when the list holds more than this
/// machine's: its name, and how its link stands under it ("offline — …").
/// Above the group labels, so a host reads as the larger grouping.
class DeviceHostHeader extends StatelessWidget {
  const DeviceHostHeader({required this.title, this.subtitle, super.key});

  final String title;

  /// One line under the name — how it is reached, or why it is not.
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        DeviceListMetrics.inset,
        DeviceListMetrics.sectionGap,
        DeviceListMetrics.inset,
        0,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleSmall,
          ),
          if (subtitle != null) ...[
            const SizedBox(height: Insets.xxs),
            Text(subtitle!, style: UiDensity.of(context).muted(theme)),
          ],
        ],
      ),
    );
  }
}
