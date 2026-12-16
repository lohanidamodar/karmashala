import 'package:agent_cli/stream.dart' show McpAppRef;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:karmashala_ui/icons.dart';
import 'package:karmashala_ui/tokens.dart';

import '../application/mcp_app_opener.dart';

/// Under a tool call whose MCP server offers an app with its result: whose
/// app it is, and the button that opens it in the browser. Nothing where this
/// client can open none.
class McpAppCard extends ConsumerStatefulWidget {
  const McpAppCard({required this.sessionId, required this.app, super.key});

  final String sessionId;
  final McpAppRef app;

  @override
  ConsumerState<McpAppCard> createState() => _McpAppCardState();
}

class _McpAppCardState extends ConsumerState<McpAppCard> {
  var _opening = false;
  String? _problem;

  Future<void> _open(McpAppOpener open) async {
    setState(() {
      _opening = true;
      _problem = null;
    });
    String? problem;
    try {
      problem = await open(widget.sessionId, widget.app);
    } on Object {
      problem = 'The app could not be opened.';
    }
    if (!mounted) return;
    setState(() {
      _opening = false;
      _problem = problem;
    });
  }

  @override
  Widget build(BuildContext context) {
    final open = ref.watch(mcpAppOpenerProvider);
    if (open == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final problem = _problem;
    return Container(
      key: ValueKey('mcp-app-card-${widget.app.callId}'),
      margin: const EdgeInsets.only(top: Insets.sm),
      padding: const EdgeInsets.symmetric(
        horizontal: Insets.md,
        vertical: Insets.sm,
      ),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(Radii.md),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                AppIcons.arrowSquareOut,
                size: Touch.icon,
                color: scheme.primary,
              ),
              const SizedBox(width: Insets.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'App from ${widget.app.server}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall,
                    ),
                    Text(
                      'Opens in your browser',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: Insets.sm),
              FilledButton.tonal(
                key: ValueKey('mcp-app-open-${widget.app.callId}'),
                onPressed: _opening ? null : () => _open(open),
                child: Text(_opening ? 'Opening…' : 'Open app'),
              ),
            ],
          ),
          if (problem != null)
            Padding(
              padding: const EdgeInsets.only(top: Insets.xs),
              child: Text(
                problem,
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
              ),
            ),
        ],
      ),
    );
  }
}
