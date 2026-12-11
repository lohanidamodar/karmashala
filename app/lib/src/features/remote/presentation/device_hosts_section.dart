import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart'
    show DevicePeer, DataRefused;
import 'package:karmashala_ui/dialogs.dart';
import 'package:karmashala_ui/tokens.dart';

import '../../../core/util/failure_words.dart';
import '../../devices/application/remote_devices.dart';
import '../../settings/presentation/settings_row.dart';
import '../../settings/presentation/settings_section.dart';

/// The command a person runs on the machine whose devices this server will
/// use: a pairing that grants devices and nothing else.
const String kDeviceHostPairCommand =
    'karmashala_host pair --grants device_host --address=<its LAN IP>:47820';

/// Settings → Machines → Device hosts (remote devices, P1): the machines whose
/// emulators and simulators this server uses — a Mac's, from Windows — each
/// with how its link stands, *Add a device host* and *Remove*. Not the
/// server this window is a client of: that is the list above it.
class DeviceHostsSection extends ConsumerWidget {
  const DeviceHostsSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final peers = ref.watch(devicePeersProvider);
    final list = peers.value ?? const <DevicePeer>[];
    return SettingsSection(
      title: 'DEVICE HOSTS',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final peer in list)
            SettingsRow(
              key: Key('device-host-row-${peer.id}'),
              label: peer.name,
              help: devicePeerStateLine(peer),
              stackedFit: SettingsControlFit.start,
              control: TextButton(
                key: Key('device-host-remove-${peer.id}'),
                onPressed: () => _remove(context, ref, peer),
                child: const Text('Remove'),
              ),
            ),
          if (peers.error case final error?)
            SettingsNote(
              error is DataRefused
                  ? 'This server cannot use another machine\'s devices: '
                        '${error.message}'
                  : 'Could not read the device hosts: ${describeFailure(error)}',
            )
          else if (peers.isLoading && !peers.hasValue)
            const SettingsNote('Reading the device hosts…'),
          SettingsRow(
            label: 'A machine with emulators or simulators',
            help:
                'Use a Mac\'s iOS Simulators, or another machine\'s '
                'emulators, from here. On that machine run '
                '`$kDeviceHostPairCommand`, then add it here.',
            control: OutlinedButton(
              key: const Key('device-host-add'),
              onPressed: () => AddDeviceHostDialog.show(context),
              child: const Text('Add a device host'),
            ),
          ),
        ],
      ),
    );
  }

  static Future<void> _remove(
    BuildContext context,
    WidgetRef ref,
    DevicePeer peer,
  ) async {
    final confirmed = await showConfirmDialog(
      context,
      title: 'Remove ${peer.name}?',
      message:
          'Its devices leave this list and agents can no longer use them. '
          'Using them again takes a new pairing code.',
      confirmLabel: 'Remove',
      destructive: true,
    );
    if (!confirmed) return;
    try {
      await ref.read(devicePeersProvider.notifier).remove(peer.id);
    } on Object catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(
              'Could not remove ${peer.name}: ${describeFailure(error)}',
            ),
          ),
        );
      }
    }
  }
}

/// *Add a device host*: the code the other machine's `pair --grants
/// device_host` printed, its `host:port` when the code names none, and what
/// to call it.
class AddDeviceHostDialog extends ConsumerStatefulWidget {
  const AddDeviceHostDialog({super.key});

  static Future<void> show(BuildContext context) => showDialog<void>(
    context: context,
    builder: (_) => const AddDeviceHostDialog(),
  );

  @override
  ConsumerState<AddDeviceHostDialog> createState() =>
      _AddDeviceHostDialogState();
}

class _AddDeviceHostDialogState extends ConsumerState<AddDeviceHostDialog> {
  final _code = TextEditingController();
  final _address = TextEditingController();
  final _name = TextEditingController();
  var _busy = false;
  String? _codeError;
  String? _addressError;
  String? _error;

  @override
  void dispose() {
    _code.dispose();
    _address.dispose();
    _name.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    final codeError = validatePairingCode(_code.text);
    final addressError = validateHostAddress(_address.text);
    setState(() {
      _codeError = codeError;
      _addressError = addressError;
      _error = null;
    });
    if (codeError != null || addressError != null) return;
    setState(() => _busy = true);
    try {
      await ref
          .read(devicePeersProvider.notifier)
          .add(code: _code.text, address: _address.text, name: _name.text);
      if (mounted) Navigator.of(context).pop();
    } on DataRefused catch (refusal) {
      if (mounted) setState(() => _error = refusal.message);
    } on Object catch (error) {
      if (mounted)
        setState(() => _error = 'Pairing failed: ${describeFailure(error)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Add a device host'),
      content: BoundedDialogContent(
        width: DialogWidth.narrow,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'On the machine with the emulators or simulators run '
              '`$kDeviceHostPairCommand`, then paste the code it printed.',
            ),
            if (_error != null) ...[
              const SizedBox(height: Insets.sm),
              DesktopErrorBanner(_error!),
            ],
            const SizedBox(height: Insets.sm),
            TextField(
              key: const Key('device-host-code'),
              controller: _code,
              minLines: 1,
              maxLines: 4,
              decoration: InputDecoration(
                labelText: 'Pairing code',
                errorText: _codeError,
              ),
            ),
            const SizedBox(height: Insets.xs),
            TextField(
              key: const Key('device-host-address'),
              controller: _address,
              decoration: InputDecoration(
                labelText: 'Address (host:port), if the code names none',
                errorText: _addressError,
              ),
            ),
            const SizedBox(height: Insets.xs),
            TextField(
              key: const Key('device-host-name'),
              controller: _name,
              decoration: const InputDecoration(labelText: 'Name (optional)'),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('device-host-pair'),
          onPressed: _busy ? null : _add,
          child: Text(_busy ? 'Pairing…' : 'Add'),
        ),
      ],
    );
  }
}
