import 'package:agent_cli/stream.dart' show McpAppRef;
import 'package:karmashala_data_protocol/karmashala_data_protocol.dart';
import 'package:riverpod/riverpod.dart';

import '../../../core/capabilities/capabilities.dart';
import '../../../core/data/data_providers.dart';
import '../../git/application/remote_links.dart';

/// Opens the app a finished call of [sessionId] offers in the person's
/// browser. Answers null once it has, else why not, in words.
typedef McpAppOpener =
    Future<String?> Function(String sessionId, McpAppRef app);

/// Null where this client opens none — a phone, a server elsewhere or one too
/// old — and the call's plain result is then all there is.
final mcpAppOpenerProvider = Provider<McpAppOpener?>((ref) {
  if (!ref.watch(capabilitiesProvider.select((c) => c.opensMcpApps))) {
    return null;
  }
  return (sessionId, app) async {
    try {
      final page = await ref
          .read(dataClientProvider)
          .send(McpAppOpen(sessionId: sessionId, callId: app.callId));
      final opened = await ref.read(openExternalUrlProvider)('${page.value}');
      return opened ? null : 'No browser could be opened on this computer.';
    } on DataRefused catch (refusal) {
      return refusal.message;
    }
  };
});
