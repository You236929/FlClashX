import 'dart:async';

import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/ui/inherited.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Groups dashboard refreshes into the frame that displays the next traffic
/// sample. The fallback covers periods when Core cannot return a sample.
mixin TrafficBeatMixin<T extends ConsumerStatefulWidget> on ConsumerState<T> {
  static const _lapse = Duration(milliseconds: 1500);

  var _active = true;
  var _visible = true;
  VoidCallback? _pending;
  Timer? _fallback;

  bool get _canShow => _active && _visible;

  @override
  void initState() {
    super.initState();
    _visible = ref.read(appVisibleProvider);
    // A hidden window or a backgrounded app paints nothing, so the counts
    // wait for the frame that shows them again.
    ref.listenManual(appVisibleProvider, (_, visible) {
      if (visible == _visible) return;
      _visible = visible;
      if (visible) {
        _showPending();
      } else {
        _fallback?.cancel();
        _fallback = null;
      }
    });
    ref.listenManual(trafficsProvider, (_, _) => _showPending());
    ref.listenManual(runTimeProvider.select((value) => value == null), (
      _,
      stopped,
    ) {
      if (stopped) _showPending();
    });
  }

  void showOnTrafficBeat(VoidCallback show, {bool immediately = false}) {
    _pending = show;
    if (!_canShow) return;
    if (immediately) {
      _showPending();
      return;
    }
    _fallback ??= Timer(
      ref.read(runTimeProvider) == null ? renderThrottleDuration : _lapse,
      _showPending,
    );
  }

  void _showPending() {
    _fallback?.cancel();
    _fallback = null;
    if (!_canShow || !mounted) return;
    final show = _pending;
    _pending = null;
    show?.call();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final active =
        TickerMode.valuesOf(context).enabled &&
        PageActivityScope.isActiveOf(context);
    if (active != _active) {
      _active = active;
      _showPending();
    }
  }

  @override
  void deactivate() {
    _active = false;
    _fallback?.cancel();
    _fallback = null;
    super.deactivate();
  }

  @override
  void dispose() {
    _fallback?.cancel();
    _pending = null;
    super.dispose();
  }
}
