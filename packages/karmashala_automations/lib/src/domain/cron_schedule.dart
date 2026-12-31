/// A five-field cron expression: `*`, a number, `a-b`, `/step`, `,` lists and
/// nothing else — refused, not half-parsed. Matched in local time, like cron(8).
library;

/// One parsed field: which values of its range match.
class _CronField {
  const _CronField(this.allowed, {required this.isUnrestricted});

  final Set<int> allowed;

  /// True when the field was written as a bare `*` — how it was written, not
  /// what it covers: `0-6` is a restriction even though it matches every day.
  final bool isUnrestricted;

  bool matches(int value) => allowed.contains(value);

  static _CronField? parse(String raw, int min, int max, {int? wrap}) {
    final allowed = <int>{};
    var unrestricted = false;
    for (final part in raw.split(',')) {
      final trimmed = part.trim();
      if (trimmed.isEmpty) return null;
      var body = trimmed;
      var step = 1;
      final slash = body.indexOf('/');
      if (slash >= 0) {
        final stepText = body.substring(slash + 1);
        body = body.substring(0, slash);
        final parsed = int.tryParse(stepText);
        if (parsed == null || parsed < 1) return null;
        step = parsed;
      }
      int from;
      int to;
      if (body == '*') {
        from = min;
        to = max;
        if (step == 1) unrestricted = true;
      } else if (body.contains('-')) {
        final ends = body.split('-');
        if (ends.length != 2) return null;
        final low = int.tryParse(ends[0].trim());
        final high = int.tryParse(ends[1].trim());
        if (low == null || high == null || low > high) return null;
        from = low;
        to = high;
      } else {
        final value = int.tryParse(body);
        if (value == null) return null;
        from = value;
        to = slash >= 0 ? max : value;
      }
      if (from < min || to > max) return null;
      for (var value = from; value <= to; value += step) {
        allowed.add(wrap != null && value == wrap ? min : value);
      }
    }
    if (allowed.isEmpty) return null;
    return _CronField(allowed, isUnrestricted: unrestricted);
  }
}

/// How far local time is ahead of UTC at an instant.
typedef UtcOffsetAt = Duration Function(DateTime instant);

Duration _machineOffsetAt(DateTime instant) => instant.toLocal().timeZoneOffset;

class CronSchedule {
  const CronSchedule._(
    this._offsetAt,
    this.expression,
    this._minute,
    this._hour,
    this._dayOfMonth,
    this._month,
    this._dayOfWeek,
  );

  final UtcOffsetAt _offsetAt;

  /// The text as the user wrote it.
  final String expression;

  final _CronField _minute;
  final _CronField _hour;
  final _CronField _dayOfMonth;
  final _CronField _month;
  final _CronField _dayOfWeek;

  /// Parses `minute hour day-of-month month day-of-week`, or **null**. Sunday
  /// is `0` and `7` alike, the one dialect difference every cron shares.
  /// [offsetAt] is the zone it is matched in: the machine's own, but for a
  /// test.
  static CronSchedule? parse(
    String expression, {
    UtcOffsetAt offsetAt = _machineOffsetAt,
  }) {
    final fields = expression.trim().split(RegExp(r'\s+'));
    if (fields.length != 5) return null;
    final minute = _CronField.parse(fields[0], 0, 59);
    final hour = _CronField.parse(fields[1], 0, 23);
    final dayOfMonth = _CronField.parse(fields[2], 1, 31);
    final month = _CronField.parse(fields[3], 1, 12);
    final dayOfWeek = _CronField.parse(fields[4], 0, 7, wrap: 7);
    if (minute == null ||
        hour == null ||
        dayOfMonth == null ||
        month == null ||
        dayOfWeek == null) {
      return null;
    }
    return CronSchedule._(
      offsetAt,
      expression.trim(),
      minute,
      hour,
      dayOfMonth,
      month,
      dayOfWeek,
    );
  }

  /// Whether the day of [at] fires. The OR rule: with both day fields
  /// restricted either match counts; with one, only it decides.
  bool _dayMatches(DateTime at) {
    // `DateTime.weekday` is 1..7 with Monday first; cron is 0..6 with Sunday.
    final weekday = at.weekday == DateTime.sunday ? 0 : at.weekday;
    final domRestricted = !_dayOfMonth.isUnrestricted;
    final dowRestricted = !_dayOfWeek.isUnrestricted;
    if (domRestricted && dowRestricted) {
      return _dayOfMonth.matches(at.day) || _dayOfWeek.matches(weekday);
    }
    if (domRestricted) return _dayOfMonth.matches(at.day);
    if (dowRestricted) return _dayOfWeek.matches(weekday);
    return true;
  }

  /// How far ahead or behind a search gives up. Five years covers a leap-day
  /// `0 0 29 2 *` and bounds a combination that can never occur.
  static const _searchDays = 366 * 5;

  /// The first occurrence strictly after [after], or null within the bound.
  /// Returned in the zone it was asked in; matched in local time.
  DateTime? nextAfter(DateTime after) {
    var at = _startOfMinute(after).add(const Duration(minutes: 1));
    final limit = at.add(const Duration(days: _searchDays));
    while (at.isBefore(limit)) {
      final wall = _wallAt(at);
      if (!_month.matches(wall.month)) {
        at = _firstInstantAt(DateTime.utc(wall.year, wall.month + 1));
      } else if (!_dayMatches(wall)) {
        at = _firstInstantAt(DateTime.utc(wall.year, wall.month, wall.day + 1));
      } else if (!_hour.matches(wall.hour)) {
        at = at.add(Duration(minutes: 60 - wall.minute));
      } else if (!_minute.matches(wall.minute)) {
        at = at.add(const Duration(minutes: 1));
      } else {
        return after.isUtc ? at : at.toLocal();
      }
    }
    return null;
  }

  /// The last occurrence at or before [at], or null within the bound. Its own
  /// walk, so the newest miss stays findable when the count is capped.
  DateTime? previousAtOrBefore(DateTime at) {
    var cursor = _startOfMinute(at);
    final limit = cursor.subtract(const Duration(days: _searchDays));
    while (cursor.isAfter(limit)) {
      final wall = _wallAt(cursor);
      if (!_month.matches(wall.month)) {
        cursor = _lastInstantAt(DateTime.utc(wall.year, wall.month, 0, 23, 59));
      } else if (!_dayMatches(wall)) {
        cursor = _lastInstantAt(
          DateTime.utc(wall.year, wall.month, wall.day - 1, 23, 59),
        );
      } else if (!_hour.matches(wall.hour)) {
        cursor = cursor.subtract(Duration(minutes: wall.minute + 1));
      } else if (!_minute.matches(wall.minute)) {
        cursor = cursor.subtract(const Duration(minutes: 1));
      } else {
        return at.isUtc ? cursor : cursor.toLocal();
      }
    }
    return null;
  }

  /// Occurrences strictly after [since] and at or before [now], ascending,
  /// stopping at [limit] so a fortnight of a minutely schedule is bounded.
  List<DateTime> occurrencesBetween(
    DateTime since,
    DateTime now, {
    int limit = 500,
  }) {
    if (!since.isBefore(now)) return const [];
    final out = <DateTime>[];
    var cursor = since;
    while (out.length < limit) {
      final next = nextAfter(cursor);
      if (next == null || next.isAfter(now)) break;
      out.add(next);
      cursor = next;
    }
    return out;
  }

  /// What a local clock reads at [instant], as a UTC value whose fields are
  /// the reading. Both searches walk instants, not readings: the hour a clock
  /// goes back over reads the same twice.
  DateTime _wallAt(DateTime instant) => instant.add(_offsetAt(instant));

  DateTime _startOfMinute(DateTime at) {
    final instant = at.toUtc();
    final wall = _wallAt(instant);
    return instant.subtract(
      Duration(
        seconds: wall.second,
        milliseconds: wall.millisecond,
        microseconds: wall.microsecond,
      ),
    );
  }

  /// The first instant a clock reads [wall]; one it skips is read as after
  /// the skip.
  DateTime _firstInstantAt(DateTime wall) {
    final (before, after) = _instantsAt(wall);
    return _wallAt(before) != wall && _wallAt(after) == wall ? after : before;
  }

  /// The last instant a clock reads [wall]; one it skips is read as before
  /// the skip.
  DateTime _lastInstantAt(DateTime wall) {
    final (before, after) = _instantsAt(wall);
    return _wallAt(after) != wall && _wallAt(before) == wall ? before : after;
  }

  /// [wall] by the offset in force the day before it, and the day after.
  (DateTime, DateTime) _instantsAt(DateTime wall) => (
    wall.subtract(_offsetAt(wall.subtract(const Duration(days: 1)))),
    wall.subtract(_offsetAt(wall.add(const Duration(days: 1)))),
  );

  @override
  String toString() => 'CronSchedule("$expression")';
}

/// Why [expression] will not do as a schedule, or `null` when it will — the
/// words the arm form shows and the words the write path throws, from one place.
String? cronRefusal(String expression) {
  final trimmed = expression.trim();
  if (trimmed.isEmpty) {
    return 'A recurring automation needs a schedule. Five fields: minute, '
        'hour, day of month, month, day of week — "0 3 * * *" is 03:00 every '
        'day.';
  }
  final schedule = CronSchedule.parse(trimmed);
  if (schedule == null) {
    return '"$trimmed" is not a five-field cron expression Karmashala can '
        'read. It understands "*", a number, "a-b", a "/step" and "," lists, '
        'and nothing else — no "@daily", no "L", no seconds field. It is '
        'not used rather than guessed at, because an expression read halfway '
        'would run at times nobody asked for.';
  }
  if (schedule.nextAfter(DateTime.now()) == null) {
    return '"$trimmed" parses but never comes round — nothing matches it in '
        'the next five years.';
  }
  return null;
}
