import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flserial/flserial.dart';
import 'push_input.dart';

// ===========================================================================
// CALIBRATION CONFIGURATION (Edit these values after hardware calibration)
// ===========================================================================
class SensorCalibrationConfig {
  static const int sensorSetCount = 4;

  // --- SS49E Linear Hall Sensor (using hall_avg or hall_raw) ---
  // Set to true if ADC value INCREASES when pressed, false if it DECREASES.
  static bool hallIncreasesOnPress = true;
  static double hallRestValue = 2048.0; // Baseline at rest (0% press)
  static double hallHalfThreshold = 2300.0; // Value for Half Press
  static double hallFullThreshold = 2700.0; // Value for Full Press

  // --- FSR402 / RFP602 Force Sensitive Resistor (using fsr_avg or fsr_raw) ---
  static double fsrRestValue = 50.0; // Baseline at rest (0% press)
  static double fsrHalfThreshold = 500.0; // Value for Half Press
  static double fsrFullThreshold = 1500.0; // Value for Full Press

  // --- Fusion Rules ---
  static bool requireBothHallAndFsr = false;

  // --- PN532 NFC Reader (Secondary Confirmation for Full Press) ---
  // Leave empty ('') to accept ANY detected tag UID, or set per-set UIDs.
  static List<String> expectedNfcUids = ['', '', '', ''];

  static bool requireNfcForFullPress = false;
}

// ===========================================================================
// DATA MODEL FOR A SINGLE SENSOR SET (Hall + FSR + NFC)
// ===========================================================================
class SensorSetData {
  SensorSetData({required this.index});

  final int index; // 0..3
  String get label => 'Set ${index + 1}';

  // Raw telemetry
  int hallRaw = 0;
  double hallAvg = 0.0;
  double hallVoltageMv = 0.0;

  int fsrRaw = 0;
  double fsrAvg = 0.0;
  double fsrVoltageMv = 0.0;

  String nfcUid = 'None';

  // Derived states
  double hallDepthPct = 0.0; // 0.0 .. 100.0
  double fsrDepthPct = 0.0; // 0.0 .. 100.0
  double combinedDepthPct = 0.0; // 0.0 .. 100.0
  bool nfcConfirmed = false;
  PressResult currentPress = PressResult.none;

  void resetState() {
    currentPress = PressResult.none;
    nfcConfirmed = false;
  }

  void evaluatePressState() {
    // 1. Hall sensor evaluation
    final double hallVal = hallAvg;
    final PressResult hallState;
    if (SensorCalibrationConfig.hallIncreasesOnPress) {
      final span = (SensorCalibrationConfig.hallFullThreshold -
              SensorCalibrationConfig.hallRestValue)
          .abs();
      hallDepthPct = span > 0
          ? (((hallVal - SensorCalibrationConfig.hallRestValue) / span) * 100.0)
              .clamp(0.0, 100.0)
          : 0.0;

      if (hallVal >= SensorCalibrationConfig.hallFullThreshold) {
        hallState = PressResult.full;
      } else if (hallVal >= SensorCalibrationConfig.hallHalfThreshold) {
        hallState = PressResult.half;
      } else {
        hallState = PressResult.none;
      }
    } else {
      final span = (SensorCalibrationConfig.hallRestValue -
              SensorCalibrationConfig.hallFullThreshold)
          .abs();
      hallDepthPct = span > 0
          ? (((SensorCalibrationConfig.hallRestValue - hallVal) / span) * 100.0)
              .clamp(0.0, 100.0)
          : 0.0;

      if (hallVal <= SensorCalibrationConfig.hallFullThreshold) {
        hallState = PressResult.full;
      } else if (hallVal <= SensorCalibrationConfig.hallHalfThreshold) {
        hallState = PressResult.half;
      } else {
        hallState = PressResult.none;
      }
    }

    // 2. FSR sensor evaluation
    final double fsrVal = fsrAvg;
    final fsrSpan = (SensorCalibrationConfig.fsrFullThreshold -
            SensorCalibrationConfig.fsrRestValue)
        .abs();
    fsrDepthPct = fsrSpan > 0
        ? (((fsrVal - SensorCalibrationConfig.fsrRestValue) / fsrSpan) * 100.0)
            .clamp(0.0, 100.0)
        : 0.0;

    final PressResult fsrState;
    if (fsrVal >= SensorCalibrationConfig.fsrFullThreshold) {
      fsrState = PressResult.full;
    } else if (fsrVal >= SensorCalibrationConfig.fsrHalfThreshold) {
      fsrState = PressResult.half;
    } else {
      fsrState = PressResult.none;
    }

    // 3. NFC secondary confirmation
    final normalizedUid = nfcUid.toUpperCase();
    final hasValidTag = normalizedUid.isNotEmpty && normalizedUid != 'NONE';
    final expectedUid = index < SensorCalibrationConfig.expectedNfcUids.length
        ? SensorCalibrationConfig.expectedNfcUids[index]
        : '';

    if (!hasValidTag) {
      nfcConfirmed = false;
    } else if (expectedUid.isEmpty) {
      nfcConfirmed = true;
    } else {
      nfcConfirmed = normalizedUid == expectedUid.toUpperCase();
    }

    // 4. Primary classification from Hall + FSR
    PressResult primaryState;
    if (SensorCalibrationConfig.requireBothHallAndFsr) {
      if (hallState == PressResult.full && fsrState == PressResult.full) {
        primaryState = PressResult.full;
      } else if (hallState != PressResult.none && fsrState != PressResult.none) {
        primaryState = PressResult.half;
      } else {
        primaryState = PressResult.none;
      }
      combinedDepthPct = (hallDepthPct + fsrDepthPct) / 2.0;
    } else {
      if (hallState == PressResult.full || fsrState == PressResult.full) {
        primaryState = PressResult.full;
      } else if (hallState == PressResult.half || fsrState == PressResult.half) {
        primaryState = PressResult.half;
      } else {
        primaryState = PressResult.none;
      }
      combinedDepthPct =
          hallDepthPct >= fsrDepthPct ? hallDepthPct : fsrDepthPct;
    }

    // 5. Apply NFC as secondary confirmation for Full Press
    if (primaryState == PressResult.full &&
        SensorCalibrationConfig.requireNfcForFullPress &&
        !nfcConfirmed) {
      currentPress = PressResult.half;
    } else if (primaryState == PressResult.half && nfcConfirmed) {
      currentPress = PressResult.full;
    } else {
      currentPress = primaryState;
    }
  }
}

// ===========================================================================
// SHARED USB SERIAL SERVICE (Connect once on PushPoint Monitor)
// ===========================================================================
class SerialSensorService extends ChangeNotifier {
  SerialSensorService._();
  static final SerialSensorService instance = SerialSensorService._();

  FlSerial? _serialPort;
  StreamSubscription? _subscription;
  String _rxBuffer = '';

  bool _isConnected = false;
  String _statusText = "Tap 'Connect Port' to open serial connection...";
  String _connectedPortPath = '';

  final List<SensorSetData> sets = List.generate(
    SensorCalibrationConfig.sensorSetCount,
    (i) => SensorSetData(index: i),
  );

  DateTime? lastPacketTime;

  bool get isConnected => _isConnected;
  String get statusText => _statusText;
  String get connectedPortPath => _connectedPortPath;

  // --- Aggregate / Backwards-Compatible Getters ---
  PressResult get currentPress {
    if (sets.any((s) => s.currentPress == PressResult.full)) {
      return PressResult.full;
    }
    if (sets.any((s) => s.currentPress == PressResult.half)) {
      return PressResult.half;
    }
    return PressResult.none;
  }

  bool get nfcConfirmed => sets.any((s) => s.nfcConfirmed);

  double get combinedDepthPct => sets
      .map((s) => s.combinedDepthPct)
      .fold(0.0, (prev, val) => val > prev ? val : prev);

  Future<void> connect() async {
    if (_isConnected) return;

    try {
      final ports = await FlSerial.availablePorts();
      if (ports.isEmpty) {
        _statusText = 'No serial ports found. Check USB connection.';
        notifyListeners();
        return;
      }

      final targetPort = ports.first;
      final config = SerialConfig(baudRate: 115200);

      _serialPort ??= FlSerial();
      final success = await _serialPort!.open(targetPort.path, config);

      if (!success) {
        _statusText = 'Failed to open port ${targetPort.path}';
        notifyListeners();
        return;
      }

      _isConnected = true;
      _connectedPortPath = targetPort.path;
      _statusText = 'Connected to ${targetPort.path}';
      _rxBuffer = '';
      notifyListeners();

      await _subscription?.cancel();
      _subscription = _serialPort!.events.listen(
        (event) {
          if (event.type == SerialEventType.data && event.data != null) {
            _handleIncomingBytes(event.data!);
          }
        },
        onError: (error) {
          _statusText = 'Stream Error: $error';
          notifyListeners();
        },
      );
    } catch (e) {
      _statusText = 'Connection failed: $e';
      notifyListeners();
    }
  }

  Future<void> disconnect() async {
    await _subscription?.cancel();
    _subscription = null;
    try {
      _serialPort?.close();
    } catch (_) {}
    _isConnected = false;
    _connectedPortPath = '';
    _statusText = 'Disconnected. Tap Connect Port to reconnect.';
    for (final s in sets) {
      s.resetState();
    }
    notifyListeners();
  }

  void _handleIncomingBytes(List<int> bytes) {
    final chunk = utf8.decode(bytes, allowMalformed: true);
    _rxBuffer += chunk;

    while (_rxBuffer.contains('\n')) {
      final idx = _rxBuffer.indexOf('\n');
      final line = _rxBuffer.substring(0, idx).trim();
      _rxBuffer = _rxBuffer.substring(idx + 1);

      if (line.startsWith('{') && line.endsWith('}')) {
        _parseJsonLine(line);
      }
    }
  }

  void _parseJsonLine(String line) {
    try {
      final decoded = jsonDecode(line);
      if (decoded is! Map<String, dynamic>) return;

      // Format A: Nested list {"sets": [ {hall_raw, ...}, ... ]} or {"channels": [...]}
      final dynamic listField = decoded['sets'] ?? decoded['channels'];
      if (listField is List) {
        for (int i = 0; i < sets.length && i < listField.length; i++) {
          final item = listField[i];
          if (item is Map<String, dynamic>) {
            _applyMapToSet(sets[i], item);
          }
        }
      } else if (decoded.containsKey('hall_raw_1') ||
          decoded.containsKey('fsr_raw_1') ||
          decoded.containsKey('nfc_uid_1')) {
        // Format B: Flat 1-based indexed keys (hall_raw_1 .. hall_raw_4)
        for (int i = 0; i < sets.length; i++) {
          final n = i + 1;
          final s = sets[i];
          s.hallRaw = (decoded['hall_raw_$n'] as num?)?.toInt() ?? s.hallRaw;
          s.hallAvg = (decoded['hall_avg_$n'] as num?)?.toDouble() ??
              s.hallRaw.toDouble();
          s.hallVoltageMv =
              (decoded['hall_v_$n'] as num?)?.toDouble() ?? s.hallVoltageMv;

          s.fsrRaw = (decoded['fsr_raw_$n'] as num?)?.toInt() ?? s.fsrRaw;
          s.fsrAvg = (decoded['fsr_avg_$n'] as num?)?.toDouble() ??
              s.fsrRaw.toDouble();
          s.fsrVoltageMv =
              (decoded['fsr_v_$n'] as num?)?.toDouble() ?? s.fsrVoltageMv;

          if (decoded.containsKey('nfc_uid_$n')) {
            s.nfcUid = (decoded['nfc_uid_$n'] ?? 'None').toString().trim();
          }
          s.evaluatePressState();
        }
      } else {
        // Format C: Legacy single-set payload -> maps to Set 1
        _applyMapToSet(sets[0], decoded);
      }

      lastPacketTime = DateTime.now();
      notifyListeners();
    } catch (_) {
      // Ignore malformed fragments
    }
  }

  void _applyMapToSet(SensorSetData s, Map<String, dynamic> map) {
    s.hallRaw = (map['hall_raw'] as num?)?.toInt() ?? s.hallRaw;
    s.hallAvg = (map['hall_avg'] as num?)?.toDouble() ?? s.hallRaw.toDouble();
    s.hallVoltageMv = (map['hall_v'] as num?)?.toDouble() ?? s.hallVoltageMv;

    s.fsrRaw = (map['fsr_raw'] as num?)?.toInt() ?? s.fsrRaw;
    s.fsrAvg = (map['fsr_avg'] as num?)?.toDouble() ?? s.fsrRaw.toDouble();
    s.fsrVoltageMv = (map['fsr_v'] as num?)?.toDouble() ?? s.fsrVoltageMv;

    if (map.containsKey('nfc_uid')) {
      s.nfcUid = (map['nfc_uid'] ?? 'None').toString().trim();
    }
    s.evaluatePressState();
  }
}