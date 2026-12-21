import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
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

// ===== services/net_util.dart =====
/// Network helpers. All sockets are bound to the phone's WiFi address when
/// the target is on the same subnet. This stops Android from sending the
/// traffic over mobile data when the WiFi has no internet.
class Net {
  static List<String> localIps = <String>[];

  static bool _skipName(String n) {
    final s = n.toLowerCase();
    return s.startsWith('rmnet') ||
        s.startsWith('ccmni') ||
        s.startsWith('pdp') ||
        s.startsWith('v4-') ||
        s.startsWith('tun') ||
        s.startsWith('dummy') ||
        s.startsWith('lo');
  }

  static bool isPrivate(String ip) {
    if (ip.startsWith('192.168.') || ip.startsWith('10.')) return true;
    if (ip.startsWith('172.')) {
      final second = int.tryParse(ip.split('.')[1]) ?? 0;
      return second >= 16 && second <= 31;
    }
    return false;
  }

  /// Private IPv4 addresses of this phone (WiFi, hotspot, ...).
  static Future<List<String>> refreshLocalIps() async {
    final wlan = <String>[];
    final other = <String>[];
    try {
      final ifaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLoopback: false);
      for (final i in ifaces) {
        if (_skipName(i.name)) continue;
        for (final a in i.addresses) {
          if (!isPrivate(a.address)) continue;
          if (i.name.toLowerCase().startsWith('wlan')) {
            wlan.add(a.address);
          } else {
            other.add(a.address);
          }
        }
      }
    } catch (_) {}
    localIps = <String>[...wlan, ...other];
    return localIps;
  }

  static String? sourceFor(String target) {
    final t = target.split('.');
    if (t.length != 4) return null;
    for (final ip in localIps) {
      final p = ip.split('.');
      if (p[0] == t[0] && p[1] == t[1] && p[2] == t[2]) return ip;
    }
    return null;
  }

  static Future<Socket> connect(String ip, int port,
      {Duration timeout = const Duration(seconds: 3)}) async {
    final src = sourceFor(ip);
    if (src != null) {
      try {
        return await Socket.connect(ip, port,
            sourceAddress: src, timeout: timeout);
      } on SocketException catch (e) {
        final code = e.osError?.errorCode;
        // 99 / 22 = could not bind the source address: retry normally.
        if (code != 99 && code != 22) rethrow;
      }
    }
    return Socket.connect(ip, port, timeout: timeout);
  }

  static HttpClient httpClient() {
    final c = HttpClient();
    c.connectionFactory = (Uri uri, String? proxyHost, int? proxyPort) {
      final host = proxyHost ?? uri.host;
      final port = proxyPort ?? uri.port;
      return Socket.startConnect(host, port, sourceAddress: sourceFor(host));
    };
    return c;
  }
}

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
      return AndroidTvDriver(ip, prefs);
  }
}

// ===== services/drivers/roku_driver.dart =====
/// Roku External Control Protocol (plain HTTP on port 8060).
class RokuDriver implements TvDriver {
  RokuDriver(this.ip);

  @override
  final String ip;

  final HttpClient _http = Net.httpClient();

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
    final client = Net.httpClient();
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
/// Android TV Remote protocol v2 (X.Vision and most Android TV sets).
/// Port 6467 = pairing (6 character code shown on the TV, only once),
/// port 6466 = remote control. Both use TLS with a client certificate that
/// this app creates itself the first time.
class AndroidTvDriver implements TvDriver {
  AndroidTvDriver(this.ip, this.prefs);

  @override
  final String ip;
  final SharedPreferences prefs;

  /// Set by the UI. Must return the code typed by the user (null = cancel).
  Future<String?> Function()? askCode;

  SecureSocket? _sock;
  bool _alive = false;

  static const Map<TvKey, int> _codes = {
    TvKey.power: 26,
    TvKey.mute: 164,
    TvKey.volUp: 24,
    TvKey.volDown: 25,
    TvKey.chUp: 166,
    TvKey.chDown: 167,
    TvKey.up: 19,
    TvKey.down: 20,
    TvKey.left: 21,
    TvKey.right: 22,
    TvKey.ok: 23,
    TvKey.back: 4,
    TvKey.home: 3,
    TvKey.source: 178,
    TvKey.menu: 82,
  };

  // ------------------------------------------------------------ connection

  Future<SecurityContext> _context() async {
    var cert = prefs.getString('atv_cert');
    var key = prefs.getString('atv_key');
    if (cert == null || key == null) {
      final m = await Isolate.run(_makeCertSync);
      cert = m['cert']!;
      key = m['key']!;
      await prefs.setString('atv_cert', cert);
      await prefs.setString('atv_key', key);
    }
    final ctx = SecurityContext(withTrustedRoots: false);
    ctx.useCertificateChainBytes(utf8.encode(cert));
    ctx.usePrivateKeyBytes(utf8.encode(key));
    return ctx;
  }

  Future<SecureSocket> _tls(int port, SecurityContext ctx) async {
    final raw = await Net.connect(ip, port, timeout: const Duration(seconds: 6));
    return SecureSocket.secure(raw,
        context: ctx, onBadCertificate: (X509Certificate c) => true);
  }

  @override
  Future<void> connect() async {
    await dispose();
    try {
      final p = await Net.connect(ip, 6466, timeout: const Duration(seconds: 4));
      p.destroy();
    } on SocketException {
      throw TvException(
          'پورت 6466 بسته است. این تلویزیون پروتکل Android TV Remote ندارد. '
          'دکمه ANALYZE TV رو بزن و نتیجه رو برای من بفرست.');
    }
    try {
      await _open();
    } catch (_) {
      // not paired yet (or pairing expired)
      await _pair();
      await _open();
    }
  }

  Future<void> _open() async {
    final ctx = await _context();
    final s = await _tls(6466, ctx).timeout(const Duration(seconds: 10));
    final r = _Reader(s);
    final dev = <int>[
      ..._pbStr(1, 'tvmatrix'),
      ..._pbStr(2, 'tvmatrix'),
      ..._pbVarint(3, 1),
      ..._pbStr(4, '1'),
      ..._pbStr(5, 'tvmatrix.remote'),
      ..._pbStr(6, '1.0.0'),
    ];
    var configured = false;
    var active = false;
    final end = DateTime.now().add(const Duration(seconds: 8));
    try {
      while (DateTime.now().isBefore(end) && !(configured && active)) {
        final f = _pbParse(await r.readMsg(const Duration(seconds: 6)));
        if (f.containsKey(1)) {
          _write(s, _pbBytes(1, [..._pbVarint(1, 622), ..._pbBytes(2, dev)]));
          configured = true;
        }
        if (f.containsKey(2)) {
          _write(s, _pbBytes(2, _pbVarint(1, 622)));
          active = true;
        }
        if (f.containsKey(8)) _pong(s, f[8]!.first);
      }
    } catch (e) {
      s.destroy();
      rethrow;
    }
    if (!configured) {
      s.destroy();
      throw TvException('تلویزیون هندشیک رو کامل نکرد');
    }
    _sock = s;
    _alive = true;
    unawaited(_listen(r, s));
  }

  void _pong(SecureSocket s, Object ping) {
    final inner = _pbParse(ping as List<int>);
    final val = (inner[1]?.first as int?) ?? 0;
    _write(s, _pbBytes(9, _pbVarint(1, val)));
  }

  Future<void> _listen(_Reader r, SecureSocket s) async {
    try {
      while (true) {
        final f = _pbParse(await r.readMsg(const Duration(days: 1)));
        if (f.containsKey(8)) _pong(s, f[8]!.first);
      }
    } catch (_) {
      _alive = false;
    }
  }

  void _write(SecureSocket s, List<int> body) {
    s.add(<int>[..._varint(body.length), ...body]);
  }

  // ---------------------------------------------------------------- pairing

  Future<void> _pair() async {
    final ask = askCode;
    if (ask == null) throw TvException('جفت‌سازی لازم است');
    final ctx = await _context();
    final s = await _tls(6467, ctx).timeout(const Duration(seconds: 10));
    final r = _Reader(s);
    try {
      final serverDer = s.peerCertificate?.der;
      if (serverDer == null) throw TvException('گواهی تلویزیون خوانده نشد');

      List<int> msg(int field, List<int> body) =>
          [..._pbVarint(1, 2), ..._pbVarint(2, 200), ..._pbBytes(field, body)];

      Future<void> expect(int field) async {
        final f = _pbParse(await r.readMsg(const Duration(seconds: 15)));
        final status = (f[2]?.first as int?) ?? 200;
        if (status != 200) throw TvException('تلویزیون جفت‌سازی رو رد کرد ($status)');
        if (!f.containsKey(field)) throw TvException('پاسخ غیرمنتظره در جفت‌سازی');
      }

      _write(s, msg(10, [..._pbStr(1, 'androidtv-remote'), ..._pbStr(2, 'tvmatrix')]));
      await expect(11);
      final enc = <int>[..._pbVarint(1, 3), ..._pbVarint(2, 6)];
      _write(s, msg(20, [..._pbBytes(1, enc), ..._pbBytes(2, enc), ..._pbVarint(3, 1)]));
      await expect(20);
      _write(s, msg(30, [..._pbBytes(1, enc), ..._pbVarint(2, 1)]));
      await expect(31);

      String code;
      while (true) {
        final typed = await ask();
        if (typed == null) throw TvException('جفت‌سازی لغو شد');
        code = typed.trim().toUpperCase();
        if (RegExp(r'^[0-9A-F]{6}$').hasMatch(code)) break;
      }
      final clientDer = _pemToDer(prefs.getString('atv_cert')!);
      final secret = _pairingSecret(clientDer, serverDer, code);
      _write(s, msg(40, _pbBytes(1, secret)));
      await expect(41);
    } finally {
      s.destroy();
    }
  }

  // ------------------------------------------------------------------- keys

  @override
  Future<void> send(TvKey key) async {
    final code = _codes[key];
    if (code == null) throw TvException('این دکمه پشتیبانی نمی‌شود');
    if (_sock == null || !_alive) await connect();
    try {
      _write(_sock!, _pbBytes(10, [..._pbVarint(1, code), ..._pbVarint(2, 3)]));
      await _sock!.flush();
    } catch (e) {
      _alive = false;
      throw TvException('ارتباط با تلویزیون قطع شد');
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));
    if (!_alive) throw TvException('تلویزیون بعد از ارسال دستور ارتباط رو بست');
  }

  @override
  Future<void> dispose() async {
    _alive = false;
    _sock?.destroy();
    _sock = null;
  }
}

// ======================================================= buffered TLS reader

class _Reader {
  _Reader(Stream<Uint8List> stream) {
    stream.listen(
      (d) {
        _buf.addAll(d);
        _wake();
      },
      onDone: () {
        closed = true;
        _wake();
      },
      onError: (Object _) {
        closed = true;
        _wake();
      },
      cancelOnError: true,
    );
  }

  final List<int> _buf = <int>[];
  Completer<void>? _waiter;
  bool closed = false;

  void _wake() {
    final w = _waiter;
    _waiter = null;
    if (w != null && !w.isCompleted) w.complete();
  }

  Future<List<int>> readExact(int n, Duration timeout) async {
    final end = DateTime.now().add(timeout);
    while (_buf.length < n) {
      if (closed) throw TvException('تلویزیون اتصال رو بست');
      final left = end.difference(DateTime.now());
      if (left.isNegative) throw TimeoutException('read');
      final c = Completer<void>();
      _waiter = c;
      await c.future.timeout(left, onTimeout: () {});
    }
    final out = _buf.sublist(0, n);
    _buf.removeRange(0, n);
    return out;
  }

  Future<List<int>> readMsg(Duration timeout) async {
    var shift = 0;
    var len = 0;
    while (true) {
      final b = (await readExact(1, timeout))[0];
      len |= (b & 0x7F) << shift;
      if ((b & 0x80) == 0) break;
      shift += 7;
    }
    return readExact(len, timeout);
  }
}

// ============================================================== protobuf

List<int> _varint(int n) {
  final out = <int>[];
  while (true) {
    final b = n & 0x7F;
    n >>= 7;
    if (n != 0) {
      out.add(b | 0x80);
    } else {
      out.add(b);
      return out;
    }
  }
}

List<int> _pbVarint(int num, int val) => [..._varint(num << 3), ..._varint(val)];

List<int> _pbBytes(int num, List<int> data) =>
    [..._varint((num << 3) | 2), ..._varint(data.length), ...data];

List<int> _pbStr(int num, String s) => _pbBytes(num, utf8.encode(s));

Map<int, List<Object>> _pbParse(List<int> buf) {
  final out = <int, List<Object>>{};
  var pos = 0;
  int readVar() {
    var shift = 0;
    var val = 0;
    while (true) {
      final b = buf[pos++];
      val |= (b & 0x7F) << shift;
      if ((b & 0x80) == 0) return val;
      shift += 7;
    }
  }

  while (pos < buf.length) {
    final tag = readVar();
    final num = tag >> 3;
    final wt = tag & 7;
    Object v;
    if (wt == 0) {
      v = readVar();
    } else if (wt == 2) {
      final len = readVar();
      v = buf.sublist(pos, pos + len);
      pos += len;
    } else if (wt == 1) {
      v = buf.sublist(pos, pos + 8);
      pos += 8;
    } else if (wt == 5) {
      v = buf.sublist(pos, pos + 4);
      pos += 4;
    } else {
      throw TvException('پیام نامعتبر از تلویزیون');
    }
    (out[num] ??= <Object>[]).add(v);
  }
  return out;
}

// ================================================================ RSA / DER

class _Rsa {
  _Rsa(this.n, this.e);
  final BigInt n;
  final BigInt e;
}

BigInt _bytesToBig(List<int> b) {
  if (b.isEmpty) return BigInt.zero;
  final sb = StringBuffer();
  for (final x in b) {
    sb.write(x.toRadixString(16).padLeft(2, '0'));
  }
  return BigInt.parse(sb.toString(), radix: 16);
}

List<int> _bigBytes(BigInt n, [int? len]) {
  var hex = n.toRadixString(16);
  if (hex.length.isOdd) hex = '0$hex';
  final out = <int>[
    for (var i = 0; i < hex.length; i += 2)
      int.parse(hex.substring(i, i + 2), radix: 16),
  ];
  if (len != null && out.length < len) {
    return <int>[...List<int>.filled(len - out.length, 0), ...out];
  }
  return out;
}

List<int> _hexBytes(String hex) => <int>[
      for (var i = 0; i < hex.length; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16),
    ];

String _hexEven(BigInt v) {
  final h = v.toRadixString(16);
  return h.length.isOdd ? '0$h' : h;
}

/// Returns [tag, contentStart, contentEnd].
List<int> _readDer(List<int> b, int pos) {
  final tag = b[pos];
  var len = b[pos + 1];
  var p = pos + 2;
  if ((len & 0x80) != 0) {
    final n = len & 0x7F;
    len = 0;
    for (var i = 0; i < n; i++) {
      len = (len << 8) | b[p + i];
    }
    p += n;
  }
  return [tag, p, p + len];
}

int _indexOfSeq(List<int> hay, List<int> needle) {
  for (var i = 0; i <= hay.length - needle.length; i++) {
    var ok = true;
    for (var j = 0; j < needle.length; j++) {
      if (hay[i + j] != needle[j]) {
        ok = false;
        break;
      }
    }
    if (ok) return i;
  }
  return -1;
}

_Rsa _rsaNumbers(List<int> der) {
  final oid = _hexBytes('2a864886f70d010101');
  final i = _indexOfSeq(der, oid);
  if (i < 0) throw TvException('گواهی RSA پیدا نشد');
  final j = der.indexOf(0x03, i);
  final bit = _readDer(der, j);
  final inner = der.sublist(bit[1] + 1, bit[2]);
  final seq = _readDer(inner, 0);
  final nn = _readDer(inner, seq[1]);
  final ee = _readDer(inner, nn[2]);
  return _Rsa(_bytesToBig(inner.sublist(nn[1], nn[2])),
      _bytesToBig(inner.sublist(ee[1], ee[2])));
}

List<int> _pemToDer(String pem) {
  final b64 = pem
      .split('\n')
      .where((l) => !l.startsWith('-----') && l.trim().isNotEmpty)
      .join();
  return base64.decode(b64);
}

List<int> _pairingSecret(List<int> clientDer, List<int> serverDer, String code) {
  final c = _rsaNumbers(clientDer);
  final s = _rsaNumbers(serverDer);
  final input = <int>[];
  for (final v in [c.n, c.e, s.n, s.e]) {
    input.addAll(_hexBytes(_hexEven(v)));
  }
  input.addAll(_hexBytes(code.substring(2)));
  final digest = sha256.convert(input).bytes;
  if (digest[0] != int.parse(code.substring(0, 2), radix: 16)) {
    throw TvException('کد اشتباه است. کد روی صفحه تلویزیون رو دوباره چک کن.');
  }
  return digest;
}

// ================================================ self signed certificate

final Random _rng = Random.secure();

BigInt _randBits(int bits) {
  var r = BigInt.zero;
  for (var i = 0; i < bits; i += 8) {
    r = (r << 8) | BigInt.from(_rng.nextInt(256));
  }
  return r & ((BigInt.one << bits) - BigInt.one);
}

final List<int> _smallPrimes = <int>[
  for (var p = 3; p < 2000; p++)
    if (_isSmallPrime(p)) p,
];

bool _isSmallPrime(int n) {
  for (var q = 2; q * q <= n; q++) {
    if (n % q == 0) return false;
  }
  return true;
}

bool _isPrime(BigInt n) {
  if (n.isEven) return false;
  for (final p in _smallPrimes) {
    final bp = BigInt.from(p);
    if (n == bp) return true;
    if (n % bp == BigInt.zero) return false;
  }
  var d = n - BigInt.one;
  var r = 0;
  while (d.isEven) {
    d >>= 1;
    r++;
  }
  final nm1 = n - BigInt.one;
  for (var i = 0; i < 20; i++) {
    final a = (_randBits(n.bitLength - 1) % (n - BigInt.from(3))) + BigInt.two;
    var x = a.modPow(d, n);
    if (x == BigInt.one || x == nm1) continue;
    var composite = true;
    for (var k = 0; k < r - 1; k++) {
      x = (x * x) % n;
      if (x == nm1) {
        composite = false;
        break;
      }
    }
    if (composite) return false;
  }
  return true;
}

BigInt _genPrime(int bits) {
  while (true) {
    final c = _randBits(bits) |
        (BigInt.one << (bits - 1)) |
        (BigInt.one << (bits - 2)) |
        BigInt.one;
    if (_isPrime(c)) return c;
  }
}

List<int> _dlen(int n) {
  if (n < 128) return [n];
  final b = <int>[];
  var x = n;
  while (x > 0) {
    b.insert(0, x & 0xFF);
    x >>= 8;
  }
  return [0x80 | b.length, ...b];
}

List<int> _d(int tag, List<int> c) => [tag, ..._dlen(c.length), ...c];

List<int> _dint(BigInt n) {
  var b = _bigBytes(n);
  if ((b[0] & 0x80) != 0) b = [0, ...b];
  return _d(0x02, b);
}

String _pem(String label, List<int> der) {
  final b = base64.encode(der);
  final lines = <String>[
    for (var i = 0; i < b.length; i += 64)
      b.substring(i, min(i + 64, b.length)),
  ];
  return '-----BEGIN $label-----\n${lines.join('\n')}\n-----END $label-----\n';
}

String _utc(DateTime t) {
  final u = t.toUtc();
  String p(int v) => v.toString().padLeft(2, '0');
  return '${p(u.year % 100)}${p(u.month)}${p(u.day)}${p(u.hour)}${p(u.minute)}${p(u.second)}Z';
}

/// Runs in a background isolate (RSA key generation is slow).
Map<String, String> _makeCertSync() {
  final e = BigInt.from(65537);
  late BigInt n, d, p, q;
  while (true) {
    p = _genPrime(1024);
    q = _genPrime(1024);
    if (p == q) continue;
    final phi = (p - BigInt.one) * (q - BigInt.one);
    if (phi % e == BigInt.zero) continue;
    n = p * q;
    if (n.bitLength != 2048) continue;
    d = e.modInverse(phi);
    break;
  }
  final key = _d(0x30, [
    for (final v in <BigInt>[
      BigInt.zero,
      n,
      e,
      d,
      p,
      q,
      d % (p - BigInt.one),
      d % (q - BigInt.one),
      q.modInverse(p),
    ])
      ..._dint(v),
  ]);
  const nul = <int>[0x05, 0x00];
  final shaRsa = _d(0x30, [..._d(0x06, _hexBytes('2a864886f70d01010b')), ...nul]);
  final name = _d(0x30, _d(0x31, _d(0x30, [
    ..._d(0x06, _hexBytes('550403')),
    ..._d(0x0c, utf8.encode('tvmatrix')),
  ])));
  final now = DateTime.now();
  final validity = _d(0x30, [
    ..._d(0x17, utf8.encode(_utc(now.subtract(const Duration(days: 1))))),
    ..._d(0x17, utf8.encode(_utc(now.add(const Duration(days: 3650))))),
  ]);
  final spki = _d(0x30, [
    ..._d(0x30, [..._d(0x06, _hexBytes('2a864886f70d010101')), ...nul]),
    ..._d(0x03, [0x00, ..._d(0x30, [..._dint(n), ..._dint(e)])]),
  ]);
  final serial = _dint(_randBits(63) + BigInt.one);
  final tbs = _d(0x30, [
    ..._hexBytes('a003020102'),
    ...serial,
    ...shaRsa,
    ...name,
    ...validity,
    ...name,
    ...spki,
  ]);
  final digestInfo = _d(0x30, [
    ..._d(0x30, [..._d(0x06, _hexBytes('608648016503040201')), ...nul]),
    ..._d(0x04, sha256.convert(tbs).bytes),
  ]);
  const k = 256;
  final em = <int>[
    0x00,
    0x01,
    ...List<int>.filled(k - digestInfo.length - 3, 0xFF),
    0x00,
    ...digestInfo,
  ];
  final sig = _bigBytes(_bytesToBig(em).modPow(d, n), k);
  final cert = _d(0x30, [...tbs, ...shaRsa, ..._d(0x03, [0x00, ...sig])]);
  return {
    'cert': _pem('CERTIFICATE', cert),
    'key': _pem('RSA PRIVATE KEY', key),
  };
}

// ===== services/discovery.dart =====
class FoundTv {
  FoundTv(this.ip);

  final String ip;
  final Set<int> ports = <int>{};
  final Set<String> hints = <String>{};
  String? name;

  bool get _androidHint =>
      hints.any((h) => h.toLowerCase().contains('androidtvremote'));

  /// Best guess of the protocol from the open ports.
  TvProtocol? get guess {
    if (ports.contains(8060)) return TvProtocol.roku;
    if (ports.contains(8002) || ports.contains(8001)) return TvProtocol.samsung;
    if (ports.contains(6466) || ports.contains(6467) || _androidHint) {
      return TvProtocol.androidTv;
    }
    return null;
  }

  bool get looksLikeTv =>
      guess != null ||
      ports.contains(8008) ||
      ports.contains(8009) ||
      ports.contains(3000) ||
      ports.contains(3001) ||
      ports.contains(55000) ||
      hints.any((h) {
        final l = h.toLowerCase();
        return l.contains('googlecast') || l.contains('tv');
      });

  int get score =>
      (guess != null ? 100 : 0) + (looksLikeTv ? 50 : 0) + ports.length;

  String get protocolLabel {
    switch (guess) {
      case TvProtocol.roku:
        return 'Roku';
      case TvProtocol.samsung:
        return 'Samsung';
      case TvProtocol.androidTv:
        return 'Android TV';
      case null:
        return looksLikeTv ? 'TV?' : 'Device';
    }
  }

  String get portsLabel {
    if (ports.isEmpty) return '-';
    final list = ports.toList()..sort();
    return list.join(', ');
  }
}

/// Finds devices on the local network. Uses mDNS + SSDP (multicast) and a
/// TCP sweep of the subnet. A refused connection also proves a host is
/// alive, so TVs are found even when none of the probed ports is open.
class Discovery {
  static const List<int> keyPorts = [8008, 6466, 8009, 80, 8060, 8001, 5555];
  static const List<int> deepPorts = [
    443, 8002, 6467, 3000, 3001, 55000, 7000, 9000, 9080, 1925, 8080, 8443,
    7676, 10001, 5000, 22, 23, 8000, 8888, 49152, 52235, 2020, 4000, 4001,
  ];
  static const List<int> retryPorts = [6466, 8008, 80, 5555];

  static const List<int> _extraPorts = [
    1900, 1925, 2020, 3000, 3001, 4000, 4001, 5000, 5353, 5555, 6000, 6466,
    6467, 7000, 7001, 7676, 8000, 8001, 8002, 8008, 8009, 8060, 8080, 8443,
    8888, 9000, 9080, 9100, 10001, 15000, 20000, 49152, 49153, 52235, 55000,
    56789, 7346, 36866, 3689,
  ];

  Future<void> _pool<T>(List<T> items, int n, Future<void> Function(T) fn,
      bool Function() stop) async {
    var i = 0;
    Future<void> worker() async {
      while (!stop() && i < items.length) {
        final it = items[i++];
        await fn(it);
      }
    }

    await Future.wait(List.generate(n, (_) => worker()));
  }

  /// 1 = port open, 2 = host alive (connection refused), 0 = no answer.
  Future<int> _probe(String ip, int port, Duration timeout) async {
    try {
      final s = await Net.connect(ip, port, timeout: timeout);
      s.destroy();
      return 1;
    } on SocketException catch (e) {
      return e.osError?.errorCode == 111 ? 2 : 0;
    } catch (_) {
      return 0;
    }
  }

  Future<void> scan({
    required void Function(List<FoundTv>) onUpdate,
    required void Function(double, String) onProgress,
    required bool Function() isCancelled,
  }) async {
    final ips = await Net.refreshLocalIps();
    final mine = ips.toSet();
    final found = <String, FoundTv>{};

    void emit() {
      final l = found.values.toList()..sort((a, b) => b.score.compareTo(a.score));
      onUpdate(l);
    }

    FoundTv entry(String ip) => found.putIfAbsent(ip, () => FoundTv(ip));

    // 1) multicast discovery
    onProgress(0.02, 'mDNS / SSDP ...');
    for (final my in ips) {
      await _multicast(my, (ip, hint) {
        if (mine.contains(ip)) return;
        entry(ip).hints.add(hint);
        emit();
      }, isCancelled);
    }

    for (final my in ips) {
      if (isCancelled()) return;
      final base = my.substring(0, my.lastIndexOf('.'));
      final hosts = <String>[
        for (var i = 1; i <= 254; i++)
          if ('$base.$i' != my) '$base.$i',
      ];
      final alive = <String>{
        ...found.keys.where((k) => k.startsWith('$base.')),
      };

      // 2) quick sweep on the main TV ports
      final pairs = <MapEntry<String, int>>[
        for (final h in hosts)
          for (final p in keyPorts) MapEntry<String, int>(h, p),
      ];
      var done = 0;
      await _pool<MapEntry<String, int>>(pairs, 160, (pair) async {
        final r = await _probe(pair.key, pair.value,
            const Duration(milliseconds: 900));
        done++;
        if (done % 40 == 0) {
          onProgress(0.1 + 0.4 * done / pairs.length, 'scanning $base.x ...');
        }
        if (r > 0) {
          alive.add(pair.key);
          final e = entry(pair.key);
          if (r == 1) e.ports.add(pair.value);
          emit();
        }
      }, isCancelled);
      if (isCancelled()) return;

      // 3) deeper look at the hosts that answered
      final deep = <MapEntry<String, int>>[
        for (final h in alive)
          for (final p in deepPorts) MapEntry<String, int>(h, p),
      ];
      onProgress(0.52, 'probing ${alive.length} devices ...');
      await _pool<MapEntry<String, int>>(deep, 120, (pair) async {
        final r = await _probe(pair.key, pair.value,
            const Duration(milliseconds: 700));
        if (r == 1) {
          entry(pair.key).ports.add(pair.value);
          emit();
        }
      }, isCancelled);
      if (isCancelled()) return;

      // 4) slow retry for weak WiFi: long timeouts on silent hosts
      final silent = hosts.where((h) => !alive.contains(h)).toList();
      final retry = <MapEntry<String, int>>[
        for (final h in silent)
          for (final p in retryPorts) MapEntry<String, int>(h, p),
      ];
      var done2 = 0;
      await _pool<MapEntry<String, int>>(retry, 160, (pair) async {
        final r = await _probe(pair.key, pair.value,
            const Duration(milliseconds: 2500));
        done2++;
        if (done2 % 40 == 0) {
          onProgress(0.6 + 0.35 * done2 / retry.length, 'weak-signal retry ...');
        }
        if (r > 0) {
          alive.add(pair.key);
          final e = entry(pair.key);
          if (r == 1) e.ports.add(pair.value);
          emit();
        }
      }, isCancelled);
    }

    // 5) names
    onProgress(0.96, 'reading names ...');
    for (final tv in found.values.toList()) {
      if (isCancelled()) return;
      await _enrich(tv);
    }
    emit();
    onProgress(1, 'done');
  }

  // ---------------------------------------------------------------- mDNS/SSDP

  Uint8List _dnsQuery(List<String> names) {
    final b = BytesBuilder();
    b.add([0, 0, 0, 0, 0, names.length, 0, 0, 0, 0, 0, 0]);
    for (final n in names) {
      for (final label in n.split('.')) {
        b.addByte(label.length);
        b.add(utf8.encode(label));
      }
      b.addByte(0);
      b.add([0, 12, 0x80, 0x01]); // PTR, class IN + unicast-response bit
    }
    return b.toBytes();
  }

  Future<void> _multicast(String myIp, void Function(String, String) onHit,
      bool Function() cancelled) async {
    RawDatagramSocket? sock;
    try {
      try {
        sock = await RawDatagramSocket.bind(InternetAddress(myIp), 0);
      } catch (_) {
        sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      }
      final s = sock;
      s.listen((RawSocketEvent ev) {
        if (ev != RawSocketEvent.read) return;
        while (true) {
          final dg = s.receive();
          if (dg == null) break;
          final text = latin1.decode(dg.data, allowInvalid: true);
          final low = text.toLowerCase();
          String hint;
          if (low.contains('androidtvremote')) {
            hint = 'mDNS: androidtvremote';
          } else if (low.contains('googlecast')) {
            hint = 'mDNS: googlecast';
          } else if (low.startsWith('http/1.1 200') || low.contains('upnp')) {
            final m = RegExp(r'server:\s*(.*)', caseSensitive: false)
                .firstMatch(text);
            hint = 'SSDP: ${(m?.group(1) ?? 'upnp').trim()}';
          } else {
            hint = 'mDNS';
          }
          onHit(dg.address.address, hint);
        }
      });

      final mdns = _dnsQuery([
        '_androidtvremote2._tcp.local',
        '_googlecast._tcp.local',
        '_services._dns-sd._udp.local',
      ]);
      final ssdp = utf8.encode('M-SEARCH * HTTP/1.1\r\n'
          'HOST: 239.255.255.250:1900\r\n'
          'MAN: "ssdp:discover"\r\n'
          'MX: 2\r\n'
          'ST: ssdp:all\r\n\r\n');

      for (var r = 0; r < 3 && !cancelled(); r++) {
        try {
          s.send(mdns, InternetAddress('224.0.0.251'), 5353);
          s.send(ssdp, InternetAddress('239.255.255.250'), 1900);
        } catch (_) {}
        await Future<void>.delayed(const Duration(milliseconds: 1100));
      }
    } catch (_) {
      // multicast not available: the TCP sweep still works
    } finally {
      sock?.close();
    }
  }

  // ------------------------------------------------------------------- names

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
    if (tv.name == null && tv.ports.contains(8008)) {
      final body = await _get('http://${tv.ip}:8008/setup/eureka_info?params=name');
      if (body != null) {
        try {
          final j = jsonDecode(body) as Map<String, dynamic>;
          tv.name = j['name']?.toString();
        } catch (_) {}
      }
    }
  }

  Future<String?> _get(String url) async {
    final c = Net.httpClient();
    c.connectionTimeout = const Duration(milliseconds: 1500);
    try {
      final req =
          await c.getUrl(Uri.parse(url)).timeout(const Duration(seconds: 2));
      final res = await req.close().timeout(const Duration(seconds: 2));
      if (res.statusCode != 200) {
        await res.drain<void>();
        return null;
      }
      return await res
          .transform(const Utf8Decoder(allowMalformed: true))
          .join()
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      return null;
    } finally {
      c.close(force: true);
    }
  }

  // ----------------------------------------------------------------- analyze

  /// Scans ports 1-1024 plus common TV ports on one IP and describes
  /// every open port (HTTP header, TLS certificate or banner).
  Future<List<String>> analyze(String ip,
      {required void Function(double) onProgress}) async {
    await Net.refreshLocalIps();
    final ports = <int>{
      for (var p = 1; p <= 1024; p++) p,
      ..._extraPorts,
    }.toList();
    final open = <int>[];
    var alive = false;
    var done = 0;
    await _pool<int>(ports, 200, (p) async {
      final r = await _probe(ip, p, const Duration(milliseconds: 1500));
      if (r == 1) open.add(p);
      if (r > 0) alive = true;
      done++;
      if (done % 30 == 0) onProgress(done / ports.length);
    }, () => false);
    open.sort();

    final out = <String>[
      'target: $ip',
      'my ips: ${Net.localIps.join(', ')}',
      'host answers: $alive',
      'open ports: ${open.isEmpty ? 'none' : open.join(', ')}',
    ];
    if (open.isEmpty) {
      out.add(alive
          ? 'The TV answers but every scanned port is closed.'
          : 'No answer at all: wrong IP, different network, or AP isolation.');
      return out;
    }
    for (final p in open) {
      out.add('$p  ${await _describe(ip, p)}');
    }
    return out;
  }

  Future<String> _describe(String ip, int port) async {
    const tlsPorts = {443, 8443, 8002, 3001};
    final http = await _httpSummary(ip, port, tlsPorts.contains(port));
    if (http != null) return http;
    final tls = await _tlsInfo(ip, port);
    if (tls != null) return tls;
    final banner = await _banner(ip, port);
    return banner == null ? 'open (no banner)' : 'banner: $banner';
  }

  Future<String?> _httpSummary(String ip, int port, bool tls) async {
    final c = Net.httpClient();
    c.badCertificateCallback = (X509Certificate x, String h, int p) => true;
    c.connectionTimeout = const Duration(seconds: 2);
    try {
      final scheme = tls ? 'https' : 'http';
      final req = await c
          .getUrl(Uri.parse('$scheme://$ip:$port/'))
          .timeout(const Duration(seconds: 3));
      final res = await req.close().timeout(const Duration(seconds: 3));
      final server = res.headers.value('server') ?? '-';
      var body = '';
      try {
        body = await res
            .transform(const Utf8Decoder(allowMalformed: true))
            .join()
            .timeout(const Duration(seconds: 2));
      } catch (_) {}
      final title = RegExp(r'<title>(.*?)</title>',
              caseSensitive: false, dotAll: true)
          .firstMatch(body)
          ?.group(1)
          ?.trim();
      final snippet = body.replaceAll(RegExp(r'\s+'), ' ').trim();
      final cut = snippet.length > 80 ? snippet.substring(0, 80) : snippet;
      return 'HTTP ${res.statusCode} server=$server title=${title ?? '-'} body=$cut';
    } catch (_) {
      return null;
    } finally {
      c.close(force: true);
    }
  }

  Future<String?> _tlsInfo(String ip, int port) async {
    try {
      final raw = await Net.connect(ip, port, timeout: const Duration(seconds: 2));
      final s = await SecureSocket.secure(raw, onBadCertificate: (_) => true)
          .timeout(const Duration(seconds: 3));
      final subject = s.peerCertificate?.subject ?? '-';
      s.destroy();
      return 'TLS service (not HTTP) cert=$subject';
    } catch (_) {
      return null;
    }
  }

  Future<String?> _banner(String ip, int port) async {
    try {
      final s = await Net.connect(ip, port, timeout: const Duration(seconds: 2));
      final data = <int>[];
      final sub = s.listen(data.addAll, onError: (Object _) {});
      await Future<void>.delayed(const Duration(milliseconds: 800));
      await sub.cancel();
      s.destroy();
      if (data.isEmpty) return null;
      return String.fromCharCodes(
          data.take(60).map((b) => (b >= 32 && b < 127) ? b : 46));
    } catch (_) {
      return null;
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

  TvBrand _brand = kBrands.first;
  final List<FoundTv> _found = <FoundTv>[];
  bool _scanning = false;
  bool _cancelScan = false;
  bool _connecting = false;
  bool _analyzing = false;
  double _progress = 0;
  String _progressLabel = '';
  String? _myIps;
  String? _status;
  bool _statusIsError = false;
  List<String> _report = <String>[];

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
    _cancelScan = true;
    _ipCtrl.dispose();
    super.dispose();
  }

  String? _ipError(String s) {
    if (s.contains(':')) return 'فقط IP رو بنویس، بدون پورت. مثال: 192.168.1.20';
    final m = RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$').firstMatch(s);
    if (m == null) return 'IP معتبر نیست. مثال: 192.168.1.20';
    for (var i = 1; i <= 4; i++) {
      if (int.parse(m.group(i)!) > 255) return 'IP معتبر نیست. مثال: 192.168.1.20';
    }
    return null;
  }

  void _setStatus(String? text, {bool error = false}) {
    setState(() {
      _status = text;
      _statusIsError = error;
    });
  }

  Future<void> _startScan() async {
    if (_scanning || _connecting || _analyzing) return;
    FocusScope.of(context).unfocus();
    final ips = await Net.refreshLocalIps();
    if (!mounted) return;
    if (ips.isEmpty) {
      _setStatus(
          'هیچ شبکه محلی‌ای پیدا نشد. گوشی رو به وای‌فای تلویزیون وصل کن، یا هات‌اسپات گوشی رو روشن کن و تلویزیون رو بهش وصل کن.',
          error: true);
      return;
    }
    setState(() {
      _scanning = true;
      _cancelScan = false;
      _progress = 0;
      _progressLabel = 'starting ...';
      _found.clear();
      _myIps = ips.join(', ');
      _status = null;
    });
    await _discovery.scan(
      onUpdate: (list) {
        if (!mounted) return;
        setState(() {
          _found
            ..clear()
            ..addAll(list);
        });
      },
      onProgress: (p, label) {
        if (!mounted) return;
        setState(() {
          _progress = p;
          _progressLabel = label;
        });
      },
      isCancelled: () => _cancelScan || !mounted,
    );
    if (!mounted) return;
    setState(() {
      _scanning = false;
      if (_found.isEmpty) {
        _status =
            'هیچ دستگاهی پیدا نشد. مطمئن شو تلویزیون روشنه و روی همین شبکه است. اگه وای‌فای اینترنت نداره، دیتای موبایل رو خاموش کن و دوباره امتحان کن. یا IP رو دستی بزن و ANALYZE TV رو بزن.';
        _statusIsError = true;
      }
    });
  }

  void _stopScan() {
    setState(() {
      _cancelScan = true;
      _scanning = false;
    });
  }

  Future<void> _analyze() async {
    if (_analyzing || _scanning || _connecting) return;
    FocusScope.of(context).unfocus();
    final ip = _ipCtrl.text.trim();
    final err = _ipError(ip);
    if (err != null) {
      _setStatus(err, error: true);
      return;
    }
    setState(() {
      _analyzing = true;
      _progress = 0;
      _progressLabel = 'analyzing $ip ...';
      _report = <String>[];
      _status = null;
    });
    final lines = await _discovery.analyze(ip, onProgress: (p) {
      if (mounted) setState(() => _progress = p);
    });
    if (!mounted) return;
    setState(() {
      _analyzing = false;
      _report = lines;
    });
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
    final err = _ipError(ip);
    if (err != null) {
      _setStatus(err, error: true);
      return;
    }
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    await Net.refreshLocalIps();
    if (!mounted) return;
    setState(() {
      _connecting = true;
      _statusIsError = false;
      _status = brand.protocol == TvProtocol.samsung
          ? 'در حال اتصال به $ip ... اگه تلویزیون پرسید، Allow رو بزن'
          : (brand.protocol == TvProtocol.androidTv
              ? 'در حال اتصال به $ip ... بار اول ساخت گواهی چند ثانیه طول می‌کشه و بعد کد روی تلویزیون میاد'
              : 'در حال اتصال به $ip ...');
    });

    final driver = createDriver(brand, ip, prefs);
    if (driver is AndroidTvDriver) driver.askCode = _askCode;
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

  Future<String?> _askCode() async {
    if (!mounted) return null;
    final ctrl = TextEditingController();
    return showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        backgroundColor: Colors.black,
        shape: RoundedRectangleBorder(
          side: const BorderSide(color: MX.green),
          borderRadius: BorderRadius.circular(12),
        ),
        title: const Text('PAIRING', style: TextStyle(letterSpacing: 3)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('کدی که الان روی صفحه تلویزیون نشان داده شد رو وارد کن (۶ حرف، فقط 0-9 و A-F)'),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              autofocus: true,
              maxLength: 6,
              textCapitalization: TextCapitalization.characters,
              style: const TextStyle(color: MX.green, fontSize: 22, letterSpacing: 4),
              decoration: const InputDecoration(hintText: 'A1B2C3'),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('CANCEL')),
          TextButton(onPressed: () => Navigator.pop(c, ctrl.text), child: const Text('OK')),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final busy = _scanning || _connecting || _analyzing;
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
                  Text('v0.3  |  android tv pairing build',
                      style: TextStyle(fontSize: 11, color: MX.green.withOpacity(0.6))),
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
                        busy ? null : () => _connect(_brand, _ipCtrl.text.trim()),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    child: _actionButton(
                      'ANALYZE TV (OPEN PORTS)',
                      busy ? null : _analyze,
                    ),
                  ),
                  if (_analyzing) _progressBar(),
                  if (_report.isNotEmpty) _reportBox(),
                  const SizedBox(height: 22),
                  _title('03 // AUTO SCAN'),
                  SizedBox(
                    width: double.infinity,
                    child: _actionButton(
                      _scanning ? 'STOP SCAN' : 'SCAN NETWORK FOR TV',
                      (_connecting || _analyzing)
                          ? null
                          : (_scanning ? _stopScan : _startScan),
                      height: 50,
                    ),
                  ),
                  if (_scanning || _found.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    if (_myIps != null)
                      Text('my ip: $_myIps',
                          style: TextStyle(
                              fontSize: 11, color: MX.green.withOpacity(0.7))),
                    if (_scanning) _progressBar(),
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

  Widget _progressBar() => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            LinearProgressIndicator(
              value: _progress,
              minHeight: 3,
              backgroundColor: MX.dark,
              color: MX.green,
            ),
            const SizedBox(height: 4),
            Text('$_progressLabel  ${(_progress * 100).toInt()}%',
                style: const TextStyle(fontSize: 12)),
          ],
        ),
      );

  Widget _reportBox() => Container(
        width: double.infinity,
        margin: const EdgeInsets.only(top: 10),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: Colors.black.withOpacity(0.75),
          border: Border.all(color: MX.green.withOpacity(0.6)),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectableText(
              _report.join('\n'),
              style: const TextStyle(fontSize: 11.5, height: 1.4),
            ),
            const SizedBox(height: 8),
            _actionButton('COPY REPORT', () {
              Clipboard.setData(ClipboardData(text: _report.join('\n')));
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('Copied')),
              );
            }, height: 40),
          ],
        ),
      );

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
    final hints = tv.hints.isEmpty ? '' : '\n${tv.hints.join(' | ')}';
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        onTap: _connecting
            ? null
            : () {
                _ipCtrl.text = tv.ip;
                _pickFound(tv);
              },
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Colors.black.withOpacity(0.7),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: MX.green.withOpacity(tv.looksLikeTv ? 0.95 : 0.35),
              width: tv.looksLikeTv ? 1.6 : 1,
            ),
          ),
          child: Row(
            children: [
              Icon(tv.looksLikeTv ? Icons.tv : Icons.devices_other,
                  color: MX.green),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(tv.ip,
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.bold)),
                    Text(
                      '${tv.name ?? tv.protocolLabel}  |  ports: ${tv.portsLabel}$hints',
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
