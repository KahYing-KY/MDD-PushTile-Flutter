import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import '../main.dart';
import 'push_input.dart';
import 'training_history_service.dart';
import 'training_session.dart';

// ===========================================================================
// MRC Scale & Random Forest Adaptive Difficulty Engine (library-private)
// ===========================================================================
enum _MrcLevel {
  mrc3(3, 'MRC 3', 'Against Gravity',
      'Target hold time: 0.6s | Moderate resistance'),
  mrc4(4, 'MRC 4', 'Against Resistance',
      'Target hold time: 0.8s | Increased muscle resistance'),
  mrc5(5, 'MRC 5', 'Normal Strength',
      'Target hold time: 1.0s | Maximum endurance and muscle force');

  final int level;
  final String label;
  final String description;
  final String details;

  const _MrcLevel(this.level, this.label, this.description, this.details);
}

class _PatientPerformanceFeatures {
  final double completionRate;
  final double fullPressRatio;
  final double halfPressRatio;
  final double noPressRatio;
  final double accuracy;
  final double comboRatio;
  final int currentMrcLevel;

  _PatientPerformanceFeatures({
    required this.completionRate,
    required this.fullPressRatio,
    required this.halfPressRatio,
    required this.noPressRatio,
    required this.accuracy,
    required this.comboRatio,
    required this.currentMrcLevel,
  });
}

class _DecisionTreeNode {
  final String? feature;
  final double? threshold;
  final _DecisionTreeNode? left;
  final _DecisionTreeNode? right;
  final int? predictedLevelDelta;

  _DecisionTreeNode({
    this.feature,
    this.threshold,
    this.left,
    this.right,
    this.predictedLevelDelta,
  });

  bool get isLeaf => predictedLevelDelta != null;

  int predict(_PatientPerformanceFeatures f) {
    if (isLeaf) return predictedLevelDelta!;
    final double val = switch (feature) {
      'completionRate' => f.completionRate,
      'fullPressRatio' => f.fullPressRatio,
      'halfPressRatio' => f.halfPressRatio,
      'noPressRatio' => f.noPressRatio,
      'accuracy' => f.accuracy,
      'comboRatio' => f.comboRatio,
      _ => 0.0,
    };
    if (threshold != null && val >= threshold!) {
      return right?.predict(f) ?? 0;
    }
    return left?.predict(f) ?? 0;
  }
}

class _RandomForestResult {
  final _MrcLevel recommendedMrcLevel;
  final double progressToNextLevel;
  final int votesUp;
  final int votesStay;
  final int votesDown;
  final String summaryHeadline;
  final List<String> clinicalReasons;

  _RandomForestResult({
    required this.recommendedMrcLevel,
    required this.progressToNextLevel,
    required this.votesUp,
    required this.votesStay,
    required this.votesDown,
    required this.summaryHeadline,
    this.clinicalReasons = const <String>[],
  });
}

class _RandomForestClassifier {
  final List<_DecisionTreeNode> _trees = [];

  _RandomForestClassifier() {
    _trees.add(_DecisionTreeNode(
      feature: 'completionRate',
      threshold: 0.80,
      right: _DecisionTreeNode(
        feature: 'fullPressRatio',
        threshold: 0.65,
        right: _DecisionTreeNode(predictedLevelDelta: 1),
        left: _DecisionTreeNode(predictedLevelDelta: 0),
      ),
      left: _DecisionTreeNode(
        feature: 'noPressRatio',
        threshold: 0.35,
        right: _DecisionTreeNode(predictedLevelDelta: -1),
        left: _DecisionTreeNode(predictedLevelDelta: 0),
      ),
    ));

    _trees.add(_DecisionTreeNode(
      feature: 'fullPressRatio',
      threshold: 0.70,
      right: _DecisionTreeNode(
        feature: 'accuracy',
        threshold: 0.80,
        right: _DecisionTreeNode(predictedLevelDelta: 1),
        left: _DecisionTreeNode(predictedLevelDelta: 0),
      ),
      left: _DecisionTreeNode(
        feature: 'fullPressRatio',
        threshold: 0.30,
        right: _DecisionTreeNode(predictedLevelDelta: 0),
        left: _DecisionTreeNode(predictedLevelDelta: -1),
      ),
    ));

    _trees.add(_DecisionTreeNode(
      feature: 'comboRatio',
      threshold: 0.60,
      right: _DecisionTreeNode(
        feature: 'completionRate',
        threshold: 0.75,
        right: _DecisionTreeNode(predictedLevelDelta: 1),
        left: _DecisionTreeNode(predictedLevelDelta: 0),
      ),
      left: _DecisionTreeNode(
        feature: 'completionRate',
        threshold: 0.40,
        right: _DecisionTreeNode(predictedLevelDelta: 0),
        left: _DecisionTreeNode(predictedLevelDelta: -1),
      ),
    ));

    _trees.add(_DecisionTreeNode(
      feature: 'accuracy',
      threshold: 0.85,
      right: _DecisionTreeNode(
        feature: 'fullPressRatio',
        threshold: 0.50,
        right: _DecisionTreeNode(predictedLevelDelta: 1),
        left: _DecisionTreeNode(predictedLevelDelta: 0),
      ),
      left: _DecisionTreeNode(
        feature: 'noPressRatio',
        threshold: 0.40,
        right: _DecisionTreeNode(predictedLevelDelta: -1),
        left: _DecisionTreeNode(predictedLevelDelta: 0),
      ),
    ));

    _trees.add(_DecisionTreeNode(
      feature: 'noPressRatio',
      threshold: 0.15,
      left: _DecisionTreeNode(
        feature: 'completionRate',
        threshold: 0.85,
        right: _DecisionTreeNode(predictedLevelDelta: 1),
        left: _DecisionTreeNode(predictedLevelDelta: 0),
      ),
      right: _DecisionTreeNode(
        feature: 'noPressRatio',
        threshold: 0.45,
        right: _DecisionTreeNode(predictedLevelDelta: -1),
        left: _DecisionTreeNode(predictedLevelDelta: 0),
      ),
    ));
  }

  _RandomForestResult predict(_PatientPerformanceFeatures features) {
    int upVotes = 0, stayVotes = 0, downVotes = 0;
    for (final tree in _trees) {
      final d = tree.predict(features);
      if (d > 0) {
        upVotes++;
      } else if (d == 0) {
        stayVotes++;
      } else {
        downVotes++;
      }
    }

    int delta = 0;
    if (upVotes > stayVotes && upVotes > downVotes) {
      delta = 1;
    } else if (downVotes > stayVotes && downVotes > upVotes) {
      delta = -1;
    }

    final nextLevelInt = (features.currentMrcLevel + delta).clamp(3, 5).toInt();
    final recommended = _MrcLevel.values.firstWhere(
      (l) => l.level == nextLevelInt,
      orElse: () => _MrcLevel.mrc3,
    );

    final proficiency = (features.completionRate * 0.35) +
        (features.fullPressRatio * 0.40) +
        (features.accuracy * 0.25);
    final progress =
        (proficiency * 0.5 + (upVotes / _trees.length) * 0.5).clamp(0.0, 1.0);

    final fullPct = (features.fullPressRatio * 100).toStringAsFixed(0);
    final accPct = (features.accuracy * 100).toStringAsFixed(0);
    final missPct = (features.noPressRatio * 100).toStringAsFixed(0);

    final reasons = <String>[];
    String headline;
    if (delta > 0) {
      headline = 'Promoted to Next Strength Tier';
      reasons.add('Sustained force reached $fullPct% full presses (>65%).');
      reasons.add('Treasure & hazard navigation accuracy reached $accPct%.');
      reasons.add('$upVotes of 5 decision trees voted to increase resistance.');
    } else if (delta < 0) {
      headline = 'Reduced Target Hold to Support Motor Control';
      if (features.noPressRatio > 0.35) {
        reasons.add('Early releases detected ($missPct% incomplete presses).');
      }
      if (features.fullPressRatio < 0.35) {
        reasons.add('Full press rate ($fullPct%) below current tier target.');
      }
      reasons.add('$downVotes of 5 decision trees voted to ease hold time.');
    } else {
      headline = 'Maintain Current Level for Consolidation';
      reasons.add('Steady navigation ($accPct% object accuracy).');
      reasons.add('Full presses ($fullPct%) progressing toward tier goal.');
      reasons.add('$stayVotes of 5 decision trees recommended consolidating.');
    }

    return _RandomForestResult(
      recommendedMrcLevel: recommended,
      progressToNextLevel: progress,
      votesUp: upVotes,
      votesStay: stayVotes,
      votesDown: downVotes,
      summaryHeadline: headline,
      clinicalReasons: List.unmodifiable(reasons),
    );
  }
}

// ===========================================================================
// Fox Treasure & Grocery Quest Domain Models + Visual Effect Entities
// ===========================================================================
enum _GamePhase { setup, playing, done }

enum _TileKind { grass, path, hedge, pond, bridge }

enum _KeyColor {
  red('Ruby Red', 'R', Color(0xFFE53935), Color(0xFFFFCDD2)),
  blue('Sapphire Blue', 'B', Color(0xFF1E88E5), Color(0xFFBBDEFB)),
  green('Emerald Green', 'G', Color(0xFF2E7D32), Color(0xFFC8E6C9)),
  purple('Amethyst Purple', 'P', Color(0xFF8E24AA), Color(0xFFE1BEE7));

  final String label;
  final String shortCode;
  final Color color;
  final Color tint;

  const _KeyColor(this.label, this.shortCode, this.color, this.tint);
}

enum _GroceryKind {
  apple('Crisp Apple', Color(0xFFD32F2F)),
  carrot('Fresh Carrot', Color(0xFFEF6C00)),
  honey('Honey Jar', Color(0xFFF9A825)),
  bread('Warm Baguette', Color(0xFFBC6C25)),
  milk('Milk Bottle', Color(0xFF0288D1)),
  cheese('Cheese Wedge', Color(0xFFFBC02D));

  final String name;
  final Color color;

  const _GroceryKind(this.name, this.color);
}

enum _MapObjType { key, chest, bomb, firecracker, clock, grocery }

enum _MoveDir {
  left(0, -1, 0, 'LEFT', 'T1', '1 / ← / A', Icons.arrow_back_rounded),
  up(1, 0, -1, 'UP', 'T2', '2 / ↑ / W', Icons.arrow_upward_rounded),
  down(2, 0, 1, 'DOWN', 'T3', '3 / ↓ / S', Icons.arrow_downward_rounded),
  right(3, 1, 0, 'RIGHT', 'T4', '4 / → / D', Icons.arrow_forward_rounded);

  final int cell;
  final int dx;
  final int dy;
  final String label;
  final String tileTag;
  final String keysHint;
  final IconData icon;

  const _MoveDir(
    this.cell,
    this.dx,
    this.dy,
    this.label,
    this.tileTag,
    this.keysHint,
    this.icon,
  );

  static _MoveDir? fromCell(int cell) {
    for (final d in values) {
      if (d.cell == cell) return d;
    }
    return null;
  }

  static _MoveDir? fromDynamic(dynamic raw) {
    if (raw is int) return fromCell(raw);
    if (raw is num) return fromCell(raw.toInt());
    if (raw is String) {
      final s = raw.trim().toLowerCase();
      switch (s) {
        case '0':
        case 'left':
        case 'l':
        case 'west':
        case 'w':
          return _MoveDir.left;
        case '1':
        case 'up':
        case 'u':
        case 'north':
        case 'n':
          return _MoveDir.up;
        case '2':
        case 'down':
        case 'd':
        case 'south':
        case 's':
          return _MoveDir.down;
        case '3':
        case 'right':
        case 'r':
        case 'east':
        case 'e':
          return _MoveDir.right;
      }
    }
    return null;
  }
}

class _MapObject {
  final String uid;
  final _MapObjType type;
  final int x;
  final int y;
  final _KeyColor? keyColor;
  final _GroceryKind? groceryKind;
  bool collected = false;

  _MapObject({
    required this.uid,
    required this.type,
    required this.x,
    required this.y,
    this.keyColor,
    this.groceryKind,
  });

  bool get isHazard =>
      type == _MapObjType.bomb || type == _MapObjType.firecracker;

  int get zone => (y ~/ 5) * 3 + (x ~/ 5) + 1;
}

class _GroceryTask {
  final _GroceryKind kind;
  final int requiredCount;
  int collectedCount;

  _GroceryTask({
    required this.kind,
    required this.requiredCount,
    this.collectedCount = 0,
  });

  bool get done => collectedCount >= requiredCount;
}

class _FloatingPopup {
  final double worldX;
  final double worldY;
  final String text;
  final Color color;
  double age;
  final double lifetime;

  _FloatingPopup({
    required this.worldX,
    required this.worldY,
    required this.text,
    required this.color,
    this.age = 0.0,
    this.lifetime = 0.95,
  });

  bool get expired => age >= lifetime;
}

class _BurstParticle {
  double worldX;
  double worldY;
  double vx;
  double vy;
  final Color color;
  final double size;
  double age;
  final double lifetime;

  _BurstParticle({
    required this.worldX,
    required this.worldY,
    required this.vx,
    required this.vy,
    required this.color,
    required this.size,
    this.age = 0.0,
    this.lifetime = 0.65,
  });

  bool get expired => age >= lifetime;
}

PressResult _classifyHoldRatio(double heldSeconds, double targetDuration) {
  if (targetDuration <= 0) return PressResult.none;
  final ratio = heldSeconds / targetDuration;
  if (ratio >= 0.90) return PressResult.full;
  if (ratio >= 0.45) return PressResult.half;
  return PressResult.none;
}

// ===========================================================================
// Main Screen: Treasure Hunt V2 (Fox Quest — HTTP Sensor, 4-Tile Mode)
// ===========================================================================
class TreasureHuntV2SensorScreen extends StatefulWidget {
  const TreasureHuntV2SensorScreen({super.key});

  @override
  State<TreasureHuntV2SensorScreen> createState() =>
      _TreasureHuntV2SensorScreenState();
}

class _TreasureHuntV2SensorScreenState extends State<TreasureHuntV2SensorScreen>
    with SingleTickerProviderStateMixin {
  static const int gridSize = 15; // 3x3 park zones of 5x5 tiles
  static const int maxLevels = 3;
  static const double maxClockSec = 120.0; // 12 lantern lights x 10s
  static const Point<int> spawnPos = Point(2, 2);

  static const _sensorEndpoint = 'http://127.0.0.1:5051/api/sensors';
  static const _nfcEndpoint = 'http://10.89.252.162:5051/api/nfc';
  static const _expectedNfcUid = '43 9E 0A 97';

  // Optional 4-tag NFC UID -> Direction mapping (add your physical tag UIDs)
  static const Map<String, _MoveDir> _nfcDirectionMap = {
    // 'AA BB CC 01': _MoveDir.left,
    // 'AA BB CC 02': _MoveDir.up,
    // 'AA BB CC 03': _MoveDir.down,
    // 'AA BB CC 04': _MoveDir.right,
  };

  late final Ticker _ticker;
  final PushController _input = PushController();
  final Random _rng = Random();
  final PressStats _stats = PressStats();
  final _RandomForestClassifier _rfClassifier = _RandomForestClassifier();

  // HTTP Hall/FSR & NFC polling state (supports 1-sensor & 4-tile JSON)
  Timer? _sensorTimer;
  bool _sensorBusy = false;
  bool _sensorConnected = false;
  bool _sensorSawRelease = false;
  bool _sensorInPress = false;
  double _sensorPeakDepth = 0.0;
  double _sensorDepth = 0.0;
  int? _sensorHallRaw;
  int? _sensorFsrRaw;
  String _sensorState = 'waiting';
  _MoveDir? _sensorPressDir;
  String _lastSensorRouteLabel = 'Manual';

  Timer? _nfcTimer;
  bool _nfcBusy = false;
  bool _nfcConnected = false;
  int? _lastNfcEventId;
  String _nfcUid = '';
  String _nfcError = '';

  // 4-tile directional controls, scrolling camera & keyboard tracking
  _MoveDir _selectedDir = _MoveDir.right;
  bool _autoAimSensor = false;
  bool _showHintPath = true;
  bool _followCamera = true;
  final Map<int, double> _lanePressStarts = {};
  final Map<int, Set<LogicalKeyboardKey>> _heldKeysByCell = {
    0: <LogicalKeyboardKey>{},
    1: <LogicalKeyboardKey>{},
    2: <LogicalKeyboardKey>{},
    3: <LogicalKeyboardKey>{},
  };

  // Game & clinical state
  _GamePhase _phase = _GamePhase.setup;
  _MrcLevel _mrcLevel = _MrcLevel.mrc3;
  _RandomForestResult? _lastMlResult;
  bool _sessionSaved = false;

  double _elapsedSec = 0.0;
  double _clockSec = maxClockSec;
  Duration _lastTickElapsed = Duration.zero;

  int _level = 1;
  int _levelsCleared = 0;
  int _score = 0;
  int _chestsOpened = 0;
  int _groceriesCollected = 0;
  int _clocksCollected = 0;
  int _hazardsHit = 0;
  int _hazardsHopped = 0;
  int _wrongKeysFound = 0;
  int _totalMoves = 0;
  int _combo = 0;
  int _bestCombo = 0;
  bool _wonAllLevels = false;

  // Logical tile position + smooth visual interpolation & scrolling camera
  int _playerX = spawnPos.x;
  int _playerY = spawnPos.y;
  double _playerVisualX = spawnPos.x.toDouble();
  double _playerVisualY = spawnPos.y.toDouble();
  double _moveFromX = spawnPos.x.toDouble();
  double _moveFromY = spawnPos.y.toDouble();
  double _moveToX = spawnPos.x.toDouble();
  double _moveToY = spawnPos.y.toDouble();
  double _moveProgress = 1.0;
  double _moveDuration = 0.22;
  bool _moveWasHop = false;

  double _cameraX = spawnPos.x + 0.5;
  double _cameraY = spawnPos.y + 0.5;

  final List<_FloatingPopup> _popups = [];
  final List<_BurstParticle> _particles = [];

  // Level-specific quest state
  _KeyColor _requiredKeyColor = _KeyColor.blue;
  bool _hasMatchingKey = false;
  bool _sideQuestBonusAwarded = false;
  Point<int> _chestPos = const Point(12, 12);

  List<List<_TileKind>> _grid = [];
  List<_MapObject> _objects = [];
  List<_GroceryTask> _groceryList = [];
  List<Point<int>> _solutionPath = [];

  String _feedbackText =
      'Hold 4 directional tiles or 1/←/A, 2/↑/W, 3/↓/S, 4/→/D to guide Fox!';
  Color _feedbackColor = const Color(0xFF00695C);

  double get _targetHoldSec {
    switch (_mrcLevel) {
      case _MrcLevel.mrc3:
        return 0.6;
      case _MrcLevel.mrc4:
        return 0.8;
      case _MrcLevel.mrc5:
        return 1.0;
    }
  }

  int get _remainingLights => (_clockSec / 10.0).ceil().clamp(0, 12);
  int get _currentZone => (_playerY ~/ 5) * 3 + (_playerX ~/ 5) + 1;

  bool get _sideQuestDone =>
      _groceryList.isNotEmpty && _groceryList.every((g) => g.done);

  double get _playerHopHeight {
    if (_moveProgress >= 1.0) return 0.0;
    final arc = sin(_moveProgress * pi);
    return _moveWasHop ? arc * 0.56 : arc * 0.16;
  }

  _MoveDir? get _hintDir {
    if (_solutionPath.length <= 1) return null;
    final next = _solutionPath[1];
    final dx = next.x - _playerX;
    final dy = next.y - _playerY;
    for (final d in _MoveDir.values) {
      if (d.dx == dx && d.dy == dy) return d;
    }
    return null;
  }

  _MoveDir get _effectiveSensorDir {
    if (_autoAimSensor) {
      return _hintDir ?? _selectedDir;
    }
    return _selectedDir;
  }

  @override
  void initState() {
    super.initState();
    _input.allowed = const [0, 1, 2, 3];
    _input.onDown = _onInputDown;
    _input.onUp = (cell, _) => _onInputUp(cell);
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);
    _ticker = createTicker(_onTick);
    _buildParkLayout();
    _setupLevel(1);

    _pollSensors();
    _sensorTimer =
        Timer.periodic(const Duration(milliseconds: 120), (_) => _pollSensors());
    _pollNfc();
    _nfcTimer =
        Timer.periodic(const Duration(milliseconds: 200), (_) => _pollNfc());
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
    _sensorTimer?.cancel();
    _nfcTimer?.cancel();
    _ticker.dispose();
    _input.dispose();
    super.dispose();
  }

  // =========================================================================
  // HTTP Sensor & NFC Polling (1-Sensor & 4-Tile Directional Routing)
  // =========================================================================
  (_MoveDir?, double?, String?) _extractHttpTileReading(
      Map<String, dynamic> data) {
    final tilesRaw = data['tiles'];
    if (tilesRaw is List && tilesRaw.isNotEmpty) {
      double bestDepth = -1.0;
      int bestIdx = -1;
      String? bestState;
      for (int i = 0; i < min(4, tilesRaw.length); i++) {
        final item = tilesRaw[i];
        double d = 0.0;
        String st = 'released';
        if (item is num) {
          d = item.toDouble().clamp(0.0, 1.0);
          st = d >= 0.85
              ? 'full'
              : d >= 0.40
                  ? 'half'
                  : d < 0.20
                      ? 'released'
                      : 'rising';
        } else if (item is Map) {
          st = (item['state'] ?? 'released').toString().toLowerCase();
          if (item['depth'] is num) {
            d = (item['depth'] as num).toDouble().clamp(0.0, 1.0);
          } else {
            d = st == 'full'
                ? 1.0
                : st == 'half'
                    ? 0.6
                    : 0.0;
          }
        }
        if (d > bestDepth) {
          bestDepth = d;
          bestIdx = i;
          bestState = st;
        }
      }
      if (bestIdx >= 0) {
        return (_MoveDir.fromCell(bestIdx), bestDepth, bestState);
      }
    }

    final explicitDir = _MoveDir.fromDynamic(
      data['tile'] ??
          data['tile_id'] ??
          data['cell'] ??
          data['dir'] ??
          data['direction'],
    );
    return (explicitDir, null, null);
  }

  Future<void> _pollSensors() async {
    if (_sensorBusy) return;
    _sensorBusy = true;
    try {
      final resp = await http
          .get(Uri.parse(_sensorEndpoint))
          .timeout(const Duration(milliseconds: 800));
      if (resp.statusCode != 200) throw StateError('HTTP ${resp.statusCode}');
      final data = jsonDecode(resp.body);
      if (data is! Map<String, dynamic>) return;

      final (explicitDir, multiDepth, multiState) =
          _extractHttpTileReading(data);

      final state = multiState ??
          (data['state'] ?? 'released').toString().toLowerCase();
      final depth = multiDepth ??
          ((data['depth'] is num)
              ? (data['depth'] as num).toDouble().clamp(0.0, 1.0)
              : (state == 'full'
                  ? 1.0
                  : state == 'half'
                      ? 0.6
                      : 0.0));
      final hallRaw =
          data['hall_raw'] is num ? (data['hall_raw'] as num).toInt() : null;
      final fsrRaw =
          data['fsr_raw'] is num ? (data['fsr_raw'] as num).toInt() : null;

      final routedDir = explicitDir ?? _effectiveSensorDir;
      final routeLabel = explicitDir != null
          ? 'HW Tile ${explicitDir.label}'
          : (_autoAimSensor
              ? 'Auto-Aim ${routedDir.label}'
              : 'Manual ${routedDir.label}');

      if (!mounted) return;
      setState(() {
        _sensorConnected = true;
        _sensorState = state;
        _sensorDepth = depth;
        _sensorHallRaw = hallRaw;
        _sensorFsrRaw = fsrRaw;
        _lastSensorRouteLabel = routeLabel;
        if (explicitDir != null && state != 'released') {
          _selectedDir = explicitDir;
        }
      });

      if (_phase != _GamePhase.playing) return;

      if (state == 'released') {
        if (_sensorInPress && _sensorSawRelease) {
          final peak = _sensorPeakDepth;
          final pressDir = _sensorPressDir ?? routedDir;
          _sensorInPress = false;
          _sensorPeakDepth = 0.0;
          _sensorPressDir = null;
          if (peak >= 0.85) {
            _handleResolvedPress(PressResult.full,
                dir: pressDir, source: 'Sensor');
          } else if (peak >= 0.40) {
            _handleResolvedPress(PressResult.half,
                dir: pressDir, source: 'Sensor');
          } else {
            _handleResolvedPress(PressResult.none,
                dir: pressDir, source: 'Sensor');
          }
        }
        _sensorSawRelease = true;
      } else if (_sensorSawRelease) {
        if (!_sensorInPress) {
          _sensorPressDir = routedDir;
        } else if (explicitDir != null && depth > _sensorPeakDepth) {
          _sensorPressDir = explicitDir;
        }
        _sensorInPress = true;
        if (depth > _sensorPeakDepth) _sensorPeakDepth = depth;
      }
    } catch (_) {
      if (mounted && _sensorConnected) {
        setState(() {
          _sensorConnected = false;
          _sensorState = 'offline';
        });
      }
    } finally {
      _sensorBusy = false;
    }
  }

  Future<void> _pollNfc() async {
    if (_nfcBusy) return;
    _nfcBusy = true;
    try {
      final resp = await http
          .get(Uri.parse(_nfcEndpoint))
          .timeout(const Duration(seconds: 2));
      if (resp.statusCode != 200) throw StateError('HTTP ${resp.statusCode}');
      final data = jsonDecode(resp.body);
      if (data is! Map<String, dynamic>) return;

      final eventId =
          data['event_id'] is num ? (data['event_id'] as num).toInt() : null;
      final uid = (data['uid'] ?? data['nfc_uid'] ?? '').toString().trim();
      final explicitNfcDir = _MoveDir.fromDynamic(
        data['tile'] ??
            data['tile_id'] ??
            data['cell'] ??
            data['dir'] ??
            data['direction'],
      );

      if (!mounted) return;
      setState(() {
        _nfcConnected = true;
        _nfcUid = uid;
        _nfcError = '';
      });

      if (eventId != null && eventId != _lastNfcEventId) {
        final isInitialSync = _lastNfcEventId == null;
        _lastNfcEventId = eventId;
        final upperUid = uid.toUpperCase();
        final mappedDir = explicitNfcDir ?? _nfcDirectionMap[upperUid];
        final isAuthorizedTag =
            mappedDir != null || uid.isEmpty || upperUid == _expectedNfcUid;
        if (!isInitialSync && _phase == _GamePhase.playing && isAuthorizedTag) {
          _handleResolvedPress(
            PressResult.full,
            dir: mappedDir ?? _effectiveSensorDir,
            source: 'NFC',
          );
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _nfcConnected = false;
          _nfcError = e.toString();
        });
      }
    } finally {
      _nfcBusy = false;
    }
  }

  // =========================================================================
  // Direct Global Keyboard Mapping (1/2/3/4, WASD, and Arrow Keys)
  // =========================================================================
  int? _logicalKeyToCell(LogicalKeyboardKey key) {
    if (key == LogicalKeyboardKey.digit1 ||
        key == LogicalKeyboardKey.numpad1 ||
        key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.keyA) {
      return _MoveDir.left.cell;
    }
    if (key == LogicalKeyboardKey.digit2 ||
        key == LogicalKeyboardKey.numpad2 ||
        key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.keyW) {
      return _MoveDir.up.cell;
    }
    if (key == LogicalKeyboardKey.digit3 ||
        key == LogicalKeyboardKey.numpad3 ||
        key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.keyS) {
      return _MoveDir.down.cell;
    }
    if (key == LogicalKeyboardKey.digit4 ||
        key == LogicalKeyboardKey.numpad4 ||
        key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.keyD) {
      return _MoveDir.right.cell;
    }
    return null;
  }

  bool _handleHardwareKey(KeyEvent event) {
    if (_phase != _GamePhase.playing) return false;
    final cell = _logicalKeyToCell(event.logicalKey);
    if (cell == null) return false;

    if (event is KeyRepeatEvent) return true;

    final set = _heldKeysByCell[cell]!;
    if (event is KeyDownEvent) {
      if (set.contains(event.logicalKey)) return true;
      set.add(event.logicalKey);
      _onInputDown(cell);
      return true;
    }

    if (event is KeyUpEvent) {
      set.remove(event.logicalKey);
      if (set.isEmpty) {
        _onInputUp(cell);
      }
      return true;
    }
    return false;
  }

  // =========================================================================
  // 3x3 Meadow & Garden Park Layout + Level Generation
  // =========================================================================
  void _buildParkLayout() {
    _grid = List.generate(
      gridSize,
      (_) => List.generate(gridSize, (_) => _TileKind.path),
    );

    for (int y = 0; y < gridSize; y++) {
      for (int x = 0; x < gridSize; x++) {
        final isOuterBorder =
            x == 0 || y == 0 || x == gridSize - 1 || y == gridSize - 1;
        final isZoneDivider = x == 5 || x == 10 || y == 5 || y == 10;
        if (isOuterBorder || isZoneDivider) {
          _grid[y][x] = _TileKind.hedge;
        }
      }
    }

    const bridges = <Point<int>>[
      Point(5, 2), Point(10, 2),
      Point(5, 7), Point(10, 7),
      Point(5, 12), Point(10, 12),
      Point(2, 5), Point(7, 5), Point(12, 5),
      Point(2, 10), Point(7, 10), Point(12, 10),
    ];
    for (final p in bridges) {
      _grid[p.y][p.x] = _TileKind.bridge;
    }

    const ponds = <Point<int>>[
      Point(3, 3), Point(8, 3), Point(13, 1), Point(1, 8),
      Point(8, 8), Point(13, 8), Point(1, 13), Point(7, 13),
    ];
    for (final p in ponds) {
      _grid[p.y][p.x] = _TileKind.pond;
    }

    const grassSpots = <Point<int>>[
      Point(4, 1), Point(6, 1), Point(9, 1), Point(11, 3),
      Point(3, 6), Point(6, 9), Point(11, 6), Point(4, 11),
      Point(6, 13), Point(9, 11), Point(11, 13),
    ];
    for (final p in grassSpots) {
      _grid[p.y][p.x] = _TileKind.grass;
    }
  }

  bool _isWalkable(int x, int y) {
    if (x < 0 || y < 0 || x >= gridSize || y >= gridSize) return false;
    final t = _grid[y][x];
    return t == _TileKind.path ||
        t == _TileKind.grass ||
        t == _TileKind.bridge;
  }

  void _snapVisualToPlayer() {
    _playerVisualX = _playerX.toDouble();
    _playerVisualY = _playerY.toDouble();
    _moveFromX = _playerVisualX;
    _moveFromY = _playerVisualY;
    _moveToX = _playerVisualX;
    _moveToY = _playerVisualY;
    _moveProgress = 1.0;
    _moveWasHop = false;
    _cameraX = _playerVisualX + 0.5;
    _cameraY = _playerVisualY + 0.5;
  }

  void _startPlayerGlide({required bool isHop}) {
    _moveFromX = _playerVisualX;
    _moveFromY = _playerVisualY;
    _moveToX = _playerX.toDouble();
    _moveToY = _playerY.toDouble();
    _moveProgress = 0.0;
    _moveDuration = isHop ? 0.28 : 0.19;
    _moveWasHop = isHop;
  }

  void _spawnPopup(double wx, double wy, String text, Color color) {
    _popups.add(_FloatingPopup(
      worldX: wx,
      worldY: wy,
      text: text,
      color: color,
    ));
  }

  void _spawnBurst(double wx, double wy, Color primary, {int count = 14}) {
    final palette = [
      primary,
      const Color(0xFFFFD54F),
      const Color(0xFFFF8A80),
      Colors.white,
    ];
    for (int i = 0; i < count; i++) {
      final angle = (i / count) * 2 * pi + _rng.nextDouble() * 0.4;
      final speed = 1.4 + _rng.nextDouble() * 2.2;
      _particles.add(_BurstParticle(
        worldX: wx,
        worldY: wy,
        vx: cos(angle) * speed,
        vy: sin(angle) * speed,
        color: palette[i % palette.length],
        size: 3.0 + _rng.nextDouble() * 3.5,
      ));
    }
  }

  void _setupLevel(int levelNum) {
    _level = levelNum;
    _playerX = spawnPos.x;
    _playerY = spawnPos.y;
    _snapVisualToPlayer();
    _popups.clear();
    _particles.clear();
    _selectedDir = _MoveDir.right;
    _hasMatchingKey = false;
    _sideQuestBonusAwarded = false;
    _objects = [];
    _groceryList = [];

    // Pick chest position in a far zone
    const chestSpots = [Point(12, 12), Point(12, 2), Point(2, 12)];
    _chestPos = chestSpots[(levelNum - 1) % chestSpots.length];

    // Pick which colored key opens this level's chest
    final allColors = List<_KeyColor>.from(_KeyColor.values)..shuffle(_rng);
    _requiredKeyColor = allColors.first;

    final spawnPool = <Point<int>>[];
    for (int y = 1; y < gridSize - 1; y++) {
      for (int x = 1; x < gridSize - 1; x++) {
        if (!_isWalkable(x, y)) continue;
        if (x == spawnPos.x && y == spawnPos.y) continue;
        if (x == _chestPos.x && y == _chestPos.y) continue;
        if (_grid[y][x] == _TileKind.bridge) continue;
        // Keep tiles immediately next to spawn clear of hazards/objects
        if ((x - spawnPos.x).abs() + (y - spawnPos.y).abs() <= 1) continue;
        spawnPool.add(Point(x, y));
      }
    }
    spawnPool.shuffle(_rng);

    int uid = 0;
    Point<int>? takeSpot({bool avoidNearChest = false}) {
      if (spawnPool.isEmpty) return null;
      if (avoidNearChest) {
        final idx = spawnPool.indexWhere(
          (p) => (p.x - _chestPos.x).abs() + (p.y - _chestPos.y).abs() > 2,
        );
        if (idx >= 0) return spawnPool.removeAt(idx);
      }
      return spawnPool.removeLast();
    }

    // 1. Place Final Locked Treasure Chest
    _objects.add(_MapObject(
      uid: 'chest_${uid++}',
      type: _MapObjType.chest,
      x: _chestPos.x,
      y: _chestPos.y,
      keyColor: _requiredKeyColor,
    ));

    // 2. Place Colored Keys (1 matching + 2..3 decoy colors)
    final keyCount = min(_KeyColor.values.length, 2 + levelNum);
    for (int i = 0; i < keyCount; i++) {
      final pos = takeSpot(avoidNearChest: true);
      if (pos != null) {
        _objects.add(_MapObject(
          uid: 'key_${uid++}',
          type: _MapObjType.key,
          x: pos.x,
          y: pos.y,
          keyColor: allColors[i],
        ));
      }
    }

    // 3. Place Grocery Side Quest Items
    final shuffledGroceries = List<_GroceryKind>.from(_GroceryKind.values)
      ..shuffle(_rng);
    final groceryTypeCount = switch (levelNum) {
      1 => 3,
      2 => 4,
      _ => 5,
    };
    for (int i = 0; i < groceryTypeCount; i++) {
      final kind = shuffledGroceries[i];
      _groceryList.add(_GroceryTask(kind: kind, requiredCount: 1));
      final pos = takeSpot();
      if (pos != null) {
        _objects.add(_MapObject(
          uid: 'groc_${uid++}',
          type: _MapObjType.grocery,
          x: pos.x,
          y: pos.y,
          groceryKind: kind,
        ));
      }
    }

    // 4. Place Booster Clocks (+15s)
    final clockCount = 2 + (levelNum >= 2 ? 1 : 0);
    for (int i = 0; i < clockCount; i++) {
      final pos = takeSpot();
      if (pos != null) {
        _objects.add(_MapObject(
          uid: 'clock_${uid++}',
          type: _MapObjType.clock,
          x: pos.x,
          y: pos.y,
        ));
      }
    }

    // 5. Place Bombs & Firecrackers (avoid blocking chest entrance)
    final hazardCount = 5 + levelNum * 2;
    for (int i = 0; i < hazardCount; i++) {
      final pos = takeSpot(avoidNearChest: true);
      if (pos != null) {
        _objects.add(_MapObject(
          uid: 'haz_${uid++}',
          type: i.isEven ? _MapObjType.bomb : _MapObjType.firecracker,
          x: pos.x,
          y: pos.y,
        ));
      }
    }

    _recomputeRoute();
  }

  _MapObject? _objectAt(int x, int y) {
    for (final obj in _objects) {
      if (!obj.collected && obj.x == x && obj.y == y) return obj;
    }
    return null;
  }

  List<Point<int>> _bfsPath(
    Point<int> start,
    Point<int> goal, {
    bool avoidHazards = true,
  }) {
    if (start == goal) return [start];
    final queue = <Point<int>>[start];
    final cameFrom = <Point<int>, Point<int>?>{start: null};
    const dirs = [Point(1, 0), Point(-1, 0), Point(0, 1), Point(0, -1)];

    while (queue.isNotEmpty) {
      final curr = queue.removeAt(0);
      if (curr == goal) break;
      for (final d in dirs) {
        final next = Point(curr.x + d.x, curr.y + d.y);
        if (!_isWalkable(next.x, next.y) || cameFrom.containsKey(next)) {
          continue;
        }
        if (avoidHazards && next != goal) {
          final obj = _objectAt(next.x, next.y);
          if (obj != null && obj.isHazard) continue;
        }
        cameFrom[next] = curr;
        queue.add(next);
      }
    }

    if (!cameFrom.containsKey(goal)) {
      if (avoidHazards) {
        return _bfsPath(start, goal, avoidHazards: false);
      }
      return [start];
    }

    final path = <Point<int>>[];
    Point<int>? cur = goal;
    while (cur != null) {
      path.add(cur);
      cur = cameFrom[cur];
    }
    return path.reversed.toList();
  }

  void _recomputeRoute() {
    final start = Point(_playerX, _playerY);
    if (_hasMatchingKey) {
      _solutionPath = _bfsPath(start, _chestPos);
      return;
    }

    final targetKey = _objects.where(
      (o) =>
          !o.collected &&
          o.type == _MapObjType.key &&
          o.keyColor == _requiredKeyColor,
    );
    if (targetKey.isNotEmpty) {
      final k = targetKey.first;
      _solutionPath = _bfsPath(start, Point(k.x, k.y));
      return;
    }

    _solutionPath = [start];
  }

  // =========================================================================
  // Game Lifecycle, Smooth Animation Tick & 4-Tile Input Handling
  // =========================================================================
  void _startGame() {
    trainingStarted = true;
    _stats.reset();
    _elapsedSec = 0.0;
    _clockSec = maxClockSec;
    _lastTickElapsed = Duration.zero;
    _lanePressStarts.clear();
    for (final s in _heldKeysByCell.values) {
      s.clear();
    }
    _score = 0;
    _levelsCleared = 0;
    _chestsOpened = 0;
    _groceriesCollected = 0;
    _clocksCollected = 0;
    _hazardsHit = 0;
    _hazardsHopped = 0;
    _wrongKeysFound = 0;
    _totalMoves = 0;
    _combo = 0;
    _bestCombo = 0;
    _wonAllLevels = false;
    _sessionSaved = false;
    _lastMlResult = null;
    _sensorInPress = false;
    _sensorPeakDepth = 0.0;
    _sensorPressDir = null;

    _setupLevel(1);
    setState(() {
      _phase = _GamePhase.playing;
      _feedbackText =
          'Level 1: Find the ${_requiredKeyColor.label} Key to unlock the Treasure Chest! Grab groceries & clocks along the way.';
      _feedbackColor = kTeal;
    });
    if (!_ticker.isActive) _ticker.start();
  }

  void _onTick(Duration elapsed) {
    if (_phase != _GamePhase.playing) return;
    final dt = (elapsed - _lastTickElapsed).inMilliseconds / 1000.0;
    _lastTickElapsed = elapsed;
    if (dt <= 0 || dt > 0.5) return;

    _elapsedSec += dt;
    _clockSec = (_clockSec - dt).clamp(0.0, maxClockSec);

    // Smooth Fox tile-to-tile glide & hop animation
    if (_moveProgress < 1.0) {
      _moveProgress = (_moveProgress + dt / _moveDuration).clamp(0.0, 1.0);
      final eased = Curves.easeOutCubic.transform(_moveProgress);
      _playerVisualX = _moveFromX + (_moveToX - _moveFromX) * eased;
      _playerVisualY = _moveFromY + (_moveToY - _moveFromY) * eased;
    } else {
      _playerVisualX = _playerX.toDouble();
      _playerVisualY = _playerY.toDouble();
    }

    // Smooth scrolling camera centered on Fox
    final followAlpha = 1.0 - exp(-6.8 * dt);
    _cameraX += (_playerVisualX + 0.5 - _cameraX) * followAlpha;
    _cameraY += (_playerVisualY + 0.5 - _cameraY) * followAlpha;

    // Update floating score popups & burst particles
    for (final p in _popups) {
      p.age += dt;
    }
    _popups.removeWhere((p) => p.expired);

    for (final pt in _particles) {
      pt.age += dt;
      pt.worldX += pt.vx * dt;
      pt.worldY += pt.vy * dt;
      pt.vx *= pow(0.18, dt).toDouble();
      pt.vy *= pow(0.18, dt).toDouble();
    }
    _particles.removeWhere((pt) => pt.expired);

    if (_clockSec <= 0) {
      _finishGame(completedAll: false, reason: 'Lantern clock ran out!');
      return;
    }
    setState(() {});
  }

  void _onInputDown(int cell) {
    if (_phase != _GamePhase.playing) return;
    if (_lanePressStarts.containsKey(cell)) return;
    final dir = _MoveDir.fromCell(cell);
    if (dir == null) return;
    _lanePressStarts[cell] = _elapsedSec;
    _selectedDir = dir;
    setState(() {});
  }

  void _onInputUp(int cell) {
    if (_phase != _GamePhase.playing) return;
    final start = _lanePressStarts.remove(cell);
    if (start == null) return;
    final dir = _MoveDir.fromCell(cell) ?? _selectedDir;
    final held = (_elapsedSec - start).clamp(0.0, 10.0);
    final res = _classifyHoldRatio(held, _targetHoldSec);
    _handleResolvedPress(res, dir: dir, source: '${dir.tileTag} ${dir.label}');
  }

  void _handleResolvedPress(
    PressResult result, {
    required _MoveDir dir,
    required String source,
  }) {
    if (_phase != _GamePhase.playing) return;
    _selectedDir = dir;
    _stats.add(result);

    if (result == PressResult.none) {
      _combo = 0;
      setState(() {
        _feedbackText =
            '$source too brief! Hold to HALF bar (1 tile) or FULL bar (2-tile hop).';
        _feedbackColor = kNoneColor;
      });
      return;
    }

    final steps = result == PressResult.full ? 2 : 1;
    _movePlayerInDirection(
      dir,
      steps,
      isFull: result == PressResult.full,
      source: source,
    );
  }

  void _movePlayerInDirection(
    _MoveDir dir,
    int steps, {
    required bool isFull,
    required String source,
  }) {
    final step1X = _playerX + dir.dx;
    final step1Y = _playerY + dir.dy;

    if (!_isWalkable(step1X, step1Y)) {
      setState(() {
        _feedbackText =
            'Blocked ${dir.label}! Hedge or pond ahead — pick an open tile.';
        _feedbackColor = Colors.orange.shade800;
      });
      return;
    }

    // Check if stepping onto locked chest on step 1 without key
    final obj1 = _objectAt(step1X, step1Y);
    if (obj1 != null && obj1.type == _MapObjType.chest && !_hasMatchingKey) {
      _spawnPopup(step1X + 0.5, step1Y + 0.2, 'LOCKED!', _requiredKeyColor.color);
      setState(() {
        _feedbackText =
            'Chest is locked! Find the ${_requiredKeyColor.label} Key (${_requiredKeyColor.shortCode}) first.';
        _feedbackColor = _requiredKeyColor.color;
      });
      return;
    }

    _totalMoves++;
    if (isFull) {
      _combo++;
      if (_combo > _bestCombo) _bestCombo = _combo;
    } else {
      _combo = 0;
    }

    final step2X = _playerX + dir.dx * 2;
    final step2Y = _playerY + dir.dy * 2;
    final obj2 = _isWalkable(step2X, step2Y) ? _objectAt(step2X, step2Y) : null;
    final step2LockedChest =
        obj2 != null && obj2.type == _MapObjType.chest && !_hasMatchingKey;
    final canStep2 =
        steps == 2 && _isWalkable(step2X, step2Y) && !step2LockedChest;
    final actualSteps = canStep2 ? 2 : 1;

    bool specialEvent = false;
    bool hoppedHazard = false;

    // Intermediate tile check on a 2-tile Full Press hop
    if (actualSteps == 2 && obj1 != null) {
      if (obj1.isHazard) {
        hoppedHazard = true;
        _hazardsHopped++;
        _score += 5;
        _spawnPopup(step1X + 0.5, step1Y + 0.25, 'HOP! +5', Colors.amber.shade800);
        _spawnBurst(step1X + 0.5, step1Y + 0.5, Colors.amber.shade700, count: 10);
      } else if (obj1.type == _MapObjType.chest && _hasMatchingKey) {
        _playerX = step1X;
        _playerY = step1Y;
        _startPlayerGlide(isHop: false);
        _unlockChestAndAdvance();
        return;
      } else if (obj1.type == _MapObjType.clock ||
          obj1.type == _MapObjType.grocery ||
          (obj1.type == _MapObjType.key &&
              obj1.keyColor == _requiredKeyColor)) {
        _interactWithObject(obj1);
        specialEvent = true;
      }
    }

    _playerX += dir.dx * actualSteps;
    _playerY += dir.dy * actualSteps;
    _startPlayerGlide(isHop: actualSteps == 2);

    // Destination tile interaction
    final destObj = _objectAt(_playerX, _playerY);
    if (destObj != null) {
      if (destObj.type == _MapObjType.chest) {
        if (_hasMatchingKey) {
          _unlockChestAndAdvance();
          return;
        }
      } else {
        _interactWithObject(destObj);
        specialEvent = true;
      }
    }

    if (_clockSec <= 0) {
      _finishGame(completedAll: false, reason: 'Lantern clock ran out!');
      return;
    }

    if (!specialEvent) {
      if (hoppedHazard) {
        _feedbackText =
            'Awesome Full Press ${dir.label}! Fox hopped right over the bomb/firecracker (+5 pts)!';
        _feedbackColor = kFullColor;
      } else if (step2LockedChest && isFull) {
        _feedbackText =
            'Stopped by the locked chest — find the ${_requiredKeyColor.label} Key first!';
        _feedbackColor = _requiredKeyColor.color;
      } else if (isFull && actualSteps == 1) {
        _feedbackText =
            '$source Full Press ${dir.label} → moved 1 tile to edge (Zone $_currentZone).';
        _feedbackColor = kFullColor;
      } else {
        _feedbackText = isFull
            ? '$source Full Press ${dir.label} → 2-tile hop (Zone $_currentZone).'
            : '$source Half Press ${dir.label} → 1-tile step (Zone $_currentZone).';
        _feedbackColor = isFull ? kFullColor : kHalfColor;
      }
    }

    _recomputeRoute();
    setState(() {});
  }

  void _interactWithObject(_MapObject obj) {
    final wx = obj.x + 0.5;
    final wy = obj.y + 0.3;

    switch (obj.type) {
      case _MapObjType.key:
        obj.collected = true;
        if (obj.keyColor == _requiredKeyColor) {
          _hasMatchingKey = true;
          _score += 10;
          _spawnPopup(wx, wy, '+10 KEY!', _requiredKeyColor.color);
          _spawnBurst(wx, obj.y + 0.5, _requiredKeyColor.color, count: 18);
          _feedbackText =
              'Got the ${_requiredKeyColor.label} Key! (+10 pts) Head to the Treasure Chest!';
          _feedbackColor = _requiredKeyColor.color;
        } else {
          _wrongKeysFound++;
          _spawnPopup(wx, wy, 'WRONG KEY', Colors.deepOrange);
          _feedbackText =
              'Wrong key (${obj.keyColor!.label})! The chest needs the ${_requiredKeyColor.label} Key.';
          _feedbackColor = Colors.deepOrange;
        }
        break;

      case _MapObjType.clock:
        obj.collected = true;
        _clocksCollected++;
        _clockSec = (_clockSec + 15.0).clamp(0.0, maxClockSec);
        _score += 3;
        _spawnPopup(wx, wy, '+15s!', const Color(0xFF00897B));
        _spawnBurst(wx, obj.y + 0.5, const Color(0xFF00897B), count: 14);
        _feedbackText = 'Booster Clock collected! +15 seconds & +3 pts!';
        _feedbackColor = const Color(0xFF00897B);
        break;

      case _MapObjType.grocery:
        obj.collected = true;
        _groceriesCollected++;
        _score += 4;
        final task = _groceryList.firstWhere(
          (g) => g.kind == obj.groceryKind,
          orElse: () => _GroceryTask(kind: obj.groceryKind!, requiredCount: 1),
        );
        task.collectedCount++;
        if (_sideQuestDone && !_sideQuestBonusAwarded) {
          _sideQuestBonusAwarded = true;
          _score += 25;
          _spawnPopup(wx, wy, '+25 BONUS!', kGreen);
          _spawnBurst(wx, obj.y + 0.5, const Color(0xFFFFD54F), count: 22);
          _feedbackText =
              'Grocery Side Quest Complete! Collected ${obj.groceryKind!.name} (+25 bonus pts)!';
          _feedbackColor = kGreen;
        } else {
          _spawnPopup(wx, wy, '+4!', obj.groceryKind!.color);
          _spawnBurst(wx, obj.y + 0.5, obj.groceryKind!.color, count: 12);
          _feedbackText =
              'Side Quest: Picked up ${obj.groceryKind!.name}! (+4 pts)';
          _feedbackColor = const Color(0xFF2E7D32);
        }
        break;

      case _MapObjType.bomb:
      case _MapObjType.firecracker:
        obj.collected = true;
        _hazardsHit++;
        _combo = 0;
        _score = max(0, _score - 5);
        _clockSec = max(0.0, _clockSec - 5.0);
        final hazardName =
            obj.type == _MapObjType.bomb ? 'Bomb' : 'Firecracker';
        _spawnPopup(wx, wy, 'BOOM! -5', Colors.red.shade700);
        _spawnBurst(wx, obj.y + 0.5, Colors.deepOrange, count: 18);
        _feedbackText =
            'BOOM! Hit a $hazardName (-5 pts, -5s). Use a FULL PRESS to hop over them!';
        _feedbackColor = Colors.red.shade700;
        break;

      case _MapObjType.chest:
        break;
    }
  }

  void _unlockChestAndAdvance() {
    _chestsOpened++;
    _levelsCleared++;
    final timeBonus = (_clockSec / 5.0).round();
    _score += 20 + timeBonus;

    if (_level >= maxLevels) {
      _finishGame(
        completedAll: true,
        reason:
            'Treasure Chest unlocked! All $maxLevels levels cleared (+${20 + timeBonus} pts)!',
      );
      return;
    }

    _clockSec = (_clockSec + 25.0).clamp(0.0, maxClockSec);
    _setupLevel(_level + 1);
    setState(() {
      _feedbackText =
          'Chest Opened (+${20 + timeBonus} pts, +25s)! Level $_level: Find the ${_requiredKeyColor.label} Key!';
      _feedbackColor = kGreen;
    });
  }

  String _nextStepHint() {
    final checkDir = _effectiveSensorDir;
    final s1x = _playerX + checkDir.dx;
    final s1y = _playerY + checkDir.dy;
    final s2x = _playerX + checkDir.dx * 2;
    final s2y = _playerY + checkDir.dy * 2;

    if (_isWalkable(s1x, s1y)) {
      final obj1 = _objectAt(s1x, s1y);
      if (obj1 != null && obj1.isHazard) {
        return _isWalkable(s2x, s2y)
            ? 'Hazard 1 tile ${checkDir.label} — FULL PRESS ${checkDir.label} to hop cleanly over it (+5 pts)!'
            : 'Hazard against wall ${checkDir.label} — choose another direction!';
      }
    }
    if (_isWalkable(s2x, s2y)) {
      final obj2 = _objectAt(s2x, s2y);
      if (obj2 != null && obj2.isHazard) {
        return 'Hazard 2 tiles ${checkDir.label} — use HALF PRESS (1 tile) to stop safely in front of it!';
      }
    }

    final goalText = _hasMatchingKey
        ? 'You have the ${_requiredKeyColor.label} Key! Head to the Treasure Chest.'
        : 'Main Quest: Find the ${_requiredKeyColor.label} Key (${_requiredKeyColor.shortCode}).';
    final hintText = _showHintPath && _hintDir != null
        ? ' Suggested: ${_hintDir!.label}.'
        : '';
    return '$goalText$hintText';
  }

  (String?, Color) _directionBadge(_MoveDir dir) {
    final s1x = _playerX + dir.dx;
    final s1y = _playerY + dir.dy;
    final s2x = _playerX + dir.dx * 2;
    final s2y = _playerY + dir.dy * 2;

    if (!_isWalkable(s1x, s1y)) {
      return ('Blocked', Colors.grey.shade600);
    }

    final obj1 = _objectAt(s1x, s1y);
    if (obj1 != null) {
      if (obj1.type == _MapObjType.chest) {
        return _hasMatchingKey
            ? ('UNLOCK!', const Color(0xFFD4A017))
            : ('Locked', _requiredKeyColor.color);
      }
      if (obj1.isHazard) {
        return _isWalkable(s2x, s2y)
            ? ('HOP BOMB!', Colors.deepOrange)
            : ('BOMB!', Colors.red.shade700);
      }
      if (obj1.type == _MapObjType.key && obj1.keyColor == _requiredKeyColor) {
        return ('KEY!', _requiredKeyColor.color);
      }
      if (obj1.type == _MapObjType.clock) return ('+15s!', kTeal);
      if (obj1.type == _MapObjType.grocery) return ('GROCERY', kFullColor);
    }

    if (_isWalkable(s2x, s2y)) {
      final obj2 = _objectAt(s2x, s2y);
      if (obj2 != null) {
        if (obj2.type == _MapObjType.chest && _hasMatchingKey) {
          return ('2T CHEST', const Color(0xFFD4A017));
        }
        if (obj2.type == _MapObjType.key &&
            obj2.keyColor == _requiredKeyColor) {
          return ('2T KEY!', _requiredKeyColor.color);
        }
        if (obj2.type == _MapObjType.clock) return ('2T +15s', kTeal);
        if (obj2.type == _MapObjType.grocery) return ('2T SHOP', kFullColor);
      }
    }

    if (_showHintPath && _hintDir == dir) {
      return ('Hint', const Color(0xFF7B1616));
    }
    return (null, Colors.black54);
  }

  Widget _buildSidebar() {
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 6, 6, 6),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xFFFAF0D7), Color(0xFFF3E2BC)],
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFF8D5524), width: 2.5),
        boxShadow: const [
          BoxShadow(
            color: Colors.black12,
            blurRadius: 8,
            offset: Offset(0, 3),
          ),
        ],
      ),
      child: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          // Ornate 12-Light Lantern Countdown Clock + Level/Score Header
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: const Color(0xFF5D2A18),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFFD4A017), width: 1.5),
            ),
            child: Row(
              children: [
                SizedBox(
                  width: 68,
                  height: 68,
                  child: CustomPaint(
                    painter: _LanternClockPainter(
                      remainingLights: _remainingLights,
                      secondsLeft: _clockSec,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('LEVEL $_level / $maxLevels',
                          style: const TextStyle(
                              fontSize: 13,
                              letterSpacing: 0.8,
                              fontWeight: FontWeight.w800,
                              color: Color(0xFFFFE082))),
                      const SizedBox(height: 2),
                      Text('$_score pts',
                          style: const TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.bold,
                              color: Colors.white)),
                      Text('Zone $_currentZone • Combo x$_combo',
                          style: const TextStyle(
                              fontSize: 11, color: Color(0xFFFFD8A8))),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),

          // Main Quest: Matching Key -> Treasure Chest
          const Text('Main Quest: Unlock Chest',
              style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 13.5,
                  color: Color(0xFF5D2A18))),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.all(9),
            decoration: BoxDecoration(
              color: _hasMatchingKey
                  ? const Color(0xFFE8F5E9)
                  : _requiredKeyColor.tint.withValues(alpha: 0.5),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: _hasMatchingKey ? kFullColor : _requiredKeyColor.color,
                width: 1.6,
              ),
            ),
            child: Row(
              children: [
                SizedBox(
                  width: 32,
                  height: 32,
                  child: CustomPaint(
                    painter: _MiniObjectPainter(
                      type: _hasMatchingKey
                          ? _MapObjType.chest
                          : _MapObjType.key,
                      keyColor: _requiredKeyColor,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _hasMatchingKey
                            ? '${_requiredKeyColor.label} Key Found!'
                            : 'Need: ${_requiredKeyColor.label} Key (${_requiredKeyColor.shortCode})',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 12.5,
                          color: _hasMatchingKey
                              ? kFullColor
                              : _requiredKeyColor.color,
                        ),
                      ),
                      Text(
                        _hasMatchingKey
                            ? 'Head to the Treasure Chest to unlock!'
                            : 'Match the chest lock — ignore decoy keys.',
                        style: const TextStyle(
                            fontSize: 11, color: Colors.black87),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),

          const Divider(height: 16, color: Color(0xFFC5A879)),

          // Side Quest: Grocery Shopping List
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text('Side Quest: Grocery List',
                  style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 13.5,
                      color: Color(0xFF5D2A18))),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: _sideQuestDone
                      ? const Color(0xFFE8F5E9)
                      : const Color(0xFFFFF3E0),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: _sideQuestDone
                        ? Colors.green.shade400
                        : Colors.deepOrange.shade200,
                  ),
                ),
                child: Text(
                  _sideQuestDone ? 'DONE +25!' : '+25 Bonus',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.bold,
                    color: _sideQuestDone ? kFullColor : Colors.deepOrange,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          for (final task in _groceryList)
            Container(
              margin: const EdgeInsets.only(bottom: 5),
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
              decoration: BoxDecoration(
                color: task.done
                    ? const Color(0xFFE6DFC8).withValues(alpha: 0.55)
                    : const Color(0xFFFFFBF0),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: task.done
                      ? Colors.green.shade300
                      : const Color(0xFFDCC79E),
                ),
              ),
              child: Row(
                children: [
                  SizedBox(
                    width: 24,
                    height: 24,
                    child: Opacity(
                      opacity: task.done ? 0.45 : 1.0,
                      child: CustomPaint(
                        painter: _MiniObjectPainter(
                          type: _MapObjType.grocery,
                          groceryKind: task.kind,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      task.kind.name,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight:
                            task.done ? FontWeight.normal : FontWeight.w600,
                        decoration:
                            task.done ? TextDecoration.lineThrough : null,
                        color: task.done
                            ? Colors.black45
                            : const Color(0xFF3E2723),
                      ),
                    ),
                  ),
                  Icon(
                    task.done
                        ? Icons.check_circle_rounded
                        : Icons.radio_button_unchecked,
                    size: 18,
                    color: task.done ? kFullColor : Colors.black26,
                  ),
                ],
              ),
            ),

          const Divider(height: 16, color: Color(0xFFC5A879)),

          // 3x3 Park Zones Mini-Grid (shows Fox, Key/Chest, Groceries)
          const Text('Park Courtyards (3×3)',
              style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 12.5,
                  color: Color(0xFF5D2A18))),
          const SizedBox(height: 6),
          _buildZoneMiniGrid(),

          const Divider(height: 16, color: Color(0xFFC5A879)),

          // Visual Map Legend
          const Text('Map Objects',
              style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 12.5,
                  color: Color(0xFF5D2A18))),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              _legendChip(_MapObjType.chest, 'Chest',
                  keyColor: _requiredKeyColor),
              _legendChip(_MapObjType.key, 'Keys', keyColor: _requiredKeyColor),
              _legendChip(_MapObjType.clock, '+15s Clock'),
              _legendChip(_MapObjType.bomb, 'Bomb (Hop!)'),
              _legendChip(_MapObjType.firecracker, 'Cracker (Hop!)'),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildZoneMiniGrid() {
    final chestZone = (_chestPos.y ~/ 5) * 3 + (_chestPos.x ~/ 5) + 1;
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: 9,
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        mainAxisSpacing: 4,
        crossAxisSpacing: 4,
        childAspectRatio: 1.7,
      ),
      itemBuilder: (context, idx) {
        final zoneNum = idx + 1;
        final isPlayerHere = _currentZone == zoneNum;
        final hasTargetKey = !_hasMatchingKey &&
            _objects.any((o) =>
                !o.collected &&
                o.zone == zoneNum &&
                o.type == _MapObjType.key &&
                o.keyColor == _requiredKeyColor);
        final isChestZone = chestZone == zoneNum;
        final groceriesInZone = _objects
            .where((o) =>
                !o.collected &&
                o.zone == zoneNum &&
                o.type == _MapObjType.grocery)
            .length;

        final marker = isChestZone
            ? '★'
            : (hasTargetKey
                ? 'K'
                : (groceriesInZone > 0 ? '•$groceriesInZone' : ''));

        return Container(
          decoration: BoxDecoration(
            color: isPlayerHere
                ? const Color(0xFFFFD54F)
                : (hasTargetKey
                    ? _requiredKeyColor.tint.withValues(alpha: 0.7)
                    : (groceriesInZone > 0
                        ? const Color(0xFFDCEFD8)
                        : const Color(0xFFE7DEC9))),
            borderRadius: BorderRadius.circular(7),
            border: Border.all(
              color: isPlayerHere
                  ? const Color(0xFF7B1616)
                  : (isChestZone
                      ? const Color(0xFFD4A017)
                      : const Color(0xFFA89069)),
              width: isPlayerHere || isChestZone ? 2.0 : 1,
            ),
          ),
          alignment: Alignment.center,
          child: Text(
            'Z$zoneNum${marker.isNotEmpty ? " $marker" : ""}',
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.bold,
              color: isPlayerHere
                  ? const Color(0xFF7B1616)
                  : const Color(0xFF4E342E),
            ),
          ),
        );
      },
    );
  }

  Widget _legendChip(
    _MapObjType type,
    String label, {
    _KeyColor? keyColor,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      decoration: BoxDecoration(
        color: const Color(0xFFFFFBF2),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFDCC79E)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 18,
            height: 18,
            child: CustomPaint(
              painter: _MiniObjectPainter(type: type, keyColor: keyColor),
            ),
          ),
          const SizedBox(width: 4),
          Text(label, style: const TextStyle(fontSize: 10.5)),
        ],
      ),
    );
  }

  Widget _buildMapArea() {
    final activeDir = _sensorInPress
        ? (_sensorPressDir ?? _effectiveSensorDir)
        : _effectiveSensorDir;

    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 6, 12, 6),
      child: Column(
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            decoration: BoxDecoration(
              color: _feedbackColor.withValues(alpha: 0.13),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: _feedbackColor.withValues(alpha: 0.45)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_feedbackText,
                    style: TextStyle(
                        fontWeight: FontWeight.bold,
                        color: _feedbackColor,
                        fontSize: 13.5)),
                const SizedBox(height: 2),
                Text(_nextStepHint(),
                    style:
                        const TextStyle(fontSize: 12, color: Colors.black87)),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: Container(
              width: double.infinity,
              decoration: BoxDecoration(
                color: const Color(0xFF2B4B2F),
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: const Color(0xFF5D2A18), width: 4),
                boxShadow: const [
                  BoxShadow(
                    color: Colors.black26,
                    blurRadius: 12,
                    offset: Offset(0, 4),
                  ),
                ],
              ),
              clipBehavior: Clip.antiAlias,
              child: CustomPaint(
                painter: _FoxParkPainter(
                  grid: _grid,
                  objects: _objects,
                  isWalkable: _isWalkable,
                  playerX: _playerX,
                  playerY: _playerY,
                  playerVisualX: _playerVisualX,
                  playerVisualY: _playerVisualY,
                  playerHopHeight: _playerHopHeight,
                  cameraX: _cameraX,
                  cameraY: _cameraY,
                  followCamera: _followCamera,
                  selectedDir: activeDir,
                  hasMatchingKey: _hasMatchingKey,
                  requiredKeyColor: _requiredKeyColor,
                  solutionPath: _solutionPath,
                  showHintPath: _showHintPath,
                  animTime: _elapsedSec,
                  popups: _popups,
                  particles: _particles,
                  currentZone: _currentZone,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildControlsBar() {
    final sensorTargetDir = _sensorInPress
        ? (_sensorPressDir ?? _effectiveSensorDir)
        : _effectiveSensorDir;

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: const BoxDecoration(
        color: Color(0xFFFFFBF2),
        border: Border(top: BorderSide(color: Color(0xFFD7C29E))),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Wrap(
            spacing: 10,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              pressStatsBar(_stats),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFFF3E0),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(
                          color:
                              const Color(0xFFE65100).withValues(alpha: 0.4)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.sensors,
                            size: 14, color: Color(0xFFE65100)),
                        const SizedBox(width: 4),
                        Text(
                          'Sensor → ${sensorTargetDir.tileTag} ${sensorTargetDir.label}',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: Color(0xFFE65100),
                          ),
                        ),
                      ],
                    ),
                  ),
                  FilterChip(
                    avatar: Icon(
                      _followCamera
                          ? Icons.videocam_rounded
                          : Icons.map_rounded,
                      size: 15,
                      color: const Color(0xFF5D2A18),
                    ),
                    label: Text(
                      _followCamera ? 'Scroll Cam' : 'Full Map',
                      style: const TextStyle(fontSize: 12),
                    ),
                    selected: _followCamera,
                    selectedColor: const Color(0xFFFFE082),
                    visualDensity: VisualDensity.compact,
                    onSelected: (v) => setState(() => _followCamera = v),
                  ),
                  FilterChip(
                    label: const Text('Auto-Aim Sensor',
                        style: TextStyle(fontSize: 12)),
                    selected: _autoAimSensor,
                    selectedColor: const Color(0xFFFFE0B2),
                    visualDensity: VisualDensity.compact,
                    onSelected: (v) => setState(() => _autoAimSensor = v),
                  ),
                  FilterChip(
                    label: const Text('Hint Trail',
                        style: TextStyle(fontSize: 12)),
                    selected: _showHintPath,
                    selectedColor: const Color(0xFFE8F5E9),
                    visualDensity: VisualDensity.compact,
                    onSelected: (v) => setState(() => _showHintPath = v),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              for (int i = 0; i < _MoveDir.values.length; i++) ...[
                if (i > 0) const SizedBox(width: 8),
                Expanded(
                  child: _buildDirectionTile(
                    _MoveDir.values[i],
                    isSensorTarget: sensorTargetDir == _MoveDir.values[i],
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 5),
          Text(
            'Hold Tile or Keyboard Key: HALF bar (${(_targetHoldSec * 0.45).toStringAsFixed(2)}s) = 1 tile  |  FULL bar (${_targetHoldSec.toStringAsFixed(1)}s) = 2-tile Bomb Hop',
            style: const TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: Colors.black54),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }

  Widget _buildDirectionTile(
    _MoveDir dir, {
    required bool isSensorTarget,
  }) {
    final start = _lanePressStarts[dir.cell];
    final held = start != null
        ? (_elapsedSec - start).clamp(0.0, _targetHoldSec * 1.2)
        : 0.0;
    final sensorDrivingThis = _sensorInPress && isSensorTarget;
    final fillRatio = sensorDrivingThis
        ? _sensorDepth
        : (held / _targetHoldSec).clamp(0.0, 1.0);
    final res = sensorDrivingThis
        ? (_sensorDepth >= 0.85
            ? PressResult.full
            : _sensorDepth >= 0.40
                ? PressResult.half
                : PressResult.none)
        : _classifyHoldRatio(held, _targetHoldSec);

    final isHolding = start != null || sensorDrivingThis;
    final (badgeText, badgeColor) = _directionBadge(dir);
    final isBlocked = badgeText == 'Blocked';

    final Color barColor = isHolding
        ? (res == PressResult.full
            ? kFullColor
            : (res == PressResult.half ? kHalfColor : kNoneColor))
        : (isSensorTarget
            ? const Color(0xFFE65100)
            : (isBlocked ? Colors.black26 : Colors.black38));

    return Listener(
      onPointerDown: (_) => _input.press(dir.cell),
      onPointerUp: (_) => _input.release(dir.cell),
      onPointerCancel: (_) => _input.release(dir.cell),
      child: Container(
        height: 82,
        decoration: BoxDecoration(
          color: isBlocked
              ? Colors.grey.shade100
              : (isHolding
                  ? barColor.withValues(alpha: 0.14)
                  : (isSensorTarget
                      ? const Color(0xFFFFF4DC)
                      : const Color(0xFFF9F3E6))),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: isHolding
                ? barColor
                : (isSensorTarget
                    ? const Color(0xFFE65100)
                    : const Color(0xFFCBB68E)),
            width: isHolding || isSensorTarget ? 2.2 : 1.3,
          ),
        ),
        padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            // Row 1: Tile tag + Keyboard Keycap Badge + Context Status Badge
            Row(
              children: [
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                  decoration: BoxDecoration(
                    color: const Color(0xFF4E2A1E),
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Text(
                    dir.tileTag,
                    style: const TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.bold,
                      color: Color(0xFFFFE082),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(color: Colors.black38),
                  ),
                  child: Text(
                    dir.keysHint,
                    style: const TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w800,
                      color: Color(0xFF3E2723),
                    ),
                  ),
                ),
                const Spacer(),
                if (badgeText != null)
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                    decoration: BoxDecoration(
                      color: badgeColor.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(
                      badgeText,
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                        color: badgeColor,
                      ),
                    ),
                  ),
              ],
            ),

            // Row 2: Direction Icon + Label + Active Hold State
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  dir.icon,
                  size: 20,
                  color: isBlocked ? Colors.grey : const Color(0xFF3E2723),
                ),
                const SizedBox(width: 4),
                Text(
                  dir.label,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w900,
                    color: isBlocked ? Colors.grey : const Color(0xFF3E2723),
                  ),
                ),
                if (isHolding) ...[
                  const SizedBox(width: 6),
                  Text(
                    res == PressResult.full
                        ? 'FULL (2)'
                        : (res == PressResult.half ? 'HALF (1)' : 'HOLD...'),
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                      color: barColor,
                    ),
                  ),
                ] else if (isSensorTarget) ...[
                  const SizedBox(width: 4),
                  const Icon(Icons.sensors, size: 13, color: Color(0xFFE65100)),
                ],
              ],
            ),

            // Row 3: Hold-Depth Meter with 45% (Half) & 90% (Full) Tick Marks
            SizedBox(
              height: 10,
              child: LayoutBuilder(
                builder: (context, box) {
                  return Stack(
                    children: [
                      Container(
                        decoration: BoxDecoration(
                          color: Colors.black12,
                          borderRadius: BorderRadius.circular(5),
                        ),
                      ),
                      FractionallySizedBox(
                        widthFactor: fillRatio,
                        child: Container(
                          decoration: BoxDecoration(
                            color: barColor,
                            borderRadius: BorderRadius.circular(5),
                          ),
                        ),
                      ),
                      Positioned(
                        left: box.maxWidth * 0.45,
                        top: 0,
                        bottom: 0,
                        child: Container(width: 2, color: Colors.white),
                      ),
                      Positioned(
                        left: box.maxWidth * 0.90,
                        top: 0,
                        bottom: 0,
                        child: Container(width: 2, color: Colors.white),
                      ),
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDone() {
    final ml = _lastMlResult;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: _wonAllLevels
                      ? [const Color(0xFF2E7D32), const Color(0xFF66BB6A)]
                      : [const Color(0xFF5D2A18), const Color(0xFF8D5524)],
                ),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: const Color(0xFFD4A017), width: 2),
              ),
              child: Row(
                children: [
                  Icon(
                    _wonAllLevels
                        ? Icons.emoji_events_rounded
                        : Icons.flag_rounded,
                    size: 42,
                    color: const Color(0xFFFFE082),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _wonAllLevels
                              ? 'All Treasure Chests Unlocked!'
                              : 'Session Complete',
                          style: const TextStyle(
                            fontSize: 23,
                            fontWeight: FontWeight.bold,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          _feedbackText,
                          style: const TextStyle(
                              color: Colors.white, fontSize: 14.5),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            Card(
              color: const Color(0xFFFFFBF2),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
                side: const BorderSide(color: Color(0xFFD7C29E)),
              ),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Quest Summary',
                        style: TextStyle(
                            fontSize: 17, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 12,
                      runSpacing: 10,
                      children: [
                        _statPill('Score', '$_score pts', Colors.amber.shade800),
                        _statPill('Chests Opened', '$_chestsOpened / $maxLevels',
                            const Color(0xFF6D4C41)),
                        _statPill('Groceries', '$_groceriesCollected',
                            kFullColor),
                        _statPill('Bombs Hopped', '$_hazardsHopped',
                            Colors.deepOrange),
                        _statPill('Clocks (+15s)', '$_clocksCollected', kTeal),
                        _statPill('Best Combo', 'x$_bestCombo',
                            const Color(0xFF4A148C)),
                      ],
                    ),
                    const SizedBox(height: 14),
                    pressStatsBar(_stats),
                  ],
                ),
              ),
            ),
            if (ml != null) ...[
              const SizedBox(height: 14),
              Card(
                color: const Color(0xFFE8F5E9),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(18),
                  side: BorderSide(color: Colors.green.shade300),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.psychology_rounded,
                              color: Color(0xFF2E7D32)),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Adaptive MRC Recommendation: ${ml.recommendedMrcLevel.label}',
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.bold,
                                color: Color(0xFF1B5E20),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(ml.summaryHeadline,
                          style: const TextStyle(fontWeight: FontWeight.w600)),
                      const SizedBox(height: 8),
                      LinearProgressIndicator(
                        value: ml.progressToNextLevel,
                        minHeight: 8,
                        borderRadius: BorderRadius.circular(6),
                        color: kFullColor,
                        backgroundColor: Colors.black12,
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'Votes — Up: ${ml.votesUp} | Stay: ${ml.votesStay} | Down: ${ml.votesDown}',
                        style: const TextStyle(
                            fontSize: 12, color: Colors.black54),
                      ),
                      const SizedBox(height: 8),
                      for (final r in ml.clinicalReasons)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 2),
                          child: Text('• $r',
                              style: const TextStyle(fontSize: 13)),
                        ),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 18),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                if (ml != null && ml.recommendedMrcLevel != _mrcLevel)
                  FilledButton.icon(
                    onPressed: () {
                      setState(() => _mrcLevel = ml.recommendedMrcLevel);
                      _startGame();
                    },
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF4A148C),
                      minimumSize: const Size(210, 52),
                    ),
                    icon: const Icon(Icons.trending_up_rounded),
                    label: Text('Apply ${ml.recommendedMrcLevel.label} & Play'),
                  ),
                FilledButton.icon(
                  onPressed: _startGame,
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFFE65100),
                    minimumSize: const Size(170, 52),
                  ),
                  icon: const Icon(Icons.replay_rounded),
                  label: const Text('Play Again'),
                ),
                OutlinedButton(
                  onPressed: () => Navigator.of(context).pop(),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(150, 52),
                  ),
                  child: const Text('Back to Home'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _statPill(String label, String value, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label,
              style: const TextStyle(fontSize: 11, color: Colors.black54)),
          Text(value,
              style: TextStyle(
                  fontSize: 15, fontWeight: FontWeight.bold, color: color)),
        ],
      ),
    );
  }

  void _finishGame({required bool completedAll, required String reason}) {
    _ticker.stop();
    _wonAllLevels = completedAll;

    final totalPresses = max(1, _stats.total);
    final goodEvents =
        _chestsOpened + _groceriesCollected + _clocksCollected + _hazardsHopped;
    final totalEvents = max(1, goodEvents + _hazardsHit + _wrongKeysFound);

    final features = _PatientPerformanceFeatures(
      completionRate: (_levelsCleared / maxLevels).clamp(0.0, 1.0),
      fullPressRatio: _stats.full / totalPresses,
      halfPressRatio: _stats.half / totalPresses,
      noPressRatio: _stats.none / totalPresses,
      accuracy: (goodEvents / totalEvents).clamp(0.0, 1.0),
      comboRatio: (_bestCombo / max(1, _totalMoves)).clamp(0.0, 1.0),
      currentMrcLevel: _mrcLevel.level,
    );
    _lastMlResult = _rfClassifier.predict(features);

    if (!_sessionSaved) {
      _sessionSaved = true;
      TrainingHistoryService.instance.addSession(TrainingSession(
        id: 'thv2-sensor-${DateTime.now().millisecondsSinceEpoch}',
        activity: 'Treasure Hunt V2 (Sensor 4-Tile)',
        date: DateTime.now(),
        difficulty: '${_mrcLevel.label} • Lv $_level',
        durationSeconds: max(1, _elapsedSec.round()),
        correctAttempts: goodEvents,
        incorrectAttempts: _hazardsHit + _stats.none,
        fullPresses: _stats.full,
        halfPresses: _stats.half,
        noPresses: _stats.none,
        completed: completedAll,
        notes:
            'HTTP 4-Tile • Score $_score • Chests $_chestsOpened • Groceries $_groceriesCollected • Bombs hopped $_hazardsHopped • Next: ${_lastMlResult!.recommendedMrcLevel.label}',
      ));
    }

    setState(() {
      _phase = _GamePhase.done;
      _feedbackText = reason;
      _feedbackColor = completedAll ? kGreen : Colors.deepOrange;
    });
  }

  // =========================================================================
  // UI Build
  // =========================================================================
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF6E9D2),
      appBar: AppBar(
        backgroundColor: const Color(0xFF5D2A18),
        foregroundColor: const Color(0xFFFFF3D1),
        title: const Text(
          'Fox Treasure & Grocery Quest',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        actions: [
          if (_phase == _GamePhase.playing)
            TextButton.icon(
              onPressed: () => _finishGame(
                  completedAll: false, reason: 'Session ended early.'),
              icon: const Icon(Icons.stop_circle_outlined,
                  color: Color(0xFFFFE082)),
              label: const Text('Finish',
                  style: TextStyle(color: Color(0xFFFFE082))),
            ),
        ],
      ),
      body: PushKeyboard(
        controller: _input,
        child: SafeArea(
          child: switch (_phase) {
            _GamePhase.setup => _buildSetup(),
            _GamePhase.playing => _buildPlaying(),
            _GamePhase.done => _buildDone(),
          },
        ),
      ),
    );
  }

  Widget _sensorStatusBanner() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: const Color(0xFFFFFBF2),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFD7C29E)),
      ),
      child: Wrap(
        spacing: 14,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.sensors,
                  size: 18,
                  color: _sensorConnected ? kFullColor : Colors.grey),
              const SizedBox(width: 6),
              Text(
                _sensorConnected
                    ? 'HTTP Sensor: $_sensorState (${(_sensorDepth * 100).round()}%) • $_lastSensorRouteLabel'
                    : 'HTTP Sensor: offline (4-Tile touch/keyboard active)',
                style:
                    const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ],
          ),
          if (_sensorHallRaw != null || _sensorFsrRaw != null)
            Text('Hall: ${_sensorHallRaw ?? '-'} | FSR: ${_sensorFsrRaw ?? '-'}',
                style: const TextStyle(fontSize: 12, color: Colors.black54)),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.nfc,
                  size: 18, color: _nfcConnected ? kBlue : Colors.grey),
              const SizedBox(width: 4),
              Text(
                _nfcConnected
                    ? 'NFC: ${_nfcUid.isEmpty ? "Ready" : _nfcUid}'
                    : (_nfcError.isEmpty ? 'NFC: waiting' : 'NFC: offline'),
                style: const TextStyle(fontSize: 12, color: Colors.black87),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSetup() {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            Container(
              padding: const EdgeInsets.all(22),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    Color(0xFF4E2A1E),
                    Color(0xFF7B3F22),
                    Color(0xFF3E2016)
                  ],
                ),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: const Color(0xFFD4A017), width: 2.5),
                boxShadow: const [
                  BoxShadow(
                    color: Colors.black26,
                    blurRadius: 12,
                    offset: Offset(0, 6),
                  ),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Fox Treasure & Grocery Quest',
                          style: TextStyle(
                              fontSize: 24,
                              fontWeight: FontWeight.bold,
                              color: Color(0xFFFFE082)),
                        ),
                      ),
                      SizedBox(
                        width: 48,
                        height: 48,
                        child: CustomPaint(
                          painter: _MiniObjectPainter(
                            type: _MapObjType.chest,
                            keyColor: _KeyColor.blue,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    'Explore the scrolling 9-courtyard park with 4 directional tiles or keyboard controls:\n'
                    '• Main Quest: Find the colored KEY that matches the TREASURE CHEST lock!\n'
                    '• Side Quest: Collect all items on your GROCERY LIST (+25 bonus pts).\n'
                    '• Power-Ups & Hazards: Grab CLOCKS (+15s) and FULL PRESS / NFC Tap (2-tile hop) over BOMBS & FIRECRACKERS (+5 pts)!\n'
                    '• Keyboard Controls: T1 Left [1/←/A] • T2 Up [2/↑/W] • T3 Down [3/↓/S] • T4 Right [4/→/D]',
                    style: TextStyle(
                        color: Colors.white, fontSize: 14, height: 1.45),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            _sensorStatusBanner(),
            const SizedBox(height: 16),
            const Text('Select Rehabilitation Target (MRC Scale)',
                style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: Color(0xFF4E2A1E))),
            const SizedBox(height: 8),
            for (final level in _MrcLevel.values)
              Card(
                color: _mrcLevel == level
                    ? const Color(0xFFFFF4DC)
                    : const Color(0xFFFFFBF2),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: BorderSide(
                    color: _mrcLevel == level
                        ? const Color(0xFFE65100)
                        : const Color(0xFFD7C29E),
                    width: _mrcLevel == level ? 2.2 : 1,
                  ),
                ),
                child: RadioListTile<_MrcLevel>(
                  value: level,
                  groupValue: _mrcLevel,
                  activeColor: const Color(0xFFE65100),
                  title: Text('${level.label} — ${level.description}',
                      style: const TextStyle(fontWeight: FontWeight.bold)),
                  subtitle: Text(level.details),
                  onChanged: (v) {
                    if (v != null) setState(() => _mrcLevel = v);
                  },
                ),
              ),
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: _startGame,
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFFE65100),
                foregroundColor: Colors.white,
                minimumSize: const Size.fromHeight(58),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(18)),
              ),
              icon: const Icon(Icons.play_arrow_rounded, size: 30),
              label: const Text('Start Fox Treasure Quest',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPlaying() {
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 860;
        final sidebar = _buildSidebar();
        final boardArea = _buildMapArea();

        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
              child: _sensorStatusBanner(),
            ),
            Expanded(
              child: wide
                  ? Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(width: 295, child: sidebar),
                        Expanded(child: boardArea),
                      ],
                    )
                  : Column(
                      children: [
                        SizedBox(height: 165, child: sidebar),
                        Expanded(child: boardArea),
                      ],
                    ),
            ),
            _buildControlsBar(),
          ],
        );
      },
    );
  }
}

// ===========================================================================
// Shared Illustrated Graphics Helpers (Map + Sidebar 1:1 Visual Match)
// ===========================================================================
void _drawTreasureChest(
  Canvas canvas,
  Rect rect,
  _KeyColor lockColor, {
  bool unlockedReady = false,
  double animTime = 0.0,
}) {
  final cx = rect.center.dx;
  final cy = rect.center.dy;
  final w = rect.width * 0.80;
  final h = rect.height * 0.68;

  if (unlockedReady) {
    final pulse = 0.46 + 0.06 * sin(animTime * 5);
    canvas.drawCircle(
      rect.center,
      rect.width * pulse,
      Paint()
        ..shader = RadialGradient(
          colors: [
            const Color(0xFFFFE082).withValues(alpha: 0.65),
            const Color(0xFFFFE082).withValues(alpha: 0.0),
          ],
        ).createShader(
            Rect.fromCircle(center: rect.center, radius: rect.width * pulse)),
    );
  }

  // Ground shadow
  canvas.drawOval(
    Rect.fromCenter(
      center: Offset(cx, cy + h * 0.46),
      width: w * 1.02,
      height: h * 0.28,
    ),
    Paint()..color = Colors.black.withValues(alpha: 0.25),
  );

  // Chest body with warm wood gradient
  final bodyRect = RRect.fromRectAndRadius(
    Rect.fromCenter(
        center: Offset(cx, cy + h * 0.12), width: w, height: h * 0.65),
    Radius.circular(w * 0.12),
  );
  canvas.drawRRect(
    bodyRect,
    Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: const [Color(0xFFA05F2C), Color(0xFF6D3B16)],
      ).createShader(bodyRect.outerRect),
  );

  // Lid
  final lidRect = RRect.fromRectAndRadius(
    Rect.fromCenter(
        center: Offset(cx, cy - h * 0.20), width: w * 1.04, height: h * 0.40),
    Radius.circular(w * 0.16),
  );
  canvas.drawRRect(
    lidRect,
    Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: const [Color(0xFFC27A3E), Color(0xFF8D5524)],
      ).createShader(lidRect.outerRect),
  );

  // Gold trim straps
  final goldPaint = Paint()..color = const Color(0xFFFFCA28);
  canvas.drawRect(
    Rect.fromCenter(
        center: Offset(cx - w * 0.28, cy), width: w * 0.11, height: h * 0.90),
    goldPaint,
  );
  canvas.drawRect(
    Rect.fromCenter(
        center: Offset(cx + w * 0.28, cy), width: w * 0.11, height: h * 0.90),
    goldPaint,
  );
  canvas.drawRect(
    Rect.fromCenter(
        center: Offset(cx, cy - h * 0.02), width: w * 1.02, height: h * 0.12),
    goldPaint,
  );

  // Colored Lock Plate matching required key
  final lockRadius = w * 0.23;
  canvas.drawCircle(
    Offset(cx, cy + h * 0.04),
    lockRadius,
    Paint()..color = lockColor.color,
  );
  canvas.drawCircle(
    Offset(cx, cy + h * 0.04),
    lockRadius,
    Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = max(1.2, w * 0.05),
  );
  // Keyhole
  canvas.drawCircle(
    Offset(cx, cy + h * 0.02),
    lockRadius * 0.28,
    Paint()..color = Colors.white,
  );
  canvas.drawRect(
    Rect.fromCenter(
      center: Offset(cx, cy + h * 0.09),
      width: lockRadius * 0.24,
      height: lockRadius * 0.42,
    ),
    Paint()..color = Colors.white,
  );

  // Crisp outline
  canvas.drawRRect(
    bodyRect,
    Paint()
      ..color = const Color(0xFF4E342E)
      ..style = PaintingStyle.stroke
      ..strokeWidth = max(1.0, w * 0.04),
  );
}

void _drawColoredKey(
  Canvas canvas,
  Rect rect,
  _KeyColor keyColor, {
  bool showLetter = true,
  bool highlightGlow = false,
  double animTime = 0.0,
}) {
  final cx = rect.center.dx;
  final cy = rect.center.dy;
  final s = rect.width;

  if (highlightGlow) {
    final glowR = s * (0.48 + 0.05 * sin(animTime * 4.5));
    canvas.drawCircle(
      rect.center,
      glowR,
      Paint()
        ..shader = RadialGradient(
          colors: [
            const Color(0xFFFFE082).withValues(alpha: 0.65),
            const Color(0xFFFFE082).withValues(alpha: 0.0),
          ],
        ).createShader(Rect.fromCircle(center: rect.center, radius: glowR)),
    );
  }

  // Soft tinted halo behind key
  canvas.drawCircle(
    rect.center,
    s * 0.39,
    Paint()..color = keyColor.tint.withValues(alpha: 0.78),
  );

  final keyPaint = Paint()..color = keyColor.color;
  final strokePaint = Paint()
    ..color = Colors.black87
    ..style = PaintingStyle.stroke
    ..strokeWidth = max(1.0, s * 0.045);

  // Key bow (ring on left)
  final bowCenter = Offset(cx - s * 0.18, cy);
  final bowR = s * 0.20;
  canvas.drawCircle(bowCenter, bowR, keyPaint);
  canvas.drawCircle(bowCenter, bowR, strokePaint);
  canvas.drawCircle(bowCenter, bowR * 0.42, Paint()..color = Colors.white);

  // Key shaft
  final shaft = RRect.fromRectAndRadius(
    Rect.fromLTWH(cx - s * 0.02, cy - s * 0.06, s * 0.38, s * 0.12),
    Radius.circular(s * 0.04),
  );
  canvas.drawRRect(shaft, keyPaint);
  canvas.drawRRect(shaft, strokePaint);

  // Two key teeth
  final t1 = Rect.fromLTWH(cx + s * 0.14, cy + s * 0.04, s * 0.07, s * 0.14);
  final t2 = Rect.fromLTWH(cx + s * 0.25, cy + s * 0.04, s * 0.07, s * 0.11);
  canvas.drawRect(t1, keyPaint);
  canvas.drawRect(t2, keyPaint);

  if (showLetter && s >= 24) {
    final tp = TextPainter(
      text: TextSpan(
        text: keyColor.shortCode,
        style: TextStyle(
          fontSize: s * 0.25,
          fontWeight: FontWeight.w900,
          color: keyColor.color,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, Offset(cx - tp.width / 2, rect.top + s * 0.02));
  }
}

void _drawBomb(Canvas canvas, Rect rect, {double pulse = 0.0}) {
  final cx = rect.center.dx;
  final cy = rect.center.dy + rect.height * 0.08;
  final r = rect.width * 0.30;

  // Danger halo
  canvas.drawCircle(
    rect.center,
    rect.width * 0.44,
    Paint()
      ..color = Colors.red.withValues(alpha: 0.14 + 0.08 * sin(pulse * 6))
      ..style = PaintingStyle.fill,
  );

  // Ground shadow
  canvas.drawOval(
    Rect.fromCenter(
      center: Offset(cx, cy + r * 0.96),
      width: r * 1.6,
      height: r * 0.48,
    ),
    Paint()..color = Colors.black.withValues(alpha: 0.24),
  );

  // Bomb body with metallic sheen
  final bombRect = Rect.fromCircle(center: Offset(cx, cy), radius: r);
  canvas.drawCircle(
    Offset(cx, cy),
    r,
    Paint()
      ..shader = RadialGradient(
        center: const Alignment(-0.35, -0.35),
        colors: const [Color(0xFF546E7A), Color(0xFF1C262B)],
      ).createShader(bombRect),
  );
  canvas.drawCircle(
    Offset(cx - r * 0.30, cy - r * 0.28),
    r * 0.20,
    Paint()..color = Colors.white.withValues(alpha: 0.40),
  );

  // Fuse cap
  canvas.drawRect(
    Rect.fromCenter(
        center: Offset(cx, cy - r * 0.98), width: r * 0.55, height: r * 0.32),
    Paint()..color = const Color(0xFF607D8B),
  );

  // Fuse cord
  final fusePath = Path()
    ..moveTo(cx, cy - r * 1.1)
    ..quadraticBezierTo(
        cx + r * 0.45, cy - r * 1.65, cx + r * 0.78, cy - r * 1.35);
  canvas.drawPath(
    fusePath,
    Paint()
      ..color = const Color(0xFFD7CCC8)
      ..style = PaintingStyle.stroke
      ..strokeWidth = max(1.5, r * 0.16)
      ..strokeCap = StrokeCap.round,
  );

  // Glowing spark
  final sparkCenter = Offset(cx + r * 0.80, cy - r * 1.35);
  final sparkR = r * (0.30 + 0.08 * sin(pulse * 12));
  canvas.drawCircle(sparkCenter, sparkR, Paint()..color = Colors.deepOrange);
  canvas.drawCircle(
      sparkCenter, sparkR * 0.55, Paint()..color = Colors.yellowAccent);
}

void _drawFirecracker(Canvas canvas, Rect rect, {double pulse = 0.0}) {
  final cx = rect.center.dx;
  final cy = rect.center.dy + rect.height * 0.06;
  final w = rect.width * 0.28;
  final h = rect.height * 0.52;

  // Danger halo
  canvas.drawCircle(
    rect.center,
    rect.width * 0.44,
    Paint()..color = Colors.red.withValues(alpha: 0.14 + 0.08 * sin(pulse * 6)),
  );

  canvas.save();
  canvas.translate(cx, cy);
  canvas.rotate(-0.22);

  // Red cracker tube
  final tube = RRect.fromRectAndRadius(
    Rect.fromCenter(center: Offset.zero, width: w, height: h),
    Radius.circular(w * 0.25),
  );
  canvas.drawRRect(
    tube,
    Paint()
      ..shader = LinearGradient(
        colors: const [Color(0xFFFF1744), Color(0xFFB71C1C)],
      ).createShader(tube.outerRect),
  );

  // Gold decorative bands
  final gold = Paint()..color = const Color(0xFFFFD54F);
  canvas.drawRect(
    Rect.fromCenter(
        center: Offset(0, -h * 0.26), width: w * 1.04, height: h * 0.12),
    gold,
  );
  canvas.drawRect(
    Rect.fromCenter(
        center: Offset(0, h * 0.26), width: w * 1.04, height: h * 0.12),
    gold,
  );

  // Fuse & spark
  canvas.drawLine(
    Offset(0, -h * 0.5),
    Offset(w * 0.35, -h * 0.78),
    Paint()
      ..color = Colors.brown.shade300
      ..strokeWidth = max(1.4, w * 0.14),
  );
  final sparkR = w * (0.34 + 0.09 * cos(pulse * 12));
  canvas.drawCircle(
      Offset(w * 0.38, -h * 0.80), sparkR, Paint()..color = Colors.orange);
  canvas.drawCircle(Offset(w * 0.38, -h * 0.80), sparkR * 0.55,
      Paint()..color = Colors.yellowAccent);
  canvas.restore();
}

void _drawBoosterClock(Canvas canvas, Rect rect) {
  final cx = rect.center.dx;
  final cy = rect.center.dy + rect.height * 0.04;
  final r = rect.width * 0.31;

  // Twin bells
  final bellPaint = Paint()..color = const Color(0xFFFFB300);
  canvas.drawCircle(Offset(cx - r * 0.75, cy - r * 0.78), r * 0.34, bellPaint);
  canvas.drawCircle(Offset(cx + r * 0.75, cy - r * 0.78), r * 0.34, bellPaint);

  // Outer emerald ring
  canvas.drawCircle(Offset(cx, cy), r, Paint()..color = const Color(0xFF00897B));
  canvas.drawCircle(Offset(cx, cy), r * 0.78, Paint()..color = Colors.white);

  // Clock hands
  final handPaint = Paint()
    ..color = const Color(0xFF263238)
    ..strokeWidth = max(1.4, r * 0.14)
    ..strokeCap = StrokeCap.round;
  canvas.drawLine(Offset(cx, cy), Offset(cx, cy - r * 0.48), handPaint);
  canvas.drawLine(
      Offset(cx, cy), Offset(cx + r * 0.38, cy + r * 0.12), handPaint);

  if (rect.width >= 26) {
    final tp = TextPainter(
      text: TextSpan(
        text: '+15',
        style: TextStyle(
          fontSize: rect.width * 0.22,
          fontWeight: FontWeight.w900,
          color: const Color(0xFF00695C),
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, Offset(cx - tp.width / 2, rect.bottom - tp.height));
  }
}

void _drawGroceryItem(Canvas canvas, Rect rect, _GroceryKind kind) {
  final cx = rect.center.dx;
  final cy = rect.center.dy;
  final s = rect.width;

  // Soft cream backing badge so groceries pop cleanly on flagstones
  canvas.drawCircle(
    rect.center,
    s * 0.40,
    Paint()..color = Colors.white.withValues(alpha: 0.88),
  );
  canvas.drawCircle(
    rect.center,
    s * 0.40,
    Paint()
      ..color = kind.color.withValues(alpha: 0.35)
      ..style = PaintingStyle.stroke
      ..strokeWidth = max(1.0, s * 0.03),
  );

  switch (kind) {
    case _GroceryKind.apple:
      canvas.drawCircle(
        Offset(cx, cy + s * 0.05),
        s * 0.27,
        Paint()..color = const Color(0xFFD32F2F),
      );
      canvas.drawCircle(
        Offset(cx - s * 0.08, cy - s * 0.03),
        s * 0.07,
        Paint()..color = Colors.white.withValues(alpha: 0.42),
      );
      canvas.drawLine(
        Offset(cx, cy - s * 0.20),
        Offset(cx + s * 0.03, cy - s * 0.34),
        Paint()
          ..color = const Color(0xFF5D4037)
          ..strokeWidth = max(1.4, s * 0.06),
      );
      canvas.drawOval(
        Rect.fromCenter(
            center: Offset(cx + s * 0.12, cy - s * 0.26),
            width: s * 0.18,
            height: s * 0.10),
        Paint()..color = const Color(0xFF43A047),
      );
      break;

    case _GroceryKind.carrot:
      final path = Path()
        ..moveTo(cx - s * 0.14, cy - s * 0.16)
        ..lineTo(cx + s * 0.14, cy - s * 0.16)
        ..lineTo(cx, cy + s * 0.32)
        ..close();
      canvas.drawPath(path, Paint()..color = const Color(0xFFFB8C00));
      canvas.drawCircle(Offset(cx - s * 0.08, cy - s * 0.24), s * 0.09,
          Paint()..color = const Color(0xFF43A047));
      canvas.drawCircle(Offset(cx + s * 0.08, cy - s * 0.24), s * 0.09,
          Paint()..color = const Color(0xFF2E7D32));
      break;

    case _GroceryKind.honey:
      final jar = RRect.fromRectAndRadius(
        Rect.fromCenter(
            center: Offset(cx, cy + s * 0.06),
            width: s * 0.44,
            height: s * 0.46),
        Radius.circular(s * 0.14),
      );
      canvas.drawRRect(jar, Paint()..color = const Color(0xFFFFB300));
      canvas.drawRect(
        Rect.fromCenter(
            center: Offset(cx, cy - s * 0.20),
            width: s * 0.34,
            height: s * 0.12),
        Paint()..color = const Color(0xFF6D4C41),
      );
      canvas.drawRect(
        Rect.fromCenter(
            center: Offset(cx, cy + s * 0.08),
            width: s * 0.36,
            height: s * 0.14),
        Paint()..color = Colors.white,
      );
      break;

    case _GroceryKind.bread:
      canvas.save();
      canvas.translate(cx, cy);
      canvas.rotate(-0.45);
      final loaf = RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset.zero, width: s * 0.62, height: s * 0.26),
        Radius.circular(s * 0.13),
      );
      canvas.drawRRect(loaf, Paint()..color = const Color(0xFFCA8A3E));
      final score = Paint()
        ..color = const Color(0xFF7F4F24)
        ..strokeWidth = max(1.2, s * 0.045);
      canvas.drawLine(
          Offset(-s * 0.14, -s * 0.08), Offset(-s * 0.08, s * 0.08), score);
      canvas.drawLine(
          Offset(s * 0.02, -s * 0.08), Offset(s * 0.08, s * 0.08), score);
      canvas.restore();
      break;

    case _GroceryKind.milk:
      final bottle = RRect.fromRectAndRadius(
        Rect.fromCenter(
            center: Offset(cx, cy + s * 0.08),
            width: s * 0.36,
            height: s * 0.48),
        Radius.circular(s * 0.08),
      );
      canvas.drawRRect(bottle, Paint()..color = const Color(0xFFE1F5FE));
      canvas.drawRRect(
        bottle,
        Paint()
          ..color = const Color(0xFF0288D1)
          ..style = PaintingStyle.stroke
          ..strokeWidth = max(1.2, s * 0.045),
      );
      canvas.drawRect(
        Rect.fromCenter(
            center: Offset(cx, cy - s * 0.20),
            width: s * 0.22,
            height: s * 0.11),
        Paint()..color = const Color(0xFF0288D1),
      );
      canvas.drawRect(
        Rect.fromCenter(
            center: Offset(cx, cy + s * 0.08),
            width: s * 0.34,
            height: s * 0.15),
        Paint()..color = const Color(0xFF29B6F6),
      );
      break;

    case _GroceryKind.cheese:
      final wedge = Path()
        ..moveTo(cx - s * 0.28, cy + s * 0.18)
        ..lineTo(cx + s * 0.28, cy + s * 0.18)
        ..lineTo(cx + s * 0.14, cy - s * 0.22)
        ..close();
      canvas.drawPath(wedge, Paint()..color = const Color(0xFFFBC02D));
      canvas.drawCircle(Offset(cx - s * 0.04, cy + s * 0.06), s * 0.055,
          Paint()..color = const Color(0xFFF57F17));
      canvas.drawCircle(Offset(cx + s * 0.10, cy + s * 0.09), s * 0.045,
          Paint()..color = const Color(0xFFF57F17));
      break;
  }
}

void _drawFoxExplorer(
  Canvas canvas,
  Rect rect, {
  required _MoveDir facing,
  double hopHeight = 0.0,
  bool hasMatchingKey = false,
  _KeyColor requiredKeyColor = _KeyColor.blue,
  double animTime = 0.0,
}) {
  final cx = rect.center.dx;
  final cy = rect.center.dy;
  final s = rect.width;

  // Ground shadow shrinks smoothly during a 2-tile hop
  final shadowScale = (1.0 - hopHeight * 0.65).clamp(0.45, 1.0);
  canvas.drawOval(
    Rect.fromCenter(
      center: Offset(cx, cy + s * 0.36),
      width: s * 0.66 * shadowScale,
      height: s * 0.22 * shadowScale,
    ),
    Paint()..color = Colors.black.withValues(alpha: 0.30),
  );

  // Lift Fox vertically during hop arc
  final liftY = -hopHeight * s * 0.72;
  final bodyCy = cy + liftY;
  final outline = Paint()
    ..color = const Color(0xFF4E2A1E)
    ..style = PaintingStyle.stroke
    ..strokeWidth = max(1.1, s * 0.032);

  // Fluffy tail opposite facing direction with gentle wag
  final wag = sin(animTime * 6.0) * s * 0.03;
  final tailOffset = Offset(-facing.dx * s * 0.26, s * 0.14 + wag);
  canvas.drawOval(
    Rect.fromCenter(
      center: Offset(cx + tailOffset.dx, bodyCy + tailOffset.dy),
      width: s * 0.36,
      height: s * 0.22,
    ),
    Paint()..color = const Color(0xFFEF6C00),
  );
  canvas.drawCircle(
    Offset(cx + tailOffset.dx * 1.35, bodyCy + tailOffset.dy),
    s * 0.09,
    Paint()..color = Colors.white,
  );

  // Pointy Fox Ears
  final earPaint = Paint()..color = const Color(0xFFE65100);
  final innerEar = Paint()..color = const Color(0xFF3E2723);

  final leftEar = Path()
    ..moveTo(cx - s * 0.26, bodyCy - s * 0.06)
    ..lineTo(cx - s * 0.35, bodyCy - s * 0.44)
    ..lineTo(cx - s * 0.06, bodyCy - s * 0.22)
    ..close();
  final rightEar = Path()
    ..moveTo(cx + s * 0.26, bodyCy - s * 0.06)
    ..lineTo(cx + s * 0.35, bodyCy - s * 0.44)
    ..lineTo(cx + s * 0.06, bodyCy - s * 0.22)
    ..close();
  canvas.drawPath(leftEar, earPaint);
  canvas.drawPath(leftEar, outline);
  canvas.drawPath(rightEar, earPaint);
  canvas.drawPath(rightEar, outline);
  canvas.drawCircle(
      Offset(cx - s * 0.24, bodyCy - s * 0.26), s * 0.055, innerEar);
  canvas.drawCircle(
      Offset(cx + s * 0.24, bodyCy - s * 0.26), s * 0.055, innerEar);

  // Warm shaded Fox Head
  final headRect =
      Rect.fromCircle(center: Offset(cx, bodyCy + s * 0.02), radius: s * 0.33);
  canvas.drawCircle(
    Offset(cx, bodyCy + s * 0.02),
    s * 0.33,
    Paint()
      ..shader = RadialGradient(
        center: const Alignment(-0.3, -0.35),
        colors: const [Color(0xFFFFA726), Color(0xFFE65100)],
      ).createShader(headRect),
  );
  canvas.drawCircle(Offset(cx, bodyCy + s * 0.02), s * 0.33, outline);

  // White Fox Cheeks & Snout
  final cheekPath = Path()
    ..moveTo(cx - s * 0.30, bodyCy + s * 0.06)
    ..quadraticBezierTo(
        cx, bodyCy + s * 0.39, cx + s * 0.30, bodyCy + s * 0.06)
    ..quadraticBezierTo(
        cx, bodyCy + s * 0.14, cx - s * 0.30, bodyCy + s * 0.06)
    ..close();
  canvas.drawPath(cheekPath, Paint()..color = Colors.white);

  // Expressive Eyes shifted slightly toward movement direction
  final lookX = facing.dx * s * 0.05;
  final lookY = facing.dy * s * 0.04;
  final eyePaint = Paint()..color = const Color(0xFF212121);
  for (final ex in [-s * 0.11, s * 0.11]) {
    final eyePos = Offset(cx + ex + lookX, bodyCy - s * 0.02 + lookY);
    canvas.drawCircle(eyePos, s * 0.058, eyePaint);
    canvas.drawCircle(
      eyePos + Offset(-s * 0.018, -s * 0.02),
      s * 0.02,
      Paint()..color = Colors.white,
    );
  }

  // Cute black nose
  canvas.drawCircle(
    Offset(cx + lookX * 0.8, bodyCy + s * 0.13 + lookY * 0.5),
    s * 0.056,
    eyePaint,
  );

  // Floating bouncing badge showing Fox is carrying the Matching Key!
  if (hasMatchingKey) {
    final bob = sin(animTime * 8) * s * 0.04;
    final badgeCenter = Offset(cx + s * 0.32, bodyCy - s * 0.34 + bob);
    canvas.drawCircle(badgeCenter, s * 0.17, Paint()..color = Colors.white);
    canvas.drawCircle(
        badgeCenter, s * 0.13, Paint()..color = requiredKeyColor.color);
    canvas.drawCircle(
      badgeCenter,
      s * 0.17,
      Paint()
        ..color = requiredKeyColor.color
        ..style = PaintingStyle.stroke
        ..strokeWidth = max(1.2, s * 0.03),
    );
  }
}

class _MiniObjectPainter extends CustomPainter {
  final _MapObjType type;
  final _KeyColor? keyColor;
  final _GroceryKind? groceryKind;

  _MiniObjectPainter({
    required this.type,
    this.keyColor,
    this.groceryKind,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    switch (type) {
      case _MapObjType.chest:
        _drawTreasureChest(canvas, rect, keyColor ?? _KeyColor.blue);
        break;
      case _MapObjType.key:
        _drawColoredKey(canvas, rect, keyColor ?? _KeyColor.blue,
            showLetter: false);
        break;
      case _MapObjType.bomb:
        _drawBomb(canvas, rect);
        break;
      case _MapObjType.firecracker:
        _drawFirecracker(canvas, rect);
        break;
      case _MapObjType.clock:
        _drawBoosterClock(canvas, rect);
        break;
      case _MapObjType.grocery:
        _drawGroceryItem(canvas, rect, groceryKind ?? _GroceryKind.apple);
        break;
    }
  }

  @override
  bool shouldRepaint(covariant _MiniObjectPainter oldDelegate) =>
      oldDelegate.type != type ||
      oldDelegate.keyColor != keyColor ||
      oldDelegate.groceryKind != groceryKind;
}

// ===========================================================================
// Ornate 12-Light Lantern Countdown Clock + Scrolling Fox Park Board Painter
// ===========================================================================
class _LanternClockPainter extends CustomPainter {
  final int remainingLights;
  final double secondsLeft;

  _LanternClockPainter({
    required this.remainingLights,
    required this.secondsLeft,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = min(size.width, size.height) / 2 - 2;
    final urgent = secondsLeft <= 25;

    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..shader = RadialGradient(
          colors: urgent
              ? const [Color(0xFF7B1616), Color(0xFF3A0A0A)]
              : const [Color(0xFF5D2A18), Color(0xFF2B1209)],
        ).createShader(Rect.fromCircle(center: center, radius: radius)),
    );
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..color = urgent ? const Color(0xFFFF8A80) : const Color(0xFFD4A017)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.4,
    );

    for (int i = 0; i < 12; i++) {
      final angle = -pi / 2 + (i * 2 * pi / 12);
      final pos = Offset(
        center.dx + cos(angle) * (radius - 7.2),
        center.dy + sin(angle) * (radius - 7.2),
      );
      final isLit = i < remainingLights;
      if (isLit) {
        canvas.drawCircle(
          pos,
          5.0,
          Paint()
            ..color = (urgent
                    ? const Color(0xFFFF8A65)
                    : const Color(0xFFFFD54F))
                .withValues(alpha: 0.34),
        );
      }
      canvas.drawCircle(
        pos,
        3.4,
        Paint()
          ..color = isLit
              ? (urgent ? const Color(0xFFFFAB91) : const Color(0xFFFFE066))
              : const Color(0xFF2E7D32),
      );
    }

    final secs = secondsLeft.ceil();
    final mins = secs ~/ 60;
    final rem = (secs % 60).toString().padLeft(2, '0');
    final tp = TextPainter(
      text: TextSpan(
        text: '$mins:$rem',
        style: TextStyle(
          color: urgent ? const Color(0xFFFFCDD2) : const Color(0xFFFFF8E1),
          fontSize: 12.0,
          fontWeight: FontWeight.bold,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, center - Offset(tp.width / 2, tp.height / 2));
  }

  @override
  bool shouldRepaint(covariant _LanternClockPainter old) =>
      old.remainingLights != remainingLights ||
      old.secondsLeft.ceil() != secondsLeft.ceil();
}

class _FoxParkPainter extends CustomPainter {
  final List<List<_TileKind>> grid;
  final List<_MapObject> objects;
  final bool Function(int x, int y) isWalkable;
  final int playerX;
  final int playerY;
  final double playerVisualX;
  final double playerVisualY;
  final double playerHopHeight;
  final double cameraX;
  final double cameraY;
  final bool followCamera;
  final _MoveDir selectedDir;
  final bool hasMatchingKey;
  final _KeyColor requiredKeyColor;
  final List<Point<int>> solutionPath;
  final bool showHintPath;
  final double animTime;
  final List<_FloatingPopup> popups;
  final List<_BurstParticle> particles;
  final int currentZone;

  _FoxParkPainter({
    required this.grid,
    required this.objects,
    required this.isWalkable,
    required this.playerX,
    required this.playerY,
    required this.playerVisualX,
    required this.playerVisualY,
    required this.playerHopHeight,
    required this.cameraX,
    required this.cameraY,
    required this.followCamera,
    required this.selectedDir,
    required this.hasMatchingKey,
    required this.requiredKeyColor,
    required this.solutionPath,
    required this.showHintPath,
    required this.animTime,
    required this.popups,
    required this.particles,
    required this.currentZone,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (grid.isEmpty) return;
    final gridSize = grid.length;

    // Calculate tile scale & scrolling camera transform
    final double tileSize;
    final double originX;
    final double originY;

    if (followCamera) {
      tileSize = min(size.width, size.height) / 5.6;
      final colsVisible = size.width / tileSize;
      final rowsVisible = size.height / tileSize;

      final clampedCamX = colsVisible >= gridSize
          ? gridSize / 2.0
          : cameraX.clamp(colsVisible / 2.0, gridSize - colsVisible / 2.0);
      final clampedCamY = rowsVisible >= gridSize
          ? gridSize / 2.0
          : cameraY.clamp(rowsVisible / 2.0, gridSize - rowsVisible / 2.0);

      originX = size.width / 2.0 - clampedCamX * tileSize;
      originY = size.height / 2.0 - clampedCamY * tileSize;
    } else {
      tileSize = min(size.width, size.height) / gridSize;
      originX = (size.width - tileSize * gridSize) / 2.0;
      originY = (size.height - tileSize * gridSize) / 2.0;
    }

    // Deep park foliage backdrop
    canvas.drawRect(
      Offset.zero & size,
      Paint()..color = const Color(0xFF1F3B24),
    );

    canvas.save();
    canvas.translate(originX, originY);

    // Cull off-screen tiles for crisp 60 FPS scrolling
    final minX = max(0, (-originX / tileSize).floor() - 1);
    final maxX =
        min(gridSize - 1, ((size.width - originX) / tileSize).ceil() + 1);
    final minY = max(0, (-originY / tileSize).floor() - 1);
    final maxY =
        min(gridSize - 1, ((size.height - originY) / tileSize).ceil() + 1);

    // 1. Paint ground tiles, animated koi ponds, hedges with lanterns, bridges
    for (int y = minY; y <= maxY; y++) {
      for (int x = minX; x <= maxX; x++) {
        final rect =
            Rect.fromLTWH(x * tileSize, y * tileSize, tileSize, tileSize);
        _paintTile(canvas, rect, grid[y][x], x, y, tileSize);
      }
    }

    // 2. Soft glowing hint trail toward matching key or treasure chest
    if (showHintPath && solutionPath.length > 1) {
      final trailColor =
          hasMatchingKey ? const Color(0xFFFFD54F) : requiredKeyColor.color;
      final trailPaint = Paint()
        ..color = trailColor.withValues(alpha: 0.65)
        ..style = PaintingStyle.stroke
        ..strokeWidth = max(2.4, tileSize * 0.10)
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round;

      final path = Path();
      for (int i = 0; i < solutionPath.length; i++) {
        final p = solutionPath[i];
        final pt = Offset((p.x + 0.5) * tileSize, (p.y + 0.5) * tileSize);
        if (i == 0) {
          path.moveTo(pt.dx, pt.dy);
        } else {
          path.lineTo(pt.dx, pt.dy);
        }
      }
      canvas.drawPath(path, trailPaint);

      for (int i = 1; i < solutionPath.length; i++) {
        final p = solutionPath[i];
        final pt = Offset((p.x + 0.5) * tileSize, (p.y + 0.5) * tileSize);
        canvas.drawCircle(
          pt,
          tileSize * 0.085,
          Paint()..color = Colors.white.withValues(alpha: 0.85),
        );
      }
    }

    // 3. 1-Tile (Half Press) and 2-Tile (Full Press) Landing Previews
    final s1x = playerX + selectedDir.dx;
    final s1y = playerY + selectedDir.dy;
    final s2x = playerX + selectedDir.dx * 2;
    final s2y = playerY + selectedDir.dy * 2;
    if (isWalkable(s1x, s1y)) {
      _drawLandingPreview(canvas, s1x, s1y, tileSize, '1', kHalfColor);
      if (isWalkable(s2x, s2y)) {
        _drawLandingPreview(canvas, s2x, s2y, tileSize, '2', kFullColor);
      }
    }

    // 4. Draw Map Objects (Chest, Colored Keys, Bombs, Firecrackers, Clocks, Groceries)
    for (final obj in objects) {
      if (obj.collected) continue;
      if (obj.x < minX || obj.x > maxX || obj.y < minY || obj.y > maxY) {
        continue;
      }
      final bob = (obj.type == _MapObjType.key || obj.type == _MapObjType.clock)
          ? sin(animTime * 4.2 + obj.x * 1.5 + obj.y) * tileSize * 0.045
          : (obj.type == _MapObjType.grocery
              ? sin(animTime * 2.8 + obj.x + obj.y * 1.3) * tileSize * 0.025
              : 0.0);
      final rect = Rect.fromLTWH(
        obj.x * tileSize,
        obj.y * tileSize + bob,
        tileSize,
        tileSize,
      );

      switch (obj.type) {
        case _MapObjType.chest:
          _drawTreasureChest(
            canvas,
            rect,
            obj.keyColor ?? requiredKeyColor,
            unlockedReady: hasMatchingKey,
            animTime: animTime,
          );
          break;
        case _MapObjType.key:
          _drawColoredKey(
            canvas,
            rect,
            obj.keyColor ?? _KeyColor.blue,
            highlightGlow: !hasMatchingKey && obj.keyColor == requiredKeyColor,
            animTime: animTime,
          );
          break;
        case _MapObjType.bomb:
          _drawBomb(canvas, rect, pulse: animTime);
          break;
        case _MapObjType.firecracker:
          _drawFirecracker(canvas, rect, pulse: animTime);
          break;
        case _MapObjType.clock:
          _drawBoosterClock(canvas, rect);
          break;
        case _MapObjType.grocery:
          _drawGroceryItem(canvas, rect, obj.groceryKind ?? _GroceryKind.apple);
          break;
      }
    }

    // 5. Draw Fox Explorer (smoothly interpolated + hop height)
    final foxRect = Rect.fromLTWH(
      playerVisualX * tileSize,
      playerVisualY * tileSize,
      tileSize,
      tileSize,
    );
    _drawFoxExplorer(
      canvas,
      foxRect,
      facing: selectedDir,
      hopHeight: playerHopHeight,
      hasMatchingKey: hasMatchingKey,
      requiredKeyColor: requiredKeyColor,
      animTime: animTime,
    );

    // 6. Celebratory burst particles
    for (final pt in particles) {
      final alpha = (1.0 - pt.age / pt.lifetime).clamp(0.0, 1.0);
      canvas.drawCircle(
        Offset(pt.worldX * tileSize, pt.worldY * tileSize),
        pt.size * alpha,
        Paint()..color = pt.color.withValues(alpha: alpha),
      );
    }

    // 7. Floating score & event popups
    for (final pop in popups) {
      final t = (pop.age / pop.lifetime).clamp(0.0, 1.0);
      final alpha = (1.0 - t).clamp(0.0, 1.0);
      final pos = Offset(
        pop.worldX * tileSize,
        (pop.worldY - t * 0.75) * tileSize,
      );
      final tp = TextPainter(
        text: TextSpan(
          text: pop.text,
          style: TextStyle(
            color: pop.color.withValues(alpha: alpha),
            fontSize: max(13.0, tileSize * 0.27),
            fontWeight: FontWeight.w900,
            shadows: [
              Shadow(
                color: Colors.white.withValues(alpha: alpha),
                blurRadius: 4,
              ),
            ],
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, pos - Offset(tp.width / 2, tp.height / 2));
    }

    canvas.restore();

    // 8. Screen-space atmosphere: drifting garden petals
    _paintDriftingPetals(canvas, size);

    // 9. Screen-space off-screen target compass & zone ribbon
    _paintViewportOverlay(canvas, size, originX, originY, tileSize);
  }

  void _paintTile(
    Canvas canvas,
    Rect rect,
    _TileKind kind,
    int x,
    int y,
    double tileSize,
  ) {
    final hash = ((x * 73 + y * 137) % 11) / 11.0;

    switch (kind) {
      case _TileKind.path:
        final baseColor = (x + y).isEven
            ? const Color(0xFFEADAB9)
            : const Color(0xFFE3CFA8);
        canvas.drawRect(rect, Paint()..color = baseColor);

        final stoneRect = rect.deflate(tileSize * 0.045);
        canvas.drawRRect(
          RRect.fromRectAndRadius(stoneRect, Radius.circular(tileSize * 0.1)),
          Paint()
            ..color = Color.lerp(
                baseColor, const Color(0xFFF6EBD4), 0.35 * hash)!,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(stoneRect, Radius.circular(tileSize * 0.1)),
          Paint()
            ..color = const Color(0xFFC5AE82).withValues(alpha: 0.62)
            ..style = PaintingStyle.stroke
            ..strokeWidth = max(0.8, tileSize * 0.025),
        );

        if ((x * 19 + y * 31) % 7 == 0) {
          canvas.drawOval(
            Rect.fromCenter(
              center: rect.center +
                  Offset((hash - 0.5) * tileSize * 0.4,
                      (0.3 - hash) * tileSize * 0.35),
              width: tileSize * 0.11,
              height: tileSize * 0.065,
            ),
            Paint()..color = const Color(0xFFF8BBD0).withValues(alpha: 0.72),
          );
        }
        break;

      case _TileKind.grass:
        canvas.drawRect(rect, Paint()..color = const Color(0xFF7CB342));
        canvas.drawCircle(
          rect.center,
          tileSize * 0.42,
          Paint()..color = const Color(0xFF8BC34A).withValues(alpha: 0.65),
        );
        // Stepping stone
        canvas.drawOval(
          Rect.fromCenter(
            center: rect.center,
            width: tileSize * 0.56,
            height: tileSize * 0.42,
          ),
          Paint()..color = const Color(0xFFD7C8AE),
        );
        // Wildflowers
        canvas.drawCircle(
          rect.topLeft + Offset(tileSize * 0.2, tileSize * 0.22),
          tileSize * 0.065,
          Paint()..color = const Color(0xFFFFF176),
        );
        canvas.drawCircle(
          rect.bottomRight - Offset(tileSize * 0.22, tileSize * 0.18),
          tileSize * 0.06,
          Paint()..color = Colors.white,
        );
        break;

      case _TileKind.hedge:
        canvas.drawRect(rect, Paint()..color = const Color(0xFF254D29));
        final bush = RRect.fromRectAndRadius(
          rect.deflate(tileSize * 0.04),
          Radius.circular(tileSize * 0.18),
        );
        canvas.drawRRect(bush, Paint()..color = const Color(0xFF2E6B34));
        canvas.drawCircle(
          rect.center + Offset(-tileSize * 0.18, -tileSize * 0.14),
          tileSize * 0.28,
          Paint()..color = const Color(0xFF3E8E41),
        );
        canvas.drawCircle(
          rect.center + Offset(tileSize * 0.18, tileSize * 0.12),
          tileSize * 0.25,
          Paint()..color = const Color(0xFF337838),
        );
        canvas.drawCircle(
          rect.center + Offset(tileSize * 0.08, -tileSize * 0.18),
          tileSize * 0.18,
          Paint()..color = const Color(0xFF55A652),
        );

        // Glowing garden lanterns at courtyard wall intersections
        final isCorner = (x % 5 == 0) && (y % 5 == 0);
        if (isCorner) {
          final sway = sin(animTime * 2.4 + x + y) * tileSize * 0.03;
          final lc = rect.center + Offset(sway, 0);
          canvas.drawCircle(
            lc,
            tileSize * 0.42,
            Paint()
              ..shader = RadialGradient(
                colors: [
                  const Color(0xFFFFB74D).withValues(alpha: 0.45),
                  const Color(0xFFFFB74D).withValues(alpha: 0.0),
                ],
              ).createShader(
                  Rect.fromCircle(center: lc, radius: tileSize * 0.42)),
          );
          canvas.drawOval(
            Rect.fromCenter(
              center: lc,
              width: tileSize * 0.40,
              height: tileSize * 0.46,
            ),
            Paint()..color = const Color(0xFFD32F2F),
          );
          canvas.drawRect(
            Rect.fromCenter(
              center: Offset(lc.dx, lc.dy - tileSize * 0.22),
              width: tileSize * 0.22,
              height: tileSize * 0.08,
            ),
            Paint()..color = const Color(0xFFFFD54F),
          );
          canvas.drawRect(
            Rect.fromCenter(
              center: Offset(lc.dx, lc.dy + tileSize * 0.22),
              width: tileSize * 0.22,
              height: tileSize * 0.08,
            ),
            Paint()..color = const Color(0xFFFFD54F),
          );
        }
        break;

      case _TileKind.bridge:
        // Warm timber footbridge with planks & lacquer rails
        canvas.drawRect(rect, Paint()..color = const Color(0xFFD7A86E));
        final plankPaint = Paint()
          ..color = const Color(0xFF8D5524)
          ..strokeWidth = max(1.0, tileSize * 0.03);
        final isHorizontalPass = (x == 5 || x == 10);
        final railPaint = Paint()..color = const Color(0xFF8E2424);
        final goldCap = Paint()..color = const Color(0xFFFFD54F);
        if (isHorizontalPass) {
          for (final frac in [0.25, 0.5, 0.75]) {
            canvas.drawLine(
              Offset(rect.left + tileSize * frac, rect.top),
              Offset(rect.left + tileSize * frac, rect.bottom),
              plankPaint,
            );
          }
          canvas.drawRect(
            Rect.fromLTWH(rect.left, rect.top, tileSize, tileSize * 0.14),
            railPaint,
          );
          canvas.drawRect(
            Rect.fromLTWH(rect.left, rect.bottom - tileSize * 0.14, tileSize,
                tileSize * 0.14),
            railPaint,
          );
          canvas.drawCircle(
              Offset(rect.center.dx, rect.top + tileSize * 0.07),
              tileSize * 0.06,
              goldCap);
          canvas.drawCircle(
              Offset(rect.center.dx, rect.bottom - tileSize * 0.07),
              tileSize * 0.06,
              goldCap);
        } else {
          for (final frac in [0.25, 0.5, 0.75]) {
            canvas.drawLine(
              Offset(rect.left, rect.top + tileSize * frac),
              Offset(rect.right, rect.top + tileSize * frac),
              plankPaint,
            );
          }
          canvas.drawRect(
            Rect.fromLTWH(rect.left, rect.top, tileSize * 0.14, tileSize),
            railPaint,
          );
          canvas.drawRect(
            Rect.fromLTWH(rect.right - tileSize * 0.14, rect.top,
                tileSize * 0.14, tileSize),
            railPaint,
          );
          canvas.drawCircle(
              Offset(rect.left + tileSize * 0.07, rect.center.dy),
              tileSize * 0.06,
              goldCap);
          canvas.drawCircle(
              Offset(rect.right - tileSize * 0.07, rect.center.dy),
              tileSize * 0.06,
              goldCap);
        }
        break;

      case _TileKind.pond:
        canvas.drawRect(rect, Paint()..color = const Color(0xFF7CB342));
        final rimRect = rect.deflate(tileSize * 0.05);
        canvas.drawRRect(
          RRect.fromRectAndRadius(rimRect, Radius.circular(tileSize * 0.34)),
          Paint()..color = const Color(0xFF9E9E9E),
        );
        final waterRect = rect.deflate(tileSize * 0.11);
        canvas.drawRRect(
          RRect.fromRectAndRadius(waterRect, Radius.circular(tileSize * 0.28)),
          Paint()
            ..shader = RadialGradient(
              colors: const [Color(0xFF4DD0E1), Color(0xFF007791)],
            ).createShader(waterRect),
        );

        // Animated water ripple
        final rippleT = (animTime * 0.65 + hash) % 1.0;
        canvas.drawCircle(
          rect.center,
          tileSize * 0.34 * rippleT,
          Paint()
            ..color = Colors.white.withValues(alpha: (1.0 - rippleT) * 0.4)
            ..style = PaintingStyle.stroke
            ..strokeWidth = max(1.0, tileSize * 0.025),
        );

        // Swimming koi fish
        final angle = animTime * 1.15 + x * 2.1 + y;
        final koiPos = rect.center +
            Offset(cos(angle) * tileSize * 0.16, sin(angle) * tileSize * 0.14);
        canvas.save();
        canvas.translate(koiPos.dx, koiPos.dy);
        canvas.rotate(angle + pi / 2);
        canvas.drawOval(
          Rect.fromCenter(
            center: Offset.zero,
            width: tileSize * 0.11,
            height: tileSize * 0.22,
          ),
          Paint()..color = const Color(0xFFFF7043),
        );
        canvas.restore();

        // Lily pad & blossom
        final padC = rect.topLeft + Offset(tileSize * 0.32, tileSize * 0.32);
        canvas.drawCircle(
            padC, tileSize * 0.14, Paint()..color = const Color(0xFF388E3C));
        canvas.drawCircle(
            padC, tileSize * 0.06, Paint()..color = const Color(0xFFF48FB1));
        break;
    }
  }

  void _drawLandingPreview(
    Canvas canvas,
    int gx,
    int gy,
    double cell,
    String stepNum,
    Color color,
  ) {
    final rect = Rect.fromLTWH(gx * cell, gy * cell, cell, cell)
        .deflate(cell * 0.10);
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(cell * 0.18)),
      Paint()
        ..color = color.withValues(alpha: 0.18)
        ..style = PaintingStyle.fill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(cell * 0.18)),
      Paint()
        ..color = color.withValues(alpha: 0.72)
        ..style = PaintingStyle.stroke
        ..strokeWidth = max(1.5, cell * 0.036),
    );
    final tp = TextPainter(
      text: TextSpan(
        text: stepNum,
        style: TextStyle(
          fontSize: max(9.0, cell * 0.24),
          fontWeight: FontWeight.w900,
          color: color,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, Offset(rect.right - tp.width - 3, rect.top + 1));
  }

  void _paintDriftingPetals(Canvas canvas, Size size) {
    final petalPaint = Paint()
      ..color = const Color(0xFFFFC1D9).withValues(alpha: 0.52);
    for (int i = 0; i < 12; i++) {
      final speed = 18.0 + (i % 4) * 7.0;
      final px = ((i * 97.3 + animTime * speed) % (size.width + 40)) - 20;
      final py =
          ((i * 63.7 + animTime * (speed * 0.65)) % (size.height + 40)) - 20;
      final sway = sin(animTime * 2.2 + i) * 6.0;
      canvas.save();
      canvas.translate(px + sway, py);
      canvas.rotate(animTime * 1.4 + i);
      canvas.drawOval(
        const Rect.fromLTWH(-4.5, -2.5, 9.0, 5.0),
        petalPaint,
      );
      canvas.restore();
    }
  }

  void _paintViewportOverlay(
    Canvas canvas,
    Size size,
    double originX,
    double originY,
    double tileSize,
  ) {
    // Soft corner vignette for depth
    final vignette = Rect.fromLTWH(0, 0, size.width, size.height);
    canvas.drawRect(
      vignette,
      Paint()
        ..shader = RadialGradient(
          radius: 0.92,
          colors: [
            Colors.transparent,
            const Color(0xFF2B1209).withValues(alpha: 0.22),
          ],
        ).createShader(vignette),
    );

    // Floating zone badge in top-right corner
    final badgeText =
        followCamera ? 'Zone $currentZone / 9' : 'Full Park Overview';
    final tp = TextPainter(
      text: TextSpan(
        text: badgeText,
        style: const TextStyle(
          color: Color(0xFFFFE082),
          fontSize: 12,
          fontWeight: FontWeight.bold,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final pillRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(
          size.width - tp.width - 24, 10, tp.width + 16, tp.height + 10),
      const Radius.circular(12),
    );
    canvas.drawRRect(
      pillRect,
      Paint()..color = const Color(0xFF5D2A18).withValues(alpha: 0.86),
    );
    canvas.drawRRect(
      pillRect,
      Paint()
        ..color = const Color(0xFFD4A017)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2,
    );
    tp.paint(canvas, Offset(pillRect.left + 8, pillRect.top + 5));

    // When scrolling, show a compass arrow at the screen edge pointing toward
    // the matching Key (or Treasure Chest once Key is collected) when off-screen!
    if (followCamera && showHintPath && solutionPath.length > 1) {
      final goal = solutionPath.last;
      final gx = originX + (goal.x + 0.5) * tileSize;
      final gy = originY + (goal.y + 0.5) * tileSize;
      const margin = 26.0;
      final offscreen = gx < margin ||
          gx > size.width - margin ||
          gy < margin ||
          gy > size.height - margin;

      if (offscreen) {
        final center = Offset(size.width / 2, size.height / 2);
        final angle = atan2(gy - center.dy, gx - center.dx);
        final clampedX = gx.clamp(margin, size.width - margin);
        final clampedY = gy.clamp(margin, size.height - margin);
        final arrowPos = Offset(clampedX, clampedY);

        canvas.save();
        canvas.translate(arrowPos.dx, arrowPos.dy);
        canvas.rotate(angle);
        final tri = Path()
          ..moveTo(12, 0)
          ..lineTo(-8, -8)
          ..lineTo(-4, 0)
          ..lineTo(-8, 8)
          ..close();
        canvas.drawPath(
          tri,
          Paint()
            ..color = hasMatchingKey
                ? const Color(0xFFFFD54F)
                : requiredKeyColor.color,
        );
        canvas.drawPath(
          tri,
          Paint()
            ..color = Colors.white
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.6,
        );
        canvas.restore();
      }
    }
  }

  @override
  bool shouldRepaint(covariant _FoxParkPainter old) => true;
}
