import 'package:flutter_test/flutter_test.dart';
import 'package:karmashala/src/features/sessions/domain/message_reply.dart';

/// A reply's quote: what is taken of the message, how it goes to the agent as
/// Markdown, and how it is read back off the message that was sent.
void main() {
  group('the excerpt', () {
    test('is the message on one line, its Markdown marks gone', () {
      expect(
        replyExcerptOf('## Plan\n\n- **First** do `this`\n- then that'),
        'Plan First do this then that',
      );
      expect(replyExcerptOf('```dart\nfinal a = 1;\n```'), 'final a = 1;');
      expect(replyExcerptOf('  \n\n '), isEmpty);
    });

    test('is cut at a word, and says so', () {
      final excerpt = replyExcerptOf('word ' * 100);
      expect(excerpt.length, lessThanOrEqualTo(kReplyExcerptChars + 1));
      expect(excerpt, endsWith('word…'));
    });
  });

  group('the message sent', () {
    const agent = MessageReply(author: ReplyAuthor.agent, excerpt: 'Done.');

    test('opens on a quote of it, and is read back whole', () {
      final sent = agent.render('Why?\n\nReally?');
      expect(sent, '> Replying to your message:\n> Done.\n\nWhy?\n\nReally?');
      final split = splitReply(sent);
      expect(split.reply, agent);
      expect(split.rest, 'Why?\n\nReally?');
    });

    test('a reply to one\'s own message reads as theirs', () {
      const own = MessageReply(author: ReplyAuthor.person, excerpt: 'Do it');
      expect(own.render('Now'), startsWith('> Replying to my message:\n'));
      expect(splitReply(own.render('Now')).reply, own);
    });

    test('a terminal\'s line ends and lost blank line still read back', () {
      final split = splitReply(
        '> Replying to your message:\r\n> Done.\r\nWhy?',
      );
      expect(split.reply, agent);
      expect(split.rest, 'Why?');
    });

    test('a quote the person typed is left as theirs', () {
      for (final text in ['> Done.\n\nWhy?', 'Why?', '']) {
        final split = splitReply(text);
        expect(split.reply, isNull);
        expect(split.rest, text);
      }
    });
  });
}
