/// A menu an agent draws only on its screen — folder trust, a permission
/// prompt, a startup offer — read off the grid so it can be answered by
/// option; Enter alone picks whatever is highlighted.
library;

/// One menu as the screen shows it.
class AgentScreenMenu {
  const AgentScreenMenu({
    required this.prompt,
    required this.options,
    required this.highlighted,
    this.checked = const [],
  });

  /// The rows above the options that say what is being asked, top first.
  final List<String> prompt;

  /// Each option's words, without the highlight marker, its number or its
  /// box.
  final List<String> options;

  /// Which option is highlighted — what Enter would choose now.
  final int highlighted;

  /// A checklist's ticks, one per option: true or false for a row with a box,
  /// null for the row that submits them. Empty for a single-choice menu.
  final List<bool?> checked;

  /// A checklist — Claude Code's "2 new MCP servers found in this project":
  /// Space ticks the highlighted box, Enter on the last row submits the ticks.
  bool get isChecklist => checked.isNotEmpty;

  /// The options with a box, in order — a checklist's choices.
  List<int> get boxes => [
    for (var i = 0; i < checked.length; i++)
      if (checked[i] != null) i,
  ];

  /// The checklist's row that submits it, or null.
  int? get submit {
    final at = checked.indexOf(null);
    return at < 0 ? null : at;
  }

  /// Names the prompt, not the highlight nor the ticks: two Bash approvals in
  /// a row offer the same options and differ only in the command above them.
  String get id => _fnv1a([...prompt, '', ...options].join('\n'));

  @override
  String toString() =>
      'AgentScreenMenu(${options.length} options, #$highlighted, $id)';
}

/// How one agent draws its menus, and the keys that move through them.
class AgentMenuSupport {
  const AgentMenuSupport({
    required this.markers,
    this.down = '\x1b[B',
    this.up = '\x1b[A',
    this.choose = '\r',
    this.toggle = ' ',
    this.cancel = '\x1b',
    this.affirmative = const [],
    this.negative = const [],
    this.cancelDeclines = const [],
    this.numbered = false,
    this.promptGap,
    this.promptHeadings = const [],
    this.ruledInputBox = false,
    this.inputBoxHints = const [],
  });

  /// **The agent draws its own input as a marker row between two rules**
  /// (Claude Code: `────` / `❯ draft` / `────`, the top rule sometimes
  /// titled). Everything down to the lowest such box is its transcript, and
  /// nothing there is a menu: a sent message is echoed `❯ …` with its wrapped
  /// rows under it, which reads exactly as a highlighted option and the ones
  /// after it (2026-11-18). A menu drawn under the box — a startup offer —
  /// is still read.
  final bool ruledInputBox;

  /// Idle hints too common to trust without the agent's input box.
  final List<String> inputBoxHints;

  String? inputBoxHint(List<String> rows) {
    if (!ruledInputBox || inputBoxHints.isEmpty) return null;
    final below = _belowInputBox(rows, markers);
    if (below == null) return null;
    for (final row in rows.skip(below).take(2)) {
      for (final hint in inputBoxHints) {
        if (row.contains(hint)) return hint;
      }
    }
    return null;
  }

  /// The rows that open a prompt, as regular expressions over a row's words
  /// (case-insensitive): read up to one, the prompt ends there — nothing
  /// above it is the menu's, however the screen around it was redrawn.
  final List<String> promptHeadings;

  /// Every option is drawn `1. …`, `2. …` in order, so only such a run is
  /// one menu: a footer row, a sent message's wrapped lines or a copy left
  /// by an earlier draw sits in the options' column too, unnumbered or
  /// numbered afresh, and is none of its options.
  final bool numbered;

  /// The blank rows that end a prompt above its options, or null when only
  /// the panel's edge does. Codex 0.166 draws a command approval with no edge
  /// above it, two blank rows under the transcript, which it redraws while
  /// the approval waits: read past them, the menu's id moved under a waiting
  /// answer.
  final int? promptGap;

  /// The glyph at the start of the highlighted row (`❯`, `›`), followed by one
  /// space before the option's text.
  final List<String> markers;

  final String down;
  final String up;

  /// Confirms the highlighted option.
  final String choose;

  /// Ticks or unticks a checklist's highlighted box.
  final String toggle;

  /// Leaves a checklist with nothing ticked — Claude Code's "Esc to reject
  /// all".
  final String cancel;

  /// **Which option "approve" means**, as regular expressions over an option's
  /// words (case-insensitive, marker and number already stripped), in order of
  /// preference. An approval that is a menu is answered by moving to the first
  /// option one of these matches — never by Enter on whatever is highlighted,
  /// which on Claude Code's folder trust is "No, exit". Empty: a menu from
  /// this agent cannot be approved from outside its terminal.
  final List<String> affirmative;

  /// Which option "deny" means, the same way.
  final List<String> negative;

  /// Prompt rows (case-insensitive substrings) on which the agent's own deny
  /// key — its cancel — declines **safely**, so deny presses that key rather
  /// than moving to a [negative] option. Only where it was measured: on a
  /// folder-trust menu the same cancel quits the agent.
  final List<String> cancelDeclines;

  /// The keys that move the highlight from [from] to [to].
  String move(int from, int to) =>
      to >= from ? down * (to - from) : up * (from - to);

  /// The option of [menu] that approves it, or null when none can be named.
  int? affirmativeIn(AgentScreenMenu menu) =>
      _optionIn(menu, affirmative, negative);

  /// The option of [menu] that declines it, or null when none can be named.
  int? negativeIn(AgentScreenMenu menu) =>
      _optionIn(menu, negative, affirmative);

  /// Whether [menu]'s prompt is one where this agent's cancel is a safe "no".
  bool cancelDeclinesIn(AgentScreenMenu menu) => menu.prompt.any(
    (row) => cancelDeclines.any(
      (words) => row.toLowerCase().contains(words.toLowerCase()),
    ),
  );

  /// The first option, by pattern preference, that [wanted] matches and
  /// [opposite] does not: an option both would claim is no answer to either.
  static int? _optionIn(
    AgentScreenMenu menu,
    List<String> wanted,
    List<String> opposite,
  ) {
    bool matches(String pattern, String option) =>
        RegExp(pattern, caseSensitive: false).hasMatch(option);
    for (final pattern in wanted) {
      for (var i = 0; i < menu.options.length; i++) {
        final option = menu.options[i];
        if (matches(pattern, option) &&
            !opposite.any((other) => matches(other, option))) {
          return i;
        }
      }
    }
    return null;
  }
}

/// The menu at the bottom of [rows], or null when the screen shows none this
/// can read whole. The lowest highlighted row wins: a menu is drawn at the
/// bottom, above only its own footer.
AgentScreenMenu? readScreenMenu(List<String> rows, AgentMenuSupport support) {
  if (support.ruledInputBox) {
    final below = _belowInputBox(rows, support.markers);
    if (below != null) rows = rows.sublist(below);
  }
  for (var i = rows.length - 1; i >= 0; i--) {
    final menu = _menuAt(rows, i, support);
    if (menu != null) return menu;
    if (support.numbered) {
      // Codex uses its highlight glyph for the composer too. An older
      // numbered list above the active marker belongs to the transcript.
      final row = rows[i].trim();
      if (support.markers.any((m) => row == m || row.startsWith('$m '))) {
        return null;
      }
    }
  }
  return null;
}

AgentScreenMenu? _menuAt(List<String> rows, int at, AgentMenuSupport support) {
  final row = rows[at];
  final indent = row.length - row.trimLeft().length;
  String? marker;
  for (final m in support.markers) {
    if (row.startsWith('$m ', indent)) marker = m;
  }
  if (marker == null) return null;
  // Every option's text starts in the column after the marker and its space.
  final textColumn = indent + marker.length + 1;
  final checklist = _checklistAt(rows, at, textColumn);
  if (checklist != null) return checklist;
  if (row.length <= textColumn || row[textColumn] == ' ') return null;
  int? numberOf(String r) => support.numbered
      ? int.tryParse(_number.matchAsPrefix(r, textColumn)?[1] ?? '')
      : null;
  if (support.numbered && numberOf(row) == null) return null;

  bool isOption(String r) =>
      r.length > textColumn &&
      r.substring(0, textColumn).trim().isEmpty &&
      r[textColumn] != ' ' &&
      (!support.numbered || numberOf(r) != null);
  // A long option wrapped by the agent itself continues further in.
  bool isContinuation(String r) =>
      r.trim().isNotEmpty &&
      r.length > textColumn &&
      r.substring(0, textColumn + 1).trim().isEmpty;

  var top = at;
  while (top > 0 &&
      (isOption(rows[top - 1]) || isContinuation(rows[top - 1]))) {
    top--;
  }
  // A continuation cannot open the block: it belongs to text above it.
  while (top < at && !isOption(rows[top])) {
    top++;
  }
  var bottom = at;
  while (bottom + 1 < rows.length &&
      (isOption(rows[bottom + 1]) || isContinuation(rows[bottom + 1]))) {
    bottom++;
  }
  if (support.numbered) {
    // Only the run counting up through the highlight: a number that does not
    // follow the one before starts another list.
    int numberAt(int i) => numberOf(i == at ? row : rows[i])!;
    bool optionAt(int i) => i == at || isOption(rows[i]);
    int? previousOption(int i) {
      for (var j = i - 1; j >= top; j--) {
        if (optionAt(j)) return j;
      }
      return null;
    }

    for (var i = at; i > top;) {
      final before = previousOption(i);
      if (before == null) break;
      if (numberAt(before) != numberAt(i) - 1) {
        top = i;
        break;
      }
      i = before;
    }
    var last = at;
    for (var i = at + 1; i <= bottom; i++) {
      if (!optionAt(i)) continue;
      if (numberAt(i) != numberAt(last) + 1) {
        bottom = i - 1;
        break;
      }
      last = i;
    }
  }

  final options = <String>[];
  var highlighted = -1;
  for (var i = top; i <= bottom; i++) {
    final text = rows[i].substring(textColumn).trim();
    if (i == at || isOption(rows[i])) {
      if (i == at) highlighted = options.length;
      options.add(text.replaceFirst(RegExp(r'^\d+\.\s+'), ''));
    } else {
      options[options.length - 1] = '${options.last} $text';
    }
  }
  if (options.length < 2 || highlighted < 0) return null;
  return AgentScreenMenu(
    prompt: _promptAbove(
      rows,
      top,
      gap: support.promptGap,
      headings: support.promptHeadings,
    ),
    options: options,
    highlighted: highlighted,
  );
}

/// The first row under the lowest input box in [rows] — a rule, then a row
/// opening with one of [markers], then rows up to the next rule — or null when
/// none is drawn.
int? _belowInputBox(List<String> rows, List<String> markers) {
  bool opensBox(String row) {
    final text = row.trimLeft();
    return markers.any((m) => text == m || text.startsWith('$m '));
  }

  int? bottom;
  for (var i = rows.length - 1; i >= 0; i--) {
    if (!_isEdge(rows[i])) continue;
    if (bottom != null && bottom - i >= 2 && opensBox(rows[i + 1])) {
      return bottom + 1;
    }
    bottom = i;
  }
  return null;
}

/// A rule across the screen, perhaps titled (`──── name ─`): its row opens
/// with a run of box-drawing dashes.
bool _isEdge(String row) => RegExp(r'^\s*[─━═]{3,}').hasMatch(row);

/// An option's number, `1.` to `99.`, and the space after it.
final _number = RegExp(r'(\d{1,2})\.\s');

/// A checklist whose highlight is on row [at]: rows of `[✔] name` or
/// `[ ] name` starting in [textColumn], then one row whose words sit in the
/// names' column — the row that submits the ticks, drawn `❯    Enable
/// selected` while highlighted (Claude Code 2.1.287, captured in a ConPTY).
/// Null for any other shape.
AgentScreenMenu? _checklistAt(List<String> rows, int at, int textColumn) {
  final row = rows[at];
  if (row.length <= textColumn) return null;
  final labelColumn = textColumn + 4;
  // The highlighted row as it reads without its marker.
  String plain(int i) =>
      i == at ? ' ' * textColumn + row.substring(textColumn) : rows[i];
  bool? tickOf(String r) {
    if (r.length <= labelColumn || r[labelColumn] == ' ') return null;
    if (r.substring(0, textColumn).trim().isNotEmpty) return null;
    final box = _box.matchAsPrefix(r, textColumn);
    return box == null ? null : box[1] != ' ';
  }

  // The submit row starts a column left of the names (`❯    Enable
  // selected`); a wrapped name continues in the names' column.
  bool atLabel(String r) {
    final start = r.length - r.trimLeft().length;
    return r.trim().isNotEmpty && start > textColumn && start <= labelColumn;
  }

  bool inBlock(int i) => tickOf(plain(i)) != null || atLabel(plain(i));

  var top = at;
  while (top > 0 && inBlock(top - 1)) {
    top--;
  }
  while (top < at && tickOf(plain(top)) == null) {
    top++;
  }
  if (tickOf(plain(top)) == null) return null;
  var bottom = at;
  while (bottom + 1 < rows.length && inBlock(bottom + 1)) {
    bottom++;
  }
  // The last row submits; a box there means this is no checklist we know.
  if (tickOf(plain(bottom)) != null || !atLabel(plain(bottom))) return null;

  final options = <String>[];
  final checked = <bool?>[];
  var highlighted = -1;
  for (var i = top; i <= bottom; i++) {
    final text = plain(i);
    final tick = tickOf(text);
    if (tick != null || i == bottom) {
      if (i == at) highlighted = options.length;
      options.add(text.substring(tick != null ? labelColumn : 0).trim());
      checked.add(tick);
    } else {
      // A long name the agent wrapped onto the next row.
      options[options.length - 1] = '${options.last} ${text.trim()}';
    }
  }
  if (options.length < 2 || highlighted < 0) return null;
  return AgentScreenMenu(
    prompt: _promptAbove(rows, top),
    options: options,
    highlighted: highlighted,
    checked: checked,
  );
}

final _box = RegExp(r'\[(.)\] ');

/// The rows above the options that say what is asked, up to the panel's edge
/// or one of [headings], whichever is nearer — or, with a [gap], up to that
/// many blank rows in a row above its words.
List<String> _promptAbove(
  List<String> rows,
  int top, {
  int? gap,
  List<String> headings = const [],
}) {
  final opens = [for (final h in headings) RegExp(h, caseSensitive: false)];
  final prompt = <String>[];
  var blanks = 0;
  for (var i = top - 1; i >= 0 && prompt.length < _promptRows; i--) {
    final text = rows[i].trim();
    if (text.isEmpty) {
      // The blank rows between the words and the options are no edge.
      if (gap != null && prompt.isNotEmpty && ++blanks >= gap) break;
      continue;
    }
    blanks = 0;
    if (_isRule(text)) break;
    prompt.insert(0, text);
    if (opens.any((o) => o.hasMatch(text))) break;
  }
  return prompt;
}

const _promptRows = 12;

/// A row drawn only of box-drawing characters: the edge of the agent's panel.
bool _isRule(String text) => RegExp(r'^[─━═╭╮╰╯│┃\s]+$').hasMatch(text);

/// 32-bit FNV-1a, as hex. Stable across runs and platforms, which a Dart
/// `hashCode` is not. The prime is 2^24 + 0x193, multiplied in two halves so
/// no intermediate passes 2^53 on the web.
String _fnv1a(String text) {
  var hash = 0x811c9dc5;
  for (final unit in text.codeUnits) {
    hash ^= unit;
    hash = (((hash & 0xff) << 24) + hash * 0x193) & 0xffffffff;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}
