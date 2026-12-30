import 'dart:math' as math;

import 'package:karmashala_session/transcript.dart';

/// One place a conversation says a picture may be: [path], absolute or
/// relative to a session's folder. [sessionId] is the sub-session whose
/// report said so, null for the conversation's own session.
typedef NamedPlace = ({String path, String? sessionId});

/// The most places one name is looked for: each is a question to the server.
const int kNamedPlacesMax = 8;

/// How far back the conversation is searched, and how much of one long text
/// around the name.
const int _rowsBack = 300;
const int _textAround = 4000;

final _absolute = RegExp(r'^(?:[A-Za-z]:[\\/]|\\\\|/)');

/// `/c/Users/me`, as a Unix shell on Windows spells `C:\Users\me`.
final _shellDrive = RegExp(r'^/([A-Za-z])/');

final _sessionId = RegExp(
  r'\bsession ([0-9a-f]{8}-[0-9a-f-]{27})\b',
  caseSensitive: false,
);

/// [path] with a Unix shell's drive spelled as Windows spells it.
String windowsDrivePath(String path) => path.replaceFirstMapped(
  _shellDrive,
  (match) => '${match[1]!.toUpperCase()}:/',
);

/// **Where the conversation says the picture [name] is**, for a [name] that
/// is not in the session's own folder; likeliest first.
///
/// A sub-session's report names its files with no folder — "himalaya.jpg" —
/// beside the folder they are in, and the answer that passes them on names
/// them alone. So the texts that name the picture are read from row [at]
/// back: a full path ending in [name] is it, any other path is a folder it
/// may be in, and a report's own session has a folder too.
/// [textsAt] is what row `i` says.
List<NamedPlace> namedPicturePlaces(
  String name, {
  required int at,
  required Iterable<String> Function(int i) textsAt,
}) {
  if (_shellDrive.hasMatch(name)) return [(path: name, sessionId: null)];
  if (_absolute.hasMatch(name)) return const [];
  final wanted = _slashed(name).replaceFirst(RegExp(r'^(?:\./)+'), '');
  final whole = <NamedPlace>{};
  final folders = <NamedPlace>{};
  for (var i = at; i >= math.max(0, at - _rowsBack); i--) {
    final texts = textsAt(i).toList();
    if (!texts.any((text) => text.contains(name))) continue;
    for (final text in texts) {
      final (paths, reporters) = _pathsNear(text, name);
      for (final (path, sessionId) in paths) {
        final slashed = _slashed(path);
        if (slashed.toLowerCase().endsWith('/${wanted.toLowerCase()}')) {
          whole.add((path: path, sessionId: sessionId));
          continue;
        }
        // A file's neighbours; a folder's own files.
        final cut = slashed.lastIndexOf('/');
        final isFile = slashed.substring(cut + 1).contains('.');
        final folder = isFile
            ? slashed.substring(0, cut)
            : slashed.replaceFirst(RegExp(r'/+$'), '');
        folders.add((path: '$folder/$wanted', sessionId: sessionId));
      }
      for (final sessionId in reporters) {
        folders.add((path: wanted, sessionId: sessionId));
      }
    }
    if (whole.length + folders.length >= kNamedPlacesMax) break;
  }
  return [...whole, ...folders].take(kNamedPlacesMax).toList();
}

/// The absolute paths [text] names, nearest [name] first, each with the
/// session whose report it is in, and the sessions that report in it.
(List<(String, String?)>, List<String>) _pathsNear(String text, String name) {
  final named = math.max(0, text.indexOf(name));
  final from = math.max(0, named - _textAround);
  final near = text.substring(
    from,
    math.min(text.length, named + name.length + _textAround),
  );
  final reports = text.startsWith('[Karmashala] ')
      ? [
          for (final match in _sessionId.allMatches(text))
            (match.start, match[1]!),
        ]
      : const <(int, String)>[];
  String? reporterAt(int offset) {
    String? found;
    for (final (start, id) in reports) {
      if (found == null || start <= offset) found = id;
    }
    return found;
  }

  final paths = <(int, String, String?)>[];
  for (final match in kTranscriptPathPattern.allMatches(near)) {
    final path = tokenForMatch(match[0]!).path;
    if (!_absolute.hasMatch(path)) continue;
    final offset = from + match.start;
    paths.add(((offset - named).abs(), path, reporterAt(offset)));
  }
  paths.sort((a, b) => a.$1.compareTo(b.$1));
  return (
    [for (final (_, path, sessionId) in paths) (path, sessionId)],
    [?reporterAt(named)],
  );
}

String _slashed(String path) => path.replaceAll(r'\', '/');
