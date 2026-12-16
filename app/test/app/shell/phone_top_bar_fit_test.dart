import 'dart:typed_data';

import 'package:agent_cli/usage.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/app/shell/phone_top_bar.dart';
import 'package:karmashala/src/core/server/machines.dart';
import 'package:karmashala/src/core/server/remote_server_access.dart';
import 'package:karmashala/src/features/agents/application/usage_accounts.dart';
import 'package:karmashala/src/features/explorer/application/agent_state_providers.dart';
import 'package:karmashala/src/features/remote/application/machines_providers.dart';
import 'package:karmashala/src/features/terminal/application/local_host_providers.dart';
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart'
    show AccountUsageState;
import 'package:karmashala_remote/client.dart';
import 'package:karmashala_remote/remote.dart' show CapabilitySet, DeviceId;
import 'package:karmashala_ui/icons.dart';

import '../../features/bot/bot_bars_test.dart' show pumpBar;
import '../../features/bot/bot_support.dart';

const _hostId = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
final _hosted = Uri.parse('wss://kmrelay.relay-host.example.test');
final _box = Uri.parse('ws://198.51.100.7:8787/k/secret-token');

final _machine = CompanionPairing(
  hostId: DeviceId.parse(_hostId),
  deviceId: DeviceId.parse('99999999999999999999999999999999'),
  deviceKey: Uint8List(32),
  capabilities: CapabilitySet.all,
  relay: _hosted,
  candidates: [
    RelayCandidate(url: _hosted),
    RelayCandidate(url: _box),
  ],
  generation: 1,
  hostName: 'Studio PC',
);

UsageAccount _account() {
  final state = AccountUsageState(
    accountKey: 'claudeCode@windows',
    agentId: 'claudeCode',
    environmentId: 'windows',
    usage: AgentUsage(
      windows: const [
        UsageWindow(label: '5-hour', percent: 100),
        UsageWindow(label: 'Weekly', percent: 64),
      ],
      fetchedAt: DateTime.utc(2026, 12, 16),
      email: 'me@example.com',
    ),
  );
  return UsageAccount(
    agentId: 'claudeCode',
    email: 'me@example.com',
    latest: state,
    states: [state],
  );
}

UsageAccount _second() {
  final state = AccountUsageState(
    accountKey: 'codex@windows',
    agentId: 'codex',
    environmentId: 'windows',
    usage: AgentUsage(
      windows: const [UsageWindow(label: '5-hour', percent: 12)],
      fetchedAt: DateTime.utc(2026, 12, 16),
      email: 'me@example.com',
    ),
  );
  return UsageAccount(
    agentId: 'codex',
    email: 'me@example.com',
    latest: state,
    states: [state],
  );
}

/// The phone's top bar, over the hosted relay, with a usage account and a
/// session that needs you: everything it can draw at once. The machine's name
/// must still be readable — it is the one way to switch machines from here.
void main() {
  late BotRig rig;

  setUp(() => rig = BotRig());

  for (final scale in const [1.0, 1.6]) {
    testWidgets('the machine name keeps its room at 360 and $scale', (
      tester,
    ) async {
      sizeWindow(tester, const Size(360, 740));
      final store = InMemoryCompanionStore();
      final access = RemoteServerAccess(
        hostId: _hostId,
        hostName: 'Studio PC',
        store: store,
        dialer: DesktopServerDialer(store: store),
      );
      addTearDown(access.close);
      access.debugSetRoute(LiveLinkRoute(_hosted));
      final container = await rig.container(
        overrides: [
          machinesProvider.overrideWithValue(Machines(store)),
          activeMachineProvider.overrideWithValue(_machine),
          serverAccessProvider.overrideWithValue(access),
          usageAccountsProvider.overrideWithValue([_account(), _second()]),
          needsYouCountProvider.overrideWithValue(2),
        ],
      );
      await pumpBar(tester, container, const PhoneTopBar(), scale);
      expect(tester.takeException(), isNull);

      // Every control is still drawn…
      for (final key in const [
        'phone-top-usage',
        'bot-button',
        'phone-top-search',
      ]) {
        expect(find.byKey(ValueKey(key)), findsOneWidget, reason: key);
      }
      // …the route is the switcher's icon…
      expect(
        find.descendant(
          of: find.byType(PhoneHostSwitcher),
          matching: find.byIcon(AppIcons.globe),
        ),
        findsOneWidget,
      );
      // …and the switcher has room for a name, not just its icon.
      final name = find.descendant(
        of: find.byType(PhoneHostSwitcher),
        matching: find.text('Studio PC'),
      );
      expect(name, findsOneWidget);
      expect(
        tester.getSize(name).width,
        greaterThanOrEqualTo(64),
        reason: 'the name is squeezed out by the actions',
      );
    });
  }
}
