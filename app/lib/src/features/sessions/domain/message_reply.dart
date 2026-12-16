import 'package:flutter/foundation.dart';

/// Who wrote the message a reply quotes.
enum ReplyAuthor { agent, person }

/// The most of a message a reply quotes.
const int kReplyExcerptChars = 160;

/// A reply to one message: whose it was, and its first words.
@immutable
class MessageReply {
  const MessageReply({required this.author, required this.excerpt});

  final ReplyAuthor author;
  final String excerpt;

  /// [message] under a Markdown quote of what it answers: an agent is sent
  /// plain text, so the quote is how it learns which message is meant.
  String render(String message) =>
      '> Replying to ${author._whose} message:\n> $excerpt\n\n$message';

  @override
  bool operator ==(Object other) =>
      other is MessageReply &&
      other.author == author &&
      other.excerpt == excerpt;

  @override
  int get hashCode => Object.hash(author, excerpt);
}

extension on ReplyAuthor {
  /// As the agent reads it: "your" message is the agent's own.
  String get _whose => switch (this) {
    ReplyAuthor.agent => 'your',
    ReplyAuthor.person => 'my',
  };
}

/// Line ends are loose: a terminal agent records what was typed into it.
final _reply = RegExp(
  r'^> Replying to (your|my) message:[ \t]*\r?\n> ([^\r\n]*)(?:\r?\n)*',
);

/// [text] as the reply it opens on and the person's own words; a message
/// that is no reply, or only quotes something, comes back whole.
({MessageReply? reply, String rest}) splitReply(String text) {
  final match = _reply.firstMatch(text);
  if (match == null) return (reply: null, rest: text);
  return (
    reply: MessageReply(
      author: match[1] == 'your' ? ReplyAuthor.agent : ReplyAuthor.person,
      excerpt: match[2]!.trim(),
    ),
    rest: text.substring(match.end),
  );
}

final _fence = RegExp(r'^\s*(?:```|~~~).*$', multiLine: true);
final _lineMark = RegExp(r'^\s*(?:#{1,6}\s+|[-*+]\s+|>\s?)', multiLine: true);
final _link = RegExp(r'!?\[([^\]]*)\]\([^)]*\)');

/// The first words of a message, on one line and without its Markdown marks;
/// empty when it has none to quote.
String replyExcerptOf(String text) {
  final plain = text
      .replaceAll(_fence, '')
      .replaceAll(_lineMark, '')
      .replaceAllMapped(_link, (link) => link[1]!)
      .replaceAll(RegExp('\\*\\*|__|`'), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (plain.length <= kReplyExcerptChars) return plain;
  final cut = plain.lastIndexOf(' ', kReplyExcerptChars);
  return '${plain.substring(0, cut > 0 ? cut : kReplyExcerptChars)}…';
}
