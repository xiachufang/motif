import 'package:flutter_test/flutter_test.dart';
import 'package:motif/motif/models/motif_proto.dart';

void main() {
  test('explicit session features opt in independently', () {
    for (var mask = 0; mask < 8; mask++) {
      final ping = PingInfo.fromJson({
        'service': 'motif-server',
        'capabilities': [
          'session_features_v1',
          'future_v1',
          if (mask & 1 != 0) 'terminal_v1',
          if (mask & 2 != 0) 'codex_v1',
          if (mask & 4 != 0) 'desktop_hevc_v1',
        ],
      });
      expect(ping.sessionFeatures, (
        terminal: mask & 1 != 0,
        codex: mask & 2 != 0,
        remoteDesktop: mask & 4 != 0,
      ));
    }
  });

  test('parses the rzv LAN-direct hint when present', () {
    final p = PingInfo.fromJson({
      'service': 'motif-server',
      'version': '1.2.3',
      'capabilities': ['ws_probe_v1', 'codex_v1'],
      'rzv_direct_port': 7777,
      'rzv_direct_addrs': ['192.168.1.9', '10.0.0.4'],
    });
    expect(p.isMotifServer, isTrue);
    expect(p.rzvDirectPort, 7777);
    expect(p.rzvDirectAddrs, ['192.168.1.9', '10.0.0.4']);
    expect(p.supportsTerminal, isTrue);
    expect(p.supportsWsProbe, isTrue);
    expect(p.supportsCodex, isTrue);
  });

  test('supports omitted optional rzv fields', () {
    final p = PingInfo.fromJson({'service': 'motif-server', 'version': '1'});
    expect(p.rzvDirectPort, isNull);
    expect(p.rzvDirectAddrs, isEmpty);
    expect(p.capabilities, isEmpty);
    expect(p.supportsTerminal, isTrue);
    expect(p.supportsWsProbe, isFalse);
    expect(p.supportsCodex, isFalse);
  });

  test('rejects malformed rzv address entries', () {
    expect(
      () => PingInfo.fromJson({
        'service': 'motif-server',
        'version': '1',
        'rzv_direct_port': 8000,
        'rzv_direct_addrs': ['192.168.1.9', 42, null],
      }),
      throwsA(isA<TypeError>()),
    );
  });
}
