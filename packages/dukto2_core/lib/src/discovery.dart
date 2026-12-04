import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models.dart';
import 'transfer.dart';

/// Announcements are candidates, never trusted identities. Confirm over HTTPS
/// before listing; file transmission still requires the user's code comparison.
class PeerDiscovery {
  static const defaultPort = 45878;
  static const defaultTransferPort = 45879;
  // Local-link multicast works on Android devices that reject 239.x groups.
  // This remains dukto2's own protocol and port, not LocalSend discovery.
  static final group = InternetAddress('224.0.0.167');
  Peer _local;
  Peer get local => _local;
  final int port;

  /// Receive-port override for isolated transports on one host.
  /// Outgoing announcements still target [port].
  final int? bindPort;
  final int transferPort;
  final bool subnetFallback;
  final bool useMulticast;

  /// Budget for endpoints supplied by announcements, Bonjour or the user.
  final Duration probeTimeout;
  static const scanProbeTimeout = Duration(milliseconds: 800);

  /// Optional local cache of addresses explicitly confirmed by the user.
  final File? knownPeersFile;
  final _knownPeers = <String, Peer>{};
  Future<void> _cacheWrites = Future.value();
  bool _reconnecting = false;
  final _changes = StreamController<List<Peer>>.broadcast();
  final _peers = <String, Peer>{};
  final _pending = <String>{};
  final _lastProbe = <String, DateTime>{};
  // Presence has its own bounded probes: a subnet scan must not postpone
  // liveness checks behind candidate throttling or its eight occupied slots.
  static const presenceLifetime = Duration(seconds: 3);
  static const presenceInterval = Duration(seconds: 1);
  // Known online endpoints deserve more time than bounded subnet candidates.
  // Keep the three-second expiry independent of this request budget.
  static const presenceProbeTimeout = Duration(seconds: 2);
  final _expiry = <String, Timer>{};
  final _presencePending = <String>{};
  final _lastDepartureCheck = <String, DateTime>{};
  Future<void>? _presenceWork;
  Timer? _presenceTimer;
  RawDatagramSocket? _socket;
  Timer? _timer;
  Timer? _scanTimer;
  final _burst = <Timer>[];
  StreamSubscription<RawSocketEvent>? _subscription;
  List<NetworkInterface> _interfaces = [];
  bool _closed = false;
  Future<void>? _refreshWork;
  Future<void>? _scanWork;
  Future<void>? _searchWork;
  Future<void>? _announcementWork;
  int _generation = 0;
  DateTime _lastInterfaces = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastScan = DateTime.fromMillisecondsSinceEpoch(0);

  PeerDiscovery(
    Peer local, {
    this.port = defaultPort,
    this.bindPort,
    this.transferPort = defaultTransferPort,
    this.subnetFallback = true,
    this.useMulticast = true,
    this.probeTimeout = const Duration(seconds: 2),
    this.knownPeersFile,
  }) : _local = local;
  void updateLocal(Peer peer) {
    if (peer.id != local.id ||
        peer.fingerprint != local.fingerprint ||
        peer.port != local.port) {
      throw ArgumentError(
        'Changing discovery identity requires a new instance',
      );
    }
    _local = peer;
    announce();
  }

  Stream<List<Peer>> get changes => _changes.stream;
  List<Peer> get peers =>
      _peers.values.toList()..sort((a, b) => a.name.compareTo(b.name));

  Future<void> start() async {
    if (_closed || _timer != null) return;
    await _loadKnownPeers();
    await refresh(force: true);
    if (_closed) return;
    _presenceTimer = Timer.periodic(presenceInterval, (_) {
      _presenceWork ??= _pollPresence().whenComplete(
        () => _presenceWork = null,
      );
    });
    _timer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (_closed) return;
      announce();
      unawaited(_reconnectKnown());
      if (_searchWork == null &&
          DateTime.now().difference(_lastInterfaces).inSeconds >= 5) {
        unawaited(refresh());
      }
      if (_peers.isEmpty &&
          DateTime.now().difference(_lastScan).inSeconds >= 120) {
        unawaited(scan());
      }
    });
  }

  /// Rejoin interfaces after Wi-Fi/VPN changes or resume. The public stream stays
  /// alive, and an unavailable multicast socket does not disable HTTPS scans.
  Future<void> refresh({bool force = false}) async {
    while (_refreshWork != null) {
      await _refreshWork;
      if (!force) return;
    }
    if (_closed) return;
    final work = _refresh(force: force);
    _refreshWork = work;
    try {
      await work;
    } finally {
      if (identical(_refreshWork, work)) _refreshWork = null;
    }
  }

  /// An explicit search also scans when some devices are already visible.
  /// Repeated gestures share the same work instead of restarting its sockets.
  Future<void> search() =>
      _searchWork ??= _search().whenComplete(() => _searchWork = null);

  Future<void> _search() async {
    if (_closed) return;
    await refresh(force: true);
    // A previous scan belongs to the old interface generation. Let its bounded
    // probes unwind before starting the new one, rather than dropping this scan.
    await _scanWork;
    if (_closed) return;
    await Future.wait([
      scan(),
      // Keep listening through all three announcement bursts, even on networks
      // where the bounded subnet fallback is disabled or finishes immediately.
      Future<void>.delayed(const Duration(seconds: 3)),
    ]);
  }

  Future<void> _refresh({required bool force}) async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    );
    String key(List<NetworkInterface> values) =>
        (values
                .expand((i) => i.addresses.map((a) => '${i.name}:${a.address}'))
                .toList()
              ..sort())
            .join(',');
    final changed = key(interfaces) != key(_interfaces);
    _lastInterfaces = DateTime.now();
    if (!force && !changed && _socket != null) return;
    _interfaces = interfaces;
    _generation++;
    _scanTimer?.cancel();
    for (final timer in _burst) {
      timer.cancel();
    }
    _burst.clear();
    await _subscription?.cancel();
    _socket?.close();
    _socket = null;
    if (_closed) return;
    if (changed && _peers.isNotEmpty) {
      for (final timer in _expiry.values) {
        timer.cancel();
      }
      _expiry.clear();
      _lastDepartureCheck.clear();
      _peers.clear();
      _changes.add(peers);
    }
    _lastProbe.clear();
    unawaited(_reconnectKnown());
    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        bindPort ?? port,
        reuseAddress: true,
        reusePort: !Platform.isAndroid && !Platform.isWindows,
      );
      if (_closed) {
        socket.close();
        return;
      }
      _socket = socket;
      if (useMulticast) {
        socket.broadcastEnabled = true;
        socket.multicastHops = 1;
        socket.multicastLoopback = true;
        for (final interface in interfaces) {
          try {
            socket.joinMulticast(group, interface);
          } on SocketException {
            /* Skip unusable adapters. */
          }
        }
      }
      _subscription = socket.listen(
        (event) {
          if (event != RawSocketEvent.read) return;
          Datagram? packet;
          while ((packet = socket.receive()) != null) {
            try {
              if (packet!.data.length > 4096) continue;
              final data =
                  jsonDecode(utf8.decode(packet.data)) as Map<String, dynamic>;
              if (data['app'] != 'dukto2') continue;
              final candidate = Peer.fromJson(data, packet.address.address);
              if (candidate.fingerprint == local.fingerprint) continue;
              if (data['event'] == 'offline') {
                _departure(candidate);
                continue;
              }
              if (data['event'] != null && data['event'] != 'online') continue;
              unawaited(
                _confirm(candidate.host, candidate.port, expected: candidate),
              );
            } on Object {
              /* Unrelated or malformed datagram. */
            }
          }
        },
        onError: (Object _) {
          // Dart closes UDP sockets on asynchronous errors. The next refresh
          // recreates the listener; HTTPS discovery remains available.
        },
        onDone: () {
          if (identical(_socket, socket)) _socket = null;
        },
      );
    } on SocketException {
      // Keep running: known endpoints, subnet fallback and manual IP work.
    }
    for (final delay in [100, 600, 2600]) {
      _burst.add(Timer(Duration(milliseconds: delay), announce));
    }
    _scanTimer = Timer(const Duration(seconds: 3), () {
      if (_peers.isEmpty) unawaited(scan());
    });
  }

  bool _preferred(String host) => _interfaces
      .where(
        (i) => !RegExp(r'^(utun|tun|tap|ppp|ipsec|rmnet|lo)').hasMatch(i.name),
      )
      .expand((i) => i.addresses)
      .any(
        (a) =>
            a.address.split('.').take(3).join('.') ==
            host.split('.').take(3).join('.'),
      );

  /// Bonjour supplies only an address. The actual HTTPS identity is still
  /// checked here, and the UI still requires the user's code comparison.
  Future<void> confirmEndpoint(String host, int port) async {
    final address = InternetAddress.tryParse(host);
    if (address?.type != InternetAddressType.IPv4 || port < 1 || port > 65535) {
      return;
    }
    await _confirm(host, port);
  }

  /// Match a freshly probed peer against a previously verified identity.
  bool isRemembered(Peer peer) => _knownPeers[peer.fingerprint]?.id == peer.id;

  /// Remember a peer after code comparison or a verified QR connection.
  /// A reused IP must still match this identity. Receipt consent is separate.
  Future<void> rememberPeer(Peer peer) async {
    if (_closed ||
        InternetAddress.tryParse(peer.host)?.type != InternetAddressType.IPv4 ||
        peer.port < 1 ||
        peer.port > 65535) {
      return;
    }
    _knownPeers.remove(peer.fingerprint);
    _knownPeers[peer.fingerprint] = peer;
    while (_knownPeers.length > 32) {
      _knownPeers.remove(_knownPeers.keys.first);
    }
    final write = _saveKnownPeers();
    await _confirm(peer.host, peer.port, expected: peer);
    announce();
    await write;
  }

  Future<void> _saveKnownPeers() async {
    final file = knownPeersFile;
    if (file == null) return;
    final data = jsonEncode([
      for (final value in _knownPeers.values)
        {...value.toJson(), 'host': value.host},
    ]);
    _cacheWrites = _cacheWrites.then((_) async {
      try {
        await file.parent.create(recursive: true);
        final temporary = File('${file.path}.tmp');
        await temporary.writeAsString(data, flush: true);
        await temporary.rename(file.path);
      } on FileSystemException {
        // A cache failure must not block the current connection.
      }
    });
    await _cacheWrites;
  }

  Future<void> _loadKnownPeers() async {
    final file = knownPeersFile;
    if (file == null) return;
    try {
      if (await file.length() > 32768) return;
      final data = jsonDecode(await file.readAsString()) as List;
      for (final item in data.take(32)) {
        try {
          final value = item as Map<String, dynamic>;
          final host = value['host'] as String;
          if (InternetAddress.tryParse(host)?.type !=
              InternetAddressType.IPv4) {
            continue;
          }
          final peer = Peer.fromJson(value, host);
          _knownPeers[peer.fingerprint] = peer;
        } on Object {
          // Ignore damaged entries independently.
        }
      }
    } on Object {
      // Missing or damaged caches do not disable local discovery.
    }
  }

  Future<void> _reconnectKnown() async {
    if (_closed || _reconnecting) return;
    _reconnecting = true;
    try {
      final pending = _knownPeers.values.toList();
      var index = 0;
      Future<void> worker() async {
        while (!_closed && index < pending.length) {
          final peer = pending[index++];
          await _confirm(peer.host, peer.port, expected: peer);
        }
      }

      await Future.wait(List.generate(4, (_) => worker()));
    } finally {
      _reconnecting = false;
    }
  }

  Future<void> _confirm(
    String host,
    int targetPort, {
    Peer? expected,
    Duration? timeout,
  }) async {
    final key = '$host:$targetPort';
    final now = DateTime.now();
    if (_closed ||
        _pending.length >= 8 ||
        _pending.contains(key) ||
        (_lastProbe[key] != null &&
            now.difference(_lastProbe[key]!).inSeconds < 5)) {
      return;
    }
    final generation = _generation;
    _pending.add(key);
    _lastProbe[key] = now;
    if (_lastProbe.length > 512) _lastProbe.remove(_lastProbe.keys.first);
    try {
      final peer = await TransferClient.probe(
        host,
        targetPort,
        timeout: timeout ?? probeTimeout,
      );
      if (_closed ||
          generation != _generation ||
          peer.fingerprint == local.fingerprint ||
          (expected != null &&
              (peer.fingerprint != expected.fingerprint ||
                  peer.id != expected.id))) {
        return;
      }
      _confirmed(peer);
    } on Object {
      /* Failed candidates never enter the visible device list. */
    } finally {
      _pending.remove(key);
    }
  }

  void _confirmed(Peer peer, {bool heartbeat = false}) {
    if (_peers.length >= 128 && !_peers.containsKey(peer.fingerprint)) return;
    final previous = _peers[peer.fingerprint];
    // Do not let a later VPN announcement replace a working Wi-Fi address.
    if (previous != null &&
        _preferred(previous.host) &&
        !_preferred(peer.host)) {
      return;
    }
    final known = _knownPeers[peer.fingerprint];
    if (known != null &&
        known.id == peer.id &&
        (known.host != peer.host || known.port != peer.port)) {
      _knownPeers[peer.fingerprint] = peer;
      unawaited(_saveKnownPeers());
    }
    _peers[peer.fingerprint] = peer;
    _expiry.remove(peer.fingerprint)?.cancel();
    _expiry[peer.fingerprint] = Timer(presenceLifetime, () => _remove(peer));
    // Heartbeats renew presence without rebuilding the same device list.
    if (!heartbeat ||
        previous == null ||
        previous.id != peer.id ||
        previous.host != peer.host ||
        previous.port != peer.port ||
        previous.name != peer.name ||
        previous.deviceType != peer.deviceType ||
        previous.supportsText != peer.supportsText ||
        previous.supportsBatch != peer.supportsBatch) {
      _changes.add(peers);
    }
    if (previous == null) announce();
  }

  void _remove(Peer snapshot) {
    // An old timer or probe must not evict a newer confirmation or endpoint.
    if (_closed || !identical(_peers[snapshot.fingerprint], snapshot)) return;
    _peers.remove(snapshot.fingerprint);
    _expiry.remove(snapshot.fingerprint)?.cancel();
    _lastDepartureCheck.remove(snapshot.fingerprint);
    _lastProbe.remove('${snapshot.host}:${snapshot.port}');
    _changes.add(peers);
  }

  Future<void> _pollPresence() async {
    final pending = peers;
    var index = 0;
    final generation = _generation;
    Future<void> worker() async {
      while (!_closed && generation == _generation && index < pending.length) {
        await _checkPresence(pending[index++]);
      }
    }

    await Future.wait(List.generate(8, (_) => worker()));
  }

  Future<void> _checkPresence(Peer snapshot, {bool departing = false}) async {
    final key = snapshot.fingerprint;
    if (_closed ||
        !identical(_peers[key], snapshot) ||
        _presencePending.length >= 8 ||
        !_presencePending.add(key)) {
      return;
    }
    final generation = _generation;
    try {
      final peer = await TransferClient.probe(
        snapshot.host,
        snapshot.port,
        timeout: presenceProbeTimeout,
      );
      if (_closed ||
          generation != _generation ||
          !identical(_peers[key], snapshot)) {
        return;
      }
      if (peer.id != snapshot.id || peer.fingerprint != snapshot.fingerprint) {
        _remove(snapshot);
        return;
      }
      _confirmed(peer, heartbeat: true);
    } on Object {
      // Ordinary misses get the full three-second grace. A departure hint can
      // accelerate removal only after the matching HTTPS endpoint fails too.
      if (departing && generation == _generation) _remove(snapshot);
    } finally {
      _presencePending.remove(key);
    }
  }

  void _departure(Peer candidate) {
    final peer = _peers[candidate.fingerprint];
    if (peer == null ||
        peer.id != candidate.id ||
        peer.host != candidate.host ||
        peer.port != candidate.port) {
      return;
    }
    final last = _lastDepartureCheck[peer.fingerprint];
    final now = DateTime.now();
    if (last != null && now.difference(last) < presenceInterval) return;
    _lastDepartureCheck[peer.fingerprint] = now;
    unawaited(_checkPresence(peer, departing: true));
  }

  /// Bounded fallback on directly connected private IPv4 /24 segments only.
  /// It probes identity metadata, never offers or sends files. It is intentionally
  /// conservative: larger/VPN subnets remain available through manual IP.
  Future<void> scan() =>
      _scanWork ??= _scan().whenComplete(() => _scanWork = null);

  Future<void> _scan() async {
    if (_closed || !subnetFallback) return;
    _lastScan = DateTime.now();
    final generation = _generation;
    final addresses = _interfaces
        .where(
          (i) =>
              !RegExp(r'^(utun|tun|tap|ppp|ipsec|rmnet|lo)').hasMatch(i.name),
        )
        .expand((i) => i.addresses)
        .map((a) => a.address)
        .toSet();
    final prefixes = addresses
        .where((a) {
          final b = a.split('.').map(int.parse).toList();
          return b[0] == 10 ||
              (b[0] == 192 && b[1] == 168) ||
              (b[0] == 172 && b[1] >= 16 && b[1] <= 31);
        })
        .map((a) => a.split('.').take(3).join('.'))
        .toSet()
        .take(2);
    final hosts = [
      for (final prefix in prefixes)
        for (var n = 1; n < 255; n++) '$prefix.$n',
    ].where((a) => !addresses.contains(a)).toList();
    var index = 0;
    Future<void> worker() async {
      while (!_closed && generation == _generation && index < hosts.length) {
        if (_pending.length >= 8) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          continue;
        }
        final host = hosts[index++];
        // Do not lengthen a whole subnet scan to accommodate a known endpoint.
        await _confirm(
          host,
          transferPort,
          timeout: probeTimeout < scanProbeTimeout
              ? probeTimeout
              : scanProbeTimeout,
        );
      }
    }

    await Future.wait(List.generate(8, (_) => worker()));
  }

  void announce() {
    if (_closed || _socket == null || _announcementWork != null) return;
    final work = _announce();
    _announcementWork = work;
    unawaited(
      work.whenComplete(() {
        if (identical(_announcementWork, work)) _announcementWork = null;
      }),
    );
  }

  Future<void> _announce({bool departing = false}) async {
    RawDatagramSocket? socket;
    StreamSubscription<RawSocketEvent>? subscription;
    try {
      // An asynchronous route error closes Dart's UDP socket. Isolate sending
      // from the receiver, and use a fresh sender for the final departure.
      final sender = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket = sender;
      subscription = sender.listen(
        (event) {
          if (event == RawSocketEvent.read) {
            while (sender.receive() != null) {
              /* No reply is expected here. */
            }
          }
        },
        onError: (Object _) {
          // An unavailable route may close this disposable sender only.
        },
      );
      if (_closed && !departing) return;
      sender.broadcastEnabled = useMulticast;
      sender.multicastHops = 1;
      sender.multicastLoopback = true;
      final bytes = utf8.encode(
        jsonEncode({
          'app': 'dukto2',
          ...local.toJson(),
          'event': departing ? 'offline' : 'online',
        }),
      );
      // Announcements advertise the HTTPS port, never their ephemeral UDP
      // source port. Known peers always receive them at the discovery port.
      for (final peer in peers) {
        try {
          sender.send(bytes, InternetAddress(peer.host), port);
        } on SocketException {
          /* The peer will expire normally. */
        }
      }
      if (useMulticast) {
        for (final address in _interfaces.expand((i) => i.addresses)) {
          try {
            sender.setRawOption(
              RawSocketOption(
                RawSocketOption.levelIPv4,
                RawSocketOption.IPv4MulticastInterface,
                address.rawAddress,
              ),
            );
            sender.send(bytes, group, port);
          } on SocketException {
            /* Continue on remaining interfaces. */
          }
        }
        try {
          sender.send(bytes, InternetAddress('255.255.255.255'), port);
        } on SocketException {
          /* HTTPS fallback remains available. */
        }
      }
      // send() submits to the OS. Give the I/O loop time to process it before
      // disposing this bounded, send-only socket, including during app exit.
      await Future<void>.delayed(const Duration(milliseconds: 100));
    } on SocketException {
      // Announcement failures must not stop receiving or HTTPS discovery.
    } finally {
      await subscription?.cancel();
      socket?.close();
    }
  }

  Future<void> close() async {
    if (_closed) return;
    // Best effort only: crashes, force-stop and lost Wi-Fi still need expiry.
    final wasListening = _socket != null || _timer != null;
    _closed = true;
    _generation++;
    _timer?.cancel();
    _presenceTimer?.cancel();
    for (final timer in _expiry.values) {
      timer.cancel();
    }
    _expiry.clear();
    _scanTimer?.cancel();
    for (final timer in _burst) {
      timer.cancel();
    }
    await _announcementWork;
    if (wasListening) await _announce(departing: true);
    await _subscription?.cancel();
    _socket?.close();
    await _cacheWrites;
    await _changes.close();
  }
}
