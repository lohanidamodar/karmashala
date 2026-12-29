import 'package:flutter/foundation.dart' show precisionErrorTolerance;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// A lazy list that keeps the text being read where it is on screen when a
/// row above it changes height: a picture found missing, a card that loads.
///
/// [SliverList] keeps the scroll offset instead, so everything below such a
/// row moves by the change. A picture's frame collapsing as it scrolled into
/// view took back more than a wheel step, and the chat could not be scrolled
/// up (owner, 2026-12-29).
class SteadySliverList extends SliverList {
  const SteadySliverList({
    required super.delegate,
    required this.holdsPastFirst,
    required this.onCorrected,
    super.key,
  });

  /// Whether a change in the row crossing the near edge is held too, by the
  /// first row wholly past that edge. True while the reader scrolls; false
  /// once they press something, which may be in that very row: it opens away
  /// from the press, not over it.
  final bool Function() holdsPastFirst;

  /// Told how far the scroll offset was moved, by any correction of layout.
  final ValueChanged<double> onCorrected;

  @override
  RenderSliverList createRenderObject(BuildContext context) =>
      _RenderSteadySliverList(
        childManager: context as SliverMultiBoxAdaptorElement,
        holdsPastFirst: holdsPastFirst,
        onCorrected: onCorrected,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    // ignore: library_private_types_in_public_api
    _RenderSteadySliverList renderObject,
  ) {
    renderObject
      ..holdsPastFirst = holdsPastFirst
      ..onCorrected = onCorrected;
  }
}

class _RenderSteadySliverList extends RenderSliverList {
  _RenderSteadySliverList({
    required super.childManager,
    required this.holdsPastFirst,
    required this.onCorrected,
  });

  bool Function() holdsPastFirst;
  ValueChanged<double> onCorrected;

  /// The list just corrected itself: its rows' offsets are on two origins
  /// until the pass that follows, so they say nothing about what moved.
  bool _unsettled = false;

  @override
  void performLayout() {
    final held = _unsettled ? null : _heldRow();
    final before = held == null ? null : childScrollOffset(held);
    super.performLayout();
    _unsettled = geometry!.scrollOffsetCorrection != null;
    if (!_unsettled &&
        held != null &&
        before != null &&
        held.parent == this &&
        !(held.parentData! as SliverMultiBoxAdaptorParentData).keptAlive) {
      final after = childScrollOffset(held);
      if (after != null) {
        var moved = after - before;
        // Never past the list's own start.
        if (moved < -constraints.scrollOffset) {
          moved = -constraints.scrollOffset;
        }
        if (moved.abs() > precisionErrorTolerance) {
          geometry = SliverGeometry(scrollOffsetCorrection: moved);
        }
      }
    }
    if (geometry!.scrollOffsetCorrection case final correction?) {
      onCorrected(
        constraints.growthDirection == GrowthDirection.forward
            ? correction
            : -correction,
      );
    }
  }

  /// The row whose place on screen is kept, by the offsets last laid out.
  RenderBox? _heldRow() {
    final edge = constraints.scrollOffset;
    if (edge <= 0) return null;
    RenderBox? crossing;
    for (var row = firstChild; row != null; row = childAfter(row)) {
      final start = childScrollOffset(row);
      if (start == null || !row.hasSize) return null;
      if (start >= edge) {
        final onScreen = start < edge + constraints.remainingPaintExtent;
        return onScreen && (crossing == null || holdsPastFirst())
            ? row
            : crossing;
      }
      if (start + paintExtentOf(row) > edge) crossing = row;
    }
    return crossing;
  }
}
