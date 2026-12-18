import 'dart:convert';

import '../adapter/agent_usage_endpoint.dart';
import '../adapter/agent_usage_support.dart';
import '../data/usage_exception.dart';
import '../data/usage_throttle.dart'
    show kUsageFiveHourWindow, kUsageSevenDayWindow;
import '../domain/agent_usage.dart';
import '../domain/agent_version_reading.dart' show compareAgentVersions;
import '../domain/usage_failure.dart';

/// The `agy` that first answered `-p "/usage"` itself, without a turn: its
/// changelog (1.1.11) says print mode answers the read-only slash commands
/// "without starting an agent turn, spending quota, or leaving a conversation
/// behind". An older one would hand `/usage` to the model as a prompt, so it
/// is never asked.
const String kAntigravityPrintUsageSince = '1.1.11';

/// What Antigravity's usage is read with: its own headless print mode, the
/// way its makers allow a program to drive it.
const List<String> kAntigravityUsageArguments = [
  '--print',
  '/usage',
  '--output-format',
  'json',
];

/// What both forms of Antigravity declare about usage: [AntigravityUsageEndpoint],
/// **read only when a person asks**. A Google maintainer said `agy -p
/// "/usage"` is fine on a manual refresh but to "avoid unattended periodic
/// background polling"
/// (https://github.com/google-antigravity/antigravity-cli/issues/2053), so no
/// schedule, session change or other unattended reader runs it.
const AgentUsageSupport kAntigravityUsageSupport = AgentUsageSupport(
  endpoint: AntigravityUsageEndpoint(),
  onlyWhenAsked: true,
);

/// How long one `agy -p "/usage"` may take before it is given up on.
const Duration kAntigravityUsageTimeout = Duration(seconds: 30);

/// **Antigravity's usage, as `agy -p "/usage" --output-format json` reports
/// it** — the quota groups its `/usage` command shows, read off the command's
/// structured payload ([parseAntigravityUsage]).
///
/// Only `agy` itself is asked, and only one new enough to answer the command
/// in print mode ([kAntigravityPrintUsageSince]). Nothing else is read: no
/// token file, no Google endpoint. An install that cannot be asked says so
/// rather than guessing.
class AntigravityUsageEndpoint implements AgentUsageEndpoint {
  const AntigravityUsageEndpoint();

  @override
  Future<AgentUsage> read(UsageReadContext context) async {
    final run = context.runExecutable;
    final executable = context.executablePath;
    if (run == null || executable == null) {
      throw UsageException(
        'Antigravity usage is read with agy, which is not reachable here.',
        kind: UsageFailureKind.notAsked,
      );
    }
    if (!_isAgy(executable)) {
      throw UsageException(
        'Antigravity usage is read with agy; this install runs '
        '${_baseName(executable)}.',
        kind: UsageFailureKind.notAsked,
      );
    }
    final version = context.executableVersion;
    if (version == null ||
        compareAgentVersions(version, kAntigravityPrintUsageSince) < 0) {
      throw UsageException(
        version == null
            ? 'The agy version is not known, so its usage is not asked.'
            : 'agy $version cannot report usage; update it to '
                  '$kAntigravityPrintUsageSince or later.',
        kind: UsageFailureKind.notAsked,
      );
    }

    final result = await run(
      kAntigravityUsageArguments,
      timeout: kAntigravityUsageTimeout,
    );
    if (result == null) {
      throw UsageException(
        'agy did not answer the usage request.',
        kind: UsageFailureKind.unreachable,
      );
    }
    final payload = _payloadIn(result.stdout);
    if (result.exitCode != 0) {
      final said =
          _firstLine(payload?['error']) ??
          _firstLine(payload?['response']) ??
          _firstLine(result.stderr) ??
          'exit code ${result.exitCode}';
      throw UsageException(
        'agy could not report usage: $said',
        // Exit 2 is agy's own word that this sign-in has no account quota
        // (an API key), which is no failure to retry.
        kind: result.exitCode == 2
            ? UsageFailureKind.notAsked
            : UsageFailureKind.unusable,
      );
    }
    if (payload == null) {
      throw UsageException(
        'agy answered the usage request with no JSON.',
        kind: UsageFailureKind.unusable,
      );
    }
    final usage = parseAntigravityUsage(payload, context.clock.nowUtc());
    if (usage == null) {
      throw UsageException(
        'agy reported no usage limits.',
        kind: UsageFailureKind.unusable,
      );
    }
    return usage;
  }

  static String _baseName(String path) => path.split(RegExp(r'[/\\]')).last;

  static bool _isAgy(String path) {
    final base = _baseName(path).toLowerCase();
    return base == 'agy' || base == 'agy.exe';
  }
}

/// The JSON object in [stdout]: the whole of it, or else its last line that
/// is one (a notice printed before it is skipped).
Map<String, dynamic>? _payloadIn(String stdout) {
  Map<String, dynamic>? decode(String text) {
    try {
      final decoded = jsonDecode(text);
      return decoded is Map<String, dynamic> ? decoded : null;
    } on FormatException {
      return null;
    }
  }

  final whole = decode(stdout.trim());
  if (whole != null) return whole;
  final lines = const LineSplitter().convert(stdout).reversed;
  for (final line in lines) {
    final trimmed = line.trim();
    if (!trimmed.startsWith('{')) continue;
    final found = decode(trimmed);
    if (found != null) return found;
  }
  return null;
}

String? _firstLine(Object? text) {
  if (text is! String) return null;
  for (final line in const LineSplitter().convert(text)) {
    if (line.trim().isNotEmpty) return line.trim();
  }
  return null;
}

/// **Antigravity's quota, from `agy -p "/usage" --output-format json`**
/// (agy 1.5.21, read 2026-12-02): `command.data.groups`, each a model group
/// (`Gemini Models`, `Claude and GPT models`) with a weekly and a five-hour
/// bucket. A bucket reports what is *left* (`remaining_fraction`); a window
/// says what is *used*. Each window is named for its group and its period —
/// every bucket is called "… Limit Remaining", so the bucket's own name tells
/// none apart. Null when the reply holds no bucket at all.
AgentUsage? parseAntigravityUsage(Map<String, dynamic> json, DateTime now) {
  final command = json['command'];
  final data = command is Map<String, dynamic> ? command['data'] : null;
  final groups = data is Map<String, dynamic> ? data['groups'] : null;
  final windows = <UsageWindow>[];
  if (groups is List) {
    for (final group in groups.whereType<Map<String, dynamic>>()) {
      final buckets = group['buckets'];
      if (buckets is! List) continue;
      final groupName = _groupName(group['name'] as String?);
      for (final bucket in buckets.whereType<Map<String, dynamic>>()) {
        final span = _spanOf(bucket);
        final period = switch (span) {
          kUsageFiveHourWindow => '5-hour',
          kUsageSevenDayWindow => 'weekly',
          _ =>
            bucket['window'] as String? ??
                bucket['name'] as String? ??
                bucket['id'] as String?,
        };
        final left = bucket['remaining_fraction'];
        final reset = bucket['reset_time'];
        windows.add(
          UsageWindow(
            label: [groupName, period].whereType<String>().join(' · '),
            percent: left is num
                ? ((1 - left.toDouble()) * 100).clamp(0, 100).toDouble()
                : null,
            resetsAt: reset is String
                ? DateTime.tryParse(reset)?.toUtc()
                : null,
            span: span,
          ),
        );
      }
    }
  }
  if (windows.isEmpty) return null;
  return AgentUsage(windows: windows, fetchedAt: now);
}

/// A group's name without the words that only pad it: `Gemini Models` is
/// Gemini, `Claude and GPT models` is Claude + GPT.
String? _groupName(String? name) {
  if (name == null) return null;
  final short = name
      .replaceAll(RegExp(r'\s+models?$', caseSensitive: false), '')
      .replaceAll(' and ', ' + ')
      .trim();
  return short.isEmpty ? name : short;
}

/// A bucket's period, as its `window` names it (`5h`, `weekly`), else read
/// off its id or name. Anything else has no period we know.
Duration? _spanOf(Map<String, dynamic> bucket) {
  final said = [
    bucket['window'],
    bucket['id'],
    bucket['name'],
  ].whereType<String>().join(' ').toLowerCase();
  if (said.contains('5h') ||
      said.contains('five hour') ||
      said.contains('5-hour') ||
      said.contains('session')) {
    return kUsageFiveHourWindow;
  }
  if (said.contains('week')) return kUsageSevenDayWindow;
  return null;
}
