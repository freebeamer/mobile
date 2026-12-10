import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';

import '../../core/logging/connection_log.dart';
import '../../core/logging/log_review_service.dart';
import '../../core/telemetry/telemetry_upload_service.dart';
import '../../data/models/device_pairing.dart';
import '../../data/models/telemetry_config.dart';
import '../../data/models/telemetry_sample.dart';
import '../../data/models/garage_account.dart';
import '../../data/models/telemetry_session.dart';
import '../../domain/repositories/garage_account_repository.dart';
import '../../domain/usecases/authenticate_device.dart';
import '../../domain/usecases/negotiate_telemetry.dart';
import '../../domain/usecases/connect_to_vehicle.dart';
import '../../domain/usecases/disconnect_from_vehicle.dart';
import '../../domain/usecases/read_live_sample.dart';
import 'connection_state.dart';

// A tear-off, captured here (before ConnectionCubit's constructor
// parameter of the same name shadows it) as this class's default for
// building a TelemetryConfig — see buildTelemetryConfig's own doc
// comment.
const _defaultBuildTelemetryConfig = buildTelemetryConfig;

/// Orchestrates one streaming session: authenticate against the paired
/// device's relay, connect to the vehicle, then repeatedly read a live
/// MHD sample and hand it to TelemetryUploadService, until stop() is
/// called or an error occurs.
///
/// Acquisition (reading the adapter) is decoupled from delivery, mirroring
/// cmd/freebeamer/command_mhd.go's Phase 3a redesign: enqueue is
/// synchronous and non-blocking, so a slow/unreachable relay can never
/// stall the next scheduled read — see
/// docs/live-data-and-vehicle-mapping-plan.md's Phase 3 section and
/// TelemetryUploadService's own doc comment for the full rationale. All
/// other actual work is delegated to use cases/the upload service — this
/// class only sequences them and emits state.
class ConnectionCubit extends Cubit<VehicleConnectionState> {
  final ConnectToVehicle _connectToVehicle;
  final DisconnectFromVehicle _disconnectFromVehicle;
  final ReadLiveSample _readLiveSample;
  final ITelemetryUploadService _telemetryUploadService;
  final NegotiateTelemetry _negotiateTelemetry;
  final AuthenticateDevice _authenticateDevice;
  final Future<TelemetryConfig> Function(
      {required String endpoint,
      required String clientId,
      required String sessionToken}) _buildTelemetryConfig;
  final IConnectionLog _log;
  final LogReviewService? _logReview;
  final IGarageAccountRepository? _garageAccount;
  bool _running = false;

  bool _stopRequested = false;

  /// The most recently obtained device session token, if any —
  /// available for a best-effort LogoutDevice call when the session
  /// ends (see StatusScreen). Not authoritative: a session started
  /// while offline may never have one, and a mid-stream refresh (see
  /// TelemetryUploadService's reauthenticate retry) updates it silently.
  String? get currentSessionToken => _currentSessionToken;
  String? _currentSessionToken;

  ConnectionCubit({
    required ConnectToVehicle connectToVehicle,
    required DisconnectFromVehicle disconnectFromVehicle,
    required ReadLiveSample readLiveSample,
    required ITelemetryUploadService telemetryUploadService,
    required NegotiateTelemetry negotiateTelemetry,
    required AuthenticateDevice authenticateDevice,
    // Overridable so tests don't need path_provider's platform channel
    // (buildTelemetryConfig's default) registered — see
    // buildTelemetryConfig's own doc comment for what the real one does.
    Future<TelemetryConfig> Function(
            {required String endpoint,
            required String clientId,
            required String sessionToken})?
        buildTelemetryConfig,
    IConnectionLog log = const NoopConnectionLog(),
    LogReviewService? logReview,
    IGarageAccountRepository? garageAccount,
  })  : _log = log,
        _garageAccount = garageAccount,
        _logReview = logReview,
        _connectToVehicle = connectToVehicle,
        _disconnectFromVehicle = disconnectFromVehicle,
        _readLiveSample = readLiveSample,
        _telemetryUploadService = telemetryUploadService,
        _negotiateTelemetry = negotiateTelemetry,
        _authenticateDevice = authenticateDevice,
        _buildTelemetryConfig = buildTelemetryConfig ?? _defaultBuildTelemetryConfig,
        super(const VehicleConnectionState());

  Future<void> start({
    required DevicePairing pairing,
    required String address,
    required int port,
    required String deviceId,
    int sourceAddress = 0x0E00,
    Duration sampleInterval = const Duration(milliseconds: 200),
    Duration requestTimeout = const Duration(seconds: 1),
  }) async {
    if (_running || isClosed) {
      return;
    }
    _running = true;
    _stopRequested = false;
    final sessionStarted = DateTime.now();
    _log.log('session',
        'start: adapter $address:$port, source 0x${sourceAddress.toRadixString(16)}, '
        'relay ${pairing.relayUrl.isEmpty ? '(none)' : pairing.relayUrl}');
    await logNetworkInterfaces(_log, targetHost: address);
    emit(state.copyWith(
        status: ConnectionStatus.connecting,
        clearConnectionError: true,
        clearRecordingError: true,
        clearVehicleRecording: true));
    LiveSessionStart? liveSession;

    try {
      // A relay/auth failure here is not fatal: the vehicle connection
      // and local buffering proceed regardless (mirrors the negotiate
      // fallback just below) — the reauthenticate callback passed to
      // the upload service keeps retrying once the relay is reachable.
      var sessionToken = '';
      try {
        sessionToken = await _authenticateDevice(pairing);
        _currentSessionToken = sessionToken;
        _log.log('relay', 'device authenticated');
        // Online: publish logs from earlier sessions at the car.
        unawaited(_logReview?.flush());
      } catch (e) {
        _log.log('relay', 'device authentication failed (continuing, samples buffer locally): $e');
        // Unreachable/offline, or the pairing was revoked: proceed
        // with an empty token — delivery falls back to buffering.
      }
      final telemetryConfig = await _buildTelemetryConfig(
          endpoint: '${pairing.relayUrl}/v1/telemetry',
          clientId: pairing.clientId,
          sessionToken: sessionToken);

      var version = telemetryVersion;
      try {
        version = await _negotiateTelemetry(config: telemetryConfig);
        _log.log('relay', 'negotiated telemetry v$version');
      } catch (e) {
        _log.log('relay', 'capability negotiation failed (continuing, samples buffer locally): $e');
        // Unknown/offline: retain v2 identity locally. Delivery checks again.
      }
      if (_stopRequested || isClosed) return;
      TelemetrySession? session;
      if (version == telemetryVersion) {
        // With a signed-in technician and a selected vehicle, the
        // vehicles service issues the session, so every reading is kept
        // with that vehicle. Otherwise (or offline) a random one.
        try {
          liveSession = await _garageAccount
              ?.startLiveSession()
              .timeout(const Duration(seconds: 8));
          if (liveSession != null) {
            _log.log('vehicle',
                'live session ${liveSession.sessionId} started; readings are recorded to the vehicle');
            emit(state.copyWith(
                vehicleRecording: VehicleRecording.recording,
                vehicleWarnings: liveSession.warnings));
          }
        } catch (e) {
          _log.log('vehicle',
              'could not start a live session (readings are not recorded to the vehicle): $e');
          emit(state.copyWith(
              vehicleRecording: VehicleRecording.failed,
              vehicleWarnings: [e.toString()]));
        }
        session = liveSession?.telemetrySession ?? TelemetrySession.create();
      }
      if (_stopRequested || isClosed) return;
      var sequence = 0;
      _log.log('session', 'connecting to adapter…');
      final target = await _connectToVehicle(
          address: address, port: port, sourceAddress: sourceAddress);
      _log.log('session', 'adapter connected, routing activated; target 0x${target.toRadixString(16)}');
      if (_stopRequested || isClosed) return;
      await _telemetryUploadService.start(
          config: telemetryConfig,
          interval: sampleInterval,
          reauthenticate: () => _reauthenticate(pairing));
      emit(state.copyWith(status: ConnectionStatus.streaming));

      var reads = 0;
      while (!_stopRequested && !isClosed) {
        final values = await _readLiveSample(timeout: requestTimeout);
        if (reads++ == 0) {
          _log.log('session',
              'first live sample decoded: ${values.map((v) => '${v.field.title}=${v.value.toStringAsFixed(2)}').join(', ')}');
        }
        final sample = TelemetrySample.fromMhdValues(
            deviceId: deviceId,
            timestamp: DateTime.now(),
            values: values,
            session: session,
            sequence: session == null ? null : sequence++);
        sample.validate();
        _telemetryUploadService.enqueue(sample); // sync, non-blocking
        if (isClosed) break;
        emit(state
            .copyWith(status: ConnectionStatus.streaming, values: values)
            .withUploadStatus(_telemetryUploadService.status));
        await Future.delayed(sampleInterval);
      }
      if (!isClosed) emit(state.copyWith(status: ConnectionStatus.stopped));
    } catch (e, st) {
      _log.log('session', 'FAILED: ${e.runtimeType}: $e');
      _log.log('session', 'stack: ${st.toString().split('\n').take(6).join(' | ')}');
      if (!isClosed) {
        emit(state.copyWith(
            status: ConnectionStatus.error, connectionError: e.toString()));
      }
    } finally {
      final ended = liveSession;
      if (ended != null) {
        unawaited(_garageAccount!.endLiveSession(ended).catchError((Object e) {
          _log.log('vehicle', 'could not end live session ${ended.sessionId}: $e');
        }));
      }
      try {
        await _telemetryUploadService.stop();
      } finally {
        try {
          await _disconnectFromVehicle();
        } finally {
          if (_stopRequested &&
              !isClosed &&
              state.status != ConnectionStatus.error) {
            emit(state.copyWith(status: ConnectionStatus.stopped));
          }
          _log.log('session', 'session ended');
          _running = false;
          unawaited(_publishSessionLog(pairing, sessionStarted));
        }
      }
    }
  }

  /// Queues this session's log lines for review on the paired relay,
  /// then tries to send right away (it stays queued if offline).
  Future<void> _publishSessionLog(
      DevicePairing pairing, DateTime started) async {
    final review = _logReview;
    if (review == null) return;
    try {
      final lines = _log.entries
          .where((e) => !e.time.isBefore(started))
          .map((e) => e.toString())
          .join('\n');
      final outcome = state.status == ConnectionStatus.error
          ? 'FAILED: ${state.connectionError ?? 'unknown error'}'
          : 'ended normally';
      await review.enqueue(lines,
          reason: 'session ${pairing.displayName}: $outcome',
          clientId: pairing.clientId);
      await review.flush();
    } catch (_) {
      // Publishing a log must never affect the session itself.
    }
  }

  /// Re-authenticates pairing for TelemetryUploadService's reauthenticate
  /// retry, swallowing any failure to null (its documented "give up,
  /// fall through to backoff" signal) rather than letting it propagate
  /// out of the upload loop.
  Future<String?> _reauthenticate(DevicePairing pairing) async {
    try {
      final token = await _authenticateDevice(pairing);
      _currentSessionToken = token;
      return token;
    } catch (_) {
      return null;
    }
  }

  /// Requests the streaming loop in start() to end after its current
  /// iteration. Cheap and safe to call from dispose/onStop handlers.
  void stop() {
    _stopRequested = true;
  }

  @override
  Future<void> close() {
    _stopRequested = true;
    return super.close();
  }
}
