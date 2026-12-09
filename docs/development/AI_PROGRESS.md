# AI Progress & Execution Checkpoint

## Current Module & Feature Branch
- **Module**: P0 Core Communication Reliability (Connection Protocol, Handshake, Direct Messaging & Group Sync)
- **Branch**: `bugfix/core-communication-reliability`
- **Target**: `main`
- **Base Commit**: `4bc0c5c` (Merge pull request #29)

## Objective & Acceptance Criteria
- Resolve critical communication failures discovered during real physical device testing:
  1. Mutual Connection Request Protocol: Device A requests connection; Device B receives and displays an interactive dialog with safety fingerprint; Device B can Accept or Decline; both devices transition synchronously into Connected state.
  2. Symmetric BLE & Mesh Routing: `BlePacketTransport` and `MeshPacketRouter` resolve BLE hardware `peerId` $\longleftrightarrow$ cryptographic `nodeId` via `PeerAddressBook`, enabling bidirectional communication across asymmetric GATT client/server links.
  3. Truthful Session & Message Delivery: Direct messaging establishes authenticated AES-256-GCM sessions with symmetric handshake resolution. Delivery state transitions truthfully from `sent` to `delivered` upon receiving ACK.
  4. Group Synchronization: Group creation and membership fanout automatically establish or queue pairwise sessions without silently dropping invitations or messages.
  5. Fail-Closed Security & Offline Resilience: Ciphertext-only relaying, tamper rejection, and local store-and-forward.

## Status
- **Status**: IMPLEMENTATION & TESTING COMPLETE — READY FOR PR (Phases 1-6 Complete)

## Completed Work
1. **Root-Cause Analysis & Architecture Audit**: Full stack trace completed (documented in `root_cause_analysis.md`). Identified COMM-001 through COMM-005.
2. **Phase 1: Protocol & Identity Foundations**:
   - Added `connectionRequest` ('conn_req') and `connectionResponse` ('conn_resp') to `OfflinkMessageType` and codec.
   - Implemented `ConnectionRequestPayload` and `ConnectionResponsePayload` in `lib/domain/protocol/connection_payload.dart`.
   - Created authoritative `PeerAddressBook` in `lib/domain/identity/peer_address_book.dart` with bidirectional `peerId` $\longleftrightarrow$ `nodeId` mapping.
3. **Phase 2: Transport & Routing Alignment**:
   - Updated `BlePacketTransport` to track peripheral connections and route packets bidirectionally.
   - Updated `MeshPacketRouter` with `PeerAddressBook` resolution, destination evaluation, and next-hop resolution.
4. **Phase 3: Connection Handshake & UI Flow**:
   - Implemented `sendConnectionRequest` and `respondToConnectionRequest` in `DirectMessageService`.
   - Wired `incomingConnectionRequests` stream in `HomePage` with accessible `AlertDialog` (Accept / Decline).
   - Updated `_connectToPeer` in `HomePage` to wait for explicit remote peer acceptance before transitioning to connected state.
   - Hardened `SecureSessionService` to resolve pending handshakes across both `nodeId` and transport `peerId`.
5. **Phase 4: Direct Messaging & Chat UI Address Alignment**:
   - Updated `ChatPage` to resolve and track `_targetNodeId` and match both `peerId` and `nodeId` for outgoing messages, incoming messages, and persisted history.
   - Wired delivery status updates so ACK delivery transitions reflect immediately in Chat UI checkmarks (`sent` $\to$ `delivered`).
6. **Phase 5: Group Synchronization & Membership Fanout**:
   - Updated `GroupMessageService` to queue pending membership and group messages for peers without active sessions.
   - Automatically initiates secure handshakes with members upon group creation or messaging and flushes pending queues once the session is established.
   - Ensured incoming membership packets are parsed and group records persisted.
7. **Phase 6: Comprehensive Testing & Verification**:
   - `dart format lib/ test/`: 100% compliant.
   - `flutter analyze`: 0 issues found (clean).
   - Full test suite: 400/400 tests passing across unit, widget, and integration test suites.

## Remaining Tasks
- **Phase 7: Pull Request & CI Verification**:
  - Push branch `bugfix/core-communication-reliability` to origin.
  - Open PR on `Omkar-git-hub/offlink` targeting `main`.
  - Await maintainer review.

## Tests Run & Results
- Full repository test suite (`flutter test test/`): **400/400 PASS** (0 failures).
- Unit tests:
  - Protocol tests: PASS (28/28 tests)
  - Peer address book: PASS (5/5 tests)
  - Mesh routing: PASS (21/21 tests)
  - Crypto & secure session: PASS (8/8 tests)
  - Messaging & connection request flow: PASS (18/18 tests)
  - Group messaging & queueing: PASS (9/9 tests)
  - Battery, security, and location: PASS
- Widget tests:
  - ChatPage & GroupChatPage: PASS (13/13 tests)
  - Location widgets: PASS
- Static Analysis (`flutter analyze`): PASS (0 issues found)
- Code Formatting (`dart format`): PASS (186 files checked, formatted with 0 changes)

## Known Failures & Blockers
- None.

## Exact Next Action
- Inspect `lib/features/chat/chat_page.dart` to ensure `nodeId` resolution and matching for direct messaging.







---

# P0 BLE Communication Failure — Read-Only Root Cause Audit (2026-12-08)

> **Audit Mode**: Read-Only Root Cause Analysis. No application code, dependencies, or Git state modified.

## 1. Repository State Summary
- **Active Branch**: `bugfix/core-communication-reliability` (tracking `origin/bugfix/core-communication-reliability`)
- **HEAD Commit**: `d3a4ba4` (`fix(communication): resolve connection request protocol, handshake session asymmetry, direct messaging status, and group sync`)
- **Working Tree**: Clean (`nothing to commit, working tree clean`) before this audit report update.
- **BLE Plugin Dependencies** (`pubspec.lock`):
  - `flutter_blue_plus: 2.3.12` (with `flutter_blue_plus_android: 9.0.3`)
  - `flutter_ble_peripheral: 3.1.0`

## 2. BLE Architecture & Complete Communication Path

```text
[Device A: GATT Central]                                      [Device B: GATT Peripheral]
HomePage._connectToPeer()
 -> PhoneBleConnection.connect()
 -> FlutterBluePlusDeviceConnection.connect()
 -> BluetoothDevice.connect(mtu: 512)
 -> BlePacketTransport.initializePeer()
 -> FlutterBluePlusPacketChannel.initialize()
     -> requestMtu(512) / discoverServices()
     -> txChar.setNotifyValue(true)  ----(CCCD 0x2902 Write)----> GattServerCallback.onDescriptorWriteRequest()
     -> txChar.onValueReceived.listen()                             -> subscribedDevices[txUuid].add(DeviceA)

--- Outgoing A -> B ---
ChatPage._sendMessage()
 -> DirectMessageService.sendMessage()
 -> MeshPacketRouter.sendPacket()
 -> BlePacketTransport.sendPacket() [_channels[B] != null]
 -> FlutterBluePlusPacketChannel.sendBytes()
 -> rxChar.write(withoutResponse: false) --(GATT Write)--> GattServerCallback.onCharacteristicWriteRequest()
                                                               -> DataReceivedHandler -> onDataReceived
                                                               -> BlePacketTransport._peripheralSubscription
                                                               -> MeshPacketRouter -> DirectMessageService

--- Outgoing B -> A (and ACKs B -> A) ---
ChatPage._sendMessage() / DirectMessageService (ACK)
 -> MeshPacketRouter.sendPacket()
 -> BlePacketTransport.sendPacket() [_channels[A] == null -> fallback to _peripheralChannel]
 -> FlutterBlePeripheralPacketChannel.sendData()
 -> FlutterBlePeripheralManager.sendData(bytes, txUuid)
 -> server.notifyCharacteristicChanged() --(GATT Notify)--> FlutterBluePlusPacketChannel._notificationSubscription
                                                               -> BlePacketTransport -> MeshPacketRouter -> DirectMessageService
```

## 3. Central / Peripheral Role Mapping
| Aspect | Device A (Initiator / Central) | Device B (Responder / Peripheral) |
| :--- | :--- | :--- |
| **GATT Role** | GATT Client (Central) via `flutter_blue_plus` | GATT Server (Peripheral) via `flutter_ble_peripheral` |
| **Connection State** | Held in `FlutterBluePlusPlugin.mConnectedDevices` and `BlePacketTransport._channels[B_MAC]` | Held in `GattServerCallback.connectedDevices` and `subscribedDevices[txUuid]` |
| **Peer Tracking in `BlePacketTransport`** | `_channels[B_MAC]` (`FlutterBluePlusPacketChannel`) | `_peripheralPeers.add(A_nodeId)` (never removed on disconnect/unsubscribe) |
| **Send Path** | `rxChar.write(data, withoutResponse: false)` | `_peripheralChannel.sendData(data, characteristicUuid: txUuid)` |
| **Receive Path** | `txChar.onValueReceived` stream | `FlutterBlePeripheral.onDataReceived` stream |
| **Asymmetry** | B does NOT connect as Central to A; only a single GATT link exists. | A does NOT receive notifications from its own GATT server for B; B relies 100% on A maintaining CCCD subscription on B's GATT server. |

## 4. Characteristic UUID & Property Mapping
Defined in `lib/bluetooth/offlink_ble_service.dart` (`L1–L21`) and registered in `FlutterBleAdvertiser.start()` (`lib/bluetooth/ble_advertiser.dart:39–43`) via `GattServerSettings` / `GattServiceRequest.kt`:

| Characteristic | UUID | Properties | Permissions | Host | Subscriber / Writer | Direction |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Service** | `0f110001-4000-4000-8000-000000000000` | Primary Service | — | Peripheral (B) | Discovered by Central (A) | Both |
| **Control** | `0f110002-4000-4000-8000-000000000000` | Declared in `OfflinkBleService` only | — | Not registered in `GattServerSettings` | Unused | None |
| **TX** | `0f110003-4000-4000-8000-000000000000` | `NOTIFY` (+ `READ` perm in `GattCharacteristicRequest`) | `PERMISSION_READ` | Peripheral (B) | Central (A) subscribes via CCCD `0x2902` | Peripheral (B) → Central (A) |
| **RX** | `0f110004-4000-4000-8000-000000000000` | `WRITE` (default in `GattServerSettings`) | `PERMISSION_WRITE` | Peripheral (B) | Central (A) writes (`withoutResponse: false`) | Central (A) → Peripheral (B) |

## 5. Exact Exception Origin & Semantics
The reported error:
```text
PlatformException(send_failed, No central subscriber to the characteristic, null, null)
```
originates directly in `flutter_ble_peripheral: 3.1.0`:
- `FlutterBlePeripheralManager.kt:355–359`:
  ```kotlin
  val devices = callback.getSubscribedDevices(uuid)
  if (devices.isEmpty()) {
      Log.w(TAG, "Cannot send data: no central is subscribed to $uuid")
      return SendResult.NotSubscribed
  }
  ```
- `FlutterBlePeripheralPlugin.kt:706–709`:
  ```kotlin
  SendResult.NotSubscribed -> result.error(
      "SEND_FAILED",
      "No central is subscribed to that characteristic",
      null)
  ```
- **What this proves**:
  1. Device B's `BluetoothGattServer` is still running and `txCharacteristicUuid` is still registered (otherwise `SendResult.NoServer` / `NOT_INITIALIZED` would be returned at `FlutterBlePeripheralManager.kt:339–342`).
  2. `GattServerCallback.subscribedDevices[0f110003-...]` **was** populated during steps 1–5 (delivering `conn_resp`, `handshakeResponse`, `pong`, `hi`, and ACKs) and then became **empty**.
  3. In `GattServerCallback.kt`, `subscribedDevices[uuid]` only loses a device via:
     - `onConnectionStateChange(..., status = GATT_SUCCESS (0), newState = STATE_DISCONNECTED (0))` (`L100–L124`), OR
     - `onDescriptorWriteRequest` with CCCD `DISABLE_NOTIFICATION_VALUE` (`L265–L278`).

## 6. Failure Boundary & Root Cause Analysis

### Failure Boundary
- **Last successful operations**: Step 4 (`A -> B: hii` + ACK) and Step 5 (`B -> A: hi` + ACK).
- **First failed operation**: Subsequent `B -> A` send (or ACK) throws `SendResult.NotSubscribed` (`SEND_FAILED`), and `A -> B` writes fail silently inside `DirectMessageService.sendMessage` (`catch (_) {}` at `L631`) or queue in `PendingMessageRecoveryService`.
- **Root Failure Class**: Loss of the Central's active GATT connection / CCCD notification subscription combined with zero connection-state monitoring, zero channel invalidation, and zero automatic re-subscription in Offlink's BLE layer.

### Findings Table

| Finding | Evidence | File | Method / Class | Line | Severity | Confidence | Impact | Proposed Minimal Fix |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **No Central GATT disconnect detection or re-subscription** | `setNotifyValue(true)` is called once; `device.connectionState` is never observed; `ConnectionRecoveryCoordinator.onPeerDisconnected()` is dead code (0 call sites in `lib/`). | `lib/bluetooth/ble_packet_channel.dart`<br>`lib/bluetooth/ble_packet_transport.dart`<br>`lib/domain/lifecycle/connection_recovery_coordinator.dart` | `FlutterBluePlusPacketChannel.initialize`<br>`BlePacketTransport`<br>`ConnectionRecoveryCoordinator.onPeerDisconnected` | `L115`<br>`L32–L118`<br>`L112` | **P0** | **Confirmed** | Any GATT disconnect leaves `_channels[peerId]` stale, never triggers reconnect or `setNotifyValue(true)`, and causes B's `subscribedDevices` to remain empty. | Observe `_device.connectionState`; on disconnect, clean up stale channel, notify `ConnectionRecoveryCoordinator.onPeerDisconnected`, and re-run `initializePeer` + `setNotifyValue(true)` on reconnect. |
| **Peripheral ignores `onSubscriptionChanged` & `onPeripheralStateChanged`, and `sendPacket` blindly notifies** | `FlutterBlePeripheralPacketChannel` never exposes or listens to `onSubscriptionChanged`; `_peripheralPeers` is never pruned on disconnect/unsubscribe; `sendPacket` calls `sendData` without checking subscription. | `lib/bluetooth/ble_peripheral_packet_channel.dart`<br>`lib/bluetooth/ble_packet_transport.dart` | `FlutterBlePeripheralPacketChannel`<br>`BlePacketTransport._initializePeripheral`, `sendPacket` | `L13–L33`<br>`L33, L47–L67, L103–L108` | **P0** | **Confirmed** | B keeps `_peripheralPeers` marked connected after A unsubscribes/disconnects and throws unhandled/uncaught `SEND_FAILED` when notifying. | Subscribe to `FlutterBlePeripheral().onSubscriptionChanged` / `onPeripheralStateChanged`; gate `sendData` on active subscription or throw a typed offline/unsubscribed error for retry queueing. |
| **Plugin `GattServerCallback` skips cleanup on non-zero disconnect status & `notifyInFlight` leak** | `onConnectionStateChange` returns early if `status != GATT_SUCCESS` (`L100–L103`); `notifyInFlight` is not cleared on disconnect. | `flutter_ble_peripheral-3.1.0/.../GattServerCallback.kt`<br>`FlutterBlePeripheralManager.kt` | `GattServerCallback.onConnectionStateChange`<br>`FlutterBlePeripheralManager.drainNotifyQueue` | `L100–L130`<br>`L371–L404` | **P1** | **Confirmed** | Non-zero BLE disconnect statuses leave stale subscribers or wedge `notifyInFlight` for that MAC address. | Clear per-device state in Offlink on `onPeripheralStateChanged` / `onSubscriptionChanged` and avoid assuming `notifyQueues` always drain without timeout/reset. |
| **`AdaptiveBleDiscovery` removes connected peers on 8s scan cycle `lost` events** | `completeScanCycle()` emits `lost` if a connected peer is missed in an 8s scan window; `HomePage` removes it from `_connectedPeerIds`. | `lib/bluetooth/adaptive_ble_discovery.dart`<br>`lib/features/home_page.dart` | `AdaptiveBleDiscovery._onScanWindowFinished`<br>`HomePage._handleDiscoveryEvent` | `L161–L177`<br>`L267–L272` | **P1** | **Confirmed** | Connected peers disappear from `HomePage` connected state during active chat sessions. | Do not evict peers from `_connectedPeerIds` on scan-cycle `lost` while an active GATT channel/subscription exists. |
| **No BLE chunking/reassembly for packets > `MTU - 3`** | `sendBytes` writes with `allowLongWrite: false`; `sendData` sends raw bytes without framing; `requestMtu` failure is ignored. | `lib/bluetooth/ble_packet_channel.dart` | `FlutterBluePlusPacketChannel.initialize`, `sendBytes` | `L48–L52, L131–L141` | **P1** | **Confirmed** | Payloads exceeding negotiated `MTU - 3` fail on write or truncate on notify (especially larger messages/groups/locations). | Add length-prefixed chunking/reassembly above `BlePacketChannel` / `BlePeripheralPacketChannel` bounded by negotiated MTU. |
| **Silent error swallowing in `DirectMessageService.sendMessage` & `PendingMessageRecoveryService`** | `try { await _packetTransport.sendPacket(...); } catch (_) {}` hides dead-link errors from UI; `ChatPage.initState` calls `initiateSecureSession` unawaited. | `lib/domain/messaging/direct_message_service.dart`<br>`lib/features/chat/chat_page.dart` | `DirectMessageService.sendMessage`<br>`ChatPage.initState` | `L629–L633`<br>`L121–L124` | **P1** | **Confirmed** | User sees `sent` status even when transport is dead, while `HomePage` / `initiateSecureSession` surface raw `PlatformException`. | Surface connection-lost state to UI, trigger `PendingMessageRecoveryService.notifyPendingMessageQueued()`, and handle `initiateSecureSession` errors safely. |

## 7. Existing Test Coverage Gaps
- All BLE tests in `test/unit/bluetooth/` use `FakeBlePacketChannel`, `FakeBlePeripheralPacketChannel`, and `StubBlePacketChannel` (`ble_packet_channel_test.dart`, `ble_packet_transport_test.dart`).
- **Not tested**:
  - Real `FlutterBluePlusPacketChannel` `setNotifyValue(true)` and `device.connectionState` disconnect/reconnect lifecycle.
  - Subscription loss (`SendResult.NotSubscribed`) and peripheral `onSubscriptionChanged` handling.
  - Multi-message sustained bidirectional exchange over asymmetric Central/Peripheral links.
  - MTU-bounded chunking/reassembly and concurrent GATT operation serialization.

## 8. Prioritized Minimal-Fix Plan (Awaiting Approval)
1. **P0 — Central Connection & Subscription Lifecycle (`FlutterBluePlusPacketChannel` + `BlePacketTransport`)**:
   - Listen to `_device.connectionState` inside `FlutterBluePlusPacketChannel` / `BlePacketTransport`.
   - On `BluetoothConnectionState.disconnected`, dispose and remove `_channels[peerId]`, invoke `ConnectionRecoveryCoordinator.onPeerDisconnected(peerId)`, and on reconnect re-run `initializePeer(peerId)` (`discoverServices()` + `setNotifyValue(true)`).
2. **P0 — Peripheral Subscription Tracking (`FlutterBlePeripheralPacketChannel` + `BlePacketTransport`)**:
   - Listen to `FlutterBlePeripheral().onSubscriptionChanged` and `onPeripheralStateChanged`.
   - Gate `_peripheralChannel.sendData` on active subscription (`isSubscribedTo(txUuid)`), and when unsubscribed, trigger `PendingMessageRecoveryService` / recovery instead of throwing raw `PlatformException` to UI.
3. **P1 — Protect Connected Peers from Scan-Cycle Eviction (`HomePage`)**:
   - Keep peers in `_connectedPeerIds` while `BlePacketTransport.hasChannel(peerId)` is true, even if a scan window emits `lost`.
4. **P1 — Honest Error Handling & Recovery Triggering (`DirectMessageService`, `ChatPage`)**:
   - Call `pendingMessageRecovery.notifyPendingMessageQueued()` when `sendPacket` fails, and wrap `ChatPage.initState` `initiateSecureSession` with error handling.
5. **P1 — MTU-Aware Packet Framing/Chunking**:
   - Track negotiated MTU and fragment/reassemble packets larger than `MTU - 3` across both `BlePacketChannel` and `BlePeripheralPacketChannel`.

## 9. Missing Regression Tests & Real-Device Validation Plan
- **Regression Tests to Add**:
  - `BlePacketTransport` disconnect -> channel cleanup -> `ConnectionRecoveryCoordinator.onPeerDisconnected` -> reconnect & re-subscribe flow.
  - `BlePeripheralPacketChannel` / `BlePacketTransport` handling `SendResult.NotSubscribed` (`PlatformException('SEND_FAILED', ...)`).
  - Sustained bidirectional 20+ message exchange test across simulated asymmetric Central/Peripheral links with mid-session disconnect/reconnect.
- **Real-Device Validation Plan (2 Physical Android Devices)**:
  1. Connect A -> B, accept on B, verify `SecureSession` established.
  2. Exchange 20+ alternating messages (`A -> B` and `B -> A`) over 2+ minutes, verifying `delivered` ACKs on every message.
  3. Toggle Bluetooth / move out of range / background app to force a GATT disconnect, bring back in range, and verify automatic reconnect + CCCD re-subscription without manual intervention and flush of queued messages.
  4. Test >512-byte messages and group creation + location sharing over the recovered link.

## 10. Risks to Existing Features
- **Direct Messaging**: Silent message loss and stuck `sent` checkmarks whenever GATT link or CCCD subscription drops.
- **Mesh Relaying**: `MeshPacketRouter` attempts to flood/forward to stale `_channels` and `_peripheralPeers` entries, dropping relay packets.
- **Groups**: `GroupMessageService` handshake initiation and queued membership fanout fail with `SEND_FAILED` if peripheral subscription is lost.
- **Location Sharing**: Periodic live-location ticks fail silently or throw `SEND_FAILED` over broken peripheral subscriptions.
