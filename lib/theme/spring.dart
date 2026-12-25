import 'dart:math' as math;

/// A damped spring with 240Hz fixed sub-stepping so motion is identical at
/// 60Hz, 120Hz, and 144Hz displays.
class Spring {
  Spring([this.value = 0]);

  double value;
  double velocity = 0;

  void snap(double v) {
    value = v;
    velocity = 0;
  }

  /// Advance by [dt] seconds toward [target].
  void step(
    double dt,
    double target, {
    required double stiffness,
    required double damping,
  }) {
    final span = dt.clamp(0.0, 1 / 20).toDouble();
    if (span == 0) return;
    final n = math.max(1, (span / (1 / 240)).ceil());
    final h = span / n;
    for (var i = 0; i < n; i++) {
      velocity += (stiffness * (target - value) - damping * velocity) * h;
      value += velocity * h;
    }
  }
}
