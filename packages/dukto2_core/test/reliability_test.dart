import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dukto2_core/dukto2_core.dart';
import 'package:test/test.dart';

class RecordingDiscovery extends PeerDiscovery {
  int scans = 0;
  RecordingDiscovery(super.local)
    : super(port: 0, subnetFallback: false, useMulticast: false);

  @override
  Future<void> scan() async {
    scans++;
  }
}

void main() {
  late Directory root;
  late DeviceIdentity identity;
  late DeviceIdentity other;
  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('dukto2-reliability-');
    identity = await DeviceIdentity.loadOrCreate(Directory('${root.path}/one'));
    other = await DeviceIdentity.loadOrCreate(Directory('${root.path}/two'));
  });
  tearDownAll(() => root.delete(recursive: true));

  Future<TransferServer> start({
    ReceiveTargetFactory? target,
    Duration? idle,
    Duration? cancellationReceiptLifetime,
  }) async {
    final server = TransferServer(
      identity: identity,
      name: 'Receiver',
      receiveDirectory: Directory('${root.path}/${randomId()}'),
      onOffer: (_) async => true,
      bindAddress: InternetAddress.loopbackIPv4,
      createTarget: target,
      idleTimeout: idle ?? const Duration(seconds: 30),
      cancellationReceiptLifetime:
          cancellationReceiptLifetime ?? const Duration(minutes: 2),
    );
    await server.start();
    addTearDown(server.close);
    return server;
  }

  HttpClient pinned() =>
      HttpClient(context: SecurityContext(withTrustedRoots: false))
        ..findProxy = ((_) => 'DIRECT')
        ..badCertificateCallback = (cert, _, _) =>
            sha256.convert(cert.der).toString() == identity.fingerprint;

  test(
    'active search scans with visible peers and coalesces repeats',
    () async {
      final server = await start();
      final discovery = RecordingDiscovery(
        Peer(
          id: other.id,
          name: 'Local',
          host: '127.0.0.1',
          port: 1,
          fingerprint: other.fingerprint,
        ),
      );
      addTearDown(discovery.close);
      await discovery.start();
      await discovery.confirmEndpoint('127.0.0.1', server.port);
      expect(discovery.peers.single.fingerprint, identity.fingerprint);
      final first = discovery.search();
      expect(identical(first, discovery.search()), isTrue);
      await first;
      expect(discovery.scans, 1);
      expect(discovery.peers.single.fingerprint, identity.fingerprint);
      await discovery.search();
      expect(discovery.scans, 2);
      await discovery.close();
      await discovery.search();
      expect(discovery.scans, 2);
    },
  );

  test(
    'listener health check completes TLS and emits no transfer error',
    () async {
      final server = await start();
      final errors = <TransferFailure>[];
      final subscription = server.errors.listen(errors.add);
      addTearDown(subscription.cancel);
      await server.ensureListening();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(errors, isEmpty);
    },
  );

  test(
    'sender cancellation before upload releases target and signals the UI',
    () async {
      final server = await start();
      final http = pinned();
      addTearDown(() => http.close(force: true));
      Uri url(String path) => Uri(
        scheme: 'https',
        host: '127.0.0.1',
        port: server.port,
        path: path,
      );
      final request = await http.postUrl(url('/v1/offer'));
      request.headers.contentType = ContentType.json;
      request.write(
        jsonEncode({'sender': 'Mac', 'name': 'not-started.bin', 'size': 99}),
      );
      final response = await request.close();
      final body = jsonDecode(await utf8.decoder.bind(response).join()) as Map;
      final stopped = server.errors.first;
      final cancel = await http.deleteUrl(url('/v1/file/${body['token']}'));
      await (await cancel.close()).drain<void>();
      expect((await stopped).kind, TransferFailureKind.cancelled);
      expect(await server.receiveDirectory.list().toList(), isEmpty);
    },
  );

  test(
    'unreachable or forged UDP candidates never become visible devices',
    () async {
      final server = await start();
      final reserve = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final port = reserve.port;
      reserve.close();
      final discovery = PeerDiscovery(
        Peer(
          id: other.id,
          name: 'Local',
          host: '127.0.0.1',
          port: 1,
          fingerprint: other.fingerprint,
        ),
        port: port,
        subnetFallback: false,
        probeTimeout: const Duration(milliseconds: 150),
      );
      await discovery.start();
      addTearDown(discovery.close);
      final udp = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(udp.close);
      final forged = Peer(
        id: identity.id,
        name: 'Spoof',
        host: '127.0.0.1',
        port: server.port,
        fingerprint: 'a' * 64,
      );
      udp.send(
        utf8.encode(jsonEncode({'app': 'dukto2', ...forged.toJson()})),
        InternetAddress.loopbackIPv4,
        port,
      );
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(discovery.peers, isEmpty);
    },
  );

  test(
    'Bonjour candidates are confirmed over HTTPS without multicast',
    () async {
      final server = await start();
      final reserve = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final port = reserve.port;
      reserve.close();
      final discovery = PeerDiscovery(
        Peer(
          id: other.id,
          name: 'iPhone',
          host: '127.0.0.1',
          port: 1,
          fingerprint: other.fingerprint,
        ),
        port: port,
        useMulticast: false,
        subnetFallback: false,
      );
      await discovery.start();
      addTearDown(discovery.close);
      await discovery.confirmEndpoint('untrusted.local', server.port);
      await discovery.confirmEndpoint('127.0.0.1', 65536);
      expect(discovery.peers, isEmpty);
      await discovery.confirmEndpoint('127.0.0.1', server.port);
      expect(discovery.peers.single.id, identity.id);
      expect(discovery.peers.single.fingerprint, identity.fingerprint);
      expect(discovery.peers.single.name, 'Receiver');
    },
  );

  test(
    'remembered endpoints reconnect after restart without subnet scanning',
    () async {
      final server = await start();
      final cache = File('${root.path}/${randomId()}/known-peers.json');
      final local = Peer(
        id: other.id,
        name: 'Local',
        host: '127.0.0.1',
        port: 1,
        fingerprint: other.fingerprint,
      );
      final first = PeerDiscovery(
        local,
        knownPeersFile: cache,
        useMulticast: false,
        subnetFallback: false,
      );
      await first.rememberPeer(
        await TransferClient.probe('127.0.0.1', server.port),
      );
      await first.close();
      final reserve = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final port = reserve.port;
      reserve.close();
      final next = PeerDiscovery(
        local,
        port: port,
        knownPeersFile: cache,
        useMulticast: false,
        subnetFallback: false,
      );
      addTearDown(next.close);
      final found = next.changes.firstWhere((peers) => peers.isNotEmpty);
      await next.start();
      final peers = await found.timeout(const Duration(seconds: 5));
      expect(peers.single.fingerprint, identity.fingerprint);
      expect(peers.single.host, '127.0.0.1');
    },
  );

  test('rediscovery updates the remembered address across restarts', () async {
    final server = await start();
    final peer = server.localPeer;
    final cache = File('${root.path}/${randomId()}/known-peers.json');
    await cache.parent.create();
    await cache.writeAsString(
      jsonEncode([
        {...peer.toJson(), 'host': '127.0.0.2'},
      ]),
    );
    final local = Peer(
      id: other.id,
      name: 'Local',
      host: '127.0.0.1',
      port: 1,
      fingerprint: other.fingerprint,
    );
    PeerDiscovery makeDiscovery() => PeerDiscovery(
      local,
      knownPeersFile: cache,
      useMulticast: false,
      subnetFallback: false,
      port: 0,
    );

    final first = makeDiscovery();
    addTearDown(first.close);
    await first.start();
    await first.confirmEndpoint('127.0.0.1', server.port);
    expect(first.isRemembered(first.peers.single), isTrue);
    await first.close();

    final next = makeDiscovery();
    addTearDown(next.close);
    final found = next.changes.firstWhere((peers) => peers.isNotEmpty);
    await next.start();
    final reconnected = (await found.timeout(
      const Duration(seconds: 5),
    )).single;
    expect(reconnected.host, '127.0.0.1');
    expect(next.isRemembered(reconnected), isTrue);
  });

  test(
    'confirmed endpoints receive online and graceful offline announcements',
    () async {
      final server = await start();
      final receiver = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        0,
        reuseAddress: true,
        reusePort: !Platform.isAndroid && !Platform.isWindows,
      );
      addTearDown(receiver.close);
      // Use separate receive ports on this host, unlike two sockets competing
      // for the same datagrams. Also observe multicast where it is available.
      for (final interface in await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      )) {
        try {
          receiver.joinMulticast(PeerDiscovery.group, interface);
        } on SocketException {
          // Skip adapters which cannot join this multicast group.
        }
      }
      final received = Completer<Map<String, dynamic>>();
      final departed = Completer<Map<String, dynamic>>();
      final subscription = receiver.listen((event) {
        if (event != RawSocketEvent.read) return;
        Datagram? packet;
        while ((packet = receiver.receive()) != null) {
          final value =
              jsonDecode(utf8.decode(packet!.data)) as Map<String, dynamic>;
          if (value['event'] == 'offline') {
            if (!departed.isCompleted) departed.complete(value);
          } else if (!received.isCompleted) {
            received.complete(value);
          }
        }
      });
      addTearDown(subscription.cancel);
      final discovery = PeerDiscovery(
        Peer(
          id: other.id,
          name: 'Local',
          host: '127.0.0.1',
          port: 12345,
          fingerprint: other.fingerprint,
        ),
        port: receiver.port,
        bindPort: 0,
        subnetFallback: false,
      );
      addTearDown(discovery.close);
      await discovery.start();
      await discovery.confirmEndpoint('127.0.0.1', server.port);
      final message = await received.future.timeout(const Duration(seconds: 3));
      expect(message['app'], 'dukto2');
      expect(message['id'], other.id);
      expect(message['port'], 12345);
      expect(message['event'], 'online');
      await discovery.close();
      final offline = await departed.future.timeout(const Duration(seconds: 1));
      expect(offline['event'], 'offline');
      expect(offline['id'], other.id);
      expect(offline['fingerprint'], other.fingerprint);
    },
  );

  test(
    'remembered endpoint rejects an IP reused by a different identity',
    () async {
      final server = await start();
      final cache = File('${root.path}/${randomId()}.json');
      final candidate = await TransferClient.probe('127.0.0.1', server.port);
      await cache.writeAsString(
        jsonEncode([
          {
            ...candidate.toJson(),
            'host': candidate.host,
            'fingerprint': 'a' * 64,
          },
        ]),
      );
      final reserve = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final port = reserve.port;
      reserve.close();
      final discovery = PeerDiscovery(
        Peer(
          id: other.id,
          name: 'Local',
          host: '127.0.0.1',
          port: 1,
          fingerprint: other.fingerprint,
        ),
        port: port,
        knownPeersFile: cache,
        useMulticast: false,
        subnetFallback: false,
      );
      addTearDown(discovery.close);
      await discovery.start();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(discovery.peers, isEmpty);
    },
  );

  test(
    'write/commit failures discard an external destination and publish no receipt',
    () async {
      final target = _FailingTarget();
      final server = await start(target: (_, _) async => target);
      final receipts = <TransferReceipt>[];
      final subscription = server.received.listen(receipts.add);
      addTearDown(subscription.cancel);
      final client = TransferClient();
      addTearDown(client.close);
      await expectLater(
        client.sendStream(
          peer: server.localPeer,
          name: 'x.bin',
          size: 16,
          openRead: () => Stream.value(List.filled(16, 1)),
          sender: 'Sender',
        ),
        throwsA(
          isA<TransferFailure>().having(
            (f) => f.cause,
            'cause',
            isA<HttpException>(),
          ),
        ),
      );
      expect(target.discarded, isTrue);
      expect(receipts, isEmpty);
    },
  );

  test(
    'stalled upload is removed and the receiver can accept the next file',
    () async {
      final server = await start(idle: const Duration(milliseconds: 250));
      final http = pinned();
      addTearDown(() => http.close(force: true));
      Uri url(String path) => Uri(
        scheme: 'https',
        host: '127.0.0.1',
        port: server.port,
        path: path,
      );
      final offer = await http.postUrl(url('/v1/offer'));
      offer.headers.contentType = ContentType.json;
      offer.write(
        jsonEncode({
          'sender': 'Sender',
          'name': 'stalled.bin',
          'size': 1000000,
        }),
      );
      final response = await offer.close();
      final body = jsonDecode(await utf8.decoder.bind(response).join()) as Map;
      final upload = await http.putUrl(url('/v1/file/${body['token']}'));
      upload.contentLength = 1000000;
      final error = server.errors.first;
      upload.add(List.filled(1024, 1));
      await upload.flush();
      await error.timeout(const Duration(seconds: 3));
      http.close(force: true);
      expect(await server.receiveDirectory.list().toList(), isEmpty);
      final client = TransferClient();
      addTearDown(client.close);
      final done = server.received.first;
      await client.sendStream(
        peer: server.localPeer,
        name: 'retry.bin',
        size: 3,
        openRead: () => Stream.value([1, 2, 3]),
        sender: 'Sender',
      );
      expect(await (await done).file!.readAsBytes(), [1, 2, 3]);
    },
  );

  test(
    'sender times out a stalled source and releases it before retry',
    () async {
      // Keep the receiver alive so only the sender's watchdog can stop this.
      final server = await start(idle: const Duration(seconds: 10));
      final client = TransferClient(
        uploadIdleTimeout: const Duration(milliseconds: 250),
      );
      addTearDown(client.close);
      final released = Completer<void>();
      final source = StreamController<List<int>>(
        onCancel: () => released.complete(),
      );
      final cancellation = CancellationToken();
      final sending = client.sendStream(
        peer: server.localPeer,
        name: 'stalled-source.bin',
        size: 10000000,
        openRead: () => source.stream,
        sender: 'Sender',
        cancellation: cancellation,
      );
      source.add(List.filled(65536, 7));
      try {
        await expectLater(
          sending.timeout(const Duration(seconds: 3)),
          throwsA(
            isA<TransferFailure>()
                .having((f) => f.kind, 'kind', TransferFailureKind.timeout)
                .having((f) => f.stage, 'stage', TransferStage.upload),
          ),
        );
        await released.future.timeout(const Duration(seconds: 1));
        expect(await server.receiveDirectory.list().toList(), isEmpty);
        final receipt = await client.sendStream(
          peer: server.localPeer,
          name: 'after-idle.bin',
          size: 3,
          openRead: () => Stream.value([1, 2, 3]),
          sender: 'Sender',
        );
        expect(receipt.size, 3);
      } finally {
        cancellation.cancel();
        await sending.catchError(
          (Object _) => TransferReceipt(name: 'cleanup', size: 0, sha256: ''),
        );
        await source.close();
      }
    },
  );

  test(
    'ongoing upload can exceed the idle timeout in total duration',
    () async {
      final server = await start();
      final client = TransferClient(
        uploadIdleTimeout: const Duration(milliseconds: 400),
      );
      addTearDown(client.close);
      final chunk = List.filled(65536, 9);
      Stream<List<int>> source() async* {
        for (var i = 0; i < 8; i++) {
          yield chunk;
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }

      final received = server.received.first;
      final receipt = await client.sendStream(
        peer: server.localPeer,
        name: 'paced-source.bin',
        size: chunk.length * 8,
        openRead: source,
        sender: 'Sender',
      );
      expect(receipt.size, chunk.length * 8);
      final file = (await received).file!;
      expect(await file.length(), receipt.size);
      expect(
        sha256.convert(await file.readAsBytes()).toString(),
        receipt.sha256,
      );
    },
  );

  for (final cancelLocally in [false, true]) {
    test(
      'unread receiver releases sender: local cancellation=$cancelLocally',
      () async {
        final server = await HttpServer.bindSecure(
          InternetAddress.loopbackIPv4,
          0,
          identity.securityContext(),
        );
        addTearDown(() => server.close(force: true));
        final cancellation = CancellationToken();
        Timer? cancelTimer;
        addTearDown(() => cancelTimer?.cancel());
        final offered = randomId();
        final requests = <String>[];
        final subscription = server.listen((request) async {
          requests.add(request.uri.path);
          if (request.uri.path == '/v1/offer') {
            await request.drain<void>();
            request.response.headers.contentType = ContentType.json;
            request.response.write(jsonEncode({'token': offered}));
            await request.response.close();
          } else if (request.method == 'DELETE') {
            request.response.headers.contentType = ContentType.json;
            request.response.write(jsonEncode({'cancelled': true}));
            await request.response.close();
          }
          if (request.method == 'PUT' && cancelLocally) {
            cancelTimer = Timer(
              const Duration(milliseconds: 200),
              cancellation.cancel,
            );
          }
          // Deliberately leave the PUT unread: TCP backpressure stalls the sender.
        });
        addTearDown(subscription.cancel);
        final client = TransferClient(
          uploadIdleTimeout: cancelLocally
              ? const Duration(seconds: 10)
              : const Duration(milliseconds: 400),
        );
        addTearDown(client.close);
        var sourceReleased = false;
        var produced = 0;
        const chunks = 4096;
        final chunk = List.filled(65536, 1);
        Stream<List<int>> source() async* {
          try {
            for (var i = 0; i < chunks; i++) {
              produced++;
              yield chunk;
            }
          } finally {
            sourceReleased = true;
          }
        }

        final sending = client.sendStream(
          peer: Peer(
            id: identity.id,
            name: 'Stalled receiver',
            host: '127.0.0.1',
            port: server.port,
            fingerprint: identity.fingerprint,
          ),
          name: 'backpressure.bin',
          size: chunk.length * chunks,
          openRead: source,
          sender: 'Sender',
          cancellation: cancellation,
        );
        try {
          await expectLater(
            sending.timeout(const Duration(seconds: 6)),
            throwsA(
              cancelLocally
                  ? isA<TransferCancelled>().having(
                      (e) => e.byPeer,
                      'byPeer',
                      false,
                    )
                  : isA<TransferFailure>()
                        .having(
                          (f) => f.kind,
                          'kind',
                          TransferFailureKind.timeout,
                        )
                        .having((f) => f.stage, 'stage', TransferStage.upload),
            ),
          );
          expect(sourceReleased, isTrue);
          expect(produced, lessThan(chunks));
          expect(requests, isNot(contains('/v1/commit/$offered')));
        } finally {
          cancellation.cancel();
          await sending.catchError(
            (Object _) => TransferReceipt(name: 'cleanup', size: 0, sha256: ''),
          );
        }
      },
    );
  }

  test(
    'receiver cancellation interrupts a stalled stream without waiting for idle timeout',
    () async {
      final server = await start();
      final client = TransferClient();
      addTearDown(client.close);
      final source = StreamController<List<int>>();
      final progress = server.progress.first;
      final sending = client.sendStream(
        peer: server.localPeer,
        name: 'cancel.bin',
        size: 10000000,
        openRead: () => source.stream,
        sender: 'Sender',
      );
      final failure = expectLater(
        sending.timeout(const Duration(seconds: 4)),
        throwsA(
          isA<TransferCancelled>().having((e) => e.byPeer, 'byPeer', true),
        ),
      );
      source.add(List.filled(65536, 7));
      await progress.timeout(const Duration(seconds: 3));
      final error = server.errors.first;
      server.cancelIncoming();
      await error.timeout(const Duration(seconds: 3));
      await failure;
      await source.close();
      expect(await server.receiveDirectory.list().toList(), isEmpty);
    },
  );

  test(
    'cancellation receipts require the token, expire and stay bounded',
    () async {
      final server = await start(
        cancellationReceiptLifetime: const Duration(seconds: 3),
      );
      final http = pinned();
      addTearDown(() => http.close(force: true));
      Uri url(String path) => Uri(
        scheme: 'https',
        host: '127.0.0.1',
        port: server.port,
        path: path,
      );
      Future<String> offer() async {
        final request = await http.postUrl(url('/v1/offer'));
        request.headers.contentType = ContentType.json;
        request.write(
          jsonEncode({
            'sender': 'Sender',
            'name': 'not-uploaded.bin',
            'size': 1,
          }),
        );
        final response = await request.close();
        final body =
            jsonDecode(await utf8.decoder.bind(response).join()) as Map;
        expect(body['cancelStatus'], true);
        return body['token'] as String;
      }

      Future<(int, Map)> status(String id) async {
        final request = await http.getUrl(url('/v1/status/$id'));
        final response = await request.close();
        return (
          response.statusCode,
          jsonDecode(await utf8.decoder.bind(response).join()) as Map,
        );
      }

      final first = await offer();
      final active = await status(first);
      expect(active.$1, 200);
      expect(active.$2, {'cancelled': false});
      server.cancelIncoming();
      final cancelled = await status(first);
      expect(cancelled.$1, 200);
      expect(cancelled.$2, {'cancelled': true});
      expect((await status(randomId())).$1, 404);
      for (var i = 0; i < 128; i++) {
        final id = await offer();
        server.cancelIncoming();
        expect((await status(id)).$1, 200);
      }
      expect((await status(first)).$1, 404);
      final latest = await offer();
      server.cancelIncoming();
      expect((await status(latest)).$1, 200);
      await Future<void>.delayed(const Duration(milliseconds: 3100));
      expect((await status(latest)).$1, 404);
      expect(await server.receiveDirectory.list().toList(), isEmpty);
    },
  );

  test(
    'cancellation after commit starts cannot cancel a published transaction',
    () async {
      final created = Completer<_CommitGate>();
      final server = await start(
        target: (id, offer) async {
          await Directory('${root.path}/commit-gate').create(recursive: true);
          final gate = _CommitGate(
            await FileReceiveTarget.create(
              Directory('${root.path}/commit-gate'),
              id,
            ),
          );
          created.complete(gate);
          return gate;
        },
      );
      final client = TransferClient();
      addTearDown(client.close);
      final sending = client.sendStream(
        peer: server.localPeer,
        name: 'committed.bin',
        size: 1,
        openRead: () => Stream.value([7]),
        sender: 'Sender',
      );
      final completed = expectLater(
        sending,
        completion(isA<TransferReceipt>()),
      );
      final gate = await created.future;
      await gate.started.future;
      server.cancelIncoming();
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      gate.release.complete();
      await completed;
      final saved = await Directory(
        '${root.path}/commit-gate',
      ).list(recursive: true).where((entry) => entry is File).toList();
      expect(saved, hasLength(1));
      expect(await File(saved.single.path).readAsBytes(), [7]);
    },
  );

  test(
    'a receiver without the extension is never polled for cancellation',
    () async {
      final legacy = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        identity.securityContext(),
      );
      addTearDown(() => legacy.close(force: true));
      var statusRequests = 0;
      legacy.listen((request) async {
        await request.drain<void>();
        request.response.headers.contentType = ContentType.json;
        if (request.uri.path == '/v1/offer') {
          request.response.write(jsonEncode({'token': randomId()}));
        } else {
          if (request.uri.path.startsWith('/v1/status/')) statusRequests++;
          request.response.statusCode = 404;
          request.response.write(jsonEncode({'error': 'Unknown transfer'}));
        }
        await request.response.close();
      });
      final client = TransferClient();
      addTearDown(client.close);
      final peer = Peer(
        id: identity.id,
        name: 'Legacy v1',
        host: '127.0.0.1',
        port: legacy.port,
        fingerprint: identity.fingerprint,
      );
      await expectLater(
        client.sendStream(
          peer: peer,
          name: 'legacy.bin',
          size: 1,
          openRead: () => Stream.value([7]),
          sender: 'Sender',
        ),
        throwsA(
          isA<TransferFailure>().having(
            (f) => f.kind,
            'kind',
            TransferFailureKind.expired,
          ),
        ),
      );
      expect(statusRequests, 0);
    },
  );

  test(
    'a disconnected receiver is not reported as peer cancellation',
    () async {
      final server = await start();
      final client = TransferClient();
      addTearDown(client.close);
      final source = StreamController<List<int>>();
      final started = server.progress.first;
      final sending = client.sendStream(
        peer: server.localPeer,
        name: 'disconnect.bin',
        size: 10000000,
        openRead: () => source.stream,
        sender: 'Sender',
      );
      final failure = expectLater(
        sending.timeout(const Duration(seconds: 5)),
        throwsA(
          isA<TransferFailure>().having(
            (f) => f.kind,
            'kind',
            isNot(TransferFailureKind.cancelled),
          ),
        ),
      );
      source.add(List.filled(65536, 7));
      await started;
      await server.close();
      await failure;
      await source.close();
    },
  );
}

class _CommitGate implements ReceiveTarget {
  final ReceiveTarget target;
  final started = Completer<void>();
  final release = Completer<void>();
  _CommitGate(this.target);
  @override
  Future<void> addStream(Stream<List<int>> bytes) => target.addStream(bytes);
  @override
  Future<void> close() => target.close();
  @override
  Future<TransferReceipt> commit(FileOffer offer, String sha256) async {
    started.complete();
    await release.future;
    return target.commit(offer, sha256);
  }

  @override
  Future<void> discard() => target.discard();
}

class _FailingTarget implements ReceiveTarget {
  bool discarded = false;
  @override
  Future<void> addStream(Stream<List<int>> bytes) async {
    await bytes.drain<void>();
  }

  @override
  Future<void> close() async {}
  @override
  Future<TransferReceipt> commit(FileOffer offer, String sha256) async =>
      throw const FileSystemException('No space at commit');
  @override
  Future<void> discard() async {
    discarded = true;
  }
}
