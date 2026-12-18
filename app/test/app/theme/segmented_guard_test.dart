import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Every segmented picker is `CompactSegmented`: a bare `SegmentedButton` takes
/// a tick that moves its labels, and a height and density of its own.
void main() {
  final raw = RegExp(r'\bSegmentedButton(<[^(]*>)?\(');

  test('the guard sees a bare SegmentedButton and nothing else', () {
    expect(raw.hasMatch('child: SegmentedButton<bool>('), isTrue);
    expect(raw.hasMatch('SegmentedButton('), isTrue);
    expect(raw.hasMatch('SegmentedButtonThemeData('), isFalse);
    expect(raw.hasMatch('CompactSegmented<bool>('), isFalse);
  });

  test('no screen builds a SegmentedButton of its own', () {
    final roots = [
      Directory('lib'),
      for (final package in Directory('../packages').listSync())
        if (package is Directory &&
            Directory('${package.path}/lib').existsSync())
          Directory('${package.path}/lib'),
    ];
    expect(roots.length, greaterThan(1), reason: 'run from the app root');
    final found = [
      for (final root in roots)
        for (final file in root.listSync(recursive: true).whereType<File>())
          if (file.path.endsWith('.dart') &&
              !file.path.endsWith('compact_controls.dart') &&
              raw.hasMatch(file.readAsStringSync()))
            file.path,
    ];
    expect(found, isEmpty, reason: 'use CompactSegmented');
  });
}
