import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ===== theme.dart =====
class MX {
  static const Color bg = Colors.black;
  static const Color green = Color(0xFF00FF41);
  static const Color mid = Color(0xFF00B52E);
  static const Color dim = Color(0xFF008F11);
  static const Color dark = Color(0xFF003B00);
  static const Color red = Color(0xFFFF3B3B);
  static const String mono = 'monospace';
}

ThemeData buildTheme() {
  final base = ThemeData.dark(useMaterial3: true);
  return base.copyWith(
    scaffoldBackgroundColor: MX.bg,
    colorScheme: const ColorScheme.dark(
      primary: MX.green,
      secondary: MX.green,
      surface: Colors.black,
    ),
    textTheme: base.textTheme.apply(
      fontFamily: MX.mono,
      bodyColor: MX.green,
      displayColor: MX.green,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.black.withOpacity(0.6),
      hintStyle: TextStyle(color: MX.green.withOpacity(0.35)),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: MX.green.withOpacity(0.6)),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: MX.green, width: 1.6),
      ),
    ),
  );
}

// ===== models/tv_brand.dart =====
/// Network protocol used to talk to the TV.
enum TvProtocol { androidTv, samsung, roku }

class TvBrand {
  const TvBrand(this.id, this.name, this.subtitle, this.protocol);

  final String id;
  final String name;
  final String subtitle;
  final TvProtocol protocol;
}

/// Models shown on the selection screen.
/// NOTE: X.Vision is assumed to be Android TV based. The scanner shows the
/// open ports of your TV so we can confirm that.
const List<TvBrand> kBrands = [
  TvBrand('xvision', 'X.Vision', 'Android TV', TvProtocol.androidTv),
  TvBrand('androidtv', 'Android TV / Google TV', 'Sony, TCL, Xiaomi, Philips ...',
      TvProtocol.androidTv),
  TvBrand('samsung', 'Samsung', 'Tizen (2016+)', TvProtocol.samsung),
  TvBrand('roku', 'Roku', 'Roku TV / TCL Roku', TvProtocol.roku),
];

// ===== services/drivers/tv_driver.dart =====
enum TvKey {
  power,
  mute,
  volUp,
  volDown,
  chUp,
  chDown,
  up,
  down,
  left,
  right,
  ok,
  back,
  home,
  source,
  menu,
}

extension TvKeyLabel on TvKey {
  String get code => name.toUpperCase();
}

/// Error with a message that is safe to show to the user.
class TvException implements Exception {
  TvException(this.message);
  final String message;

  @override
  String toString() => message;
}

abstract class TvDriver {
  String get ip;

  /// Opens the connection. Throws [TvException] if the TV is unreachable.
  Future<void> connect();

  /// Sends one key. Completes only if the command was really sent,
  /// otherwise throws [TvException].
  Future<void> send(TvKey key);

  Future<void> dispose();
}

TvDriver createDriver(TvBrand brand, String ip, SharedPreferences prefs) {
  switch (brand.protocol) {
    case TvProtocol.roku:
      return RokuDriver(ip);
    case TvProtocol.samsung:
      return SamsungDriver(ip, prefs);
    case TvProtocol.androidTv:
      return AndroidTvDriver(ip);
  }
}

// ===== services/drivers/roku_driver.dart =====
/// Roku External Control Protocol (plain HTTP on port 8060).
class RokuDriver implements TvDriver {
  RokuDriver(this.ip);

  @override
  final String ip;

  final HttpClient _http = HttpClient();

  static const Map<TvKey, String> _keys = {
    TvKey.power: 'Power',
    TvKey.mute: 'VolumeMute',
    TvKey.volUp: 'VolumeUp',
    TvKey.volDown: 'VolumeDown',
    TvKey.chUp: 'ChannelUp',
    TvKey.chDown: 'ChannelDown',
    TvKey.up: 'Up',
    TvKey.down: 'Down',
    TvKey.left: 'Left',
    TvKey.right: 'Right',
    TvKey.ok: 'Select',
    TvKey.back: 'Back',
    TvKey.home: 'Home',
    TvKey.source: 'InputHDMI1',
    TvKey.menu: 'Info',
  };

  @override
  Future<void> connect() async {
    await _request('GET', '/query/device-info');
  }

  @override
  Future<void> send(TvKey key) async {
    final k = _keys[key];
    if (k == null) throw TvException('این دکمه روی Roku پشتیبانی نمی‌شود');
    await _request('POST', '/keypress/$k');
  }

  Future<void> _request(String method, String path) async {
    try {
      final req = await _http
          .openUrl(method, Uri.parse('http://$ip:8060$path'))
          .timeout(const Duration(seconds: 4));
      final res = await req.close().timeout(const Duration(seconds: 4));
      final code = res.statusCode;
      await res.drain<void>();
      if (code >= 400) throw TvException('تلویزیون خطا داد (کد $code)');
    } on TvException {
      rethrow;
    } on TimeoutException {
      throw TvException('تلویزیون جواب نداد (تایم‌اوت)');
    } on SocketException {
      throw TvException('اتصال به تلویزیون برقرار نشد. IP و وای‌فای رو چک کن.');
    }
  }

  @override
  Future<void> dispose() async {
    _http.close(force: true);
  }
}

// ===== services/drivers/samsung_driver.dart =====
/// Samsung Tizen "SmartView" remote protocol (WebSocket, ports 8002/8001).
/// The first time, the TV shows an Allow/Deny prompt. The token it returns
/// is stored so the prompt does not appear again.
class SamsungDriver implements TvDriver {
  SamsungDriver(this.ip, this.prefs);

  @override
  final String ip;
  final SharedPreferences prefs;

  WebSocket? _ws;

  String get _tokenKey => 'samsung_token_$ip';

  static const Map<TvKey, String> _keys = {
    TvKey.power: 'KEY_POWER',
    TvKey.mute: 'KEY_MUTE',
    TvKey.volUp: 'KEY_VOLUP',
    TvKey.volDown: 'KEY_VOLDOWN',
    TvKey.chUp: 'KEY_CHUP',
    TvKey.chDown: 'KEY_CHDOWN',
    TvKey.up: 'KEY_UP',
    TvKey.down: 'KEY_DOWN',
    TvKey.left: 'KEY_LEFT',
    TvKey.right: 'KEY_RIGHT',
    TvKey.ok: 'KEY_ENTER',
    TvKey.back: 'KEY_RETURN',
    TvKey.home: 'KEY_HOME',
    TvKey.source: 'KEY_SOURCE',
    TvKey.menu: 'KEY_MENU',
  };

  @override
  Future<void> connect() async {
    await dispose();
    final name = base64.encode(utf8.encode('TV Matrix'));
    final token = prefs.getString(_tokenKey);
    final tokenPart = token == null ? '' : '&token=$token';
    final path = '/api/v2/channels/samsung.remote.control?name=$name';

    final ws = await _openAny(path, tokenPart);

    final ready = Completer<void>();
    ws.listen(
      (dynamic data) {
        try {
          final msg = jsonDecode(data as String) as Map<String, dynamic>;
          final event = msg['event'];
          if (event == 'ms.channel.connect') {
            final t = (msg['data'] as Map?)?['token'];
            if (t != null) prefs.setString(_tokenKey, t.toString());
            if (!ready.isCompleted) ready.complete();
          } else if (event == 'ms.channel.unauthorized' ||
              event == 'ms.channel.timeOut') {
            if (!ready.isCompleted) {
              ready.completeError(
                  TvException('تلویزیون اجازه نداد. روی گزینه Allow بزن و دوباره تلاش کن.'));
            }
          }
        } catch (_) {}
      },
      onDone: () {
        _ws = null;
        if (!ready.isCompleted) {
          ready.completeError(TvException('تلویزیون اتصال رو بست'));
        }
      },
      onError: (Object _) {
        _ws = null;
        if (!ready.isCompleted) {
          ready.completeError(TvException('خطا در ارتباط با تلویزیون'));
        }
      },
    );
    _ws = ws;

    await ready.future.timeout(
      const Duration(seconds: 30),
      onTimeout: () => throw TvException(
          'روی صفحه تلویزیون گزینه Allow رو نزدی (تایم‌اوت).'),
    );
  }

  Future<WebSocket> _openAny(String path, String tokenPart) async {
    try {
      return await _open('wss://$ip:8002$path$tokenPart');
    } catch (_) {
      // older models only speak plain ws on 8001
    }
    try {
      return await _open('ws://$ip:8001$path$tokenPart');
    } catch (_) {
      throw TvException(
          'اتصال به تلویزیون برقرار نشد. IP رو چک کن و مطمئن شو تلویزیون روشنه.');
    }
  }

  Future<WebSocket> _open(String url) async {
    final client = HttpClient();
    client.badCertificateCallback = (X509Certificate c, String host, int port) => true;
    client.connectionTimeout = const Duration(seconds: 5);
    return WebSocket.connect(url, customClient: client)
        .timeout(const Duration(seconds: 8));
  }

  @override
  Future<void> send(TvKey key) async {
    final k = _keys[key];
    if (k == null) throw TvException('این دکمه روی سامسونگ پشتیبانی نمی‌شود');

    var ws = _ws;
    if (ws == null || ws.readyState != WebSocket.open) {
      await connect();
      ws = _ws;
    }
    if (ws == null) throw TvException('اتصال به تلویزیون قطع است');

    ws.add(jsonEncode({
      'method': 'ms.remote.control',
      'params': {
        'Cmd': 'Click',
        'DataOfCmd': k,
        'Option': 'false',
        'TypeOfRemote': 'SendRemoteKey',
      },
    }));

    // Samsung does not acknowledge keys; make sure the socket survived.
    await Future<void>.delayed(const Duration(milliseconds: 150));
    if (_ws == null || _ws!.readyState != WebSocket.open) {
      throw TvException('ارتباط با تلویزیون حین ارسال قطع شد');
    }
  }

  @override
  Future<void> dispose() async {
    final ws = _ws;
    _ws = null;
    try {
      await ws?.close();
    } catch (_) {}
  }
}

// ===== services/drivers/androidtv_driver.dart =====
/// Android TV / Google TV (this is what X.Vision is assumed to run).
///
/// STATUS: not finished yet. The Android TV Remote protocol v2 needs
/// TLS pairing with a 6 digit code + protobuf messages. That is the next
/// step. For now [connect] only checks that the TV answers on the remote
/// port, and [send] reports honestly that nothing was sent.
class AndroidTvDriver implements TvDriver {
  AndroidTvDriver(this.ip);

  @override
  final String ip;

  @override
  Future<void> connect() async {
    try {
      final s = await Socket.connect(ip, 6466,
          timeout: const Duration(seconds: 3));
      s.destroy();
    } on SocketException {
      throw TvException(
          'این تلویزیون روی پورت 6466 (Android TV Remote) جواب نمیده. '
          'اسکن خودکار رو بزن تا پورت‌های بازش رو ببینیم.');
    } on TimeoutException {
      throw TvException('تلویزیون جواب نداد (تایم‌اوت)');
    }
  }

  @override
  Future<void> send(TvKey key) async {
    throw TvException(
        'پروتکل Android TV هنوز اضافه نشده، پس دستوری ارسال نشد.');
  }

  @override
  Future<void> dispose() async {}
}

// ===== services/discovery.dart =====
class FoundTv {
  FoundTv(this.ip, this.ports);

  final String ip;
  final Set<int> ports;
  String? name;

  /// Best guess of the protocol from the open ports.
  TvProtocol? get guess {
    if (ports.contains(8060)) return TvProtocol.roku;
    if (ports.contains(8002) || ports.contains(8001)) return TvProtocol.samsung;
    if (ports.contains(6466) || ports.contains(6467)) return TvProtocol.androidTv;
    return null;
  }

  String get protocolLabel {
    switch (guess) {
      case TvProtocol.roku:
        return 'Roku';
      case TvProtocol.samsung:
        return 'Samsung';
      case TvProtocol.androidTv:
        return 'Android TV';
      case null:
        return 'Unknown';
    }
  }

  String get portsLabel {
    final list = ports.toList()..sort();
    return list.join(', ');
  }
}

/// Finds TVs on the local WiFi by probing the /24 subnet for the ports
/// that smart TVs use for remote control.
class Discovery {
  // 8060 Roku, 8001/8002 Samsung, 6466/6467 Android TV remote,
  // 3000/3001 LG webOS, 5555 ADB, 8008 Google Cast, 55000 old Samsung.
  static const List<int> probePorts = [
    8060, 8001, 8002, 6466, 6467, 5555, 8008, 3000, 3001, 55000,
  ];

  Future<String?> localIp() async {
    final ifaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4, includeLoopback: false);
    String? fallback;
    for (final i in ifaces) {
      for (final a in i.addresses) {
        final ip = a.address;
        if (!_isPrivate(ip)) continue;
        if (i.name.toLowerCase().startsWith('wlan')) return ip;
        if (ip.startsWith('192.168.')) fallback ??= ip;
      }
    }
    return fallback;
  }

  bool _isPrivate(String ip) {
    if (ip.startsWith('192.168.') || ip.startsWith('10.')) return true;
    if (ip.startsWith('172.')) {
      final second = int.tryParse(ip.split('.')[1]) ?? 0;
      return second >= 16 && second <= 31;
    }
    return false;
  }

  Stream<FoundTv> scan(String myIp, {void Function(double)? onProgress}) {
    var cancelled = false;
    final ctrl = StreamController<FoundTv>(onCancel: () {
      cancelled = true;
    });

    () async {
      final parts = myIp.split('.');
      final base = '${parts[0]}.${parts[1]}.${parts[2]}';
      final hosts = <String>[
        for (var i = 1; i <= 254; i++)
          if ('$base.$i' != myIp) '$base.$i',
      ];
      var cursor = 0;
      var done = 0;

      Future<void> worker() async {
        while (!cancelled && cursor < hosts.length) {
          final ip = hosts[cursor++];
          final open = await _probeHost(ip);
          done++;
          onProgress?.call(done / hosts.length);
          if (open.isNotEmpty && !cancelled) {
            final tv = FoundTv(ip, open);
            await _enrich(tv);
            if (!cancelled) ctrl.add(tv);
          }
        }
      }

      await Future.wait(List.generate(24, (_) => worker()));
      if (!ctrl.isClosed) await ctrl.close();
    }();

    return ctrl.stream;
  }

  Future<Set<int>> _probeHost(String ip) async {
    final open = <int>{};
    await Future.wait(probePorts.map((p) async {
      try {
        final s = await Socket.connect(ip, p,
            timeout: const Duration(milliseconds: 700));
        s.destroy();
        open.add(p);
      } catch (_) {}
    }));
    return open;
  }

  Future<void> _enrich(FoundTv tv) async {
    if (tv.ports.contains(8060)) {
      final body = await _get('http://${tv.ip}:8060/query/device-info');
      if (body != null) {
        final m = RegExp(r'<friendly-device-name>(.*?)</friendly-device-name>')
                .firstMatch(body) ??
            RegExp(r'<model-name>(.*?)</model-name>').firstMatch(body);
        tv.name = m?.group(1);
      }
    } else if (tv.ports.contains(8001)) {
      final body = await _get('http://${tv.ip}:8001/api/v2/');
      if (body != null) {
        try {
          final j = jsonDecode(body) as Map<String, dynamic>;
          tv.name = (j['device'] as Map?)?['name']?.toString() ??
              j['name']?.toString();
        } catch (_) {}
      }
    }
  }

  Future<String?> _get(String url) async {
    final c = HttpClient()..connectionTimeout = const Duration(milliseconds: 1200);
    try {
      final req =
          await c.getUrl(Uri.parse(url)).timeout(const Duration(seconds: 2));
      final res = await req.close().timeout(const Duration(seconds: 2));
      if (res.statusCode != 200) {
        await res.drain<void>();
        return null;
      }
      return await res
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      return null;
    } finally {
      c.close(force: true);
    }
  }
}

// ===== widgets/matrix_rain.dart =====
const String _glyphs =
    'ｱｲｳｴｵｶｷｸｹｺｻｼｽｾｿﾀﾁﾂﾃﾄﾅﾆﾇﾈﾉﾊﾋﾌﾍﾎﾏﾐﾑﾒﾓﾔﾕﾖﾗﾘﾙﾚﾛﾜﾝ0123456789ZXYWVUT:.=*+-<>|';

/// Falling green code on a black background.
class MatrixRain extends StatefulWidget {
  const MatrixRain({
    super.key,
    this.opacity = 1.0,
    this.speed = 1.0,
    this.fontSize = 16,
  });

  final double opacity;
  final double speed;
  final double fontSize;

  @override
  State<MatrixRain> createState() => _MatrixRainState();
}

class _Drop {
  _Drop(this.y, this.speed, this.length, this.chars);

  double y;
  final double speed;
  final int length;
  final List<int> chars;
}

class _MatrixRainState extends State<MatrixRain>
    with SingleTickerProviderStateMixin {
  final Random _rng = Random();
  late final Ticker _ticker;
  final ValueNotifier<int> _frame = ValueNotifier<int>(0);
  final Map<int, TextPainter> _cache = <int, TextPainter>{};

  List<_Drop> _drops = <_Drop>[];
  Size _size = Size.zero;
  int _rows = 0;
  Duration _last = Duration.zero;

  static const List<Color> _levels = [
    Color(0xFFD8FFE0),
    Color(0xFF00FF41),
    Color(0xFF00D636),
    Color(0xFF00A828),
    Color(0xFF007A1C),
    Color(0xFF004D12),
  ];

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick)..start();
  }

  @override
  void dispose() {
    _ticker.dispose();
    _frame.dispose();
    super.dispose();
  }

  _Drop _newDrop({bool initial = false}) {
    final len = 8 + _rng.nextInt(20);
    final y = initial
        ? -_rng.nextDouble() * (_rows + len)
        : -_rng.nextDouble() * 10;
    return _Drop(
      y,
      6 + _rng.nextDouble() * 14,
      len,
      List<int>.generate(48, (_) => _rng.nextInt(_glyphs.length)),
    );
  }

  void _init(Size size) {
    final fs = widget.fontSize;
    final cell = fs * 0.8;
    _rows = (size.height / fs).ceil();
    final cols = (size.width / cell).ceil();
    _cache.clear();
    _drops = List<_Drop>.generate(cols, (_) => _newDrop(initial: true));
  }

  void _onTick(Duration now) {
    final dt = ((now - _last).inMicroseconds / 1e6).clamp(0.0, 0.05).toDouble();
    _last = now;
    for (var i = 0; i < _drops.length; i++) {
      final d = _drops[i];
      d.y += d.speed * dt * widget.speed;
      if (_rng.nextInt(6) == 0) {
        d.chars[_rng.nextInt(d.chars.length)] = _rng.nextInt(_glyphs.length);
      }
      if (d.y - d.length > _rows) {
        _drops[i] = _newDrop();
      }
    }
    _frame.value++;
  }

  TextPainter _painterFor(int glyph, int level) {
    return _cache.putIfAbsent(glyph * 8 + level, () {
      final tp = TextPainter(
        text: TextSpan(
          text: _glyphs[glyph],
          style: TextStyle(
            color: _levels[level],
            fontSize: widget.fontSize,
            fontFamily: MX.mono,
            height: 1.0,
            shadows: level <= 1
                ? const [Shadow(color: MX.green, blurRadius: 8)]
                : null,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      return tp;
    });
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, cons) {
      final size = Size(cons.maxWidth, cons.maxHeight);
      if (size != _size && size.isFinite) {
        _size = size;
        _init(size);
      }
      return Opacity(
        opacity: widget.opacity,
        child: CustomPaint(
          size: size,
          painter: _RainPainter(this, _frame),
          isComplex: true,
        ),
      );
    });
  }
}

class _RainPainter extends CustomPainter {
  _RainPainter(this.s, Listenable repaint) : super(repaint: repaint);

  final _MatrixRainState s;

  @override
  void paint(Canvas canvas, Size size) {
    final fs = s.widget.fontSize;
    final cell = fs * 0.8;
    for (var c = 0; c < s._drops.length; c++) {
      final d = s._drops[c];
      final x = c * cell;
      final head = d.y.floor();
      for (var k = 0; k < d.length; k++) {
        final row = head - k;
        if (row < 0 || row >= s._rows) continue;
        int level;
        if (k == 0) {
          level = 0;
        } else if (k < 3) {
          level = 1;
        } else {
          final fade = (((k - 3) * 4) ~/ d.length).clamp(0, 3).toInt();
          level = 2 + fade;
        }
        final glyph = d.chars[row % d.chars.length];
        s._painterFor(glyph, level).paint(canvas, Offset(x, row * fs));
      }
    }
  }

  @override
  bool shouldRepaint(covariant _RainPainter oldDelegate) => true;
}

// ===== widgets/mx_button.dart =====
/// Glowing remote-control button.
class MxButton extends StatelessWidget {
  const MxButton({
    super.key,
    required this.child,
    required this.onTap,
    this.color = MX.green,
    this.width = 64,
    this.height = 64,
    this.circle = false,
  });

  final Widget child;
  final VoidCallback onTap;
  final Color color;
  final double width;
  final double height;
  final bool circle;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(14);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        customBorder: circle ? const CircleBorder() : null,
        borderRadius: circle ? null : radius,
        splashColor: color.withOpacity(0.35),
        child: Container(
          width: width,
          height: height,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: Colors.black.withOpacity(0.6),
            shape: circle ? BoxShape.circle : BoxShape.rectangle,
            borderRadius: circle ? null : radius,
            border: Border.all(color: color.withOpacity(0.85), width: 1.3),
            boxShadow: [
              BoxShadow(color: color.withOpacity(0.25), blurRadius: 12),
            ],
          ),
          child: IconTheme(
            data: IconThemeData(color: color, size: 26),
            child: DefaultTextStyle(
              style: TextStyle(
                color: color,
                fontFamily: MX.mono,
                fontWeight: FontWeight.bold,
                fontSize: 13,
              ),
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

// ===== screens/hack_screen.dart =====
/// Full-screen "hacking" animation shown while a key is really being
/// sent to the TV. The result shown at the end is the REAL result of the
/// command: success only if the driver completed without an error.
class HackScreen extends StatefulWidget {
  const HackScreen({
    super.key,
    required this.target,
    required this.command,
    required this.action,
  });

  final String target;
  final String command;
  final Future<void> Function() action;

  @override
  State<HackScreen> createState() => _HackScreenState();
}

class _HackScreenState extends State<HackScreen>
    with SingleTickerProviderStateMixin {
  final Random _rng = Random();
  late final AnimationController _radar;
  Timer? _typer;

  final List<String> _done = <String>[];
  String _target = '';
  String _typed = '';

  bool _finished = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _radar = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    )..repeat();
    _nextLine();
    _typer = Timer.periodic(const Duration(milliseconds: 28), _tick);
    _run();
  }

  @override
  void dispose() {
    _typer?.cancel();
    _radar.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    Object? error;
    final minWait = Future<void>.delayed(const Duration(milliseconds: 2400));
    try {
      await widget.action().timeout(const Duration(seconds: 40));
    } catch (e) {
      error = e;
    }
    await minWait;
    if (!mounted) return;
    _typer?.cancel();
    String? message;
    if (error != null) {
      if (error is TvException) {
        message = error.message;
      } else if (error is TimeoutException) {
        message = 'تلویزیون جواب نداد (تایم‌اوت)';
      } else {
        message = 'خطا: $error';
      }
    }
    setState(() {
      _finished = true;
      _error = message;
    });
    if (error == null) {
      await Future<void>.delayed(const Duration(milliseconds: 1000));
      if (mounted) Navigator.of(context).pop(true);
    }
  }

  void _nextLine() {
    _target = _genLine();
    _typed = '';
  }

  void _tick(Timer t) {
    if (!mounted) return;
    setState(() {
      final n = 2 + _rng.nextInt(3);
      final end = min(_target.length, _typed.length + n);
      _typed = _target.substring(0, end);
      if (_typed.length >= _target.length) {
        _done.add(_typed);
        if (_done.length > 30) _done.removeAt(0);
        _nextLine();
      }
    });
  }

  String _hex(int digits) {
    final b = StringBuffer();
    for (var i = 0; i < digits; i++) {
      b.write(_rng.nextInt(16).toRadixString(16));
    }
    return b.toString();
  }

  String _genLine() {
    final ip = widget.target;
    final cmd = widget.command;
    final options = <String Function()>[
      () => '[+] resolving host $ip ...',
      () => 'sock = socket(AF_INET, SOCK_STREAM, 0);',
      () =>
          'for (int i = 0; i < ${_rng.nextInt(255)}; i++) buf[i] ^= 0x${_hex(2)};',
      () => '0x${_hex(8)}: mov eax, [ebp-0x${_hex(2)}]',
      () => 'handshake: SYN -> SYN/ACK -> ACK  ttl=${50 + _rng.nextInt(14)}',
      () => 'payload = encode("$cmd")  # len=${8 + _rng.nextInt(40)}',
      () => 'if (!auth_ok) { retry(${_rng.nextInt(5)}); }',
      () => 'sha256: ${_hex(32)}',
      () => 'tunnel.stage${_rng.nextInt(5)}() ... OK',
      () => 'ping $ip  time=${1 + _rng.nextInt(30)}ms',
      () => 'seq=0x${_hex(6)} ack=0x${_hex(6)} win=${_rng.nextInt(65535)}',
      () => 'inject(0x${_hex(4)}, buf, ${_rng.nextInt(512)});',
    ];
    return options[_rng.nextInt(options.length)]();
  }

  @override
  Widget build(BuildContext context) {
    final visible = _done.length > 22 ? _done.sublist(_done.length - 22) : _done;
    return PopScope(
      canPop: _finished,
      child: Scaffold(
        body: Stack(
          children: [
            const Positioned.fill(child: MatrixRain(opacity: 0.35, speed: 1.6)),
            SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.wifi, color: MX.green, size: 18),
                        const SizedBox(width: 8),
                        Text('TARGET ${widget.target}',
                            style: const TextStyle(fontWeight: FontWeight.bold)),
                        const Spacer(),
                        Text('CMD:${widget.command}',
                            style: const TextStyle(fontSize: 12)),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Center(
                      child: SizedBox(
                        width: 190,
                        height: 190,
                        child: CustomPaint(painter: _RadarPainter(_radar)),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Expanded(
                      child: Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: Colors.black.withOpacity(0.75),
                          border: Border.all(color: MX.green.withOpacity(0.5)),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: ClipRect(
                          child: SingleChildScrollView(
                            reverse: true,
                            physics: const NeverScrollableScrollPhysics(),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                for (final l in visible) _codeLine(l),
                                if (!_finished) _codeLine('$_typed█'),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    _statusArea(),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _codeLine(String s) => Text(
        s,
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.clip,
        style: const TextStyle(fontSize: 11.5, height: 1.35, color: MX.green),
      );

  Widget _statusArea() {
    if (!_finished) {
      return Center(
        child: Text(
          'TRANSMITTING PACKET ...',
          style: TextStyle(
            fontSize: 14,
            letterSpacing: 3,
            color: MX.green.withOpacity(0.9),
          ),
        ),
      );
    }
    if (_error == null) {
      return const Center(
        child: Text(
          'انجام شد ✔',
          style: TextStyle(
            fontSize: 28,
            fontWeight: FontWeight.bold,
            color: MX.green,
            shadows: [Shadow(color: MX.green, blurRadius: 20)],
          ),
        ),
      );
    }
    return Column(
      children: [
        Text(
          _error!,
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 15, color: MX.red),
        ),
        const SizedBox(height: 12),
        OutlinedButton(
          onPressed: () => Navigator.of(context).pop(false),
          style: OutlinedButton.styleFrom(
            foregroundColor: MX.red,
            side: const BorderSide(color: MX.red),
          ),
          child: const Text('بازگشت'),
        ),
      ],
    );
  }
}

class _RadarPainter extends CustomPainter {
  _RadarPainter(this.anim) : super(repaint: anim);

  final Animation<double> anim;

  // (angle in turns, radius fraction)
  static const List<List<double>> _blips = [
    [0.08, 0.55],
    [0.31, 0.8],
    [0.47, 0.35],
    [0.66, 0.7],
    [0.88, 0.5],
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = min(size.width, size.height) / 2 - 2;
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = MX.green.withOpacity(0.4);
    for (var i = 1; i <= 4; i++) {
      canvas.drawCircle(c, r * i / 4, ring);
    }
    canvas.drawLine(Offset(c.dx - r, c.dy), Offset(c.dx + r, c.dy), ring);
    canvas.drawLine(Offset(c.dx, c.dy - r), Offset(c.dx, c.dy + r), ring);

    final angle = anim.value * 2 * pi;
    final rect = Rect.fromCircle(center: c, radius: r);
    final sweep = Paint()
      ..shader = SweepGradient(
        colors: [Colors.transparent, MX.green.withOpacity(0.55)],
        stops: const [0.75, 1.0],
        transform: GradientRotation(angle),
      ).createShader(rect);
    canvas.drawCircle(c, r, sweep);
    canvas.drawLine(
      c,
      c + Offset(cos(angle), sin(angle)) * r,
      Paint()
        ..color = MX.green
        ..strokeWidth = 2,
    );

    for (final b in _blips) {
      final a = b[0] * 2 * pi;
      var diff = (angle - a) % (2 * pi);
      if (diff < 0) diff += 2 * pi;
      final alpha = (1 - diff / (2 * pi)).clamp(0.1, 1.0).toDouble();
      canvas.drawCircle(
        c + Offset(cos(a), sin(a)) * (r * b[1]),
        4,
        Paint()..color = MX.green.withOpacity(alpha),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _RadarPainter old) => true;
}

// ===== screens/remote_screen.dart =====
class RemoteScreen extends StatefulWidget {
  const RemoteScreen({super.key, required this.brand, required this.driver});

  final TvBrand brand;
  final TvDriver driver;

  @override
  State<RemoteScreen> createState() => _RemoteScreenState();
}

class _RemoteScreenState extends State<RemoteScreen> {
  bool _busy = false;

  @override
  void dispose() {
    widget.driver.dispose();
    super.dispose();
  }

  Future<void> _press(TvKey key) async {
    if (_busy) return;
    _busy = true;
    HapticFeedback.mediumImpact();
    await Navigator.of(context).push<bool>(PageRouteBuilder<bool>(
      opaque: true,
      transitionDuration: const Duration(milliseconds: 250),
      pageBuilder: (context, anim, secondary) => HackScreen(
        target: widget.driver.ip,
        command: key.code,
        action: () => widget.driver.send(key),
      ),
      transitionsBuilder: (context, anim, secondary, child) =>
          FadeTransition(opacity: anim, child: child),
    ));
    _busy = false;
  }

  Widget _icon(IconData icon, TvKey key, {Color color = MX.green, bool circle = false, double size = 64}) {
    return MxButton(
      onTap: () => _press(key),
      color: color,
      width: size,
      height: size,
      circle: circle,
      child: Icon(icon),
    );
  }

  Widget _text(String label, TvKey key, {double width = 96}) {
    return MxButton(
      onTap: () => _press(key),
      width: width,
      height: 52,
      child: Text(label),
    );
  }

  Widget _rocker(String label, IconData plus, IconData minus, TvKey up, TvKey down) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _icon(plus, up),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Text(label,
              style: const TextStyle(fontWeight: FontWeight.bold, letterSpacing: 2)),
        ),
        _icon(minus, down),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Stack(
        children: [
          const Positioned.fill(child: MatrixRain(opacity: 0.18, speed: 0.6)),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
              child: Column(
                children: [
                  Row(
                    children: [
                      IconButton(
                        icon: const Icon(Icons.arrow_back, color: MX.green),
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(widget.brand.name,
                                style: const TextStyle(
                                    fontSize: 18, fontWeight: FontWeight.bold)),
                            Text(widget.driver.ip,
                                style: TextStyle(
                                    fontSize: 12,
                                    color: MX.green.withOpacity(0.7))),
                          ],
                        ),
                      ),
                      const Icon(Icons.circle, color: MX.green, size: 12),
                      const SizedBox(width: 6),
                      const Text('LINKED', style: TextStyle(fontSize: 12)),
                    ],
                  ),
                  const Spacer(),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      _icon(Icons.power_settings_new, TvKey.power, color: MX.red),
                      _icon(Icons.input, TvKey.source),
                      _icon(Icons.volume_off, TvKey.mute),
                    ],
                  ),
                  const Spacer(),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      _rocker('VOL', Icons.add, Icons.remove, TvKey.volUp, TvKey.volDown),
                      _dpad(),
                      _rocker('CH', Icons.keyboard_arrow_up, Icons.keyboard_arrow_down,
                          TvKey.chUp, TvKey.chDown),
                    ],
                  ),
                  const Spacer(),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      _text('BACK', TvKey.back, width: 90),
                      _text('HOME', TvKey.home, width: 90),
                      _text('MENU', TvKey.menu, width: 90),
                    ],
                  ),
                  const Spacer(),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _dpad() {
    const s = 56.0;
    const gap = SizedBox(width: s, height: s);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(mainAxisSize: MainAxisSize.min, children: [
          gap,
          _icon(Icons.keyboard_arrow_up, TvKey.up, size: s),
          gap,
        ]),
        Row(mainAxisSize: MainAxisSize.min, children: [
          _icon(Icons.keyboard_arrow_left, TvKey.left, size: s),
          MxButton(
            onTap: () => _press(TvKey.ok),
            width: s,
            height: s,
            circle: true,
            child: const Text('OK'),
          ),
          _icon(Icons.keyboard_arrow_right, TvKey.right, size: s),
        ]),
        Row(mainAxisSize: MainAxisSize.min, children: [
          gap,
          _icon(Icons.keyboard_arrow_down, TvKey.down, size: s),
          gap,
        ]),
      ],
    );
  }
}

// ===== screens/select_tv_screen.dart =====
class SelectTvScreen extends StatefulWidget {
  const SelectTvScreen({super.key});

  @override
  State<SelectTvScreen> createState() => _SelectTvScreenState();
}

class _SelectTvScreenState extends State<SelectTvScreen> {
  final TextEditingController _ipCtrl = TextEditingController();
  final Discovery _discovery = Discovery();
  SharedPreferences? _prefs;
  StreamSubscription<FoundTv>? _sub;

  TvBrand _brand = kBrands.first;
  final List<FoundTv> _found = <FoundTv>[];
  bool _scanning = false;
  bool _connecting = false;
  double _progress = 0;
  String? _myIp;
  String? _status;
  bool _statusIsError = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    _prefs = prefs;
    final ip = prefs.getString('last_ip');
    final id = prefs.getString('last_brand');
    if (!mounted) return;
    setState(() {
      if (ip != null) _ipCtrl.text = ip;
      for (final b in kBrands) {
        if (b.id == id) _brand = b;
      }
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    _ipCtrl.dispose();
    super.dispose();
  }

  bool _validIp(String s) {
    final m = RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$').firstMatch(s);
    if (m == null) return false;
    for (var i = 1; i <= 4; i++) {
      if (int.parse(m.group(i)!) > 255) return false;
    }
    return true;
  }

  void _setStatus(String? text, {bool error = false}) {
    setState(() {
      _status = text;
      _statusIsError = error;
    });
  }

  Future<void> _startScan() async {
    if (_scanning || _connecting) return;
    FocusScope.of(context).unfocus();
    final my = await _discovery.localIp();
    if (!mounted) return;
    if (my == null) {
      _setStatus(
          'به وای‌فای وصل نیستی. گوشی رو به همون وای‌فایی وصل کن که تلویزیون بهش وصله.',
          error: true);
      return;
    }
    setState(() {
      _scanning = true;
      _progress = 0;
      _found.clear();
      _myIp = my;
      _status = null;
    });
    _sub = _discovery.scan(my, onProgress: (p) {
      if (mounted) setState(() => _progress = p);
    }).listen(
      (tv) {
        if (mounted) setState(() => _found.add(tv));
      },
      onDone: () {
        if (!mounted) return;
        setState(() {
          _scanning = false;
          if (_found.isEmpty) {
            _status =
                'تلویزیونی پیدا نشد. مطمئن شو تلویزیون روشنه و روی همین وای‌فایه، یا IP رو دستی بزن.';
            _statusIsError = true;
          }
        });
      },
    );
  }

  void _stopScan() {
    _sub?.cancel();
    setState(() => _scanning = false);
  }

  void _pickFound(FoundTv tv) {
    var brand = _brand;
    final g = tv.guess;
    if (g != null && g != _brand.protocol) {
      brand = kBrands.firstWhere((b) => b.protocol == g);
      setState(() => _brand = brand);
    }
    _ipCtrl.text = tv.ip;
    _connect(brand, tv.ip);
  }

  Future<void> _connect(TvBrand brand, String ip) async {
    if (_connecting) return;
    FocusScope.of(context).unfocus();
    if (!_validIp(ip)) {
      _setStatus('IP معتبر نیست. مثال: 192.168.1.20', error: true);
      return;
    }
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _connecting = true;
      _statusIsError = false;
      _status = brand.protocol == TvProtocol.samsung
          ? 'در حال اتصال به $ip ... اگه تلویزیون پرسید، Allow رو بزن'
          : 'در حال اتصال به $ip ...';
    });

    final driver = createDriver(brand, ip, prefs);
    try {
      await driver.connect();
    } catch (e) {
      await driver.dispose();
      if (!mounted) return;
      setState(() {
        _connecting = false;
        _statusIsError = true;
        _status = e is TvException ? e.message : 'اتصال ناموفق: $e';
      });
      return;
    }

    await prefs.setString('last_ip', ip);
    await prefs.setString('last_brand', brand.id);
    if (!mounted) {
      await driver.dispose();
      return;
    }
    setState(() {
      _connecting = false;
      _status = null;
    });
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => RemoteScreen(brand: brand, driver: driver),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Stack(
        children: [
          const Positioned.fill(child: MatrixRain(opacity: 0.22, speed: 0.7)),
          SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 28),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'TV//MATRIX',
                    style: TextStyle(
                      fontSize: 26,
                      fontWeight: FontWeight.bold,
                      letterSpacing: 4,
                      shadows: [Shadow(color: MX.green, blurRadius: 14)],
                    ),
                  ),
                  const SizedBox(height: 22),
                  _title('01 // SELECT MODEL'),
                  for (final b in kBrands) _brandTile(b),
                  const SizedBox(height: 22),
                  _title('02 // MANUAL IP'),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _ipCtrl,
                          keyboardType: TextInputType.number,
                          style: const TextStyle(color: MX.green, fontSize: 17),
                          cursorColor: MX.green,
                          decoration: const InputDecoration(
                            hintText: '192.168.1.20',
                            isDense: true,
                            contentPadding: EdgeInsets.symmetric(
                                horizontal: 14, vertical: 14),
                          ),
                          onSubmitted: (v) => _connect(_brand, v.trim()),
                        ),
                      ),
                      const SizedBox(width: 10),
                      _actionButton(
                        'CONNECT',
                        _connecting ? null : () => _connect(_brand, _ipCtrl.text.trim()),
                      ),
                    ],
                  ),
                  const SizedBox(height: 22),
                  _title('03 // AUTO SCAN'),
                  SizedBox(
                    width: double.infinity,
                    child: _actionButton(
                      _scanning ? 'STOP SCAN' : 'SCAN WIFI FOR TV',
                      _connecting ? null : (_scanning ? _stopScan : _startScan),
                      height: 50,
                    ),
                  ),
                  if (_scanning || _found.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    if (_myIp != null)
                      Text('my ip: $_myIp   subnet: ${_myIp!.substring(0, _myIp!.lastIndexOf('.'))}.0/24',
                          style: TextStyle(
                              fontSize: 11, color: MX.green.withOpacity(0.7))),
                    if (_scanning) ...[
                      const SizedBox(height: 6),
                      LinearProgressIndicator(
                        value: _progress,
                        minHeight: 3,
                        backgroundColor: MX.dark,
                        color: MX.green,
                      ),
                      const SizedBox(height: 4),
                      Text('SCANNING ... ${(_progress * 100).toInt()}%',
                          style: const TextStyle(fontSize: 12)),
                    ],
                    const SizedBox(height: 8),
                    for (final tv in _found) _foundTile(tv),
                  ],
                  if (_status != null) ...[
                    const SizedBox(height: 16),
                    Text(
                      _status!,
                      style: TextStyle(
                        fontSize: 14,
                        color: _statusIsError ? MX.red : MX.green,
                      ),
                    ),
                  ],
                  if (_connecting) ...[
                    const SizedBox(height: 10),
                    const LinearProgressIndicator(
                      minHeight: 3,
                      backgroundColor: MX.dark,
                      color: MX.green,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _title(String t) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Text(t,
            style: TextStyle(
                fontSize: 12, letterSpacing: 3, color: MX.green.withOpacity(0.75))),
      );

  Widget _actionButton(String label, VoidCallback? onTap, {double height = 48}) {
    final enabled = onTap != null;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        splashColor: MX.green.withOpacity(0.3),
        child: Container(
          height: height,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: MX.green.withOpacity(enabled ? 0.12 : 0.04),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: MX.green.withOpacity(enabled ? 0.9 : 0.3)),
          ),
          child: Text(label,
              style: TextStyle(
                fontWeight: FontWeight.bold,
                letterSpacing: 1.5,
                color: MX.green.withOpacity(enabled ? 1 : 0.4),
              )),
        ),
      ),
    );
  }

  Widget _brandTile(TvBrand b) {
    final selected = b.id == _brand.id;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        onTap: () => setState(() => _brand = b),
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: Colors.black.withOpacity(0.65),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: selected ? MX.green : MX.green.withOpacity(0.3),
              width: selected ? 1.8 : 1,
            ),
            boxShadow: selected
                ? [BoxShadow(color: MX.green.withOpacity(0.25), blurRadius: 12)]
                : null,
          ),
          child: Row(
            children: [
              Icon(selected ? Icons.radio_button_checked : Icons.radio_button_off,
                  color: MX.green, size: 20),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(b.name,
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.bold)),
                    Text(b.subtitle,
                        style: TextStyle(
                            fontSize: 12, color: MX.green.withOpacity(0.65))),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _foundTile(FoundTv tv) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        onTap: _connecting ? null : () => _pickFound(tv),
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Colors.black.withOpacity(0.7),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: MX.green.withOpacity(0.8)),
          ),
          child: Row(
            children: [
              const Icon(Icons.tv, color: MX.green),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(tv.ip,
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.bold)),
                    Text(
                      '${tv.name ?? tv.protocolLabel}  |  ports: ${tv.portsLabel}',
                      style: TextStyle(
                          fontSize: 12, color: MX.green.withOpacity(0.7)),
                    ),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right, color: MX.green),
            ],
          ),
        ),
      ),
    );
  }
}

// ===== screens/splash_screen.dart =====
class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen>
    with SingleTickerProviderStateMixin {
  static const List<String> _boot = [
    '> booting matrix kernel ...',
    '> loading wifi modules ........ OK',
    '> arming network scanner ...... OK',
    '> encrypting channel .......... OK',
    '> ACCESS GRANTED',
  ];

  late final AnimationController _progress;
  final List<String> _lines = <String>[];
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _progress = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 4200),
    )..forward().whenComplete(_go);

    _timer = Timer.periodic(const Duration(milliseconds: 800), (t) {
      if (_lines.length >= _boot.length) {
        t.cancel();
        return;
      }
      if (mounted) setState(() => _lines.add(_boot[_lines.length]));
    });
  }

  void _go() {
    if (!mounted) return;
    Navigator.of(context).pushReplacement(PageRouteBuilder<void>(
      transitionDuration: const Duration(milliseconds: 700),
      pageBuilder: (context, anim, secondary) => const SelectTvScreen(),
      transitionsBuilder: (context, anim, secondary, child) =>
          FadeTransition(opacity: anim, child: child),
    ));
  }

  @override
  void dispose() {
    _timer?.cancel();
    _progress.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Stack(
        children: [
          const Positioned.fill(child: MatrixRain()),
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  radius: 0.85,
                  colors: [
                    Colors.black.withOpacity(0.88),
                    Colors.black.withOpacity(0.15),
                  ],
                ),
              ),
            ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 28),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Spacer(flex: 3),
                  const Center(
                    child: Text(
                      'TV//MATRIX',
                      style: TextStyle(
                        fontSize: 40,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 6,
                        color: MX.green,
                        shadows: [
                          Shadow(color: MX.green, blurRadius: 18),
                          Shadow(color: MX.green, blurRadius: 40),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Center(
                    child: Text(
                      'UNIVERSAL REMOTE PROTOCOL',
                      style: TextStyle(
                        fontSize: 12,
                        letterSpacing: 4,
                        color: MX.green.withOpacity(0.7),
                      ),
                    ),
                  ),
                  const Spacer(flex: 3),
                  for (final l in _lines)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Text(
                        l,
                        style: const TextStyle(fontSize: 13, color: MX.green),
                      ),
                    ),
                  const SizedBox(height: 14),
                  AnimatedBuilder(
                    animation: _progress,
                    builder: (context, _) {
                      final v = _progress.value;
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          LinearProgressIndicator(
                            value: v,
                            minHeight: 4,
                            backgroundColor: MX.dark,
                            color: MX.green,
                          ),
                          const SizedBox(height: 6),
                          Text('${(v * 100).toInt()}%',
                              style: const TextStyle(fontSize: 12)),
                        ],
                      );
                    },
                  ),
                  const SizedBox(height: 28),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ===== main.dart =====
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    systemNavigationBarColor: Colors.black,
    statusBarIconBrightness: Brightness.light,
  ));
  runApp(const MatrixRemoteApp());
}

class MatrixRemoteApp extends StatelessWidget {
  const MatrixRemoteApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'TV Matrix',
      debugShowCheckedModeBanner: false,
      theme: buildTheme(),
      home: const SplashScreen(),
    );
  }
}
