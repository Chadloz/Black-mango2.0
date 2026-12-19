import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import '../../app/theme.dart';

// New Year 2027 decorations. Fireworks and confetti behind the content (between lists and
// cards, never over text panels or the video); a champagne scene and a twinkling gold star
// garland in the top bar; confetti in the window's corners outside the video; and a party popper
// when you add an account. Still with reduced motion.

bool _still(BuildContext context) => MediaQuery.of(context).disableAnimations;

const _gold = Color(0xFFF2C14E);
const _silver = Color(0xFFE6ECF5);
const _rose = Color(0xFFFF7A9A);

class _Spark {
  Offset at;
  Offset prev;
  final Offset vel;
  final Color color;
  _Spark(this.at, this.vel, this.color) : prev = at;
}

class _Burst {
  final Offset center;
  final double born;
  final List<_Spark> sparks;
  _Burst(this.center, this.born, this.sparks);
}

class _Bit {
  double x; // 0..1 across
  double y; // pixels from the top
  final double speed;
  final double sway;
  final double phase;
  final double spin;
  final Color color;
  final double w;
  final double h;
  _Bit(this.x, this.y, this.speed, this.sway, this.phase, this.spin, this.color, this.w, this.h);
}

/// Fireworks bursting now and then, and confetti drifting down, behind the content.
class Fireworks extends StatefulWidget {
  const Fireworks({super.key});

  @override
  State<Fireworks> createState() => _FireworksState();
}

class _FireworksState extends State<Fireworks> with SingleTickerProviderStateMixin {
  final _rnd = Random();
  final _time = ValueNotifier<double>(0);
  final _bursts = <_Burst>[];
  late final List<_Bit> _bits = List.generate(34, (_) => _newBit(top: false));
  Ticker? _ticker;
  Duration _last = Duration.zero;
  double _next = 0.6; // seconds until the next burst
  Size _size = const Size(1200, 800);

  static const _life = 1.9; // seconds a burst lasts
  static const _gravity = 46.0;

  Color _pick() {
    final c = [_gold, _gold, _silver, _rose, BMColors.mango];
    return c[_rnd.nextInt(c.length)];
  }

  _Bit _newBit({required bool top}) => _Bit(
        _rnd.nextDouble(),
        top ? -10 : _rnd.nextDouble() * 800,
        16 + _rnd.nextDouble() * 22,
        8 + _rnd.nextDouble() * 14,
        _rnd.nextDouble() * pi * 2,
        (_rnd.nextDouble() - 0.5) * 4,
        _pick(),
        2.5 + _rnd.nextDouble() * 1.5,
        5 + _rnd.nextDouble() * 3,
      );

  void _launch(double now) {
    final c = Offset(
      _size.width * (0.1 + _rnd.nextDouble() * 0.8),
      _size.height * (0.08 + _rnd.nextDouble() * 0.42),
    );
    final color = _pick();
    final two = _rnd.nextDouble() < 0.35; // some bursts mix in a second color
    final n = 36 + _rnd.nextInt(14);
    final sparks = <_Spark>[];
    for (var i = 0; i < n; i++) {
      final a = (i / n) * pi * 2 + _rnd.nextDouble() * 0.2;
      final v = 55 + _rnd.nextDouble() * 85;
      sparks.add(_Spark(c, Offset(cos(a), sin(a)) * v, two && i.isOdd ? _silver : color));
    }
    _bursts.add(_Burst(c, now, sparks));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_still(context)) {
      _ticker?.stop();
    } else {
      _ticker ??= createTicker(_tick);
      if (!_ticker!.isActive) _ticker!.start();
    }
  }

  void _tick(Duration now) {
    final dt = ((now - _last).inMicroseconds / 1e6).clamp(0.0, 0.1);
    _last = now;
    final t = now.inMicroseconds / 1e6;
    _next -= dt;
    if (_next <= 0) {
      _launch(t);
      _next = 0.9 + _rnd.nextDouble() * 1.6;
    }
    _bursts.removeWhere((b) => t - b.born > _life);
    for (final b in _bursts) {
      final age = t - b.born;
      for (final s in b.sparks) {
        s.prev = s.at;
        // Slows as it spreads, then falls.
        s.at = b.center + s.vel * (1 - exp(-age * 1.6)) / 1.6 + Offset(0, 0.5 * _gravity * age * age);
      }
    }
    for (var i = 0; i < _bits.length; i++) {
      final f = _bits[i];
      f.y += f.speed * dt;
      if (f.y > _size.height + 12) _bits[i] = _newBit(top: true);
    }
    _time.value = t;
  }

  @override
  void dispose() {
    _ticker?.dispose();
    _time.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final still = _still(context);
    return RepaintBoundary(
      child: LayoutBuilder(builder: (context, box) {
        _size = Size(box.maxWidth.isFinite ? box.maxWidth : 1200, box.maxHeight.isFinite ? box.maxHeight : 800);
        return CustomPaint(size: box.biggest, painter: _FireworksPainter(_bursts, _bits, _time, still));
      }),
    );
  }
}

class _FireworksPainter extends CustomPainter {
  final List<_Burst> bursts;
  final List<_Bit> bits;
  final ValueNotifier<double> time;
  final bool still;
  _FireworksPainter(this.bursts, this.bits, this.time, this.still) : super(repaint: time);

  @override
  void paint(Canvas canvas, Size size) {
    final t = time.value;
    if (still) {
      // Reduced motion: two quiet bursts frozen in place, and confetti at rest.
      _frozen(canvas, Offset(size.width * 0.28, size.height * 0.22), _gold);
      _frozen(canvas, Offset(size.width * 0.74, size.height * 0.3), _silver);
    }
    final line = Paint()
      ..strokeWidth = 1.8
      ..strokeCap = StrokeCap.round;
    final dot = Paint();
    for (final b in bursts) {
      final age = t - b.born;
      final fade = pow(max(0.0, 1 - age / _FireworksState._life), 1.4).toDouble();
      if (age < 0.18) {
        canvas.drawCircle(
          b.center,
          10 + age * 60,
          Paint()
            ..color = Colors.white.withValues(alpha: 0.25 * (1 - age / 0.18))
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8),
        );
      }
      for (final s in b.sparks) {
        line.color = s.color.withValues(alpha: 0.65 * fade);
        canvas.drawLine(s.prev, s.at, line);
        dot.color = s.color.withValues(alpha: 0.9 * fade);
        canvas.drawCircle(s.at, 1.7, dot);
      }
    }
    final p = Paint();
    for (final f in bits) {
      final x = f.x * size.width + sin(t * 0.9 + f.phase) * f.sway;
      canvas.save();
      canvas.translate(x, f.y);
      canvas.rotate(f.phase + t * f.spin);
      // A flat piece of confetti turning over: its width swings as it flips.
      final flip = cos(t * 2.2 + f.phase).abs() * 0.8 + 0.2;
      p.color = f.color.withValues(alpha: 0.55);
      canvas.drawRect(Rect.fromCenter(center: Offset.zero, width: f.w * flip, height: f.h), p);
      canvas.restore();
    }
  }

  void _frozen(Canvas canvas, Offset c, Color color) {
    final paint = Paint()
      ..color = color.withValues(alpha: 0.35)
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < 24; i++) {
      final a = i / 24 * pi * 2;
      final d = Offset(cos(a), sin(a));
      canvas.drawLine(c + d * 18, c + d * 46, paint);
    }
  }

  @override
  bool shouldRepaint(_FireworksPainter old) => old.still != still;
}

/// A garland of gold and silver stars hanging along the bottom of the top bar, twinkling.
class StarGarland extends StatefulWidget {
  const StarGarland({super.key});

  @override
  State<StarGarland> createState() => _StarGarlandState();
}

class _StarGarlandState extends State<StarGarland> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(seconds: 5));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_still(context)) {
      _c.stop();
      _c.value = 0.25;
    } else if (!_c.isAnimating) {
      _c.repeat();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
        child: CustomPaint(painter: _GarlandPainter(_c), size: Size.infinite),
      );
}

/// A five-pointed star centered on [c] with outer radius [r].
Path _star(Offset c, double r, {double rot = -pi / 2}) {
  final path = Path();
  for (var i = 0; i < 10; i++) {
    final rr = i.isEven ? r : r * 0.45;
    final a = rot + i * pi / 5;
    final p = c + Offset(cos(a), sin(a)) * rr;
    if (i == 0) {
      path.moveTo(p.dx, p.dy);
    } else {
      path.lineTo(p.dx, p.dy);
    }
  }
  return path..close();
}

class _GarlandPainter extends CustomPainter {
  final Animation<double> t;
  _GarlandPainter(this.t) : super(repaint: t);

  @override
  void paint(Canvas canvas, Size size) {
    const span = 64.0, top = 2.0, sag = 6.0;
    double y(double x) {
      final u = (x % span) / span;
      return top + sag * 4 * u * (1 - u);
    }

    final path = Path()..moveTo(0, y(0));
    for (var x = 2.0; x <= size.width; x += 2) {
      path.lineTo(x, y(x));
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = const Color(0xCCB8962E)
        ..strokeWidth = 1.2
        ..style = PaintingStyle.stroke,
    );
    final rnd = Random(5);
    var i = 0;
    for (var x = 14.0; x < size.width - 6; x += 22, i++) {
      final c = Offset(x, y(x) + 6);
      final color = i % 3 == 2 ? _silver : _gold;
      final speed = 1 + rnd.nextInt(3);
      final glow = 0.5 + 0.5 * sin(2 * pi * (t.value * speed + rnd.nextDouble()));
      canvas.drawCircle(
        c,
        6,
        Paint()
          ..color = color.withValues(alpha: 0.3 * glow)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4),
      );
      canvas.drawLine(Offset(x, y(x)), c - const Offset(0, 3), Paint()..color = const Color(0x99B8962E));
      canvas.drawPath(_star(c, 4.6), Paint()..color = Color.lerp(Color.lerp(color, Colors.black, 0.35)!, color, 0.4 + 0.6 * glow)!);
    }
  }

  @override
  bool shouldRepaint(_GarlandPainter old) => false;
}

/// Confetti and curled streamers settled in the window's top corners (inside the top bar) and its
/// bottom-left corner (the sidebar). None of it reaches the video.
class ConfettiCorners extends StatelessWidget {
  const ConfettiCorners({super.key});

  @override
  Widget build(BuildContext context) => CustomPaint(painter: _CornersPainter(BMColors.mango), size: Size.infinite);
}

class _CornersPainter extends CustomPainter {
  final Color accent;
  _CornersPainter(this.accent);

  @override
  void paint(Canvas canvas, Size size) {
    _corner(canvas, Offset.zero, 1, 1, 11);
    _corner(canvas, Offset(size.width, 0), -1, 1, 12);
    _corner(canvas, Offset(0, size.height), 1, -1, 13);
  }

  /// Pieces scattered within ~60 px of a corner, thinning out with distance. [sx]/[sy] point inward.
  void _corner(Canvas canvas, Offset at, double sx, double sy, int seed) {
    final rnd = Random(seed);
    final colors = [_gold, _silver, _rose, accent];
    for (var i = 0; i < 16; i++) {
      final d = 6 + pow(rnd.nextDouble(), 1.6) * 56;
      final a = rnd.nextDouble() * pi / 2;
      final p = at + Offset(cos(a) * d * sx, sin(a) * d * sy);
      final paint = Paint()..color = colors[rnd.nextInt(colors.length)].withValues(alpha: 0.75 - d / 140);
      canvas.save();
      canvas.translate(p.dx, p.dy);
      canvas.rotate(rnd.nextDouble() * pi);
      if (i % 4 == 0) {
        canvas.drawCircle(Offset.zero, 1.8, paint);
      } else {
        canvas.drawRect(Rect.fromCenter(center: Offset.zero, width: 2.6, height: 5.2), paint);
      }
      canvas.restore();
    }
    // A curled streamer.
    final s = Paint()
      ..color = _gold.withValues(alpha: 0.6)
      ..strokeWidth = 1.6
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    final p0 = at + Offset(4 * sx, 30 * sy);
    final path = Path()..moveTo(p0.dx, p0.dy);
    for (var k = 1; k <= 24; k++) {
      final u = k / 24;
      final q = p0 + Offset((u * 34 + sin(u * pi * 3) * 5) * sx, (-u * 18 + cos(u * pi * 3) * 5) * sy);
      path.lineTo(q.dx, q.dy);
    }
    canvas.drawPath(path, s);
  }

  @override
  bool shouldRepaint(_CornersPainter old) => old.accent != accent;
}

/// The top bar's little New Year's scene: a champagne bottle popping its cork, two glasses
/// clinking, and a clock striking midnight.
class CountdownScene extends StatelessWidget {
  const CountdownScene({super.key});

  @override
  Widget build(BuildContext context) =>
      IgnorePointer(child: CustomPaint(size: const Size(186, 58), painter: _ScenePainter()));
}

class _ScenePainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final ground = size.height - 2;
    _bottle(canvas, Offset(26, ground));
    _glasses(canvas, Offset(98, ground));
    _clock(canvas, Offset(160, ground - 22));
  }

  void _bottle(Canvas canvas, Offset base) {
    canvas.save();
    canvas.translate(base.dx, base.dy);
    canvas.rotate(0.42); // tipped, neck up and to the right
    final glass = Paint()..color = const Color(0xFF1F4D33);
    final body = RRect.fromRectAndRadius(const Rect.fromLTWH(-8, -30, 16, 30), const Radius.circular(5));
    canvas.drawRRect(body, glass);
    final neck = Path()
      ..moveTo(-8, -27)
      ..quadraticBezierTo(-8, -36, -3.5, -40)
      ..lineTo(-3.5, -50)
      ..lineTo(3.5, -50)
      ..lineTo(3.5, -40)
      ..quadraticBezierTo(8, -36, 8, -27)
      ..close();
    canvas.drawPath(neck, glass);
    // Gold foil on the neck, and a label.
    canvas.drawRect(const Rect.fromLTWH(-3.5, -50, 7, 10), Paint()..color = _gold);
    canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(-8, -21, 16, 11), const Radius.circular(1.5)), Paint()..color = const Color(0xFFF4E8C8));
    canvas.drawRect(const Rect.fromLTWH(-8, -17, 16, 1.6), Paint()..color = _gold);
    canvas.drawLine(const Offset(-5, -27), const Offset(-5, -4), Paint()
      ..color = const Color(0x55FFFFFF)
      ..strokeWidth = 1.4);
    canvas.restore();
    // The cork flying off, with a puff of foam and a few motion lines.
    final mouth = base + Offset(sin(0.42) * 50, -cos(0.42) * 50);
    final foam = Paint()..color = const Color(0xF2FFF6DC);
    for (final (dx, dy, r) in [(2.0, -3.0, 3.6), (6.0, -6.0, 3.0), (4.0, -9.0, 2.4), (9.0, -2.0, 2.2), (0.0, -7.0, 2.0)]) {
      canvas.drawCircle(mouth + Offset(dx, dy), r, foam);
    }
    final cork = mouth + const Offset(14, -12);
    canvas.save();
    canvas.translate(cork.dx, cork.dy);
    canvas.rotate(0.9);
    canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromCenter(center: Offset.zero, width: 6, height: 8), const Radius.circular(2)), Paint()..color = const Color(0xFFC9955B));
    canvas.restore();
    final motion = Paint()
      ..color = const Color(0xAAFFF6DC)
      ..strokeWidth = 1.2
      ..strokeCap = StrokeCap.round;
    for (final o in [const Offset(-6, 2), const Offset(-4, 6), const Offset(-8, -2)]) {
      canvas.drawLine(cork + o, cork + o + const Offset(-6, 5), motion);
    }
  }

  void _flute(Canvas canvas, Offset base, double tilt) {
    canvas.save();
    canvas.translate(base.dx, base.dy);
    canvas.rotate(tilt);
    final glass = Paint()
      ..color = const Color(0xCCEAF2FF)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;
    // Foot and stem.
    canvas.drawLine(const Offset(-6, 0), const Offset(6, 0), glass..strokeWidth = 1.6);
    canvas.drawLine(const Offset(0, 0), const Offset(0, -14), glass..strokeWidth = 1.2);
    // Bowl, with champagne up to near the rim.
    final bowl = Path()
      ..moveTo(-5.5, -44)
      ..lineTo(-4, -18)
      ..quadraticBezierTo(0, -13, 4, -18)
      ..lineTo(5.5, -44);
    final wine = Path()
      ..moveTo(-5.1, -38)
      ..lineTo(-4, -18)
      ..quadraticBezierTo(0, -13, 4, -18)
      ..lineTo(5.1, -38)
      ..close();
    canvas.drawPath(wine, Paint()..color = const Color(0xE6F2CF6B));
    for (final (x, y) in [(-1.5, -22.0), (1.2, -27.0), (-0.6, -32.0), (1.8, -35.0)]) {
      canvas.drawCircle(Offset(x, y), 0.9, Paint()..color = const Color(0xCCFFF8E0));
    }
    canvas.drawPath(bowl, glass);
    canvas.restore();
  }

  void _glasses(Canvas canvas, Offset base) {
    _flute(canvas, base + const Offset(-9, 0), 0.16);
    _flute(canvas, base + const Offset(9, 0), -0.16);
    // A clink: a little star where the rims meet, and a few sparks.
    final at = base + const Offset(0, -47);
    canvas.drawPath(_star(at, 5), Paint()..color = _gold);
    final spark = Paint()
      ..color = _gold.withValues(alpha: 0.85)
      ..strokeWidth = 1.2
      ..strokeCap = StrokeCap.round;
    for (final a in [-2.4, -1.57, -0.7]) {
      final d = Offset(cos(a), sin(a));
      canvas.drawLine(at + d * 7, at + d * 11, spark);
    }
  }

  void _clock(Canvas canvas, Offset c) {
    canvas.drawCircle(c, 16, Paint()..color = _gold);
    canvas.drawCircle(c, 13.5, Paint()..color = const Color(0xFFFFF8E6));
    final tick = Paint()
      ..color = const Color(0xFF3A3020)
      ..strokeWidth = 1.2
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < 12; i++) {
      final a = i / 12 * pi * 2;
      final d = Offset(cos(a), sin(a));
      canvas.drawLine(c + d * (i % 3 == 0 ? 9.5 : 11), c + d * 12.2, tick);
    }
    // Both hands on the 12: midnight.
    canvas.drawLine(c, c + const Offset(0, -10.5), tick..strokeWidth = 1.6);
    canvas.drawLine(c, c + const Offset(0.6, -7.5), tick..strokeWidth = 2.4);
    canvas.drawCircle(c, 1.8, Paint()..color = const Color(0xFF3A3020));
    // A little bell on top.
    canvas.drawCircle(c + const Offset(0, -18), 2.6, Paint()..color = _gold);
  }

  @override
  bool shouldRepaint(_ScenePainter old) => false;
}

/// The party popper: pops up from a bottom corner when you add an account (New Year's skins),
/// bursts with confetti and streamers, and says Cheers! with the account's name.
class PartyPopper {
  static void open(OverlayState overlay, String name) {
    late final OverlayEntry entry;
    entry = OverlayEntry(builder: (_) => _PopperPop(name: name, onDone: () => entry.remove()));
    overlay.insert(entry);
  }
}

class _PopperPop extends StatefulWidget {
  final String name;
  final VoidCallback onDone;
  const _PopperPop({required this.name, required this.onDone});

  @override
  State<_PopperPop> createState() => _PopperPopState();
}

class _PopperPopState extends State<_PopperPop> with SingleTickerProviderStateMixin {
  late final AnimationController _c;
  final bool _left = Random().nextBool();

  @override
  void initState() {
    super.initState();
    _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 2800))
      ..addStatusListener((s) {
        if (s == AnimationStatus.completed) widget.onDone();
      })
      ..forward();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: AnimatedBuilder(
        animation: _c,
        builder: (context, _) {
          final t = _c.value;
          final fade = t < 0.1 ? t / 0.1 : (t > 0.82 ? (1 - t) / 0.18 : 1.0);
          final rise = Curves.easeOutBack.transform((t / 0.25).clamp(0.0, 1.0));
          final pop = Curves.easeOut.transform(((t - 0.25) / 0.3).clamp(0.0, 1.0));
          final popper = Opacity(
            opacity: fade.clamp(0.0, 1.0),
            child: Transform.translate(
              offset: Offset(0, 80 * (1 - rise)),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: _left ? CrossAxisAlignment.start : CrossAxisAlignment.end,
                children: [
                  Opacity(
                    opacity: pop,
                    child: Container(
                      constraints: const BoxConstraints(maxWidth: 260),
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      decoration: BoxDecoration(
                        color: BMColors.surfaceHigh,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: BMColors.mango, width: 1.5),
                      ),
                      child: Text(
                        'Cheers! ${widget.name} added',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: BMColors.text, fontWeight: FontWeight.w600, fontSize: 14),
                      ),
                    ),
                  ),
                  const SizedBox(height: 6),
                  CustomPaint(size: const Size(84, 84), painter: _PopperPainter(pop, BMColors.mango)),
                ],
              ),
            ),
          );
          return Stack(
            children: [
              Positioned(left: _left ? 28 : null, right: _left ? null : 28, bottom: 20, child: popper),
            ],
          );
        },
      ),
    );
  }
}

class _PopperPainter extends CustomPainter {
  final double open; // 0 waiting, 1 fully burst
  final Color accent;
  _PopperPainter(this.open, this.accent);

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    final mouth = Offset(w * 0.55, h * 0.42);
    // Confetti and streamers flying up and out once it pops.
    if (open > 0) {
      final rnd = Random(8);
      final colors = [_gold, _silver, _rose, accent];
      for (var i = 0; i < 18; i++) {
        final a = -pi / 2 + (rnd.nextDouble() - 0.5) * 1.6;
        final d = (14 + rnd.nextDouble() * 30) * open;
        final p = mouth + Offset(cos(a), sin(a)) * d;
        canvas.save();
        canvas.translate(p.dx, p.dy);
        canvas.rotate(rnd.nextDouble() * pi + open * 3);
        canvas.drawRect(Rect.fromCenter(center: Offset.zero, width: 3, height: 6),
            Paint()..color = colors[i % colors.length].withValues(alpha: 1 - open * 0.4));
        canvas.restore();
      }
      final s = Paint()
        ..color = _gold.withValues(alpha: 1 - open * 0.4)
        ..strokeWidth = 1.6
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round;
      for (final dir in [-0.5, 0.35]) {
        final path = Path()..moveTo(mouth.dx, mouth.dy);
        for (var k = 1; k <= 16; k++) {
          final u = k / 16 * open;
          final q = mouth + Offset(dir * u * 40 + sin(u * 9) * 4, -u * 36);
          path.lineTo(q.dx, q.dy);
        }
        canvas.drawPath(path, s);
      }
    }
    // The cone, striped, tipped up to the right.
    canvas.save();
    canvas.translate(w * 0.42, h * 0.92);
    canvas.rotate(0.45);
    final cone = Path()
      ..moveTo(0, 0)
      ..lineTo(-13, -44)
      ..lineTo(13, -44)
      ..close();
    canvas.drawPath(cone, Paint()..color = accent);
    canvas.save();
    canvas.clipPath(cone);
    final stripe = Paint()
      ..color = _gold
      ..strokeWidth = 4;
    for (var y = -40.0; y < 0; y += 10) {
      canvas.drawLine(Offset(-16, y), Offset(16, y - 6), stripe);
    }
    canvas.restore();
    canvas.drawOval(Rect.fromCenter(center: const Offset(0, -44), width: 26, height: 7), Paint()..color = const Color(0xFFFFF4D6));
    canvas.restore();
  }

  @override
  bool shouldRepaint(_PopperPainter o) => o.open != open || o.accent != accent;
}
