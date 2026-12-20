import 'package:flutter_test/flutter_test.dart';
import 'package:offlink/bluetooth/ble_models.dart';
import 'package:offlink/bluetooth/ble_peer_reconciler.dart';
import 'package:offlink/bluetooth/ble_peer_tracker.dart';

void main() {
  group('BlePeerReconciler', () {
    test('reconciles rotated BLE MAC into single entry when inactive', () {
      final peers = <BlePeer>[
        const BlePeer(
          peerId: 'AA:BB:CC:DD:EE:01',
          displayName: 'Bob',
          username: 'Bob',
          deviceModel: 'Pixel 8',
          nodeId: 'node-bob',
        ),
      ];

      BlePeerReconciler.upsert(
        peers,
        const BlePeer(
          peerId: 'AA:BB:CC:DD:EE:02',
          displayName: 'Bob',
          username: 'Bob',
          deviceModel: 'Pixel 8',
          signalStrength: -55,
        ),
      );

      expect(peers, hasLength(1));
      expect(peers.single.peerId, 'AA:BB:CC:DD:EE:02');
      expect(peers.single.nodeId, 'node-bob');
      expect(peers.single.signalStrength, -55);
    });

    test(
      'preserves active connected peerId when rotated MAC is discovered',
      () {
        final peers = <BlePeer>[
          const BlePeer(
            peerId: 'AA:BB:CC:DD:EE:01',
            displayName: 'Bob',
            username: 'Bob',
            deviceModel: 'Pixel 8',
            nodeId: 'node-bob',
          ),
        ];

        BlePeerReconciler.upsert(
          peers,
          const BlePeer(
            peerId: 'AA:BB:CC:DD:EE:02',
            displayName: 'Bob',
            username: 'Bob',
            deviceModel: 'Pixel 8',
            signalStrength: -48,
          ),
          isPeerActive: (id) => id == 'AA:BB:CC:DD:EE:01',
        );

        expect(peers, hasLength(1));
        expect(peers.single.peerId, 'AA:BB:CC:DD:EE:01');
        expect(peers.single.signalStrength, -48);
      },
    );

    test('reconciles synthetic nodeId entry with physical BLE MAC entry', () {
      final peers = <BlePeer>[
        const BlePeer(
          peerId: 'node-alice',
          displayName: 'Alice',
          username: 'Alice',
          nodeId: 'node-alice',
        ),
      ];

      BlePeerReconciler.upsert(
        peers,
        const BlePeer(
          peerId: 'AA:BB:CC:DD:EE:99',
          displayName: 'Alice',
          username: 'Alice',
          deviceModel: 'Moto Edge',
        ),
      );

      expect(peers, hasLength(1));
      expect(peers.single.peerId, 'AA:BB:CC:DD:EE:99');
      expect(peers.single.nodeId, 'node-alice');
      expect(peers.single.deviceModel, 'Moto Edge');
    });

    test('does not merge distinct devices with generic or different names', () {
      final peers = <BlePeer>[
        const BlePeer(peerId: 'MAC-1', displayName: 'Offlink User'),
      ];

      BlePeerReconciler.upsert(
        peers,
        const BlePeer(peerId: 'MAC-2', displayName: 'Offlink User'),
      );
      BlePeerReconciler.upsert(
        peers,
        const BlePeer(
          peerId: 'MAC-3',
          displayName: 'Alice',
          username: 'Alice',
          deviceModel: 'Pixel 8',
        ),
      );
      BlePeerReconciler.upsert(
        peers,
        const BlePeer(
          peerId: 'MAC-4',
          displayName: 'Alice',
          username: 'Alice',
          deviceModel: 'Galaxy S24',
        ),
      );

      expect(peers, hasLength(4));
    });
  });

  group('BlePeerTracker deduplication', () {
    test('replaces stale peerId when same device rotates MAC', () {
      final tracker = BlePeerTracker();

      expect(
        tracker.add(
          const BlePeer(
            peerId: 'MAC-OLD',
            displayName: 'Bob',
            username: 'Bob',
            deviceModel: 'Pixel 8',
          ),
        ),
        isTrue,
      );

      expect(
        tracker.add(
          const BlePeer(
            peerId: 'MAC-NEW',
            displayName: 'Bob',
            username: 'Bob',
            deviceModel: 'Pixel 8',
          ),
        ),
        isTrue,
      );

      expect(tracker.peers, hasLength(1));
      expect(tracker.peers.single.peerId, 'MAC-NEW');
    });
  });
}
