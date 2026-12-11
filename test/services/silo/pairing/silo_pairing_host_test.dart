import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/services/silo/pairing/silo_pairing_host.dart';
import 'package:plezy/services/silo/pairing/silo_pairing_protocol.dart';
import 'package:plezy/services/silo/pairing/silo_pairing_receiver.dart';

import '../../../test_helpers/silo_pairing_phone.dart';

const _url = 'https://silo.example.com';

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) throw StateError('condition not met');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// The phone side over real sockets: what Silo's phone app does once the
/// platform finished the TLS-PSK handshake and relayed the connection.
void main() {
  late FakePairingPort port;
  late FakePairingAdvertiser advertiser;
  late SiloPairingReceiver receiver;
  late SiloPairingHost host;

  setUp(() async {
    port = FakePairingPort();
    advertiser = FakePairingAdvertiser();
    receiver = SiloPairingReceiver(
      port: port,
      identityProbe: (url) async => url == _url ? const SiloIdentityAnswer('srv-1') : const SiloIdentityUnreachable(),
      deviceName: 'Living Room',
      deviceId: 'tv-1',
    );
    host = SiloPairingHost(
      receiver: receiver,
      advertiser: advertiser,
      serviceName: 'Living Room',
      deviceId: 'tv-1',
      secretTimeout: const Duration(milliseconds: 300),
    );
    await host.advertise(SiloPairingAdvertisement.setup);
  });

  tearDown(() => host.dispose());

  test('advertises _silopair._tcp TXT like Silo\'s TVs', () {
    final txt = advertiser.started.single;
    expect(txt['v'], '1');
    expect(txt['st'], 'setup');
    expect(txt['name'], 'Living Room');
    expect(txt['id'], 'tv-1');
    expect(txt['sid'], isNotEmpty);
    expect(txt.containsKey('srv'), isFalse);
    // Several accounts per session (Silo Android #810); no limit, as Android TV.
    expect(txt['acct'], '1');
    expect(txt.containsKey('lim'), isFalse);
    // Registered under a name of its own, not the TV's (Silo Android #1190).
    expect(txt['_service'], 'Plezilo-tv1');
    expect(receiver.status.value, isA<SiloPairingAdvertising>());
  });

  test('the instance name is the device id\'s first 8 letters or digits', () {
    expect(SiloPairingProtocol.instanceName('3f2a9c1e-77d0-4b2e'), 'Plezilo-3f2a9c1e');
    expect(SiloPairingProtocol.instanceName('--'), 'Plezilo');
  });

  test('a phone signs the TV in over the bridge', () async {
    final phone = await SiloPairingPhone.dial(host);
    final hello = await phone.next<SiloPairingHello>();
    expect(hello.state, SiloPairingReceiverState.setup);
    expect(hello.supportedVersions, contains(SiloPairingProtocol.version));

    await phone.send(
      SiloPairingPushServer(
        serverUrl: _url,
        serverName: 'Home',
        serverIdentity: 'srv-1',
        endpoints: [SiloPairingEndpoint(url: _url, kind: SiloPairingEndpointKind.public)],
      ),
    );
    await _until(() => receiver.status.value is SiloPairingConsentRequested);
    receiver.allowPendingServer();

    final started = await phone.next<SiloPairingDeviceStarted>();
    expect(started.serverUrl, _url);
    expect(started.userCode, '48217731');
    expect(started.matchCode, 'brave-otter');

    // The phone looks the code up, compares the match code and approves on the server.
    port.outcomeCompleter.complete(null);
    final result = await phone.next<SiloPairingServerResult>();
    expect(result.status, SiloPairingServerStatus.signedIn);

    await phone.send(const SiloPairingDone());
    expect(await phone.closedByTv(), isTrue);
    await _until(() => receiver.status.value is SiloPairingCompleted);
    await phone.close();
  });

  test('a phone signs two accounts in over the bridge, then sends done', () async {
    port.nextCodes.addAll(const [
      SiloPairingCode(deviceCode: 'dev-1', userCode: '48217731', matchCode: 'brave-otter'),
      SiloPairingCode(deviceCode: 'dev-2', userCode: '48217732', matchCode: 'quiet-fox'),
    ]);
    port.outcomesByCode['dev-1'] = Completer();
    port.outcomesByCode['dev-2'] = Completer();
    final phone = await SiloPairingPhone.dial(host);
    await phone.next<SiloPairingHello>();
    final results = await phone.signInAccounts(
      const [
        SiloPairingPushServer(serverUrl: _url, serverName: 'Home', serverIdentity: 'srv-1', accountName: 'laura'),
        SiloPairingPushServer(serverUrl: _url, serverName: 'Home', serverIdentity: 'srv-1', accountName: 'sam'),
      ],
      onPushed: (i) async {
        if (i == 0) {
          await _until(() => receiver.status.value is SiloPairingConsentRequested);
          receiver.allowPendingServer();
        }
      },
      approve: (i, started) => port.outcomesByCode[i == 0 ? 'dev-1' : 'dev-2']!.complete(null),
    );
    expect(results.map((r) => r.status), everyElement(SiloPairingServerStatus.signedIn));
    expect(await phone.closedByTv(), isTrue);
    await _until(() => receiver.status.value is SiloPairingCompleted);
    expect((receiver.status.value as SiloPairingCompleted).serverNames, ['Home', 'Home']);
    await phone.close();
  });

  test('a connection without the bridge secret is dropped', () async {
    final wrong = await SiloPairingPhone.connect(host.bridgePort!, Uint8List(SiloPairingHost.secretLength));
    expect(await wrong.closedByTv(), isTrue);
    await wrong.close();

    // Saying nothing at all times out too.
    final silent = await Socket.connect(InternetAddress.loopbackIPv4, host.bridgePort!);
    final ended = silent.drain<void>().then((_) => true);
    expect(await ended.timeout(const Duration(seconds: 3)), isTrue);
    silent.destroy();
    expect(receiver.hasSession, isFalse);

    // The right secret still works afterwards.
    final phone = await SiloPairingPhone.dial(host);
    await phone.next<SiloPairingHello>();
    await phone.close();
  });

  test('one phone at a time', () async {
    final first = await SiloPairingPhone.dial(host);
    await first.next<SiloPairingHello>();
    final second = await SiloPairingPhone.dial(host);
    expect(await second.closedByTv(), isTrue);
    expect(receiver.hasSession, isTrue);
    await second.close();
    await first.close();
  });

  test('a malformed frame ends the session', () async {
    final phone = await SiloPairingPhone.dial(host);
    await phone.next<SiloPairingHello>();
    final raw = await Socket.connect(InternetAddress.loopbackIPv4, host.bridgePort!);
    raw.destroy();
    await phone.close();
    await _until(() => !receiver.hasSession);

    final socket = await Socket.connect(InternetAddress.loopbackIPv4, host.bridgePort!);
    socket.add(host.bridgeSecret!);
    socket.add(SiloPairingFrame.encode('{"type":"pushServer","v":1}'.codeUnits));
    final ended = socket.drain<void>().then((_) => true);
    expect(await ended.timeout(const Duration(seconds: 3)), isTrue);
    socket.destroy();
    await _until(() => !receiver.hasSession);
  });

  test('the advertisement changes only between sessions', () async {
    final phone = await SiloPairingPhone.dial(host);
    await phone.next<SiloPairingHello>();
    await host.advertise(const SiloPairingAdvertisement.login('srv-1'));
    expect(advertiser.started, hasLength(1));
    await phone.close();
    await _until(() => advertiser.started.length == 2);
    expect(advertiser.started.last['st'], 'login');
    expect(advertiser.started.last['srv'], 'srv-1');
    expect(advertiser.started.last.containsKey('acct'), isFalse, reason: 'the sign-in screen keeps one account');
    expect(advertiser.started.last['sid'], isNot(advertiser.started.first['sid']));

    await host.advertise(null);
    expect(advertiser.stops, 1);
    expect(receiver.status.value, isA<SiloPairingIdle>());
  });
}
