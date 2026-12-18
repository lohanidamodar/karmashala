import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart'
    show splitRemoteDeviceId;
import 'package:karmashala_ui/icons.dart';
import 'package:karmashala_ui/panes.dart';
import 'package:karmashala_ui/tokens.dart';
import 'package:xterm2/xterm.dart';

import '../../devices/application/remote_devices.dart';
import '../../settings/application/settings_controller.dart';
import '../../terminal/application/terminal_theme_controller.dart';
import '../../terminal/presentation/terminal_text_style.dart';
import '../../terminal/presentation/terminal_theme_colors.dart';
import '../application/remote_runs.dart';

/// The output of a `flutter run` on another machine (remote devices P3),
/// read-only: the terminal is the other machine's, so nothing typed here
/// could reach it. Its recent output first, then live, until the run stops
/// or the machine goes away — then why, above the last of it.
class RemoteRunOutputView extends ConsumerStatefulWidget {
  const RemoteRunOutputView({required this.paneId, super.key});

  /// The run's pane on the other machine, `<peerId>/<paneId>`.
  final String paneId;

  @override
  ConsumerState<RemoteRunOutputView> createState() =>
      _RemoteRunOutputViewState();
}

class _RemoteRunOutputViewState extends ConsumerState<RemoteRunOutputView> {
  /// Enough scrollback for a build's log; the server keeps the rest.
  final _terminal = Terminal(maxLines: 5000);
  StreamSubscription<RunOutputEvent>? _output;
  String? _ended;

  @override
  void initState() {
    super.initState();
    _output = ref
        .read(remoteRunOutputProvider)
        .follow(widget.paneId)
        .listen(_onEvent);
  }

  void _onEvent(RunOutputEvent event) {
    switch (event) {
      case RunOutputText(:final text):
        _terminal.write(text);
      case RunOutputEnded(:final words):
        if (mounted) setState(() => _ended = words);
    }
  }

  @override
  void dispose() {
    unawaited(_output?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final peerId = splitRemoteDeviceId(widget.paneId)?.peerId ?? widget.paneId;
    final host = remoteHostName(
      peerId,
      ref.watch(remoteDeviceListingProvider).value,
    );
    final fontSize = ref.watch(
      settingsControllerProvider.select((s) => s.terminalFontSize),
    );
    return WorkbenchTabScaffold(
      icon: AppIcons.terminal,
      title: 'Run output · via $host',
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_ended case final words?)
            PaneNoticeBar(
              key: const Key('remote-run-ended'),
              icon: AppIcons.stopCircle,
              tone: NoticeTone.attention,
              message: 'Stopped: $words',
            ),
          Expanded(
            child: TerminalView(
              _terminal,
              readOnly: true,
              theme: terminalThemeFor(
                theme,
                ref.watch(terminalPaletteProvider),
              ),
              textStyle: terminalTextStyle(fontSize),
              // The grid's size is its own setting, as in every terminal.
              textScaler: TextScaler.noScaling,
              padding: const EdgeInsets.all(Insets.sm),
              hardwareKeyboardOnly: true,
            ),
          ),
        ],
      ),
    );
  }
}
