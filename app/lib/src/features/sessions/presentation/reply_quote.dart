import 'package:flutter/material.dart';
import 'package:karmashala_ui/icons.dart';
import 'package:karmashala_ui/tokens.dart';

import '../domain/message_reply.dart';

/// The message a reply answers, as a chip: whose it was and its first words
/// off an accent rule. Over the composer's text it has a way to drop it; on
/// a sent message a tap goes to the original.
class ReplyQuote extends StatelessWidget {
  const ReplyQuote({
    required this.reply,
    this.onTap,
    this.onDismiss,
    super.key,
  });

  final MessageReply reply;
  final VoidCallback? onTap;
  final VoidCallback? onDismiss;

  /// The dismissable chip's height, which the composer's sizing counts.
  static double heightFor({required bool touch}) =>
      touch ? Touch.target : Chrome.control;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final density = UiDensity.of(context);
    final dismiss = onDismiss;
    final whose = switch (reply.author) {
      ReplyAuthor.agent => 'Agent',
      ReplyAuthor.person => 'You',
    };
    final words = Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: '$whose  ',
            style: theme.textTheme.labelSmall?.copyWith(color: scheme.primary),
          ),
          TextSpan(text: reply.excerpt),
        ],
      ),
      maxLines: dismiss == null ? 2 : 1,
      overflow: TextOverflow.ellipsis,
      style: theme.textTheme.bodySmall?.copyWith(
        color: scheme.onSurfaceVariant,
      ),
    );
    final chip = DecoratedBox(
      decoration: BoxDecoration(
        border: BorderDirectional(
          start: BorderSide(color: scheme.primary, width: Chrome.answerRule),
        ),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.only(start: Insets.sm),
        child: Row(
          mainAxisSize: dismiss == null ? MainAxisSize.min : MainAxisSize.max,
          children: [
            Icon(
              AppIcons.arrowBendUpLeft,
              size: density.iconSize(Chrome.iconSmall),
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(width: Insets.xs),
            Flexible(
              fit: dismiss == null ? FlexFit.loose : FlexFit.tight,
              child: words,
            ),
            if (dismiss != null)
              IconButton(
                tooltip: 'Cancel the reply',
                visualDensity: density.controlDensity,
                constraints: density.iconConstraints(Chrome.control),
                padding: EdgeInsets.zero,
                iconSize: density.iconSize(Chrome.iconSmall),
                color: scheme.onSurfaceVariant,
                icon: const Icon(AppIcons.x),
                onPressed: dismiss,
              ),
          ],
        ),
      ),
    );
    if (dismiss != null) {
      return SizedBox(
        height: heightFor(touch: density.isTouch),
        child: chip,
      );
    }
    return Semantics(
      button: onTap != null,
      label: 'In reply to: $whose, ${reply.excerpt}',
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        child: onTap == null ? chip : TouchTarget(child: chip),
      ),
    );
  }
}
