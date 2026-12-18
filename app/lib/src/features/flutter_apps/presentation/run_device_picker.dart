import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:karmashala_ui/icons.dart';
import 'package:karmashala_ui/menus.dart';
import 'package:karmashala_ui/tokens.dart';

import '../../../app/widgets/row_menu_sheet.dart';
import '../../devices/application/remote_devices.dart';
import '../application/remote_runs.dart';

/// **Which device a run goes to**: one compact row naming it, and a menu of
/// the server's own devices, then every other machine's, by machine — or
/// any id typed by hand, for a device no list shows (a browser, a desktop,
/// a phone plugged in after the list was read).
class RunDevicePicker extends ConsumerWidget {
  const RunDevicePicker({
    required this.selectedId,
    required this.onChanged,
    this.enabled = true,
    super.key,
  });

  /// The chosen id — `<peerId>/<id>` for another machine's — or null.
  final String? selectedId;
  final ValueChanged<String> onChanged;
  final bool enabled;

  static const _pick = 'device:';
  static const _other = 'other';

  /// The menu: a group per machine, the chosen id first when no group lists
  /// it, then "Other device id…".
  static List<PopupMenuEntry<String>> itemsFor(
    List<RunDeviceGroup> groups,
    String? selectedId,
  ) {
    final unlisted =
        selectedId != null && findRunDevice(groups, selectedId) == null;
    return [
      if (unlisted) ...[
        DesktopMenuHeader<String>('Chosen'),
        DesktopMenuDetailItem<String>(
          value: '$_pick$selectedId',
          label: selectedId,
          detail: 'Not listed now',
          icon: AppIcons.deviceMobile,
          selected: true,
        ),
      ],
      for (final group in groups) ...[
        DesktopMenuHeader<String>(group.title),
        if (group.devices.isEmpty)
          DesktopMenuDetailItem<String>(
            value: '',
            label: 'No devices',
            detail: group.note ?? 'Nothing connected or running',
            enabled: false,
          ),
        for (final device in group.devices)
          DesktopMenuDetailItem<String>(
            value: '$_pick${device.id}',
            label: device.name,
            detail: group.note ?? device.detail,
            detailMaxLines: 1,
            icon: AppIcons.deviceMobile,
            selected: device.id == selectedId,
            // A machine that is not connected cannot run anything.
            enabled: group.note == null,
          ),
      ],
      const DesktopMenuDivider(),
      DesktopMenuItem<String>(
        value: _other,
        label: 'Other device id…',
        icon: AppIcons.pencilSimple,
      ),
    ];
  }

  /// What the closed picker says: the device's name and, elsewhere, its
  /// machine; the bare id when no list has it.
  static String labelFor(List<RunDeviceGroup> groups, String? selectedId) {
    if (selectedId == null) return 'Choose a device';
    final found = findRunDevice(groups, selectedId);
    if (found == null) return selectedId;
    return found.group.peerId == null
        ? found.device.name
        : '${found.device.name} · ${found.group.title}';
  }

  Future<void> _open(BuildContext anchor, List<RunDeviceGroup> groups) async {
    final items = itemsFor(groups, selectedId);
    final compact = WidthClass.of(MediaQuery.sizeOf(anchor).width).isCompact;
    final picked = compact
        ? await showRowMenuSheet(anchor, 'Run on', items)
        : await showDesktopMenuUnder<String>(anchor, items);
    if (picked == null || !anchor.mounted) return;
    if (picked == _other) {
      final typed = await showDialog<String>(
        context: anchor,
        builder: (_) => _OtherDeviceDialog(initial: selectedId),
      );
      if (typed != null && typed.isNotEmpty) onChanged(typed);
    } else if (picked.startsWith(_pick)) {
      onChanged(picked.substring(_pick.length));
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final listing =
        ref.watch(remoteDeviceListingProvider).value ??
        RemoteDeviceListing.empty;
    final groups = runDeviceGroups(listing);
    final label = labelFor(groups, selectedId);

    return Builder(
      builder: (anchor) => Semantics(
        button: true,
        enabled: enabled,
        label: 'Run on: $label',
        excludeSemantics: true,
        child: InkWell(
          key: const ValueKey('run-device-picker'),
          onTap: enabled ? () => _open(anchor, groups) : null,
          borderRadius: BorderRadius.circular(Radii.sm),
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              maxWidth: Chrome.toolbarPickerMaxWidth,
              minHeight: Chrome.menuRow,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: Insets.xs),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    AppIcons.deviceMobile,
                    size: Chrome.iconAction,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: Insets.xs),
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall,
                    ),
                  ),
                  const Icon(AppIcons.caretDown, size: Chrome.iconAction),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A device id typed by hand: `chrome`, `windows`, `mac/<udid>`.
class _OtherDeviceDialog extends StatefulWidget {
  const _OtherDeviceDialog({this.initial});

  final String? initial;

  @override
  State<_OtherDeviceDialog> createState() => _OtherDeviceDialogState();
}

class _OtherDeviceDialogState extends State<_OtherDeviceDialog> {
  late final _id = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _id.dispose();
    super.dispose();
  }

  void _done() => Navigator.of(context).pop(_id.text.trim());

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Run on device'),
    content: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: DialogWidth.narrow),
      child: TextField(
        key: const ValueKey('run-device-other-id'),
        controller: _id,
        autofocus: true,
        style: Theme.of(context).textTheme.bodySmall,
        decoration: const InputDecoration(
          isDense: true,
          labelText: 'Device id',
          hintText: 'chrome, emulator-5554, mac/<udid>',
        ),
        onSubmitted: (_) => _done(),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      FilledButton(onPressed: _done, child: const Text('Use')),
    ],
  );
}
