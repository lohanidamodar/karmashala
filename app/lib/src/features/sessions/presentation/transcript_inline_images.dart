import 'dart:async';

import 'package:agent_cli/stream.dart'
    show isCachedToolImage, kPreviewableImageExtensions, pathFromFileUri;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:karmashala_session/transcript.dart';
import 'package:karmashala_ui/tokens.dart';
import 'package:karmashala_ui/transcript.dart';

import '../../environments/application/environment_values.dart'
    show EnvironmentPath, localHostEnvironmentId;
import '../application/file_preview_loader.dart';
import '../application/named_picture_places.dart';
import '../application/transcript_image_reads.dart';
import 'transcript_image_card.dart';
import 'transcript_image_preview.dart'
    show TranscriptImageFetch, TranscriptImageSource, kMaxImagePreviewBytes;
import 'transcript_image_viewer.dart';

/// The most pictures one row draws; the rest are counted, not fetched.
const int kInlineImageStripMax = 24;

/// Places a path the conversation wrote in the session's environment, or null
/// when there is no record of where the session runs.
typedef InlineImagePlace = EnvironmentPath? Function(String path);

/// Where the conversation says a picture that is not in the session's folder
/// may be, as the row at [ordinal] sees it — see [namedPicturePlaces].
typedef NamedPlacesOf = List<NamedPlace> Function(String path, int ordinal);

/// Tells the pictures below which row of the conversation they are in, so a
/// file named without its folder is looked for where the texts up to that
/// row say it is.
class TranscriptPictureRow extends InheritedWidget {
  const TranscriptPictureRow({
    required this.ordinal,
    required this.places,
    required super.child,
    super.key,
  });

  /// The row's place in the whole conversation.
  final int ordinal;
  final NamedPlacesOf places;

  @override
  bool updateShouldNotify(TranscriptPictureRow old) => ordinal != old.ordinal;
}

/// What the pictures of one conversation came to, kept past their rows.
class _Pictures extends ChangeNotifier {
  /// Each picture's last read, without its bytes. A lazy list lets go of a
  /// row scrolled away, and one built again as a tall "reading" frame changed
  /// height under the reader every time.
  final reads = <String, TranscriptImageRead>{};

  /// Where one was found, when not where its name says.
  final found = <String, EnvironmentPath>{};

  /// Where one not in the session's folder was looked for.
  final places = <String, List<NamedPlace>>{};

  /// The pictures a tool call names that are nowhere: file names in a
  /// listing, a scratch file since deleted. The call draws none of them, so
  /// the agent's words in the same turn do not leave theirs out.
  final absent = <String>{};

  /// The conversation has closed: a read still out has nobody to tell.
  bool closed = false;

  @override
  void dispose() {
    closed = true;
    super.dispose();
  }

  void toolNamed(String key, {required bool isAbsent}) {
    if (isAbsent ? absent.add(key) : absent.remove(key)) notifyListeners();
  }
}

/// Lets the rows below draw the pictures their text names, and the ones their
/// tools returned, read through the server wherever the session runs. With
/// none above, rows draw no named pictures.
class TranscriptInlineImages extends StatefulWidget {
  const TranscriptInlineImages({
    required this.place,
    required this.child,
    this.placeNamed,
    this.onOpen,
    this.onOpenPlaced,
    super.key,
  });

  final InlineImagePlace place;

  /// Places what a row's texts say of a picture [place] did not find: in the
  /// session that said it. Null looks nowhere else.
  final EnvironmentPath? Function(NamedPlace named)? placeNamed;

  /// Reveals a path as a click on it does; null hides Open.
  final ValueChanged<String>? onOpen;

  /// [onOpen] for a picture found through [placeNamed].
  final ValueChanged<EnvironmentPath>? onOpenPlaced;
  final Widget child;

  @override
  State<TranscriptInlineImages> createState() => _TranscriptInlineImagesState();
}

class _TranscriptInlineImagesState extends State<TranscriptInlineImages> {
  final _pictures = _Pictures();

  @override
  void dispose() {
    _pictures.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _InlineImageScope(
    place: widget.place,
    placeNamed: widget.placeNamed,
    onOpen: widget.onOpen,
    onOpenPlaced: widget.onOpenPlaced,
    pictures: _pictures,
    child: MarkdownImageScope(builder: _markdownImage, child: widget.child),
  );
}

Widget _markdownImage(BuildContext context, String path, String? alt) =>
    TranscriptImageStrip(paths: [path]);

class _InlineImageScope extends InheritedWidget {
  const _InlineImageScope({
    required this.place,
    required this.placeNamed,
    required this.onOpen,
    required this.onOpenPlaced,
    required this.pictures,
    required super.child,
  });

  final InlineImagePlace place;
  final ValueChanged<String>? onOpen;
  final EnvironmentPath? Function(NamedPlace named)? placeNamed;
  final ValueChanged<EnvironmentPath>? onOpenPlaced;
  final _Pictures pictures;

  static _InlineImageScope? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_InlineImageScope>();

  @override
  bool updateShouldNotify(_InlineImageScope old) =>
      place != old.place || onOpen != old.onOpen;
}

/// Whether [path] names a picture drawn inline.
bool isInlineImagePath(String path) => isTranscriptPicture(path);

final _markdownImageSyntax = RegExp(r'!\[[^\]\n]*\]\([^)\n]*\)');

/// A dot and a picture's extension, anywhere — what [isInlineImagePath]
/// needs a path to end in, so text without one names no picture.
final _pictureExtension = RegExp(
  '\\.(?:${{...kPreviewableImageExtensions, 'svg'}.join('|')})',
  caseSensitive: false,
);

/// A picture named with no folder, `shot.png`, which the path links leave
/// alone; never the tail of a longer path or address.
final _bareImageName = RegExp(
  r'(?<![\w.+%@:~/\\-])[\w+%@-]+(?:\.[\w+%@-]+)*\.(?:png|jpe?g|gif|webp|svg|bmp)(?![\w+%@/\\-])',
  caseSensitive: false,
);

/// The picture paths [text] names, in order and once each. Those it embeds
/// as `![alt](path)` are left out: the markdown draws them where they stand.
List<String> inlineImagePaths(String? text) {
  if (text == null || text.isEmpty) return const [];
  // Every picture's name ends in a picture's extension; text naming none is
  // done with in one scan. The chat asks this of every tool call's command
  // and output on each streamed chunk: 80–117 ms of a 152 ms tick at 2,000
  // turns went to the path patterns below (2026-12-10).
  if (!_pictureExtension.hasMatch(text)) return const [];
  final plain = text.replaceAll(_markdownImageSyntax, ' ');
  final found = <(int, String)>[
    for (final match in kTranscriptPathPattern.allMatches(plain))
      if (tokenForMatch(match[0]!).path case final path
          when isInlineImagePath(path))
        (match.start, path),
    for (final match in _bareImageName.allMatches(plain))
      (match.start, match[0]!),
  ]..sort((a, b) => a.$1.compareTo(b.$1));
  return {for (final (_, path) in found) path}.toList();
}

/// The pictures one row shows: those its text [paths] names and those its
/// tool [returned], each drawn once however it was spelled — one card, or
/// several as a strip of thumbnails built, and so read, only as they scroll
/// into view. A tap opens the viewer on all of them.
///
/// Every picture is read one way: placed in the session's environment and
/// read through the server, as the chat's paths are. Only a [returned] one
/// with no [TranscriptInlineImages] above — the queue, the media list — falls
/// back to [fetch], the nearest [TranscriptImageSource], or this disk.
class TranscriptImageStrip extends ConsumerStatefulWidget {
  const TranscriptImageStrip({
    required this.paths,
    this.returned = const [],
    this.resolveHostPath,
    this.fetch,
    this.maxBytes = kMaxImagePreviewBytes,
    this.details = true,
    this.drawnElsewhere = const [],
    this.namedByTool = false,
    this.toolSaid,
    super.key,
  });

  final List<String> paths;
  final List<String> returned;

  /// Pictures another row already draws — the tool calls of this turn,
  /// beside the act that made them — so this row leaves them out, however
  /// they are spelled.
  final List<String> drawnElsewhere;

  /// Whether [paths] are only named by a tool call. One that is nowhere is
  /// then left out rather than drawn as missing: nobody said it was there.
  final bool namedByTool;

  /// What the call answered so far. A call that makes a picture names it
  /// before it exists, so a new answer has the missing ones read again.
  final Object? toolSaid;

  /// Translates a returned path for this disk, when it is read here.
  final String? Function(String path)? resolveHostPath;

  /// Brings a returned path from the server instead of any other way.
  final TranscriptImageFetch? fetch;

  final int maxBytes;

  /// False draws a single picture's frame without the strip under it.
  final bool details;

  @override
  ConsumerState<TranscriptImageStrip> createState() =>
      _TranscriptImageStripState();
}

class _TranscriptImageStripState extends ConsumerState<TranscriptImageStrip> {
  /// One read per picture, kept across rebuilds.
  final _reads = <String, Future<TranscriptImageRead>>{};
  Object? _source;
  ValueChanged<String>? _onOpen;
  List<TranscriptImageView>? _images;
  _Pictures? _pictures;
  TranscriptPictureRow? _row;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final row = context
        .dependOnInheritedWidgetOfExactType<TranscriptPictureRow>();
    if (row?.ordinal != _row?.ordinal) {
      _reads.clear();
      _images = null;
    }
    _row = row;
    final pictures = _InlineImageScope.of(context)?.pictures;
    if (!identical(pictures, _pictures)) {
      _pictures?.removeListener(_picturesMoved);
      _pictures = pictures?..addListener(_picturesMoved);
    }
    _sourceChanged();
  }

  @override
  void dispose() {
    _pictures?.removeListener(_picturesMoved);
    super.dispose();
  }

  void _picturesMoved() {
    if (!mounted) return;
    if (widget.namedByTool || widget.drawnElsewhere.isNotEmpty) {
      setState(() => _images = null);
    }
  }

  @override
  void didUpdateWidget(TranscriptImageStrip old) {
    super.didUpdateWidget(old);
    if (old.toolSaid != widget.toolSaid) {
      _reads.removeWhere((memo, _) {
        final gone = _pictures?.reads[memo]?.gone ?? false;
        if (gone) _pictures?.places.remove(memo);
        return gone;
      });
      _images = null;
    }
    if (!listEquals(old.paths, widget.paths) ||
        !listEquals(old.returned, widget.returned) ||
        !listEquals(old.drawnElsewhere, widget.drawnElsewhere) ||
        old.maxBytes != widget.maxBytes) {
      _images = null;
    }
    _sourceChanged();
  }

  /// A new way to read drops what the old one read; a fetch rebuilt for the
  /// same server is the same way.
  void _sourceChanged() {
    final scope = _InlineImageScope.of(context);
    // A new Open is a new action on the same pictures, not a new read.
    if (scope?.onOpen != _onOpen) {
      _onOpen = scope?.onOpen;
      _images = null;
    }
    final source = (
      scope?.place,
      widget.fetch == null,
      TranscriptImageSource.of(context) == null,
    );
    if (source == _source) return;
    _source = source;
    _reads.clear();
    _images = null;
  }

  List<TranscriptImageView> _resolve() {
    final scope = _InlineImageScope.of(context);
    final elsewhere = {
      for (final written in widget.drawnElsewhere)
        if (_imageFor(pathFromFileUri(written), scope: scope, returned: true)
            case (final key, _)
            when !(scope?.pictures.absent.contains(key) ?? false))
          key,
    };
    final byKey = <String, TranscriptImageView>{};
    void add(String written, {required bool returned}) {
      final path = pathFromFileUri(written);
      final image = _imageFor(path, scope: scope, returned: returned);
      if (image == null || elsewhere.contains(image.$1)) return;
      if (!returned &&
          widget.namedByTool &&
          (image.$2.known?.call()?.gone ?? false)) {
        // Known to be nowhere: looked for once more, unseen, as the row is
        // built again. It is drawn if it has come since.
        unawaited(image.$2.read());
        return;
      }
      byKey.putIfAbsent(image.$1, () => image.$2);
    }

    for (final path in widget.returned) {
      add(path, returned: true);
    }
    if (scope != null) {
      for (final path in widget.paths) {
        add(path, returned: false);
      }
    }
    return byKey.values.toList();
  }

  /// The picture at [path] and the key it is drawn once under, or null for a
  /// named one with nowhere to read it.
  (String, TranscriptImageView)? _imageFor(
    String path, {
    required _InlineImageScope? scope,
    required bool returned,
  }) {
    final explicit = widget.fetch;
    if (explicit != null) {
      return _view('fetch', path, path, null, (_) {
        return readFetchedImage(explicit, path, maxBytes: widget.maxBytes);
      });
    }
    if (scope != null) {
      // A tool image the server cached is spelled on the server's machine.
      final placed = isCachedToolImage(path)
          ? EnvironmentPath(environmentId: localHostEnvironmentId, path: path)
          : scope.place(path);
      final open = scope.onOpen;
      if (placed == null) {
        return _view(
          'unplaced',
          path,
          path,
          null,
          (_) => Future.value(
            const TranscriptImageRead.failed(kUnplacedImageNote),
          ),
          onOpen: open == null ? null : () => open(path),
        );
      }
      final loader = ref.read(filePreviewLoaderProvider);
      return _view(
        placed.environmentId,
        path,
        placed.path,
        placed.environmentId,
        (memo) => returned
            ? readImageThroughServer(loader, placed)
            : _readNamed(loader, placed, path, memo, scope),
        namedByTool: widget.namedByTool && !returned,
        onOpen: open == null ? null : () => open(path),
        onOpenPlaced: scope.onOpenPlaced,
      );
    }
    if (!returned) return null;
    if (TranscriptImageSource.of(context) case final fetch?) {
      return _view('source', path, path, null, (_) {
        return readFetchedImage(fetch, path, maxBytes: widget.maxBytes);
      });
    }
    final resolve = widget.resolveHostPath;
    return _view('disk', path, path, null, (_) {
      return readImageFromDisk(
        path,
        resolveHostPath: resolve,
        maxBytes: widget.maxBytes,
      );
    });
  }

  (String, TranscriptImageView) _view(
    String where,
    String path,
    String copyPath,
    String? environmentId,
    Future<TranscriptImageRead> Function(String memo) start, {
    VoidCallback? onOpen,
    ValueChanged<EnvironmentPath>? onOpenPlaced,
    bool namedByTool = false,
  }) {
    final key = '$where|${_sameFile(copyPath)}';
    final pictures = _InlineImageScope.of(context)?.pictures;
    // Two rows may mean two files by one name.
    final memo = '$key#${_row?.ordinal}';
    EnvironmentPath? foundAt() => pictures?.found[memo];
    return (
      key,
      TranscriptImageView(
        path: path,
        copyPath: copyPath,
        environmentId: environmentId,
        read: () => _reads.putIfAbsent(memo, () async {
          final read = await start(memo);
          if (pictures == null || pictures.closed) return read;
          pictures.reads[memo] = read.shape;
          if (namedByTool) {
            pictures.toolNamed(key, isAbsent: read.gone);
            if (read.gone) _picturesMoved();
          }
          return read;
        }),
        known: pictures == null ? null : () => pictures.reads[memo],
        foundAt: foundAt,
        onOpen: onOpen == null
            ? null
            : () => switch ((foundAt(), onOpenPlaced)) {
                (final at?, final openPlaced?) => openPlaced(at),
                _ => onOpen(),
              },
      ),
    );
  }

  /// Reads a picture the text names where its name says, else where the
  /// conversation says it is.
  Future<TranscriptImageRead> _readNamed(
    FilePreviewLoader loader,
    EnvironmentPath placed,
    String path,
    String memo,
    _InlineImageScope scope,
  ) async {
    final row = _row;
    final pictures = scope.pictures;
    final read = await readImageThroughServer(loader, placed);
    if (!read.gone || pictures.closed) {
      pictures.found.remove(memo);
      return read;
    }
    final places = pictures.places[memo] ??=
        row?.places(path, row.ordinal) ?? const [];
    for (final named in places) {
      if (pictures.closed) return read;
      final at = scope.placeNamed?.call(named);
      if (at == null || at == placed) continue;
      final there = await readImageThroughServer(loader, at);
      if (there.bytes == null) continue;
      pictures.found[memo] = at;
      return there;
    }
    pictures.found.remove(memo);
    return read;
  }

  /// One spelling per file: `C:/tmp/a.png` and `c:\tmp\a.png` are one.
  static String _sameFile(String path) {
    final slashed = path.replaceAll(r'\', '/');
    return RegExp(r'^([A-Za-z]:|//)').hasMatch(slashed)
        ? slashed.toLowerCase()
        : slashed;
  }

  void _openViewer(List<TranscriptImageView> images, int index) => unawaited(
    showTranscriptImageViewer(context, images: images, initial: index),
  );

  @override
  Widget build(BuildContext context) {
    final images = _images ??= _resolve();
    if (images.isEmpty) return const SizedBox.shrink();
    final shown = images.length > kInlineImageStripMax
        ? images.sublist(0, kInlineImageStripMax)
        : images;
    final hidden = images.length - shown.length;
    final Widget body;
    if (shown.length == 1) {
      body = TranscriptImageCard(
        image: shown.single,
        details: widget.details,
        onView: () => _openViewer(shown, 0),
      );
      // The bare frame fills a caller's box, so it is handed that box whole.
      if (!widget.details) return SelectionContainer.disabled(child: body);
    } else {
      body = SizedBox(
        key: const ValueKey('inline-image-strip'),
        height: Chrome.imageThumb,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: shown.length,
          separatorBuilder: (_, _) => const SizedBox(width: Insets.xs),
          itemBuilder: (context, i) => TranscriptImageThumb(
            image: shown[i],
            onView: () => _openViewer(shown, i),
          ),
        ),
      );
    }
    final theme = Theme.of(context);
    return SelectionContainer.disabled(
      child: Padding(
        padding: const EdgeInsets.only(top: Insets.xs),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            body,
            if (hidden > 0)
              Padding(
                padding: const EdgeInsets.only(top: Insets.xs),
                child: Text(
                  'and $hidden more',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
